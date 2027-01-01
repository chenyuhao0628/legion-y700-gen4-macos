#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""TB322FC (`elden`) on-device installation transaction planner & safety wrapper (Plan B).

Runs inside the `elden-installer.img` Linux RAM environment on the tablet to bridge upstream's
`tools/installer/setup_server.py` + `tools/build-support/tablet.py` with TB322FC's strict
hardware safety contracts:
  1. Preflight safety checks: battery >= 50% (or external charger online), LUN0 `/dev/sda`
     `sda1..sda15` byte-exact verification against `boards/elden/board.toml`, LUN4 `boot_a`
     96 MiB verification, and local read-only 10-file firmware extraction via `elden_fw_extract.py`.
  2. Protected LUN0 GPT carving via `scripts/elden_gpt_carve.py` (never touches `LBA 6..5,972,391`;
     supports both 512 GB `447.74 GiB` and 256 GB `209.40 GiB` SKUs).
  3. Resumable state + stock backup (`gpt_main0.bin`, `gpt_backup0.bin`, `boot_a_ref.img`, `state.json`)
     stored on `macos_esp:/EFI/elden-installer/`.
  4. Compliant prebuilt verification against embedded `/opt/erhai/prebuilt.sha256` (`PREBUILT-SHA256SUMS`),
     staging the tablet's own extracted 10 firmware files (incl. `EldenAudio/aw882xx_acf.bin` and
     `Sm8750Video-elden/vpu35_4v.mbn`) before invoking on-tablet APFS/KC/`BOOT.BIN` assembly.
  5. Atomic final `boot_a` AVB signing via `scripts/elden-sign-boot.py --match-reference-rollback`
     (inheriting live/backed-up `boot_a` `props` & `rollback_index` so locked-BL green boot stays intact)
     followed by `O_DIRECT`/`fsync` write + full SHA-256 readback verification.
