#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""平板本机脱离电脑一键自更新工具（elden-self-update）。

直接运行在平板的原生 macOS 27.3 上，无需连接电脑、无需 9008、无需 21 GB disk.img：
  1. 自动从本机已挂载的 /Library/Firmware/ 读取 10 个 TB322FC 专有固件（零重新提取）；
  2. 自动从 macos_esp 只读导出 EFI/DARWIN/scan/{disk.json,root-inventory.json,apple.trustcache}
     （或复用本地缓存 ~/Library/Caches/EldenSelfUpdate/scan/）；
  3. 通过官网镜像 / 加速源 / 代理 / 直连拉取最新 Release 预编译包并校验；
  4. 调用 scripts/elden-assemble-macos.py --existing-disk-json 无盘本地重拼新 BOOT.BIN（约 30 秒）；
  5. 调用 sudo elden-ota apply（及可选 apply-uefi 同步升级 3K 触控选单）原子写入并保留
     BOOT.PREV.BIN 自动回滚槽位。
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
from typing import Any
import urllib.request

# Auto-add built-in / Homebrew bin paths and transparently re-exec with built-in Python 3.14
# (bundles stdlib tomllib + compression.zstd, ZERO Homebrew / ZERO zstd CLI / ZERO Xcode CLT!).
_EXTRA_BINS = ("/opt/elden/bin", "/opt/elden/python/bin", "/opt/homebrew/bin", "/usr/local/bin")
_CUR_PATH = os.environ.get("PATH", "").split(":")
for _b in reversed(_EXTRA_BINS):
    if os.path.isdir(_b) and _b not in _CUR_PATH:
        _CUR_PATH.insert(0, _b)
os.environ["PATH"] = ":".join(_CUR_PATH)


SCRIPT_PATH = Path(__file__).resolve()
_ENV_REPO = os.environ.get("ELDEN_REPO_ROOT")
REPO_ROOT = Path(_ENV_REPO).resolve() if _ENV_REPO else SCRIPT_PATH.parents[2]
SCRIPTS_DIR = REPO_ROOT / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

from elden_wizard import console, network, releases, tablet_downloads, upstream  # noqa: E402
from elden_wizard.state import DEFAULT_PROFILE, WizardState  # noqa: E402

DEFAULT_SELF_UPDATE_MIRROR = "ghproxy_org"
DEFAULT_CACHE_ROOT = Path.home() / "Library/Caches/EldenSelfUpdate"
TABLET_FIRMWARE_ROOT = Path("/Library/Firmware")
ELDEN_OTA_BIN = Path("/usr/local/bin/elden-ota")
RUNNING_SUMS = Path("/opt/erhai/share/elden/PREBUILT-SHA256SUMS")
OTA_RECEIPT = Path("/Library/Application Support/org.elden.Toolbox/Receipts/ota.json")

# Expected relative paths inside macOS tablet /Library/Firmware/
TABLET_FW_LAYOUT: dict[str, tuple[str, ...]] = {
    "gen80000_zap.mbn": ("Adreno830/gen80000_zap.mbn", "gen80000_zap.mbn"),
    "vpu35_4v.mbn": ("Sm8750Video-elden/vpu35_4v.mbn", "vpu35_4v.mbn"),
    "novatek_ts_csot_3k_fw.bin": ("novatek/novatek_ts_csot_3k_fw.bin", "novatek_ts_csot_3k_fw.bin"),
    "aw882xx_acf.bin": ("EldenAudio/aw882xx_acf.bin", "aw882xx_acf.bin"),
    "amss20.bin": ("WCN7860/amss20.bin", "amss20.bin"),
    "phy_ucode20.elf": ("WCN7860/phy_ucode20.elf", "phy_ucode20.elf"),
    "aux_ucode20.elf": ("WCN7860/aux_ucode20.elf", "aux_ucode20.elf"),
    "bdwlan.elf": ("WCN7860/bdwlan.elf", "bdwlan.elf"),
    "regdb.bin": ("WCN7860/regdb.bin", "regdb.bin"),
    "qdss_trace_config_v2.cfg": ("WCN7860/qdss_trace_config_v2.cfg", "qdss_trace_config_v2.cfg"),
}


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def shngseed2_prefix(total_bytes: int) -> str:
    return hashlib.sha256(b"SHNGSEED2" + struct.pack("<Q", total_bytes)).hexdigest()[:8]


