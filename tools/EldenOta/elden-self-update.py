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
import http.client
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
from typing import Any, NamedTuple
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


SCAN_FILES = ("apple.trustcache", "VERSION", "root-inventory.json", "disk.json")


def export_scan_for_gui(ota_bin: Path, destination: Path) -> None:
    emit_gui_event("step", step=2, total=5, stage="anchor", title="授权读取本机装机记录",
                   detail="请在系统弹窗中确认。此次只读取启动分区，写入更新时会单独请求授权。", percent=15)
    # Keep the privileged exporter out of the user's writable cache. Only hand
    # the private directory to the caller once the read-only export succeeds.
    command = f"""set -e
scan=$(/usr/bin/mktemp -d /private/tmp/elden-ota-scan.XXXXXXXX)
trap '/bin/rm -rf "$scan"' EXIT
{shlex.quote(str(ota_bin))} export-scan "$scan" >/dev/null
/usr/sbin/chown -R {os.geteuid()} "$scan"
trap - EXIT
echo "$scan"
"""
    script = """on run argv
    do shell script (item 1 of argv) with prompt "系统更新需要从启动分区只读获取本机装机记录。" with administrator privileges
end run"""
    result = subprocess.run(["/usr/bin/osascript", "-e", script, command], capture_output=True, text=True)
    if result.returncode:
        detail = result.stderr.strip()
        if "(-128)" in detail:
            raise RuntimeError("用户已取消读取本机装机记录的授权。")
        raise RuntimeError(f"读取启动分区失败（export-scan）：{detail or result.returncode}")

    path = result.stdout.strip()
    if not re.fullmatch(r"/private/tmp/elden-ota-scan\.[a-zA-Z0-9]{8}", path):
        raise RuntimeError("读取启动分区失败（export-scan）：未返回有效的临时目录。")
    exported = Path(path)
    try:
        for name in SCAN_FILES:
            if (exported / name).is_file():
                shutil.copyfile(exported / name, destination / name)
    finally:
        shutil.rmtree(exported)


def resolve_scan_anchor_dir(
    *,
    explicit_scan_dir: Path | None,
    cache_scan_dir: Path,
    ota_bin: Path = ELDEN_OTA_BIN,
    dry_run: bool = False,
    root_uuid: str = "",
    gui: bool = False,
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
        needs_admin = os.geteuid() != 0
        prefix = ["sudo"] if needs_admin and not gui else []
        if dry_run:
            console.run_cmd([*prefix, str(ota_bin), "export-scan", str(cache_scan_dir)], dry_run=True)
            return cache_scan_dir.resolve()
        # Never combine a partial ESP export with a stale inventory or trustcache.
        cache_scan_dir.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=cache_scan_dir) as tmp:
            exported = Path(tmp)
            if gui and needs_admin:
                export_scan_for_gui(ota_bin, exported)
            else:
                console.run_cmd([*prefix, str(ota_bin), "export-scan", tmp])
            if matches(exported):
                (cache_scan_dir / "disk.json").unlink(missing_ok=True)
                for name in SCAN_FILES:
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
    installed_tag = ""
    try:
        receipt = json.loads(OTA_RECEIPT.read_bytes())
        installed_revision = receipt["revisions"]["ota"]
        installed_tag = str(receipt.get("tag") or "")
    except (OSError, KeyError, TypeError, ValueError):
        installed_revision = None
    if installed_revision != remote["ota_revision"]:
        remote_tag = str(remote.get("release_tag") or "")
        if installed_tag and remote_tag and release_order({"release_tag": installed_tag}) > release_order(remote):
            return (
                f"本机已安装较新的测试版 OTA 更新工具（{installed_tag}），高于当前正式版（{remote_tag}）；"
                "请勾选「接收测试版（Pre-release）」以检测匹配的系统更新。"
            )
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


def channel_version(tag: str) -> tuple[int, ...]:
    parts = [int(x) for x in tag[1:-6].split(".")]
    while parts and parts[-1] == 0:
        parts.pop()
    return tuple(parts)


def newest_channel_release(rows: list, *, official: bool = False) -> tuple[str, bool] | None:
    """Keep a newer preview eligible during a stable hotfix. Never revive an older preview."""
    if not isinstance(rows, list):
        return None
    candidates = []
    for row in rows:
        if not isinstance(row, dict) or row.get("draft"):
            continue
        tag = row.get("tag" if official else "tag_name")
        if not isinstance(tag, str) or not re.fullmatch(r"v[0-9]+(?:\.[0-9]+)*-elden", tag):
            continue
        preview = row.get("prerelease", None if official else False)
        if type(preview) is bool:
            candidates.append((str(row.get("published" if official else "published_at") or ""), tag, preview))
    candidates.sort(key=lambda r: r[0], reverse=True)
    stable = next((tag for _, tag, pre in candidates if not pre), None)

    for _, tag, pre in candidates:
        if pre and (not stable or channel_version(tag) > channel_version(stable)):
            return tag, True
    return (stable, False) if stable else None


def read_release_index(opener, url: str) -> Any:
    """Discovery is best effort. Download and verification failures propagate separately."""
    req = urllib.request.Request(url, headers={
        "User-Agent": "elden-self-update/1.0",
        "Accept": "application/json" if url == network.OFFICIAL_INDEX else "application/vnd.github+json",
    })
    try:
        with opener.open(req, timeout=8) as resp:
            return json.loads(resp.read(4 << 20))
    except (OSError, http.client.HTTPException, ValueError):
        return None


