#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""联想拯救者 Y700 四代（TB322FC / elden）跨平台图形化分步安装向导。

纯 Python 3 标准库实现（零第三方依赖），在本地 127.0.0.1 随机空闲端口启动安全 HTTP 服务，
自动打开浏览器进入中文分步图形界面，与命令行向导共用安装和校验逻辑：
  - 内置公开 AOSP 测试密钥（keys/aosp_testkey_rsa4096.pem），免下载自动核验公钥 SHA-1
  - 实时高通 9008 USB 检测 + 图示 3 步引导 + 一键只读备份
  - 可视化滑块自定义 Android / Linux / 共享盘 / macOS 分配比例
  - 原生系统文件/文件夹弹窗选择、一键镜像测速、模拟试跑、实时步骤进度与日志流
"""
from __future__ import annotations

import argparse
from dataclasses import asdict
import hashlib
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import json
import os
from pathlib import Path
import platform
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from typing import Any
from urllib.parse import parse_qs, urlparse
import uuid
import webbrowser

REPO_ROOT = Path(__file__).resolve().parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

from elden_wizard import backup, commands, console, host as host_tools, keys, monitor, network, releases, toolkit, updates, upstream
from elden_wizard.edl import (
    detect_9008_device, detect_windows_qcom_driver, install_windows_qcom_driver, revert_windows_qcom_driver,
)
from elden_wizard.firehose import (
    check_firehose_selection, first_valid_firehose, inspect_firehose,
    stage_firehose_for_qdl as _stage_firehose_for_qdl,
)
from elden_wizard.state import DEFAULT_CONFIG, DEFAULT_WORK_ROOT, WizardState
from gui_assets import render_gui_html  # noqa: E402


# ---------------------------------------------------------------------------
# Pure helper functions (unit-tested offline)
# ---------------------------------------------------------------------------

def _resolve_qdl_executable() -> str:
    """Locate bundled qdl/qdl.exe beside portable bundle or on PATH."""
    exe_names = ("qdl.exe", "qdl") if platform.system() == "Windows" else ("qdl",)
    for base in (REPO_ROOT.parent / "bin", REPO_ROOT / "bin"):
        for name in exe_names:
            cand = base / name
            if cand.is_file():
                return str(cand)
    return shutil.which("qdl") or ("qdl.exe" if platform.system() == "Windows" else "qdl")


def get_bundled_aosp_key_status() -> dict[str, Any]:
    """Verify the bundled public AOSP testkey_rsa4096.pem inside keys/."""
    p = keys.BUNDLED_AOSP_TESTKEY
    if not p.is_file():
        return {"present": False, "path": str(p), "sha1_ok": False, "sha1_prefix": ""}
    try:
        ok = keys.verify_aosp_testkey_pem(p.read_bytes())
    except OSError:
        ok = False
    return {
        "present": True,
        "path": str(p),
        "sha1_ok": ok,
        "sha1_prefix": keys.AOSP_TESTKEY_PUB_SHA1[:12] if ok else "",
    }


classify_boot_image_content = backup.classify_boot_image_content
find_local_stock_android_boot = backup.find_local_stock_android_boot
_find_local_testkey_abl = backup._find_local_testkey_abl
inspect_files_oem_resign_helper = backup.inspect_files_oem_resign_helper


def scan_rom_directory(dir_path: Path, *, slot: str = "a") -> dict[str, Any]:
    """Scan an extracted 9008 ROM or backup folder (root + 1 level) and auto-discover wizard inputs.

    Also detects third-party Fastboot/Recovery port packages (e.g. OriginOS / ColorOS) that lack a
    9008 Firehose loader and returns clear user guidance instead of attempting unsafe third-party flashes.
    """
    root = dir_path.expanduser().resolve()
    if not root.is_dir():
        raise FileNotFoundError(f"找不到文件夹：{root}")

    files: list[Path] = []
    for p in root.iterdir():
        if p.is_file():
            files.append(p)
        elif p.is_dir() and not p.name.startswith("."):
            try:
                for sub in p.iterdir():
                    if sub.is_file():
                        files.append(sub)
            except OSError:
                continue

    by_lower: dict[str, list[Path]] = {}
    for f in files:
        by_lower.setdefault(f.name.lower(), []).append(f)

    def _pick_first(names: tuple[str, ...]) -> Path | None:
        for nm in names:
            hits = by_lower.get(nm.lower())
            if hits:
                return hits[0]
        return None

    found: dict[str, str] = {}

    # 1. Firehose loader
    candidates = [p for name in host_tools.FIREHOSE_CANDIDATES for p in by_lower.get(name, ())]
    candidates.extend(
        p for p in files if p not in candidates and "firehose" in p.name.lower()
        and p.suffix.lower() in (".elf", ".melf")
    )
    fh = first_valid_firehose(candidates)
    if fh is not None:
        found["firehose_path"] = str(fh)

    # 2. Boot image (prefer stock Android kernel matching active slot)
    boot_names = (
        (f"boot_{slot}.img", f"stock_boot_{slot}.img", "boot.img", "boot_a.img", "boot_b.img")
        if slot in ("a", "b")
        else ("boot_a.img", "boot.img")
    )
    boot_cands: list[Path] = []
    for nm in boot_names:
        boot_cands.extend(by_lower.get(nm.lower(), []))
    chosen_boot: Path | None = None
    for cand in boot_cands:
        try:
            sz = cand.stat().st_size
            if not (4096 <= sz <= 115 * 1024 * 1024):
                continue
        except OSError:
            continue
        cls = classify_boot_image_content(cand)
        if cls["kind"] == "stock_android":
            chosen_boot = cand
            break
        if chosen_boot is None and cls["kind"] != "invalid":
            chosen_boot = cand
    if chosen_boot is not None:
        found["stock_boot"] = str(chosen_boot)

    # 3. GPT backups (LUN0 primary/backup + LUN4 primary)
    gpt0 = _pick_first(("gpt_main0.bin", "live_gpt0_primary.bin"))
    if gpt0 is not None:
        found["gpt_main0"] = str(gpt0)
    gpt0_bak = _pick_first(("gpt_backup0.bin", "live_gpt0_backup.bin"))
    if gpt0_bak is not None:
        found["gpt_backup0"] = str(gpt0_bak)
    gpt4 = _pick_first(("gpt_main4.bin", "live_gpt4_primary.bin"))
    if gpt4 is not None:
        found["gpt_main4"] = str(gpt4)

    # 4. Bonus: vbmeta, verified AOSP-testkey abl, firmware dir & sensors pack if present
    vb = _pick_first((f"vbmeta_{slot}.img", "vbmeta_a.img", "vbmeta.img"))
    if vb is not None:
        found["stock_vbmeta"] = str(vb)
    testkey_abl = _find_local_testkey_abl([root])
    if testkey_abl is not None:
        found["testkey_abl"] = str(testkey_abl)
    sensors = _pick_first(("erhai-sensors.pack",))
    if sensors is not None:
        found["sensors_pack"] = str(sensors)
    if by_lower.get("gen80000_zap.mbn") and by_lower.get("amss20.bin"):
        found["fw_dir"] = str(by_lower["gen80000_zap.mbn"][0].parent)

    # 5. Detect third-party Fastboot / Recovery port ROM (e.g. OriginOS / ColorOS)
    has_payload = bool(by_lower.get("payload.bin"))
    has_fastboot_script = any(
        f.name.lower().endswith((".bat", ".sh")) and any(k in f.name.lower() for k in ("flash", "fastboot", "install", "刷"))
        for f in files
    )
    has_meta_inf = (root / "META-INF").is_dir()
    is_port_or_fastboot = (has_payload or has_meta_inf or has_fastboot_script) and ("firehose_path" not in found)

    note = ""
    if is_port_or_fastboot:
        note = (
            "检测到这更像是一个第三方移植包 / Fastboot 或卡刷包（如橘子 / ColorOS）。"
            "本向导不代刷第三方安卓包：请先按移植包作者说明刷好并正常开机进桌面，"
            "然后回到本向导进入 9008 点「一键只读备份」即可自动接管后续 macOS 双系统安装！"
        )
    elif not found:
        note = "该文件夹中未找到常见的 9008 线刷文件（prog_firehose_ddr.elf / boot.img / gpt_main0.bin），请确认是否已先解压压缩包。"

    return {
        "dir": str(root),
        "found": found,
        "found_count": len(found),
        "is_third_party_or_fastboot_rom": is_port_or_fastboot,
        "note": note,
    }


def clean_wizard_cache(work_dir: Path) -> dict[str, Any]:
    """Remove temporary build/download caches inside work_dir while strictly preserving backups/."""
    removed: list[str] = []
    preserved: list[str] = []
    if not work_dir.is_dir():
        return {"removed": removed, "preserved": preserved, "freed_mib": 0.0}

    freed_bytes = 0
    keep_names = {"backups", "wizard_state.json", "keys"}
    for child in sorted(work_dir.iterdir()):
        if child.name in keep_names:
            preserved.append(child.name)
            continue
        try:
            if child.is_dir():
                for f in child.rglob("*"):
                    if f.is_file():
                        freed_bytes += f.stat().st_size
                shutil.rmtree(child)
            else:
                freed_bytes += child.stat().st_size
                child.unlink(missing_ok=True)
            removed.append(child.name)
        except OSError:
            continue
    return {
        "removed": removed,
        "preserved": preserved,
        "freed_mib": round(freed_bytes / (1024 * 1024), 1),
    }


def _load_script_mod(name: str, filename: str):
    return backup._load_script_mod(name, filename)


def compute_layout_preview(
    *,
    sku_gb: int,
    preset: str,
    android_gib: int = 128,
    linux_gib: int = 96,
    shared_gib: int = 0,
) -> dict[str, Any]:
    """Clamp & calculate deterministic multi-OS storage breakdown for live GUI sliders."""
    usable = 926 if sku_gb >= 900 else (448 if sku_gb >= 512 else 210)
    min_macos = 64

    if preset == "macos-only":
        return {
            "usable_gib": usable,
            "android_gib": 0,
            "linux_gib": 0,
            "shared_gib": 0,
            "macos_gib": usable,
            "pct": {"android": 0, "linux": 0, "shared": 0, "macos": 100},
            "limits": {"android_max": 0, "linux_max": 0, "shared_max": 0},
        }

    has_linux = preset == "android-linux-macos"
    min_android = 16
    min_linux = 32 if has_linux else 0

    and_max = max(min_android, usable - min_macos - min_linux)
    and_val = max(min_android, min(int(android_gib), and_max))

    if has_linux:
        lin_max = max(min_linux, usable - min_macos - and_val)
        lin_val = max(min_linux, min(int(linux_gib), lin_max))
    else:
        lin_max = 0
        lin_val = 0

    sh_max = max(0, min(256, usable - min_macos - and_val - lin_val))
    sh_val = max(0, min(int(shared_gib), sh_max))
    mac_val = max(min_macos, usable - and_val - lin_val - sh_val)

    def _pct(v: int) -> int:
        return round(v * 100 / usable) if usable > 0 else 0

    p_and = _pct(and_val)
    p_lin = _pct(lin_val)
    p_sh = _pct(sh_val)
    p_mac = max(0, 100 - p_and - p_lin - p_sh)

    return {
        "usable_gib": usable,
        "android_gib": and_val,
        "linux_gib": lin_val,
        "shared_gib": sh_val,
        "macos_gib": mac_val,
        "pct": {"android": p_and, "linux": p_lin, "shared": p_sh, "macos": p_mac},
        "limits": {"android_max": and_max, "linux_max": lin_max, "shared_max": sh_max},
    }


def open_native_path_picker(kind: str = "file") -> dict[str, Any]:
    """Open an OS-native file or directory chooser dialog without third-party GUI toolkits."""
    sys_name = platform.system()
    try:
        if sys_name == "Darwin":
            script = (
                'POSIX path of (choose folder with prompt "请选择文件夹")'
                if kind == "dir"
                else 'POSIX path of (choose file with prompt "请选择文件")'
            )
            res = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=120)
            if res.returncode == 0 and res.stdout.strip():
                return {"path": res.stdout.strip().rstrip("/"), "cancelled": False}
            return {"path": "", "cancelled": True}

        if sys_name == "Windows":
            if kind == "dir":
                ps = (
                    "Add-Type -AssemblyName System.Windows.Forms;"
                    "$d = New-Object System.Windows.Forms.FolderBrowserDialog;"
                    "if($d.ShowDialog() -eq 'OK'){Write-Output $d.SelectedPath}"
                )
            else:
                ps = (
                    "Add-Type -AssemblyName System.Windows.Forms;"
                    "$d = New-Object System.Windows.Forms.OpenFileDialog;"
                    "if($d.ShowDialog() -eq 'OK'){Write-Output $d.FileName}"
                )
            res = subprocess.run(["powershell", "-NoProfile", "-STA", "-Command", ps], capture_output=True, text=True, timeout=120)
            if res.returncode == 0 and res.stdout.strip():
                return {"path": res.stdout.strip(), "cancelled": False}
            return {"path": "", "cancelled": True}

        if sys_name == "Linux":
            if shutil.which("zenity"):
                cmd = ["zenity", "--file-selection"] + (["--directory"] if kind == "dir" else [])
                res = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
                if res.returncode == 0 and res.stdout.strip():
                    return {"path": res.stdout.strip(), "cancelled": False}
                return {"path": "", "cancelled": True}
            if shutil.which("kdialog"):
                cmd = ["kdialog", "--getexistingdirectory" if kind == "dir" else "--getopenfilename", str(Path.home())]
                res = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
                if res.returncode == 0 and res.stdout.strip():
                    return {"path": res.stdout.strip(), "cancelled": False}
                return {"path": "", "cancelled": True}
            return {"path": "", "cancelled": True, "unsupported": True}
    except Exception:
        return {"path": "", "cancelled": True, "unsupported": True}
    return {"path": "", "cancelled": True, "unsupported": True}


def open_folder_in_os(path_str: str) -> bool:
    p = Path(path_str).expanduser()
    if not p.exists():
        return False
    target = p if p.is_dir() else p.parent
    sys_name = platform.system()
    if sys_name == "Darwin":
        subprocess.Popen(["open", str(target)])
        return True
    if sys_name == "Windows":
        subprocess.Popen(["explorer", str(target)])
        return True
    if shutil.which("xdg-open"):
        subprocess.Popen(["xdg-open", str(target)])
        return True
    return False


# ---------------------------------------------------------------------------
# Background Job Runner (streams real CLI output cleanly to the GUI)
# ---------------------------------------------------------------------------

def _sahara_hint(line: str) -> str:
    match = re.search(r"\bsahara\b.*?\b0x0*(1|25)\b", line, re.IGNORECASE)
    if not match:
        return ""
    if match[1] == "1":
        return ("9008 握手状态异常（Sahara 0x1），连接可能已超时。请拔掉数据线，长按电源键和音量减键强制关机，"
                "重新进入 9008。等向导显示已连接后，立即重试刚才的操作。")
    return ("9008 拒绝了引导文件（Sahara 0x25）。请在第 2 步检查 Firehose，选择本机线刷包里的 "
            "prog_firehose_ddr.elf，避免误选 ABL 或 LinuxLoader。重新进入 9008 后再试。")


def _decode_subproc_line(raw: bytes) -> str:
    """Decode subprocess output line safely across UTF-8 and Windows GBK/GB18030 locales."""
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        pass
    for enc in ("gb18030", "mbcs"):
        try:
            return raw.decode(enc)
        except (LookupError, UnicodeDecodeError):
            continue
    return raw.decode("utf-8", errors="replace")


_ADMIN_ASSEMBLY = """
on run argv
    set shellCommand to "/usr/bin/env"
    repeat with arg in argv
        set shellCommand to shellCommand & " " & quoted form of (contents of arg)
    end repeat
    do shell script shellCommand with prompt "组装 macOS 系统盘需要挂载和写入 APFS 磁盘镜像。" with administrator privileges