"""
from __future__ import annotations

import argparse
from collections import deque
from dataclasses import dataclass
import hashlib
import http.client
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import socket
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid
import zlib

INSTALLER_DIR = Path(__file__).resolve().parent
if str(INSTALLER_DIR) not in sys.path:
    sys.path.insert(0, str(INSTALLER_DIR))
from elden_clock import MIN_VALID_CLOCK_EPOCH, is_cert_time_error, sync_system_clock

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_BOARD = REPO_ROOT / "boards/elden/board.toml"
DEFAULT_CONFIG = REPO_ROOT / "config/elden_config.toml"
DEFAULT_PREBUILT_SUMS = Path("/opt/erhai/prebuilt.sha256")
ESP_STATE_REL = Path("EFI/elden-installer/state.json")

BOOT_PARTITION_BYTES = 100_663_296  # 96 MiB
SECTOR_BYTES = 4096
PRIMARY_GPT_BYTES = 24_576  # LBA 0..5 ONLY (LBA 6 starts protected sda1 proinfo)
BACKUP_GPT_BYTES = 20_480   # 5 sectors (16 KiB entries + 4 KiB backup header)
MIN_BATTERY_PCT = 50
GITHUB_MIRROR_PREFIXES: tuple[str, ...] = (
    "https://gh-proxy.org/",
    "https://wget.la/",
    "https://hk.gh-proxy.org/",
)
OFFICIAL_MIRROR_SITE = "https://elden.0v0.live"
OFFICIAL_MIRROR_INDEX = f"{OFFICIAL_MIRROR_SITE}/api/v1/downloads/manifest"
OFFICIAL_MIRROR_SENTINEL = "official:"
OFFICIAL_RELEASE_REPO = "chenyuhao0628/legion-y700-gen4-macos"
OFFICIAL_RANGE_BLOCK_BYTES = 4 << 20  # PR #68: 4 MiB sequential Range blocks for elden.0v0.live

DOWNLOAD_READ_CHUNK_BYTES = 64 * 1024
FAILOVER_SOCKET_TIMEOUT_S = 15.0
LOW_SPEED_GRACE_S = 6.0
LOW_SPEED_WINDOW_S = 15.0
LOW_SPEED_MIN_BPS = 32 * 1024  # 32 KiB/s sustained threshold on non-final candidates
LOW_SPEED_MIN_FILE_BYTES = 256 * 1024

_PREFERRED_GITHUB_MIRROR: str | None = None
_OFFICIAL_MANIFEST_CACHE: dict | None = None

_OFFICIAL_RELEASE_TAG_RE = re.compile(
    r"^https://github\.com/" + re.escape(OFFICIAL_RELEASE_REPO) + r"/releases/download/([^/]+)/([^/?#]+)$"
)
_OFFICIAL_RELEASE_LATEST_RE = re.compile(
    r"^https://github\.com/" + re.escape(OFFICIAL_RELEASE_REPO) + r"/releases/latest/download/([^/?#]+)$"
)
_CONTENT_RANGE_RE = re.compile(r"^bytes\s+(\d+)-(\d+)/(\d+|\*)$")


class DownloadStalledError(TimeoutError):
    """Raised when a non-final download source stays below minimum throughput for the stall window."""


def _parse_official_release_asset(url: str) -> tuple[str, str] | None:
    """Return (tag, filename) when `url` is a release asset of this repo eligible for elden.0v0.live."""
    m = _OFFICIAL_RELEASE_TAG_RE.match(url)
    if m:
        return m.group(1), m.group(2)
    m = _OFFICIAL_RELEASE_LATEST_RE.match(url)
    if m:
        return "latest", m.group(1)
    return None


def _resolve_official_mirror_asset(
    raw_url: str,
    expected_sha256: str = "",
    *,
    timeout_s: float = 15.0,
    user_agent: str = "elden-installer/1.0",
) -> tuple[str, str, int]:
    """Lazily query elden.0v0.live manifest and validate tag, path, size, and SHA-256."""
    global _OFFICIAL_MANIFEST_CACHE
    parsed = _parse_official_release_asset(raw_url)
    if parsed is None:
        raise ValueError(f"URL is not an official {OFFICIAL_RELEASE_REPO} release asset: {raw_url}")
    want_tag, filename = parsed
    if _OFFICIAL_MANIFEST_CACHE is None:
        req = urllib.request.Request(OFFICIAL_MIRROR_INDEX, headers={"User-Agent": user_agent})
        with urllib.request.urlopen(req, timeout=timeout_s) as resp:
            payload = json.loads(resp.read(4 << 20).decode("utf-8"))
        releases = payload.get("releases")
        if not isinstance(releases, list):
            raise ValueError("官网镜像清单格式异常")
        _OFFICIAL_MANIFEST_CACHE = payload

    # The standalone touch installer does not ship the desktop wizard package.
    # Pin explicit tags across channels and never choose a preview for "latest".
    selected = next((
        row for row in _OFFICIAL_MANIFEST_CACHE["releases"]
        if isinstance(row, dict) and (
            row.get("prerelease", False) is False if want_tag == "latest" else row.get("tag") == want_tag
        )
    ), None)
    if selected is None:
        raise ValueError(f"官网镜像尚未同步指定版本 {want_tag}")
    tag = str(selected.get("tag") or "")
    if not re.fullmatch(r"v[0-9]+(?:\.[0-9]+)*-elden", tag):
        raise ValueError("官网镜像版本标签异常")
    if not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_.+-]{0,200}", filename):
        raise ValueError("官网镜像文件名异常")
    matches = [a for a in selected.get("assets") or [] if isinstance(a, dict) and a.get("name") == filename]
    asset = matches[0] if len(matches) == 1 else None
    if not isinstance(asset, dict):
        raise ValueError(f"官网镜像缺少 {filename}")
    sha = str(asset.get("sha256") or "").lower()
    path = f"/downloads/{tag}/{sha}/{filename}"
    size = asset.get("size")
    if (
        not re.fullmatch(r"[0-9a-f]{64}", sha)
        or asset.get("path") != path
        or type(size) is not int
        or not (0 < size <= (2 << 30))
    ):
        raise ValueError(f"官网镜像条目 {filename} 校验元数据异常")
    want = expected_sha256.lower().strip()
    if want and sha != want:
        raise ValueError(f"官网镜像 {filename} 摘要不匹配 ({sha[:12]} != {want[:12]})")
    return f"{OFFICIAL_MIRROR_SITE}{path}", sha, size


def _mirror_label(cand_url: str, original_url: str) -> str:
    if cand_url.startswith(OFFICIAL_MIRROR_SENTINEL):
        return "官网公益镜像 (elden.0v0.live)"
    if cand_url == original_url:
        return "GitHub 直连"
    for prefix in GITHUB_MIRROR_PREFIXES:
        if cand_url.startswith(prefix):
            return prefix.removeprefix("https://").rstrip("/")
    return "当前下载源"


def candidate_download_urls(url: str) -> list[str]:
    """Return ordered URLs for GitHub assets with China-friendly mirror failover and official mirror fallback.

    Non-GitHub URLs (e.g. Apple CDN or already-proxied URLs) are returned as-is.
    Order (when no preferred mirror is cached):
      1. Direct GitHub (with short probe timeout)
      2. Public GitHub proxies (`gh-proxy.org`, `wget.la`, `hk.gh-proxy.org`)
      3. Official community mirror (`elden.0v0.live`, 4 MiB sequential Range fallback) for this repo's Release assets only.
    Once a mirror succeeds, `_PREFERRED_GITHUB_MIRROR` is cached so subsequent files hit it immediately.
    """
    if not url.startswith(("https://github.com/", "https://raw.githubusercontent.com/")):
        return [url]
    official_eligible = _parse_official_release_asset(url) is not None
    official_cand = f"{OFFICIAL_MIRROR_SENTINEL}{url}"
    candidates: list[str] = []
    if _PREFERRED_GITHUB_MIRROR is not None:
        if _PREFERRED_GITHUB_MIRROR == OFFICIAL_MIRROR_SENTINEL:
            if official_eligible:
                candidates.append(official_cand)
        else:
            candidates.append((_PREFERRED_GITHUB_MIRROR + url) if _PREFERRED_GITHUB_MIRROR else url)
    # If an explicit HTTP(S) proxy is configured, try direct via proxy first
    has_proxy = bool(os.environ.get("https_proxy") or os.environ.get("HTTPS_PROXY") or os.environ.get("http_proxy") or os.environ.get("HTTP_PROXY"))
    if has_proxy and url not in candidates:
        candidates.append(url)
    # Try direct first with a short connect timeout (or mirrors right after if direct times out)
    if url not in candidates:
        candidates.append(url)
    for prefix in GITHUB_MIRROR_PREFIXES:
        mirrored = prefix + url
        if mirrored not in candidates:
            candidates.append(mirrored)
    if official_eligible and official_cand not in candidates:
        candidates.append(official_cand)
    return candidates


def _remember_github_mirror(original_url: str, succeeded_url: str) -> None:
    global _PREFERRED_GITHUB_MIRROR
    if not original_url.startswith(("https://github.com/", "https://raw.githubusercontent.com/")):
        return
    if succeeded_url == OFFICIAL_MIRROR_SENTINEL or succeeded_url.startswith(OFFICIAL_MIRROR_SENTINEL):
        _PREFERRED_GITHUB_MIRROR = OFFICIAL_MIRROR_SENTINEL
    elif succeeded_url == original_url:
        _PREFERRED_GITHUB_MIRROR = ""
    elif succeeded_url.endswith(original_url):
        _PREFERRED_GITHUB_MIRROR = succeeded_url[: -len(original_url)]


def _clear_preferred_if_matches(original_url: str, failed_cand: str) -> None:
    global _PREFERRED_GITHUB_MIRROR
    if _PREFERRED_GITHUB_MIRROR is None:
        return
    if _PREFERRED_GITHUB_MIRROR == OFFICIAL_MIRROR_SENTINEL:
        if failed_cand.startswith(OFFICIAL_MIRROR_SENTINEL):
            _PREFERRED_GITHUB_MIRROR = None
    else:
        pref_url = (_PREFERRED_GITHUB_MIRROR + original_url) if _PREFERRED_GITHUB_MIRROR else original_url
        if failed_cand == pref_url:
            _PREFERRED_GITHUB_MIRROR = None


class _LowSpeedGuard:
    """Sliding-window minimum-throughput guard to break out of trickle-throttled connections."""

    def __init__(
        self,
        *,
        enabled: bool,
        initial_bytes: int,
        total_bytes: int,
        grace_s: float = LOW_SPEED_GRACE_S,
        window_s: float = LOW_SPEED_WINDOW_S,
        min_bps: float = LOW_SPEED_MIN_BPS,
        min_file_bytes: int = LOW_SPEED_MIN_FILE_BYTES,
    ) -> None:
        self.enabled = enabled and (total_bytes == 0 or total_bytes >= min_file_bytes)
        self.total_bytes = total_bytes
        self.grace_s = grace_s
        self.window_s = window_s
        self.min_bps = min_bps
        now = time.monotonic()
        self.start_t = now
        self.samples: deque[tuple[float, int]] = deque([(now, initial_bytes)])

    def update(self, done_bytes: int) -> None:
        if not self.enabled:
            return
        if self.total_bytes > 0 and done_bytes >= self.total_bytes:
            return
        now = time.monotonic()
        self.samples.append((now, done_bytes))
        while len(self.samples) > 1 and (now - self.samples[1][0]) >= self.window_s:
            self.samples.popleft()
        if (now - self.start_t) < self.grace_s:
            return
        oldest_t, oldest_b = self.samples[0]
        span = now - oldest_t
        if span >= self.window_s:
            rate = (done_bytes - oldest_b) / span
            if rate < self.min_bps:
                raise DownloadStalledError(
                    f"下载速率过慢 ({rate / 1024:.1f} KiB/s < {self.min_bps / 1024:.0f} KiB/s，持续 {span:.0f}s)"
                )


def _read_chunk(resp, size: int = DOWNLOAD_READ_CHUNK_BYTES) -> bytes:
    """Use non-accumulating `read1` when available so trickle links cannot block low-speed detection."""
    reader = getattr(resp, "read1", None)
    if callable(reader):
        return reader(size)
    return resp.read(size)


def _is_resumable_network_error(exc: Exception) -> bool:
    if isinstance(exc, (urllib.error.HTTPError, ValueError, FileNotFoundError)):
        return False
    return isinstance(
        exc,
        (
            DownloadStalledError,
            TimeoutError,
            socket.timeout,
            ConnectionError,
            http.client.IncompleteRead,
            urllib.error.URLError,
            OSError,
        ),
    )


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    if not spec or not spec.loader:
        raise RuntimeError(f"Cannot load module {path}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


@dataclass(frozen=True)
class PowerStatus:
    battery_pct: int | None
    charger_online: bool

    @property
    def safe_to_flash(self) -> bool:
        if self.charger_online:
            return True
        return self.battery_pct is not None and self.battery_pct >= MIN_BATTERY_PCT


def read_linux_power_status(sysfs_root: Path = Path("/sys/class/power_supply")) -> PowerStatus:
    """Read battery percentage and external charger status from Linux sysfs."""
    batt_pct: int | None = None
    charger = False
    if not sysfs_root.is_dir():
        return PowerStatus(None, False)
    for supply in sorted(sysfs_root.iterdir()):
        type_f = supply / "type"
        if not type_f.is_file():
            continue
        try:
            stype = type_f.read_text(errors="ignore").strip().lower()
        except (OSError, TypeError):
            continue
        if stype == "battery":
            cap_f = supply / "capacity"
            if cap_f.is_file():
                try:
                    batt_pct = int(cap_f.read_text().strip())
                except (OSError, ValueError, TypeError):
                    pass
        elif stype in ("usb", "usb_pd", "usb_c", "mains", "wireless"):
            on_f = supply / "online"
            if on_f.is_file():
                try:
                    if on_f.read_text().strip() == "1":
                        charger = True
                except (OSError, TypeError):
                    pass
    return PowerStatus(batt_pct, charger)


def parse_prebuilt_sums(sums_path: Path) -> dict[str, str]:
    """Parse PREBUILT-SHA256SUMS into {filename: sha256}."""
    result: dict[str, str] = {}
    for line in sums_path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if len(parts) != 2 or len(parts[0]) != 64:
            raise ValueError(f"Malformed PREBUILT-SHA256SUMS line: {line!r}")
        result[parts[1]] = parts[0].lower()
    for req in (
        "elden-prebuilt-boot.tar.zst",
        "elden-prebuilt-kernel.tar.zst",
        "elden-prebuilt-userland.tar.zst",
        "prebuilt-manifest.json",
    ):
        if req not in result:
            raise ValueError(f"PREBUILT-SHA256SUMS missing required entry '{req}'")
    return result


def inspect_lun0_device(lun0_dev: Path, *, board_toml: Path = DEFAULT_BOARD,
                        clean_install: bool = False,
                        deep_clean: bool = False) -> dict:
    """Read both GPTs from the actual ends of the disk before planning or updating."""
    gpt = _load_module("elden_gpt_carve", REPO_ROOT / "scripts/elden_gpt_carve.py")
    with lun0_dev.open("rb") as disk:
        primary = disk.read(PRIMARY_GPT_BYTES)
        info = gpt.read_lun0_metadata(primary, board_toml, rebuild_userdata=deep_clean)
        if disk.seek(0, os.SEEK_END) != info["total_sectors"] * SECTOR_BYTES:
            raise ValueError("LUN0 实际容量与分区表不符，请检查主表和尾表。")
        disk.seek(-BACKUP_GPT_BYTES, os.SEEK_END)
        backup = disk.read(BACKUP_GPT_BYTES)
    if deep_clean:
        planning_primary, _ = gpt.clean_stock_gpt_pair(primary, backup, board_toml=board_toml)
        info = gpt.inspect_lun0_gpt(planning_primary, board_toml)
    else:
        gpt.validate_backup_gpt(primary, backup, info)
        if clean_install:
            planning_primary = gpt.clean_install_input(primary, info, board_toml)
        else:
            gpt.validate_lun0_ranges(info)
            planning_primary = primary
    parts = gpt.installed_partitions(info, allow_legacy_shared=True, allow_unknown_tail=True)
    digest = hashlib.sha256(primary + backup).hexdigest()
    return {
        "unknown_partitions": gpt.check_known_tail(info),
        "legacy_shared_data": "shared_data" in parts
            and uuid.UUID(parts["shared_data"]["type_guid"]) == gpt.GUID_MS_BASIC_DATA,
        "disk_sectors": info["total_sectors"],
        "disk_gib": info["approx_decimal_gb"],
        "already_carved": {"macos", "macos_esp", "macos_nvram"} <= parts.keys(),
        "existing_partitions": parts,
        "original_primary_gpt_bytes": primary,
        "original_backup_gpt_bytes": backup,
        "planning_primary": planning_primary,
        "gpt_digest": digest,
        "overlap_digest": digest if clean_install and planning_primary != primary else None,
    }


def plan_lun0_carve_from_device(
    lun0_dev: Path,
    *,
    board_toml: Path = DEFAULT_BOARD,
    android_userdata_gib: float = 0.0,
) -> dict:
    """Only explicit repartitioning needs a new layout."""
    device = inspect_lun0_device(lun0_dev, board_toml=board_toml)
    return plan_lun0_carve(device, board_toml=board_toml, android_userdata_gib=android_userdata_gib)


def plan_lun0_carve(device: dict, *, board_toml: Path, android_userdata_gib: float) -> dict:
    gpt = _load_module("elden_gpt_carve", REPO_ROOT / "scripts/elden_gpt_carve.py")
    carved = gpt.carve_lun0_gpt(
        device["planning_primary"],
        board_toml=board_toml,
        userdata_gib=max(1, round(android_userdata_gib)),
    )
    return carve_plan(device, carved)


def carve_plan(device: dict, carved: dict) -> dict:
    return {
        **device,
        "primary_gpt_bytes": carved["primary_blob"],
        "backup_gpt_bytes": carved["backup_blob"],
        "backup_start_lba": int(carved["layout"]["backup_gpt_start_lba"]),
        "layout": carved["layout"],
    }


def _download_official_ranges(
    off_url: str,
    part: Path,
    off_size: int,
    *,
    start_off: int,
    timeout_s: float,
    user_agent: str,
    has_fallback: bool,
    progress_cb=None,
) -> None:
    """Download from elden.0v0.live via single-connection sequential 4 MiB Range blocks (PR #68)."""
    done = start_off if (0 < start_off < off_size) else 0
    if done == 0:
        part.unlink(missing_ok=True)
    guard = _LowSpeedGuard(enabled=has_fallback, initial_bytes=done, total_bytes=off_size)
    mode = "r+b" if (done > 0 and part.is_file()) else "wb"
    if mode == "wb":
        done = 0
    with part.open(mode) as out:
        if done > 0:
            out.seek(done)
            out.truncate(done)
        if off_size <= OFFICIAL_RANGE_BLOCK_BYTES and done == 0:
            req = urllib.request.Request(off_url, headers={"User-Agent": user_agent})
            with urllib.request.urlopen(req, timeout=timeout_s) as resp:
                while True:
                    chunk = _read_chunk(resp, DOWNLOAD_READ_CHUNK_BYTES)
                    if not chunk:
                        break
                    out.write(chunk)
                    done += len(chunk)
                    if progress_cb:
                        progress_cb(done, off_size)
                    guard.update(done)
            if done != off_size:
                raise IOError(f"Incomplete official mirror download: {done}/{off_size} bytes")
            return
        blk_start = done
        while blk_start < off_size:
            blk_end = min(off_size, blk_start + OFFICIAL_RANGE_BLOCK_BYTES) - 1
            want_len = blk_end - blk_start + 1
            req = urllib.request.Request(
                off_url,
                headers={"User-Agent": user_agent, "Range": f"bytes={blk_start}-{blk_end}"},
            )
            with urllib.request.urlopen(req, timeout=timeout_s) as resp:
                status = getattr(resp, "status", 200)
                cr = resp.headers.get("Content-Range")
                if status != 206 or cr != f"bytes {blk_start}-{blk_end}/{off_size}":
                    raise ValueError(f"官网镜像分段响应不匹配 (status={status}, Content-Range={cr!r})")
                blk_got = 0
                while blk_got < want_len:
                    chunk = _read_chunk(resp, min(DOWNLOAD_READ_CHUNK_BYTES, want_len - blk_got))
                    if not chunk:
                        break
                    out.write(chunk)
                    blk_got += len(chunk)
                    done += len(chunk)
                    if progress_cb:
                        progress_cb(done, off_size)
                    guard.update(done)
                if blk_got != want_len:
                    raise IOError(f"官网镜像分段不完整 ({blk_got}/{want_len} bytes)")
            blk_start = blk_end + 1


def download_file_verified(
    source_url_or_path: str | Path,
    dest_path: Path,
    expected_sha256: str = "",
    progress_cb=None,
    timeout_s: float = 60.0,
    *,
    validator=None,
    user_agent: str = "elden-installer/1.0",
    status_cb=None,
) -> Path:
    """Stream-download (HTTP/HTTPS with proxy, low-speed failover, Range resume & official mirror fallback) and verify SHA-256."""
    expected = expected_sha256.lower().strip()
    dest_path.parent.mkdir(parents=True, exist_ok=True)
    if dest_path.is_file() and expected and sha256_file(dest_path) == expected:
        if progress_cb:
            progress_cb(dest_path.stat().st_size, dest_path.stat().st_size)
        return dest_path

    part = dest_path.with_name(dest_path.name + ".part")
    part.unlink(missing_ok=True)
    src_str = str(source_url_or_path)

    try:
        if src_str.startswith(("http://", "https://")):
            if src_str.startswith("https://") and time.time() < MIN_VALID_CLOCK_EPOCH:
                sync_system_clock()
            urls = candidate_download_urls(src_str)
            last_err: Exception | None = None
            clock_retried = False
            resumable_part = False
            for idx, cand_url in enumerate(urls):
                has_fallback = idx + 1 < len(urls)
                if idx == 0 and has_fallback and cand_url == src_str and _PREFERRED_GITHUB_MIRROR is None:
                    eff_timeout = min(timeout_s, 10.0)
                elif has_fallback:
                    eff_timeout = min(timeout_s, FAILOVER_SOCKET_TIMEOUT_S)
                else:
                    eff_timeout = timeout_s

                clean_retried = False
                while True:
                    resume_off = (
                        part.stat().st_size
                        if (resumable_part and expected and part.is_file() and part.stat().st_size > 0)
                        else 0
                    )
                    if resume_off == 0:
                        part.unlink(missing_ok=True)
                    used_resume = False
                    try:
                        if cand_url.startswith(OFFICIAL_MIRROR_SENTINEL):
                            off_url, off_sha, off_size = _resolve_official_mirror_asset(
                                src_str, expected, timeout_s=min(eff_timeout, FAILOVER_SOCKET_TIMEOUT_S), user_agent=user_agent
                            )
                            start_off = resume_off if (0 < resume_off < off_size) else 0
                            used_resume = start_off > 0
                            _download_official_ranges(
                                off_url,
                                part,
                                off_size,
                                start_off=start_off,
                                timeout_s=eff_timeout,
                                user_agent=user_agent,
                                has_fallback=has_fallback,
                                progress_cb=progress_cb,
                            )
                            want_sha = expected or off_sha
                            got = sha256_file(part)
                            if got != want_sha:
                                if used_resume and not clean_retried:
                                    part.unlink(missing_ok=True)
                                    resumable_part = False
                                    clean_retried = True
                                    continue
                                raise ValueError(f"SHA-256 mismatch for {dest_path.name}: got {got}, expected {want_sha}")
                            if validator is not None:
                                validator(part)
                            _remember_github_mirror(src_str, OFFICIAL_MIRROR_SENTINEL)
                            os.replace(part, dest_path)
                            return dest_path

                        headers = {"User-Agent": user_agent}
                        if resume_off > 0:
                            headers["Range"] = f"bytes={resume_off}-"
                        req = urllib.request.Request(cand_url, headers=headers)
                        with urllib.request.urlopen(req, timeout=eff_timeout) as resp:
                            status = getattr(resp, "status", 200)
                            cl_raw = resp.headers.get("Content-Length")
                            cl_int = int(cl_raw) if cl_raw and cl_raw.isdigit() else 0
                            if resume_off > 0:
                                cr = resp.headers.get("Content-Range") or ""
                                m_cr = _CONTENT_RANGE_RE.match(cr.strip())
                                if status == 206 and m_cr and int(m_cr.group(1)) == resume_off:
                                    used_resume = True
                                    done = resume_off
                                    total = int(m_cr.group(3)) if m_cr.group(3).isdigit() else (resume_off + cl_int if cl_int else 0)
                                elif status == 200:
                                    resume_off = 0
                                    used_resume = False
                                    done = 0
                                    total = cl_int
                                else:
                                    raise ValueError(f"Unexpected Range response for {dest_path.name}: status={status}, Content-Range={cr!r}")
                            else:
                                done = 0
                                total = cl_int

                            guard = _LowSpeedGuard(enabled=has_fallback, initial_bytes=done, total_bytes=total)
                            open_mode = "r+b" if used_resume else "wb"
                            with part.open(open_mode) as out:
                                if used_resume:
                                    out.seek(done)
                                    out.truncate(done)
                                while True:
                                    chunk = _read_chunk(resp, DOWNLOAD_READ_CHUNK_BYTES)
                                    if not chunk:
                                        break
                                    out.write(chunk)
                                    done += len(chunk)
                                    if progress_cb:
                                        progress_cb(done, total)
                                    guard.update(done)
                            if total > 0 and done != total:
                                raise IOError(f"Incomplete download for {dest_path.name}: {done}/{total} bytes")

                        if expected:
                            got = sha256_file(part)
                            if got != expected:
                                if used_resume and not clean_retried:
                                    part.unlink(missing_ok=True)
                                    resumable_part = False
                                    clean_retried = True
                                    continue
                                raise ValueError(f"SHA-256 mismatch for {dest_path.name}: got {got}, expected {expected}")
                        if validator is not None:
                            validator(part)
                        _remember_github_mirror(src_str, cand_url)
                        os.replace(part, dest_path)
                        return dest_path
                    except Exception as exc:
                        last_err = exc
                        if is_cert_time_error(exc) and not clock_retried:
                            part.unlink(missing_ok=True)
                            resumable_part = False
                            clock_retried = True
                            if sync_system_clock(force=True).get("ok"):
                                continue
                        if (
                            isinstance(exc, urllib.error.HTTPError)
                            and exc.code == 416
                            and resume_off > 0
                            and not clean_retried
                        ):
                            part.unlink(missing_ok=True)
                            resumable_part = False
                            clean_retried = True
                            continue
                        if isinstance(exc, DownloadStalledError):
                            _clear_preferred_if_matches(src_str, cand_url)
                        if _is_resumable_network_error(exc) and expected and part.is_file() and part.stat().st_size > 0:
                            resumable_part = True
                        else:
                            part.unlink(missing_ok=True)
                            resumable_part = False
                        break
                if has_fallback:
                    if status_cb:
                        status_cb(
                            f"{_mirror_label(cand_url, src_str)} 过慢或中断，正在切换下一个源 ({idx + 2}/{len(urls)})…"
                        )
                    continue
            assert last_err is not None
            if is_cert_time_error(last_err):
                utc_now = time.strftime("%Y-%m-%d %H:%M:%S UTC", time.gmtime())
                raise RuntimeError(
                    f"系统时钟落后导致 HTTPS 证书校验失败（当前平板时间 {utc_now}，自动网络校时失败，请检查 Wi-Fi/代理）: {last_err}"
                ) from last_err
            raise last_err
        else:
            src_p = Path(src_str)
            if not src_p.is_file():
                raise FileNotFoundError(f"Missing local artifact: {src_p}")
            total = src_p.stat().st_size
            done = 0
            h = hashlib.sha256()
            with src_p.open("rb") as inp, part.open("wb") as out:
                while True:
                    chunk = inp.read(1 << 20)
                    if not chunk:
                        break
                    out.write(chunk)
                    h.update(chunk)
                    done += len(chunk)
                    if progress_cb:
                        progress_cb(done, total)
            got = h.hexdigest()
            if expected and got != expected:
                raise ValueError(f"SHA-256 mismatch for {dest_path.name}: got {got}, expected {expected}")
            if validator is not None:
                validator(part)
            os.replace(part, dest_path)
            return dest_path
    except Exception:
        part.unlink(missing_ok=True)
        raise


def download_and_verify_prebuilt(
    source_base: str | Path,
    sums_path: Path,
    dest_dir: Path,
    cfg: dict,
    progress_cb=None,
    *,
    allow_remote_sums: bool = True,
    status_cb=None,
) -> dict[str, Path]:
    """Download all 4 Plan A prebuilt artifacts, verify SHA-256s, and pass compliance audit.

    When `source_base` is an HTTP(S) Release URL and `allow_remote_sums=True`, fetches the Release's
    current `PREBUILT-SHA256SUMS` (falling back to embedded `sums_path` if unavailable) so hotfix
    Release refreshes (such as Issue #8/#9 boot/kernel updates) never brick existing installer images,
    while still enforcing `prebuilt-manifest.json` internal digest consistency and full zero-Apple /
    zero-vendor-FW compliance audit via `verify_prebuilt_dist()`.
    """
    dest_dir.mkdir(parents=True, exist_ok=True)
    src_str = str(source_base).rstrip("/")
    is_http = src_str.startswith(("http://", "https://"))

    active_sums_path = sums_path
    if is_http and src_str.startswith("https://") and time.time() < MIN_VALID_CLOCK_EPOCH:
        sync_system_clock()
    if allow_remote_sums:
        remote_sums_dst = dest_dir / "PREBUILT-SHA256SUMS.remote"
        if is_http:
            sums_raw_url = f"{src_str}/PREBUILT-SHA256SUMS"
            sums_clock_retried = False
            last_sums_err: Exception | None = None
            for cand_url in candidate_download_urls(sums_raw_url):
                while True:
                    try:
                        if cand_url.startswith(OFFICIAL_MIRROR_SENTINEL):
                            off_url, off_sha, _ = _resolve_official_mirror_asset(sums_raw_url, timeout_s=10.0)
                            req = urllib.request.Request(off_url, headers={"User-Agent": "elden-installer/1.0"})
                            with urllib.request.urlopen(req, timeout=10.0) as resp:
                                raw_sums = resp.read()
                            if hashlib.sha256(raw_sums).hexdigest() != off_sha:
                                raise ValueError("官网镜像 PREBUILT-SHA256SUMS 摘要不符")
                        else:
                            req = urllib.request.Request(cand_url, headers={"User-Agent": "elden-installer/1.0"})
                            with urllib.request.urlopen(req, timeout=10.0) as resp:
                                raw_sums = resp.read()
                        if not (0 < len(raw_sums) < 65536):
                            raise ValueError(f"Unexpected remote PREBUILT-SHA256SUMS size: {len(raw_sums)} bytes")
                        remote_sums_dst.write_bytes(raw_sums)
                        parse_prebuilt_sums(remote_sums_dst)
                        _remember_github_mirror(sums_raw_url, cand_url)
                        active_sums_path = remote_sums_dst
                        break
                    except (urllib.error.URLError, OSError, TimeoutError, ValueError) as exc:
                        last_sums_err = exc
                        remote_sums_dst.unlink(missing_ok=True)
                        if is_cert_time_error(exc) and not sums_clock_retried:
                            sums_clock_retried = True
                            if sync_system_clock(force=True).get("ok"):
                                continue
                    break
                if active_sums_path == remote_sums_dst:
                    break
            if active_sums_path != remote_sums_dst:
                remote_sums_dst.unlink(missing_ok=True)
                print(
                    f"[elden-tablet-install] WARN 刷新远端 PREBUILT-SHA256SUMS 失败（{last_sums_err}），"
                    f"回退到内置校验表：{sums_path}",
                    file=sys.stderr,
                )
        else:
            local_sums = Path(src_str) / "PREBUILT-SHA256SUMS"
            if local_sums.is_file():
                parse_prebuilt_sums(local_sums)
                active_sums_path = local_sums

    sums = parse_prebuilt_sums(active_sums_path)
    order = (
        "prebuilt-manifest.json",
        "elden-prebuilt-boot.tar.zst",
        "elden-prebuilt-kernel.tar.zst",
        "elden-prebuilt-userland.tar.zst",
    )
    out_files: dict[str, Path] = {}

    for idx, name in enumerate(order):
        src = f"{src_str}/{name}" if is_http else str(Path(src_str) / name)

        def _file_prog(done_b: int, total_b: int, i: int = idx, fname: str = name) -> None:
            if progress_cb:
                progress_cb(fname, i, len(order), done_b, total_b)

        out_files[name] = download_file_verified(
            src,
            dest_dir / name,
            sums[name],
            progress_cb=_file_prog,
            status_cb=status_cb,
        )

    # Cross-check prebuilt-manifest.json archive digests against PREBUILT-SHA256SUMS
    manifest = json.loads((dest_dir / "prebuilt-manifest.json").read_text(encoding="utf-8"))
    for key, info in manifest.get("archives", {}).items():
        fn = info.get("filename")
        want_sha = (info.get("sha256") or "").lower()
        if fn in sums and want_sha and want_sha != sums[fn]:
            raise ValueError(
                f"Digest conflict between prebuilt-manifest.json ({want_sha[:12]}) and PREBUILT-SHA256SUMS ({sums[fn][:12]}) for {fn}"
            )

    # Write verified PREBUILT-SHA256SUMS beside downloaded artifacts and run fail-closed compliance audit
    final_sums = dest_dir / "PREBUILT-SHA256SUMS"
    if active_sums_path.resolve() != final_sums.resolve():
        shutil.copyfile(active_sums_path, final_sums)
    (dest_dir / "PREBUILT-SHA256SUMS.remote").unlink(missing_ok=True)
    pack_mod = _load_module("elden_pack_prebuilt", REPO_ROOT / "scripts/builder/elden-pack-prebuilt.py")
    violations = pack_mod.verify_prebuilt_dist(dest_dir, cfg, for_install=True)
    if violations:
        raise ValueError("Prebuilt archive compliance audit FAILED: " + "; ".join(violations[:5]))
    return out_files


def ensure_reference_boot_a(boot_a_dev: Path, backup_dir: Path, *, allow_non_aosp: bool = False) -> Path | None:
    """Persist a verified 96 MiB AVB reference copy of boot_{slot} so rollback_index & props survive resumes.

    On Route 2 (unlocked BL, `allow_non_aosp=True`), OEM-key stock boot partitions (e.g. ZUXOS .259/.358)
    do not block installation: returns None if the stock boot is not AOSP-testkey valid so the engine can
    write a padded 96 MiB GKI v4 boot image directly.
    """
    backup_dir.mkdir(parents=True, exist_ok=True)
    ref_path = backup_dir / "boot_a_ref.img"
    sign_mod = _load_module("elden_sign_boot", REPO_ROOT / "scripts/elden-sign-boot.py")
    tmp = ref_path.with_suffix(".img.tmp")
    copied = 0
    with boot_a_dev.open("rb") as src, tmp.open("wb") as dst:
        while copied < BOOT_PARTITION_BYTES:
            chunk = src.read(min(1 << 20, BOOT_PARTITION_BYTES - copied))
            if not chunk:
                break
            dst.write(chunk)
            copied += len(chunk)
    if copied != BOOT_PARTITION_BYTES:
        tmp.unlink(missing_ok=True)
        raise IOError(f"Short read backing up boot partition ({copied} B != {BOOT_PARTITION_BYTES} B)")
    info = sign_mod.inspect_avb_boot(tmp, expected_rollback_index=None, check_shim_payload=False)
    if not info.get("passed"):
        if allow_non_aosp:
            # Keep raw backup of OEM boot_a for restore, but signal unlocked-BL raw GKI v4 path
            os.replace(tmp, backup_dir / "boot_oem_orig.img")
            return None
        tmp.unlink(missing_ok=True)
        raise ValueError(f"Current boot partition failed AVB inspection: {info.get('issues')}")
    os.replace(tmp, ref_path)
    return ref_path


def pad_raw_boot_to_partition(raw_boot_img: Path, out_img: Path) -> Path:
    """Pad a verified GKI v4 raw boot image to exact 96 MiB (for Route 2 unlocked BL without AOSP ref)."""
    sign_mod = _load_module("elden_sign_boot", REPO_ROOT / "scripts/elden-sign-boot.py")
    payload, _ = sign_mod.repack_v2_to_gki_v4(raw_boot_img.read_bytes())
    if len(payload) > BOOT_PARTITION_BYTES:
        raise ValueError(f"Raw boot payload {len(payload)} B exceeds {BOOT_PARTITION_BYTES} B")
    out_img.write_bytes(payload + b"\x00" * (BOOT_PARTITION_BYTES - len(payload)))
    return out_img


def mark_boot_slot_a_successful(esp_dev: Path, upstream_root: Path) -> bool:
    """Invoke upstream boot_slot.py to set slot A successful (0x7F) so ABL never falls back after 7 boots."""
    tool = upstream_root / "tools/installer/boot_slot.py"
    if not tool.is_file():
        return False
    res = subprocess.run([sys.executable, str(tool), str(esp_dev)], capture_output=True, text=True)
    if res.returncode:
        raise RuntimeError(res.stderr.strip() or f"boot_slot.py exited with status {res.returncode}")
    # boot_slot.py also exits zero after a recoverable failure. Its request()
    # interface uses the WARNING prefix to distinguish this from a verified mark.
    report = res.stdout.strip()
    if not report or report.startswith("WARNING"):
        print(report or "boot_slot.py returned no status", file=sys.stderr)
        return False
    return True


_GPT_HEADER_STRUCT = struct.Struct("<8sIIIIQQQQ16sQIII")
_GPT_ENTRY_STRUCT = struct.Struct("<16s16sQQQ72s")
_ABL_SLOT_BYTE_OFFSET = 48 + 6
_ABL_SLOT_MARKED = 0x7F
_ABL_SLOT_ACTIVE_BIT = 0x04
_ABL_SLOT_SUCCESSFUL_BIT = 0x40
_ABL_SLOT_UNBOOTABLE_BIT = 0x80


def _gpt_header_crc(header: bytes, hdr_size: int) -> int:
    return zlib.crc32(header[:16] + b"\x00\x00\x00\x00" + header[20:hdr_size]) & 0xFFFFFFFF


def _read_gpt_copy(fd: int, header_lba: int, sector_size: int) -> tuple[bytes, bytes, tuple]:
    header = os.pread(fd, sector_size, header_lba * sector_size)
    if len(header) != sector_size:
        raise ValueError(f"Short read of LUN4 GPT header at LBA {header_lba}")
    fields = _GPT_HEADER_STRUCT.unpack_from(header, 0)
    sig, _rev, hdr_size, hdr_crc, _res, cur_lba, _other_lba, _first, _last, _guid, ent_lba, count, ent_size, ent_crc = fields
    if sig != b"EFI PART" or not (_GPT_HEADER_STRUCT.size <= hdr_size <= sector_size):
        raise ValueError(f"Invalid LUN4 GPT header signature/size at LBA {header_lba}")
    if cur_lba != header_lba or _gpt_header_crc(header, hdr_size) != hdr_crc:
        raise ValueError(f"Corrupt LUN4 GPT header CRC/LBA at LBA {header_lba}")
    if ent_size < _GPT_ENTRY_STRUCT.size or count == 0:
        raise ValueError(f"Invalid LUN4 GPT entry table layout at LBA {header_lba}")
    arr_bytes = count * ent_size
    arr_sectors = (arr_bytes + sector_size - 1) // sector_size
    entries = os.pread(fd, arr_sectors * sector_size, ent_lba * sector_size)
    if len(entries) != arr_sectors * sector_size:
        raise ValueError(f"Short read of LUN4 GPT entries at LBA {ent_lba}")
    if (zlib.crc32(entries[:arr_bytes]) & 0xFFFFFFFF) != ent_crc:
        raise ValueError(f"Corrupt LUN4 GPT entries CRC at LBA {ent_lba}")
    return header, entries, fields


def _patch_gpt_slot_byte(header: bytes, entries: bytes, fields: tuple, entry_index: int, new_byte: int) -> tuple[bytes, bytes]:
    hdr_size = fields[2]
    count = fields[11]
    ent_size = fields[12]
    arr_bytes = count * ent_size
    new_entries = bytearray(entries)
    new_entries[entry_index * ent_size + _ABL_SLOT_BYTE_OFFSET] = new_byte
    new_ent_crc = zlib.crc32(new_entries[:arr_bytes]) & 0xFFFFFFFF
    new_header = bytearray(header)
    struct.pack_into("<I", new_header, 88, new_ent_crc)
    new_hdr_crc = _gpt_header_crc(bytes(new_header), hdr_size)
    struct.pack_into("<I", new_header, 16, new_hdr_crc)
    return bytes(new_header), bytes(new_entries)


def mark_lun4_slot_successful_direct(
    lun4_dev: Path,
    slot: str,
    *,
    backup_dir: Path | None = None,
    sector_size: int = SECTOR_BYTES,
) -> bool:
    """Safely mark LUN4 `boot_{a,b}` A/B attribute byte as successful (0x7F) in both GPT copies.

    Writes backup GPT first and verifies CRC32 + byte-exact readback before touching primary GPT,
    restoring original bytes on any readback mismatch. Works identically for slot A and slot B so
    ABL never falls back or drops to fastboot after 7 boots (Pitfall P0-2).
    """
    if slot not in ("a", "b"):
        raise ValueError(f"Unsupported Android slot {slot!r}")
    if not lun4_dev.exists():
        return False
    if lun4_dev.is_block_device():
        subprocess.run(["blockdev", "--setrw", str(lun4_dev)], check=True)

    fd = os.open(str(lun4_dev), os.O_RDWR)
    try:
        pri_hdr, pri_ent, pri_f = _read_gpt_copy(fd, 1, sector_size)
        bak_lba = pri_f[6]
        bak_hdr, bak_ent, bak_f = _read_gpt_copy(fd, bak_lba, sector_size)
        if bak_f[6] != 1:
            raise ValueError("LUN4 primary and backup GPT headers do not point at each other")
        if pri_ent != bak_ent:
            raise ValueError("LUN4 primary and backup GPT entry tables differ")

        count, ent_size = pri_f[11], pri_f[12]
        slots: dict[str, tuple[int, int, int, int]] = {}
        for idx in range(count):
            _t, _u, first, last, attrs, raw_name = _GPT_ENTRY_STRUCT.unpack_from(pri_ent, idx * ent_size)
            name = raw_name.decode("utf-16-le", "ignore").split("\x00", 1)[0]
            if name in ("boot_a", "boot_b"):
                if name in slots:
                    raise ValueError(f"Duplicate {name} entry in LUN4 GPT")
                slots[name] = (idx, first, last, (attrs >> 48) & 0xFF)
        target_name = f"boot_{slot}"
        other_name = f"boot_{'b' if slot == 'a' else 'a'}"
        if target_name not in slots or other_name not in slots:
            raise ValueError(f"LUN4 GPT missing {target_name} or {other_name}")

        t_idx, t_first, t_last, t_byte = slots[target_name]
        _o_idx, _o_first, _o_last, o_byte = slots[other_name]
        if t_last - t_first + 1 != BOOT_PARTITION_BYTES // sector_size:
            raise ValueError(
                f"LUN4 {target_name} 分区大小异常（{(t_last - t_first + 1) * sector_size} B，预期 {BOOT_PARTITION_BYTES} B），"
                "常见于第三方移植包篡改了 LUN4 分区表。"
            )
        if not (t_byte & _ABL_SLOT_ACTIVE_BIT) or (o_byte & _ABL_SLOT_ACTIVE_BIT):
            raise ValueError(
                f"LUN4 活动槽位状态不匹配（{target_name}=0x{t_byte:02x}, {other_name}=0x{o_byte:02x}），拒绝写入。"
            )
        if t_byte & _ABL_SLOT_UNBOOTABLE_BIT:
            raise ValueError(f"LUN4 {target_name} 已被标记为 unbootable (0x{t_byte:02x})，拒绝写入。")

        if t_byte == _ABL_SLOT_MARKED:
            return True

        # Verify primary and backup spans do not overlap
        pri_ent_lba, bak_ent_lba = pri_f[10], bak_f[10]
        ent_sectors = len(pri_ent) // sector_size
        used = set(range(pri_ent_lba, pri_ent_lba + ent_sectors)) | {1}
        bak_used = set(range(bak_ent_lba, bak_ent_lba + ent_sectors)) | {bak_lba}
        if used & bak_used:
            raise ValueError("LUN4 primary and backup GPT sectors overlap")

        if backup_dir is not None:
            backup_dir.mkdir(parents=True, exist_ok=True)
            for fname, blob in (
                (f"lun4-primary-hdr-lba1.bin", pri_hdr),
                (f"lun4-primary-ent-lba{pri_ent_lba}.bin", pri_ent),
                (f"lun4-backup-hdr-lba{bak_lba}.bin", bak_hdr),
                (f"lun4-backup-ent-lba{bak_ent_lba}.bin", bak_ent),
            ):
                p = backup_dir / fname
                p.write_bytes(blob)
                if p.read_bytes() != blob:
                    raise IOError(f"LUN4 GPT backup readback mismatch: {p}")

        new_bak_hdr, new_bak_ent = _patch_gpt_slot_byte(bak_hdr, bak_ent, bak_f, t_idx, _ABL_SLOT_MARKED)
        new_pri_hdr, new_pri_ent = _patch_gpt_slot_byte(pri_hdr, pri_ent, pri_f, t_idx, _ABL_SLOT_MARKED)
        byte_off = t_idx * ent_size + _ABL_SLOT_BYTE_OFFSET
        ent_sec_idx = byte_off // sector_size

        def _write_copy(hdr_lba: int, hdr_b: bytes, ent_lba: int, ent_b: bytes) -> None:
            sec_slice = ent_b[ent_sec_idx * sector_size : (ent_sec_idx + 1) * sector_size]
            if os.pwrite(fd, sec_slice, (ent_lba + ent_sec_idx) * sector_size) != sector_size:
                raise IOError(f"Short write to LUN4 GPT entry sector at LBA {ent_lba + ent_sec_idx}")
            if os.pwrite(fd, hdr_b, hdr_lba * sector_size) != sector_size:
                raise IOError(f"Short write to LUN4 GPT header at LBA {hdr_lba}")
            os.fsync(fd)

        written_copies: list[tuple[int, bytes, int, bytes]] = []
        try:
            # Backup copy first, verify, then primary copy, then re-verify backup
            for hdr_lba, new_h, orig_h, ent_lba, new_e, orig_e in (
                (bak_lba, new_bak_hdr, bak_hdr, bak_ent_lba, new_bak_ent, bak_ent),
                (1, new_pri_hdr, pri_hdr, pri_ent_lba, new_pri_ent, pri_ent),
            ):
                written_copies.insert(0, (hdr_lba, orig_h, ent_lba, orig_e))
                _write_copy(hdr_lba, new_h, ent_lba, new_e)
                rb_h, rb_e, _ = _read_gpt_copy(fd, hdr_lba, sector_size)
                if rb_h != new_h or rb_e != new_e:
                    raise IOError(f"LUN4 GPT readback mismatch at header LBA {hdr_lba}")
            rb_bh, rb_be, _ = _read_gpt_copy(fd, bak_lba, sector_size)
            if rb_bh != new_bak_hdr or rb_be != new_bak_ent:
                raise IOError(f"LUN4 backup GPT changed after primary write at LBA {bak_lba}")
        except Exception:
            for hdr_lba, orig_h, ent_lba, orig_e in written_copies:
                try:
                    _write_copy(hdr_lba, orig_h, ent_lba, orig_e)
                except OSError:
                    pass
            raise
        return True
    finally:
        os.close(fd)


def mark_boot_slot_successful(
    slot: str,
    esp_dev: Path,
    upstream_root: Path,
    *,
    lun4_dev: Path | None = None,
    backup_dir: Path | None = None,
) -> bool:
    """Mark active Android slot A or B as successful (0x7F) in LUN4 GPT so ABL never drops slot after 7 boots."""
    if slot not in ("a", "b"):
        raise ValueError(f"Unsupported Android slot {slot!r}")
    if slot == "a" and lun4_dev is None:
        return mark_boot_slot_a_successful(esp_dev, upstream_root)
    target_lun4 = lun4_dev if lun4_dev is not None else Path("/dev/sde")
    try:
        return mark_lun4_slot_successful_direct(target_lun4, slot, backup_dir=backup_dir)
    except Exception as exc:
        print(f"WARNING boot_{slot} is not marked as started successfully: {exc}", file=sys.stderr)
        return False


def apply_carved_gpt(lun0_dev: Path, plan: dict, *, dry_run: bool = False,
                     board_toml: Path = DEFAULT_BOARD) -> None:
    """Write ONLY LBA 0..5 (24,576 B) primary GPT and 5-sector backup GPT to LUN0 with readback check."""
    pri = plan["primary_gpt_bytes"]
    bak = plan["backup_gpt_bytes"]
    bak_lba = int(plan["backup_start_lba"])
    if len(pri) != PRIMARY_GPT_BYTES:
        raise ValueError(f"REFUSING primary GPT write of {len(pri)} B (must be exact {PRIMARY_GPT_BYTES} B = LBA 0..5)")
    if len(bak) != BACKUP_GPT_BYTES:
        raise ValueError(f"REFUSING backup GPT write of {len(bak)} B (must be exact {BACKUP_GPT_BYTES} B)")
    if bak_lba < 6_000_000:
        raise ValueError(f"REFUSING suspicious backup GPT LBA {bak_lba} (< 6,000,000)")
    gpt = _load_module("elden_gpt_carve", REPO_ROOT / "scripts/elden_gpt_carve.py")
    info = gpt.inspect_lun0_gpt(pri, board_toml)
    gpt.validate_backup_gpt(pri, bak, info)
    original = plan["original_primary_gpt_bytes"]
    protected = slice(2 * SECTOR_BYTES, 2 * SECTOR_BYTES + 15 * gpt.GPT_ENTRY_SIZE)
    if pri[protected] != original[protected]:
        raise ValueError("新分区表改变了受保护的原厂分区，已停止安装。")
    if bak_lba != info["last_usable_lba"] + 1:
        raise ValueError("计划写入的尾表位置错误。")

    if not dry_run and lun0_dev.is_block_device():
        subprocess.run(["blockdev", "--setrw", str(lun0_dev)], check=True)
    fd = os.open(str(lun0_dev), os.O_RDONLY if dry_run else os.O_RDWR)
    try:
        if (os.lseek(fd, 0, os.SEEK_END) != info["total_sectors"] * SECTOR_BYTES
                or os.pread(fd, PRIMARY_GPT_BYTES, 0) != original
                or os.pread(fd, BACKUP_GPT_BYTES, bak_lba * SECTOR_BYTES) != plan["original_backup_gpt_bytes"]):
            raise ValueError("自检后磁盘容量或分区表已变化，请重新检查。")
        if dry_run:
            return
        if os.pwrite(fd, bak, bak_lba * SECTOR_BYTES) != BACKUP_GPT_BYTES:
            raise IOError("Short write to backup GPT")
        os.fsync(fd)
        if os.pwrite(fd, pri, 0) != PRIMARY_GPT_BYTES:
            raise IOError("Short write to primary GPT")
        os.fsync(fd)
        rb_pri = os.pread(fd, PRIMARY_GPT_BYTES, 0)
        rb_bak = os.pread(fd, BACKUP_GPT_BYTES, bak_lba * SECTOR_BYTES)
        if rb_pri != pri or rb_bak != bak:
            raise IOError("CRITICAL: LUN0 GPT readback mismatch after write!")
    finally:
        os.close(fd)
    if lun0_dev.is_block_device():
        subprocess.run(["blockdev", "--rereadpt", str(lun0_dev)], check=True)


def sign_and_verify_final_boot_a(
    raw_boot_img: Path,
    reference_boot_a: Path,
    out_signed_img: Path,
    *,
    key_path: Path,
) -> dict:
    """AVB-sign final macOS `boot-elden-esp-raw.img` inheriting live/backed-up `boot_a` props & rollback_index."""
    sign_mod = _load_module("elden_sign_boot", REPO_ROOT / "scripts/elden-sign-boot.py")
    ref_info = sign_mod.inspect_avb_boot(reference_boot_a, expected_rollback_index=None, check_shim_payload=False)
    if not ref_info.get("passed"):
        raise ValueError(f"Reference boot_a failed inspection: {ref_info.get('issues')}")
    sign_mod.sign_boot(
        raw_path=raw_boot_img,
        out_path=out_signed_img,
        key_path=key_path,
        ref_path=reference_boot_a,
        match_reference_rollback=True,
    )
    ver = sign_mod.inspect_avb_boot(out_signed_img, expected_rollback_index=int(ref_info["rollback_index"]))
    if not ver.get("passed") or out_signed_img.stat().st_size != BOOT_PARTITION_BYTES:
        raise ValueError(f"Final signed boot_a failed verification: {ver}")
    return ver


def flash_boot_a_with_readback(boot_a_dev: Path, signed_img: Path, *, dry_run: bool = False) -> str:
    """Write exact 96 MiB signed boot_a image and verify SHA-256 readback byte-for-byte."""
    size = signed_img.stat().st_size
    if size != BOOT_PARTITION_BYTES:
        raise ValueError(f"REFUSING boot_a write: {signed_img} is {size} B (expected {BOOT_PARTITION_BYTES} B)")
    want_sha = sha256_file(signed_img)
    if dry_run:
        return want_sha

    if boot_a_dev.is_block_device():
        subprocess.run(["blockdev", "--setrw", str(boot_a_dev)], check=False)
    fd = os.open(str(boot_a_dev), os.O_RDWR)
    try:
        off = 0
        with signed_img.open("rb") as src:
            while True:
                chunk = src.read(1 << 20)
                if not chunk:
                    break
                written = os.pwrite(fd, chunk, off)
                if written != len(chunk):
                    raise IOError(f"Short boot_a write at offset {off}: {written} != {len(chunk)}")
                off += written
        if off != BOOT_PARTITION_BYTES:
            raise IOError(f"Total boot_a bytes written {off} != {BOOT_PARTITION_BYTES}")
        os.fsync(fd)
        # Full SHA-256 readback verification
        h = hashlib.sha256()
        rb_off = 0
        while rb_off < BOOT_PARTITION_BYTES:
            buf = os.pread(fd, min(1 << 20, BOOT_PARTITION_BYTES - rb_off), rb_off)
            if not buf:
                raise IOError(f"Unexpected EOF during boot_a readback at {rb_off}")
            h.update(buf)
            rb_off += len(buf)
        got_sha = h.hexdigest()
        if got_sha != want_sha:
            raise IOError(f"CRITICAL: boot_a readback SHA-256 mismatch ({got_sha} != {want_sha})!")
        return got_sha
    finally:
        os.close(fd)


def save_resumable_state(esp_root: Path, state: dict) -> Path:
    """Atomically save resumable installer state to macos_esp:/EFI/elden-installer/state.json."""
    target = esp_root / ESP_STATE_REL
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(state, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, target)
    return target


def load_resumable_state(esp_root: Path) -> dict:
    target = esp_root / ESP_STATE_REL
    if not target.is_file():
        return {"completed": [], "board": "elden"}
    return json.loads(target.read_text(encoding="utf-8"))


def run_preflight(
    *,
    lun0_dev: Path,
    boot_a_dev: Path,
    sysfs_power: Path = Path("/sys/class/power_supply"),
    prebuilt_sums: Path = DEFAULT_PREBUILT_SUMS,
    board_toml: Path = DEFAULT_BOARD,
    android_userdata_gib: float = 0.0,
) -> dict:
    """Run strictly read-only on-device preflight checks before any partition or flash write."""
    pwr = read_linux_power_status(sysfs_power)
    carve = inspect_lun0_device(lun0_dev, board_toml=board_toml)
    layout = carve["existing_partitions"]
    if not carve["already_carved"] or android_userdata_gib > 0:
        layout = plan_lun0_carve_from_device(
            lun0_dev, board_toml=board_toml, android_userdata_gib=android_userdata_gib,
        )["layout"]
    boot_size = boot_a_dev.stat().st_size
    if boot_size == 0 and boot_a_dev.is_block_device():
        boot_size = int(subprocess.check_output(["blockdev", "--getsize64", str(boot_a_dev)], text=True).strip())
    if boot_size != BOOT_PARTITION_BYTES:
        raise ValueError(
            f"Unexpected boot_a size {boot_size} B (expected {BOOT_PARTITION_BYTES} B = 96 MiB；"
            "常见于第三方移植包篡改了 LUN4 分区表把 boot_a 缩成 64 MiB，请先刷回原厂 LUN4 分区表或联系移植包作者确认)"
        )
    sums = parse_prebuilt_sums(prebuilt_sums) if prebuilt_sums.is_file() else {}
    return {
        "board": "elden",
        "battery_pct": pwr.battery_pct,
        "charger_online": pwr.charger_online,
        "power_safe": pwr.safe_to_flash,
        "disk_gib": carve["disk_gib"],
        "already_carved": carve["already_carved"],
        "layout": layout,
        "boot_a_bytes": boot_size,
        "prebuilt_entries": len(sums),
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="TB322FC Plan B on-device installer transaction helper")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_pre = sub.add_parser("preflight", help="Run read-only preflight checks (power, LUN0 GPT, boot_a, prebuilt sums)")
    p_pre.add_argument("--lun0", type=Path, default=Path("/dev/sda"))
    p_pre.add_argument("--boot-a", type=Path, default=Path("/dev/disk/by-partlabel/boot_a"))
    p_pre.add_argument("--prebuilt-sums", type=Path, default=DEFAULT_PREBUILT_SUMS)
    p_pre.add_argument("--android-userdata-gib", type=float, default=0.0)

    p_carve = sub.add_parser("carve-gpt", help="Carve sda17..sda19 on LUN0 while byte-locking sda1..sda15")
    p_carve.add_argument("--lun0", type=Path, default=Path("/dev/sda"))
    p_carve.add_argument("--android-userdata-gib", type=float, default=0.0)
    p_carve.add_argument("--apply", action="store_true", help="Actually write LBA 0..5 + backup GPT (default dry-run)")

    p_boot = sub.add_parser("flash-boot-a", help="AVB-sign final macOS boot-elden-esp-raw.img and flash boot_a with readback")
    p_boot.add_argument("--raw-boot", type=Path, required=True)
    p_boot.add_argument("--reference-boot", type=Path, required=True)
    p_boot.add_argument("--boot-a", type=Path, default=Path("/dev/disk/by-partlabel/boot_a"))
    p_boot.add_argument("--work-dir", type=Path, default=Path("/run/elden-boot-sign"))
    p_boot.add_argument("--key", type=Path, default=None)
    p_boot.add_argument("--apply", action="store_true", help="Actually write boot_a (default dry-run)")

    args = ap.parse_args()
    if args.cmd == "preflight":
        rep = run_preflight(
            lun0_dev=args.lun0,
            boot_a_dev=args.boot_a,
            prebuilt_sums=args.prebuilt_sums,
            android_userdata_gib=args.android_userdata_gib,
        )
        print(json.dumps(rep, indent=2))
        return 0 if rep["power_safe"] else 2
    if args.cmd == "carve-gpt":
        plan = plan_lun0_carve_from_device(args.lun0, android_userdata_gib=args.android_userdata_gib)
        apply_carved_gpt(args.lun0, plan, dry_run=not args.apply)
        print(json.dumps({"applied": args.apply, "layout": plan["layout"]}, indent=2))
        return 0
    if args.cmd == "flash-boot-a":
        args.work_dir.mkdir(parents=True, exist_ok=True)
        signed = args.work_dir / "boot-elden-esp-signed.img"
        ver = sign_and_verify_final_boot_a(args.raw_boot, args.reference_boot, signed, key_path=args.key)
        sha = flash_boot_a_with_readback(args.boot_a, signed, dry_run=not args.apply)
        print(json.dumps({"applied": args.apply, "sha256": sha, "rollback_index": ver["rollback_index"]}, indent=2))
        return 0
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