def public_channel_release(opener, mirrored: tuple[str, bool] | None) -> tuple[str, bool] | None:
    """Use the mirror alone only when the upstream list is unavailable."""
    api = f"https://api.github.com/repos/{network.GITHUB_REPO}/releases"
    rows = read_release_index(opener, f"{api}?per_page=10")
    if not isinstance(rows, list):
        return mirrored

    current = newest_channel_release(rows)
    if mirrored and (not current or channel_version(mirrored[0]) >= channel_version(current[0])):
        # A missing tag may be on a later page or withdrawn. Only GitHub can confirm its channel.
        tag = mirrored[0]
        if not any(isinstance(row, dict) and row.get("tag_name") == tag for row in rows):
            release = read_release_index(opener, f"{api}/tags/{tag}")
            if isinstance(release, dict) and release.get("tag_name") == tag:
                current = newest_channel_release([release, *rows])
    if not current:
        raise RuntimeError("GitHub 当前没有可用的公开发布版本。")
    return current


def resolve_latest_prerelease_tag(state: WizardState) -> tuple[str, bool]:
    """Prefer structured channel metadata over the legacy HTML fallback."""
    opener = network._build_url_opener(state)
    auto = tablet_downloads.auto_mirror_enabled()
    official = state.mirror_mode == "official"
    index = None
    if official or (auto and state.mirror_mode not in ("proxy", "custom", "offline")):
        index = read_release_index(opener, network.OFFICIAL_INDEX)
    mirrored = newest_channel_release(index.get("releases"), official=True) if isinstance(index, dict) else None
    tag, preview = public_channel_release(opener, mirrored) or (latest_tag_from_html(state, opener), True)

    if official and not auto:
        try:
            tablet_downloads.require_prebuilt_assets(*network.official_release(index, tag))
        except ValueError:
            state.mirror_mode = "direct"
    return tag, preview


def latest_tag_from_html(state: WizardState, opener) -> str:
    """Legacy GitHub pages expose the tag without structured channel metadata."""
    html_modes = (
        tablet_downloads.auto_mirror_candidates(state.mirror_mode, dependency=True)
        if tablet_downloads.auto_mirror_enabled()
        else ["ghproxy_org" if state.mirror_mode == "official" else state.mirror_mode]
    )
    for m in html_modes:
        try:
            page_url = network.rewrite_github_url(
                f"https://github.com/{network.GITHUB_REPO}/releases",
                m,
                state.custom_mirror_prefix,
            )
            req = urllib.request.Request(page_url, headers={"User-Agent": "elden-self-update/1.0"})
            with opener.open(req, timeout=10) as resp:
                html = resp.read(2 << 20).decode("utf-8", errors="ignore")
            match = re.search(r"/releases/tag/(v[0-9]+(?:\.[0-9]+)*-elden)", html)
            if match:
                return match.group(1)
        except (OSError, http.client.HTTPException, ValueError):
            continue
    raise RuntimeError("未能从 GitHub 及加速镜像发现可用的测试版 Release，请检查网络或稍后重试。")