def probe_live_tablet_root_disk() -> dict[str, Any] | None:
    """When running on a live TB322FC macOS tablet (NativeRamBlock), read exact sda19 size_mib, root UUID & store seed."""
    if sys.platform != "darwin":
        return None
    try:
        io_chk = subprocess.run(
            ["/usr/sbin/ioreg", "-r", "-c", "NativeRamBlock", "-d", "1"],
            capture_output=True,
            text=True,
            timeout=5,
        )
        if io_chk.returncode != 0 or "NativeRamBlock" not in io_chk.stdout:
            return None
        root = plistlib.loads(subprocess.check_output(["/usr/sbin/diskutil", "info", "-plist", "/"], timeout=10))
        cont = root["ParentWholeDisk"]
        apfs = plistlib.loads(subprocess.check_output(["/usr/sbin/diskutil", "apfs", "list", "-plist"], timeout=10))
        store_dev = next(
            c["DesignatedPhysicalStore"] for c in apfs.get("Containers", []) if c.get("ContainerReference") == cont
        )
        store_info = plistlib.loads(subprocess.check_output(["/usr/sbin/diskutil", "info", "-plist", store_dev], timeout=10))
        whole_dev = store_info["ParentWholeDisk"]
        whole_info = plistlib.loads(subprocess.check_output(["/usr/sbin/diskutil", "info", "-plist", whole_dev], timeout=10))
        total_bytes = int(whole_info["TotalSize"])
        if total_bytes <= 0 or total_bytes % (1 << 20) != 0:
            return None
        size_mib = total_bytes // (1 << 20)
        return {
            "whole_disk": whole_dev,
            "total_bytes": total_bytes,
            "size_mib": size_mib,
            "root_uuid": str(root["VolumeUUID"]).upper(),
            "seed": shngseed2_prefix(total_bytes),
        }
    except Exception:
        return None


def calibrate_scan_dir_for_live_tablet(
    scan_dir: Path,
    out_dir: Path,
    live_disk: dict[str, Any],
) -> Path:
    """Verify root VolumeUUID and auto-calibrate disk.json size_mib to match this tablet's live sda19 store seed."""
    dj_src = scan_dir / "disk.json"
    layout = json.loads(dj_src.read_text(encoding="utf-8"))
    vols = layout.get("main", {}).get("volumes", [])
    json_root_uuid = next((str(v.get("uuid", "")).upper() for v in vols if v.get("role") == 1), "")
    live_uuid = str(live_disk["root_uuid"]).upper()
    if live_uuid and json_root_uuid != live_uuid:
        raise ValueError(
            f"ROOT VOLUME UUID MISMATCH: scan/disk.json has System UUID {json_root_uuid}, "
            f"but live tablet '/' has {live_uuid}. Refusing to assemble an unbootable BOOT.BIN."
        )

    want_bytes = int(live_disk["total_bytes"])
    # Also repair scans written by the old updater with main ending at the disk boundary.
    from elden_gpt_carve import set_scan_disk_size
    if not set_scan_disk_size(layout, want_bytes):
        return scan_dir

    print(console.c_yellow(f"  [自动校准] 已按本机磁盘布局更新扫描记录，整盘 {want_bytes >> 20} MiB。"))
    out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / "disk.json").write_text(json.dumps(layout, indent=2) + "\n", encoding="utf-8")
    for fname in ("root-inventory.json", "apple.trustcache"):
        src_f = scan_dir / fname
        dst_f = out_dir / fname
        if src_f.resolve() == dst_f.resolve():
            continue
        if src_f.is_file():
            shutil.copy2(src_f, dst_f)
        else:
            dst_f.unlink(missing_ok=True)
    return out_dir


def extract_boot_bin_data_seed_bytes(boot_bin: Path) -> int | None:
    """Parse first DBRDISK1 stream logical byte size from an assembled BOOT.BIN."""
    with boot_bin.open("rb") as f:
        hdr = f.read(16)
        if len(hdr) < 16:
            return None
        kc_len, adt_len, seed_proj_len, trust_len = struct.unpack("<4I", hdr)
        total = boot_bin.stat().st_size
        if kc_len == 0 or adt_len == 0 or seed_proj_len < 32 or 1040 + kc_len + adt_len + seed_proj_len + trust_len != total:
            return None
        f.seek(1040 + kc_len + adt_len)
        d_hdr = f.read(32)
        if len(d_hdr) < 32:
            return None
        magic, ver, page_sz, logical, _cnt = struct.unpack("<8sIIQQ", d_hdr)
        if magic != b"DBRDISK1" or ver != 1 or page_sz != 4096:
            return None
        return int(logical)


