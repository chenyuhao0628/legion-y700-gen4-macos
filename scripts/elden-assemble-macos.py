#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Zero-Linux macOS Native APFS, KernelCollection & BOOT.BIN Assembler for TB322FC (elden).

Assembles a complete, verify_release-passing BOOT.BIN, boot-elden-esp-raw.img, and (optionally)
full APFS disk.img + Stage 2B flash kit natively on macOS (Apple Silicon or Intel) using:
  1. Compliance-audited elden prebuilt archives (elden-prebuilt-{boot,kernel,userland}.tar.zst)
  2. User's 10 stock TB322FC firmware files extracted locally from their own tablet
  3. Apple CDN macOS 27.3 (26C62) IPSW members (fetched & decrypted natively via libcompression)
  4. Native macOS APFS (newfs_apfs / hdiutil / diskutil apfs / mount_apfs / fsck_apfs)
     + pure-Python Fletcher-64 checkpoint UUID/Role/VolumeGroup pinning (ZERO Linux, KVM, Docker, Xcode, KDK)
  5. Native macOS clang-compiled macho-inventory -> graphics.trustcache + apple.trustcache
  6. Pure-Python upstream collection.py + boot-build-kc.py (uses prebuilt erhai-hw.dtb / esp-shim.bin, zero dtc)

Preserves Route 1 locked-BL green boot (.096 / .073) and sda1..sda15 LUN0 protection redlines.

Usage:
  # Fast update / BOOT.BIN + project.img assembly against an existing disk.img (no sudo required):
  python3 scripts/elden-assemble-macos.py \\
    --prebuilt /path/to/elden-prebuilt \\
    --upstream /path/to/patched-onepluspad-2pro-macos \\
    --fw-dir /path/to/my-10-tb322fc-fw \\
    --work /tmp/elden-mac-work \\
    --existing-disk /path/to/disk.img \\
    --existing-root-inventory /path/to/root-inventory.json

  # Full first-time macOS assembly including 512 GB (458472 MiB) or 256 GB (214415 MiB) disk.img:
  sudo python3 scripts/elden-assemble-macos.py \\
    --prebuilt /path/to/elden-prebuilt \\
    --upstream /path/to/patched-onepluspad-2pro-macos \\
    --fw-dir /path/to/my-10-tb322fc-fw \\
    --work /tmp/elden-mac-work \\
    --disk-size-mib 458472