def check_remote_release(
    state: WizardState,
    *,
    tag: str | None = None,
    ask: bool = False,
    include_prerelease: bool = False,
) -> dict[str, Any]:
    """Query available release tag & PREBUILT-SHA256SUMS digest from the selected source."""
    if state.mirror_mode == "offline":
        raise RuntimeError("当前为离线模式，请切换在线源后检查系统更新。")
    rel_tag = tag or "latest"
    is_prerelease = False
    if tag is None and include_prerelease:
        rel_tag, is_prerelease = resolve_latest_prerelease_tag(state)
    elif tag is None and state.mirror_mode in ("direct", "proxy"):
        rel = read_release_index(network._build_url_opener(state), network.GITHUB_API_LATEST)
        if isinstance(rel, dict) and rel.get("tag_name"):
            rel_tag = rel["tag_name"]

    if tablet_downloads.auto_mirror_enabled():
        # Legacy GUI clients merge stdout and stderr. The check result already
        # reports the winning source, so keep intermediate progress out of both.
        tablet_downloads.probe_fastest_mirror(
            state,
            tag=rel_tag,
            timeout_s=5.0,
            report=False,
        )

    client = tablet_downloads.TabletDownloads(rel_tag)

    def fetch():
        return client.metadata(state)

    used_url, sums_sha, expected, remote = (
        tablet_downloads.with_consent(state, fetch, report=False)
        if (ask or tablet_downloads.auto_mirror_enabled()) else fetch()
    )
    # Project is mounted from the running BOOT.BIN, even after automatic rollback.
    local_sums_sha = sha256_file(RUNNING_SUMS) if RUNNING_SUMS.is_file() else None
    pending = Path(state.work_dir) / "pending-restart"
    session = boot_session()
    awaiting_restart = bool(session and pending.is_file() and pending.read_text() == session)
    available = not awaiting_restart and local_sums_sha != sums_sha and not same_system_payload(expected, remote)
    blocker = migration_blocker(remote, probe_live_tablet_root_disk()) if available else None
    release_tag = remote.get("release_tag", client.tag)
    return {
        "release_tag": release_tag,
        "is_prerelease": is_prerelease,
        "active_mirror_label": tablet_downloads.mirror_label(state.mirror_mode),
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


class VerifiedPrebuilt(NamedTuple):
    directory: Path
    tag: str | None
    catalog_sha256: str | None

    @classmethod
    def from_manifest(cls, directory: Path, manifest: dict, requested: str | None = None) -> VerifiedPrebuilt:
        digest = manifest.get("toolbox_components_sha256")
        if digest is not None and (not isinstance(digest, str) or not re.fullmatch(r"[0-9a-f]{64}", digest)):
            raise ValueError("系统清单中的组件摘要格式异常。")
        return cls(directory, releases.prebuilt_release_tag(manifest, requested), digest)


def verified_prebuilt(
    state: WizardState, args: argparse.Namespace, live_disk: dict | None, *, writing: bool
) -> VerifiedPrebuilt:
    prebuilt_dir = releases.ensure_prebuilt_archives(
        state,
        tag=args.release_tag,
        download=tablet_downloads.TabletDownloads(args.release_tag).download,
        local_dir=args.prebuilt_dir.expanduser().resolve() if args.prebuilt_dir else None,
        expected_sums_sha256=args.expected_sums_sha256,
        dry_run=args.dry_run,
    )
    if args.dry_run:
        return VerifiedPrebuilt.from_manifest(prebuilt_dir, {}, args.release_tag)
    if args.expected_sums_sha256:
        if sha256_file(prebuilt_dir / "PREBUILT-SHA256SUMS") != args.expected_sums_sha256:
            raise RuntimeError("发布包在检查后发生变化，请重新检查系统更新。")
    manifest = json.loads((prebuilt_dir / "prebuilt-manifest.json").read_bytes())
    verified = VerifiedPrebuilt.from_manifest(prebuilt_dir, manifest, args.release_tag)
    if writing and (args.repair_menu or args.expected_sums_sha256 or not (args.prebuilt_dir or args.release_tag)):
        blocker = migration_blocker(manifest, live_disk)
        if blocker:
            raise RuntimeError(blocker)
    return verified


STAGED_APPLY_NAME = "staged-apply.json"
GUI_PROGRESS_PREFIX = "@@ELDEN_OTA_JSON@@ "


def emit_gui_event(kind: str, **fields: object) -> None:
    """Emit one structured JSON progress line for native GUI consumers (no-op in plain CLI)."""
    if os.environ.get("ELDEN_OTA_GUI_PROGRESS") != "1":
        return
    payload = {"kind": kind, **fields}
    line = GUI_PROGRESS_PREFIX + json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n"
    try:
        sys.stdout.write(line)
        sys.stdout.flush()
    except OSError:
        pass
    status_file = os.environ.get("ELDEN_OTA_STATUS_FILE") or ""
    if status_file:
        try:
            with open(status_file, "a", encoding="utf-8") as fh:
                fh.write(line)
        except OSError:
            pass


def write_staged_apply_manifest(work_root: Path, payload: dict[str, object]) -> Path:
    """Persist verified staged payload metadata for privileged --apply-staged handoff."""
    target = work_root / STAGED_APPLY_NAME
    tmp = work_root / f".{STAGED_APPLY_NAME}.tmp.{os.getpid()}"
    tmp.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    os.chmod(tmp, 0o644)
    tmp.replace(target)
    return target


def run_apply_staged(state: WizardState, args: argparse.Namespace) -> int:
    """Execute privileged Step 5 from a previously verified --stage-only manifest."""
    work_root = args.work_dir.expanduser().resolve()
    manifest_path = work_root / STAGED_APPLY_NAME
    if not manifest_path.is_file():
        raise FileNotFoundError(f"找不到已准备好的更新清单：{manifest_path}，请重新开始更新。")
    staged = json.loads(manifest_path.read_text(encoding="utf-8"))
    mode = str(staged.get("mode") or "system")
    pending = work_root / "pending-restart"
    if not args.dry_run and pending.is_file() and (session := boot_session()) and pending.read_text() == session:
        raise RuntimeError("系统已写入，请重启后再次检查。")

    if mode == "repair_menu":
        menu = Path(str(staged["unixnu_efi"]))
        expected_sha = str(staged["unixnu_sha256"])
        if not args.dry_run:
            if not menu.is_file() or sha256_file(menu) != expected_sha:
                raise RuntimeError("已准备的启动菜单文件校验失败或已变更，请重新检查更新。")
        emit_gui_event("step", step=2, total=2, stage="apply", title="写入启动菜单", detail="正在原子写入 UniXNU.efi 并校验…", percent=75)
        prefix = ["sudo"] if os.geteuid() != 0 else []
        console.run_cmd(
            [*prefix, str(ELDEN_OTA_BIN), "apply-uefi", str(menu), "--expected-sha256", expected_sha],
            dry_run=args.dry_run,
        )
        print("启动菜单程序已修复，下次启动时生效。")
        emit_gui_event("done", mode="repair_menu", title="启动菜单已修复", detail="下次重启时生效。", percent=100)
        return 0

    # Only the stage that generated this BOOT.BIN can identify its release.
    # The wizard state and prebuilt/latest may have changed since then.
    prebuilt_dir = Path(str(staged["prebuilt_dir"])) if staged.get("prebuilt_dir") else work_root / "prebuilt"
    verified = VerifiedPrebuilt.from_manifest(prebuilt_dir, staged)
    if args.release_tag not in (None, "latest", verified.tag):
        raise ValueError("暂存系统与指定版本不符，请重新准备更新。")
    boot_bin = Path(str(staged["boot_bin"]))
    expected_boot_sha = str(staged["boot_sha256"])
    if not args.dry_run:
        if not boot_bin.is_file():
            raise FileNotFoundError(f"找不到已组装的系统启动文件：{boot_bin}")
        actual_sha = sha256_file(boot_bin)
        if actual_sha != expected_boot_sha:
            raise RuntimeError(
                f"已准备的 BOOT.BIN 校验失败（{actual_sha[:12]} != {expected_boot_sha[:12]}），已拒绝写入，请重新下载更新。"
            )

    ota_prefix = ["sudo", str(ELDEN_OTA_BIN)] if os.geteuid() != 0 else [str(ELDEN_OTA_BIN)]
    force_battery = bool(args.force_battery or staged.get("force_battery"))
    update_uefi = bool(args.update_uefi or staged.get("update_uefi"))
    skip_toolkit = bool(args.skip_toolkit or staged.get("skip_toolkit"))

    emit_gui_event("step", step=5, total=5, stage="apply", title="写入系统启动区", detail="正在校验设备身份标识与电池状态…", percent=82)
    if ota_supports_ensure_identity(ELDEN_OTA_BIN):
        id_cmd = [*ota_prefix, "ensure-identity", "--for-update"]
        if force_battery:
            id_cmd.append("--force-battery")
        console.run_cmd(id_cmd, dry_run=args.dry_run)

    if update_uefi:
        unixnu_efi = Path(str(staged.get("unixnu_efi") or ""))
        if not args.dry_run and not unixnu_efi.is_file():
            raise FileNotFoundError(f"缺少启动选单文件：{unixnu_efi}")
        efi_sha = "dryrun" if args.dry_run else sha256_file(unixnu_efi)
        emit_gui_event("step", step=5, total=5, stage="apply", title="更新 3K 触控启动菜单", detail="正在原子写入 UniXNU.efi 与触控固件…", percent=86)
        uefi_cmd = [*ota_prefix, "apply-uefi", str(unixnu_efi), "--expected-sha256", efi_sha]
        touch_bin_str = staged.get("touch_bin")
        if touch_bin_str and Path(str(touch_bin_str)).is_file():
            uefi_cmd.extend(["--touch-fw", str(touch_bin_str)])
        if force_battery:
            uefi_cmd.append("--force-battery")
        console.run_cmd(uefi_cmd, dry_run=args.dry_run)

    emit_gui_event("step", step=5, total=5, stage="apply", title="写入系统启动区", detail="正在原子写入 BOOT.BIN 并保留回滚槽位…", percent=90)
    apply_cmd = [*ota_prefix, "apply", str(boot_bin), "--expected-sha256", expected_boot_sha]
    if args.reboot and skip_toolkit:
        apply_cmd.append("--reboot")
    if force_battery:
        apply_cmd.append("--force-battery")
    console.run_cmd(apply_cmd, dry_run=args.dry_run)

    if not skip_toolkit:
        emit_gui_event("step", step=5, total=5, stage="toolkit", title="同步配套软件", detail="正在检查并同步匹配版本的 EldenCenter 配套软件…", percent=95)
        try:
            sync_args = argparse.Namespace(
                skip_toolkit=skip_toolkit,
                toolkit_archive=staged.get("toolkit_archive") or getattr(args, "toolkit_archive", None),
            )
            sync_release_toolkit(
                state,
                sync_args,
                prebuilt_dir=verified.directory,
                resolved_tag=verified.tag,
                expected_catalog_sha256=verified.catalog_sha256,
                dry_run=args.dry_run,
            )
        except Exception as exc:
            msg = f"固件已安全写入，但配套软件自动联动更新跳过（{exc}），重启后可在 EldenCenter 手动更新。"
            print(console.c_yellow(f"  [WARN] [5b/5] {msg}"), file=sys.stderr)
            emit_gui_event("warn", message=msg)

    if not args.dry_run:
        if session := boot_session():
            pending.write_text(session)
            try:
                os.chmod(pending, 0o644)
            except OSError:
                pass
        print(console.c_green("  [5/5] 写入完成，重启后生效。已保留 BOOT.PREV.BIN 回滚槽位。"))
        if args.reboot and not skip_toolkit:
            subprocess.run(["/bin/sync"], check=False)
            reboot_cmd = ["sudo", "/sbin/reboot"] if os.geteuid() != 0 else ["/sbin/reboot"]
            subprocess.run(reboot_cmd, check=False)
    emit_gui_event(
        "done",
        mode="system",
        release_tag=verified.tag or "",
        title="系统更新已写入",
        detail="已保留上一版 BOOT.PREV.BIN 自动回滚槽位，重启平板后生效。",
        percent=100,
    )
    return 0


def repair_menu(state: WizardState, args: argparse.Namespace, *, writing: bool) -> int:
    emit_gui_event("step", step=1, total=2, stage="download", title="下载并校验启动菜单", detail="正在拉取与当前系统匹配的 UniXNU.efi…", percent=25)
    """Reinstall only the menu program from the running system's release."""
    from multiboot.boot_hook_elden import load_prebuilt_boot_archive
    from verify_release import check_unixnu_efi

    dist = verified_prebuilt(state, args, probe_live_tablet_root_disk(), writing=writing).directory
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
        write_staged_apply_manifest(
            Path(state.work_dir),
            {
                "mode": "repair_menu",
                "unixnu_efi": str(menu),
                "unixnu_sha256": hashlib.sha256(data).hexdigest(),
                "mirror_mode": state.mirror_mode,
            },
        )
        print(f"启动菜单校验通过：{menu}")
        emit_gui_event("staged", mode="repair_menu", path=str(menu), percent=60, detail="启动菜单校验通过，等待管理员授权写入…")
        return 0
    emit_gui_event("step", step=2, total=2, stage="apply", title="写入启动菜单", detail="正在原子写入 UniXNU.efi…", percent=80)
    prefix = ["sudo"] if os.geteuid() != 0 else []
    console.run_cmd([*prefix, str(ELDEN_OTA_BIN), "apply-uefi", str(menu),
                     "--expected-sha256", hashlib.sha256(data).hexdigest()])
    print("启动菜单程序已修复，下次启动时生效。")
    emit_gui_event("done", mode="repair_menu", title="启动菜单已修复", detail="下次重启时生效。", percent=100)
    return 0


def ota_supports_ensure_identity(ota_bin: Path = ELDEN_OTA_BIN) -> bool:
    """Return True when the installed elden-ota binary exposes the anti-rotation ensure-identity command."""
    if not ota_bin.is_file():
        return False
    try:
        proc = subprocess.run(
            [str(ota_bin), "--help"],
            capture_output=True,
            text=True,
            timeout=5,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    return "ensure-identity" in (proc.stdout + proc.stderr)


def parse_toolkit_sha256sums(body: str) -> dict[str, str]:
    """Parse Release SHA256SUMS.txt (ignoring '# ...' metadata comments) into {filename: sha256}."""
    entries: dict[str, str] = {}
    for line in body.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        match = re.fullmatch(r"([0-9a-f]{64})\s+([^\s/]+)", stripped)
        if not match or match[2] in entries:
            continue
        entries[match[2]] = match[1]
    return entries


def select_toolkit_archive_entry(entries: dict[str, str], tag: str | None = None) -> tuple[str, str] | None:
    """Select the companion toolkit .tar.gz archive entry from parsed SHA256SUMS.txt."""
    if tag and tag != "latest":
        exact = f"legion-y700-gen4-macos-toolkit-{tag}-macos-arm64.tar.gz"
        return (exact, entries[exact]) if exact in entries else None
    for name in sorted(entries):
        if name.startswith("legion-y700-gen4-macos-toolkit-") and name.endswith("-macos-arm64.tar.gz"):
            return name, entries[name]
    return None


def safe_extract_tar_gz(archive: Path, dest_dir: Path) -> Path:
    """Safely extract a toolkit .tar.gz archive (blocking path traversal & escaping links) and return its root."""
    dest_resolved = dest_dir.resolve()
    dest_resolved.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive, "r:gz") as tf:
        members = tf.getmembers()
        for m in members:
            name = m.name
            if not name or name.startswith("/") or ".." in Path(name).parts:
                raise ValueError(f"Unsafe tar member path: {name}")
            target = (dest_resolved / name).resolve()
            if target != dest_resolved and dest_resolved not in target.parents:
                raise ValueError(f"Tar member escapes destination: {name}")
            if m.issym() or m.islnk():
                link_target = Path(m.linkname)
                if link_target.is_absolute():
                    raise ValueError(f"Unsafe absolute symlink in toolkit archive: {name} -> {m.linkname}")
                resolved_link = (target.parent / link_target).resolve()
                if resolved_link != dest_resolved and dest_resolved not in resolved_link.parents:
                    raise ValueError(f"Symlink escapes toolkit destination: {name} -> {m.linkname}")
        tf.extractall(dest_resolved, members=members)

    direct = dest_resolved / "tools/install_elden_toolkit.sh"
    if direct.is_file():
        return dest_resolved
    for child in sorted(dest_resolved.iterdir()):
        if child.is_dir() and (child / "tools/install_elden_toolkit.sh").is_file():
            return child
    raise FileNotFoundError(f"Extracted toolkit archive missing tools/install_elden_toolkit.sh: {archive}")


def build_toolkit_sync_command(
    toolkit_root: Path,
    *,
    apps_dir: Path = Path("/Applications"),
    unlock_plugin_dir: Path = Path("/Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle"),
    receipts_dir: Path | None = None,
    daemons_dir: Path | None = None,
    dry_run: bool = False,
) -> list[str]:
    """Sync enrolled components, repairing missing registrations without changing login choices."""
    installer = toolkit_root / "tools/install_elden_toolkit.sh"
    has_center = (toolkit_root / "tools/EldenCenter/EldenCenter.app/Contents/MacOS/EldenCenter").is_file()
    root = apps_dir.parent
    receipts = receipts_dir or root / "Library/Application Support/org.elden.Toolbox/Receipts"
    daemons = daemons_dir or root / "Library/LaunchDaemons"
    center_exists = (apps_dir / "EldenCenter.app").is_dir()
    center_receipt = (receipts / "center.json").is_file()
    initialized = center_receipt or (root / "usr/local/bin/elden-refreshd").is_file()
    factory = has_center and center_exists and not initialized
    enrolled = {
        "powerkey": (root / "usr/local/libexec/elden-powerkey-sleep").is_file(),
        "ota": (root / "usr/local/bin/elden-ota").is_file() or (root / "usr/local/bin/elden-self-update").is_file(),
        "haptics": (root / "usr/local/bin/elden-haptic").is_file(),
        "unlock": (
            unlock_plugin_dir.is_dir()
            or (root / "usr/local/bin/elden-unlock-ctl").is_file()
            or (root / "Library/Security/SecurityAgentPlugins/EldenAdmin.bundle").is_dir()
            or (apps_dir / "EldenUnlock.app").is_dir()
        ),
    }
    items = [
        item for item, present in enrolled.items()
        if present or (receipts / f"{item}.json").is_file() or factory
        or (not initialized and item != "unlock")
    ]
    if has_center:
        items.append("center")
    else:
        for item, app in (("status", "EldenStatus"), ("keyboard", "EldenKeyboard"), ("toolbox", "EldenToolbox")):
            if (apps_dir / f"{app}.app").is_dir():
                items.append(item)

    labels = {
        "center": ("org.elden.refreshd", "org.elden.npud"),
        "status": ("org.elden.refreshd", "org.elden.npud"),
        "powerkey": ("org.elden.powerkey-sleep",),
        "unlock": ("org.elden.unlockd",),
    }

    def needs_registration(item: str) -> bool:
        if item == "ota":
            return not any(path.is_file() for path in (
                root / "Library/LaunchAgents/org.elden.boot-healthy.plist",
                root / "Library/LaunchAgents/org.erhai.boot-healthy.plist",
                root / "System/Library/LaunchAgents/org.erhai.boot-healthy.plist",
                receipts / "org.elden.boot-healthy.no-autostart",
            ))
        return any(
            not (daemons / f"{label}.plist").is_file() and not (receipts / f"{label}.no-autostart").is_file()
            for label in labels.get(item, ())
        )

    batches: dict[str, list[str]] = {}
    for item in items:
        if item == "center" and not center_receipt and not center_exists:
            mode = "--install"
        elif not initialized and (has_center or (item in enrolled and not enrolled[item])):
            mode = "--install"
        elif needs_registration(item):
            mode = "--repair"
        else:
            mode = "--update"
        batches.setdefault(mode, []).append(item)

    if not batches:
        return []
    modern = "--install|--repair|--update)" in installer.read_text(encoding="utf-8")
    if "--repair" in batches and not modern:
        raise RuntimeError("配套工具包版本较旧，无法保留自启设置并修复服务。请下载新版 EldenCenter，在「组件与自启」中修复。")
    prefix = ["/bin/bash", str(installer), "--yes"]
    if dry_run:
        prefix.append("--dry-run")
    # Replacing the running host finishes last even when it needs repair.
    ordered = sorted(batches.items(), key=lambda pair: "center" in pair[1])
    if len(ordered) > 1 and not modern:
        commands = [shlex.join([*prefix, mode, ",".join(batch)]) for mode, batch in ordered]
        cmd = ["/bin/bash", "-c", " && ".join(commands)]
    else:
        cmd = prefix
        for mode, batch in ordered:
            cmd.extend([mode, ",".join(batch)])
    if os.geteuid() != 0:
        cmd = ["sudo", *cmd]
    return cmd


def verify_toolkit_catalog(toolkit_root: Path, tag: str, expected_sha256: str | None) -> None:
    """Verify the installer's own catalog, including renamed offline archives."""
    catalog = toolkit_root / "tools/components.json"
    if not catalog.is_file():
        if expected_sha256:
            raise ValueError("配套工具包缺少系统清单指定的组件清单。")
        return  # Older releases predate component catalogs.
    data = catalog.read_bytes()
    if expected_sha256 and hashlib.sha256(data).hexdigest() != expected_sha256:
        raise ValueError("配套工具包的组件清单摘要与系统不符。")
    if json.loads(data).get("tag") != tag:
        raise ValueError("系统与配套工具版本不符。")


def sync_release_toolkit(
    state: WizardState,
    args: argparse.Namespace,
    *,
    prebuilt_dir: Path,
    resolved_tag: str | None,
    expected_catalog_sha256: str | None = None,
    dry_run: bool = False,
) -> bool:
    """Download, verify, and apply the matching Release EldenCenter companion toolkit (non-fatal on miss)."""
    if getattr(args, "skip_toolkit", False):
        print(console.c_cyan("  [5b/5] 已按 --skip-toolkit 跳过配套软件联动更新。"))
        return False

    if not resolved_tag or resolved_tag == "latest":
        print(console.c_yellow("  [5b/5] 系统清单未锁定具体版本，已跳过软件联动更新。"))
        return False

    archive_path: Path | None = None
    explicit_archive = getattr(args, "toolkit_archive", None)
    if explicit_archive is not None:
        cand = Path(explicit_archive).expanduser().resolve()
        if not cand.is_file():
            raise FileNotFoundError(f"找不到指定的配套工具包：{cand}")
        sums_sibling = cand.parent / "SHA256SUMS.txt"
        if sums_sibling.is_file():
            entries = parse_toolkit_sha256sums(sums_sibling.read_text(encoding="utf-8"))
            expected = entries.get(cand.name)
            if expected and sha256_file(cand) != expected:
                raise RuntimeError(f"配套工具包 SHA-256 校验失败：{cand.name}")
        archive_path = cand
    elif (prebuilt_dir / "SHA256SUMS.txt").is_file():
        entries = parse_toolkit_sha256sums((prebuilt_dir / "SHA256SUMS.txt").read_text(encoding="utf-8"))
        picked = select_toolkit_archive_entry(entries, tag=resolved_tag)
        if picked and (prebuilt_dir / picked[0]).is_file():
            cand = prebuilt_dir / picked[0]
            if sha256_file(cand) != picked[1]:
                raise RuntimeError(f"本地配套工具包 SHA-256 校验失败：{cand.name}")
            archive_path = cand
    if archive_path is None and state.mirror_mode != "offline":
        if dry_run:
            print(console.c_cyan(f"  [DRY-RUN] [5b/5] 将同步拉取并安装 {resolved_tag} 对应 EldenCenter 配套套件（本机封签保权限）"))
            return True
        tk_dir = Path(state.work_dir) / "toolkit" / resolved_tag
        tk_dir.mkdir(parents=True, exist_ok=True)
        dl = tablet_downloads.TabletDownloads(resolved_tag).download
        sums_url = network._release_download_url(resolved_tag, "SHA256SUMS.txt")
        sums_path = dl(
            sums_url,
            tk_dir / "SHA256SUMS.txt",
            state=state,
            validator=lambda p: bool(parse_toolkit_sha256sums(p.read_text(encoding="utf-8"))),
        )
        entries = parse_toolkit_sha256sums(sums_path.read_text(encoding="utf-8"))
        picked = select_toolkit_archive_entry(entries, tag=resolved_tag)
        if picked is None:
            print(console.c_yellow(f"  [5b/5] Release {resolved_tag} 的 SHA256SUMS.txt 未包含配套工具压缩包，已跳过软件联动更新。"))
            return False
        name, expected_sha = picked
        archive_path = tk_dir / name
        if not (archive_path.is_file() and sha256_file(archive_path) == expected_sha):
            dl(
                network._release_download_url(resolved_tag, name),
                archive_path,
                state=state,
                expected_sha256=expected_sha,
            )

    if archive_path is None:
        return False

    if dry_run:
        print(console.c_cyan(f"  [DRY-RUN] [5b/5] 将解压并联动安装配套软件：{archive_path.name}"))
        return True

    with tempfile.TemporaryDirectory(prefix="elden-tk-sync-") as td:
        tk_root = safe_extract_tar_gz(archive_path, Path(td))
        verify_toolkit_catalog(tk_root, resolved_tag, expected_catalog_sha256)
        cmd = build_toolkit_sync_command(tk_root, dry_run=False)
        if not cmd:
            return False
        proc = subprocess.run(cmd, check=False)
        if proc.returncode == 3:
            message = "系统已写入，组件文件已安装，部分后台服务尚未启动。请在「登录项与扩展」允许后台运行后到 EldenCenter 组件页重试。"
            print(console.c_yellow(f"  [WARN] [5b/5] {message}"), file=sys.stderr)
            emit_gui_event("warn", message=message)
            return False
        if proc.returncode != 0:
            raise RuntimeError(f"配套软件安装脚本退出码 {proc.returncode}")
    print(console.c_green("  [5b/5] 已联动同步 EldenCenter 配套软件并用本机证书重新封签（原有权限保留）。"))
    return True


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
        info = check_remote_release(
            state,
            tag=args.release_tag,
            ask=True,
            include_prerelease=bool(args.include_prerelease),
        )
        print(json.dumps(info, indent=2, ensure_ascii=False))
        return 0

    writing = not (args.stage_only or args.dry_run)
    pending = work_root / "pending-restart"
    if writing and pending.is_file() and (session := boot_session()) and pending.read_text() == session:
        raise RuntimeError("系统已写入，请重启后再次检查。")

    if args.apply_staged:
        return run_apply_staged(state, args)

    if args.repair_menu:
        return repair_menu(state, args, writing=writing)

    console.print_banner("Y700 四代 · 平板本机一键自更新（免电脑 · 免 9008 · 自动回滚）")
    print(f"  镜像源   : {network.mirror_status_label(state)}")
    print(f"  缓存目录 : {work_root}")

    # 1. Gather local 10 TB322FC firmware files (from /Library/Firmware or --fw-dir)
    emit_gui_event("step", step=1, total=5, stage="firmware", title="收集本机固件", detail="正在从本机读取 10 份硬件专有固件…", percent=6)
    fw_stage = work_root / "fw-staged"
    fw_src = args.fw_dir.expanduser().resolve() if args.fw_dir else TABLET_FIRMWARE_ROOT
    if args.dry_run and not fw_src.is_dir():
        print(console.c_cyan(f"  [DRY-RUN] 将从 {fw_src} 收集本机 10 个专有固件 -> {fw_stage}"))
        fw_files: dict[str, Path] = {}
    else:
        fw_files = collect_local_tablet_firmware(fw_src, fw_stage)
        print(console.c_green(f"  [1/5] 已自动收集本机 10 个专有固件（来源：{fw_src}）"))

    # 2. Resolve scan anchor (disk.json + root-inventory.json + apple.trustcache) & calibrate to live sda19 seed
    emit_gui_event("step", step=2, total=5, stage="anchor", title="核对本机装机记录", detail="正在核对本机 APFS 系统盘容量与标识…", percent=15)
    cache_scan = work_root / "scan"
    live_disk = probe_live_tablet_root_disk()
    if not live_disk and writing:
        raise RuntimeError("未能核实平板系统盘及容量，已停止机内更新。请使用电脑端向导。")
    scan_dir = resolve_scan_anchor_dir(
        explicit_scan_dir=args.scan_dir.expanduser().resolve() if args.scan_dir else None,
        cache_scan_dir=cache_scan,
        dry_run=args.dry_run,
        root_uuid=live_disk["root_uuid"] if live_disk else "",
        gui=args.gui_progress,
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
    if tablet_downloads.auto_mirror_enabled():
        emit_gui_event("step", step=3, total=5, stage="download", title="自动测速择优下载源", detail="正在并发测速公益站与多路加速镜像，自动选用最快可用源…", percent=20)
        tablet_downloads.probe_fastest_mirror(
            state,
            tag=args.release_tag or "latest",
            allow_official=True,
            timeout_s=5.0,
        )
    emit_gui_event("step", step=3, total=5, stage="download", title="下载系统预编译包", detail=f"正在通过 {tablet_downloads.mirror_label(state.mirror_mode)} 拉取内核、驱动与图形预编译包（支持自动轮转兜底）…", percent=22)
    verified = verified_prebuilt(state, args, live_disk, writing=writing)
    emit_gui_event("step", step=3, total=5, stage="download", title="准备驱动补丁集", detail="正在校验并准备上游驱动补丁…", percent=52)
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
    emit_gui_event("step", step=4, total=5, stage="assemble", title="本地组装并校验系统", detail="正在无盘组装 BOOT.BIN 并核对全量切片完整性（约 30 秒）…", percent=62)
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
        prebuilt_dir=verified.directory,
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
        touch_bin = fw_files.get("novatek_ts_csot_3k_fw.bin")
        boot_sha = "dryrun" if args.dry_run else sha256_file(boot_bin)
        write_staged_apply_manifest(
            work_root,
            {
                "mode": "system",
                "boot_bin": str(boot_bin),
                "boot_sha256": boot_sha,
                "unixnu_efi": str(unixnu_efi) if unixnu_efi.is_file() else "",
                "touch_bin": str(touch_bin) if (touch_bin and touch_bin.is_file()) else "",
                "prebuilt_dir": str(verified.directory),
                "release_tag": verified.tag or "",
                "toolbox_components_sha256": verified.catalog_sha256,
                "update_uefi": bool(args.update_uefi),
                "skip_toolkit": bool(args.skip_toolkit),
                "force_battery": bool(args.force_battery),
                "mirror_mode": state.mirror_mode,
                "expected_sums_sha256": args.expected_sums_sha256 or "",
                "toolkit_archive": str(args.toolkit_archive.expanduser().resolve()) if args.toolkit_archive else "",
            },
        )
        print(console.c_green(f"PASS ✅ --stage-only 完成（未写入 ESP）：{boot_bin}"))
        emit_gui_event(
            "staged",
            mode="system",
            boot_bin=str(boot_bin),
            boot_sha256=boot_sha,
            release_tag=verified.tag or "",
            percent=78,
            detail="系统组装与校验全部通过，等待管理员授权写入启动区…",
        )
        return 0

    # 5. Apply atomically via elden-ota (ensure DRID v2 IDENTITY.BIN, optional UniXNU.efi & touch.bin, then BOOT.BIN)
    ota_prefix = ["sudo", str(ELDEN_OTA_BIN)] if os.geteuid() != 0 else [str(ELDEN_OTA_BIN)]
    boot_sha = "dryrun" if args.dry_run else sha256_file(boot_bin)
    apply_cmd = [*ota_prefix, "apply", str(boot_bin), "--expected-sha256", boot_sha]
    if args.reboot and getattr(args, "skip_toolkit", False):
        apply_cmd.append("--reboot")
    if args.force_battery:
        apply_cmd.append("--force-battery")

    if ota_supports_ensure_identity(ELDEN_OTA_BIN):
        id_cmd = [*ota_prefix, "ensure-identity", "--for-update"]
        if args.force_battery:
            id_cmd.append("--force-battery")
        console.run_cmd(id_cmd, dry_run=args.dry_run)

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
    try:
        sync_release_toolkit(
            state,
            args,
            prebuilt_dir=verified.directory,
            resolved_tag=verified.tag,
            expected_catalog_sha256=verified.catalog_sha256,
            dry_run=args.dry_run,
        )
    except Exception as exc:
        print(
            console.c_yellow(f"  [WARN] [5b/5] 固件已安全写入，但配套软件自动联动更新跳过（{exc}），重启后可在 EldenCenter 手动更新。"),
            file=sys.stderr,
        )
    if not args.dry_run:
        if session := boot_session():
            pending.write_text(session)
            try:
                os.chmod(pending, 0o644)
            except OSError:
                pass
        print(console.c_green("  [5/5] 写入完成，重启后生效。已保留 BOOT.PREV.BIN 回滚槽位。"))
        if args.reboot and not getattr(args, "skip_toolkit", False):
            subprocess.run(["/bin/sync"], check=False)
            reboot_cmd = ["sudo", "/sbin/reboot"] if os.geteuid() != 0 else ["/sbin/reboot"]
            subprocess.run(reboot_cmd, check=False)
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
    ap.add_argument("--include-prerelease", action="store_true", help="检查更新时包含 GitHub Pre-release 测试版")
    ap.add_argument("--auto-mirror", action="store_true", help="自动并发测速择优，并在超时/限速时自动在公益站与多路镜像间轮转")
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
    ap.add_argument("--toolkit-archive", type=Path, default=None, help="可选本地同版本配套工具 .tar.gz（离线联动更新 EldenCenter.app）")
    ap.add_argument("--skip-toolkit", action="store_true", help="仅更新系统固件，跳过同版本配套软件自动联动更新")
    ap.add_argument("--repair-menu", action="store_true", help="只修复当前系统的启动菜单程序")
    ap.add_argument("--update-uefi", action="store_true", help="同步原子更新 UniXNU.efi 与 3K 触控固件 touch.bin")
    ap.add_argument("--reboot", action="store_true", help="更新写入校验通过后自动重启")
    ap.add_argument("--force-battery", action="store_true", help="透传 --force-battery 给 elden-ota")
    ap.add_argument("--stage-only", action="store_true", help="仅组装并校验 BOOT.BIN，不调用 elden-ota 写入 ESP")
    ap.add_argument("--apply-staged", action="store_true", help="执行 --stage-only 已校验完成的写入与软件同步步骤")
    ap.add_argument("--gui-progress", action="store_true", help="输出结构化 JSON 进度事件供图形界面实时解析")
    ap.add_argument("--status-file", type=Path, default=None, help="同步将结构化进度事件追加到指定文件供提权阶段实时读取")
    ap.add_argument("--dry-run", action="store_true", help="仅预演命令不执行写入")
    args = ap.parse_args(argv)
    if args.gui_progress:
        os.environ["ELDEN_OTA_GUI_PROGRESS"] = "1"
    if args.auto_mirror:
        os.environ["ELDEN_OTA_AUTO_MIRROR"] = "1"
    if args.status_file is not None:
        os.environ["ELDEN_OTA_STATUS_FILE"] = str(args.status_file.expanduser().resolve())
    if args.repair_menu and (args.update_uefi or args.reboot):
        ap.error("--repair-menu 只修复菜单，请单独使用。")
    if args.apply_staged and (args.stage_only or args.check_only or args.probe_mirrors):
        ap.error("--apply-staged 不能与 --stage-only / --check-only / --probe-mirrors 同时使用。")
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
        # Exit 69 offers another mirror in the GUI. A changed release needs a fresh check.
        code = 69 if exc.retryable else 1
        emit_gui_event("error", code=code, mode=exc.mode, message=str(exc))
        print(f"{exc.mode}: {exc}", file=sys.stderr)
        return code
    except Exception as exc:
        emit_gui_event("error", code=1, message=str(exc))
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