def locate_tablet_firmware(fw_root: Path) -> dict[str, Path]:
    found: dict[str, Path] = {}
    missing: list[str] = []
    for fname, rels in TABLET_FW_LAYOUT.items():
        hit: Path | None = None
        for rel in rels:
            cand = fw_root / rel
            if cand.is_file():
                hit = cand
                break
        if hit is None:
            for cand in fw_root.rglob(fname):
                if cand.is_file():
                    hit = cand
                    break
        if hit is None:
            missing.append(fname)
            continue
        found[fname] = hit
    if missing:
        raise FileNotFoundError(
            f"在 {fw_root} 中未找齐本机 10 个专有固件（缺少: {', '.join(missing)}）；"
            "请确认运行在 Y700 四代原生 macOS 上或传入 --fw-dir。"
        )
    return found


def collect_local_tablet_firmware(fw_root: Path, out_dir: Path) -> dict[str, Path]:
    sources = locate_tablet_firmware(fw_root)
    out_dir.mkdir(parents=True, exist_ok=True)
    for fname, hit in sources.items():
        dst = out_dir / fname
        if not dst.is_file() or dst.stat().st_size != hit.stat().st_size or sha256_file(dst) != sha256_file(hit):
            shutil.copy2(hit, dst)
    return {name: out_dir / name for name in sources}


def resolve_scan_anchor_dir(
    *,
    explicit_scan_dir: Path | None,
    cache_scan_dir: Path,
    ota_bin: Path = ELDEN_OTA_BIN,
    dry_run: bool = False,
    root_uuid: str = "",
) -> Path:
    """Ensure disk.json + root-inventory.json (+ optional apple.trustcache) exist locally."""
    required = ("disk.json", "root-inventory.json")

    def matches(directory: Path) -> bool:
        if not all((directory / f).is_file() for f in required):
            return False
        try:
            volumes = json.loads((directory / "disk.json").read_bytes())["main"]["volumes"]
            system = next((v["uuid"] for v in volumes if v["role"] == 1), None)
            if not system or (root_uuid and system.upper() != root_uuid.upper()):
                return False
            records = json.loads((directory / "root-inventory.json").read_bytes())["records"]
            return isinstance(records, list) and bool(records)
        except (ValueError, KeyError, TypeError):
            return False

    if explicit_scan_dir:
        if not matches(explicit_scan_dir):
            raise ValueError("指定的扫描目录不完整或与本机系统不符，请选择这台平板本次装机的 volumes 目录。")
        return explicit_scan_dir.resolve()
    if matches(cache_scan_dir):
        return cache_scan_dir.resolve()

    if ota_bin.is_file():
        prefix = ["sudo"] if os.geteuid() != 0 else []
        if dry_run:
            console.run_cmd([*prefix, str(ota_bin), "export-scan", str(cache_scan_dir)], dry_run=True)
            return cache_scan_dir.resolve()
        # Never combine a partial ESP export with a stale inventory or trustcache.
        cache_scan_dir.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=cache_scan_dir) as tmp:
            console.run_cmd([*prefix, str(ota_bin), "export-scan", tmp])
            exported = Path(tmp)
            if matches(exported):
                (cache_scan_dir / "disk.json").unlink(missing_ok=True)
                for name in ("apple.trustcache", "VERSION", "root-inventory.json", "disk.json"):
                    dst = cache_scan_dir / name
                    if (exported / name).is_file():
                        (exported / name).replace(dst)
                    else:
                        dst.unlink(missing_ok=True)
                return cache_scan_dir.resolve()

    raise FileNotFoundError(
        "未找到与本机系统匹配的扫描记录。请从电脑取回这台平板本次装机的 volumes 目录，"
        "将 disk.json、root-inventory.json 和 apple.trustcache 一起传到平板，"
        "运行 sudo elden-ota save-scan <目录> 后重新更新。"
    )


def boot_session() -> str:
    if sys.platform != "darwin":
        return ""
    result = subprocess.run(["/usr/sbin/sysctl", "-n", "kern.bootsessionuuid"], capture_output=True, text=True)
    return result.stdout.strip() if result.returncode == 0 else ""


def same_system_payload(expected: dict[str, str], remote: dict) -> bool:
    """A factory toolbox replacement changes the userland tarball but not the booted system."""
    manifest = RUNNING_SUMS.with_name("prebuilt-manifest.json")
    if not manifest.is_file() or not RUNNING_SUMS.is_file():
        return False
    installed = releases.parse_prebuilt_sums(RUNNING_SUMS.read_text())
    if any(installed[name] != expected[name] for name in ("elden-prebuilt-boot.tar.zst", "elden-prebuilt-kernel.tar.zst")):
        return False
    if installed["elden-prebuilt-userland.tar.zst"] == expected["elden-prebuilt-userland.tar.zst"]:
        return True
    project = json.loads(manifest.read_bytes()).get("project_userland_sha256")
    return bool(project and project == remote.get("project_userland_sha256"))