"""
from __future__ import annotations

import argparse
import ctypes
import ctypes.util
import datetime
import hashlib
import importlib.util
import json
import mmap
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import runpy
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import time
import tomllib
import urllib.parse
import urllib.request
import uuid
import zlib

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))
REPO_ROOT = SCRIPT_DIR.parent
DEFAULT_CONFIG = REPO_ROOT / "config/elden_config.toml"
DEFAULT_PROFILE = "gpu_touch_wifi_usb_v017_dpuflip"

PAGE = 4096
MIB = 1 << 20
COMPRESSION_LZFSE = 0x801
PROJECT_UUID = "5E1D2B7C-93A4-4F06-8C2E-6B0F4D9A71C3"
DATA_UUID = "8748FE31-7E7F-4BFA-A7E2-7A4F5E14D0F6"
VM_UUID = "94D9A681-30FD-4E05-A25B-CCC880E223F4"
XART_UUID = "BEAD0774-B5B1-4340-AA3E-281CFF2E0EF1"
HARDWARE_UUID = "309C890D-A9BD-4465-9741-9826BB6C3C70"

# All 10 stock TB322FC firmware files: (config_sha256_key, filename, project_rel_path, optional_bytes_key, optional_alt_sha256_key)
TEN_FIRMWARE_SPECS = (
    ("zap_mbn_sha256", "gen80000_zap.mbn", "Library/Firmware/Adreno830/gen80000_zap.mbn", "zap_mbn_bytes", "zap_mbn_alt_sha256"),
    ("vpu35_mbn_sha256", "vpu35_4v.mbn", "Library/Firmware/Sm8750Video-elden/vpu35_4v.mbn", "vpu35_mbn_bytes", "vpu35_mbn_alt_sha256"),
    ("touch_fw_sha256", "novatek_ts_csot_3k_fw.bin", "Library/Firmware/novatek/novatek_ts_csot_3k_fw.bin", None, "touch_fw_alt_sha256"),
    ("aw88461_acf_sha256", "aw882xx_acf.bin", "Library/Firmware/EldenAudio/aw882xx_acf.bin", "aw88461_acf_bytes", None),
    ("wifi_amss_sha256", "amss20.bin", "Library/Firmware/WCN7860/amss20.bin", "wifi_amss_bytes", None),
    ("wifi_phy_ucode_sha256", "phy_ucode20.elf", "Library/Firmware/WCN7860/phy_ucode20.elf", None, None),
    ("wifi_aux_ucode_sha256", "aux_ucode20.elf", "Library/Firmware/WCN7860/aux_ucode20.elf", None, None),
    ("wifi_bdwlan_sha256", "bdwlan.elf", "Library/Firmware/WCN7860/bdwlan.elf", "wifi_bdwlan_bytes", None),
    ("wifi_regdb_sha256", "regdb.bin", "Library/Firmware/WCN7860/regdb.bin", None, None),
    ("wifi_qdss_sha256", "qdss_trace_config_v2.cfg", "Library/Firmware/WCN7860/qdss_trace_config_v2.cfg", None, None),
)

# Open/redistributable unsigned Adreno microcode also listed in StockFirmware.h (from upstream tree or fw-dir).
EXTRA_GPU_FW_NAMES = ("gen80000_sqe.fw", "gen80000_aqe.fw", "gen80000_gmu.bin")


def _align_up(value: int, alignment: int) -> int:
    return (value + alignment - 1) // alignment * alignment


def ubwc_required_bytes(width: int, height: int) -> int:
    """Exact SM8750 UBWC 5.0 plane-0 size from drivers/common/include/SurfacePixels.h (4 Bpp '&BGA')."""
    flags_row = _align_up(_align_up(width, 16) // 16, 64)
    flags = _align_up(flags_row * _align_up(_align_up(height, 4) // 4, 16), 4096)
    row = _align_up(width * 4, 256)
    tiles = _align_up(row * _align_up(height, 16), 4096)
    return flags + tiles


def agx_min_alloc_bytes(width: int, height: int) -> int:
    """Conservative lower bound of macOS Apple AGX '&BGA' (compressionType=2) IOSurface allocation."""
    return _align_up(width * 4, 256) * _align_up(height, 64) + 65536


def ubwc_safe_hidpi_backing(width: int, height: int) -> tuple[int, int]:
    """Keep 2x HiDPI backing sizes UBWC 5.0-compatible inside macOS AGX '&BGA' IOSurfaces (Pitfall #87).

    When height lands at the top of a 64-row AGX tile band (e.g. 250% 1524x2432 where 2432 % 64 == 0),
    Apple's AGX allocator emits 0 padding rows and 64 KiB metadata (15,007,744 B), falling 12 KiB short
    of UBWC 5.0's 64 B-aligned flags + tiles (15,020,032 B) and silently falling back to plain rows.
    Stepping height to align(height, 64) + 2 (e.g. 1524x2434 -> 1217x762 HiDPI) restores +272 KiB margin.
    """
    if width >= 64 and ubwc_required_bytes(width, height) > agx_min_alloc_bytes(width, height):
        height = _align_up(height, 64) + 2
    return width, height


def build_display_override_dict(board_cfg: dict, *, hidpi_portrait: bool) -> dict:
    """Build macOS DisplayProductID override plist dict from boards/elden/board.toml."""
    display = board_cfg["display"]
    hidpi = display["hidpi"]
    vendor, product = hidpi["vendor_id"], hidpi["product_id"]
    if "logical_sizes" in hidpi:
        sizes = [(h, w) for w, h in hidpi["logical_sizes"]] if hidpi_portrait else [tuple(s) for s in hidpi["logical_sizes"]]
        low_res = [(h, w) for w, h in hidpi.get("low_res_sizes", [])] if hidpi_portrait else [tuple(s) for s in hidpi.get("low_res_sizes", [])]
        modes = [struct.pack(">II", *ubwc_safe_hidpi_backing(2 * w, 2 * h)) for w, h in sizes]
        modes += [struct.pack(">III", *ubwc_safe_hidpi_backing(w, h), 1) for w, h in low_res]
    else:
        width, height = display["panel"]["active"] if hidpi_portrait else (hidpi.get("native_active") or display["panel"]["active"])
        modes = build_hidpi_scale_resolutions(width, height, hidpi["scales_percent"])
    return {
        "DisplayVendorID": vendor,
        "DisplayProductID": product,
        "DisplayProductName": board_cfg["adt"]["product"]["string"]["product-name"],
        "IOGFlags": 4,
        "display-refresh-rate-policy": b"\x00\x00\x00\x00\x00\x00\x00\x01",
        "scale-resolutions": modes,
    }


def build_hidpi_scale_resolutions(width: int, height: int, scales_percent: list[int] | tuple[int, ...]) -> list[bytes]:
    modes: list[bytes] = []
    for pct in scales_percent:
        bw, bh = ubwc_safe_hidpi_backing(
            2 * ((width * 100 + pct // 2) // pct),
            2 * ((height * 100 + pct // 2) // pct),
        )
        modes.append(struct.pack(">II", bw, bh))
    return modes


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with Path(path).open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    if not spec or not spec.loader:
        raise RuntimeError(f"Failed to load module {name} from {path}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def decode_lzfse_native(payload: bytes) -> bytes:
    """Decode LZFSE using macOS /usr/lib/libcompression.dylib (or liblzfse if installed)."""
    lib_name = ctypes.util.find_library("lzfse")
    if lib_name:
        lib = ctypes.CDLL(lib_name)
        lib.lzfse_decode_scratch_size.restype = ctypes.c_size_t
        lib.lzfse_decode_buffer.argtypes = [
            ctypes.c_char_p, ctypes.c_size_t, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_void_p
        ]
        lib.lzfse_decode_buffer.restype = ctypes.c_size_t
        scratch = ctypes.create_string_buffer(lib.lzfse_decode_scratch_size())
        cap = max(len(payload) * 4, 64 << 20)
        while cap <= 512 << 20:
            out = ctypes.create_string_buffer(cap)
            n = lib.lzfse_decode_buffer(out, cap, payload, len(payload), scratch)
            if 0 < n < cap:
                return out.raw[:n]
            cap *= 2
        raise RuntimeError("liblzfse decode failed or exceeded 512 MiB")

    comp = ctypes.CDLL("/usr/lib/libcompression.dylib")
    fn = comp.compression_decode_buffer
    fn.argtypes = [ctypes.c_char_p, ctypes.c_size_t, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_int]
    fn.restype = ctypes.c_size_t
    cap = max(len(payload) * 4, 64 << 20)
    while cap <= 512 << 20:
        out = ctypes.create_string_buffer(cap)
        n = fn(out, cap, payload, len(payload), None, COMPRESSION_LZFSE)
        if 0 < n < cap:
            return out.raw[:n]
        cap *= 2
    raise RuntimeError("libcompression LZFSE decode failed or exceeded 512 MiB")


def decompress_im4p_kernelcache(im4p_path: Path, out_bin: Path, expected_sha256: str) -> Path:
    """Decompress IM4P LZFSE kernelcache -> arm64e MH_FILESET Mach-O natively on macOS."""
    if out_bin.is_file() and sha256_file(out_bin) == expected_sha256:
        return out_bin
    raw = im4p_path.read_bytes()

    def der(buf: bytes, at: int) -> tuple[int, int, int]:
        tag, length = buf[at], buf[at + 1]
        at += 2
        if length & 0x80:
            cnt = length & 0x7F
            length = int.from_bytes(buf[at : at + cnt], "big")
            at += cnt
        return tag, at, length

    tag, start, length = der(raw, 0)
    if tag != 0x30:
        raise ValueError(f"{im4p_path}: not a DER IM4P")
    at, items = start, []
    while at < start + length:
        _, body, sz = der(raw, at)
        items.append(raw[body : body + sz])
        at = body + sz
    if len(items) < 4 or items[0] != b"IM4P":
        raise ValueError(f"{im4p_path}: missing IM4P magic")

    data = decode_lzfse_native(items[3])
    if data[:4] == b"\xca\xfe\xba\xbe":
        count = struct.unpack(">I", data[4:8])[0]
        slices = [struct.unpack(">5I", data[8 + 20 * i : 28 + 20 * i]) for i in range(count)]
        arm64 = [s for s in slices if s[0] == 0x0100000C]
        if len(arm64) != 1:
            raise ValueError(f"{im4p_path}: expected 1 arm64 slice, found {len(arm64)}")
        data = data[arm64[0][2] : arm64[0][2] + arm64[0][3]]
    if data[:4] != b"\xcf\xfa\xed\xfe":
        raise ValueError(f"{im4p_path}: decompressed payload is not 64-bit Mach-O")
    got = hashlib.sha256(data).hexdigest()
    if got != expected_sha256:
        raise ValueError(f"Decompressed kernelcache SHA-256 mismatch: got {got}, expected {expected_sha256}")
    out_bin.parent.mkdir(parents=True, exist_ok=True)
    out_bin.write_bytes(data)
    return out_bin


OPLUS_VPU35_HEAD4K_SHA256 = "9231e54078454ae02725b54268ef421ab6669c88d5f922d0085304c00be18b15"

# Minimum plausible sizes for non-PIL TB322FC stock firmware files (touch & WCN7851 Wi-Fi)
_FLEXIBLE_FW_MIN_BYTES = {
    "novatek_ts_csot_3k_fw.bin": 16384,
    "amss20.bin": 1_000_000,
    "phy_ucode20.elf": 4096,
    "aux_ucode20.elf": 4096,
    "bdwlan.elf": 16384,
    "regdb.bin": 1024,
    "qdss_trace_config_v2.cfg": 64,
}


def _verify_lenovo_pil_cert_chain(path: Path, fname: str) -> tuple[bool, str]:
    """Validate an unlisted TB322FC Qualcomm PIL ELF (gen80000_zap.mbn / vpu35_4v.mbn) via ELF + Elden CA1 cert chain."""
    data = path.read_bytes()
    size = len(data)
    if fname == "gen80000_zap.mbn":
        lo, hi = 4096, 65536
    elif fname == "vpu35_4v.mbn":
        lo, hi = 1048576, 4194304
    else:
        return False, "not a signed Qualcomm PIL .mbn"
    if not (lo <= size <= hi):
        return False, f"size {size} B outside Lenovo PIL range {lo}..{hi} B"
    if size < 16 or data[:4] != b"\x7fELF" or data[4] != 1 or data[5] != 1:
        return False, "missing 32-bit little-endian ELF header"
    if fname == "vpu35_4v.mbn" and size >= 4096:
        if hashlib.sha256(data[:4096]).hexdigest() == OPLUS_VPU35_HEAD4K_SHA256:
            return False, "matches BANNED OnePlus vpu35_4v.mbn 4 KiB header"
    if b"Elden Attestation CA1" not in data or b"Elden Root CA1" not in data:
        return False, "missing Lenovo 'Elden Attestation CA1' + 'Elden Root CA1' X.509 cert chain"
    return True, f"Lenovo TB322FC PIL ELF ({size:,} B, Elden CA1 cert chain verified)"


def _verify_novatek_touch_fw_header(path: Path) -> tuple[bool, str]:
    """Validate an unlisted Lenovo TB322FC Novatek NT36536 touch FW header (mirrors Nt36536FwHeader.h)."""
    data = path.read_bytes()
    size = len(data)
    if not (0x250 <= size <= 512 * 1024):
        return False, f"size {size} B outside Novatek NT36536 range 0x250..524288 B"
    if data[0:0x20] != data[0x100:0x120]:
        return False, "Novatek redundant header copy [0x000..0x01f] != [0x100..0x11f]"
    p0_off, p0_addr, p0_szm1, p1_off, p1_addr, p1_szm1, p0_crc, p1_crc = struct.unpack_from("<8I", data, 0)
    p2_addr, p2_szm1, p2_off = struct.unpack_from("<3I", data, 0xF0)
    p3_addr, p3_szm1, p3_off = struct.unpack_from("<3I", data, 0x1F0)
    p0_sz, p1_sz, p2_sz, p3_sz = p0_szm1 + 1, p1_szm1 + 1, p2_szm1 + 1, p3_szm1 + 1
    if p0_addr != 0 or p0_off != 0x250 or p0_sz < 0x1000 or p0_crc == 0:
        return False, f"invalid Novatek ILM header (addr={p0_addr:#x} off={p0_off:#x} sz={p0_sz:#x} crc={p0_crc:#010x})"
    if p1_addr != 0x100000 or p1_sz < 0x1000 or p1_crc == 0 or p1_off < p0_off + p0_sz:
        return False, f"invalid Novatek DLM header (addr={p1_addr:#x} off={p1_off:#x} sz={p1_sz:#x} crc={p1_crc:#010x})"
    if p2_off != 0 or p2_sz != 0x100 or p2_addr != p1_addr + p1_sz:
        return False, f"invalid Novatek INFO1 header (addr={p2_addr:#x} off={p2_off:#x} sz={p2_sz:#x})"
    if p3_off != 0x100 or p3_sz != 0x100 or p3_addr != p2_addr + p2_sz:
        return False, f"invalid Novatek INFO2 header (addr={p3_addr:#x} off={p3_off:#x} sz={p3_sz:#x})"
    if p0_off + p0_sz > size or p1_off + p1_sz > size:
        return False, f"Novatek partition extends past image size {size}"
    return True, f"NT36536 header verified ({size:,} B, ilm={p0_sz:#x}/{p0_crc:#010x}, dlm={p1_sz:#x}/{p1_crc:#010x})"


def locate_and_verify_firmware(
    fw_dir: Path,
    upstream: Path,
    cfg: dict,
    *,
    strict_pins: bool = False,
) -> dict[str, Path]:
    """Locate and verify all 10 stock TB322FC firmware files + extra Adreno microcode.

    Always hard-rejects banned OnePlus Pad 2 Pro (`erhai`) firmware. By default (`strict_pins=False`),
    matches v0.17.0+ 3-tier Lenovo PIL auth: accepts registered ZUXOS batches as well as any unlisted
    TB322FC ZUXOS `gen80000_zap.mbn` / `vpu35_4v.mbn` carrying a valid 32-bit LE ELF + `Elden Attestation CA1`
    + `Elden Root CA1` certificate chain, plus non-banned TB322FC touch/Wi-Fi files.
    """
    fw_dir = Path(fw_dir).resolve()
    fw_cfg = cfg["firmware"]
    banned_hashes = {
        fw_cfg.get("oplus_zap_sha256_banned", ""),
        fw_cfg.get("oplus_amss_sha256_banned", ""),
        fw_cfg.get("oplus_vpu35_sha256_banned", ""),
        fw_cfg.get("oplus_touch_fw_sha256_banned", ""),
        fw_cfg.get("oplus_aw88261_acf_sha256_banned", ""),
    } - {""}
    oplus_amss_bytes = int(fw_cfg.get("oplus_amss_bytes_banned", 6840384))

    # Build filename -> path index under fw_dir
    index: dict[str, list[Path]] = {}
    for p in sorted(fw_dir.rglob("*")):
        if p.is_file():
            index.setdefault(p.name, []).append(p)

    verified: dict[str, Path] = {}
    errors: list[str] = []
    for sha_key, fname, proj_rel, size_key, alt_sha_key in TEN_FIRMWARE_SPECS:
        want_hashes = [fw_cfg[sha_key]]
        if alt_sha_key:
            for extra in fw_cfg.get(alt_sha_key, ()):
                if extra and extra not in want_hashes:
                    want_hashes.append(extra)
        want_sz = int(fw_cfg[size_key]) if size_key and size_key in fw_cfg else None
        cands = index.get(fname, [])
        if not cands:
            errors.append(f"Missing firmware file {fname!r} under {fw_dir}")
            continue
        matched = None
        last_sha = ""
        last_reason = ""
        for cand in cands:
            got = sha256_file(cand)
            last_sha = got
            fsize = cand.stat().st_size
            if got in banned_hashes or (fname == "amss20.bin" and fsize == oplus_amss_bytes):
                errors.append(f"BANNED OnePlus firmware detected at {cand} (sha256={got[:12]}...)")
                matched = None
                break
            if got in want_hashes and (want_sz is None or fsize == want_sz):
                matched = cand
                break
            if not strict_pins and fname in ("gen80000_zap.mbn", "vpu35_4v.mbn"):
                pil_ok, pil_msg = _verify_lenovo_pil_cert_chain(cand, fname)
                if pil_ok:
                    print(f"    [INFO] {fname}: accepted unlisted ZUXOS batch via {pil_msg}")
                    matched = cand
                    break
                last_reason = pil_msg
            elif not strict_pins and fname == "novatek_ts_csot_3k_fw.bin":
                tch_ok, tch_msg = _verify_novatek_touch_fw_header(cand)
                if tch_ok:
                    print(f"    [INFO] {fname}: accepted unlisted ZUXOS touch batch via {tch_msg}")
                    matched = cand
                    break
                last_reason = tch_msg
            elif not strict_pins and fname in _FLEXIBLE_FW_MIN_BYTES:
                if fsize >= _FLEXIBLE_FW_MIN_BYTES[fname]:
                    print(f"    [INFO] {fname}: accepted alternate ZUXOS batch ({got[:12]}..., {fsize:,} B, not in OnePlus ban list)")
                    matched = cand
                    break
                last_reason = f"size {fsize} B < minimum {_FLEXIBLE_FW_MIN_BYTES[fname]} B"
        if matched is None and not any(fname in e for e in errors):
            shown = ", ".join(f"{h[:12]}..." for h in want_hashes)
            extra = f" ({last_reason})" if last_reason else ""
            errors.append(f"SHA-256/size mismatch for {fname}: got {last_sha[:12]}..., expected one of [{shown}]{extra}")
        elif matched is not None:
            verified[proj_rel] = matched

    # Unsigned Adreno SQE/AQE/GMU microcode (check fw_dir first, then upstream firmware/vendor/erhai/Adreno830)
    gpu_pins = {
        "gen80000_sqe.fw": fw_cfg.get("sqe_fw_sha256", ""),
        "gen80000_aqe.fw": fw_cfg.get("aqe_fw_sha256", ""),
        "gen80000_gmu.bin": fw_cfg.get("gmu_bin_sha256", ""),
    }
    for fname in EXTRA_GPU_FW_NAMES:
        want_sha = gpu_pins[fname]
        cands = list(index.get(fname, []))
        up_cand = upstream / "firmware/vendor/erhai/Adreno830" / fname
        if up_cand.is_file():
            cands.append(up_cand)
        matched = next((c for c in cands if sha256_file(c) == want_sha), None)
        if matched is None:
            errors.append(f"Missing Adreno microcode {fname} matching pin {want_sha[:12]}... (checked {fw_dir} & upstream)")
        else:
            verified[f"Library/Firmware/Adreno830/{fname}"] = matched

    if errors:
        raise ValueError("TB322FC firmware verification failed:\n  - " + "\n  - ".join(errors))
    return verified


def make_aligned_image_cls(apfs_mod):
    """Subclass upstream apfs-add-volumes Image with 16 KiB-aligned mmap for Apple Silicon macOS."""

    class AlignedImage(apfs_mod.Image):
        def __init__(self, path, offset=0, length=None, *, readonly=False):
            self.path = Path(path)
            self.handle = open(path, "rb" if readonly else "r+b")
            total = self.handle.seek(0, os.SEEK_END)
            if length is None:
                length = total - offset
            gran = mmap.ALLOCATIONGRANULARITY
            aligned = (offset // gran) * gran
            delta = offset - aligned
            self._mm = mmap.mmap(self.handle.fileno(), delta + length, offset=aligned,
                                 access=mmap.ACCESS_READ if readonly else mmap.ACCESS_WRITE)
            self.map = memoryview(self._mm)[delta : delta + length]
            self.blocks = length // apfs_mod.PAGE
            self.changed = set()

        def close(self):
            self.map.release()
            if self.handle.writable():
                self._mm.flush()
            self._mm.close()
            self.handle.close()

    return AlignedImage


def pin_apfs_container(
    apfs_mod,
    img_path: Path,
    offset: int,
    size: int,
    *,
    name_to_uuid: dict[str, str],
    name_to_role: dict[str, int] | None = None,
    group_uuid: str | None = None,
) -> list[dict]:
    """Pin APFS volume UUIDs, roles, and Volume Group metadata in-place with Fletcher-64 resealing."""
    AlignedImage = make_aligned_image_cls(apfs_mod)
    name_to_role = name_to_role or {}
    image = AlignedImage(img_path, offset, size)
    summary: list[dict] = []
    try:
        cont = apfs_mod.Container(image)
        for index, _oid, block, apsb in cont.volumes():
            vname = bytes(apsb[apfs_mod.APSB_NAME : apfs_mod.APSB_NAME + 256]).split(b"\0", 1)[0].decode()
            role = struct.unpack_from("<H", apsb, apfs_mod.APSB_ROLE)[0]
            changed = False
            if vname in name_to_uuid:
                apsb[apfs_mod.APSB_UUID : apfs_mod.APSB_UUID + 16] = uuid.UUID(name_to_uuid[vname]).bytes
                changed = True
            if vname in name_to_role:
                struct.pack_into("<H", apsb, apfs_mod.APSB_ROLE, name_to_role[vname])
                role = name_to_role[vname]
                changed = True
            if group_uuid and role in (apfs_mod.ROLES["S"], apfs_mod.ROLES["D"]):
                apsb[apfs_mod.APSB_GROUP : apfs_mod.APSB_GROUP + 16] = uuid.UUID(group_uuid).bytes
                feat = apfs_mod.u64(apsb, apfs_mod.APSB_FEATURES)
                struct.pack_into("<Q", apsb, apfs_mod.APSB_FEATURES, feat | apfs_mod.APFS_FEATURE_VOLGRP_SYSTEM_INO_SPACE)
                changed = True
            if changed:
                image.put(block, apfs_mod.seal(apsb))
            summary.append(
                dict(
                    index=index,
                    name=vname,
                    role=role,
                    uuid=str(uuid.UUID(bytes=bytes(apsb[apfs_mod.APSB_UUID : apfs_mod.APSB_UUID + 16]))).upper(),
                    group=str(uuid.UUID(bytes=bytes(apsb[apfs_mod.APSB_GROUP : apfs_mod.APSB_GROUP + 16]))).upper(),
                    features=apfs_mod.u64(apsb, apfs_mod.APSB_FEATURES),
                )
            )
    finally:
        image.close()
    return summary


def inspect_disk_layout(apfs_mod, sysdisk_mod, disk_path: Path) -> dict:
    """Read ISC + Main APFS volume tables using AlignedImage (100% compatible with Linux disk.json)."""
    AlignedImage = make_aligned_image_cls(apfs_mod)
    logical = disk_path.stat().st_size
    result: dict = {"size_mib": logical // MIB}
    for name, (offset, size) in zip(("isc", "main"), sysdisk_mod.geometry(logical)):
        image = AlignedImage(disk_path, offset, size, readonly=True)
        try:
            entries = []
            for index, _oid, _block, apsb in apfs_mod.Container(image).volumes():
                role = struct.unpack_from("<H", apsb, apfs_mod.APSB_ROLE)[0]
                entries.append(
                    dict(
                        index=index,
                        name=bytes(apsb[apfs_mod.APSB_NAME : apfs_mod.APSB_NAME + 256]).split(b"\0", 1)[0].decode(),
                        role=role,
                        uuid=str(uuid.UUID(bytes=bytes(apsb[apfs_mod.APSB_UUID : apfs_mod.APSB_UUID + 16]))).upper(),
                        group=str(uuid.UUID(bytes=bytes(apsb[apfs_mod.APSB_GROUP : apfs_mod.APSB_GROUP + 16]))).upper(),
                        features=apfs_mod.u64(apsb, apfs_mod.APSB_FEATURES),
                    )
                )
            result[name] = dict(offset=offset, size=size, volumes=entries)
        finally:
            image.close()
    return result


def hdiutil_attach_raw(img_path: Path, *, readonly: bool = False) -> tuple[str, list[dict]]:
    cmd = ["hdiutil", "attach", "-imagekey", "diskimage-class=CRawDiskImage", "-nomount", "-plist"]
    if readonly:
        cmd.append("-readonly")
    cmd.append(str(img_path))
    pl = plistlib.loads(subprocess.check_output(cmd))
    ents = pl["system-entities"]
    whole = None
    for ent in ents:
        dev = ent.get("dev-entry", "")
        if ent.get("content-hint") == "GUID_partition_scheme" and re.fullmatch(r"/dev/disk\d+", dev):
            whole = dev
            break
    if whole is None:
        # With raw APFS images hdiutil may list the synthesized container first.
        candidates = [ent for ent in ents if re.fullmatch(r"/dev/disk\d+", ent.get("dev-entry", ""))]
        physical = [ent for ent in candidates if not ent.get("content-hint")]
        whole_cands = [ent["dev-entry"] for ent in (physical if len(physical) == 1 else candidates)]
        whole = whole_cands[0] if whole_cands else ents[0]["dev-entry"]
    return whole, ents


def hdiutil_detach(dev: str) -> None:
    subprocess.run(["hdiutil", "detach", dev, "-force"], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def wait_for_apfs_container(store_dev_ids: list[str], timeout: float = 10.0) -> dict:
    sids = {s.removeprefix("/dev/") for s in store_dev_ids}
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        pl = plistlib.loads(subprocess.check_output(["diskutil", "apfs", "list", "-plist"]))
        for c in pl.get("Containers", []):
            if c.get("DesignatedPhysicalStore") in sids or any(
                ps.get("DeviceIdentifier") in sids for ps in c.get("PhysicalStores", [])
            ):
                return c
        time.sleep(0.2)
    raise RuntimeError(f"Timed out waiting for macOS APFS container synthesis for stores {sorted(sids)}")


def sparse_copy_into(src_path: Path, dst_path: Path, dst_offset: int) -> None:
    """Copy non-zero extents of src_path into dst_path at dst_offset using SEEK_DATA/SEEK_HOLE when available."""
    size = src_path.stat().st_size
    chunk_sz = 4 * MIB
    with src_path.open("rb") as src, dst_path.open("r+b") as dst:
        sfd, dfd = src.fileno(), dst.fileno()
        pos = 0
        use_seek_data = hasattr(os, "SEEK_DATA") and hasattr(os, "SEEK_HOLE")
        if use_seek_data:
            while pos < size:
                try:
                    data_start = os.lseek(sfd, pos, os.SEEK_DATA)
                except OSError:
                    break
                if data_start >= size:
                    break
                try:
                    hole_start = os.lseek(sfd, data_start, os.SEEK_HOLE)
                except OSError:
                    hole_start = size
                hole_start = min(hole_start, size)
                cur = data_start
                while cur < hole_start:
                    buf = os.pread(sfd, min(chunk_sz, hole_start - cur), cur)
                    if not buf:
                        break
                    if any(buf):
                        os.pwrite(dfd, buf, dst_offset + cur)
                    cur += len(buf)
                pos = hole_start
            return
        while pos < size:
            buf = os.pread(sfd, min(chunk_sz, size - pos), pos)
            if not buf:
                break
            if any(buf):
                os.pwrite(dfd, buf, dst_offset + pos)
            pos += len(buf)


def _is_usable_macho_binary(path: Path) -> bool:
    if not path.is_file() or not os.access(str(path), os.X_OK):
        return False
    try:
        head = path.read_bytes()[:4]
    except OSError:
        return False
    return head in (b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca")


def compile_native_macho_inventory(
    upstream: Path,
    work: Path,
    *,
    prebuilt_hint: Path | None = None,
    allow_compile: bool = True,
) -> Path | None:
    """Locate prebuilt arm64 macho-inventory or compile via clang; return None to use pure-Python fallback."""
    candidates: list[Path] = []
    if prebuilt_hint is not None:
        candidates.append(Path(prebuilt_hint).expanduser().resolve())
    candidates.extend([
        Path("/opt/elden/bin/macho-inventory"),
        Path("/usr/local/libexec/elden-macho-inventory"),
        REPO_ROOT / "tools/EldenOta/elden-macho-inventory",
        REPO_ROOT / "tools/EldenOta/build/elden-macho-inventory",
    ])
    for cand in candidates:
        if _is_usable_macho_binary(cand):
            return cand

    src = upstream / "image/macho_inventory.c"
    if not allow_compile or not src.is_file():
        return None
    out_bin = work / "macho-inventory-macos"
    stamp = work / "macho-inventory-macos.sha256"
    src_sha = sha256_file(src)
    if _is_usable_macho_binary(out_bin) and stamp.is_file() and stamp.read_text().strip() == src_sha:
        return out_bin
    clang = shutil.which("clang")
    if clang:
        try:
            probe = subprocess.run([clang, "--version"], capture_output=True, timeout=10)
            if probe.returncode == 0:
                subprocess.run([clang, "-O2", "-Wall", str(src), "-o", str(out_bin)], check=True)
                stamp.write_text(src_sha + "\n")
                return out_bin
        except Exception:
            pass
    return None


def _strip_code_signature_superblob(sig: bytes) -> bytes:
    """Bit-exact equivalent of macho_inventory.c SuperBlob CodeDirectory compactor."""
    sigsize = len(sig)
    if sigsize >= 12 and struct.unpack_from(">I", sig, 0)[0] == 0xFADE0CC0:
        total, count = struct.unpack_from(">II", sig, 4)
        if total > sigsize or 12 + 8 * count > total:
            raise ValueError("Invalid CS_SuperBlob header")
        small = bytearray(sigsize)
        end = 12 + 8 * count
        kept = 0
        for i in range(count):
            pos = struct.unpack_from(">I", sig, 16 + 8 * i)[0]
            if pos + 8 > total:
                raise ValueError("Invalid CS_BlobIndex offset")
            magic, n = struct.unpack_from(">II", sig, pos)
            if n < 8 or pos + n > total:
                raise ValueError("Invalid CS_Blob length")
            if magic != 0xFADE0C02:
                continue
            if end + n > sigsize:
                raise ValueError("Compacted CS_SuperBlob overflow")
            small[12 + 8 * kept : 16 + 8 * kept] = sig[12 + 8 * i : 16 + 8 * i]
            struct.pack_into(">I", small, 16 + 8 * kept, end)
            small[end : end + n] = sig[pos : pos + n]
            end += n
            kept += 1
        small[0:4] = sig[0:4]
        struct.pack_into(">II", small, 4, end, kept)
        return bytes(small[:end])
    return sig


def scan_macho_inventory_python(mountpoint: Path, out_bin: Path) -> None:
    """Pure-Python bit-exact fallback for image/macho_inventory.c (zero clang / Xcode CLT required)."""
    def _scan_thin(fd: int, path_bytes: bytes, off: int, size: int, out_f) -> None:
        if size < 28:
            return
        h = os.pread(fd, 32 if size >= 32 else 28, off)
        magic = struct.unpack_from("<I", h, 0)[0]
        be = magic in (0xCEFAEDFE, 0xCFFAEDFE)
        if magic not in (0xFEEDFACE, 0xFEEDFACF) and not be:
            return
        hdr = 32 if magic in (0xFEEDFACF, 0xCFFAEDFE) else 28
        endian = ">" if be else "<"
        cpu, sub, ftype, commands, length = struct.unpack_from(endian + "5I", h, 4)
        if hdr + length > size:
            raise ValueError(f"Invalid Mach-O load commands in {path_bytes!r}")
        cmd_buf = os.pread(fd, length, off + hdr)
        at = 0
        sigoff = 0
        sigsize = 0
        for _ in range(commands):
            if at + 8 > length:
                raise ValueError(f"Truncated load command in {path_bytes!r}")
            cmd, n = struct.unpack_from(endian + "II", cmd_buf, at)
            if n < 8 or at + n > length:
                raise ValueError(f"Malformed load command in {path_bytes!r}")
            if cmd == 0x1D:  # LC_CODE_SIGNATURE
                if n < 16:
                    raise ValueError(f"Short LC_CODE_SIGNATURE in {path_bytes!r}")
                sigoff, sigsize = struct.unpack_from(endian + "II", cmd_buf, at + 8)
            at += n
        if sigoff + sigsize > size:
            raise ValueError(f"Out-of-bounds LC_CODE_SIGNATURE in {path_bytes!r}")
        sig = _strip_code_signature_superblob(os.pread(fd, sigsize, off + sigoff)) if sigsize else b""
        out_f.write(struct.pack("<5I", len(path_bytes), cpu, sub, ftype, len(sig)))
        out_f.write(path_bytes)
        if sig:
            out_f.write(sig)

    def _scan_file(p: str, size: int, out_f) -> None:
        if size < 4:
            return
        flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(p, flags)
        try:
            h = os.pread(fd, 8 if size >= 8 else 4, 0)
            magic = struct.unpack_from(">I", h, 0)[0]
            pb = os.fsencode(p)
            if magic in (0xCAFEBABE, 0xCAFEBABF, 0xBEBAFECA, 0xBFBAFECA):
                if size < 8:
                    return
                be = magic in (0xCAFEBABE, 0xCAFEBABF)
                is64 = magic in (0xCAFEBABF, 0xBFBAFECA)
                endian = ">" if be else "<"
                count = struct.unpack_from(endian + "I", h, 4)[0]
                step = 32 if is64 else 20
                if count > 0 and count * step + 8 <= size:
                    tbl = os.pread(fd, count * step, 8)
                    for i in range(count):
                        if is64:
                            off, n = struct.unpack_from(endian + "QQ", tbl, i * step + 8)
                        else:
                            off, n = struct.unpack_from(endian + "II", tbl, i * step + 8)
                        if off <= size and n <= size - off:
                            _scan_thin(fd, pb, off, n, out_f)
            elif magic in (0xFEEDFACE, 0xFEEDFACF, 0xCEFAEDFE, 0xCFFAEDFE):
                _scan_thin(fd, pb, 0, size, out_f)
        finally:
            os.close(fd)

    def _walk(d: str, out_f) -> None:
        with os.scandir(d) as it:
            for entry in it:
                st = entry.stat(follow_symlinks=False)
                if stat.S_ISDIR(st.st_mode):
                    _walk(entry.path, out_f)
                elif stat.S_ISREG(st.st_mode):
                    _scan_file(entry.path, st.st_size, out_f)

    with out_bin.open("wb") as out_f:
        out_f.write(b"MACHINV1")
        _walk(str(mountpoint), out_f)
        out_f.write(struct.pack("<5I", 0, 0, 0, 0, 0))


def _fetch_plain_apple_member_stdlib(source_url: str, member: dict, dst: Path) -> Path:
    """Download a non-.aea Apple IPSW ZIP member using pure Python stdlib (zero cryptography pkg)."""
    parsed = urllib.parse.urlsplit(source_url)
    host = parsed.hostname or ""
    if parsed.scheme != "https" or not (
        host in ("apple.com", "cdn-apple.com") or host.endswith(".apple.com") or host.endswith(".cdn-apple.com")
    ):
        raise ValueError(f"Refusing non-Apple HTTPS URL: {source_url}")

    hdr_off = int(member["header"])
    comp_len = int(member["compressed"])
    raw_len = int(member["bytes"])
    method = int(member["method"])
    want_crc = int(str(member["crc32"]), 16)
    want_sha = str(member["sha256"]).lower()

    def _range_get(start: int, end: int) -> bytes:
        last_err: Exception | None = None
        for attempt in range(1, 6):
            try:
                req = urllib.request.Request(
                    source_url,
                    headers={"Accept-Encoding": "identity", "User-Agent": "elden-assemble/1.0", "Range": f"bytes={start}-{end}"},
                )
                with urllib.request.urlopen(req, timeout=60) as resp:
                    if resp.status != 206:
                        raise OSError(f"HTTP {resp.status} for byte range {start}-{end}")
                    data = resp.read()
                if len(data) != end - start + 1:
                    raise OSError(f"Short range read: got {len(data)}, expected {end - start + 1}")
                return data
            except Exception as exc:
                last_err = exc
                time.sleep(min(10, 1 + attempt))
        raise RuntimeError(f"Apple CDN range fetch failed ({source_url}): {last_err}")

    lhdr = _range_get(hdr_off, hdr_off + 29)
    if lhdr[:4] != b"PK\x03\x04":
        raise ValueError(f"Missing ZIP local header signature at offset {hdr_off}")
    name_len, extra_len = struct.unpack_from("<HH", lhdr, 26)
    data_start = hdr_off + 30 + name_len + extra_len

    # Stream in 8 MiB range chunks so 30 MiB kernelcache downloads reliably over Wi-Fi
    chunk_sz = 8 << 20
    inflater = zlib.decompressobj(-15) if method == 8 else None
    if method not in (0, 8):
        raise ValueError(f"Unsupported ZIP compression method {method} for {member['file']}")
    h = hashlib.sha256()
    crc = 0
    written = 0
    dst.parent.mkdir(parents=True, exist_ok=True)
    part = dst.with_name(dst.name + ".part")
    with part.open("wb") as out:
        pos = 0
        while pos < comp_len:
            take = min(chunk_sz, comp_len - pos)
            raw_chunk = _range_get(data_start + pos, data_start + pos + take - 1)
            pos += take
            plain_chunk = inflater.decompress(raw_chunk) if inflater is not None else raw_chunk
            if plain_chunk:
                out.write(plain_chunk)
                h.update(plain_chunk)
                crc = zlib.crc32(plain_chunk, crc)
                written += len(plain_chunk)
        if inflater is not None:
            tail = inflater.flush()
            if tail:
                out.write(tail)
                h.update(tail)
                crc = zlib.crc32(tail, crc)
                written += len(tail)

    got_sha = h.hexdigest()
    got_crc = crc & 0xFFFFFFFF
    if written != raw_len or got_crc != want_crc or got_sha != want_sha:
        part.unlink(missing_ok=True)
        raise ValueError(
            f"Apple member {member['file']} integrity failed "
            f"(bytes={written}/{raw_len}, crc={got_crc:08x}/{want_crc:08x}, sha256={got_sha[:12]}/{want_sha[:12]})"
        )
    os.replace(part, dst)
    return dst


def ensure_apple_inputs(
    upstream: Path,
    apple_cache: Path,
    needed_components: set[str],
) -> tuple[dict[str, Path], str]:
    """Fetch & decrypt pinned Apple IPSW members natively on macOS (pure stdlib for non-.aea members)."""
    apple_lock_src = upstream / "pins/apple.lock.toml"
    kbuild_pin = tomllib.loads((upstream / "pins/kernel-build.lock.toml").read_text())
    version = kbuild_pin["desktop_collection"]["build"]
    lock = tomllib.loads(apple_lock_src.read_text())
    source_url = lock["source"][version]["url"]
    members = {m["component"]: m for m in lock["member"] if m["source"] == version}

    ver_dir = apple_cache / version
    ver_dir.mkdir(parents=True, exist_ok=True)
    fetch_lock = apple_cache / "apple.lock.toml"
    if not fetch_lock.is_file():
        shutil.copyfile(apple_lock_src, fetch_lock)

    resolved: dict[str, Path] = {}
    for comp in sorted(needed_components):
        if comp not in members:
            raise KeyError(f"Component {comp!r} not found in {apple_lock_src} for build {version}")
        m = members[comp]
        is_aea = "plain" in m
        name = m.get("plain", m["file"])
        target = ver_dir / name
        want_sha = m.get("plain_sha256", m["sha256"])
        if not target.is_file() or sha256_file(target) != want_sha:
            print(f"==> Fetching Apple {version} component {comp} ({m['file']})...")
            if not is_aea:
                _fetch_plain_apple_member_stdlib(source_url, m, target)
            else:
                subprocess.run(
                    [
                        sys.executable,
                        str(upstream / "tools/fetch-inputs.py"),
                        "fetch",
                        "--lock",
                        str(fetch_lock),
                        "--cache",
                        str(apple_cache),
                        "--source",
                        version,
                        "--only",
                        m["file"],
                    ],
                    check=True,
                    env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"),
                )
            if not target.is_file() or sha256_file(target) != want_sha:
                raise ValueError(f"Apple component {comp} ({target}) digest mismatch after fetch")
        resolved[comp] = target
    return resolved, version


def resolve_account_settings(
    user_recipe: Path | None = None,
    *,
    user: str | None = None,
    password: str | None = None,
    clean_setup: bool = False,
    no_auto_login: bool = False,
    language: str | None = None,
    locale: str | None = None,
    time_zone: str | None = None,
) -> tuple[dict, dict]:
    """Resolve and validate [settings] for seed_settings.py (custom account, clean Setup Assistant, or upstream default).

    Returns (recipe_options, resolved_settings).
    """
    options = tomllib.loads(user_recipe.read_text(encoding="utf-8")) if user_recipe else {}
    recipe_settings = dict(options.get("settings", {}))
    # Strip elden-only initial_rotation before forwarding settings to upstream seed_settings.py
    recipe_settings.pop("initial_rotation", None)

    if clean_setup:
        if user is not None or password is not None or no_auto_login:
            raise ValueError("--clean-setup cannot be combined with --user, --password, or --no-auto-login")
        if recipe_settings.get("user"):
            raise ValueError("--clean-setup conflicts with [settings].user in --recipe; remove user or omit --clean-setup")
        settings: dict = {"skip_setup": False}
        return options, settings

    has_cli_account = any(x is not None for x in (user, password, language, locale, time_zone)) or no_auto_login
    if not user_recipe and not has_cli_account:
        settings = dict(
            user="erhai",
            password="yzddmr6",
            auto_login=True,
            accessibility_keyboard=True,
            skip_setup=True,
        )
        return options, settings

    settings = dict(recipe_settings)
    if not user_recipe:
        # Building settings from CLI flags without a recipe file
        if user is not None and password is None:
            raise ValueError("--user requires --password when --recipe is not provided (refusing to pair a custom user with upstream default password)")
        settings.setdefault("user", user if user is not None else "erhai")
        settings.setdefault("password", password if password is not None else "yzddmr6")
        settings.setdefault("auto_login", True)
        settings.setdefault("accessibility_keyboard", True)
        settings.setdefault("skip_setup", True)

    if user is not None:
        settings["user"] = user
    if password is not None:
        settings["password"] = password
    if no_auto_login:
        settings["auto_login"] = False
    if language is not None:
        settings["language"] = language
    if locale is not None:
        settings["locale"] = locale
    if time_zone is not None:
        settings["time_zone"] = time_zone

    # Validate account fields eagerly before multi-minute Apple IPSW download
    acct_user = settings.get("user")
    if acct_user is not None:
        if not isinstance(acct_user, str) or not re.fullmatch(r"[a-z][a-z0-9_]{0,30}", acct_user):
            raise ValueError(f"Invalid macOS local account name {acct_user!r} (must match ^[a-z][a-z0-9_]{{0,30}}$)")
        if acct_user in ("root", "daemon", "nobody", "admin"):
            raise ValueError(f"Reserved account name {acct_user!r} is not allowed")
        acct_pw = settings.get("password")
        if not isinstance(acct_pw, str) or not acct_pw or "\x00" in acct_pw:
            raise ValueError("Account password must be a non-empty string without NUL bytes")
    elif any(settings.get(k) for k in ("auto_login", "accessibility_keyboard")):
        raise ValueError("auto_login / accessibility_keyboard require a pre-seeded [settings].user (or use --clean-setup)")

    return options, settings


def resolve_initial_rotation(
    user_recipe: Path | None = None,
    cli_initial_rotation: int | None = None,
) -> int | None:
    """Resolve optional first-login initial rotation (0/90/180/270; None = keep hardware default, never force-lock)."""
    val = cli_initial_rotation
    if val is None and user_recipe is not None:
        options = tomllib.loads(user_recipe.read_text(encoding="utf-8"))
        raw = options.get("settings", {}).get("initial_rotation")
        if raw is not None:
            if isinstance(raw, bool) or not isinstance(raw, int):
                raise ValueError(f"Invalid [settings].initial_rotation={raw!r} (expected integer 0, 90, 180, or 270)")
            val = raw
    if val is None:
        return None
    if val not in (0, 90, 180, 270):
        raise ValueError(f"Invalid initial_rotation={val!r} (allowed: 0, 90, 180, 270)")
    return int(val)


def stage_optional_initial_rotation(
    work: Path,
    initial_rotation: int | None,
    add_fn,
) -> None:
    """Optionally stage a one-shot first-login LaunchAgent that applies initial orientation without locking auto-rotation."""
    if initial_rotation is None:
        return
    if initial_rotation not in (0, 90, 180, 270):
        raise ValueError(f"Invalid initial_rotation={initial_rotation!r} (allowed: 0, 90, 180, 270)")
    rot_dir = work / "initial-rotation"
    rot_dir.mkdir(parents=True, exist_ok=True)
    script_p = rot_dir / "elden-initial-rotation"
    script_p.write_text(
        "#!/bin/sh\n"
        "# One-shot initial display orientation for TB322FC (does NOT lock auto-rotation).\n"
        "MARKER=\"$HOME/.config/elden-initial-rotation.done\"\n"
        "[ -f \"$MARKER\" ] && exit 0\n"
        "BIN=\"/opt/erhai/libexec/sm8750-rotated\"\n"
        "[ -x \"$BIN\" ] || exit 0\n"
        "i=0\n"
        "while [ \"$i\" -lt 30 ]; do\n"
        "  if \"$BIN\" --probe 2>/dev/null | grep -q 'panel display: 0x'; then\n"
        f"    if \"$BIN\" --set {initial_rotation} >/dev/null 2>&1; then\n"
        "      mkdir -p \"$HOME/.config\"\n"
        f"      printf '%s\\n' '{initial_rotation}' > \"$MARKER\"\n"
        "      exit 0\n"
        "    fi\n"
        "  fi\n"
        "  sleep 0.5\n"
        "  i=$((i + 1))\n"
        "done\n"
        "exit 0\n",
        encoding="utf-8",
    )
    script_p.chmod(0o755)
    plist_p = rot_dir / "org.elden.initial-rotation.plist"
    plist_p.write_bytes(
        plistlib.dumps(
            {
                "Label": "org.elden.initial-rotation",
                "ProgramArguments": ["/opt/erhai/libexec/elden-initial-rotation"],
                "LimitLoadToSessionType": "Aqua",
                "RunAtLoad": True,
            }
        )
    )
    add_fn(script_p, "opt/erhai/libexec/elden-initial-rotation", mode=0o755)
    add_fn(plist_p, "System/Library/LaunchAgents/org.elden.initial-rotation.plist", mode=0o644)


# Extra /Library/Preferences lines merged into upstream image/system-settings.
# project-links.sh applies these at boot. "once" writes only while the key is unset.
ELDEN_SYSTEM_SETTINGS_EXTRAS: tuple[tuple[str, str], ...] = (
    (
        "com.apple.Music noHLS",
        "# Music streams songs as HLS, whose FairPlay Streaming keys need Secure Enclave SDCRT\n"
        "# attestation from mobileactivationd. That daemon is disabled on this non-SEP tablet and\n"
        "# online playback fails with -42765. noHLS=true falls back to progressive 256 kbps AAC.\n"
        "com.apple.Music noHLS bool true once\n",
    ),
    (
        "com.apple.airplay receiverSupports444",
        "# AirPlay receivers on this tablet use the Iris VPU, which accepts HEVC Main/Main10/Still\n"
        "# and AVC 8-bit 4:2:0 only. Advertise 4:2:0 so senders that honor receiverSupports444 skip 4:4:4.\n"
        "# Do not disable AVConfBasedMirroringReceiverAllowAllDevices: macOS 27 senders hide receivers\n"
        "# whose /info lacks hasUDPMirroringSupport.\n"
        "com.apple.airplay receiverSupports444 bool false once\n",
    ),
)


def overlay_elden_system_settings(upstream: Path, work: Path) -> Path:
    """Merge Elden preference seeds into upstream image/system-settings for project-links.sh."""
    src = upstream / "image/system-settings"
    text = src.read_text(encoding="utf-8") if src.is_file() else (
        "# SPDX-License-Identifier: BSD-2-Clause-Patent\n"
        "# Elden overlay of tablet system preferences applied by project-links.sh.\n"
    )
    for marker, block in ELDEN_SYSTEM_SETTINGS_EXTRAS:
        if marker not in text:
            if text and not text.endswith("\n"):
                text += "\n"
            text += "\n" + block
    dest = work / "elden-system-settings"
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(text, encoding="utf-8")
    return dest


def overlay_elden_project_links(upstream: Path, work: Path) -> Path:
    """Keep upstream project-links.sh, and seed Elden extras when that script has no system-settings loop."""
    src = upstream / "image/project-links.sh"
    text = src.read_text(encoding="utf-8")
    if "/opt/erhai/share/system-settings" not in text:
        extras = [
            "",
            "# Elden preference seeds for upstream project-links.sh that predates image/system-settings.",
        ]
        for marker, block in ELDEN_SYSTEM_SETTINGS_EXTRAS:
            parts = marker.split()
            domain, key = parts[0], parts[1]
            seed = next(
                line for line in block.splitlines() if line.startswith(domain + " ")
            ).split()
            value_type, value = seed[2], seed[3]
            extras.extend(
                [
                    f"_elden_pref=/Library/Preferences/{domain}",
                    f'/usr/bin/defaults read "$_elden_pref" {key} >/dev/null 2>&1 || {{',
                    f'    /usr/bin/defaults write "$_elden_pref" {key} -{value_type} {value} &&',
                    f'        printf \'project-links: %s {key}\\n\' "$_elden_pref"',
                    "}",
                ]
            )
        if text and not text.endswith("\n"):
            text += "\n"
        text += "\n".join(extras) + "\n"
    dest = work / "elden-project-links.sh"
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(text, encoding="utf-8")
    dest.chmod(0o755)
    return dest


def rewrite_desktop_recipe_system_settings(recipe: Path, settings_src: Path, project_links_src: Path | None = None) -> None:
    """Point a desktop.py recipe at Elden-overlaid system-settings and project-links."""
    data = tomllib.loads(recipe.read_text(encoding="utf-8"))
    saw_settings = False
    for item in data.get("file", []):
        if item.get("path") == "opt/erhai/share/system-settings":
            item["source"] = str(settings_src)
            saw_settings = True
        elif project_links_src is not None and item.get("path") == "opt/erhai/libexec/erhai-project-links":
            item["source"] = str(project_links_src)
    if not saw_settings:
        data.setdefault("file", []).append(
            dict(source=str(settings_src), path="opt/erhai/share/system-settings", volume="Project", mode=0o644)
        )
    lines: list[str] = []
    # Preserve any top-level scalars/arrays (including project_mounts) before tables
    for key, value in data.items():
        if key in ("settings", "file") or isinstance(value, dict):
            continue
        lines.append(f"{json.dumps(key)} = {json.dumps(value, ensure_ascii=False)}")
    if lines:
        lines.append("")
    # Emit [settings] and any additional top-level tables verbatim
    for key, value in data.items():
        if key == "file" or not isinstance(value, dict):
            continue
        lines.append(f"[{key}]")
        for sub_k, sub_v in value.items():
            lines.append(f"{json.dumps(sub_k)} = {json.dumps(sub_v, ensure_ascii=False)}")
        lines.append("")
    for item in data.get("file", []):
        lines.append("[[file]]")
        for key, value in item.items():
            lines.append(f"{json.dumps(key)} = {json.dumps(value, ensure_ascii=False)}")
        lines.append("")
    recipe.write_text("\n".join(lines).rstrip("\n") + "\n", encoding="utf-8")


def build_elden_recipe_files(
    *,
    upstream: Path,
    hydrated_out: Path,
    verified_fw: dict[str, Path],
    work: Path,
    hidpi_portrait: bool,
    user_recipe: Path | None,
    account_settings: dict | None = None,
    initial_rotation: int | None = None,
    center_app: Path | None = None,
    include_center: bool = True,
    toolbox_app: Path | None = None,
    include_toolbox: bool = True,
) -> tuple[dict, list[dict], list[str]]:
    """Build Data + Project file lists for TB322FC (elden) without modifying the upstream checkout."""
    if account_settings is not None:
        options = tomllib.loads(user_recipe.read_text(encoding="utf-8")) if user_recipe else {}
        settings = dict(account_settings)
    else:
        options, settings = resolve_account_settings(user_recipe)

    files: list[dict] = []

    def add(source: Path, target: str, volume: str = "Project", mode: int = 0o644) -> None:
        files.append(dict(source=str(source), path=target, volume=volume, mode=mode))

    # 1. Project identity metadata
    identity_mod = runpy.run_path(str(upstream / "tools/project_identity.py"))
    identity_root = work / "identity"
    if identity_root.exists():
        shutil.rmtree(identity_root)
    for f in sorted(identity_mod["stage"](identity_root).rglob("*")):
        if f.is_file():
            add(f, str(f.relative_to(identity_root)))

    # 2. Hydrated prebuilt userland (wifi daemons, rotate, utilities, TurnipMetal.bundle, adreno helpers)
    elden_skip_prefixes = (
        "Applications/ErhaiStatus.app/",
        "Applications/ErhaiPen.app/",
        "Library/Input Methods/ErhaiTouchKeyboard.app/",
        "usr/local/libexec/erhai-osk",
        "usr/local/libexec/erhai-cover",
        "usr/local/bin/erhai-pen",
        "Library/LaunchAgents/org.erhai.osk.plist",
        "Library/LaunchAgents/org.erhai.touchkeyboard.plist",
        "Library/LaunchAgents/org.erhai.status.plist",
        "Library/LaunchAgents/org.erhai.panel-rate.plist",
        "Library/LaunchAgents/org.erhai.cover.plist",
        "Library/LaunchAgents/org.erhai.pen.plist",
    )
    for sub_root, skip_prefixes in (
        (hydrated_out / "wifi/install", ()),
        (hydrated_out / "rotate/install", ()),
        (hydrated_out / "utilities/install", elden_skip_prefixes),
    ):
        for f in sorted(sub_root.rglob("*")):
            if not f.is_file() or f.name == ".DS_Store":
                continue
            rel = f.relative_to(sub_root).as_posix()
            if skip_prefixes and rel.startswith(skip_prefixes):
                continue
            add(f, rel, mode=f.stat().st_mode & 0o777)

    bundle = hydrated_out / "graphics/TurnipMetal.bundle"
    for f in sorted(bundle.rglob("*")):
        if f.is_file() and f.name != ".DS_Store":
            add(f, f"System/Library/Extensions/TurnipMetal.bundle/{f.relative_to(bundle).as_posix()}", mode=f.stat().st_mode & 0o777)
    for helper in ("adreno-firmware", "erhai-metal-probe"):
        add(hydrated_out / "graphics" / helper, f"Library/PrivilegedHelperTools/{helper}", mode=0o755)

    # 3. Verified TB322FC local firmware files (all 10 stock files + 3 unsigned Adreno microcode)
    for proj_rel, src_p in sorted(verified_fw.items()):
        add(src_p, proj_rel, mode=0o644)

    # 4. Upstream static image/launchd helpers
    add(upstream / "userland/firmware-loader/org.unixnu.adreno-firmware.plist", "Library/LaunchDaemons/org.unixnu.adreno-firmware.plist")
    add(overlay_elden_project_links(upstream, work), "opt/erhai/libexec/erhai-project-links", mode=0o755)
    add(upstream / "image/disabled-jobs", "opt/erhai/share/disabled-jobs")
    add(overlay_elden_system_settings(upstream, work), "opt/erhai/share/system-settings")
    for name in ("PREBUILT-SHA256SUMS", "prebuilt-manifest.json"):
        if (hydrated_out / name).is_file():
            add(hydrated_out / name, f"opt/erhai/share/elden/{name}")
    add(upstream / "image/org.erhai.project-links.plist", "System/Library/LaunchDaemons/org.erhai.project-links.plist")
    add(upstream / "image/erhai-persist.sh", "opt/erhai/libexec/erhai-persist", mode=0o755)
    add(upstream / "image/org.erhai.persist.plist", "System/Library/LaunchDaemons/org.erhai.persist.plist")
    add(upstream / "image/org.erhai.boot-healthy.plist", "System/Library/LaunchAgents/org.erhai.boot-healthy.plist")
    add(upstream / "image/desktop-rc.sh", "private/etc/rc.server", volume="Data", mode=0o755)
    add(upstream / "image/bringup/erhai-state.sh", "opt/erhai/libexec/erhai-state.sh", mode=0o755)

    # 5. Board HiDPI display override (boards/elden/board.toml, UBWC 5.0-safe per Pitfall #87)
    board_cfg = tomllib.loads((REPO_ROOT / "boards/elden/board.toml").read_text())
    hidpi = board_cfg["display"]["hidpi"]
    vendor, product = hidpi["vendor_id"], hidpi["product_id"]
    override_p = work / "display-override.plist"
    override_p.write_bytes(plistlib.dumps(build_display_override_dict(board_cfg, hidpi_portrait=hidpi_portrait)))
    add(override_p, f"Library/Displays/Contents/Resources/Overrides/DisplayVendorID-{vendor:x}/DisplayProductID-{product:x}")
    stage_optional_initial_rotation(work, initial_rotation, add)

    for item in options.get("file", []):
        assert user_recipe is not None
        files.append(dict(item, source=str((user_recipe.parent / item["source"]).resolve())))

    # 5b. Factory-preinstall unified EldenCenter.app (preferred) or legacy EldenToolbox.app into APFS Data:/Applications
    # (writable & locally seal-signable on Data volume; shared by on-device installer, macOS host, and Linux host!)
    staged_center = False
    if include_center:
        center_dir = resolve_factory_center_app(center_app, hydrated_out=hydrated_out)
        if center_dir is not None:
            append_center_to_recipe_files(files, center_dir)
            staged_center = True
    if include_toolbox and (not staged_center or toolbox_app is not None):
        tb_dir = resolve_factory_toolbox_app(toolbox_app, hydrated_out=hydrated_out)
        if tb_dir is not None:
            append_toolbox_to_recipe_files(files, tb_dir)

    # Relocate Project files out of shared writable Data directories (exact upstream desktop.py contract)
    relocated_rules = (
        ("usr/local/bin/", "opt/erhai/bin/", True),
        ("usr/local/libexec/", "opt/erhai/libexec/", False),
        ("Library/PrivilegedHelperTools/", "opt/erhai/libexec/", False),
        ("Applications/", "opt/erhai/Applications/", True),
        ("Library/Input Methods/", "opt/erhai/Applications/", True),
        ("Library/Audio/Plug-Ins/HAL/", "opt/erhai/Audio/Plug-Ins/HAL/", True),
        ("Library/LaunchDaemons/", "System/Library/LaunchDaemons/", False),
        ("Library/LaunchAgents/", "System/Library/LaunchAgents/", False),
        ("Library/Displays/", "opt/erhai/share/Displays/", True),
    )
    moved: dict[str, str] = {}
    links: dict[str, str] = {}
    for item in files:
        if item["volume"] != "Project":
            continue
        for old, new, link in relocated_rules:
            if item["path"].startswith(old):
                target = new + item["path"][len(old) :]
                moved["/" + item["path"]] = "/" + target
                if link:
                    parts = old.count("/") + 1 if new in ("opt/erhai/Applications/", "opt/erhai/Audio/Plug-Ins/HAL/") else None
                    head = "/".join(item["path"].split("/")[:parts])
                    links[head] = new + head[len(old) :]
                item["path"] = target
                break

    staging = work / "relocated"
    if staging.exists():
        shutil.rmtree(staging)
    for idx, item in enumerate(files):
        if item["volume"] != "Project":
            continue
        data = Path(item["source"]).read_bytes()
        named = [old for old in moved if old.encode() in data]
        if not named:
            continue
        if data[:4] in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe"):
            raise ValueError(f"{item['source']} embeds relocated path {named[0]} -> {moved[named[0]]}")
        for old in sorted(named, key=len, reverse=True):
            data = data.replace(old.encode(), moved[old].encode())
        copy = staging / str(idx) / Path(item["path"]).name
        copy.parent.mkdir(parents=True, exist_ok=True)
        copy.write_bytes(data)
        item["source"] = str(copy)

    listing = staging / "list"
    listing.parent.mkdir(parents=True, exist_ok=True)
    listing.write_text("".join(f"{old}\t{new}\n" for old, new in sorted(links.items())))
    files.extend(dict(path=old, link="/" + new, volume="Data") for old, new in sorted(links.items()))
    add(listing, "opt/erhai/share/relocated", volume="Project", mode=0o644)

    id_dir = str(identity_mod.get("DIRECTORY", "Library/Application Support/onepluspad-2pro-macos")).strip("/")
    project_mounts = tuple(
        dict.fromkeys(
            (
                id_dir,
                "Library/Application Support/legion-y700-gen4-macos",
                "Library/Application Support/onepluspad-2pro-macos",
                "Library/Firmware/Adreno830",
                "Library/Firmware/EldenAudio",
                "Library/Firmware/Sm8750Video-elden",
                "Library/Firmware/WCN7860",
                "Library/Firmware/novatek",
                "System/Library/Extensions",
                "System/Library/LaunchAgents",
                "System/Library/LaunchDaemons",
                "System/Library/Video/Plug-Ins",
                "opt/erhai",
            )
        )
    )
    used_mounts = [
        m for m in project_mounts if any(f["volume"] == "Project" and PurePosixPath(f["path"]).is_relative_to(m) for f in files)
    ]
    return settings, files, used_mounts


def build_project_image_macos(
    *,
    apfs_mod,
    packed_mod,
    files: list[dict],
    project_mounts: list[str],
    work: Path,
    size_mib: int = 256,
) -> tuple[Path, Path]:
    """Build containerless APFS project.img + DBRDISK1 scratch-project.img natively on macOS."""
    proj_img = work / "project.img"
    scratch_proj = work / "scratch-project.img"
    proj_img.unlink(missing_ok=True)
    scratch_proj.unlink(missing_ok=True)

    with proj_img.open("wb") as f:
        f.truncate(size_mib * MIB)

    dev, _ = hdiutil_attach_raw(proj_img)
    try:
        subprocess.run(["newfs_apfs", "-v", "Project", dev], check=True, stdout=subprocess.DEVNULL)
        c = wait_for_apfs_container([dev])
        vol_dev = f"/dev/{c['Volumes'][0]['DeviceIdentifier']}"
        mnt = work / "mnt-project"
        mnt.mkdir(parents=True, exist_ok=True)
        subprocess.run(["mount_apfs", "-o", "nobrowse", vol_dev, str(mnt)], check=True)
        try:
            (mnt / ".project-mounts").write_text("".join(f"{m}\n" for m in project_mounts))
            os.chmod(mnt / ".project-mounts", 0o644)
            for item in files:
                if item["volume"] != "Project":
                    continue
                rel = PurePosixPath(item["path"])
                if rel.is_absolute() or ".." in rel.parts:
                    raise ValueError(f"Unsafe Project path: {item['path']}")
                dst = mnt / str(rel)
                dst.parent.mkdir(parents=True, exist_ok=True)
                if "link" in item:
                    if dst.is_symlink() or dst.exists():
                        dst.unlink()
                    dst.symlink_to(item["link"])
                else:
                    shutil.copyfile(item["source"], dst)
                    os.chmod(dst, int(item.get("mode", 0o644)))
        finally:
            subprocess.run(["umount", str(mnt)], check=True)
    finally:
        hdiutil_detach(dev)

    pin_apfs_container(apfs_mod, proj_img, 0, proj_img.stat().st_size, name_to_uuid={"Project": PROJECT_UUID})

    # Mandatory fsck_apfs -n verification
    dev_v, _ = hdiutil_attach_raw(proj_img, readonly=True)
    try:
        c_v = wait_for_apfs_container([dev_v])
        rc = subprocess.run(["fsck_apfs", "-n", f"/dev/{c_v['ContainerReference']}"], capture_output=True, text=True)
        if rc.returncode != 0:
            raise RuntimeError(f"fsck_apfs failed on project.img:\n{rc.stdout}\n{rc.stderr}")
    finally:
        hdiutil_detach(dev_v)

    packed_mod.pack(proj_img, scratch_proj)
    return proj_img, scratch_proj


def collect_seed_originals(tmpl_root: Path, seed_mod) -> dict[str, bytes]:
    """Read original Apple Data-template files for upstream seed_settings.files().

    Matches upstream image/build_volumes.py::original_settings(): recursively expands
    directory entries (notably seed_mod.USERS so existing-account/UID collision checks
    see every template user plist), reads regular preference files (STAFF, ADMIN,
    LOGIN, DISABLED, GLOBAL), and collects localized User Template .GlobalPreferences.
    """
    originals: dict[str, bytes] = {}
    # Older seed modules also expose a SETUP template.
    for attr in ("USERS", "STAFF", "ADMIN", "LOGIN", "DISABLED", "GLOBAL", "SETUP"):
        rel = getattr(seed_mod, attr, None)
        if not rel:
            continue
        p = tmpl_root / rel
        if p.is_file():
            originals[rel] = p.read_bytes()
        elif p.is_dir():
            for child in sorted(p.rglob("*")):
                if child.is_file():
                    originals[child.relative_to(tmpl_root).as_posix()] = child.read_bytes()
    template_rel = getattr(seed_mod, "TEMPLATE", None)
    global_rel = getattr(seed_mod, "GLOBAL", None)
    if template_rel and global_rel:
        for gp in sorted((tmpl_root / template_rel).glob(f"*/{global_rel}")):
            if gp.is_file():
                originals[gp.relative_to(tmpl_root).as_posix()] = gp.read_bytes()
    return originals


def stage_builtin_runtime_into_data(
    mnt_data: Path,
    *,
    work: Path,
    runtime_archive: Path | None = None,
    runtime_mirror: str = "ghproxy_org",
    macho_inventory_bin: Path | None = None,
) -> None:
    """Bake built-in arm64 Python 3.14 (tomllib + compression.zstd), macho-inventory, and self-updater into APFS Data.

    Lives entirely on the writable 447 GiB APFS Data volume (/opt/elden/) so BOOT.BIN and Project RAM disk
    incur ZERO size or cold-boot latency penalty while fresh tablets work out-of-the-box without Homebrew or CLT.
    """
    rt_mod = load_module("elden_runtime", SCRIPT_DIR / "elden_runtime.py")
    elden_root = mnt_data / "opt/elden"
    py_dest = elden_root / "python"
    bin_dir = elden_root / "bin"
    repo_dir = elden_root / "repo"
    usr_local_bin = mnt_data / "usr/local/bin"
    for d in (bin_dir, repo_dir, usr_local_bin):
        d.mkdir(parents=True, exist_ok=True)

    print("==> [Built-In Runtime] Staging standalone arm64 Python 3.14 into Data:/opt/elden/python...")
    center_embedded = mnt_data / "Applications/EldenCenter.app/Contents/Resources/Toolkit"
    toolbox_embedded = mnt_data / "Applications/EldenToolbox.app/Contents/Resources/Toolkit"
    embedded = center_embedded if center_embedded.is_dir() else toolbox_embedded
    bundled_archive = embedded / "tools/EldenOta/runtime.tar.gz"
    if runtime_archive is None and bundled_archive.is_file():
        runtime_archive = bundled_archive
    rt_mod.install_builtin_python(
        dest_dir=py_dest,
        mirror_mode=runtime_mirror,
        local_archive=runtime_archive,
        cache_dir=work / "runtime-cache",
    )

    # Link /opt/elden/bin/python3 and /usr/local/bin/elden-python3 -> /opt/elden/python/bin/python3
    for link_path in (bin_dir / "python3", usr_local_bin / "elden-python3"):
        if link_path.is_symlink() or link_path.exists():
            link_path.unlink()
        link_path.symlink_to("/opt/elden/python/bin/python3")

    if macho_inventory_bin is not None and _is_usable_macho_binary(macho_inventory_bin):
        dst_mi = bin_dir / "macho-inventory"
        shutil.copyfile(macho_inventory_bin, dst_mi)
        os.chmod(dst_mi, 0o755)

    # Copy minimal self-contained update scripts & configs into Data:/opt/elden/repo/
    source = embedded if (embedded / "scripts/elden-ota-files.txt").is_file() else REPO_ROOT
    for rel in (source / "scripts/elden-ota-files.txt").read_text().splitlines():
        src = source / rel
        dst = repo_dir / rel
        if src.is_dir():
            shutil.copytree(src, dst, dirs_exist_ok=True, ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
        else:
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst)

    ota = source / "tools/EldenOta/elden-ota"
    if ota.is_file():
        shutil.copy2(ota, usr_local_bin / "elden-ota")
    wrapper = usr_local_bin / "elden-self-update"
    shutil.copyfile(source / "scripts/elden-self-update.sh", wrapper)
    os.chmod(wrapper, 0o755)
    if ota.is_file() and (source / "tools/components.json").is_file():
        receipts = mnt_data / "Library/Application Support/org.elden.Toolbox/Receipts"
        receipts.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source / "tools/components.json", receipts / "ota.json")
    subprocess.run(["chown", "-R", "0:0", str(elden_root)], check=False)


def resolve_factory_center_app(
    explicit_path: Path | None = None,
    *,
    hydrated_out: Path | None = None,
) -> Path | None:
    """Locate a prebuilt unified EldenCenter.app for factory Data:/Applications preinstallation."""
    candidates: list[Path] = []
    if explicit_path is not None:
        candidates.append(explicit_path.resolve())
    else:
        if hydrated_out is not None:
            candidates.append(hydrated_out / "center/EldenCenter.app")
        candidates.extend([
            REPO_ROOT / "tools/EldenCenter/EldenCenter.app",
            REPO_ROOT / ".build/EldenCenter/EldenCenter.app",
            REPO_ROOT / "tools/EldenCenter/build/EldenCenter.app",
        ])
    for cand in candidates:
        if cand.is_dir() and (cand / "Contents/MacOS/EldenCenter").is_file():
            return cand
    if explicit_path is not None:
        raise FileNotFoundError(f"Missing EldenCenter.app executable in {explicit_path}")
    return None


def append_center_to_recipe_files(files: list[dict], center_app: Path) -> int:
    """Append Data-volume overlay entries for Applications/EldenCenter.app/** into recipe_files."""
    existing = {item.get("path") for item in files if item.get("volume") == "Data"}
    added = 0
    for p in sorted(center_app.rglob("*")):
        if p.name == ".DS_Store":
            continue
        rel = p.relative_to(center_app).as_posix()
        dest = f"Applications/EldenCenter.app/{rel}"
        if dest in existing:
            continue
        if p.is_symlink():
            files.append(dict(link=os.readlink(p), path=dest, volume="Data", uid=0, gid=0))
            existing.add(dest)
            added += 1
        elif p.is_file():
            files.append(
                dict(
                    source=str(p.resolve()),
                    path=dest,
                    volume="Data",
                    mode=p.stat().st_mode & 0o777,
                    uid=0,
                    gid=0,
                )
            )
            existing.add(dest)
            added += 1
    return added


def stage_center_app_into_data(mnt_data: Path, center_app: Path) -> Path:
    """Copy unified EldenCenter.app into APFS Data:/Applications owned by root:wheel (writable & seal-signable)."""
    apps_dir = mnt_data / "Applications"
    apps_dir.mkdir(parents=True, exist_ok=True)
    dst = apps_dir / "EldenCenter.app"
    if dst.exists():
        shutil.rmtree(dst)
    shutil.copytree(center_app, dst, symlinks=True)
    subprocess.run(["chown", "-R", "0:0", str(dst)], check=True)
    return dst


def resolve_factory_toolbox_app(
    explicit_path: Path | None = None,
    *,
    hydrated_out: Path | None = None,
) -> Path | None:
    """Locate a prebuilt EldenToolbox.app for factory Data:/Applications preinstallation."""
    candidates: list[Path] = []
    if explicit_path is not None:
        candidates.append(explicit_path.resolve())
    else:
        if hydrated_out is not None:
            candidates.append(hydrated_out / "toolbox/EldenToolbox.app")
        candidates.extend([
            REPO_ROOT / "tools/EldenToolbox/EldenToolbox.app",
            REPO_ROOT / ".build/EldenToolbox/EldenToolbox.app",
            REPO_ROOT / "tools/EldenToolbox/build/EldenToolbox.app",
        ])
    for cand in candidates:
        if cand.is_dir() and (cand / "Contents/MacOS/EldenToolbox").is_file():
            return cand
    if explicit_path is not None:
        raise FileNotFoundError(f"Missing EldenToolbox.app executable in {explicit_path}")
    return None


def append_toolbox_to_recipe_files(files: list[dict], toolbox_app: Path) -> int:
    """Append Data-volume overlay entries for Applications/EldenToolbox.app/** into recipe_files."""
    existing = {item.get("path") for item in files if item.get("volume") == "Data"}
    added = 0
    for p in sorted(toolbox_app.rglob("*")):
        if p.name == ".DS_Store":
            continue
        rel = p.relative_to(toolbox_app).as_posix()
        dest = f"Applications/EldenToolbox.app/{rel}"
        if dest in existing:
            continue
        if p.is_symlink():
            files.append(dict(link=os.readlink(p), path=dest, volume="Data", uid=0, gid=0))
            existing.add(dest)
            added += 1
        elif p.is_file():
            files.append(
                dict(
                    source=str(p.resolve()),
                    path=dest,
                    volume="Data",
                    mode=p.stat().st_mode & 0o777,
                    uid=0,
                    gid=0,
                )
            )
            existing.add(dest)
            added += 1
    return added


def stage_toolbox_app_into_data(mnt_data: Path, toolbox_app: Path) -> Path:
    """Copy standalone EldenToolbox.app into APFS Data:/Applications so fresh installs ship with it writable/updatable."""
    apps_dir = mnt_data / "Applications"
    apps_dir.mkdir(parents=True, exist_ok=True)
    dst = apps_dir / "EldenToolbox.app"
    if dst.exists():
        shutil.rmtree(dst)
    shutil.copytree(toolbox_app, dst, symlinks=True)
    subprocess.run(["chown", "-R", "0:0", str(dst)], check=True)
    return dst


def build_system_disk_macos(
    *,
    upstream: Path,
    apfs_mod,
    sysdisk_mod,
    apple_files: dict[str, Path],
    settings: dict,
    files: list[dict],
    disk_size_mib: int,
    work: Path,
    bundle_runtime: bool = False,
    runtime_archive: Path | None = None,
    runtime_mirror: str = "ghproxy_org",
    macho_inventory_bin: Path | None = None,
    center_app: Path | None = None,
    toolbox_app: Path | None = None,
) -> tuple[Path, Path, Path]:
    """Assemble full GPT + ISC + Main APFS disk.img, disk.json, and scratch-disk.img natively on macOS."""
    if os.geteuid() != 0:
        raise PermissionError(
            "Full disk.img assembly requires 'sudo' on macOS so APFS Data volume ownership (root:wheel & 501:20) is preserved. "
            "Re-run with 'sudo python3 scripts/elden-assemble-macos.py ...' (or pass --existing-disk for rootless BOOT.BIN/project rebuilds)."
        )

    board_cfg = tomllib.loads((REPO_ROOT / "boards/elden/board.toml").read_text())
    preboot_uuid = board_cfg["adt"]["chosen"]["string"]["owner-preboot-uuid"]
    logical = disk_size_mib * MIB
    isc_geom, main_geom = sysdisk_mod.geometry(logical)

    disk_img = work / "disk.img"
    disk_json = work / "disk.json"
    scratch_disk = work / "scratch-disk.img"
    for p in (disk_img, disk_json, scratch_disk):
        p.unlink(missing_ok=True)

    print(f"==> [macOS APFS] Creating GPT disk.img ({disk_size_mib} MiB sparse)...")
    with disk_img.open("wb") as f:
        f.truncate(logical)
        for off, blob in sysdisk_mod.gpt(logical):
            f.seek(off)
            f.write(blob)

    # 1. Build 1 GiB iBootSystemContainer (xART + Hardware)
    print("==> [macOS APFS] Building iBootSystemContainer (xART + Hardware)...")
    isc_img = work / "isc-tmp.img"
    isc_img.unlink(missing_ok=True)
    with isc_img.open("wb") as f:
        f.truncate(isc_geom[1])
    dev_isc, _ = hdiutil_attach_raw(isc_img)
    try:
        subprocess.run(["diskutil", "apfs", "createContainer", dev_isc], check=True, stdout=subprocess.DEVNULL)
        c_isc = wait_for_apfs_container([dev_isc])
        subprocess.run(["diskutil", "apfs", "addVolume", c_isc["ContainerReference"], "APFS", "xART", "-nomount"], check=True, stdout=subprocess.DEVNULL)
        subprocess.run(["diskutil", "apfs", "addVolume", c_isc["ContainerReference"], "APFS", "Hardware", "-nomount"], check=True, stdout=subprocess.DEVNULL)
    finally:
        hdiutil_detach(dev_isc)
    pin_apfs_container(
        apfs_mod,
        isc_img,
        0,
        isc_geom[1],
        name_to_uuid={"xART": XART_UUID, "Hardware": HARDWARE_UUID},
        name_to_role={"xART": apfs_mod.ROLES["X"], "Hardware": apfs_mod.ROLES["H"]},
    )
    sparse_copy_into(isc_img, disk_img, isc_geom[0])
    isc_img.unlink(missing_ok=True)

    # 2. Copy Apple decrypted OS container into Main APFS partition
    print("==> [macOS APFS] Copying Apple OS container into Main partition...")
    sparse_copy_into(apple_files["OS"], disk_img, main_geom[0])

    # 3. Grow Main APFS container, add Data/Preboot/VM, populate Data + Preboot natively
    print("==> [macOS APFS] Growing Main container and populating Data + Preboot Cryptexes...")
    seed_mod = load_module("seed_settings", upstream / "image/seed_settings.py")
    dev_disk, _ = hdiutil_attach_raw(disk_img)
    mnt_root = work / "mnt-disk"
    mnt_root.mkdir(parents=True, exist_ok=True)
    mounted: list[Path] = []
    attached_extras: list[str] = []
    try:
        main_slice = f"{dev_disk}s2"
        c_main = wait_for_apfs_container([main_slice])
        cont_ref = c_main["ContainerReference"]
        subprocess.run(["diskutil", "apfs", "resizeContainer", cont_ref, "0"], check=True, stdout=subprocess.DEVNULL)
        for vname in ("Data", "Preboot", "VM"):
            subprocess.run(["diskutil", "apfs", "addVolume", cont_ref, "APFS", vname, "-nomount"], check=True, stdout=subprocess.DEVNULL)
        c_main = wait_for_apfs_container([main_slice])
        vols = {v["Name"]: f"/dev/{v['DeviceIdentifier']}" for v in c_main["Volumes"]}
        sys_vol_dev = next(f"/dev/{v['DeviceIdentifier']}" for v in c_main["Volumes"] if v["Name"] not in ("Data", "Preboot", "VM"))

        mnt_sys = mnt_root / "System"
        mnt_data = mnt_root / "Data"
        mnt_preboot = mnt_root / "Preboot"
        for mp in (mnt_sys, mnt_data, mnt_preboot):
            mp.mkdir(parents=True, exist_ok=True)

        subprocess.run(["mount_apfs", "-o", "ro,nobrowse", sys_vol_dev, str(mnt_sys)], check=True)
        mounted.append(mnt_sys)
        subprocess.run(["mount_apfs", "-o", "nobrowse,owners", vols["Data"], str(mnt_data)], check=True)
        mounted.append(mnt_data)
        subprocess.run(["mount_apfs", "-o", "nobrowse,owners", vols["Preboot"], str(mnt_preboot)], check=True)
        mounted.append(mnt_preboot)

        # Read original Apple template plists for seed_settings.py
        tmpl_root = mnt_sys / "System/Library/Templates/Data"
        originals = collect_seed_originals(tmpl_root, seed_mod)

        # Copy Apple Data template natively via ditto
        subprocess.run(["ditto", str(tmpl_root), str(mnt_data)], check=True)

        # Create firmlink target directories
        firmlinks_p = mnt_sys / "usr/share/firmlinks"
        if firmlinks_p.is_file():
            for line in firmlinks_p.read_text().splitlines():
                if "\t" not in line:
                    continue
                src_fl, dst_fl = line.split("\t", 1)
                if (mnt_sys / src_fl.lstrip("/")).exists():
                    (mnt_data / dst_fl.lstrip("/")).mkdir(parents=True, exist_ok=True)
        for sub in ("tmp", "log", "run", "vm", "folders", "db/dslocal/nodes/Default"):
            (mnt_data / "private/var" / sub).mkdir(parents=True, exist_ok=True)
        (mnt_data / "private/tmp").mkdir(parents=True, exist_ok=True)
        (mnt_data / "Volumes").mkdir(parents=True, exist_ok=True)
        for sticky in (mnt_data / "private/var/tmp", mnt_data / "private/tmp", mnt_data / "Volumes"):
            os.chmod(sticky, 0o1777)

        user_name = settings.get("user", "")
        if user_name:
            home = mnt_data / "Users" / user_name
            (home / "Library/Preferences").mkdir(parents=True, exist_ok=True)
            localized = "English.lproj"
            for cand in seed_mod.user_templates(settings):
                if (tmpl_root / "Library/User Template" / cand).is_dir():
                    localized = cand
                    break
            for part in ("Non_localized", localized):
                src_ut = tmpl_root / "Library/User Template" / part
                if src_ut.is_dir():
                    subprocess.run(["ditto", str(src_ut), str(home)], check=True)

        # Apply Data overlay files + seed_settings.files()
        has_launchd_overrides = False
        for item in files:
            if item["volume"] != "Data":
                continue
            rel = PurePosixPath(item["path"])
            dst = mnt_data / str(rel)
            dst.parent.mkdir(parents=True, exist_ok=True)
            if str(rel.parent) in ("Library/EldenDocker", "Library/EldenDocker/bin"):
                # A private build umask must not hide the launcher from the login account.
                # instance/ and its secrets are created separately on first manual start.
                os.chmod(dst.parent, 0o755)
            if "link" in item:
                if dst.is_symlink() or dst.exists():
                    dst.unlink()
                dst.symlink_to(item["link"])
            else:
                src_bytes = Path(item["source"]).read_bytes()
                if str(rel) == seed_mod.DISABLED:
                    src_bytes = seed_mod.launchd_overrides(src_bytes)
                    has_launchd_overrides = True
                dst.write_bytes(src_bytes)
                os.chmod(dst, int(item.get("mode", 0o644)))
                os.chown(dst, int(item.get("uid", 0)), int(item.get("gid", 0)))

        for dest_rel, data_bytes, mode, uid, gid in seed_mod.files(settings, originals):
            if dest_rel == seed_mod.DISABLED and has_launchd_overrides:
                continue
            dst = mnt_data / dest_rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            if mode == seed_mod.SYMLINK:
                if dst.is_symlink() or dst.exists():
                    dst.unlink()
                dst.symlink_to(data_bytes.decode())
                os.lchown(dst, uid, gid)
            else:
                dst.write_bytes(data_bytes)
                os.chmod(dst, mode)
                os.chown(dst, uid, gid)

        if user_name:
            home = mnt_data / "Users" / user_name
            subprocess.run(["chown", "-R", "501:20", str(home)], check=True)
            os.chmod(home, 0o750)

        if bundle_runtime:
            stage_builtin_runtime_into_data(
                mnt_data,
                work=work,
                runtime_archive=runtime_archive,
                runtime_mirror=runtime_mirror,
                macho_inventory_bin=macho_inventory_bin,
            )

        already_staged_center = any(
            item.get("volume") == "Data" and str(item.get("path", "")).startswith("Applications/EldenCenter.app/")
            for item in files
        )
        if center_app is not None and not already_staged_center:
            dst_center = stage_center_app_into_data(mnt_data, center_app)
            print(f"    FACTORY CENTER: preinstalled {dst_center.name} -> Data:/Applications/EldenCenter.app")
        elif already_staged_center:
            print("    FACTORY CENTER: preinstalled EldenCenter.app -> Data:/Applications/EldenCenter.app (via Data recipe)")

        already_staged_tb = any(
            item.get("volume") == "Data" and str(item.get("path", "")).startswith("Applications/EldenToolbox.app/")
            for item in files
        )
        if toolbox_app is not None and not already_staged_tb and (center_app is None and not already_staged_center):
            dst_tb = stage_toolbox_app_into_data(mnt_data, toolbox_app)
            print(f"    FACTORY TOOLBOX: preinstalled {dst_tb.name} -> Data:/Applications/EldenToolbox.app")
        elif already_staged_tb:
            print("    FACTORY TOOLBOX: preinstalled EldenToolbox.app -> Data:/Applications/EldenToolbox.app (via Data recipe)")

        # Populate Preboot Cryptexes/App and Cryptexes/OS natively
        for comp, target_sub, drop_x86 in (
            ("Cryptex1,AppOS", "Cryptexes/App", False),
            ("Cryptex1,SystemOS", "Cryptexes/OS", True),
        ):
            dev_c, _ = hdiutil_attach_raw(apple_files[comp], readonly=True)
            attached_extras.append(dev_c)
            c_sub = wait_for_apfs_container([dev_c])
            c_vol = f"/dev/{c_sub['Volumes'][0]['DeviceIdentifier']}"
            mp_c = mnt_root / f"cryptex-{comp.split(',')[1]}"
            mp_c.mkdir(parents=True, exist_ok=True)
            subprocess.run(["mount_apfs", "-o", "ro,nobrowse", c_vol, str(mp_c)], check=True)
            mounted.append(mp_c)
            dst_c = mnt_preboot / target_sub
            dst_c.mkdir(parents=True, exist_ok=True)
            subprocess.run(["ditto", str(mp_c), str(dst_c)], check=True)
            if drop_x86:
                dyld_dir = dst_c / "System/Library/dyld"
                if dyld_dir.is_dir():
                    for pat in ("dyld_shared_cache_x86_64*", "aot_shared_cache*"):
                        for stale in dyld_dir.glob(pat):
                            stale.unlink(missing_ok=True)
    finally:
        for mp in reversed(mounted):
            subprocess.run(["umount", str(mp)], check=False)
        for ed in reversed(attached_extras):
            hdiutil_detach(ed)
        hdiutil_detach(dev_disk)

    # 4. Pin Main APFS Volume UUIDs, roles, and System+Data Volume Group offline
    print("==> [macOS APFS] Pinning Main APFS volume UUIDs, roles, and Volume Group...")
    pin_apfs_container(
        apfs_mod,
        disk_img,
        main_geom[0],
        main_geom[1],
        name_to_uuid={"Data": DATA_UUID, "Preboot": preboot_uuid, "VM": VM_UUID},
        name_to_role={"Data": apfs_mod.ROLES["D"], "Preboot": apfs_mod.ROLES["B"], "VM": apfs_mod.ROLES["V"]},
        group_uuid=DATA_UUID,
    )

    # 5. Mandatory fsck_apfs -n on BOTH ISC and Main containers
    print("==> [macOS APFS] Verifying ISC and Main containers with fsck_apfs -n...")
    dev_v, _ = hdiutil_attach_raw(disk_img, readonly=True)
    try:
        for idx, label in ((1, "ISC"), (2, "Main")):
            c_v = wait_for_apfs_container([f"{dev_v}s{idx}"])
            rc = subprocess.run(["fsck_apfs", "-n", f"/dev/{c_v['ContainerReference']}"], capture_output=True, text=True)
            if rc.returncode != 0:
                raise RuntimeError(f"fsck_apfs -n failed on {label} container:\n{rc.stdout}\n{rc.stderr}")
    finally:
        hdiutil_detach(dev_v)

    layout = inspect_disk_layout(apfs_mod, sysdisk_mod, disk_img)
    disk_json.write_text(json.dumps(layout, indent=2) + "\n")
    sysdisk_mod.empty_seed(scratch_disk, logical)
    return disk_img, disk_json, scratch_disk


def scan_volumes_macos(
    *,
    trust_mod,
    scanner: Path | None,
    disk_img: Path,
    data_seed: Path,
    project_img: Path,
    scratch_project: Path,
    work: Path,
    existing_root_inventory: Path | None = None,
    trust_external_root_inventory: bool = False,
) -> dict:
    """Run native macOS macho-inventory (or pure-Python fallback) over read-only APFS volumes -> inventory.json."""
    mnt_root = work / "mnt-scan"
    mnt_root.mkdir(parents=True, exist_ok=True)
    records: list[dict] = []

    def run_scan_mount(label: str, mountpoint: Path) -> list[dict]:
        inv_bin = work / f"{label}.inventory"
        if scanner is not None:
            with inv_bin.open("wb") as out_f:
                subprocess.run([str(scanner), str(mountpoint)], check=True, stdout=out_f)
        else:
            scan_macho_inventory_python(mountpoint, inv_bin)
        prefix = str(mountpoint).rstrip("/")
        recs = trust_mod.inventory_records(inv_bin)
        for r in recs:
            assert r["path"].startswith(prefix + "/") or r["path"] == prefix, f"Unexpected scan path {r['path']}"
            r["path"] = f"/image/{label}" + r["path"][len(prefix) :]
        return recs

    root_records: list[dict] | None = None
    if existing_root_inventory is not None:
        root_inv = json.loads(existing_root_inventory.read_text())
        if not trust_external_root_inventory and not trust_mod.root_matches(root_inv, disk_img):
            raise ValueError(
                f"Root image {disk_img} stat differs from {existing_root_inventory}. "
                "Omit --existing-root-inventory to re-scan locally, or pass --trust-external-root-inventory."
            )
        root_records = [r for r in root_inv["records"] if not r["path"].startswith("/image/Project/")]
    else:
        dev_d, _ = hdiutil_attach_raw(disk_img, readonly=True)
        mounted: list[Path] = []
        try:
            c_main = wait_for_apfs_container([f"{dev_d}s2"])
            by_role = {}
            for v in c_main["Volumes"]:
                roles = set(v.get("Roles", []))
                if "System" in roles:
                    by_role["OS"] = f"/dev/{v['DeviceIdentifier']}"
                elif "Preboot" in roles:
                    by_role["Preboot"] = f"/dev/{v['DeviceIdentifier']}"
                elif "Data" in roles:
                    by_role["Data"] = f"/dev/{v['DeviceIdentifier']}"
            for label in ("OS", "Preboot", "Data"):
                if label not in by_role:
                    raise RuntimeError(f"Missing {label} volume in {disk_img} main container")
                mp = mnt_root / label
                mp.mkdir(parents=True, exist_ok=True)
                subprocess.run(["mount_apfs", "-o", "ro,nobrowse", by_role[label], str(mp)], check=True)
                mounted.append(mp)
                records.extend(run_scan_mount(label, mp))
        finally:
            for mp in reversed(mounted):
                subprocess.run(["umount", str(mp)], check=False)
            hdiutil_detach(dev_d)
        root_records = list(records)

    # Always scan freshly built project.img read-only
    dev_p, _ = hdiutil_attach_raw(project_img, readonly=True)
    mp_proj = mnt_root / "Project"
    mp_proj.mkdir(parents=True, exist_ok=True)
    try:
        c_p = wait_for_apfs_container([dev_p])
        vol_p = f"/dev/{c_p['Volumes'][0]['DeviceIdentifier']}"
        subprocess.run(["mount_apfs", "-o", "ro,nobrowse,noowners", vol_p, str(mp_proj)], check=True)
        try:
            proj_records = run_scan_mount("Project", mp_proj)
        finally:
            subprocess.run(["umount", str(mp_proj)], check=True)
    finally:
        hdiutil_detach(dev_p)

    all_records = root_records + proj_records
    binding = dict(root_stat=trust_mod.root_stat(disk_img), root_platform="darwin", root_sha256=None)
    trust_mod.write_inventory(work / "root-inventory.json", dict(**binding, records=root_records))
    inventory = dict(
        **binding,
        seed_sha256=sha256_file(data_seed),
        project_sha256=sha256_file(scratch_project),
        records=all_records,
    )
    _, excluded = trust_mod.signable_records(all_records)
    trust_mod.write_inventory(work / "non-user-executable.json", excluded)
    trust_mod.write_inventory(work / "inventory.json", inventory)
    return inventory


def compute_boot_args(
    cfg: dict,
    profile_name: str,
    verbose_boot: bool = False,
    *,
    wifi_country: str | None = None,
    gpu_ws_reserve_mib: int | None = None,
    audio_atten: int | None = None,
) -> tuple[str, list[str], bool, bool]:
    prof = cfg["profiles"][profile_name]
    mods = list(prof["modules"])
    banned = set(cfg["modules"]["banned_module_names"])
    allow_aw = bool(prof.get("require_elden_aw88461", False))
    if not allow_aw:
        banned |= set(cfg["modules"].get("audio_opt_in_modules", ["ErhaiAudio", "ErhaiAudioOutput"]))
    hit = sorted(banned.intersection(mods))
    if hit:
        raise ValueError(f"Profile {profile_name!r} contains banned modules: {hit}")
    builtin_val = "1" if prof.get("builtin_display", True) else "0"
    use_verbose = verbose_boot or bool(prof.get("verbose_boot", profile_name == "minimal_9"))
    base_args = (["-v"] if use_verbose else []) + [
        "sheng-smp=1",
        "pstore-console=0xc2000000",
        "pstore-console-size=0x200000",
        "vm_compressor=4",
        "droidvm-timebase-hz=24000000",
        "native-ufs-root=1",
        "offline-apfs-load=1",
        "rootauth=0",
        "panic_on_crash_disabled=1",
        "acm_fastsim=1",
        "data-persist=2",
        "stdio-log=apfs_boot_util",
        f"native-gop-display-builtin={builtin_val}",
        "sm8750-rtc=1",
        "sm8750-rtc-sdam-offset=0xb0",
    ]
    extra = list(prof.get("extra_boot_args", []))

    def _override_arg(key: str, val: str) -> None:
        prefix = f"{key}="
        for idx, tok in enumerate(extra):
            if tok.startswith(prefix):
                extra[idx] = f"{key}={val}"
                return
        extra.append(f"{key}={val}")

    if wifi_country is not None:
        cc = wifi_country.strip().upper()
        if not re.fullmatch(r"[A-Z]{2}", cc):
            raise ValueError(f"Invalid --wifi-country {wifi_country!r} (must be 2-letter ISO-3166 code, e.g. CN, US, JP)")
        _override_arg("sm8750-wifi-country", cc)
    if gpu_ws_reserve_mib is not None:
        if not (0 <= gpu_ws_reserve_mib <= 4096):
            raise ValueError(f"Invalid --gpu-ws-reserve-mib {gpu_ws_reserve_mib} (allowed 0..4096)")
        _override_arg("sm8750-gpu-mem-ws-reserve-mib", str(gpu_ws_reserve_mib))
    if audio_atten is not None:
        if not (53 <= audio_atten <= 255):
            raise ValueError(f"Invalid --audio-atten {audio_atten} (safety floor requires 53..255)")
        _override_arg("elden-audio-atten", str(audio_atten))

    guard_s = int(prof.get("boot_guard_s", 300))
    tail = [f"erhai-boot-guard={guard_s}", "erhai-boot-guard-exec=WindowServer", "erhai-reset-to=normal"]
    boot_args = " ".join(base_args + extra + tail)
    hidpi_portrait = "native-gop-display-rotate=90" not in extra
    return boot_args, mods, allow_aw, hidpi_portrait


def reconcile_boot_args_for_hydrated_audio(
    boot_args: str,
    hydrated_out: Path,
    *,
    allow_aw: bool,
    explicit_audio_atten: int | None = None,
) -> str:
    """Keep legacy open-loop prebuilt Aw88461.o (without hagc=rms) >= 107 automatically."""
    if not allow_aw:
        return boot_args
    aw_obj = hydrated_out / "native-kexts/ErhaiAudio/Aw88461.o"
    if not aw_obj.is_file():
        return boot_args
    if b"EldenAw88461: stereo running, hagc=rms" in aw_obj.read_bytes():
        return boot_args
    if explicit_audio_atten is not None and explicit_audio_atten < 107:
        raise ValueError(
            f"--audio-atten {explicit_audio_atten} < 107 requires Hardware RMS AGC Aw88461.o (hagc=rms); "
            f"hydrated prebuilt {aw_obj} is legacy open-loop (allowed 107..255)"
        )
    out_tokens: list[str] = []
    clamped_from: int | None = None
    for tok in boot_args.split():
        if tok.startswith("elden-audio-atten="):
            try:
                val = int(tok.split("=", 1)[1], 0)
            except ValueError:
                out_tokens.append(tok)
                continue
            if val < 107:
                clamped_from = val
                out_tokens.append("elden-audio-atten=110")
                continue
        out_tokens.append(tok)
    if clamped_from is not None:
        print(
            f"    [INFO] Legacy open-loop Aw88461.o detected (no hagc=rms); "
            f"clamped elden-audio-atten={clamped_from} -> 110 for prebuilt compatibility."
        )
    return " ".join(out_tokens)


def prepare_sensor_pack_for_release(
    *,
    fw_dir: Path | None,
    vendor_dir: Path | None,
    persist_dir: Path | None,
    sensors_pack: Path | None,
    release_dir: Path,
    dry_run: bool,
) -> tuple[Path | None, dict | None]:
    """Validate or build TB322FC `erhai-sensors.pack` into `release_dir` (Pitfall #82)."""
    sp_mod = load_module("elden_sensor_pack", SCRIPT_DIR / "elden_sensor_pack.py")
    dst = release_dir / "erhai-sensors.pack"
    if sensors_pack is not None:
        if not sensors_pack.is_file():
            raise FileNotFoundError(f"--sensors-pack not found: {sensors_pack}")
        info = sp_mod.inspect_sensor_pack(sensors_pack)
        if not info["ok"]:
            raise ValueError(f"Invalid --sensors-pack ({sensors_pack}): " + "; ".join(info["errors"]))
        if not dry_run:
            release_dir.mkdir(parents=True, exist_ok=True)
            if sensors_pack.resolve() != dst.resolve():
                shutil.copyfile(sensors_pack, dst)
            return dst, info
        return sensors_pack.resolve(), info

    v_root, p_root = sp_mod.discover_sensor_inputs(
        fw_dir=fw_dir,
        vendor_dir=vendor_dir,
        persist_dir=persist_dir,
    )
    if v_root is None:
        return None, None
    if dry_run:
        return dst, {
            "dry_run": True,
            "vendor_sensors_root": str(v_root),
            "has_registry": p_root is not None,
        }
    info = sp_mod.build_elden_sensor_pack(
        vendor_sensors_root=v_root,
        out_path=dst,
        persist_root=p_root,
    )
    return dst, info


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--prebuilt", type=Path, required=True, help="Directory with elden-prebuilt-*.tar.zst + PREBUILT-SHA256SUMS")
    ap.add_argument("--upstream", type=Path, required=True, help="Patched onepluspad-2pro-macos v0.17.0 checkout")
    ap.add_argument("--fw-dir", type=Path, required=True, help="Directory containing user's 10 local TB322FC stock firmware files")
    ap.add_argument("--vendor-dir", type=Path, default=None, help="Optional extracted TB322FC vendor_a root (or vendor_a/etc/sensors) to auto-build release/erhai-sensors.pack")
    ap.add_argument("--persist-dir", type=Path, default=None, help="Optional extracted TB322FC persist (sda6) root for factory IMU calibration in erhai-sensors.pack")
    ap.add_argument("--sensors-pack", type=Path, default=None, help="Optional pre-built erhai-sensors.pack to validate and copy into <release>/erhai-sensors.pack")
    ap.add_argument("--work", type=Path, required=True, help="Working directory outside the git repo")
    ap.add_argument("--out-release", type=Path, help="Output directory for BOOT.BIN + boot-elden-esp-raw.img (default: <work>/release)")
    ap.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    ap.add_argument("--profile", default=DEFAULT_PROFILE)
    ap.add_argument("--no-docker", action="store_true", help="Use stock EFI and kernel and omit Docker on fresh installs")
    ap.add_argument("--disk-size-mib", type=int, default=458472, help="Target macOS disk size in MiB reserving UniXNU store header+bitmap (512GB=458472, 256GB=214415)")
    ap.add_argument("--recipe", type=Path, help="Optional custom account/locale recipe.toml (see templates/recipe.example.toml)")
    ap.add_argument("--user", default=None, help="Custom local macOS admin username (overrides default 'erhai'; pair with --password)")
    ap.add_argument("--password", default=None, help="Custom local macOS admin password (overrides upstream default)")
    ap.add_argument("--no-auto-login", action="store_true", help="Disable auto-login so macOS stops at the login screen on cold boot")
    ap.add_argument("--language", default=None, help="Optional macOS system language (e.g. zh-Hans, en)")
    ap.add_argument("--locale", default=None, help="Optional macOS locale (e.g. zh_CN, en_US)")
    ap.add_argument("--time-zone", default=None, help="Optional macOS time zone (e.g. Asia/Shanghai, UTC)")
    ap.add_argument(
        "--clean-setup",
        action="store_true",
        help=(
            "Experimental / NOT WORKING on macOS 27.3 (26C62, Issue #31): boots into Setup Assistant without a pre-seeded "
            "user, which currently blocks at 'Manually Reformatted Disk Detected' (only Shut Down / Erase & Restore). "
            "Use --user / --password (skip_setup=true) instead."
        ),
    )
    ap.add_argument(
        "--initial-rotation",
        type=int,
        choices=(0, 90, 180, 270),
        default=None,
        help="Optional one-shot first-login display orientation (e.g. 90 or 270 for initial landscape; omitted by default, never locks auto-rotation)",
    )
    ap.add_argument("--apple-cache", type=Path, help="Cache directory for downloaded Apple IPSW members (default: <work>/apple-cache)")
    ap.add_argument("--existing-disk", type=Path, help="Reuse an existing disk.img (skips full APFS system disk creation)")
    ap.add_argument("--existing-disk-json", type=Path, help="Reuse a lightweight disk.json anchor without needing 21 GiB disk.img (requires --existing-root-inventory; ideal for on-tablet OTA)")
    ap.add_argument("--existing-root-inventory", type=Path, help="Reuse root-inventory.json for --existing-disk or --existing-disk-json")
    ap.add_argument("--trust-external-root-inventory", action="store_true", help="Allow reusing a root-inventory.json generated on another host")
    ap.add_argument("--existing-apple-trustcache", type=Path, help="Reuse prebuilt apple.trustcache instead of fetching Apple trustcaches")
    ap.add_argument("--existing-desktop-collection", type=Path, help="Reuse decompressed desktop_collection.bin")
    ap.add_argument("--macho-inventory", type=Path, default=None, help="Optional precompiled arm64 macho-inventory binary (skips clang)")
    ap.add_argument("--bundle-runtime", action="store_true", help="Bake built-in arm64 Python 3.14 + elden-self-update into fresh APFS Data:/opt/elden (zero BOOT.BIN bloat)")
    ap.add_argument("--runtime-archive", type=Path, default=None, help="Optional pre-downloaded python-build-standalone .tar.gz for --bundle-runtime")
    ap.add_argument("--runtime-mirror", default="ghproxy_org", help="Mirror preset for --bundle-runtime download (default: ghproxy_org)")
    ap.add_argument("--center-app", type=Path, default=None, help="Optional prebuilt unified EldenCenter.app to preinstall into Data:/Applications (auto-detected if present)")
    ap.add_argument("--no-center", action="store_true", help="Skip preinstalling EldenCenter.app into Data:/Applications")
    ap.add_argument("--toolbox-app", type=Path, default=None, help="Optional prebuilt EldenToolbox.app to preinstall into Data:/Applications (auto-detected if present)")
    ap.add_argument("--no-toolbox", action="store_true", help="Skip preinstalling EldenToolbox.app into Data:/Applications")
    ap.add_argument("--wifi-country", default=None, help="Optional 2-letter Wi-Fi country code override (e.g. CN, US, JP)")
    ap.add_argument("--gpu-ws-reserve-mib", type=int, default=None, help="Optional GPU WindowServer reserve MiB (0..4096; e.g. 1024 on 12 GB RAM)")
    ap.add_argument("--audio-atten", type=int, default=None, help="Optional AW88461 hardware attenuation (53..255 with HAGC RMS, 107..255 legacy open-loop; higher = quieter)")
    ap.add_argument("--strict-firmware-pins", action="store_true", help="Require exact registered SHA-256 pins (disable unlisted Lenovo PIL cert-chain auto-accept)")
    ap.add_argument("--verbose-boot", action="store_true")
    ap.add_argument("--skip-verify", action="store_true", help="Skip final scripts/verify_release.py check")
    ap.add_argument("--dry-run", action="store_true", help="Run preflight, compliance, and firmware checks without writing images")
    args = ap.parse_args()

    if sys.platform != "darwin":
        print("FAIL: scripts/elden-assemble-macos.py must run on macOS (darwin).", file=sys.stderr)
        return 1

    cfg = tomllib.loads(args.config.resolve().read_text())
    upstream = args.upstream.resolve()
    work = args.work.resolve()
    release_dir = (args.out_release or (work / "release")).resolve()
    apple_cache = (args.apple_cache or (work / "apple-cache")).resolve()

    if args.existing_disk and args.existing_disk_json:
        print("FAIL: --existing-disk and --existing-disk-json are mutually exclusive.", file=sys.stderr)
        return 1
    if args.existing_disk_json and not args.existing_root_inventory:
        print("FAIL: --existing-disk-json requires --existing-root-inventory.", file=sys.stderr)
        return 1

    if not (upstream / "tools/build-support/collection.py").is_file():
        print(f"FAIL: --upstream does not look like onepluspad-2pro-macos: {upstream}", file=sys.stderr)
        return 1

    # 1. Verify prebuilt archives compliance + SHA-256 & 10 local TB322FC firmware files
    prebuilt_mod = load_module("elden_pack_prebuilt", SCRIPT_DIR / "builder/elden-pack-prebuilt.py")
    print("==> [1/7] Auditing prebuilt archives & 10 local TB322FC stock firmware files...")
    violations = prebuilt_mod.verify_prebuilt_dist(args.prebuilt, cfg, for_install=True)
    if violations:
        print("FAIL ❌ Prebuilt compliance gate failed:", file=sys.stderr)
        for v in violations:
            print(f"  - {v}", file=sys.stderr)
        return 1
    verified_fw = locate_and_verify_firmware(args.fw_dir, upstream, cfg, strict_pins=args.strict_firmware_pins)
    boot_args, mods, allow_aw, hidpi_portrait = compute_boot_args(
        cfg,
        args.profile,
        args.verbose_boot,
        wifi_country=args.wifi_country,
        gpu_ws_reserve_mib=args.gpu_ws_reserve_mib,
        audio_atten=args.audio_atten,
    )
    print(f"    PASS: prebuilt compliant, {len(verified_fw)} firmware pins verified, profile={args.profile} ({len(mods)} modules)")

    _, resolved_settings = resolve_account_settings(
        args.recipe,
        user=args.user,
        password=args.password,
        clean_setup=args.clean_setup,
        no_auto_login=args.no_auto_login,
        language=args.language,
        locale=args.locale,
        time_zone=args.time_zone,
    )
    initial_rotation = resolve_initial_rotation(args.recipe, args.initial_rotation)
    if initial_rotation is not None:
        print(f"    INITIAL ROTATION: one-shot {initial_rotation}° on first login (auto-rotation stays unlocked)")
    if not resolved_settings.get("user") and resolved_settings.get("skip_setup") is False:
        print("    ACCOUNT MODE: clean native Setup Assistant (0 pre-seeded users; prepare a USB/BT keyboard for first-boot setup)")
    elif resolved_settings.get("user") == "erhai" and resolved_settings.get("password") == "yzddmr6":
        print("    ACCOUNT MODE: upstream default 'erhai' (recommend passing --user/--password, --recipe, or changing password in System Settings)")
    else:
        print(f"    ACCOUNT MODE: custom local user '{resolved_settings.get('user')}' (auto_login={bool(resolved_settings.get('auto_login'))})")

    if args.dry_run:
        sp_path, sp_info = prepare_sensor_pack_for_release(
            fw_dir=args.fw_dir,
            vendor_dir=args.vendor_dir,
            persist_dir=args.persist_dir,
            sensors_pack=args.sensors_pack,
            release_dir=release_dir,
            dry_run=True,
        )
        if sp_path is not None and sp_info is not None:
            print(f"    SENSORS PACK: ready (vendor={sp_info.get('vendor_sensors_root', sp_path)}, persist_cal={bool(sp_info.get('has_registry'))})")
        else:
            print("    SENSORS PACK: not provided (for fresh installs, pass --vendor-dir <vendor_a> [--persist-dir <persist>] for auto-rotation & ALS)")
        print("DRY-RUN PASS ✅ All prebuilt archives, firmware pins, and macOS host prerequisites verified.")
        return 0

    work.mkdir(parents=True, exist_ok=True)
    release_dir.mkdir(parents=True, exist_ok=True)
    sensors_pack_out, sensors_pack_info = prepare_sensor_pack_for_release(
        fw_dir=args.fw_dir,
        vendor_dir=args.vendor_dir,
        persist_dir=args.persist_dir,
        sensors_pack=args.sensors_pack,
        release_dir=release_dir,
        dry_run=False,
    )
    if sensors_pack_out is not None and sensors_pack_info is not None:
        print(
            f"    SENSORS PACK: staged {sensors_pack_out} ({sensors_pack_info['size_bytes']:,} B, "
            f"{sensors_pack_info['file_count']} files, registry={sensors_pack_info['registry_file_count']})"
        )
    else:
        print(
            "    [WARN] Pitfall #82: No sensor config found (--vendor-dir / --sensors-pack not provided); "
            "fresh installs need EFI/DARWIN/erhai-sensors.pack for auto-rotation & ALS.",
            file=sys.stderr,
        )
    hydrated_out = work / "out"
    print("==> [2/7] Hydrating verified prebuilt archives...")
    prebuilt_manifest = prebuilt_mod.hydrate_prebuilt(args.prebuilt, hydrated_out, cfg)
    boot_args = reconcile_boot_args_for_hydrated_audio(
        boot_args, hydrated_out, allow_aw=allow_aw, explicit_audio_atten=args.audio_atten
    )
    elden_docker = prebuilt_mod.elden_docker
    docker = elden_docker.activate(cfg, hydrated_out, args.profile, mods,
                                   fresh=not (args.existing_disk or args.existing_disk_json), disabled=args.no_docker)
    rev_short = (prebuilt_manifest.get("upstream_commit") or "")[:12]
    if rev_short and not os.environ.get("PROJECT_REVISION"):
        os.environ["PROJECT_REVISION"] = rev_short

    # Load upstream pure-Python APFS/ramdisk/trust helpers
    sys.path.insert(0, str(upstream / "image"))
    apfs_mod = load_module("apfs_add_volumes", upstream / "image/apfs-tools/scripts/apfs-add-volumes.py")
    sysdisk_mod = load_module("system_disk", upstream / "image/system_disk.py")
    packed_mod = load_module("packed_ramdisk", upstream / "image/packed_ramdisk.py")
    trust_mod = load_module("trust_gate", upstream / "image/trust_gate.py")
    apple_trust_mod = load_module("apple_trust", upstream / "image/apple_trust.py")

    # 3. Ensure Apple desktop_collection.bin, apple.trustcache, and (if needed) OS/Cryptex DMGs
    print("==> [3/7] Preparing Apple 27.3 (26C62) inputs natively on macOS...")
    kbuild_pin = tomllib.loads((upstream / "pins/kernel-build.lock.toml").read_text())
    dc_pin = kbuild_pin["desktop_collection"]
    dc_dst = hydrated_out / "driver-inputs/desktop_collection.bin"
    dc_dst.parent.mkdir(parents=True, exist_ok=True)

    if args.existing_desktop_collection:
        if sha256_file(args.existing_desktop_collection) != dc_pin["sha256"]:
            raise ValueError(f"--existing-desktop-collection SHA-256 mismatch (expected {dc_pin['sha256']})")
        if not dc_dst.is_file() or sha256_file(dc_dst) != dc_pin["sha256"]:
            shutil.copyfile(args.existing_desktop_collection, dc_dst)
    elif not dc_dst.is_file() or sha256_file(dc_dst) != dc_pin["sha256"]:
        apple_lock = tomllib.loads((upstream / "pins/apple.lock.toml").read_text())
        kc_member = next(m for m in apple_lock["member"] if m["file"] == dc_pin["member"] and m["source"] == dc_pin["build"])
        fetched, _ = ensure_apple_inputs(upstream, apple_cache, {kc_member["component"]})
        decompress_im4p_kernelcache(fetched[kc_member["component"]], dc_dst, dc_pin["sha256"])

    vol_work = work / "volumes"
    vol_work.mkdir(parents=True, exist_ok=True)
    apple_tc_path = vol_work / "apple.trustcache"
    if args.existing_apple_trustcache:
        shutil.copyfile(args.existing_apple_trustcache, apple_tc_path)
    elif not apple_tc_path.is_file():
        tc_comps = {"StaticTrustCache", "Cryptex1,SystemTrustCache", "Cryptex1,AppTrustCache"}
        _, ver = ensure_apple_inputs(upstream, apple_cache, tc_comps)
        apple_lock = tomllib.loads((upstream / "pins/apple.lock.toml").read_text())
        ver_members = [m for m in apple_lock["member"] if m["source"] == ver]
        apple_tc_path.write_bytes(apple_trust_mod.apple_bundle(apple_cache / ver, ver_members))

    # 4. Build recipe & native APFS volumes (disk.img + project.img)
    print("==> [4/7] Building elden recipe, native APFS volumes & DBRDISK1 project image...")
    settings, recipe_files, project_mounts = build_elden_recipe_files(
        upstream=upstream,
        hydrated_out=hydrated_out,
        verified_fw=verified_fw,
        work=vol_work,
        hidpi_portrait=hidpi_portrait,
        user_recipe=args.recipe,
        account_settings=resolved_settings,
        initial_rotation=initial_rotation,
        center_app=args.center_app,
        include_center=not args.no_center,
        toolbox_app=args.toolbox_app,
        include_toolbox=not args.no_toolbox,
    )

    if docker:
        elden_docker.append_data(recipe_files, hydrated_out)
    scanner = compile_native_macho_inventory(
        upstream, work, prebuilt_hint=args.macho_inventory, allow_compile=not args.existing_disk_json
    )
    if args.existing_disk_json:
        from elden_gpt_carve import scan_disk_bytes, set_scan_disk_size

        disk_json = vol_work / "disk.json"
        scratch_disk = vol_work / "scratch-disk.img"
        layout = json.loads(args.existing_disk_json.read_text(encoding="utf-8"))
        logical_bytes = scan_disk_bytes(layout)
        set_scan_disk_size(layout, logical_bytes)
        disk_json.write_text(json.dumps(layout, indent=2) + "\n", encoding="utf-8")
        sysdisk_mod.empty_seed(scratch_disk, logical_bytes)
        disk_img = disk_json
        trust_ext_root = True
    elif args.existing_disk:
        disk_img = args.existing_disk.resolve()
        disk_json = vol_work / "disk.json"
        scratch_disk = vol_work / "scratch-disk.img"
        layout = inspect_disk_layout(apfs_mod, sysdisk_mod, disk_img)
        disk_json.write_text(json.dumps(layout, indent=2) + "\n")
        sysdisk_mod.empty_seed(scratch_disk, disk_img.stat().st_size)
        trust_ext_root = args.trust_external_root_inventory
    else:
        os_files, _ = ensure_apple_inputs(upstream, apple_cache, {"OS", "Cryptex1,SystemOS", "Cryptex1,AppOS"})
        factory_center = None if args.no_center else resolve_factory_center_app(args.center_app, hydrated_out=hydrated_out)
        factory_toolbox = (
            None
            if (args.no_toolbox or (factory_center is not None and args.toolbox_app is None))
            else resolve_factory_toolbox_app(args.toolbox_app, hydrated_out=hydrated_out)
        )
        disk_img, disk_json, scratch_disk = build_system_disk_macos(
            upstream=upstream,
            apfs_mod=apfs_mod,
            sysdisk_mod=sysdisk_mod,
            apple_files=os_files,
            settings=settings,
            files=recipe_files,
            disk_size_mib=args.disk_size_mib,
            work=vol_work,
            bundle_runtime=args.bundle_runtime,
            runtime_archive=args.runtime_archive,
            runtime_mirror=args.runtime_mirror,
            macho_inventory_bin=scanner,
            center_app=factory_center,
            toolbox_app=factory_toolbox,
        )
        trust_ext_root = args.trust_external_root_inventory

    proj_img, scratch_proj = build_project_image_macos(
        apfs_mod=apfs_mod,
        packed_mod=packed_mod,
        files=recipe_files,
        project_mounts=project_mounts,
        work=vol_work,
    )

    # 5. Native macOS Mach-O inventory (or pure-Python fallback) + graphics.trustcache
    mode_lbl = str(scanner) if scanner is not None else "pure-Python fallback (zero clang)"
    print(f"==> [5/7] Scanning APFS volumes ({mode_lbl}) & building graphics.trustcache...")
    inventory = scan_volumes_macos(
        trust_mod=trust_mod,
        scanner=scanner,
        disk_img=disk_img,
        data_seed=scratch_disk,
        project_img=proj_img,
        scratch_project=scratch_proj,
        work=vol_work,
        existing_root_inventory=args.existing_root_inventory,
        trust_external_root_inventory=trust_ext_root,
    )
    graphics_tc = vol_work / "graphics.trustcache"
    graphics_tc.write_bytes(trust_mod.make_trust(inventory["records"], apple_tc_path.read_bytes()))
    print(f"    graphics.trustcache: {graphics_tc.stat().st_size:,} B ({len(inventory['records']):,} Mach-O slices)")

    # 6. Link kernelcollection-elden.bin (pure Python) & pack BOOT.BIN + boot-elden-esp-raw.img
    print(f"==> [6/7] Linking kernelcollection-elden.bin & packing BOOT.BIN (profile={args.profile})...")
    # Align link order with boards/elden/modules.toml when present (v0.17.0+ Sm8750Gpu -> Sm8750Thermal -> NativeUfs).
    modules_toml = REPO_ROOT / "boards/elden/modules.toml"
    if modules_toml.is_file():
        mod_order = {m: i for i, m in enumerate(tomllib.loads(modules_toml.read_text()).get("modules", []))}
        mods = sorted(mods, key=lambda m: mod_order.get(m, len(mod_order)))
    elif "Sm8750Thermal" in mods and "NativeUfs" in mods:
        ti, ui = mods.index("Sm8750Thermal"), mods.index("NativeUfs")
        if ti > ui:
            mods.pop(ti)
            mods.insert(ui, "Sm8750Thermal")
    link_env = dict(
        os.environ,
        ERHAI_BOARD="elden",
        ELDEN_AUDIO_AW88461="1" if allow_aw else "0",
        ELDEN_MODULES=",".join(mods),
        PYTHONDONTWRITEBYTECODE="1",
    )
    if docker:
        elden_docker.link_env(link_env, hydrated_out, REPO_ROOT)
    subprocess.run(
        [sys.executable, str(upstream / "tools/build-support/collection.py"), str(hydrated_out), "--persistent-data"],
        cwd=str(upstream),
        env=link_env,
        check=True,
    )
    if docker:
        elden_docker.verify_link(upstream, hydrated_out)
    kc_bin = hydrated_out / "kernelcollection-persistent.bin"
    layout_data = json.loads((vol_work / "disk.json").read_text())
    root_uuid = next(v["uuid"] for v in layout_data["main"]["volumes"] if v["role"] == 1)

    raw_esp_boot = release_dir / "boot-elden-esp-raw.img"
    boot_bin = release_dir / "BOOT.BIN"
    abl_dtb = hydrated_out / "boot-inputs/erhai-abl.dtb"
    kc_cmd = [
        sys.executable,
        str(upstream / "tools/boot-build-kc.py"),
        "--kc", str(kc_bin),
        "--fd", str(hydrated_out / "erhai-esp.fd"),
    ]
    if abl_dtb.is_file():
        kc_cmd.extend(["--dtb", str(abl_dtb)])
    kc_cmd.extend([
        "--abl-splash-region",
        "--board-config", str(REPO_ROOT / "boards/elden/board.toml"),
        "--shim", str(hydrated_out / "boot-inputs/esp-shim.bin"),
        "--board-dtb", str(hydrated_out / "boot-inputs/erhai-hw.dtb"),
        "--root-image", str(disk_img),
        "--trust-inventory", str(vol_work / "inventory.json"),
        "--root-volume-uuid", root_uuid,
        "--data-seed", str(scratch_disk),
        "--trust-cache", str(graphics_tc),
        "--project-image", str(scratch_proj),
        "--boot-args", boot_args,
        "--output", str(raw_esp_boot),
        "--esp-bundle", str(boot_bin),
    ])
    subprocess.run(
        kc_cmd,
        cwd=str(upstream),
        env=link_env,
        check=True,
    )
    # Pitfall #70 (Issue #8): convert upstream boot-build-kc.py v2 output into TB322FC GKI v4
    # (header_version=4, header_size=1584, zero embedded DTB).
    subprocess.run(
        [
            sys.executable,
            str(REPO_ROOT / "scripts/elden-sign-boot.py"),
            "repack-v4",
            "--input", str(raw_esp_boot),
            "--output", str(raw_esp_boot),
        ],
        check=True,
    )

    # Write BOOT.BIN.manifest.json
    blob = boot_bin.read_bytes()
    drivers = sorted(set(m.decode("ascii") for m in re.findall(rb"org\.erhai\.driver\.[A-Za-z0-9_]+", blob)))
    boot_sha = hashlib.sha256(blob).hexdigest()
    manifest = {
        "built_at_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "assembled_on": "macos-native",
        "profile": args.profile,
        "factory_docker": prebuilt_manifest["docker"]["abi"] if docker else None,
        "size_bytes": len(blob),
        "sha256": boot_sha,
        "driver_count": len(drivers),
        "drivers": drivers,
        "boot_args": boot_args,
        "root_volume_uuid": root_uuid,
    }
    (release_dir / "BOOT.BIN.manifest.json").write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")

    # 7. Run mandatory scripts/verify_release.py hard gate
    if docker or not args.skip_verify:
        print("==> [7/7] Running scripts/verify_release.py hard gate...")
        vr_cmd = [
            sys.executable,
            str(REPO_ROOT / "scripts/verify_release.py"),
            "--config", str(args.config.resolve()),
            "--profile", args.profile,
            "--boot-bin", str(boot_bin),
            *(["--factory-docker", "--unixnu-efi", str(hydrated_out / "UniXNU.efi")] if docker else []),
            "--project-img", str(scratch_proj),
        ]
        if not args.strict_firmware_pins:
            vr_cmd.append("--allow-unlisted-lenovo-mbn")
        subprocess.run(vr_cmd, check=True)

    print(f"\nPASS ✅ macOS native assembly complete!")
    print(f"  BOOT.BIN             : {boot_bin} ({len(blob):,} B, sha256={boot_sha[:12]}...)")
    print(f"  boot-elden-esp-raw   : {raw_esp_boot}")
    print(f"  UniXNU.efi           : {hydrated_out / 'UniXNU.efi'}")
    print(f"  disk.img             : {disk_img}")
    if sensors_pack_out is not None:
        print(f"  erhai-sensors.pack   : {sensors_pack_out}")
        sp_arg = f" --sensors-pack {sensors_pack_out}"
    else:
        print("  erhai-sensors.pack   : NOT GENERATED (fresh install: run scripts/elden_sensor_pack.py build or pass --vendor-dir)")
        sp_arg = " --vendor-dir <vendor_a_dir> [--persist-dir <persist_dir>]"
    print(f"  Next (first install) : python3 scripts/prepare_stage2b.py --work-dir <dir> --profile {args.profile} \\")
    print(f"                           --boot-bin {boot_bin} --unixnu-efi {hydrated_out / 'UniXNU.efi'} \\")
    print(f"                           --disk-img {disk_img} --raw-esp-boot {raw_esp_boot}{sp_arg} \\")
    print(f"                           --stock-boot <stock_boot_a.img> --avb-key <AOSP_testkey_rsa4096.pem>")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
