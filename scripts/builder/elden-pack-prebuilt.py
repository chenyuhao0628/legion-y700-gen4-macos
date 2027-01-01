#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Pack, compliance-audit, and hydrate zero-Apple / zero-vendor-firmware prebuilt archives for TB322FC (elden).

Produces deterministic .tar.zst archives from a Linux builder $OUT directory so macOS (and Linux) users
can assemble BOOT.BIN and disk.img locally without Docker, KVM, Xcode SDK, or KDK while keeping Route 1
locked-BL green boot and strict IP compliance.

Archives emitted:
  - elden-prebuilt-boot.tar.zst      (erhai-esp.fd [elden FD], UniXNU.efi, Ext4Dxe.efi, stage0.bin, boot-inputs/*)
  - elden-prebuilt-kernel.tar.zst    (kernel.macho + unlinked persistent/native kext .o/.json for active profile)
  - elden-prebuilt-userland.tar.zst  (TurnipMetal.bundle, adreno-firmware, wifi/rotate/utilities — ZERO vendor FW)
  - prebuilt-manifest.json           (profile, upstream commit, component metadata, firmware SHA-256 pins, archive digests)
  - PREBUILT-SHA256SUMS              (SHA-256 sums covering manifest + all 3 archives)

Usage:
  python3 scripts/builder/elden-pack-prebuilt.py pack --repo <src> --out <out> --dist <dist> [--profile <p>]
  python3 scripts/builder/elden-pack-prebuilt.py pack-npu --help
  python3 scripts/builder/elden-pack-prebuilt.py verify --dist <dist> [--config <toml>] [--toolkit-dir <release>]
  python3 scripts/builder/elden-pack-prebuilt.py hydrate --dist <dist> --out <target-out> [--config <toml>]
"""
from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import lzma
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import tomllib
import zipfile

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parents[1]
sys.path.insert(0, str(SCRIPT_DIR.parent))
import elden_docker

DEFAULT_CONFIG = REPO_ROOT / "config/elden_config.toml"
DEFAULT_PROFILE = "gpu_touch_wifi_usb_v017_dpuflip"

MANIFEST_FORMAT = 1
MANIFEST_NAME = "prebuilt-manifest.json"
SUMS_NAME = "PREBUILT-SHA256SUMS"
ARCHIVE_NAMES = {
    "boot": "elden-prebuilt-boot.tar.zst",
    "kernel": "elden-prebuilt-kernel.tar.zst",
    "userland": "elden-prebuilt-userland.tar.zst",
}

# Strict zero-Apple / zero-vendor-firmware path redlines (modeled on upstream prebuilt.py + elden pins).
FORBIDDEN_SUBSTRINGS = (
    "kernelcollection",
    "boot.bin",
    "boot.img",
    "boot-esp",
    "disk.img",
    "disk.sparse",
    "disk-header.sparse",
    "esp.fat",
    "apple.trustcache",
    "graphics.trustcache",
    "scratch-disk.img",
    "scratch-project.img",
    "macosx",
    "iphoneos",
    "kernel_debug_kit",
    "command_line_tools",
    "cltools",
    "libclang_rt.cc_kext",
    "desktop_collection",
    "iomobileframebufferabi",
    "library/firmware/",
    "firmware/vendor/",
    "wcn7860/",
    "adreno830/",
    "novatek/",
    "sm8750video-elden/",
    "eldenaudio/",
    "vpu35_4v",
    "amss20.bin",
    "amss.bin",
    "phy_ucode20",
    "aux_ucode20",
    "bdwlan.elf",
    "regdb.bin",
    "qdss_trace_config",
    "board-2.bin",
    "gen80000_",
    "novatek_ts",
    "aw882xx_acf",
    "aw88261_acf",
    "erhai-bt-probe",
    "erhai-abi-probe",
    "erhai-sensors.pack",
    "identity.bin",
    "erhaistatus.app",
    "org.erhai.status.plist",
    "org.erhai.osk.plist",
    "org.erhai.touchkeyboard.plist",
    "erhaitouchkeyboard.app",
    "erhai-osk",
    "aw88261.o",
)

FORBIDDEN_SUFFIXES = (
    ".dmg",
    ".ipsw",
    ".xip",
    ".pkg",
    ".aea",
    ".fcs.pem",
    ".mbn",
    ".mdt",
    ".elf",
)

FORBIDDEN_KERNEL_MARKERS = (
    b"libclang_rt.cc_kext",
    b"LLVM_PROFILE_FILE",
    b"___llvm_profile_register_function",
    b"lprofGetHostName",
)

FORBIDDEN_ELDEN_AUDIO_MARKERS = (
    b"all six AW88261",
    b"ErhaiAudio: amp probe bus",
    b"elden_aw88461_profile",
    b"LicenseRef-Lenovo-TB322FC-Stock",
)

ELDEN_SKIP_UTILITIES = (
    "Applications/ErhaiPen.app",
    "usr/local/bin/erhai-pen",
    "usr/local/libexec/erhai-cover",
    "Library/LaunchAgents/org.erhai.pen.plist",
    "Library/LaunchAgents/org.erhai.cover.plist",
    "Library/LaunchAgents/org.erhai.panel-rate.plist",
    "Library/LaunchAgents/org.erhai.osk.plist",
    "Library/LaunchAgents/org.erhai.touchkeyboard.plist",
    "Library/LaunchAgents/org.erhai.status.plist",
    "Applications/ErhaiStatus.app",
    "Library/Input Methods/ErhaiTouchKeyboard.app",
    "usr/local/libexec/erhai-osk",
    "usr/local/bin/erhai-bt-probe",
    "usr/local/bin/erhai-abi-probe",
)

HOST_PATH_RE = re.compile(rb"/(?:home|Users)/(?!Shared/)([A-Za-z0-9._-]+)/")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with Path(path).open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _import_zstd_module():
    """Return Python 3.14 stdlib `compression.zstd` (PEP 784) or third-party `zstandard`, else None."""
    try:
        from compression import zstd as stdlib_zstd  # type: ignore[import-not-found]
        return ("stdlib", stdlib_zstd)
    except Exception:
        pass
    try:
        import zstandard  # type: ignore[import-not-found]
        return ("zstandard", zstandard)
    except Exception:
        return None


def _zstd_cmd() -> str:
    zstd = shutil.which("zstd")
    if not zstd:
        raise RuntimeError(
            "Missing 'zstd' binary on PATH and current Python lacks stdlib compression.zstd "
            "(use built-in Python 3.14 via scripts/elden_runtime.py, or install zstd)"
        )
    return zstd


def _zstd_compress(src_tar: Path, dst_zst: Path) -> None:
    zstd_bin = shutil.which("zstd")
    if zstd_bin:
        subprocess.run([zstd_bin, "-q", "-15", "--threads=0", "-f", str(src_tar), "-o", str(dst_zst)], check=True)
        return
    mod_info = _import_zstd_module()
    if mod_info is not None:
        kind, mod = mod_info
        if kind == "stdlib":
            with src_tar.open("rb") as src, mod.open(dst_zst, "wb", level=15) as dst:
                shutil.copyfileobj(src, dst, length=1 << 20)
            return
        cctx = mod.ZstdCompressor(level=15)
        with src_tar.open("rb") as src, dst_zst.open("wb") as dst:
            cctx.copy_stream(src, dst)
        return
    _zstd_cmd()


def _zstd_decompress(src_zst: Path, dst_tar: Path) -> None:
    zstd_bin = shutil.which("zstd")
    if zstd_bin:
        subprocess.run([zstd_bin, "-q", "-d", "-f", str(src_zst), "-o", str(dst_tar)], check=True)
        return
    mod_info = _import_zstd_module()
    if mod_info is not None:
        kind, mod = mod_info
        if kind == "stdlib":
            with mod.open(src_zst, "rb") as src, dst_tar.open("wb") as dst:
                shutil.copyfileobj(src, dst, length=1 << 20)
            return
        dctx = mod.ZstdDecompressor()
        with src_zst.open("rb") as src, dst_tar.open("wb") as dst:
            dctx.copy_stream(src, dst)
        return
    _zstd_cmd()


def _write_deterministic_tar(tar_path: Path, items: list[tuple[str, Path, int | None]]) -> None:
    seen: set[str] = set()
    with tarfile.open(tar_path, "w") as tar:
        for arcname, src, mode_override in sorted(items, key=lambda x: x[0]):
            norm = PurePosixPath(arcname).as_posix()
            if norm in seen:
                raise ValueError(f"Duplicate archive member: {norm}")
            if norm.startswith("/") or ".." in PurePosixPath(norm).parts or norm in ("", "."):
                raise ValueError(f"Unsafe archive member path: {arcname}")
            seen.add(norm)
            src = Path(src)
            info = tarfile.TarInfo(norm)
            info.uid = 0
            info.gid = 0
            info.mtime = 0
            info.uname = "root"
            info.gname = "root"
            if src.is_symlink():
                target = os.readlink(src)
                if target.startswith("/") or ".." in PurePosixPath(target).parts:
                    raise ValueError(f"Unsafe symlink target in archive ({norm} -> {target})")
                info.type = tarfile.SYMTYPE
                info.linkname = target
                info.mode = 0o777
                tar.addfile(info)
            else:
                st = src.stat()
                info.size = st.st_size
                info.mode = mode_override if mode_override is not None else (st.st_mode & 0o777)
                with src.open("rb") as stream:
                    tar.addfile(info, stream)


def _pack_tar_zst(items: list[tuple[str, Path, int | None]], dest_zst: Path) -> None:
    dest_zst = Path(dest_zst).resolve()
    dest_zst.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest_zst.parent, prefix=".pack-zst-") as tmp:
        tmp_dir = Path(tmp)
        tar_path = tmp_dir / "archive.tar"
        out_zst = tmp_dir / dest_zst.name
        _write_deterministic_tar(tar_path, items)
        _zstd_compress(tar_path, out_zst)
        out_zst.replace(dest_zst)


def _collect_dir_items(
    src_dir: Path,
    arc_prefix: str,
    *,
    skip_prefixes: tuple[str, ...] = (),
    skip_names: tuple[str, ...] = (".DS_Store",),
) -> list[tuple[str, Path, int | None]]:
    src_dir = Path(src_dir)
    items: list[tuple[str, Path, int | None]] = []
    for path in sorted(src_dir.rglob("*")):
        if path.is_dir() and not path.is_symlink():
            continue
        if path.name in skip_names:
            continue
        rel = path.relative_to(src_dir).as_posix()
        if any(rel == sp or rel.startswith(sp + "/") for sp in skip_prefixes):
            continue
        arc = f"{arc_prefix}/{rel}" if arc_prefix else rel
        items.append((arc, path, None))
    return items


def _retired_utility(member_name: str) -> str | None:
    """Exact utility or app subtree already excluded by the current packer."""
    if not member_name.startswith("utilities/install/"):
        return None
    rel = member_name.removeprefix("utilities/install/")
    for path in ELDEN_SKIP_UTILITIES:
        if rel == path or (path.endswith(".app") and rel.startswith(path + "/")):
            return PurePosixPath(path).name.lower()
    return None


def _check_forbidden_path(archive_name: str, member_name: str, violations: list[str], *,
                          for_install: bool = False) -> None:
    # Published archives are immutable. An older userland can include a
    # retired utility, but only at the exact path discarded during hydration.
    # Still check every other forbidden token, suffix and file content.
    omitted = _retired_utility(member_name) if for_install and archive_name == ARCHIVE_NAMES["userland"] else None
    lower = member_name.lower()
    for token in FORBIDDEN_SUBSTRINGS:
        if token in lower and token != omitted:
            violations.append(f"{archive_name}: forbidden member {member_name!r} (matched {token!r})")
            return
    for suffix in FORBIDDEN_SUFFIXES:
        if lower.endswith(suffix):
            violations.append(f"{archive_name}: forbidden suffix on {member_name!r} ({suffix})")
            return


def _scan_stream_for_host_paths(archive_name: str, member_name: str, stream, violations: list[str]) -> None:
    tail = b""
    while True:
        chunk = stream.read(1 << 20)
        if not chunk:
            break
        window = tail + chunk
        if HOST_PATH_RE.search(window):
            violations.append(f"{archive_name}:{member_name}: embeds build-host personal path")
            return
        tail = window[-128:]


def _verify_clean_kernel_macho(data: bytes, violations: list[str]) -> None:
    if len(data) < 32:
        violations.append("kernel.macho: truncated Mach-O header")
        return
    magic, cputype, _sub, filetype, ncmds, sizeofcmds, _flags, _res = struct.unpack_from("<8I", data, 0)
    if magic != 0xFEEDFACF or cputype != 0x0100000C or filetype != 2:
        violations.append(
            f"kernel.macho: expected arm64 MH_EXECUTE Mach-O, got magic={magic:#x} cpu={cputype:#x} type={filetype}"
        )
        return
    off = 32
    end = min(len(data), 32 + sizeofcmds)
    for _ in range(ncmds):
        if off + 8 > end:
            violations.append("kernel.macho: truncated load command table")
            break
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmdsize < 8 or off + cmdsize > end:
            violations.append("kernel.macho: malformed load command size")
            break
        if cmd == 0x19:  # LC_SEGMENT_64
            if off + 72 > end:
                violations.append("kernel.macho: truncated LC_SEGMENT_64")
                break
            nsects = struct.unpack_from("<I", data, off + 64)[0]
            sect_off = off + 72
            for _ in range(nsects):
                if sect_off + 80 > off + cmdsize:
                    break
                sectname = data[sect_off : sect_off + 16].split(b"\0", 1)[0].decode("ascii", "replace")
                if sectname.startswith("__llvm_prf_"):
                    violations.append(f"kernel.macho: contains Apple compiler-rt PGO section {sectname!r}")
                sect_off += 80
        off += cmdsize
    for marker in FORBIDDEN_KERNEL_MARKERS:
        if marker in data:
            violations.append(f"kernel.macho: contains forbidden Apple runtime marker {marker.decode()!r}")


def _verify_aw88461_object(data: bytes, cfg: dict, violations: list[str]) -> None:
    for marker in FORBIDDEN_ELDEN_AUDIO_MARKERS:
        if marker in data:
            violations.append(f"Aw88461.o: contains forbidden marker {marker.decode('ascii', 'replace')!r}")
    if b"EldenAw88461:" not in data:
        violations.append("Aw88461.o: missing 'EldenAw88461:' runtime driver marker")
    if b"/Library/Firmware/EldenAudio/aw882xx_acf.bin" not in data:
        violations.append("Aw88461.o: missing runtime VFS path '/Library/Firmware/EldenAudio/aw882xx_acf.bin'")
    acf_hex = cfg.get("firmware", {}).get("aw88461_acf_sha256", "")
    if acf_hex and bytes.fromhex(acf_hex) not in data:
        violations.append(f"Aw88461.o: missing Lenovo AW88461 ACF SHA-256 pin ({acf_hex[:12]}...)")


def _verify_vendor_firmware_object(member_name: str, data: bytes, cfg: dict, violations: list[str]) -> None:
    """Verify Sm8750Gpu VendorFirmware.o embeds all registered TB322FC ZAP digests and zero OnePlus ZAP."""
    fw = cfg.get("firmware", {})
    banned = fw.get("oplus_zap_sha256_banned", "")
    if banned and bytes.fromhex(banned) in data:
        violations.append(f"{member_name}: contains BANNED OnePlus gen80000_zap.mbn SHA-256 ({banned[:12]}...)")
    expected = [h for h in [fw.get("zap_mbn_sha256", ""), *fw.get("zap_mbn_alt_sha256", ())] if h]
    for h in expected:
        if bytes.fromhex(h) not in data:
            violations.append(
                f"{member_name}: missing registered TB322FC gen80000_zap.mbn SHA-256 pin ({h[:12]}...); "
                f"rebuild Sm8750Gpu with updated StockFirmware.h"
            )


def _verify_sm8750_video_object(data: bytes, cfg: dict, violations: list[str]) -> None:
    """Verify Sm8750Video.o embeds all registered TB322FC vpu35_4v.mbn digests and zero OnePlus VPU35."""
    fw = cfg.get("firmware", {})
    banned = fw.get("oplus_vpu35_sha256_banned", "")
    if banned and bytes.fromhex(banned) in data:
        violations.append(f"Sm8750Video.o: contains BANNED OnePlus vpu35_4v.mbn SHA-256 ({banned[:12]}...)")
    expected = [h for h in [fw.get("vpu35_mbn_sha256", ""), *fw.get("vpu35_mbn_alt_sha256", ())] if h]
    for h in expected:
        if bytes.fromhex(h) not in data:
            violations.append(
                f"Sm8750Video.o: missing registered TB322FC vpu35_4v.mbn SHA-256 pin ({h[:12]}...); "
                f"rebuild Sm8750Video with ERHAI_BOARD=elden and updated vendor-firmware.lock.toml"
            )


def _verify_nt36536_touch_object(data: bytes, cfg: dict, violations: list[str]) -> None:
    """Verify ErhaiTouch Nt36536.o uses dynamic NT36536 header parsing, embeds all TB322FC touch digests, and bans OnePlus (Pitfall #76)."""
    fw = cfg.get("firmware", {})
    banned = fw.get("oplus_touch_fw_sha256_banned", "")
    if banned and bytes.fromhex(banned) in data:
        violations.append(f"Nt36536.o (Pitfall #76): contains raw BANNED OnePlus touch SHA-256 ({banned[:12]}...)")
    expected = [h for h in [fw.get("touch_fw_sha256", ""), *fw.get("touch_fw_alt_sha256", ())] if h]
    for h in expected:
        if bytes.fromhex(h) not in data:
            violations.append(
                f"Nt36536.o (Pitfall #76): missing registered TB322FC touch FW SHA-256 pin ({h[:12]}...); "
                f"rebuild ErhaiTouch with ERHAI_BOARD=elden and updated vendor-firmware.lock.toml"
            )
    for marker in (
        b"ErhaiTouch: fw header ilm=",
        b"ErhaiTouch: accepting unlisted Lenovo ZUXOS touch FW",
    ):
        if marker not in data:
            violations.append(
                f"Nt36536.o (Pitfall #76): missing dynamic NT36536 header parser / multi-ZUXOS marker "
                f"{marker.decode('ascii')!r} (rebuild ErhaiTouch with Nt36536FwHeader.h)"
            )
    for legacy_crc, label in ((0xC9BBE411, ".096 ILM CRC 0xc9bbe411"), (0x47059E2F, ".096 DLM CRC 0x47059e2f")):
        if struct.pack("<I", legacy_crc) in data:
            violations.append(
                f"Nt36536.o (Pitfall #76): contains hardcoded {label} (breaks .073 and other ZUXOS revisions)"
            )


def _verify_wcn7860_firmware_helper(data: bytes, cfg: dict, violations: list[str]) -> None:
    fw = cfg.get("firmware", {})
    lenovo_sz = struct.pack("<Q", int(fw.get("wifi_amss_bytes", 6959168)))
    oplus_sz = struct.pack("<Q", int(fw.get("oplus_amss_bytes_banned", 6840384)))
    if oplus_sz in data or lenovo_sz not in data:
        violations.append(
            "wcn7860-firmware (Pitfall #46): does not embed Lenovo amss20.bin byte size (or still embeds OnePlus size)"
        )


ERHAI_RAMOOPS_BASE_U64 = struct.pack("<Q", 0xAFFF00000)
ERHAI_RAMOOPS_CONSOLE_U64 = struct.pack("<Q", 0xAFFFA0000)
ELDEN_RAMOOPS_BASE_U64 = struct.pack("<Q", 0xC2000000)
ELDEN_CONSOLE_SIZE_U32 = struct.pack("<I", 0x200000)
LZMA_CUSTOM_DECOMPRESS_GUID = bytes.fromhex("98584eee143959429d6edc7bd79403cf")
_FB_DIM_CANDIDATES = frozenset({1904, 3040, 7616, 3392, 2400, 13568})


def _scan_arm64_movz_imms(blob: bytes, wanted: frozenset[int] = _FB_DIM_CANDIDATES) -> set[int]:
    """Scan 4-byte aligned ARM64 MOVZ Wd/Xd, #imm16 instructions for known panel geometry immediates."""
    found: set[int] = set()
    limit = len(blob) - (len(blob) % 4)
    for off in range(0, limit, 4):
        insn = struct.unpack_from("<I", blob, off)[0]
        if (insn & 0x7FE00000) == 0x52800000:  # MOVZ Wd or Xd, #imm16 (shift 0)
            imm = (insn >> 5) & 0xFFFF
            if imm in wanted:
                found.add(imm)
    return found


def _extract_simplefb_slice(fd_blob: bytes) -> bytes | None:
    """Decompress UEFI LZMA FV volume(s) inside erhai-esp.fd and return SimpleFbDxe PE window."""
    pos = 0
    while True:
        idx = fd_blob.find(LZMA_CUSTOM_DECOMPRESS_GUID, pos)
        if idx < 0:
            break
        sec_start = idx - 4
        if sec_start >= 0 and idx + 18 <= len(fd_blob):
            data_off = struct.unpack_from("<H", fd_blob, idx + 16)[0]
            stream_start = sec_start + data_off
            if stream_start < len(fd_blob):
                try:
                    dec = lzma.LZMADecompressor(format=lzma.FORMAT_ALONE).decompress(fd_blob[stream_start:])
                except lzma.LZMAError:
                    dec = b""
                if dec:
                    sf_pos = dec.find(b"SimpleFbDxe.dll")
                    if sf_pos < 0:
                        sf_pos = dec.find(b"SimpleFbDxe")
                    if sf_pos >= 0:
                        mz = dec.rfind(b"MZ", max(0, sf_pos - 0x10000), sf_pos)
                        return dec[mz : mz + 0x8000] if mz >= 0 else dec[max(0, sf_pos - 0x4000) : sf_pos + 0x4000]
        pos = idx + 16
    return None


def _verify_elden_esp_fd(data: bytes, violations: list[str]) -> None:
    """Reject OnePlus erhai 3392x2400 SimpleFbDxe inside erhai-esp.fd; require TB322FC 1904x3040 (Pitfall #75)."""
    sf_pe = _extract_simplefb_slice(data)
    if sf_pe is None:
        violations.append(
            "erhai-esp.fd (Pitfall #75): could not locate LZMA FV / SimpleFbDxe PE image to verify 1904x3040 geometry; "
            "rebuild firmware with boards/elden/uefi.patch (PcdFrameBufferWidth=1904, PcdFrameBufferHeight=3040)"
        )
        return
    imms = _scan_arm64_movz_imms(sf_pe)
    if {3392, 2400}.issubset(imms) or 13568 in imms:
        violations.append(
            f"erhai-esp.fd (Pitfall #75): SimpleFbDxe embeds OnePlus erhai 3392x2400/13568 framebuffer (imms={sorted(imms)}); "
            f"apply boards/elden/uefi.patch (1904x3040, stride 7616) and rebuild firmware to prevent striped UEFI/verbose console"
        )
    elif not {1904, 3040}.issubset(imms):
        violations.append(
            f"erhai-esp.fd (Pitfall #75): SimpleFbDxe missing TB322FC 1904x3040 framebuffer immediates (found {sorted(imms)}); "
            f"apply boards/elden/uefi.patch and rebuild firmware"
        )


def _verify_elden_esp_shim(data: bytes, violations: list[str], *, fd_bytes: int | None = None) -> None:
    """Reject OnePlus erhai esp-shim.bin (Pitfall #71) or truncated FD_BYTES/IMAGE_BYTES (Pitfall #77)."""
    if ERHAI_RAMOOPS_CONSOLE_U64 in data or ERHAI_RAMOOPS_BASE_U64 in data:
        violations.append(
            "boot-inputs/esp-shim.bin (Pitfall #71): embeds OnePlus erhai ramoops 0xAFFFA0000/0xAFFF00000; "
            "rebuild compile_esp_parts with ERHAI_BOARD=elden (CONSOLE_BASE=0xC2000000, CONSOLE_SIZE=0x200000)"
        )
    elif ELDEN_RAMOOPS_BASE_U64 not in data or ELDEN_CONSOLE_SIZE_U32 not in data:
        violations.append(
            "boot-inputs/esp-shim.bin (Pitfall #71): missing TB322FC elden ramoops 0xC2000000 / 0x200000; "
            "rebuild compile_esp_parts with ERHAI_BOARD=elden"
        )
    if len(data) < 64 or data[56:60] != b"ARM\x64":
        violations.append(
            "boot-inputs/esp-shim.bin (Pitfall #77): missing ARM64 Linux Image header magic 'ARM\\x64' at +0x38"
        )
        return
    image_bytes = struct.unpack_from("<Q", data, 16)[0]
    compiled_fd_bytes = image_bytes - len(data)
    if compiled_fd_bytes < (1 << 20):
        violations.append(
            f"boot-inputs/esp-shim.bin (Pitfall #77): ARM64 IMAGE_BYTES={image_bytes:#x} implies truncated "
            f"FD_BYTES={compiled_fd_bytes} B (< 1 MiB, e.g. 4096 B directory stat bug -> instant Qualcomm CrashDump); "
            f"rebuild compile_esp_parts against the real ~2.78 MiB erhai-esp.fd file with ERHAI_BOARD=elden"
        )
    elif fd_bytes is not None and image_bytes != len(data) + fd_bytes:
        violations.append(
            f"boot-inputs/esp-shim.bin (Pitfall #77): ARM64 IMAGE_BYTES={image_bytes:#x} != "
            f"len(shim)+len(erhai-esp.fd)={len(data) + fd_bytes:#x} (compiled FD_BYTES={compiled_fd_bytes} B vs "
            f"erhai-esp.fd={fd_bytes} B); rebuild compile_esp_parts against the exact erhai-esp.fd"
        )


def _scan_unixnu_android_sdam_arm64(data: bytes) -> dict[str, bool]:
    """Scan ARM64 code in UniXNU.efi for SM8750 SPMI SDAM2 (PPID=0x71) and ResetSystem(EfiResetCold=0) (Pitfall #85)."""
    n = len(data) - (len(data) % 4)
    insns = struct.unpack_from(f"<{n // 4}I", data, 0) if n >= 4 else ()
    has_spmi_core = struct.pack("<I", 0x0C400000) in data or any((x & 0x7FFFFFE0) == 0x52A18800 for x in insns)
    has_spmi_chnl = struct.pack("<I", 0x0C500000) in data or any((x & 0x7FFFFFE0) == 0x52A18A00 for x in insns)
    has_sdam_ppid = any((x & 0x7FFFFFE0) == 0x528E2000 for x in insns)  # movz w/x, #0x7100
    cold_w0_insns = {0x2A1F03E0, 0xAA1F03E0, 0x52800000, 0xD2800000}
    has_cold_reset = False
    for i in range(len(insns) - 1):
        # gRT->ResetSystem is at offset 0x68 in EFI_RUNTIME_SERVICES: ldr xR, [xR, #0x68]; blr xR
        if (insns[i] & 0xFFFFFC00) == 0xF9403400 and (insns[i + 1] & 0xFFFFFC1F) == 0xD63F0000:
            window = insns[max(0, i - 8) : i]
            if any(w in cold_w0_insns for w in window):
                has_cold_reset = True
                break
    return {
        "has_spmi_core": has_spmi_core,
        "has_spmi_chnl": has_spmi_chnl,
        "has_sdam_ppid": has_sdam_ppid,
        "has_cold_reset": has_cold_reset,
    }


def _verify_elden_unixnu_efi(data: bytes, violations: list[str], *, require_current: bool = False) -> None:
    """Check board and Android support, plus the current menu contract for new releases."""
    if HOST_PATH_RE.search(data):
        violations.append("UniXNU.efi: embeds build-host personal path")
    if require_current and (b"remember_last\0" not in data or b"Menu last-os write failed" not in data):
        violations.append(
            "UniXNU.efi: missing remember_last config reader or last-OS writer, "
            "rebuild the Elden boot manager with the current firmware patch"
        )
    if ERHAI_RAMOOPS_BASE_U64 in data or ERHAI_RAMOOPS_CONSOLE_U64 in data:
        violations.append(
            "UniXNU.efi (Pitfall #71): embeds OnePlus erhai ramoops 0xAFFF00000; "
            "use ERHAI_BOARD=elden UniXNU.efi (0xC2000000)"
        )
    elif ELDEN_RAMOOPS_BASE_U64 not in data:
        violations.append(
            "UniXNU.efi (Pitfall #71): missing TB322FC elden ramoops 0xC2000000; "
            "use ERHAI_BOARD=elden UniXNU.efi"
        )
    imms = _scan_arm64_movz_imms(data)
    if {3392, 2400}.issubset(imms) or 13568 in imms:
        violations.append(
            f"UniXNU.efi (Pitfall #75): DarwinLoader embeds OnePlus erhai 3392x2400/13568 framebuffer (imms={sorted(imms)}); "
            f"apply boards/elden/uefi.patch (1904x3040, stride 7616) and rebuild firmware"
        )
    elif not {1904, 3040}.issubset(imms):
        violations.append(
            f"UniXNU.efi (Pitfall #75): DarwinLoader missing TB322FC 1904x3040 framebuffer immediates (found {sorted(imms)}); "
            f"apply boards/elden/uefi.patch and rebuild firmware"
        )
    # Pitfall #85 (Issue #16): Ensure ErhaiBootActionAndroid() was compiled with ERHAI_SDAM_PPID=0x71
    # (not constant-folded into a dead EFI_UNSUPPORTED branch).
    for marker in (b"Menu android request written", b"Menu android failed: SDAM2 read-back"):
        if marker not in data:
            violations.append(
                f"UniXNU.efi (Pitfall #85): missing Android SDAM2 action marker {marker.decode()!r} "
                f"(compiled with ERHAI_SDAM_PPID=0? Rebuild firmware with ERHAI_BOARD=elden board.toml [boot.stage0])"
            )
    sdam_sig = _scan_unixnu_android_sdam_arm64(data)
    if not (sdam_sig["has_spmi_core"] and sdam_sig["has_spmi_chnl"] and sdam_sig["has_sdam_ppid"]):
        violations.append(
            f"UniXNU.efi (Pitfall #85): missing SM8750 SPMI SDAM2 ARM64 path "
            f"(core={sdam_sig['has_spmi_core']}, chnl={sdam_sig['has_spmi_chnl']}, ppid71={sdam_sig['has_sdam_ppid']})"
        )
    if not sdam_sig["has_cold_reset"]:
        violations.append(
            "UniXNU.efi (Pitfall #85): missing gRT->ResetSystem(EfiResetCold=0) call sequence in Android/reboot action"
        )


def _select_unixnu_efi(out: Path, *, require_current: bool) -> Path:
    # A cached elden-release menu can predate the firmware just built in $OUT.
    rejected = []
    for path in (out / "elden-release/UniXNU.efi", out / "UniXNU.efi"):
        if not path.is_file():
            continue
        if not require_current:
            return path
        issues = []
        _verify_elden_unixnu_efi(path.read_bytes(), issues, require_current=True)
        if not issues:
            return path
        rejected.append(f"{path.relative_to(out)}: " + ", ".join(issues))
    if rejected:
        raise ValueError("No compatible Elden boot menu:\n  - " + "\n  - ".join(rejected))
    raise FileNotFoundError(f"Missing required boot artifact for prebuilt: {out / 'UniXNU.efi'}")


def _verify_elden_hw_dtb(data: bytes, violations: list[str]) -> None:
    """Reject OnePlus erhai-hw.dtb instead of Lenovo TB322FC elden.dts DTB (Pitfall #71)."""
    if b"oneplus,erhai" in data or b"OnePlus Pad 2 Pro" in data:
        violations.append(
            "boot-inputs/erhai-hw.dtb (Pitfall #71): embeds OnePlus Pad 2 Pro / oneplus,erhai; "
            "rebuild compile_esp_parts with ERHAI_BOARD=elden (boards/elden/elden.dts)"
        )
    elif b"lenovo,elden" not in data:
        violations.append(
            "boot-inputs/erhai-hw.dtb (Pitfall #71): missing 'lenovo,elden' compatible string; "
            "rebuild compile_esp_parts with ERHAI_BOARD=elden"
        )


NPU_MARKER = "graphics/TurnipMetal.bundle/Contents/Resources/elden-npu-queue-v1"
NPU_OBJECT = "native-kexts/ErhaiAdsp/CdspProbe.o"
NPU_SOCKET = b"/var/run/elden-npu-v1.sock"


def pack_npu(args, cfg):
    """Rebuild only the paired kernel/Metal components of a verified v1 release."""
    sys.path.insert(0, str(REPO_ROOT / "tools/EldenMetalNPU"))
    from native import stage, relink, graphics
    from runtime import air, driver

    dest = args.dist.resolve()
    if dest.exists():
        raise ValueError("pack-npu needs a new output directory")
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as temp:
        work = Path(temp)
        out, tree = work / "out", work / "tree"
        base = hydrate_prebuilt(args.base, out, cfg)
        if (base["upstream_commit"] != stage.BASE or base["upstream_version"] != "1.1.0"
                or base["profile"] != DEFAULT_PROFILE or base.get("npu") or (out / NPU_OBJECT).exists()):
            raise ValueError("need a clean matching v1.1.0 Elden prebuilt")
        stage.stage(args.repo, None, tree, False, release=True)
        objects = work / "objects"
        objects.mkdir()
        relink.compile_objects(tree, args.hid.resolve(), objects)
        relink.install_objects(out, objects)
        graphics.rebuild(tree, args.turnip.resolve(), out, work / "gpu")
        build = work / "driver"
        driver.build(args.turnip.resolve(), build, args.vulkan.resolve(), args.backend.resolve(),
                     isolated=False, release_npu=True)
        bundle = out / "graphics/TurnipMetal.bundle"
        binary = bundle / "Contents/MacOS/TurnipMetal"
        subprocess.run(["codesign", "--verify", "--strict", bundle], check=True)
        shutil.copyfile(build / "TurnipMetal", binary)
        air.install(args.turnip.resolve(), work / "air", args.compiler_backend.resolve(),
                    args.llvm.resolve(), bundle / "Contents/Resources")
        (out / NPU_MARKER).write_text("1\n")
        subprocess.run(["codesign", "--force", "--sign", "-", bundle], check=True)
        subprocess.run(["codesign", "--verify", "--strict", bundle], check=True)
        if NPU_SOCKET not in binary.read_bytes():
            raise ValueError("missing system Metal routing gate")
        if subprocess.check_output(["nm", "-gU", binary], text=True).split()[-1] != "_OBJC_CLASS_$_TurnipMetalDevice":
            raise ValueError("unexpected Metal principal")
        result = pack_prebuilt(repo=args.repo, out=out, dist=work / "dist",
                               cfg=cfg, profile_name=base["profile"], reuse_verified_base=True)
        (work / "dist").rename(dest)
        return result


# Check individual objects because a partial rebuild can leave stale code in the same module.
DRIVER_MARKERS = (
    ("Sm8750Dp", "Sm8750Dp.o", b"elden-dp-1080p120", "HDMI 1080p120 (#46)"),
    ("ErhaiAudioOutput", "Sm8750AudioDevice.o", b"_ZNK17Sm8750AudioDevice8controlsEjb", "display volume (#48)"),
    ("Sm8750Bluetooth", "Sm8750Bluetooth.o", b"sm8750-bt-le-reconnect", "BLE reconnect diagnostics (#50)"),
    ("Sm8750Wifi", "Sm8750Wifi.o", b"Sm8750WifiTxRecoveryV2", "Wi-Fi TX recovery"),
    ("Sm8750Wifi", "Sm8750Wifi.o", b"Sm8750WifiHePeerV1", "Wi-Fi HE peer negotiation"),
    ("Sm8750AirLink", "Sm8750SkywalkQueues.o", b"Sm8750SkywalkPacketPool", "AWDL packet preparation"),
    ("Sm8750AirLink", "Sm8750AirLinkInterface.o", b"HiddenInterface", "hidden AWDL service"),
    ("Sm8750Policy", "Sm8750Policy.o", b"sm8750_policy_sleep_protocol", "sleep protocol v2"),
    ("Sm8750Policy", "Sm8750Policy.o", b"sm8750_policy_sleep_cancel", "safe sleep cancellation"),
    ("Sm8750Policy", "Sm8750Policy.o", b"sm8750-policy-display-sleep-request", "display sleep request sequence"),
)


def check_driver_objects(modules, read_object) -> list[str]:
    issues = []
    for module, name, marker, feature in DRIVER_MARKERS:
        if module not in modules:
            continue
        path = f"native-kexts/{module}/{name}"
        try:
            data = read_object(path)
        except FileNotFoundError:
            issues.append(f"{path}: missing object, rebuild {module}")
            continue
        if marker not in data:
            issues.append(f"{path}: missing {feature}, rebuild {module}")
    return issues


def project_userland_sha256(items: list[tuple[str, Path, int | None]]) -> str:
    """Data:/Applications is only seeded on first install. OTA rebuilds Project."""
    digest = hashlib.sha256()
    for name, path, mode in sorted(items):
        if name.startswith(("toolbox/", "center/", elden_docker.PREFIX)):
            continue
        if path.is_symlink():
            value = ("link", os.readlink(path))
        else:
            value = (mode if mode is not None else path.stat().st_mode & 0o777, sha256_file(path))
        digest.update(json.dumps([name, *value]).encode())
    return digest.hexdigest()


TOOLBOX_KIT = "Contents/Resources/Toolkit"
TOOLBOX_REQUIRED = (
    "tools/components.json", "tools/install_elden_toolkit.sh",
    "tools/EldenStatus/EldenStatus.app/Contents/MacOS/EldenStatus",
    "tools/EldenStatus/elden-refreshd", "tools/EldenStatus/elden-npud",
    "tools/EldenKeyboard/EldenKeyboard.app/Contents/MacOS/EldenKeyboard",
    "tools/EldenUnlock/EldenUnlock.app/Contents/MacOS/EldenUnlock", "tools/EldenUnlock/elden-unlockd",
    "tools/EldenPowerKeySleep/elden-powerkey-sleep", "tools/EldenHaptics/elden-haptic",
    "tools/EldenOta/elden-ota", "tools/EldenOta/elden-self-update.py",
    "tools/EldenOta/runtime.tar.gz", "tools/EldenOta/runtime.sha256", "scripts/elden-install-runtime.sh",
    "scripts/elden-ota-files.txt", "scripts/elden-self-update.sh", "scripts/elden_wizard/releases.py",
)


def _parse_ota_manifest_entries(text: str) -> list[str]:
    return [
        line.strip()
        for line in text.splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]


def check_toolbox_payload(app: Path) -> str:
    kit = app / TOOLBOX_KIT
    missing = [name for name in TOOLBOX_REQUIRED if not (kit / name).is_file()]
    if missing:
        raise ValueError(f"Incomplete {app.name}, use the packaged toolkit build. Missing {missing}")
    ota_manifest = kit / "scripts/elden-ota-files.txt"
    ota_missing: list[str] = []
    for rel in _parse_ota_manifest_entries(ota_manifest.read_text(encoding="utf-8")):
        target = kit / rel
        if target.is_file() and target.stat().st_size > 0:
            continue
        if target.is_dir() and any(p.is_file() for p in target.rglob("*")):
            continue
        ota_missing.append(rel)
    if ota_missing:
        raise ValueError(f"Incomplete {app.name} OTA payload (scripts/elden-ota-files.txt). Missing {ota_missing}")
    return sha256_file(kit / "tools/components.json")


def toolbox_metadata(app: Path, cfg: dict, *, is_center: bool = False) -> dict:
    digest = check_toolbox_payload(app)
    catalog = json.loads((app / TOOLBOX_KIT / "tools/components.json").read_bytes())
    key = "center_bundled" if is_center else "toolbox_bundled"
    return {
        key: True,
        "toolbox_components_sha256": digest,
        "release_tag": catalog["tag"],
        "ota_revision": catalog["revisions"]["ota"],
        "macos_build": cfg["device"]["macos_build"],
    }


def pack_prebuilt(
    *,
    repo: Path,
    out: Path,
    dist: Path,
    cfg: dict,
    profile_name: str,
    toolbox_app: Path | None = None,
    center_app: Path | None = None,
    docker_dir: Path | None = None,
    reuse_verified_base: bool = False,
) -> dict:
    repo = Path(repo).resolve()
    out = Path(out).resolve()
    dist = Path(dist).resolve()
    dist.mkdir(parents=True, exist_ok=True)

    profiles = cfg.get("profiles", {})
    if profile_name not in profiles:
        raise ValueError(f"Unknown profile {profile_name!r}; available: {sorted(profiles)}")
    prof = profiles[profile_name]
    modules: list[str] = list(prof["modules"])
    banned = set(cfg["modules"]["banned_module_names"])
    if not prof.get("require_elden_aw88461", False):
        banned |= set(cfg["modules"].get("audio_opt_in_modules", ["ErhaiAudio", "ErhaiAudioOutput"]))
    hit = sorted(banned.intersection(modules))
    if hit:
        raise ValueError(f"Profile {profile_name!r} contains banned modules: {hit}")

    upstream_version = (repo / "VERSION").read_text().strip() if (repo / "VERSION").is_file() else "0.17.0"
    current_release = upstream_version.startswith("1.") and not reuse_verified_base
    if upstream_version.startswith("1."):
        # A paired NPU build retains the verified base release's menu and sleep driver.
        checked = [m for m in modules if m != "Sm8750Policy"] if reuse_verified_base else modules
        issues = check_driver_objects(checked, lambda path: (out / path).read_bytes())
        if issues:
            raise ValueError("Stale kernel drivers:\n  - " + "\n  - ".join(issues))

    # 1. Boot archive (prefer elden FD/DTB/shim from elden-release, falling back to $OUT canonical paths).
    fd_src = out / "elden-release/elden-esp-v0.14.0.fd"
    if not fd_src.is_file():
        fd_src = out / "erhai-esp.fd/erhai-esp.fd"
    if not fd_src.is_file():
        fd_src = out / "erhai-esp.fd"
    hw_dtb_src = out / "elden-release/erhai-hw.dtb"
    if not hw_dtb_src.is_file():
        hw_dtb_src = out / "boot-inputs/erhai-hw.dtb"
    shim_src = out / "elden-release/esp-shim.bin"
    if not shim_src.is_file():
        shim_src = out / "boot-inputs/esp-shim.bin"
    abl_dtb_src = out / "boot-inputs/erhai-abl.dtb"
    unixnu_src = _select_unixnu_efi(out, require_current=current_release)

    required_boot = [
        ("erhai-esp.fd", fd_src, 0o644),
        ("UniXNU.efi", unixnu_src, 0o644),
        ("boot-inputs/erhai-hw.dtb", hw_dtb_src, 0o644),
        ("boot-inputs/esp-shim.bin", shim_src, 0o644),
    ]
    boot_items: list[tuple[str, Path, int | None]] = []
    for arc, src, mode in required_boot:
        if not src.is_file():
            raise FileNotFoundError(f"Missing required boot artifact for prebuilt: {src}")
        boot_items.append((arc, src, mode))
    if abl_dtb_src.is_file():
        boot_items.append(("boot-inputs/erhai-abl.dtb", abl_dtb_src, 0o644))
    for opt_name in ("Ext4Dxe.efi", "stage0.bin"):
        opt_p = out / opt_name
        if opt_p.is_file():
            boot_items.append((opt_name, opt_p, 0o644))

    # 2. Kernel archive (kernel.macho + unlinked objects/descriptors for ONLY profile modules).
    kernel_macho = out / "builder/out/k27/kernel.macho"
    if not kernel_macho.is_file():
        raise FileNotFoundError(f"Missing kernel.macho: {kernel_macho}")
    kernel_items: list[tuple[str, Path, int | None]] = [
        ("builder/out/k27/kernel.macho", kernel_macho, 0o644),
    ]
    seen_kext: set[str] = set()
    for mod in modules:
        # NativeUfs needs persistent-kexts/NativeUfs (for --persistent-data) plus native-kexts/NativeUfs if present.
        roots = [out / "persistent-kexts", out / "native-kexts"] if mod == "NativeUfs" else [out / "native-kexts"]
        found_any = False
        for base in roots:
            prefix = base.name
            desc = base / f"{mod}.json"
            if desc.is_file():
                found_any = True
                arc = f"{prefix}/{mod}.json"
                if arc not in seen_kext:
                    seen_kext.add(arc)
                    kernel_items.append((arc, desc, 0o644))
            lic = base / f"{mod}.json.license"
            if lic.is_file():
                arc = f"{prefix}/{mod}.json.license"
                if arc not in seen_kext:
                    seen_kext.add(arc)
                    kernel_items.append((arc, lic, 0o644))
            obj_dir = base / mod
            if obj_dir.is_dir():
                found_any = True
                for arc, src, mode in _collect_dir_items(obj_dir, f"{prefix}/{mod}"):
                    if arc not in seen_kext:
                        seen_kext.add(arc)
                        kernel_items.append((arc, src, mode))
        if not found_any:
            raise FileNotFoundError(f"Missing kext objects/descriptor for module {mod!r} in {out}")

    # 3. Userland archive (TurnipMetal.bundle + helpers + wifi/rotate/utilities — ZERO vendor firmware).
    userland_items: list[tuple[str, Path, int | None]] = []
    bundle_dir = out / "graphics/TurnipMetal.bundle"
    if not bundle_dir.is_dir():
        raise FileNotFoundError(f"Missing TurnipMetal.bundle: {bundle_dir}")
    userland_items.extend(_collect_dir_items(bundle_dir, "graphics/TurnipMetal.bundle"))
    for helper in ("adreno-firmware", "erhai-metal-probe"):
        hp = out / "graphics" / helper
        if not hp.is_file():
            raise FileNotFoundError(f"Missing graphics helper: {hp}")
        userland_items.append((f"graphics/{helper}", hp, 0o755))

    wifi_inst = out / "wifi/install"
    if not wifi_inst.is_dir():
        raise FileNotFoundError(f"Missing wifi/install: {wifi_inst}")
    # Strictly exclude Library/Firmware/** so zero Lenovo/Qualcomm WCN7851 blobs enter the release archive.
    userland_items.extend(_collect_dir_items(wifi_inst, "wifi/install", skip_prefixes=("Library/Firmware",)))

    rot_inst = out / "rotate/install"
    if not rot_inst.is_dir():
        raise FileNotFoundError(f"Missing rotate/install: {rot_inst}")
    # Pitfall #46 freshness check before packing.
    rot_built = out / "rotate/sm8750-rotated"
    rot_staged = rot_inst / "usr/local/libexec/sm8750-rotated"
    if not rot_staged.is_file():
        raise FileNotFoundError(f"Missing sm8750-rotated: {rot_staged}")
    if rot_built.is_file() and rot_built.read_bytes() != rot_staged.read_bytes():
        raise ValueError("Pitfall #46: rotate/install/usr/local/libexec/sm8750-rotated is stale vs rotate/sm8750-rotated")
    userland_items.extend(_collect_dir_items(rot_inst, "rotate/install"))

    util_inst = out / "utilities/install"
    if not util_inst.is_dir():
        raise FileNotFoundError(f"Missing utilities/install: {util_inst}")
    userland_items.extend(_collect_dir_items(util_inst, "utilities/install", skip_prefixes=ELDEN_SKIP_UTILITIES))

    center_src: Path | None = None
    if center_app is not None:
        center_src = Path(center_app).resolve()
        if not (center_src.is_dir() and (center_src / "Contents/MacOS/EldenCenter").is_file()):
            raise FileNotFoundError(f"Missing EldenCenter.app executable in {center_src}")
    elif toolbox_app is not None and (Path(toolbox_app).resolve() / "Contents/MacOS/EldenCenter").is_file():
        center_src = Path(toolbox_app).resolve()
    elif (out / "center/EldenCenter.app/Contents/MacOS/EldenCenter").is_file():
        center_src = out / "center/EldenCenter.app"

    toolbox: dict = {}
    if center_src is not None:
        toolbox = toolbox_metadata(center_src, cfg, is_center=True)
        userland_items.extend(_collect_dir_items(center_src, "center/EldenCenter.app"))
    else:
        tb_src = Path(toolbox_app).resolve() if toolbox_app is not None else (out / "toolbox/EldenToolbox.app")
        if tb_src.is_dir() and (tb_src / "Contents/MacOS/EldenToolbox").is_file():
            toolbox = toolbox_metadata(tb_src, cfg, is_center=False)
            userland_items.extend(_collect_dir_items(tb_src, "toolbox/EldenToolbox.app"))
        elif toolbox_app is not None:
            raise FileNotFoundError(f"Missing EldenToolbox.app executable in {tb_src}")

    # Keep the stock payload intact for disk-preserving updates and recovery.
    factory = {}
    if docker_dir is not None:
        if not upstream_version.startswith("1.") or profile_name != DEFAULT_PROFILE:
            raise ValueError("Docker requires the v1 elden base profile")
        if toolbox:
            selected = center_src if center_src is not None else tb_src
            elden_docker.check_updater((selected / elden_docker.OTA_SUFFIX).read_bytes())
        factory["docker"] = elden_docker.add_to_archives(
            docker_dir, cfg, profile_name, dict(boot=boot_items, kernel=kernel_items, userland=userland_items))
        if current_release:
            # The EFI selected on a fresh install must pass the same menu checks as
            # the stock recovery loader before replacing any existing archive.
            issues = []
            _verify_elden_unixnu_efi((Path(docker_dir) / "UniXNU.efi").read_bytes(), issues, require_current=True)
            if issues:
                raise ValueError(elden_docker.PREFIX + ", ".join(issues))
    archives_meta: dict[str, dict] = {}
    for role, items in (("boot", boot_items), ("kernel", kernel_items), ("userland", userland_items)):
        filename = ARCHIVE_NAMES[role]
        dest_zst = dist / filename
        _pack_tar_zst(items, dest_zst)
        archives_meta[role] = {
            "filename": filename,
            "bytes": dest_zst.stat().st_size,
            "sha256": sha256_file(dest_zst),
            "members": len(items),
        }

    upstream_commit = os.environ.get("PROJECT_REVISION", "")
    if not upstream_commit and (repo / ".git").exists():
        res = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True)
        if res.returncode == 0:
            upstream_commit = res.stdout.strip()

    fw = cfg.get("firmware", {})
    firmware_pins = {k: v for k, v in fw.items() if k.endswith("_sha256") or k.endswith("_bytes")}

    manifest = {
        "format": MANIFEST_FORMAT,
        "board": "elden",
        "model": cfg.get("device", {}).get("model", "LENOVO TB322FC"),
        "upstream_version": upstream_version,
        "upstream_commit": upstream_commit,
        "profile": profile_name,
        "modules": modules,
        "require_elden_aw88461": bool(prof.get("require_elden_aw88461", False)),
        "built_at_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "firmware_pins": firmware_pins,
        "archives": archives_meta,
        "project_userland_sha256": project_userland_sha256(userland_items),
    }
    if (out / NPU_MARKER).exists():
        manifest["npu"] = {"abi": 1, "default_enabled": False}
    manifest.update(toolbox)
    manifest.update(factory)
    manifest_path = dist / MANIFEST_NAME
    manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")

    sum_files = sorted([MANIFEST_NAME, *ARCHIVE_NAMES.values()])
    sums = "".join(f"{sha256_file(dist / name)}  {name}\n" for name in sum_files)
    (dist / SUMS_NAME).write_text(sums)

    violations = verify_prebuilt_dist(dist, cfg, require_current_drivers=current_release)
    if violations:
        raise ValueError("Prebuilt compliance gate failed:\n  - " + "\n  - ".join(violations))
    return manifest


def inject_toolbox_prebuilt(
    *,
    base_dist: Path,
    toolbox_app: Path | None = None,
    center_app: Path | None = None,
    dist: Path,
    cfg: dict,
) -> dict:
    """Embed unified EldenCenter.app (preferred) or legacy EldenToolbox.app into a verified prebuilt userland archive while preserving boot/kernel byte-identically."""
    base_dist = Path(base_dist).resolve()
    dist = Path(dist).resolve()
    selected = Path(center_app).resolve() if center_app is not None else (Path(toolbox_app).resolve() if toolbox_app is not None else None)
    if selected is None:
        raise ValueError("Must specify --center-app or --toolbox-app")
    is_center = center_app is not None or (selected / "Contents/MacOS/EldenCenter").is_file()
    if is_center:
        if not (selected.is_dir() and (selected / "Contents/MacOS/EldenCenter").is_file()):
            raise FileNotFoundError(f"Invalid EldenCenter.app bundle: {selected}")
    else:
        if not (selected.is_dir() and (selected / "Contents/MacOS/EldenToolbox").is_file()):
            raise FileNotFoundError(f"Invalid EldenToolbox.app bundle: {selected}")
    toolbox = toolbox_metadata(selected, cfg, is_center=is_center)

    # The existing bundled toolbox/center inside base_dist is deleted and replaced below,
    # so ignore violations solely on that outgoing toolbox payload while keeping full
    # strict verification on boot, kernel, userland, and on the output dist afterward.
    base_violations = [
        v
        for v in verify_prebuilt_dist(base_dist, cfg)
        if not v.startswith((
            "Incomplete toolbox component payload:",
            "Incomplete toolbox OTA payload",
            "Toolbox component catalog digest mismatch",
        ))
    ]
    if base_violations:
        raise ValueError("Refusing to inject toolbox into non-compliant base prebuilt:\n  - " + "\n  - ".join(base_violations))

    dist.mkdir(parents=True, exist_ok=True)
    manifest = json.loads((base_dist / MANIFEST_NAME).read_text(encoding="utf-8"))

    if "docker" in manifest:
        elden_docker.check_updater((selected / elden_docker.OTA_SUFFIX).read_bytes())

    # Preserve boot & kernel archives 100% bit-for-bit identical to the hardware-verified baseline
    for role in ("boot", "kernel"):
        fn = ARCHIVE_NAMES[role]
        shutil.copyfile(base_dist / fn, dist / fn)

    with tempfile.TemporaryDirectory(dir=dist, prefix=".inject-toolbox-") as tmp:
        tmp_dir = Path(tmp)
        user_tar = tmp_dir / "userland.tar"
        user_root = tmp_dir / "userland-root"
        _zstd_decompress(base_dist / ARCHIVE_NAMES["userland"], user_tar)
        _safe_extract_tar(user_tar, user_root)

        for stale in (user_root / "toolbox/EldenToolbox.app", user_root / "center/EldenCenter.app"):
            if stale.exists():
                shutil.rmtree(stale)
        app_dst = user_root / ("center/EldenCenter.app" if is_center else "toolbox/EldenToolbox.app")
        app_dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(selected, app_dst, symlinks=True)

        user_items = _collect_dir_items(user_root, "")
        manifest["project_userland_sha256"] = project_userland_sha256(user_items)
        dest_user_zst = dist / ARCHIVE_NAMES["userland"]
        _pack_tar_zst(user_items, dest_user_zst)

    manifest["built_at_utc"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
    manifest.pop("toolbox_bundled", None)
    manifest.pop("center_bundled", None)
    manifest.update(toolbox)
    manifest["archives"]["userland"] = {
        "filename": ARCHIVE_NAMES["userland"],
        "bytes": dest_user_zst.stat().st_size,
        "sha256": sha256_file(dest_user_zst),
        "members": len(user_items),
    }
    manifest_path = dist / MANIFEST_NAME
    manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    sum_files = sorted([MANIFEST_NAME, *ARCHIVE_NAMES.values()])
    sums = "".join(f"{sha256_file(dist / name)}  {name}\n" for name in sum_files)
    (dist / SUMS_NAME).write_text(sums, encoding="utf-8")

    violations = verify_prebuilt_dist(dist, cfg)
    if violations:
        raise ValueError("Prebuilt compliance gate failed after toolbox injection:\n  - " + "\n  - ".join(violations))
    return manifest


def verify_toolkit_release(directory: Path, manifest: dict, userland: tarfile.TarFile) -> None:
    """Compare the published checksums, both downloads and the factory copy."""
    lines = (directory / "SHA256SUMS.txt").read_bytes().splitlines(keepends=True)
    marker = b"# elden-components-v1 "
    rows = [line[len(marker):] for line in lines if line.startswith(marker)]
    if len(rows) != 1 or hashlib.sha256(rows[0]).hexdigest() != manifest.get("toolbox_components_sha256"):
        raise ValueError("toolkit and prebuilt component catalogs differ")
    catalog = json.loads(rows[0])
    tag = catalog["tag"]
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._-]*", tag) or tag != manifest.get("release_tag"):
        raise ValueError("toolkit tag differs from system release")
    if catalog["revisions"]["ota"] != manifest.get("ota_revision"):
        raise ValueError("OTA revision differs from system release")
    kit = f"legion-y700-gen4-macos-toolkit-{tag}-macos-arm64"
    is_center = bool(manifest.get("center_bundled"))
    app_name = "EldenCenter" if is_center else "EldenToolbox"
    standalone = directory / f"{app_name}-{tag}-macos-arm64.zip"
    archive = directory / f"{kit}.tar.gz"
    for path in (standalone, archive):
        suffix = b"  " + path.name.encode()
        matches = [line.rstrip() for line in lines if line.rstrip().endswith(suffix)]
        if matches != [sha256_file(path).encode() + suffix]:
            raise ValueError(f"release digest mismatch: {path.name}")

    def app_files(tar: tarfile.TarFile, prefix: str) -> dict[str, bytes]:
        return {m.name[len(prefix):]: hashlib.sha256(tar.extractfile(m).read()).digest()
                for m in tar if m.isfile() and m.name.startswith(prefix)}

    factory_prefix = "center/EldenCenter.app/" if is_center else "toolbox/EldenToolbox.app/"
    factory = app_files(userland, factory_prefix)
    with tarfile.open(archive, "r:gz") as tar:
        if tar.extractfile(f"{kit}/tools/components.json").read() != rows[0]:
            raise ValueError("toolkit installer catalog differs from update feed")
        if app_files(tar, f"{kit}/tools/{app_name}/{app_name}.app/") != factory:
            raise ValueError("toolkit app differs from factory app")
    with zipfile.ZipFile(standalone) as zf:
        prefix = f"{app_name}.app/"
        files = {m.filename[len(prefix):]: hashlib.sha256(zf.read(m)).digest()
                 for m in zf.infolist() if not m.is_dir() and m.filename.startswith(prefix)}
        if not files or files != factory:
            raise ValueError("standalone app differs from factory app")


def verify_prebuilt_dist(dist: Path, cfg: dict, *, require_current_drivers: bool = False,
                         toolkit_dir: Path | None = None, for_install: bool = False) -> list[str]:
    """Mandatory compliance & integrity gate for elden prebuilt release archives. Returns list of violations."""
    if for_install and (require_current_drivers or toolkit_dir is not None):
        raise ValueError("Installation filtering cannot be combined with release checks")
    dist = Path(dist).resolve()
    violations: list[str] = []
    manifest_path = dist / MANIFEST_NAME
    sums_path = dist / SUMS_NAME
    if not manifest_path.is_file():
        return [f"Missing {MANIFEST_NAME} in {dist}"]
    if not sums_path.is_file():
        return [f"Missing {SUMS_NAME} in {dist}"]

    try:
        manifest = json.loads(manifest_path.read_text())
    except (OSError, ValueError) as exc:
        return [f"Invalid {MANIFEST_NAME}: {exc}"]

    if manifest.get("format") != MANIFEST_FORMAT:
        violations.append(f"Unsupported manifest format: {manifest.get('format')!r}")
    if manifest.get("board") != "elden":
        violations.append(f"Unexpected manifest board: {manifest.get('board')!r} (expected 'elden')")

    sums: dict[str, str] = {}
    for line in sums_path.read_text().splitlines():
        if not line.strip():
            continue
        m = re.fullmatch(r"([0-9a-f]{64})  (.+)", line)
        if not m:
            violations.append(f"Malformed line in {SUMS_NAME}: {line!r}")
            continue
        if m.group(2) in sums:
            violations.append(f"Duplicate entry in {SUMS_NAME}: {m.group(2)}")
        sums[m.group(2)] = m.group(1)

    expected_sum_files = {MANIFEST_NAME, *ARCHIVE_NAMES.values()}
    if set(sums) != expected_sum_files:
        violations.append(f"{SUMS_NAME} file set mismatch: got {sorted(sums)}, expected {sorted(expected_sum_files)}")

    for name, want in sums.items():
        p = dist / name
        if not p.is_file():
            violations.append(f"Missing file listed in {SUMS_NAME}: {name}")
        elif sha256_file(p) != want:
            violations.append(f"SHA-256 mismatch for {name}")

    archives = manifest.get("archives", {})
    if set(archives) != set(ARCHIVE_NAMES):
        violations.append(f"Manifest archives mismatch: got {sorted(archives)}, expected {sorted(ARCHIVE_NAMES)}")
    for role, filename in ARCHIVE_NAMES.items():
        entry = archives.get(role, {})
        p = dist / filename
        if entry.get("filename") != filename:
            violations.append(f"Manifest role {role} filename mismatch: {entry.get('filename')!r}")
        if p.is_file():
            if entry.get("sha256") != sha256_file(p) or entry.get("bytes") != p.stat().st_size:
                violations.append(f"Manifest digest/size mismatch for {filename}")

    if violations:
        return violations

    banned_mods = set(cfg.get("modules", {}).get("banned_module_names", []))
    require_aw = bool(manifest.get("require_elden_aw88461", False))
    manifest_mods = set(manifest.get("modules", ()))

    saw_kernel = False
    saw_aw88461 = False
    saw_vendor_fw = False
    saw_video_obj = False
    saw_touch_obj = False
    saw_wcn_helper = False
    saw_rotated = False
    saw_fd = False
    saw_hw_dtb = False
    saw_shim = False
    saw_unixnu = False
    saw_turnip = False
    saw_toolbox_bin = False
    saw_center_bin = False
    npu_parts = set()
    boot_shim_data: bytes | None = None
    boot_fd_size: int | None = None

    with tempfile.TemporaryDirectory(prefix=".verify-elden-prebuilt-") as tmp:
        tmp_dir = Path(tmp)
        for role, filename in ARCHIVE_NAMES.items():
            tar_path = tmp_dir / f"{role}.tar"
            _zstd_decompress(dist / filename, tar_path)
            with tarfile.open(tar_path, "r") as tar:
                try:
                    elden_docker.check_archive(cfg, manifest, role, tar)
                except (OSError, KeyError, TypeError, ValueError, tarfile.TarError) as exc:
                    violations.append(f"{filename}: invalid Docker payload: {exc}")
                if role == "userland" and toolkit_dir is not None:
                    try:
                        verify_toolkit_release(toolkit_dir, manifest, tar)
                    except (OSError, KeyError, ValueError, tarfile.TarError, zipfile.BadZipFile) as exc:
                        violations.append(f"Toolkit release mismatch: {exc}")
                # Older releases shipped a scanner-only app without an offline catalog.
                if role == "userland" and "toolbox_components_sha256" in manifest:
                    app_prefix = "center/EldenCenter.app" if manifest.get("center_bundled") else "toolbox/EldenToolbox.app"
                    prefix = f"{app_prefix}/{TOOLBOX_KIT}/"
                    members = {m.name for m in tar.getmembers() if m.isfile() and m.size > 0}
                    missing = [name for name in TOOLBOX_REQUIRED if prefix + name not in members]
                    if missing:
                        violations.append(f"Incomplete toolbox component payload: {missing}")
                    else:
                        catalog = tar.extractfile(prefix + "tools/components.json")
                        if hashlib.sha256(catalog.read()).hexdigest() != manifest["toolbox_components_sha256"]:
                            violations.append("Toolbox component catalog digest mismatch")
                        if not for_install:
                            ota_file = tar.extractfile(prefix + "scripts/elden-ota-files.txt")
                            ota_text = ota_file.read().decode("utf-8") if ota_file is not None else ""
                            ota_missing = [
                                rel for rel in _parse_ota_manifest_entries(ota_text)
                                if (prefix + rel) not in members
                                and not any(m.startswith(prefix + rel + "/") for m in members)
                            ]
                            if ota_missing:
                                violations.append(
                                    f"Incomplete toolbox OTA payload (scripts/elden-ota-files.txt): {ota_missing}"
                                )
                if role == "kernel" and require_current_drivers:
                    def read_object(path: str) -> bytes:
                        try:
                            member = tar.getmember(path)
                        except KeyError:
                            return b""
                        if not member.isfile():
                            return b""
                        with tar.extractfile(member) as obj:
                            return obj.read()

                    modules = cfg.get("profiles", {}).get(manifest.get("profile"), {}).get("modules", manifest_mods)
                    violations.extend(check_driver_objects(modules, read_object))
                for member in tar.getmembers():
                    rel = PurePosixPath(member.name)
                    if rel.is_absolute() or ".." in rel.parts or not rel.parts:
                        violations.append(f"{filename}: unsafe member path {member.name!r}")
                        continue
                    if member.isdev() or member.isfifo() or member.islnk():
                        violations.append(f"{filename}: forbidden entry type {member.name!r}")
                        continue
                    if member.issym():
                        link = PurePosixPath(member.linkname)
                        if link.is_absolute() or ".." in link.parts:
                            violations.append(f"{filename}: unsafe symlink {member.name!r} -> {member.linkname!r}")
                        continue
                    _check_forbidden_path(filename, member.name, violations, for_install=for_install)
                    if role == "kernel":
                        for bmod in banned_mods:
                            if f"/{bmod}/" in f"/{member.name}" or member.name.endswith(f"/{bmod}.json"):
                                violations.append(f"{filename}: banned OnePlus module {bmod!r} leaked ({member.name})")
                    if not member.isfile():
                        continue
                    fobj = tar.extractfile(member)
                    assert fobj is not None
                    if member.name == "builder/out/k27/kernel.macho":
                        saw_kernel = True
                        kdata = fobj.read()
                        _verify_clean_kernel_macho(kdata, violations)
                        if HOST_PATH_RE.search(kdata):
                            violations.append(f"{filename}:{member.name}: embeds build-host personal path")
                    elif member.name == "native-kexts/ErhaiAudio/Aw88461.o":
                        saw_aw88461 = True
                        adata = fobj.read()
                        _verify_aw88461_object(adata, cfg, violations)
                        if HOST_PATH_RE.search(adata):
                            violations.append(f"{filename}:{member.name}: embeds build-host personal path")
                    elif member.name in (
                        "native-kexts/Sm8750Gpu/VendorFirmware.o",
                        "native-kexts/Sm8750Gpu/coalesced/VendorFirmware.o",
                    ):
                        saw_vendor_fw = True
                        vdata = fobj.read()
                        _verify_vendor_firmware_object(member.name, vdata, cfg, violations)
                        if HOST_PATH_RE.search(vdata):
                            violations.append(f"{filename}:{member.name}: embeds build-host personal path")
                    elif member.name == "native-kexts/Sm8750Video/Sm8750Video.o":
                        saw_video_obj = True
                        vid_data = fobj.read()
                        _verify_sm8750_video_object(vid_data, cfg, violations)
                        if HOST_PATH_RE.search(vid_data):
                            violations.append(f"{filename}:{member.name}: embeds build-host personal path")
                    elif member.name == "native-kexts/ErhaiTouch/Nt36536.o":
                        saw_touch_obj = True
                        tch_data = fobj.read()
                        _verify_nt36536_touch_object(tch_data, cfg, violations)
                        if HOST_PATH_RE.search(tch_data):
                            violations.append(f"{filename}:{member.name}: embeds build-host personal path")
                    elif member.name == "wifi/install/usr/local/libexec/wcn7860-firmware":
                        saw_wcn_helper = True
                        wdata = fobj.read()
                        _verify_wcn7860_firmware_helper(wdata, cfg, violations)
                        if HOST_PATH_RE.search(wdata):
                            violations.append(f"{filename}:{member.name}: embeds build-host personal path")
                    elif member.name == "boot-inputs/esp-shim.bin":
                        saw_shim = True
                        sdata = fobj.read()
                        boot_shim_data = sdata
                        if HOST_PATH_RE.search(sdata):
                            violations.append(f"{filename}:{member.name}: embeds build-host personal path")
                    elif member.name in ("UniXNU.efi", elden_docker.PREFIX + "UniXNU.efi"):
                        if member.name == "UniXNU.efi":
                            saw_unixnu = True
                        issues = []
                        _verify_elden_unixnu_efi(fobj.read(), issues, require_current=require_current_drivers)
                        violations.extend(msg.replace("UniXNU.efi", member.name, 1) for msg in issues)
                    elif member.name == "boot-inputs/erhai-hw.dtb":
                        saw_hw_dtb = True
                        ddata = fobj.read()
                        _verify_elden_hw_dtb(ddata, violations)
                        if HOST_PATH_RE.search(ddata):
                            violations.append(f"{filename}:{member.name}: embeds build-host personal path")
                    elif member.name == "erhai-esp.fd":
                        saw_fd = True
                        fd_data = fobj.read()
                        boot_fd_size = len(fd_data)
                        _verify_elden_esp_fd(fd_data, violations)
                        if HOST_PATH_RE.search(fd_data):
                            violations.append(f"{filename}:{member.name}: embeds build-host personal path")
                    else:
                        if member.name in (NPU_OBJECT, NPU_MARKER, "native-kexts/Sm8750Sensors/Sm8750Sensors.o",
                                          "native-kexts/ErhaiAdsp/objects.json",
                                          "graphics/TurnipMetal.bundle/Contents/MacOS/TurnipMetal"):
                            data = fobj.read()
                            if HOST_PATH_RE.search(data):
                                violations.append(f"{filename}:{member.name}: embeds build-host personal path")
                            if member.name == NPU_OBJECT:
                                npu_parts.add("queue")
                                if b"libelden_mix_skel.so" not in data:
                                    violations.append("CDSP module missing")
                            elif member.name == NPU_MARKER:
                                npu_parts.add("marker")
                                if data != b"1\n":
                                    violations.append("bad NPU ABI marker")
                            elif member.name.endswith("Sm8750Sensors.o") and b"elden-npu-queue-v1" in data:
                                npu_parts.add("sensor")
                            elif member.name.endswith("objects.json") and b"/CdspProbe.o" in data:
                                npu_parts.add("link")
                            elif member.name.endswith("/TurnipMetal"):
                                saw_turnip = True
                                if NPU_SOCKET in data:
                                    npu_parts.add("driver")
                            continue
                        if member.name == "rotate/install/usr/local/libexec/sm8750-rotated":
                            saw_rotated = True
                        if member.name == "toolbox/EldenToolbox.app/Contents/MacOS/EldenToolbox":
                            saw_toolbox_bin = True
                        if member.name == "center/EldenCenter.app/Contents/MacOS/EldenCenter":
                            saw_center_bin = True
                        _scan_stream_for_host_paths(filename, member.name, fobj, violations)

    if "npu" in manifest or npu_parts:
        if manifest.get("npu") != {"abi": 1, "default_enabled": False} or npu_parts != {
                "marker", "queue", "sensor", "link", "driver"}:
            violations.append("incomplete or inconsistent NPU kernel, Metal driver and default-off policy")
    if boot_shim_data is not None:
        _verify_elden_esp_shim(boot_shim_data, violations, fd_bytes=boot_fd_size)
    if not saw_fd:
        violations.append("boot archive missing erhai-esp.fd")
    if not saw_unixnu:
        violations.append("boot archive missing UniXNU.efi")
    if not saw_hw_dtb:
        violations.append("boot archive missing boot-inputs/erhai-hw.dtb")
    if not saw_shim:
        violations.append("boot archive missing boot-inputs/esp-shim.bin")
    if not saw_kernel:
        violations.append("kernel archive missing builder/out/k27/kernel.macho")
    if require_aw and not saw_aw88461:
        violations.append("kernel archive missing native-kexts/ErhaiAudio/Aw88461.o for AW88461 profile")
    if "Sm8750Gpu" in manifest_mods and not saw_vendor_fw:
        violations.append("kernel archive missing native-kexts/Sm8750Gpu/VendorFirmware.o")
    if "Sm8750Video" in manifest_mods and not saw_video_obj:
        violations.append("kernel archive missing native-kexts/Sm8750Video/Sm8750Video.o")
    if "ErhaiTouch" in manifest_mods and not saw_touch_obj:
        violations.append("kernel archive missing native-kexts/ErhaiTouch/Nt36536.o")
    if not saw_turnip:
        violations.append("userland archive missing graphics/TurnipMetal.bundle/Contents/MacOS/TurnipMetal")
    if not saw_wcn_helper:
        violations.append("userland archive missing wifi/install/usr/local/libexec/wcn7860-firmware")
    if not saw_rotated:
        violations.append("userland archive missing rotate/install/usr/local/libexec/sm8750-rotated")
    if manifest.get("toolbox_bundled") and not saw_toolbox_bin:
        violations.append("userland archive declares toolbox_bundled=true but misses toolbox/EldenToolbox.app/Contents/MacOS/EldenToolbox")
    if manifest.get("center_bundled") and not saw_center_bin:
        violations.append("userland archive declares center_bundled=true but misses center/EldenCenter.app/Contents/MacOS/EldenCenter")

    return violations


def _safe_extract_tar(tar_path: Path, dest_root: Path, *, installing_userland: bool = False) -> None:
    dest_root = Path(dest_root).resolve()
    dest_root.mkdir(parents=True, exist_ok=True)
    with tarfile.open(tar_path, "r") as tar:
        members = tar.getmembers()
        for member in members:
            rel = PurePosixPath(member.name)
            if rel.is_absolute() or ".." in rel.parts or not rel.parts:
                raise ValueError(f"Unsafe archive path: {member.name}")
            if member.isdev() or member.isfifo() or member.islnk():
                raise ValueError(f"Unsupported archive entry type: {member.name}")
            if member.issym():
                link = PurePosixPath(member.linkname)
                if link.is_absolute() or ".." in link.parts:
                    raise ValueError(f"Unsafe symlink in archive: {member.name} -> {member.linkname}")
                resolved = (dest_root / rel.parent / link).resolve()
                if not resolved.is_relative_to(dest_root):
                    raise ValueError(f"Symlink escapes extraction root: {member.name} -> {member.linkname}")
        for member in members:
            if installing_userland and _retired_utility(member.name):
                continue
            rel = PurePosixPath(member.name)
            parent = (dest_root / rel.parent).resolve()
            if not parent.is_relative_to(dest_root):
                raise ValueError(f"Extraction path escapes root: {member.name}")
            target = parent / rel.name
            if member.isdir():
                target.mkdir(parents=True, exist_ok=True)
            elif member.issym():
                target.parent.mkdir(parents=True, exist_ok=True)
                if target.is_symlink() or target.exists():
                    target.unlink()
                target.symlink_to(member.linkname)
            elif member.isfile():
                target.parent.mkdir(parents=True, exist_ok=True)
                if target.is_symlink() or target.exists():
                    target.unlink()
                with tar.extractfile(member) as src, target.open("wb") as dst:
                    assert src is not None
                    shutil.copyfileobj(src, dst)
                target.chmod(member.mode & 0o777)


def hydrate_prebuilt(dist: Path, out: Path, cfg: dict) -> dict:
    """Verify compliance + SHA-256sums, then safely extract all 3 archives into target $OUT."""
    violations = verify_prebuilt_dist(dist, cfg, for_install=True)
    if violations:
        raise ValueError("Refusing to hydrate non-compliant prebuilt dist:\n  - " + "\n  - ".join(violations))
    out = Path(out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out, prefix=".hydrate-") as tmp:
        tmp_dir = Path(tmp)
        for role, filename in ARCHIVE_NAMES.items():
            tar_path = tmp_dir / f"{role}.tar"
            _zstd_decompress(dist / filename, tar_path)
            # A signed app is a complete bundle. Retaining removed resources
            # from an earlier extraction invalidates its resource seal.
            if role == "userland":
                for rel_app in ("toolbox/EldenToolbox.app", "center/EldenCenter.app"):
                    previous = out / rel_app
                    if previous.is_dir() and not previous.parent.is_symlink():
                        shutil.rmtree(previous)
            _safe_extract_tar(tar_path, out, installing_userland=role == "userland")
    # The Project volume travels in BOOT.BIN, including when a previous boot is restored.
    shutil.copyfile(dist / SUMS_NAME, out / SUMS_NAME)
    shutil.copyfile(dist / MANIFEST_NAME, out / MANIFEST_NAME)
    return json.loads((dist / MANIFEST_NAME).read_text())


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_pack = sub.add_parser("pack", help="Pack compliance-audited elden prebuilt archives from Linux $OUT")
    p_pack.add_argument("--repo", type=Path, required=True, help="Patched onepluspad-2pro-macos repo path")
    p_pack.add_argument("--out", type=Path, required=True, help="Linux builder $OUT directory")
    p_pack.add_argument("--dist", type=Path, required=True, help="Destination directory for .tar.zst + manifest + sums")
    p_pack.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    p_pack.add_argument("--profile", default=DEFAULT_PROFILE)
    docker = p_pack.add_mutually_exclusive_group()
    docker.add_argument("--docker-dir", type=Path, help="Keyless factory inputs (default: OUT/factory-docker for v1)")
    docker.add_argument("--without-docker", action="store_true", help="Pack the stock recovery variant")
    p_pack.add_argument("--toolbox-app", type=Path, default=None, help="Optional prebuilt EldenToolbox.app or EldenCenter.app to bundle into userland archive")
    p_pack.add_argument("--center-app", type=Path, default=None, help="Optional prebuilt unified EldenCenter.app to bundle into userland archive (preferred)")

    p_tb = sub.add_parser("inject-toolbox", help="Inject EldenCenter.app (preferred) or EldenToolbox.app into a verified prebuilt dist (boot/kernel untouched)")
    p_tb.add_argument("--base", type=Path, required=True, help="Verified base prebuilt dist directory")
    p_tb.add_argument("--toolbox-app", type=Path, default=None, help="Built & signed EldenToolbox.app or EldenCenter.app directory")
    p_tb.add_argument("--center-app", type=Path, default=None, help="Built & signed unified EldenCenter.app directory (preferred)")
    p_tb.add_argument("--dist", type=Path, required=True, help="Destination dist directory")
    p_tb.add_argument("--config", type=Path, default=DEFAULT_CONFIG)

    p_npu = sub.add_parser("pack-npu", help="Build a paired default-off NPU release on macOS")
    for name, help_text in (
        ("base", "clean verified v1 prebuilt directory"), ("repo", "pinned upstream checkout"),
        ("turnip", "pinned TurnipMetal checkout"), ("hid", "IOHIDFamily checkout"),
        ("vulkan", "matching Mesa include directory"), ("backend", "matching arm64e libadreno.a"),
        ("compiler-backend", "Turnip compiler directory containing flags and arm64e libturnip.a"),
        ("llvm", "pinned LLVM 21.1.8 directory containing llvm/include and arm64e build/"),
        ("dist", "new destination for the signed and verified prebuilt set"),
    ):
        p_npu.add_argument("--" + name, type=Path, required=True, help=help_text)
    p_npu.set_defaults(config=DEFAULT_CONFIG)

    p_ver = sub.add_parser("verify", help="Run full compliance + SHA-256 verification on a prebuilt dist directory")
    p_ver.add_argument("--dist", type=Path, required=True)
    p_ver.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    p_ver.add_argument("--toolkit-dir", type=Path, help="Compare the toolkit tarball, standalone ZIP and factory app")
    p_ver.add_argument("--require-current-drivers", action="store_true",
                       help="Check the v1 boot menu, sleep, display, audio, Bluetooth, Wi-Fi and AirLink objects before release")
    p_ver.add_argument("--for-install", action="store_true",
                       help="Check an existing download for installation, excluding utilities discarded during hydration")

    p_hyd = sub.add_parser("hydrate", help="Verify and extract prebuilt archives into an assembly output directory")
    p_hyd.add_argument("--dist", type=Path, required=True)
    p_hyd.add_argument("--out", type=Path, required=True)
    p_hyd.add_argument("--config", type=Path, default=DEFAULT_CONFIG)

    args = ap.parse_args()
    cfg = tomllib.loads(args.config.read_text())

    try:
        if args.cmd == "pack-npu":
            pack_npu(args, cfg)
            print(f"PASS paired default-off NPU release -> {args.dist}")
            return 0
        if args.cmd == "inject-toolbox":
            man = inject_toolbox_prebuilt(
                base_dist=args.base,
                toolbox_app=args.toolbox_app,
                center_app=args.center_app,
                dist=args.dist,
                cfg=cfg,
            )
            u = man["archives"]["userland"]
            injected_name = "EldenCenter.app" if man.get("center_bundled") else "EldenToolbox.app"
            print(f"PASS ✅ Injected {injected_name} into {u['filename']} ({u['bytes']:,} B, sha256={u['sha256'][:12]}...)")
            return 0
        if args.cmd == "pack":
            docker_dir = args.docker_dir
            version = args.repo / "VERSION"
            if (not args.without_docker and docker_dir is None and args.profile == DEFAULT_PROFILE
                    and cfg.get("gunyah_experiment", {}).get("factory_default") is True
                    and version.is_file() and version.read_text().strip().startswith("1.")):
                docker_dir = args.out / "factory-docker"
            man = pack_prebuilt(
                repo=args.repo,
                out=args.out,
                dist=args.dist,
                cfg=cfg,
                profile_name=args.profile,
                toolbox_app=args.toolbox_app,
                center_app=args.center_app,
                docker_dir=docker_dir,
            )
            total = sum(a["bytes"] for a in man["archives"].values())
            print(f"PASS ✅ Packed compliant elden prebuilt release ({total:,} B total, profile={man['profile']}):")
            for role, meta in man["archives"].items():
                print(f"  - {meta['filename']}: {meta['bytes']:,} B ({meta['members']} members, sha256={meta['sha256'][:12]}...)")
            return 0

        if args.cmd == "verify":
            violations = verify_prebuilt_dist(args.dist, cfg, require_current_drivers=args.require_current_drivers,
                                              toolkit_dir=args.toolkit_dir, for_install=args.for_install)
            if violations:
                print("FAIL ❌ Prebuilt compliance gate failed:", file=sys.stderr)
                for v in violations:
                    print(f"  - {v}", file=sys.stderr)
                return 1
            man = json.loads((args.dist / MANIFEST_NAME).read_text())
            check = "Verified installable" if args.for_install else "Verified compliant"
            print(f"PASS ✅ {check} elden prebuilt dist ({args.dist}, profile={man['profile']})")
            return 0

        man = hydrate_prebuilt(args.dist, args.out, cfg)
        print(f"PASS ✅ Hydrated elden prebuilt dist -> {args.out} (profile={man['profile']})")
        return 0
    except Exception as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