def release_order(info: dict) -> tuple:
    match = re.match(r"v(\d+)\.(\d+)\.(\d+)", info.get("release_tag", ""))
    return (tuple(map(int, match.groups())) if match else (), info.get("built_at_utc", ""))


def migration_blocker(remote: dict, live_disk: dict | None) -> str | None:
    if not remote.get("ota_revision") or not remote.get("macos_build"):
        return "该发布包缺少机内升级所需的版本信息，请检查工具箱和系统发布版本。"
    try:
        installed_revision = json.loads(OTA_RECEIPT.read_bytes())["revisions"]["ota"]
    except (OSError, KeyError, TypeError, ValueError):
        installed_revision = None
    if installed_revision != remote["ota_revision"]:
        return "请先在工具箱对齐机内 OTA 更新工具，再检查系统更新。"
    installed = RUNNING_SUMS.with_name("prebuilt-manifest.json")
    if installed.is_file():
        local = json.loads(installed.read_bytes())
        if release_order(local) > release_order(remote):
            return "本机系统比下载源中的版本新，请稍后重新检查。"
    if not live_disk:
        return "无法识别本机的系统盘，请在平板上检查。旧内核可用电脑端向导更新。"
    build = subprocess.check_output(["/usr/bin/sw_vers", "-buildVersion"], text=True).strip()
    if build != remote["macos_build"]:
        return f"当前 macOS 为 {build}，此更新需要 {remote['macos_build']}。请用电脑端向导核对系统版本。"
    esp = subprocess.run(["/usr/sbin/ioreg", "-r", "-c", "EldenEspDisk", "-d", "1"],
                         capture_output=True, text=True, timeout=5)
    if "EldenEspDisk" not in esp.stdout:
        return "当前内核缺少机内更新接口，请先用电脑端向导更新。"
    try:
        locate_tablet_firmware(TABLET_FIRMWARE_ROOT)
    except FileNotFoundError as exc:
        return str(exc)
    return None


def check_remote_release(state: WizardState, *, tag: str | None = None, ask: bool = False) -> dict[str, Any]:
    """Query available release tag & PREBUILT-SHA256SUMS digest from the selected source."""
    if state.mirror_mode == "offline":
        raise RuntimeError("当前为离线模式，请切换在线源后检查系统更新。")
    rel_tag = tag or "latest"
    if tag is None and state.mirror_mode in ("direct", "proxy"):
        try:
            opener = network._build_url_opener(state)
            req = urllib.request.Request(
                network.GITHUB_API_LATEST,
                headers={"User-Agent": "elden-self-update/1.0", "Accept": "application/vnd.github+json"},
            )
            with opener.open(req, timeout=10) as resp:
                rel = json.loads(resp.read().decode("utf-8"))
            if rel.get("tag_name"):
                rel_tag = rel["tag_name"]
        except Exception:
            pass

    def fetch():
        return tablet_downloads.TabletDownloads(rel_tag).metadata(state)

    used_url, sums_sha, expected, remote = tablet_downloads.with_consent(state, fetch) if ask else fetch()
    # Project is mounted from the running BOOT.BIN, even after automatic rollback.
    local_sums_sha = sha256_file(RUNNING_SUMS) if RUNNING_SUMS.is_file() else None
    pending = Path(state.work_dir) / "pending-restart"
    session = boot_session()
    awaiting_restart = bool(session and pending.is_file() and pending.read_text() == session)
    available = not awaiting_restart and local_sums_sha != sums_sha and not same_system_payload(expected, remote)
    blocker = migration_blocker(remote, probe_live_tablet_root_disk()) if available else None
    release_tag = remote.get("release_tag", rel_tag)
    return {
        "release_tag": release_tag,
        "ota_revision": remote.get("ota_revision"),
        "update_blocker": blocker,
        "mirror_mode": state.mirror_mode,
        "sums_url": used_url,
        "sums_sha256": sums_sha,
        "installed_tag": release_tag if local_sums_sha == sums_sha and release_tag != "latest" else None,
        "installed_sums_sha256": local_sums_sha,
        "pending_restart": awaiting_restart,
        "update_available": available,
        "menu_repair_available": not (available or awaiting_restart) and bool(remote.get("ota_revision")),
    }