end run
"""


def macos_assembly_command(cmd: list[str], env: dict[str, str]) -> list[str]:
    proxies = [f"{key}={value}" for key, value in env.items()
               if key.lower() in ("http_proxy", "https_proxy", "all_proxy", "no_proxy")]
    return ["/usr/bin/osascript", "-e", _ADMIN_ASSEMBLY, "PYTHONDONTWRITEBYTECODE=1",
            "PYTHONNOUSERSITE=1", *proxies, *cmd]


class JobRecord:
    def __init__(self, job_id: str, action: str, *, dry_run: bool = False) -> None:
        self.job_id = job_id
        self.dry_run = dry_run
        self.log_offset = 0
        self.action = action
        self.status = "running"  # running | done | error | cancelled
        self.step_label = "正在初始化…"
        self.percent = 0
        self.lines: list[str] = []
        self.summary = ""
        self.error = ""
        self.out_dir = ""
        self.gpt_digest = ""
        self.slot_scan = None
        self.shared_data_repair = False
        self.cancelled = False
        self.proc: subprocess.Popen | None = None
        self.lock = threading.Lock()

    def log(self, line: str) -> None:
        with self.lock:
            self.lines.append(line.rstrip("\r\n"))
            if len(self.lines) > 4000:
                self.log_offset += len(self.lines) - 3000
                self.lines = self.lines[-3000:]

    def set_progress(self, percent: int, label: str) -> None:
        with self.lock:
            self.percent = max(0, min(100, int(percent)))
            self.step_label = label

    def run_subproc(
        self,
        cmd: list[str],
        *,
        cwd: Path | None = None,
        env: dict[str, str] | None = None,
        dry_run: bool = False,
    ) -> None:
        if cmd[0] == "/usr/bin/osascript":
            rendered = "正在请求管理员授权以组装 macOS 系统盘…"
        else:
            rendered = console.display_command(cmd)
        if dry_run:
            self.log(f"[预演] {rendered}")
            return
        if self.cancelled:
            raise InterruptedError("任务已中止")
        self.log(f"$ {rendered}")
        proc = subprocess.Popen(
            cmd,
            cwd=str(cwd) if cwd else None,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        with self.lock:
            self.proc = proc
        assert proc.stdout is not None
        is_qdl = "qdl" in Path(str(cmd[0])).name.lower()
        sahara_hint = ""
        usb_error = False
        try:
            for raw_line in iter(proc.stdout.readline, b""):
                line = _decode_subproc_line(raw_line)
                self.log(line)
                if is_qdl:
                    sahara_hint = _sahara_hint(line) or sahara_hint
                    usb_error |= any(msg in line.lower() for msg in (
                        "unable to open usb device", "failed to claim usb interface", "cannot open usb",
                    ))
        finally:
            try:
                proc.stdout.close()
            except OSError:
                pass
            rc = proc.wait()
            with self.lock:
                self.proc = None
        if self.cancelled:
            raise InterruptedError("任务已中止")
        if rc != 0:
            if sahara_hint:
                raise RuntimeError(sahara_hint)
            if usb_error and platform.system() == "Windows":
                raise RuntimeError(
                    "Windows 无法通过 WinUSB 打开高通 9008 设备（通常是因为电脑装过刷机匣/QFIL 等传统 9008 串口 COM 驱动，或被其它刷机软件占用）。"
                    "请先关闭刷机匣/QFIL 等软件，直接点上方「一键切换 WinUSB 驱动」（单次授权自动切到高通官方 WinUSB，不删原驱动、免 Zadig）后再点刷入！"
                )
            raise RuntimeError(f"命令执行失败（退出码 {rc}）：{cmd[0]}")

    def cancel(self) -> None:
        with self.lock:
            self.cancelled = True
            proc = self.proc
        if proc is not None:
            try:
                proc.terminate()
            except OSError:
                pass


class WizardController:
    """Thread-safe state & job coordinator for the local GUI server."""

    def __init__(self, work_dir: Path) -> None:
        self.work_dir = work_dir.expanduser().resolve()
        self.state = WizardState.load(self.work_dir)
        self.env = host_tools.detect_host_environment()
        if not self.state.firehose_path:
            fh = host_tools.auto_discover_firehose()
            if fh:
                self.state.firehose_path = str(fh)
        self.jobs: dict[str, JobRecord] = {}
        self.active_job_id: str | None = None
        self.last_inspect: dict[str, Any] | None = None
        self.win_driver_switched_from_com: bool = False
        self.lock = threading.Lock()

    def bootstrap_payload(self) -> dict[str, Any]:
        self.env = host_tools.detect_host_environment()
        win_drv = detect_windows_qcom_driver()
        win_drv["switched_from_com"] = self.win_driver_switched_from_com
        return {
            "env": self.env,
            "win_driver": win_drv,
            "state": asdict(self.state),
            "bundled_key": get_bundled_aosp_key_status(),
            "status_app_available": toolkit.status_app() is not None,
            "mirrors": network.MIRROR_PRESETS,
            "mirror_label": network.mirror_status_label(self.state),
            "release_tag": network.DEFAULT_RELEASE_TAG,
        }

    def update_state(self, patch: dict[str, Any]) -> dict[str, Any]:
        allowed = {
            "slot", "unlocked_bl", "firehose_path", "stock_boot", "gpt_main0",
            "gpt_backup0", "gpt_main4", "fw_dir", "sensors_pack", "disk_img",
            "root_inventory", "tablet_ssh_host", "mirror_mode",
            "custom_mirror_prefix", "proxy_url",
        }
        with self.lock:
            for k, v in patch.items():
                if k in allowed:
                    if k == "custom_mirror_prefix":
                        v = network.normalize_mirror_prefix(str(v))
                    setattr(self.state, k, v)
            self.state.save()
        return asdict(self.state)

    def inspect_files(self, payload: dict[str, Any]) -> dict[str, Any]:
        out: dict[str, Any] = {}
        loader = str(payload.get("firehose_path") or "").strip()
        if loader:
            out["firehose"] = inspect_firehose(Path(loader).expanduser())
        gpt_raw = str(payload.get("gpt_main0") or "").strip()
        if gpt_raw:
            p = Path(gpt_raw).expanduser()
            if p.is_file():
                try:
                    tail = str(payload.get("gpt_backup0") or "").strip()
                    out["gpt"] = backup.inspect_layout(p, Path(tail).expanduser() if tail else None)
                except Exception as exc:
                    out["gpt"] = {"ok": False, "error": str(exc)}
            else:
                out["gpt"] = {"ok": False, "error": f"找不到文件：{p}"}

        gpt4 = str(payload.get("gpt_main4") or "").strip()
        if gpt4:
            try:
                out["lun4"] = backup.inspect_slots(Path(gpt4).expanduser(), payload.get("slot") or self.state.slot)
            except (OSError, ValueError) as exc:
                out["lun4"] = {"ok": False, "error": str(exc)}

        boot_raw = str(payload.get("stock_boot") or "").strip()
        if boot_raw:
            p = Path(boot_raw).expanduser()
            if p.is_file():
                try:
                    rep = backup.inspect_stock_boot(p)
                    content = classify_boot_image_content(p)
                    rescue = None
                    if not content.get("has_android_kernel"):
                        found = find_local_stock_android_boot(self.work_dir, exclude=p)
                        if found:
                            rescue = str(found)
                    out["boot"] = {
                        "ok": True,
                        "route": backup.classify_boot_avb_route(rep),
                        "content": content,
                        "auto_found_stock_boot": rescue,
                    }
                    if out["boot"]["route"].get("needs_oem_resign"):
                        out["oem_resign"] = inspect_files_oem_resign_helper(
                            p,
                            slot=str(payload.get("slot") or self.state.slot or "a"),
                            work_dir=self.work_dir,
                            firehose_path=str(payload.get("firehose_path") or self.state.firehose_path or ""),
                            stock_vbmeta_raw=str(payload.get("stock_vbmeta") or ""),
                            testkey_abl_raw=str(payload.get("testkey_abl") or ""),
                        )
                except Exception as exc:
                    out["boot"] = {"ok": False, "error": str(exc)}
            else:
                out["boot"] = {"ok": False, "error": f"找不到文件：{p}"}

        fw_raw = str(payload.get("fw_dir") or "").strip()
        if fw_raw:
            p = Path(fw_raw).expanduser()
            if p.is_dir():
                res = subprocess.run(
                    [
                        sys.executable,
                        str(SCRIPTS_DIR / "check_firmware_pins.py"),
                        "--fw-root", str(p),
                        "--require-video", "--require-audio",
                    ],
                    capture_output=True,
                    text=True,
                )
                sensors = p / "erhai-sensors.pack"
                if res.returncode == 0:
                    out["fw"] = {"ok": True, "sensors_pack": str(sensors) if sensors.is_file() else ""}
                else:
                    msg = (res.stderr or res.stdout).strip().splitlines()[-1:] or ["固件校验未通过"]
                    out["fw"] = {"ok": False, "error": msg[0]}
            else:
                out["fw"] = {"ok": False, "error": f"找不到目录：{p}"}
        with self.lock:
            self.last_inspect = out
        return out

    def start_job(self, action: str, cfg: dict[str, Any]) -> str:
        uses_loader = action in ("backup_9008", "tablet_installer", "pc_install", "restore_android",
                                 "preview_clean_gpt", "clean_gpt", "preview_clean_slot", "clean_slot",
                                 "preview_reset_boot_guard", "reset_boot_guard",
                                 "preview_repair_shared_data", "repair_shared_data",
                                 "preview_upgrade_stage0", "upgrade_stage0")
        if uses_loader and "firehose_path" in cfg:
            loader = str(cfg.get("firehose_path") or "").strip()
            if loader:
                check_firehose_selection(Path(loader).expanduser(), dry_run=bool(cfg.get("dry_run")))
            cfg = {**cfg, "firehose_path": loader}
        with self.lock:
            if self.active_job_id and self.jobs[self.active_job_id].status == "running":
                raise RuntimeError("当前已有任务正在执行，请等待完成或先点击中止。")
            job_id = uuid.uuid4().hex[:12]
            job = JobRecord(job_id, action, dry_run=bool(cfg.get("dry_run")))
            self.jobs[job_id] = job
            self.active_job_id = job_id

        # Persist user-entered paths into WizardState
        self.update_state({
            "slot": cfg.get("slot", self.state.slot),
            "unlocked_bl": bool(cfg.get("unlocked_bl", self.state.unlocked_bl)),
            "firehose_path": cfg.get("firehose_path", self.state.firehose_path) if uses_loader else self.state.firehose_path,
            "stock_boot": cfg.get("stock_boot", self.state.stock_boot),
            "gpt_main0": cfg.get("gpt_main0", self.state.gpt_main0),
            "gpt_backup0": cfg.get("gpt_backup0", self.state.gpt_backup0),
            "gpt_main4": cfg.get("gpt_main4", self.state.gpt_main4),
            "fw_dir": cfg.get("fw_dir", self.state.fw_dir),
            "sensors_pack": cfg.get("sensors_pack", self.state.sensors_pack),
            "disk_img": cfg.get("disk_img", self.state.disk_img),
            "root_inventory": cfg.get("root_inventory", self.state.root_inventory),
            "tablet_ssh_host": cfg.get("ssh_host", self.state.tablet_ssh_host),
        })

        t = threading.Thread(target=self._run_job_thread, args=(job, cfg), daemon=True)
        t.start()
        return job_id

    def _run_job_thread(self, job: JobRecord, cfg: dict[str, Any]) -> None:
        dry_run = bool(cfg.get("dry_run", False))
        try:
            if job.action == "backup_9008":
                self._exec_backup_9008(job, cfg, dry_run=dry_run)
            elif job.action in ("preview_clean_slot", "clean_slot"):
                self._exec_clean_slot(job, cfg, dry_run=dry_run)
            elif job.action in ("preview_clean_gpt", "clean_gpt"):
                self._exec_clean_gpt(job, cfg, dry_run=dry_run)
            elif job.action in ("preview_reset_boot_guard", "reset_boot_guard"):
                self._exec_reset_boot_guard(job, cfg, dry_run=dry_run)
            elif job.action in ("preview_repair_shared_data", "repair_shared_data"):
                self._exec_repair_shared_data(job, cfg, dry_run=dry_run)
            elif job.action in ("preview_upgrade_stage0", "upgrade_stage0"):
                self._exec_upgrade_stage0(job, cfg, dry_run=dry_run)
            elif job.action == "tablet_installer":
                self._exec_tablet_installer(job, cfg, dry_run=dry_run)
            elif job.action == "pc_install":
                self._exec_pc_install(job, cfg, dry_run=dry_run)
            elif job.action == "update_macos":
                self._exec_update_macos(job, cfg, dry_run=dry_run)
            elif job.action == "restore_android":
                self._exec_restore_android(job, cfg, dry_run=dry_run)
            elif job.action == "sync_toolkit":
                self._exec_sync_toolkit(job, cfg, dry_run=dry_run)
            elif job.action == "blackbox_logs":
                self._exec_blackbox_logs(job, cfg, dry_run=dry_run)
            else:
                raise ValueError(f"未知任务类型：{job.action}")
            job.set_progress(100, "全部步骤已完成")
            job.status = "done"
        except InterruptedError:
            job.status = "cancelled"
        except Exception as exc:
            job.error = str(exc)
            job.log(f"ERROR: {exc}")
            job.status = "error"

    def _require_path(self, raw: str, label: str, *, dry_run: bool, is_dir: bool = False) -> Path:
        if not raw:
            if dry_run:
                return Path(f"/tmp/dry-run-{label}")
            raise ValueError(f"请先指定{label}。")
        p = Path(raw).expanduser().resolve()
        if not dry_run:
            if is_dir and not p.is_dir():
                raise FileNotFoundError(f"找不到{label}目录：{p}")
            if not is_dir and not p.is_file():
                raise FileNotFoundError(f"找不到{label}文件：{p}")
        return p

    def _exec_backup_9008(self, job: JobRecord, cfg: dict[str, Any], *, dry_run: bool) -> None:
        fh = self._require_path(cfg.get("firehose_path", ""), "Firehose 引导文件", dry_run=dry_run)
        slot = cfg.get("slot", "a")
        bdir = backup.read_9008_backup(
            self.state, fh, slot=slot, qdl=_resolve_qdl_executable(), dry_run=dry_run,
            run=job.run_subproc, progress=job.set_progress,
        )
        job.out_dir = str(bdir)
        meta_path = bdir / "backup_meta.json"
        meta = json.loads(meta_path.read_text()) if meta_path.is_file() else {}
        if not dry_run and meta.get("partition_overlap"):
            job.summary = backup.OVERLAP_NOTICE
            job.log(job.summary)
        elif not dry_run and meta.get("lun0_range_error"):
            job.summary = backup.LUN0_RANGE_NOTICE
            job.log(f"{backup.LUN0_RANGE_NOTICE}（原始检测：{meta['lun0_range_error']}）")
        elif not dry_run and meta.get("shared_data_repair"):
            job.shared_data_repair = True
            job.summary = (
                f"已备份当前 {self.state.slot.upper()} 槽和 GPT。检测到旧版 0700 共享分区类型（会导致切安卓崩溃），"
                "可点击下方「一键无损修复旧版共享盘」5 秒修复（原备份未改动）。"
            )
        else:
            job.summary = "已预览只读备份步骤。" if dry_run else f"已备份当前 {self.state.slot.upper()} 槽引导和分区表，文件已填入表单。{bdir}"

    def _exec_clean_slot(self, job: JobRecord, cfg: dict[str, Any], *, dry_run: bool) -> None:
        from elden_wizard import slot_cleanup

        if dry_run:
            job.summary = "预演流程：备份两槽引导和分区表，选择目标，复核设备后清理并回读。"
            job.log(job.summary)
            return
        fh = self._require_path(cfg.get("firehose_path", ""), "Firehose 引导文件", dry_run=False)
        qdl = _resolve_qdl_executable()
        if job.action == "preview_clean_slot":
            folder = backup.new_backup_dir(self.work_dir)
            job.out_dir = str(folder)
            job.set_progress(20, "正在只读备份分区表和 A、B 两槽完整引导…")
            slot_cleanup.read_device(folder, fh, qdl, job.run_subproc)
            job.set_progress(80, "正在识别槽位和引导指向的分区…")
            job.slot_scan = slot_cleanup.inspect_backup(folder)
            job.summary = "已备份两槽引导和分区表。请选择要移除的分区表项或要清空的引导。"
            return

        preview = self.jobs.get(cfg.get("preview_id"))
        if (not preview or preview.action != "preview_clean_slot" or preview.status != "done"
                or not preview.slot_scan or cfg.get("confirm_flash") is not True
                or cfg.get("confirm_erase") is not True):
            raise ValueError("请先检测分区和引导并确认清理范围。")
        numbers = cfg.get("partition_numbers", [])
        if not isinstance(numbers, list) or any(type(number) is not int for number in numbers):
            raise ValueError("分区选择无效，请重新检测。")
        if numbers and cfg.get("confirm_root") is not True:
            raise ValueError("请确认要移除的分区表项。")
        job.out_dir = preview.out_dir
        job.log(f"原始双槽引导和分区表备份：{job.out_dir}")
        job.set_progress(35, "正在核对两槽引导、分区表和写入范围…")
        job.summary = slot_cleanup.execute(
            Path(job.out_dir), preview.slot_scan, cfg.get("target_slot"), numbers,
            config=DEFAULT_CONFIG, qdl=qdl, firehose=fh, run=job.run_subproc,
        )
        if numbers:
            self.update_state({"gpt_main0": "", "gpt_backup0": ""})

    def _exec_clean_gpt(self, job: JobRecord, cfg: dict[str, Any], *, dry_run: bool) -> None:
        import elden_gpt_carve as gpt
        import elden_restore

        if dry_run:
            job.summary = "预演流程：只读备份主表和尾表，核对清理范围，校验写入清单，执行 qdl -n 和回读校验。"
            job.log(job.summary)
            return
        fh = self._require_path(cfg.get("firehose_path", ""), "Firehose 引导文件", dry_run=False)
        qdl = _resolve_qdl_executable()
        if job.action == "preview_clean_gpt":
            folder = backup.new_backup_dir(self.work_dir)
            job.out_dir = str(folder)
            job.log(f"原始分区表诊断备份：{folder}")
            job.set_progress(25, "正在只读备份本机主表和磁盘末尾的尾表…")
            primary, tail = backup.read_lun0_pair(folder, fh, qdl, job.run_subproc)
            job.set_progress(70, "正在核对主尾表、原厂保护区和清理范围…")
            clean = gpt.clean_stock_gpt_pair(primary, tail)
            if clean == (primary, tail):
                raise ValueError("已是完整的原厂 16 分区布局，无需清理。")
            info = gpt.read_lun0_metadata(primary, rebuild_userdata=True)
            extra = sum(p["number"] > 16 for p in info["partitions"])
            job.gpt_digest = hashlib.sha256(primary + tail).hexdigest()
            job.summary = f"本机 {info['sku_guess']}，将重建安卓数据区并移除 {extra} 个额外分区。"
            return

        preview = self.jobs.get(cfg.get("preview_id"))
        if (cfg.get("confirm_flash") is not True or cfg.get("confirm_erase") is not True
                or not preview or preview.action != "preview_clean_gpt" or preview.status != "done"
                or not preview.gpt_digest):
            raise ValueError("请先读取本机分区表，并确认清空数据。")
        folder = Path(preview.out_dir)
        job.out_dir = str(folder)
        primary = (folder / "gpt_main0.bin").read_bytes()
        tail = (folder / "gpt_backup0.bin").read_bytes()
        if hashlib.sha256(primary + tail).hexdigest() != preview.gpt_digest:
            raise ValueError("原始分区表备份已变化，请返回重新读取。")
        job.log(f"原始分区表诊断备份：{folder}")
        job.set_progress(30, "正在重建原厂 16 分区布局并校验写入清单…")
        with tempfile.TemporaryDirectory(dir=self.work_dir, prefix="clean-gpt-") as tmp:
            xml = elden_restore.stage_clean_gpt(Path(tmp), primary, tail)
            job.set_progress(60, "正在预演、重新核对本机分区表并写入回读…")
            elden_restore.execute_plan(
                xml, config=DEFAULT_CONFIG, qdl=qdl, firehose=fh, serial="", flash=True,
                run=job.run_subproc, clean_source=(primary, tail),
            )
        self.update_state({"gpt_main0": "", "gpt_backup0": ""})
        job.summary = (
            "已恢复原厂 16 分区布局，主表和尾表回读一致。平板保留在 9008 模式。"
            "若原为单系统 macOS 引导，请接着走「恢复原厂安卓系统」写回原厂 boot，或直接刷入触控安装器。原始分区表已备份。"
        )

    def _exec_reset_boot_guard(self, job: JobRecord, cfg: dict[str, Any], *, dry_run: bool) -> None:
        import elden_restore

        if dry_run:
            job.summary = "预演流程：只读读取分区表并定位 8 MiB macos_nvram，复核红线，写零重置、SHA-256 回读并自动重启。"
            job.log(job.summary)
            return
        fh = self._require_path(cfg.get("firehose_path", ""), "Firehose 引导文件", dry_run=False)
        qdl = _resolve_qdl_executable()
        if job.action == "preview_reset_boot_guard":
            folder = backup.new_backup_dir(self.work_dir)
            job.out_dir = str(folder)
            job.log(f"启动保护诊断备份：{folder}")
            job.set_progress(25, "正在只读读取本机分区表…")
            primary, tail = backup.read_lun0_pair(folder, fh, qdl, job.run_subproc)
            job.set_progress(55, "正在定位并核验 8 MiB macos_nvram 启动保护分区…")
            meta = elden_restore.inspect_nvram_for_boot_guard_reset(primary, tail)
            job.set_progress(80, "正在只读备份启动保护前 8 KiB 状态槽位…")
            head = elden_restore.read_nvram_head(folder, fh, qdl, meta["start_sector"], job.run_subproc)
            has_records = any(head)
            job.gpt_digest = meta["gpt_digest"]
            state_desc = "检测到启动保护状态记录" if has_records else "前 8 KiB 当前为空（仍可安全全分区清零）"
            job.summary = (
                f"本机 {meta['sku_guess']}，已定位 macos_nvram（LBA {meta['start_sector']}，8 MiB），{state_desc}。"
                "重置仅清零该 8 MiB 计数分区，不触碰原厂保护区、系统盘与个人文件。"
            )
            return

        preview = self.jobs.get(cfg.get("preview_id"))
        if (cfg.get("confirm_flash") is not True
                or not preview or preview.action != "preview_reset_boot_guard" or preview.status != "done"
                or not preview.gpt_digest):
            raise ValueError("请先读取本机分区表并核验启动保护分区。")
        folder = Path(preview.out_dir)
        job.out_dir = str(folder)
        primary = (folder / "gpt_main0.bin").read_bytes()
        tail = (folder / "gpt_backup0.bin").read_bytes()
        if hashlib.sha256(primary + tail).hexdigest() != preview.gpt_digest:
            raise ValueError("原始分区表备份已变化，请返回重新读取。")
        job.log(f"启动保护诊断备份：{folder}")
        job.set_progress(30, "正在生成 8 MiB 全零启动保护重置镜像并校验红线…")
        with tempfile.TemporaryDirectory(dir=self.work_dir, prefix="reset-nvram-") as tmp:
            xml, meta = elden_restore.stage_reset_boot_guard(Path(tmp), primary, tail)
            job.set_progress(60, f"正在复核分区表、清零 macos_nvram（LBA {meta['start_sector']}）并回读校验…")
            elden_restore.execute_plan(
                xml, config=DEFAULT_CONFIG, qdl=qdl, firehose=fh, serial="", flash=True,
                run=job.run_subproc, nvram_source=(primary, tail),
            )
        job.summary = (
            "已完成 macOS 启动保护重置并通过 8 MiB 全零回读校验，平板正在自动重启！"
            "现在开机菜单可直接点选 macOS 进入系统（所有系统与个人文件均完好保留）。"
        )

    def _exec_repair_shared_data(self, job: JobRecord, cfg: dict[str, Any], *, dry_run: bool) -> None:
        import elden_gpt_carve as gpt
        import elden_restore

        if dry_run:
            job.summary = "预演流程：只读备份 LUN0 主尾表，核验是否存在旧版 0700 共享盘，仅改 16 字节类型 GUID 后写回 44 KiB GPT、逐字节回读并自动重启。"
            job.log(job.summary)
            return
        fh = self._require_path(cfg.get("firehose_path", ""), "Firehose 引导文件", dry_run=False)
        qdl = _resolve_qdl_executable()
        if job.action == "preview_repair_shared_data":
            folder = backup.new_backup_dir(self.work_dir)
            job.out_dir = str(folder)
            job.log(f"共享盘修复诊断备份：{folder}")
            job.set_progress(25, "正在只读备份本机 LUN0 主表与尾表…")
            primary, tail = backup.read_lun0_pair(folder, fh, qdl, job.run_subproc)
            job.set_progress(70, "正在核验旧版 0700 shared_data 冲突与原厂保护区…")
            gpt.repair_shared_data_gpt_pair(primary, tail)
            info = gpt.inspect_lun0_gpt(primary)
            shared = next(p for p in info["partitions"] if p["name"] == "shared_data")
            shared_gib = shared["num_sectors"] * gpt.SECTOR_SIZE / (1 << 30)
            job.gpt_digest = hashlib.sha256(primary + tail).hexdigest()
            job.summary = (
                f"本机 {info['sku_guess']}，检测到旧版 0700 共享分区 sda{shared['number']}（shared_data，{shared_gib:.1f} GiB）。"
                "本次仅修正该分区 16 字节 Type GUID 并写回 44 KiB GPT，原厂保护区 sda1..sda15、boot 与双系统数据完全不动，完成后自动重启。"
            )
            return

        preview = self.jobs.get(cfg.get("preview_id"))
        if (cfg.get("confirm_flash") is not True
                or not preview or preview.action != "preview_repair_shared_data" or preview.status != "done"
                or not preview.gpt_digest):
            raise ValueError("请先只读检测本机分区表，确认存在旧版 0700 共享盘后再修复。")
        folder = Path(preview.out_dir)
        job.out_dir = str(folder)
        primary = (folder / "gpt_main0.bin").read_bytes()
        tail = (folder / "gpt_backup0.bin").read_bytes()
        if hashlib.sha256(primary + tail).hexdigest() != preview.gpt_digest:
            raise ValueError("原始分区表备份已变化，请返回重新读取。")
        job.log(f"共享盘修复诊断备份：{folder}")
        job.set_progress(30, "正在生成 44 KiB 修复分区表并校验红线…")
        with tempfile.TemporaryDirectory(dir=self.work_dir, prefix="repair-shared-") as tmp:
            xml = elden_restore.stage_repair_shared_data(Path(tmp), primary, tail)
            job.set_progress(60, "正在空跑校验、写前复核主尾表并写回 44 KiB 修复分区表…")
            elden_restore.execute_plan(
                xml, config=DEFAULT_CONFIG, qdl=qdl, firehose=fh, serial="", flash=True,
                run=job.run_subproc, clean_source=(primary, tail), keep_in_edl=False,
            )
        self.update_state({"gpt_main0": "", "gpt_backup0": ""})
        job.summary = (
            "已完成旧版 0700 共享盘无损修复并通过 44 KiB SHA-256 回读校验，平板正在自动重启！"
            "原厂保护区与双系统数据均完好保留，现在可正常切回安卓不再触发 remoteproc-spss CrashDump。"
        )

    def _exec_upgrade_stage0(self, job: JobRecord, cfg: dict[str, Any], *, dry_run: bool) -> None:
        import elden_restore

        if dry_run:
            job.summary = (
                "预演流程：只读备份 LUN4 与当前活动槽双系统引导，剥离保留原安卓内核并换入最新正式版整套双系统引导，"
                "仅写回单个 96 MiB 活动槽 boot、逐字节回读校验并自动重启。"
            )
            job.log(job.summary)
            return
        fh = self._require_path(cfg.get("firehose_path", ""), "Firehose 引导文件", dry_run=False)
        qdl = _resolve_qdl_executable()
        if job.action == "preview_upgrade_stage0":
            folder = backup.new_backup_dir(self.work_dir)
            job.out_dir = str(folder)
            job.log(f"双系统引导升级备份：{folder}")
            job.set_progress(25, "正在只读备份本机 LUN4、活动槽引导与 Recovery 头信息…")
            snap = elden_restore.read_lun4_boot_and_recovery_head(folder, fh, qdl, job.run_subproc, slot=None)
            job.set_progress(75, "正在体检双系统引导版本、签名模式与 Recovery 类型…")
            info = elden_restore.inspect_boot_for_stage0_upgrade(
                snap["boot_path"],
                recovery_has_no_kernel=snap["recovery_has_no_kernel"],
            )
            preview_meta = {
                "slot": snap["slot"],
                "gpt4_digest": snap["gpt4_digest"],
                "boot_sha256": snap["boot_sha256"],
                "recovery_has_no_kernel": snap["recovery_has_no_kernel"],
                "sealing_mode": info["sealing_mode"],
                "rollback_index": info["rollback_index"],
                "already_up_to_date": info["already_up_to_date"],
            }
            (folder / "stage0_preview.json").write_text(
                json.dumps(preview_meta, ensure_ascii=False, indent=2) + "\n",
                encoding="utf-8",
            )
            job.gpt_digest = snap["gpt4_digest"]
            seal_zh = "锁 BL 绿锁（AOSP testkey）" if info["sealing_mode"] == "avb_rsa4096_locked_bl" else "已解锁 BL（无签名封装）"
            rec_zh = "原厂无内核 Recovery" if snap["recovery_has_no_kernel"] else "第三方自带内核 Recovery"
            state_zh = (
                "当前引导已是新版（包含安卓 Recovery 放行），仍可确认同步最新正式版引导组件"
                if info["already_up_to_date"]
                else "检测到旧版双系统引导（会拦截安卓 Recovery 并弹回菜单），可直接一键无损升级"
            )
            job.summary = (
                f"已备份当前活动槽 {snap['slot'].upper()} 槽引导（{seal_zh}，{rec_zh}）。{state_zh}。"
                "本次仅刷新单个 96 MiB 活动槽 boot 分区，不触碰分区表、安卓数据与 macOS 系统盘。"
            )
            return

        preview = self.jobs.get(cfg.get("preview_id"))
        if (
            cfg.get("confirm_flash") is not True
            or not preview
            or preview.action != "preview_upgrade_stage0"
            or preview.status != "done"
            or not preview.gpt_digest
        ):
            raise ValueError("请先只读检测并备份当前活动槽双系统引导后再执行升级。")
        folder = Path(preview.out_dir)
        job.out_dir = str(folder)
        meta_path = folder / "stage0_preview.json"
        if not meta_path.is_file():
            raise ValueError("缺少预检元数据，请返回重新读取。")
        preview_meta = json.loads(meta_path.read_text(encoding="utf-8"))
        gpt4_path = folder / "gpt_main4.bin"
        gpt4_bak = folder / "gpt_backup4.bin"
        p4 = gpt4_path.read_bytes()
        b4 = gpt4_bak.read_bytes()
        if hashlib.sha256(p4 + b4).hexdigest() != preview.gpt_digest:
            raise ValueError("LUN4 分区表备份已变化，请返回重新读取。")
        slot = str(preview_meta["slot"])
        boot_backup = folder / f"boot_{slot}.img"
        if elden_restore.sha256(boot_backup) != preview_meta["boot_sha256"]:
            raise ValueError("活动槽引导备份已变化，请返回重新读取。")

        job.log(f"双系统引导升级备份：{folder}")
        job.set_progress(20, "正在拉取并校验最新正式版双系统引导组件（约 360 KiB）…")
        rel_tag = str(cfg.get("release_tag") or "").strip() or None
        pb_raw = str(cfg.get("prebuilt_boot") or "").strip()
        pb_path = Path(pb_raw).expanduser().resolve() if pb_raw else None
        arc_path = releases.ensure_prebuilt_boot_archive(
            self.state,
            tag=rel_tag,
            local_dir=pb_path if (pb_path and pb_path.is_dir()) else None,
            boot_archive=pb_path if (pb_path and pb_path.is_file()) else None,
            require_bootconfig_stage0=True,
            dry_run=False,
        )
        sealing_mode = str(preview_meta["sealing_mode"])
        avb_key = (
            keys.ensure_aosp_testkey(self.state, dry_run=False)
            if sealing_mode == "avb_rsa4096_locked_bl"
            else None
        )
        job.set_progress(45, f"正在无损剥离原安卓内核、换入新版引导并重签 boot_{slot}…")
        with tempfile.TemporaryDirectory(dir=self.work_dir, prefix="upgrade-stage0-") as tmp:
            xml, _ = elden_restore.stage_upgrade_stage0(
                Path(tmp),
                slot=slot,
                boot_backup=boot_backup,
                gpt4=gpt4_path,
                prebuilt_boot_archive=arc_path,
                recovery_has_no_kernel=bool(preview_meta["recovery_has_no_kernel"]),
                sealing_mode=sealing_mode,
                avb_key_path=avb_key,
                expected_rollback_index=int(preview_meta["rollback_index"]),
            )
            job.set_progress(70, f"正在空跑校验、复核 LUN4 并刷写回读 96 MiB boot_{slot}…")
            elden_restore.execute_plan(
                xml,
                config=DEFAULT_CONFIG,
                qdl=qdl,
                firehose=fh,
                serial="",
                flash=True,
                run=job.run_subproc,
                gpt4=gpt4_path,
                lun4_source=(p4, b4),
                keep_in_edl=False,
            )
        job.summary = (
            f"已完成 {slot.upper()} 槽双系统引导无损升级并通过 96 MiB SHA-256 回读校验，平板正在自动重启！"
            "原安卓内核与双系统数据完好保留，现在可正常从 Fastboot 进入安卓原厂 Recovery。"
        )

    def _exec_tablet_installer(self, job: JobRecord, cfg: dict[str, Any], *, dry_run: bool) -> None:
        slot = cfg.get("slot", "a")
        unlocked = bool(cfg.get("unlocked_bl", False))
        gpt4 = Path(cfg["gpt_main4"]).expanduser().resolve() if cfg.get("gpt_main4") else None
        raw_fh = str(cfg.get("firehose_path", "") or "").strip()
        fh = self._require_path(raw_fh, "Firehose 引导文件", dry_run=dry_run) if raw_fh else None
        use_9008_unlocked = unlocked and fh is not None

        raw_boot = str(cfg.get("stock_boot", "") or "").strip()
        if unlocked and not raw_boot:
            stock_boot: Path | None = None
        else:
            stock_boot = self._require_path(raw_boot, f"原厂 boot_{slot}.img", dry_run=dry_run)

        if not dry_run and use_9008_unlocked and stock_boot is None and fh is not None:
            qdl_pre = _resolve_qdl_executable()
            if self.env["tools"].get("qdl") or Path(qdl_pre).is_file():
                job.set_progress(10, "步骤 0/4：已解锁 9008 直刷前先只读备份当前安卓 boot，防止覆盖丢失三方/原厂内核…")
                bdir = backup.read_9008_backup(
                    self.state,
                    fh,
                    slot=slot,
                    qdl=qdl_pre,
                    dry_run=False,
                    run=job.run_subproc,
                    progress=lambda pct, msg: job.set_progress(min(18, 10 + pct // 12), msg),
                )
                slot = self.state.slot or slot
                if self.state.stock_boot:
                    stock_boot = Path(self.state.stock_boot).expanduser().resolve()
                if self.state.gpt_main4:
                    gpt4 = Path(self.state.gpt_main4).expanduser().resolve()
                meta_p = bdir / "backup_meta.json"
                if meta_p.is_file():
                    meta = json.loads(meta_p.read_text(encoding="utf-8"))
                    if meta.get("lun0_range_error"):
                        job.log(
                            "检测到 LUN0 存在未展开 userdata / sda16+ 范围异常（原厂 sda1..sda15 完好），"
                            "已安全跳过 LUN0 校验并完整备份当前槽 boot；进入 3K 触控安装器后选「深度清理并全新安装」即可一步修好。"
                        )
                job.log(f"已自动只读备份当前 {slot.upper()} 槽引导至 {bdir}，本次将随身打包保留当前系统内核。")

        if not dry_run and (not unlocked or use_9008_unlocked):
            backup.check_install_backups(slot, gpt4)
        android_seed_boot: Path | None = None
        if not dry_run and stock_boot is not None and stock_boot.is_file():
            boot_cls = backup.classify_boot_image_content(stock_boot)
            boot_kind = boot_cls["kind"]
            if boot_kind == "elden_installer" and boot_cls.get("has_embedded_android_seed"):
                job.log(f"检测到所选镜像为含随身安卓种子的触控安装器，本次重刷将自动幂等继承当前 {slot.upper()} 槽原厂安卓内核。")
            elif boot_kind in ("stock_android", "multiboot_with_android"):
                job.log(f"将把已核验的当前 {slot.upper()} 槽安卓内核压缩随身打包进活动槽安装器镜像（不写入备用槽）。")
            else:
                rescue_boot = find_local_stock_android_boot(self.work_dir, exclude=stock_boot)
                if rescue_boot is not None:
                    android_seed_boot = rescue_boot
                    job.log(
                        f"所选 boot_{slot}.img（{boot_cls.get('label', boot_kind)}）不含安卓内核，已自动关联本地原厂备份 "
                        f"{rescue_boot.name} 随身打包进安装器，避免丢失安卓启动能力。"
                    )
                else:
                    job.log(
                        f"[警告] 所选 boot_{slot}.img（{boot_cls.get('label', boot_kind)}）不含安卓内核且未在本地 backups/ 找到纯原厂备份；"
                        "若需保留安卓双系统，请先改选首次备份的原厂 boot.img 再刷入。"
                    )

        job.set_progress(20, "步骤 1/4：获取并校验平板 3K 触控安装器镜像…")
        installer_img = releases.ensure_on_device_installer_image(self.state, dry_run=dry_run)
        job.log(f"安装器镜像就绪：{installer_img}")

        if unlocked:
            job.set_progress(40, "步骤 2/4：校验内置公开 AOSP 密钥（TB322FC 解锁 BL 同样需要标准 AVB 页脚）…")
            avb_key = keys.ensure_aosp_testkey(self.state, dry_run=dry_run)
            if avb_key:
                job.log(f"已解锁 BL 将补齐标准 AVB 页脚（使用内置公开 AOSP 密钥：{avb_key}）")
        else:
            job.set_progress(40, "步骤 2/4：校验内置公开 AOSP 绿锁密钥…")
            avb_key = keys.ensure_aosp_testkey(self.state, dry_run=dry_run)
            if avb_key:
                job.log(f"使用公开 AOSP 密钥：{avb_key}")

        prep_dir = self.work_dir / f"installer-prep-{slot}"
        needs_oem_resign = False
        if not dry_run and not unlocked and stock_boot is not None and stock_boot.is_file():
            boot_route = backup.require_locked_bl_stock_boot_route(
                stock_boot, slot=slot, allow_oem_resign=True,
            )
            needs_oem_resign = bool(boot_route.get("needs_oem_resign"))

        if needs_oem_resign:
            assert stock_boot is not None
            job.set_progress(55, "步骤 3/4：检测到 ZUXOS .259/.358 联想签名，正在自动生成免降级三分区绿锁替换链…")
            oem_info = inspect_files_oem_resign_helper(
                stock_boot,
                slot=slot,
                work_dir=self.work_dir,
                firehose_path=str(fh) if fh else "",
                stock_vbmeta_raw=str(cfg.get("stock_vbmeta") or ""),
                testkey_abl_raw=str(cfg.get("testkey_abl") or ""),
            )
            if not oem_info["stock_vbmeta"]:
                raise ValueError("未找到本机 vbmeta 备份（请先在步骤 2 执行一次「一键只读备份」，或手动选取 vbmeta_a.img）。")
            if not oem_info["testkey_abl"] or not oem_info["abl_ok"]:
                raise ValueError(oem_info["abl_msg"] or "请先在步骤 2 选取旧版绿锁引导 abl.elf（来自 .073/.096/.138，QQ 群文件可下）。")
            if gpt4 is None or not gpt4.is_file():
                raise ValueError("免降级替换签名链需要 gpt_main4.bin（步骤 2 一键备份会自动生成）。")
            manifest = backup.stage_oem_resign_installer_bundle(
                stock_boot=stock_boot,
                stock_vbmeta=Path(oem_info["stock_vbmeta"]),
                testkey_abl=Path(oem_info["testkey_abl"]),
                avb_key=avb_key,
                installer_img=installer_img,
                gpt4=gpt4,
                out_dir=prep_dir,
                slot=slot,
                log_fn=job.log,
            )
            xml_name = manifest["qdl_xml"]["flash_xml"]
            job.log(f"免降级三分区绿锁替换链生成并通过核验（含回退清单 restore_stock_lun4.xml）：{prep_dir}")
            job.out_dir = str(prep_dir)
        else:
            if use_9008_unlocked:
                job.set_progress(60, "步骤 3/4：为已解锁 BL 生成带标准 AVB 页脚的 96 MB 安装器与单分区刷机清单…")
            elif unlocked:
                job.set_progress(60, "步骤 3/4：生成带标准 AVB 页脚的 96 MB 安装器镜像（未选 9008 引导，不写入平板）…")
            else:
                job.set_progress(60, "步骤 3/4：为触控安装器生成绿锁签名与单分区刷机清单…")
            prep_cmd = commands.build_installer_prep_cmd(
                installer_img=installer_img,
                out_dir=prep_dir,
                stock_boot=stock_boot,
                avb_key=avb_key,
                unlocked_bl=unlocked,
                flash_via_9008=use_9008_unlocked,
                slot=slot,
                gpt4=gpt4,
                seed_inactive_boot=False,
                android_seed_boot=android_seed_boot,
            )
            job.run_subproc(prep_cmd, dry_run=dry_run)

            if unlocked and not use_9008_unlocked:
                signed_unlocked = prep_dir / "elden-installer-unlocked.img"
                job.out_dir = str(prep_dir)
                job.summary = (
                    "未选取高通 9008 引导文件，已为你生成带标准 AVB 页脚的 96 MB 安装器镜像（尚未写入平板）。"
                    "推荐先让平板进入 Fastboot 执行内存启动（不改写原盘、完整保留三方/原厂安卓内核）："
                    f"fastboot boot \"{signed_unlocked}\" ；"
                    "如需向导内一键 6 秒 9008 直刷（会自动先只读备份当前内核），请返回上一步选好 prog_firehose_ddr.elf 并连接 9008"
                    f"（仅在 fastboot boot 不可用且已备份原厂/三方 boot_{slot} 时，才考虑 fastboot flash boot_{slot} \"{signed_unlocked}\" && fastboot reboot）。"
                )
                return

            job.out_dir = str(prep_dir)
            xml_name = f"flash_installer_boot_{slot}.xml"
            job.run_subproc(commands.verify_installer_xml_cmd(prep_dir / xml_name, gpt4), dry_run=dry_run)

        qdl_bin = _resolve_qdl_executable()
        if fh is None or (not self.env["tools"].get("qdl") and not Path(qdl_bin).is_file()):
            job.summary = f"安装器与刷机 XML 已备妥在 {prep_dir}（本机未检测到 qdl 或 Firehose，未执行刷写）。"
            return

        job.set_progress(80, "步骤 4/4：执行 9008 模拟干跑（qdl -n）与 6 秒刷入…")
        fh_arg = _stage_firehose_for_qdl(fh, prep_dir, dry_run=dry_run)
        job.run_subproc([qdl_bin, "-n", "-s", "ufs", fh_arg, xml_name], cwd=prep_dir, dry_run=dry_run)
        if dry_run:
            job.run_subproc([qdl_bin, "-s", "ufs", fh_arg, xml_name], cwd=prep_dir, dry_run=True)
            job.summary = "[预演完成] 全流程参数与命令校验通过，未对平板写入任何数据。"
            return

        if not cfg.get("confirm_flash"):
            job.summary = f"模拟干跑通过！触控安装器与刷机清单保存在：{prep_dir}"
            return

        job.run_subproc([qdl_bin, "-s", "ufs", fh_arg, xml_name], cwd=prep_dir, dry_run=False)
        job.summary = "刷入完成！平板重启约 16 秒后将直接进入 3K 触控安装界面，在屏幕上选择系统组合与比例、连 Wi-Fi 即可全自动完成安装。"

    def _exec_pc_install(self, job: JobRecord, cfg: dict[str, Any], *, dry_run: bool) -> None:
        if not self.env["supported_host"] and not dry_run:
            raise RuntimeError("电脑端全量组装仅支持 Mac 或 Linux/WSL2；Windows 用户请回到第 1 步选择「平板 3K 触控安装器（6 秒刷入）」。")
        missing = list(self.env["missing_pack"])
        if self.env["os"] == "Linux":
            missing.extend(self.env["missing_assemble"])
        if missing and not dry_run:
            raise RuntimeError(f"缺少组装或打包工具 {', '.join(missing)}。请先执行 {self.env['install_hint']}")

        preset = cfg.get("preset", "android-macos")
        is_mb = preset != "macos-only"
        slot = cfg.get("slot", "a")
        unlocked = bool(cfg.get("unlocked_bl", False))
        gpt_main0 = self._require_path(cfg.get("gpt_main0", ""), "gpt_main0.bin", dry_run=dry_run)
        stock_boot = self._require_path(cfg.get("stock_boot", ""), f"boot_{slot}.img", dry_run=dry_run)
        fw_dir = self._require_path(cfg.get("fw_dir", ""), "本机 10 固件目录", dry_run=dry_run, is_dir=True)
        gpt4 = Path(cfg["gpt_main4"]).expanduser().resolve() if cfg.get("gpt_main4") else None
        sensors = Path(cfg["sensors_pack"]).expanduser().resolve() if cfg.get("sensors_pack") else None
        fh = Path(cfg["firehose_path"]).expanduser().resolve() if cfg.get("firehose_path") else None

        if not dry_run:
            tail = Path(cfg["gpt_backup0"]).expanduser() if cfg.get("gpt_backup0") else None
            backup.check_install_backups(slot, gpt4, gpt_main0, tail)
            if not unlocked and stock_boot is not None and stock_boot.is_file():
                backup.require_locked_bl_stock_boot_route(
                    stock_boot, slot=slot, allow_oem_resign=False,
                )
        job.set_progress(10, "步骤 1/6：校验固件与准备预构建包/内置密钥…")
        if not dry_run:
            job.run_subproc([
                sys.executable, str(SCRIPTS_DIR / "check_firmware_pins.py"),
                "--fw-root", str(fw_dir), "--require-video", "--require-audio",
            ])
        prebuilt_dir = releases.ensure_prebuilt_archives(self.state, dry_run=dry_run)
        upstream_dir = upstream.ensure_patched_upstream(self.state, dry_run=dry_run)
        avb_key = None if unlocked else keys.ensure_aosp_testkey(self.state, dry_run=dry_run)

        job.set_progress(25, "步骤 2/6：按自定义比例规划安全分区表…")
        plan_dir = self.work_dir / f"plan-{preset}"
        if not dry_run:
            plan_dir.mkdir(parents=True, exist_ok=True)
        android_gib = int(cfg.get("android_gib", 128)) if is_mb else None
        linux_gib = int(cfg.get("linux_gib", 96)) if preset == "android-linux-macos" else None
        shared_gib = int(cfg.get("shared_gib", 0)) if is_mb else 0

        if is_mb:
            plan_cmd = [
                sys.executable, str(SCRIPTS_DIR / "elden_multiboot.py"), "plan",
                "--preset", preset, "--gpt-main", str(gpt_main0), "--slot", slot, "--out-dir", str(plan_dir),
            ]
            if android_gib is not None:
                plan_cmd.extend(["--android-gib", str(android_gib)])
            if linux_gib is not None:
                plan_cmd.extend(["--linux-gib", str(linux_gib)])
            if shared_gib > 0:
                plan_cmd.extend(["--shared-gib", str(shared_gib)])
            if gpt4:
                plan_cmd.extend(["--gpt4", str(gpt4)])
            job.run_subproc(plan_cmd, dry_run=dry_run)
        else:
            carve_cmd = [
                sys.executable, str(SCRIPTS_DIR / "elden_gpt_carve.py"),
                "--gpt-main", str(gpt_main0), "--userdata-gib", "1", "--slot", slot, "--out-dir", str(plan_dir),
            ]
            if gpt4:
                carve_cmd.extend(["--gpt4", str(gpt4)])
            job.run_subproc(carve_cmd, dry_run=dry_run)

        sku_gb = int(cfg.get("sku_gb", 512))
        disk_size_mib, part_sectors = commands.macos_disk_geometry(plan_dir, sku_gb, dry_run=dry_run)

        job.set_progress(45, "步骤 3/6：组装 macOS 系统盘与 BOOT.BIN…")
        asm_work = self.work_dir / f"assemble-{preset}"
        asm_cmd = commands.build_assemble_cmd(
            host_os=self.env["os"],
            prebuilt_dir=prebuilt_dir,
            upstream_dir=upstream_dir,
            fw_dir=fw_dir,
            work_dir=asm_work,
            profile=self.state.profile,
            disk_size_mib=disk_size_mib,
            sensors_pack=sensors,
            user=cfg.get("mac_user", "y700"),
            password=cfg.get("mac_pass", "123456"),
            gpu_ws_reserve_mib=1024 if str(cfg.get("ram_gb")) == "12" else None,
            use_sudo=False,
            dry_run=dry_run,
        )
        env = network.build_network_env(self.state)
        if self.env["os"] == "Darwin" and not dry_run and os.geteuid() != 0:
            asm_work.mkdir(parents=True, exist_ok=True)
            asm_cmd = macos_assembly_command(asm_cmd, env)
        job.run_subproc(asm_cmd, env=env, dry_run=dry_run)

        if not dry_run:
            self.state.record_assembly(asm_work)
        disk_img = asm_work / "volumes/disk.img"
        boot_bin = asm_work / "release/BOOT.BIN"
        raw_esp_boot = asm_work / "release/boot-elden-esp-raw.img"
        unixnu_efi = asm_work / "out/UniXNU.efi"

        job.set_progress(68, "步骤 4/6：打包 Stage 2B 稀疏镜像与多系统引导…")
        sparse_dir = self.work_dir / f"stage2b-{preset}"
        s2b_cmd = commands.build_stage2b_cmd(
            work_dir=sparse_dir,
            boot_bin=boot_bin,
            unixnu_efi=unixnu_efi,
            profile=self.state.profile,
            disk_img=disk_img,
            partition_sectors=part_sectors,
            raw_esp_boot=None if is_mb else raw_esp_boot,
            stock_boot=None if is_mb else stock_boot,
            avb_key=None if is_mb else avb_key,
            unlocked_bl=unlocked,
            sensors_pack=sensors,
        )
        job.run_subproc(s2b_cmd, dry_run=dry_run)

        if is_mb:
            bundle_dir = self.work_dir / f"bundle-{preset}"
            touch_fw = next((c for c in (fw_dir / "novatek_ts_csot_3k_fw.bin", fw_dir / "novatek/novatek_ts_csot_3k_fw.bin") if c.is_file()), None)
            mb_cmd = commands.build_multiboot_stage_cmd(
                preset=preset,
                gpt_main0=gpt_main0,
                prebuilt_boot_archive=prebuilt_dir / "elden-prebuilt-boot.tar.zst",
                out_dir=bundle_dir,
                android_boot=stock_boot,
                avb_key=avb_key,
                unlocked_bl=unlocked,
                boot_bin=boot_bin,
                identity_bin=sparse_dir / "IDENTITY.BIN",
                sensors_pack=sensors,
                touch_fw=touch_fw,
                android_gib=android_gib,
                linux_gib=linux_gib,
                shared_gib=shared_gib,
                slot=slot,
                gpt4=gpt4,
                lang="zh",
                build_esp_fat=True,
            )
            if not dry_run:
                commands.copy_multiboot_store(sparse_dir, bundle_dir)
            job.run_subproc(mb_cmd, dry_run=dry_run)
            flash_xmls = ["flash_gpt0_multiboot.xml", "flash_stage2b_multiboot.xml"]
            if preset == "android-linux-macos" and cfg.get("include_linux_rootfs", True):
                job.set_progress(80, "步骤 5/6：注入本机固件并打包 Linux 直刷镜像…")
                linux_arc = releases.ensure_linux_prebuilt_archive(self.state, dry_run=dry_run)
                if dry_run:
                    job.log(f"[预演] 将打包 Linux 镜像：{linux_arc} -> {bundle_dir / 'linux_rootfs.sparse'}")
                else:
                    from multiboot.linux_packager import build_linux_ext4_sparse  # noqa: E402
                    lay_mb = json.loads((bundle_dir / "layout_summary.json").read_text(encoding="utf-8"))
                    lin_part = lay_mb["by_name"]["linux_rootfs"]
                    build_linux_ext4_sparse(
                        archive_path=linux_arc,
                        partition_sectors=int(lin_part["num_sectors"]),
                        out_sparse=bundle_dir / "linux_rootfs.sparse",
                        work_dir=self.work_dir / f"linux-stage-{preset}",
                        partlabel=str(lin_part["name"]),
                        fw_dir=fw_dir,
                        downloads_dir=self.work_dir / "downloads",
                        config_path=DEFAULT_CONFIG,
                        wizard_state=self.state,
                        allow_public_fallback=self.state.mirror_mode != "offline",
                    )
                flash_xmls.append("flash_linux_rootfs.xml")
            job.run_subproc(
                [sys.executable, str(SCRIPTS_DIR / "elden_multiboot.py"), "doctor", "--bundle", str(bundle_dir), "--require-user-payloads"],
                dry_run=dry_run,
            )
        else:
            bundle_dir = sparse_dir
            flash_xmls = commands.stage_single_os_bundle(plan_dir, bundle_dir, gpt4=gpt4, dry_run=dry_run, run=job.run_subproc)

        job.out_dir = str(bundle_dir)
        job.set_progress(90, "步骤 6/6：执行 9008 模拟干跑与刷写…")
        if fh is None or not self.env["tools"].get("qdl"):
            job.summary = f"离线刷机包已打包并通过体检：{bundle_dir}（本机未检测到 qdl 或 Firehose）。"
            return

        qdl = _resolve_qdl_executable()
        loader = _stage_firehose_for_qdl(fh, bundle_dir, dry_run=dry_run)
        job.run_subproc([qdl, "-n", "-s", "ufs", loader, *flash_xmls], cwd=bundle_dir, dry_run=dry_run)
        if dry_run or not cfg.get("confirm_flash"):
            job.run_subproc([qdl, "-s", "ufs", loader, *flash_xmls], cwd=bundle_dir, dry_run=True)
            job.summary = f"[预演完成] 全量打包与干跑命令校验通过，输出目录：{bundle_dir}"
            return

        job.run_subproc([qdl, "-s", "ufs", loader, *flash_xmls], cwd=bundle_dir, dry_run=False)
        job.summary = f"全部系统刷写完成！平板将自动重启进入新系统（刷机包留存于 {bundle_dir}）。"
        if is_mb:
            job.summary += (
                "安卓分区缩小后，首次进入安卓前请先在原厂 Recovery 执行 Wipe data/factory reset"
                "（若卡安卓动画或盲按按键失败，可先开机进 macOS 执行 sudo /usr/local/bin/boot-switch next fastboot && sudo reboot 进入 Fastboot，"
                "再用音量键选 Recovery mode 并按电源键确认；若旧版双系统引导将 Recovery 弹回开机菜单，参见手册 §7.6.1 保留 macOS 仅临时刷回原厂 boot 完成双清）。"
            )

    def _exec_update_macos(self, job: JobRecord, cfg: dict[str, Any], *, dry_run: bool) -> None:
        fw_dir = self._require_path(cfg.get("fw_dir", ""), "本机固件目录", dry_run=dry_run, is_dir=True)
        disk_img = self._require_path(cfg.get("disk_img", ""), "缓存 disk.img", dry_run=dry_run)
        root_inv = self._require_path(cfg.get("root_inventory", ""), "root-inventory.json", dry_run=dry_run)

        boot_bin = updates.assemble_update(
            self.state, host_os=self.env["os"], fw_dir=fw_dir, disk_img=disk_img,
            root_inventory=root_inv, run=job.run_subproc, dry_run=dry_run, progress=job.set_progress,
        )
        job.out_dir = str(boot_bin.parent)
        channel = cfg.get("ota_channel", "ssh")
        if channel == "local_only":
            job.summary = f"预演输出路径：{boot_bin}" if dry_run else f"新版 BOOT.BIN 已通过体检：{boot_bin}"
            return

        job.set_progress(85, "向平板传输 BOOT.BIN 并执行更新…")
        updates.push_update(
            self.state, boot_bin, channel=channel, host=cfg.get("ssh_host") or self.state.tablet_ssh_host,
            reboot=cfg.get("ota_reboot", True), run=job.run_subproc, dry_run=dry_run,
        )
        job.summary = "OTA 更新预演完成。" if dry_run else "无损 OTA 更新完成，旧版已保留为 BOOT.PREV.BIN。"

    def _exec_restore_android(self, job: JobRecord, cfg: dict[str, Any], *, dry_run: bool) -> None:
        slot = cfg.get("slot", "a")
        stock_boot = self._require_path(cfg.get("stock_boot", ""), f"原厂 boot_{slot}.img", dry_run=dry_run)
        restore_gpt = bool(cfg.get("restore_gpt", True))
        gpt_main0 = self._require_path(cfg.get("gpt_main0", ""), "gpt_main0.bin", dry_run=dry_run) if restore_gpt else None
        gpt_bak0 = Path(cfg["gpt_backup0"]).expanduser().resolve() if (restore_gpt and cfg.get("gpt_backup0")) else None
        gpt4 = Path(cfg["gpt_main4"]).expanduser().resolve() if cfg.get("gpt_main4") else None
        fh = self._require_path(cfg.get("firehose_path", ""), "Firehose 引导文件", dry_run=dry_run)

        self._exec_restore_android_python(
            job,
            slot=slot,
            stock_boot=stock_boot,
            restore_gpt=restore_gpt,
            gpt_main0=gpt_main0,
            gpt_bak0=gpt_bak0,
            gpt4=gpt4,
            fh=fh,
            dry_run=dry_run,
            confirm_flash=bool(cfg.get("confirm_flash")),
        )

    def _exec_restore_android_python(
        self,
        job: JobRecord,
        *,
        slot: str,
        stock_boot: Path,
        restore_gpt: bool,
        gpt_main0: Path | None,
        gpt_bak0: Path | None,
        gpt4: Path | None,
        fh: Path,
        dry_run: bool,
        confirm_flash: bool,
    ) -> None:
        import elden_restore

        if dry_run and not stock_boot.is_file():
            job.log(f"[预演] 校验 boot_{slot} 和所选分区表，执行 qdl -n")
            job.summary = "已预览还原步骤。"
            return
        confirm_flash = confirm_flash and not dry_run
        if restore_gpt and gpt_main0 is None:
            raise ValueError("还原分区表需要 gpt_main0.bin")
        job.set_progress(25, "正在校验原厂引导和分区表…")
        with tempfile.TemporaryDirectory(dir=self.work_dir, prefix="restore-") as tmp:
            xml = elden_restore.stage_plan(Path(tmp), slot, stock_boot, gpt4, gpt_main0, gpt_bak0)
            boot = xml.parent / f"boot_{slot}.img"
            elden_restore.verify_stock_boot(boot, DEFAULT_CONFIG, None, None, job.run_subproc)
            job.set_progress(55, "正在校验写入清单并预演还原…")
            elden_restore.execute_plan(
                xml, config=DEFAULT_CONFIG, qdl=_resolve_qdl_executable(), firehose=fh,
                serial="", flash=confirm_flash, run=job.run_subproc, gpt4=gpt4,
            )
        if confirm_flash:
            job.summary = "所选分区已还原，回读 SHA-256 校验通过。"
        else:
            job.summary = "所选分区已通过文件校验和 9008 预演。"

    def _exec_sync_toolkit(self, job: JobRecord, cfg: dict[str, Any], *, dry_run: bool) -> None:
        host = cfg.get("ssh_host") or self.state.tablet_ssh_host
        job.set_progress(35, "同步 EldenStatus.app 到平板…")
        toolkit.sync_status(host, run=job.run_subproc, dry_run=dry_run)
        job.summary = "状态中心同步预演完成。" if dry_run else f"已将状态中心同步至 {host}。"

    def _exec_blackbox_logs(self, job: JobRecord, cfg: dict[str, Any], *, dry_run: bool) -> None:
        host = cfg.get("ssh_host") or self.state.tablet_ssh_host
        out_dir = Path.home() / "Desktop" / f"elden-blackbox-{time.strftime('%Y%m%d-%H%M%S')}"
        job.set_progress(30, "步骤 1/3：上传日志采集脚本到平板…")
        try:
            job.run_subproc(["scp", "-q", str(SCRIPTS_DIR / "collect_blackbox_logs.sh"), f"{host}:/tmp/collect_blackbox_logs.sh"], dry_run=dry_run)
        except RuntimeError as exc:
            raise RuntimeError(
                f"无法通过 SSH 连接平板（{host}）。「拉取黑匣子日志」仅用于已装好 macOS 且平板开机连上同一 Wi-Fi 后排错；"
                "如果你当前正在 9008 刷机或尚未装好 macOS，无需使用此功能，请点左下角「返回上一步」继续刷机。"
                f"（原始错误：{exc}）"
            ) from exc
        job.set_progress(65, "步骤 2/3：在平板上打包黑匣子排错日志…")
        job.run_subproc(["ssh", host, "sudo bash /tmp/collect_blackbox_logs.sh /tmp/elden-blackbox.tar.gz"], dry_run=dry_run)
        if not dry_run:
            out_dir.mkdir(parents=True, exist_ok=True)
        job.set_progress(90, "步骤 3/3：拉回日志压缩包到桌面…")
        job.run_subproc(["scp", "-q", f"{host}:/tmp/elden-blackbox.tar.gz", str(out_dir / "elden-blackbox.tar.gz")], dry_run=dry_run)
        job.out_dir = str(out_dir)
        job.summary = f"黑匣子排错日志已保存到：{out_dir / 'elden-blackbox.tar.gz'}"


# ---------------------------------------------------------------------------
# Localhost-only HTTP Server with CSRF Token & Origin Check
# ---------------------------------------------------------------------------

def create_gui_server(
    *,
    work_dir: Path,
    host: str = "127.0.0.1",
    port: int = 0,
    session_token: str | None = None,
) -> tuple[ThreadingHTTPServer, str, WizardController]:
    """Create a bound localhost ThreadingHTTPServer ready to serve the graphical wizard."""
    token = session_token or secrets.token_urlsafe(32)
    ctrl = WizardController(work_dir)
    html_bytes = render_gui_html(session_token=token, release_tag=network.DEFAULT_RELEASE_TAG).encode("utf-8")

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: Any) -> None:  # quiet stdout
            return

        def _send_json(self, obj: Any, status: int = HTTPStatus.OK) -> None:
            raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def _check_csrf_and_origin(self) -> bool:
            if self.headers.get("X-Elden-Token") != token:
                self._send_json({"error": "Invalid or missing X-Elden-Token"}, HTTPStatus.FORBIDDEN)
                return False
            origin = self.headers.get("Origin")
            if origin:
                parsed = urlparse(origin)
                if parsed.hostname not in ("127.0.0.1", "localhost"):
                    self._send_json({"error": "Cross-origin request blocked"}, HTTPStatus.FORBIDDEN)
                    return False
            return True

        def _read_json_body(self) -> dict[str, Any]:
            length = int(self.headers.get("Content-Length") or 0)
            if length <= 0 or length > 2 * 1024 * 1024:
                return {}
            raw = self.rfile.read(length)
            return json.loads(raw.decode("utf-8"))

        def do_GET(self) -> None:
            parsed = urlparse(self.path)
            if parsed.path in ("/", "/index.html"):
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(html_bytes)))
                self.end_headers()
                self.wfile.write(html_bytes)
                return
            if parsed.path == "/api/bootstrap":
                self._send_json(ctrl.bootstrap_payload())
                return
            if parsed.path == "/api/edl":
                self._send_json(detect_9008_device())
                return
            if parsed.path == "/api/monitor":
                if self.headers.get("X-Elden-Monitor") != "1" or self.headers.get("Origin"):
                    self._send_json({"error": "Local monitor only"}, HTTPStatus.FORBIDDEN)
                    return
                with ctrl.lock:
                    job = ctrl.jobs.get(ctrl.active_job_id)
                if job is None:
                    self._send_json({"source": "wizard", "status": "idle"})
                    return
                qs = parse_qs(parsed.query)
                try:
                    since = max(0, int(qs.get("since", ["0"])[0]))
                except ValueError:
                    self._send_json({"error": "invalid cursor"}, HTTPStatus.BAD_REQUEST)
                    return
                if qs.get("id", [""])[0] != job.job_id:
                    since = 0
                self._send_json(monitor.job_snapshot(job, since))
                return
            if parsed.path == "/api/ai-report":
                if not self._check_csrf_and_origin():
                    return
                with ctrl.lock:
                    job = ctrl.jobs.get(ctrl.active_job_id)
                    last_inspect = ctrl.last_inspect
                job_snap = monitor.job_snapshot(job, 0) if job is not None else {"source": "wizard", "status": "idle"}
                self._send_json(
                    monitor.build_ai_diagnostic_prompt(
                        ctrl.work_dir,
                        host_env=ctrl.env,
                        job=job_snap,
                        ui_inspect=last_inspect,
                        release_tag=network.DEFAULT_RELEASE_TAG,
                    )
                )
                return
            if parsed.path == "/api/job/status":
                qs = parse_qs(parsed.query)
                jid = (qs.get("id") or [""])[0]
                since = int((qs.get("since") or ["0"])[0])
                job = ctrl.jobs.get(jid)
                if job is None:
                    self._send_json({"error": "Job not found"}, HTTPStatus.NOT_FOUND)
                    return
                with job.lock:
                    slice_lines = job.lines[max(0, since - job.log_offset):]
                    next_idx = job.log_offset + len(job.lines)
                    payload = {
                        "job_id": job.job_id,
                        "status": job.status,
                        "step_label": job.step_label,
                        "percent": job.percent,
                        "lines": slice_lines,
                        "next_idx": next_idx,
                        "summary": job.summary,
                        "slot_scan": job.slot_scan,
                        "shared_data_repair": job.shared_data_repair,
                        "error": job.error,
                        "out_dir": job.out_dir,
                    }
                self._send_json(payload)
                return
            self._send_json({"error": "Not found"}, HTTPStatus.NOT_FOUND)

        def do_POST(self) -> None:
            if not self._check_csrf_and_origin():
                return
            parsed = urlparse(self.path)
            try:
                body = self._read_json_body()
                if parsed.path == "/api/state":
                    self._send_json({"state": ctrl.update_state(body)})
                    return
                if parsed.path == "/api/pick-path":
                    self._send_json(open_native_path_picker(str(body.get("kind", "file"))))
                    return
                if parsed.path == "/api/inspect":
                    self._send_json(ctrl.inspect_files(body))
                    return
                if parsed.path == "/api/scan-rom-dir":
                    res = scan_rom_directory(
                        Path(str(body.get("path", ""))),
                        slot=str(body.get("slot", ctrl.state.slot or "a")),
                    )
                    if res["found"]:
                        ctrl.update_state(res["found"])
                    self._send_json(res)
                    return
                if parsed.path == "/api/layout-preview":
                    res = compute_layout_preview(
                        sku_gb=int(body.get("sku_gb", 512)),
                        preset=str(body.get("preset", "android-macos")),
                        android_gib=int(body.get("android_gib", 128)),
                        linux_gib=int(body.get("linux_gib", 96)),
                        shared_gib=int(body.get("shared_gib", 0)),
                    )
                    self._send_json(res)
                    return
                if parsed.path == "/api/probe-mirrors":
                    results = network.probe_mirrors(
                        custom_prefix=str(body.get("custom_prefix", "")),
                        proxy_url=str(body.get("proxy_url", "")),
                    )
                    fastest = next((r["mode"] for r in results if r.get("ok")), None)
                    self._send_json({"results": results, "fastest": fastest})
                    return
                if parsed.path == "/api/job/start":
                    jid = ctrl.start_job(str(body.get("action", "")), dict(body.get("config") or {}))
                    self._send_json({"job_id": jid})
                    return
                if parsed.path == "/api/job/cancel":
                    jid = str(body.get("job_id", ""))
                    job = ctrl.jobs.get(jid)
                    if job:
                        job.cancel()
                    self._send_json({"ok": True})
                    return
                if parsed.path == "/api/open-folder":
                    ok = open_folder_in_os(str(body.get("path", "")))
                    self._send_json({"ok": ok})
                    return
                if parsed.path == "/api/install-win-driver":
                    res = install_windows_qcom_driver()
                    if res.get("switched_from_com"):
                        ctrl.win_driver_switched_from_com = True
                    self._send_json(res)
                    return
                if parsed.path == "/api/revert-win-driver":
                    res = revert_windows_qcom_driver(allow_without_named_inf=ctrl.win_driver_switched_from_com)
                    ctrl.win_driver_switched_from_com = False
                    self._send_json(res)
                    return
                if parsed.path == "/api/clean-cache":
                    res = clean_wizard_cache(ctrl.work_dir)
                    # Clear stale cached artifact pointers in WizardState while keeping backups intact
                    ctrl.state.installer_img_path = ""
                    ctrl.state.prebuilt_dir = ""
                    ctrl.state.linux_prebuilt_dir = ""
                    ctrl.state.upstream_dir = ""
                    ctrl.state.save()
                    self._send_json(res)
                    return
                self._send_json({"error": "Not found"}, HTTPStatus.NOT_FOUND)
            except Exception as exc:
                self._send_json({"error": str(exc)}, HTTPStatus.BAD_REQUEST)

    httpd = ThreadingHTTPServer((host, port), Handler)
    return httpd, token, ctrl


def open_app_window(url: str) -> bool:
    """Try to open a clean chromeless desktop app window (Edge/Chrome --app), else fallback to default browser."""
    sys_name = platform.system()
    candidates: list[str] = []
    if sys_name == "Windows":
        for p in (
            r"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
            r"C:\Program Files\Microsoft\Edge\Application\msedge.exe",
            r"C:\Program Files\Google\Chrome\Application\chrome.exe",
            r"C:\Program Files (x86)\Google\Chrome\Application\chrome.exe",
        ):
            if Path(p).is_file():
                candidates.append(p)
        for name in ("msedge", "chrome"):
            w = shutil.which(name)
            if w and w not in candidates:
                candidates.append(w)
    elif sys_name == "Linux":
        for name in ("google-chrome", "chromium", "chromium-browser", "microsoft-edge"):
            w = shutil.which(name)
            if w:
                candidates.append(w)
    elif sys_name == "Darwin":
        for p in (
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
        ):
            if Path(p).is_file():
                candidates.append(p)

    for exe in candidates:
        try:
            subprocess.Popen(
                [exe, f"--app={url}", "--window-size=1080,740"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            return True
        except OSError:
            continue
    return webbrowser.open(url)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="联想拯救者 Y700 四代图形化分步安装向导")
    ap.add_argument("--work-dir", type=Path, default=Path(os.environ.get("ELDEN_WIZARD_WORK", str(DEFAULT_WORK_ROOT))))
    ap.add_argument("--port", type=int, default=0, help="指定本地监听端口（默认自动选择空闲端口）")
    ap.add_argument("--no-browser", action="store_true", help="仅打印地址，不自动打开浏览器")
    ap.add_argument("--ready-line", action="store_true", help="为原生窗口壳输出单行就绪握手 ELDEN_GUI_READY <url>")
    ap.add_argument("--app-window", action="store_true", help="优先以无地址栏独立应用窗口打开（Edge/Chrome --app 模式）")
    args = ap.parse_args(argv)

    httpd, _token, _ctrl = create_gui_server(work_dir=args.work_dir, port=args.port)
    actual_port = httpd.server_address[1]
    url = f"http://127.0.0.1:{actual_port}/"
    with monitor.advertise(_ctrl.work_dir, actual_port):
        return _serve_gui(httpd, args, url)


def _serve_gui(httpd: ThreadingHTTPServer, args: argparse.Namespace, url: str) -> int:
    if args.ready_line:
        parent_pid = os.getppid()
        def _watch_parent() -> None:
            while True:
                time.sleep(1.0)
                if os.getppid() != parent_pid:
                    httpd.shutdown()
                    return
        threading.Thread(target=_watch_parent, daemon=True).start()
        print(f"ELDEN_GUI_READY {url}", flush=True)
    else:
        print("=" * 64)
        print("  联想拯救者 Y700 四代 · 图形化安装向导已启动")
        print(f"  打开地址：{url}")
        print("  （保持本窗口开启；安装完成后按 Ctrl+C 关闭）")
        print("=" * 64, flush=True)
    if not args.no_browser:
        opener = (lambda: open_app_window(url)) if args.app_window else (lambda: webbrowser.open(url))
        threading.Timer(0.30, opener).start()
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        if not args.ready_line:
            print("\n已关闭图形化向导。")
    finally:
        httpd.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