def build_diskless_assemble_cmd(
    *,
    prebuilt_dir: Path,
    upstream_dir: Path,
    fw_dir: Path,
    work_dir: Path,
    scan_dir: Path,
    apple_cache: Path,
    profile: str = DEFAULT_PROFILE,
    desktop_collection: Path | None = None,
    dry_run: bool = False,
) -> list[str]:
    """Construct rootless diskless elden-assemble-macos.py command for on-tablet BOOT.BIN rebuild."""
    cmd = [
        sys.executable,
        str(REPO_ROOT / "scripts/elden-assemble-macos.py"),
        "--prebuilt", str(prebuilt_dir),
        "--upstream", str(upstream_dir),
        "--fw-dir", str(fw_dir),
        "--work", str(work_dir),
        "--profile", profile,
        "--apple-cache", str(apple_cache),
        "--existing-disk-json", str(scan_dir / "disk.json"),
        "--existing-root-inventory", str(scan_dir / "root-inventory.json"),
    ]
    atc = scan_dir / "apple.trustcache"
    if atc.is_file():
        cmd.extend(["--existing-apple-trustcache", str(atc)])
    if desktop_collection is not None and desktop_collection.is_file():
        cmd.extend(["--existing-desktop-collection", str(desktop_collection)])
    if dry_run:
        cmd.append("--dry-run")
    return cmd


def init_self_update_state(
    work_root: Path,
    *,
    mirror: str | None = None,
    custom_mirror: str | None = None,
    proxy: str | None = None,
    persist: bool = True,
    preserve_mirror: bool = False,
) -> WizardState:
    """Load/initialize WizardState for on-tablet self-update, aligning fresh runs with DEFAULT_SELF_UPDATE_MIRROR."""
    had_saved_state = (work_root / "wizard_state.json").is_file()
    state = WizardState.load(work_root)
    if not had_saved_state:
        state.mirror_mode = DEFAULT_SELF_UPDATE_MIRROR
    if preserve_mirror:
        state.preserve_mirror()
    if mirror:
        state.mirror_mode = mirror
        if custom_mirror:
            state.custom_mirror_prefix = network.normalize_mirror_prefix(custom_mirror)
        if proxy:
            state.proxy_url = proxy.strip()
    if persist and (mirror or not had_saved_state):
        state.save()
    return state


def verified_prebuilt(state: WizardState, args: argparse.Namespace, live_disk: dict | None, *, writing: bool) -> Path:
    prebuilt_dir = releases.ensure_prebuilt_archives(
        state,
        tag=args.release_tag,
        download=tablet_downloads.TabletDownloads(args.release_tag).download,
        local_dir=args.prebuilt_dir.expanduser().resolve() if args.prebuilt_dir else None,
        expected_sums_sha256=args.expected_sums_sha256,
        dry_run=args.dry_run,
    )
    if not args.dry_run and args.expected_sums_sha256:
        if sha256_file(prebuilt_dir / "PREBUILT-SHA256SUMS") != args.expected_sums_sha256:
            raise RuntimeError("发布包在检查后发生变化，请重新检查系统更新。")
    if writing and (args.repair_menu or args.expected_sums_sha256 or not (args.prebuilt_dir or args.release_tag)):
        blocker = migration_blocker(json.loads((prebuilt_dir / "prebuilt-manifest.json").read_bytes()), live_disk)
        if blocker:
            raise RuntimeError(blocker)
    return prebuilt_dir


def repair_menu(state: WizardState, args: argparse.Namespace, *, writing: bool) -> int:
    """Reinstall only the menu program from the running system's release."""
    from multiboot.boot_hook_elden import load_prebuilt_boot_archive
    from verify_release import check_unixnu_efi

    dist = verified_prebuilt(state, args, probe_live_tablet_root_disk(), writing=writing)
    if args.dry_run:
        print("预演：核对当前系统版本后，只修复启动菜单程序。")
        return 0
    sums = dist / "PREBUILT-SHA256SUMS"
    expected = releases.parse_prebuilt_sums(sums.read_text())
    remote = json.loads((dist / "prebuilt-manifest.json").read_bytes())
    if not RUNNING_SUMS.is_file() or (
        sha256_file(sums) != sha256_file(RUNNING_SUMS) and not same_system_payload(expected, remote)
    ):
        raise RuntimeError("启动菜单与当前系统版本不匹配，请重新检查系统更新。")
    data = load_prebuilt_boot_archive(dist / "elden-prebuilt-boot.tar.zst")["UniXNU.efi"]
    menu = Path(state.work_dir) / "UniXNU.efi"
    menu.write_bytes(data)
    errors, _ = check_unixnu_efi(menu)
    if errors:
        raise ValueError("启动菜单校验失败：" + " / ".join(errors))
    if args.stage_only:
        print(f"启动菜单校验通过：{menu}")
        return 0
    prefix = ["sudo"] if os.geteuid() != 0 else []
    console.run_cmd([*prefix, str(ELDEN_OTA_BIN), "apply-uefi", str(menu),
                     "--expected-sha256", hashlib.sha256(data).hexdigest()])
    print("启动菜单程序已修复，下次启动时生效。")
    return 0


def run_self_update(args: argparse.Namespace) -> int:
    work_root = args.work_dir.expanduser().resolve()
    state = init_self_update_state(
        work_root,
        mirror=args.mirror,
        custom_mirror=args.custom_mirror,
        proxy=args.proxy,
        persist=not (args.dry_run or args.check_only or args.probe_mirrors),
        preserve_mirror=args.no_save_mirror,
    )

    if args.probe_mirrors:
        res = network.probe_mirrors(custom_prefix=state.custom_mirror_prefix, proxy_url=state.proxy_url)
        print(json.dumps(res, indent=2, ensure_ascii=False))
        return 0 if any(r["ok"] for r in res) else 1

    if args.check_only:
        info = check_remote_release(state, tag=args.release_tag, ask=True)
        print(json.dumps(info, indent=2, ensure_ascii=False))
        return 0

    writing = not (args.stage_only or args.dry_run)
    pending = work_root / "pending-restart"
    if writing and pending.is_file() and (session := boot_session()) and pending.read_text() == session:
        raise RuntimeError("系统已写入，请重启后再次检查。")

    if args.repair_menu:
        return repair_menu(state, args, writing=writing)

    console.print_banner("Y700 四代 · 平板本机一键自更新（免电脑 · 免 9008 · 自动回滚）")
    print(f"  镜像源   : {network.mirror_status_label(state)}")
    print(f"  缓存目录 : {work_root}")

    # 1. Gather local 10 TB322FC firmware files (from /Library/Firmware or --fw-dir)
    fw_stage = work_root / "fw-staged"
    fw_src = args.fw_dir.expanduser().resolve() if args.fw_dir else TABLET_FIRMWARE_ROOT
    if args.dry_run and not fw_src.is_dir():
        print(console.c_cyan(f"  [DRY-RUN] 将从 {fw_src} 收集本机 10 个专有固件 -> {fw_stage}"))
        fw_files: dict[str, Path] = {}
    else:
        fw_files = collect_local_tablet_firmware(fw_src, fw_stage)
        print(console.c_green(f"  [1/5] 已自动收集本机 10 个专有固件（来源：{fw_src}）"))

    # 2. Resolve scan anchor (disk.json + root-inventory.json + apple.trustcache) & calibrate to live sda19 seed
    cache_scan = work_root / "scan"
    live_disk = probe_live_tablet_root_disk()
    if not live_disk and writing:
        raise RuntimeError("未能核实平板系统盘及容量，已停止机内更新。请使用电脑端向导。")
    scan_dir = resolve_scan_anchor_dir(
        explicit_scan_dir=args.scan_dir.expanduser().resolve() if args.scan_dir else None,
        cache_scan_dir=cache_scan,
        dry_run=args.dry_run,
        root_uuid=live_disk["root_uuid"] if live_disk else "",
    )
    if live_disk is not None and not args.dry_run:
        scan_dir = calibrate_scan_dir_for_live_tablet(scan_dir, work_root / "scan-calibrated", live_disk)
        print(
            console.c_green(
                f"  [2/5] 已就绪无盘系统锚点：{scan_dir} "
                f"(本机实盘 {live_disk['size_mib']} MiB, seed={live_disk['seed']})"
            )
        )
    else:
        print(console.c_green(f"  [2/5] 已就绪无盘系统锚点：{scan_dir}"))

    # 3. Verify the selected system release before assembly.
    prebuilt_dir = verified_prebuilt(state, args, live_disk, writing=writing)
    if args.upstream_dir:
        state.upstream_dir = str(args.upstream_dir.expanduser().resolve())
        state.save()
        upstream_dir = args.upstream_dir.expanduser().resolve()
    else:
        upstream_dir = upstream.ensure_patched_upstream(
            state, dry_run=args.dry_run, prefer_tarball=True, download=tablet_downloads.download_dependency,
        )
    print(console.c_green("  [3/5] 预编译包与上游驱动补丁校验通过"))

    # 4. Diskless native macOS BOOT.BIN assembly (~30 s, zero 21 GiB disk.img!)
    asm_work = work_root / "assemble"
    apple_cache = work_root / "apple-cache"
    dc_cache = work_root / "desktop_collection.bin"
    if args.desktop_collection and args.desktop_collection.is_file():
        dc_arg = args.desktop_collection.resolve()
    elif dc_cache.is_file():
        dc_arg = dc_cache
    else:
        dc_arg = None

    asm_cmd = build_diskless_assemble_cmd(
        prebuilt_dir=prebuilt_dir,
        upstream_dir=upstream_dir,
        fw_dir=fw_stage,
        work_dir=asm_work,
        scan_dir=scan_dir,
        apple_cache=apple_cache,
        profile=args.profile,
        desktop_collection=dc_arg,
        dry_run=args.dry_run,
    )
    console.run_cmd(asm_cmd, env=network.build_network_env(state), dry_run=args.dry_run)

    # Persist decompressed desktop_collection.bin once so future updates need ZERO Apple CDN fetches!
    hydrated_dc = asm_work / "out/driver-inputs/desktop_collection.bin"
    if not args.dry_run and hydrated_dc.is_file() and not dc_cache.is_file():
        shutil.copy2(hydrated_dc, dc_cache)

    boot_bin = asm_work / "release/BOOT.BIN"
    unixnu_efi = asm_work / "out/UniXNU.efi"
    if not args.dry_run and not boot_bin.is_file():
        raise FileNotFoundError(f"组装未生成系统启动文件：{boot_bin}")
    if live_disk is not None and not args.dry_run:
        got_seed_bytes = extract_boot_bin_data_seed_bytes(boot_bin)
        if got_seed_bytes != live_disk["total_bytes"]:
            raise RuntimeError(
                f"DATA-SEED MISMATCH: 组装出的 BOOT.BIN data-seed={got_seed_bytes} B "
                f"(seed={shngseed2_prefix(got_seed_bytes or 0)}) 与本机实盘 {live_disk['total_bytes']} B "
                f"(seed={live_disk['seed']}) 不一致，已阻止写入！"
            )
    print(console.c_green(f"  [4/5] 无盘组装并通过 verify_release + store-seed 硬门禁：{boot_bin}"))

    if args.stage_only:
        print(console.c_green(f"PASS ✅ --stage-only 完成（未写入 ESP）：{boot_bin}"))
        return 0

    # 5. Apply atomically via elden-ota (BOOT.BIN + optional UniXNU.efi & touch.bin)
    ota_prefix = ["sudo", str(ELDEN_OTA_BIN)] if os.geteuid() != 0 else [str(ELDEN_OTA_BIN)]
    boot_sha = "dryrun" if args.dry_run else sha256_file(boot_bin)
    apply_cmd = [*ota_prefix, "apply", str(boot_bin), "--expected-sha256", boot_sha]
    if args.reboot:
        apply_cmd.append("--reboot")
    if args.force_battery:
        apply_cmd.append("--force-battery")

    if args.update_uefi:
        if not args.dry_run and not unixnu_efi.is_file():
            raise FileNotFoundError(f"缺少启动选单文件：{unixnu_efi}")
        efi_sha = "dryrun" if args.dry_run else sha256_file(unixnu_efi)
        uefi_cmd = [*ota_prefix, "apply-uefi", str(unixnu_efi), "--expected-sha256", efi_sha]
        touch_bin = fw_files.get("novatek_ts_csot_3k_fw.bin")
        if touch_bin and touch_bin.is_file():
            uefi_cmd.extend(["--touch-fw", str(touch_bin)])
        if args.force_battery:
            uefi_cmd.append("--force-battery")
        console.run_cmd(uefi_cmd, dry_run=args.dry_run)

    console.run_cmd(apply_cmd, dry_run=args.dry_run)
    if not args.dry_run:
        if session := boot_session():
            pending.write_text(session)
        print(console.c_green("  [5/5] 写入完成，重启后生效。已保留 BOOT.PREV.BIN 回滚槽位。"))
    return 0


def bootstrap_runtime(args: argparse.Namespace) -> None:
    if os.environ.get("ELDEN_SKIP_RUNTIME_BOOTSTRAP") == "1":
        return
    if sys.version_info >= (3, 11):
        if shutil.which("zstd"):
            return
        try:
            import compression.zstd  # noqa: F401
            return
        except ImportError:
            pass
    import elden_runtime

    state = init_self_update_state(args.work_dir.expanduser(), mirror=args.mirror, custom_mirror=args.custom_mirror,
                                   proxy=args.proxy, persist=False)
    target = elden_runtime.ensure_builtin_python_for_exec(
        mirror_mode="direct" if state.mirror_mode == "official" else state.mirror_mode,
        custom_mirror_prefix=state.custom_mirror_prefix, proxy_url=state.proxy_url,
        local_archive=args.runtime_archive, require_zstd=True,
        confirm_fallback=tablet_downloads.confirm_switch,
    )
    if os.path.realpath(str(target)) != os.path.realpath(sys.executable):
        os.environ["ELDEN_SKIP_RUNTIME_BOOTSTRAP"] = "1"
        os.execv(str(target), [str(target), *sys.argv])


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--work-dir", type=Path, default=DEFAULT_CACHE_ROOT, help="本地缓存与组装目录")
    ap.add_argument("--profile", default=DEFAULT_PROFILE)
    ap.add_argument("--release-tag", default=None, help="指定 Release 标签（默认最新）")
    ap.add_argument("--mirror", choices=(*network.MIRROR_PRESETS, "official"), default=None, help="切换镜像源模式（official 为官网镜像）")
    ap.add_argument("--no-save-mirror", action="store_true", help="仅本次使用所选下载源，保留已保存的镜像设置")
    ap.add_argument("--custom-mirror", default=None, help="自定义 GitHub 加速前缀")
    ap.add_argument("--proxy", default=None, help="本地代理地址")
    ap.add_argument("--probe-mirrors", action="store_true", help="并发测速所有镜像源并退出")
    ap.add_argument("--check-only", action="store_true", help="仅检查远端最新版本 JSON 并退出")
    ap.add_argument("--expected-sums-sha256", help="固定为检查更新时确认的预编译包清单摘要")
    ap.add_argument("--fw-dir", type=Path, default=None, help="可选覆盖固件源目录（默认自动读取 /Library/Firmware）")
    ap.add_argument("--scan-dir", type=Path, default=None, help="可选指定含 disk.json + root-inventory.json 的目录")
    ap.add_argument("--prebuilt-dir", type=Path, default=None, help="可选本地预编译包目录（离线用）")
    ap.add_argument("--upstream-dir", type=Path, default=None, help="可选本地已打补丁上游目录")
    ap.add_argument("--desktop-collection", type=Path, default=None, help="可选本地缓存的 desktop_collection.bin")
    ap.add_argument("--runtime-archive", type=Path, default=None, help="可选本地 python-build-standalone 3.14 .tar.gz（离线自举内置 Python）")
    ap.add_argument("--repair-menu", action="store_true", help="只修复当前系统的启动菜单程序")
    ap.add_argument("--update-uefi", action="store_true", help="同步原子更新 UniXNU.efi 与 3K 触控固件 touch.bin")
    ap.add_argument("--reboot", action="store_true", help="更新写入校验通过后自动重启")
    ap.add_argument("--force-battery", action="store_true", help="透传 --force-battery 给 elden-ota")
    ap.add_argument("--stage-only", action="store_true", help="仅组装并校验 BOOT.BIN，不调用 elden-ota 写入 ESP")
    ap.add_argument("--dry-run", action="store_true", help="仅预演命令不执行写入")
    args = ap.parse_args(argv)
    if args.repair_menu and (args.update_uefi or args.reboot):
        ap.error("--repair-menu 只修复菜单，请单独使用。")
    try:
        import fcntl
        # A fixed per-user lock is shared with both Swift apps, even for --work-dir overrides.
        DEFAULT_CACHE_ROOT.mkdir(parents=True, exist_ok=True)
        with (DEFAULT_CACHE_ROOT / ".download.lock").open("a") as slot:
            try:
                fcntl.flock(slot, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise RuntimeError("已有系统或组件更新正在进行，请等待完成。") from None
            if args.check_only or args.probe_mirrors:
                return run_self_update(args)
            if argv is None:
                bootstrap_runtime(args)
            if args.dry_run:
                return run_self_update(args)
            work = args.work_dir.expanduser()
            work.mkdir(parents=True, exist_ok=True)
            with (work / ".update.lock").open("a") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    raise RuntimeError("已有系统更新正在进行，请等待完成。") from None
                return run_self_update(args)
    except tablet_downloads.DownloadFailure as exc:
        print(f"{exc.mode}: {exc}", file=sys.stderr)
        return 69  # SystemUpdate.swift offers a switch only for transfer failures.
    except Exception as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
