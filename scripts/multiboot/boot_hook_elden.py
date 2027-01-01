# SPDX-License-Identifier: BSD-2-Clause-Patent
"""TB322FC (`elden`) Stage 0 + BootShim/UEFI GKI v4 boot_a hooker, unhooker & AVB signer.

Bridges upstream `onepluspad-2pro-macos/tools/boot-hook.py` with TB322FC's exact
hardware and verified-boot invariants:
  - Produces strictly Android GKI v4 (`header_version=4`, `header_size=1584`,
    `ramdisk_size=0`, zero embedded DTB — Pitfall #70) in BOTH `--android`
    (coexistence with stock ZUXOS kernel inside 96 MiB `boot_a`) and
    `--no-android` modes.
  - Enforces Pitfall #71: rejects OnePlus `erhai` ramoops (`0xAFFF00000` /
    `0xAFFFA0000`) in `esp-shim.bin` and requires TB322FC `0xC2000000`.
  - Populates `STAGE0-META-V1` (272 bytes, matching `boot/stage0/handoff.h`)
    purely from TB322FC `boards/elden/board.toml` + `boards/elden/gop.toml`
    (with verified SM8750P/TB322FC defaults for fields not yet duplicated in
    `board.toml`).
  - Supports BOTH Route 1 Locked Bootloader (`SHA256_RSA4096` AOSP `testkey` via
    `scripts/elden-sign-boot.py`, inheriting stock `props` & `rollback_index`)
    AND Route 2 Unlocked Bootloader (deterministic `AVB NONE` SHA-256 footer).
  - Supports idempotent re-hooking, full structured inspection, and byte-exact
    Android kernel unhooking.
"""
from __future__ import annotations

import hashlib
import importlib.util
import io
import struct
import subprocess
import sys
import tarfile
import tempfile
import tomllib
import zlib
from pathlib import Path

PAGE = 4096
SHIM_ALIGN = 2 << 20
BRANCH_LIMIT = 1 << 27
V4_HEADER_BYTES = 1584
PARTITION_BYTES = 100_663_296  # 96 MiB (24576 x 4096 B on LUN4)
STAGE0_LIMIT = 65536
STAGE0_META_MAGIC = b"STAGE0-META-V1\x00\x00"
STAGE0_META_BYTES = 272
STAGE0_BOOTARG_CAP = 64
STAGE0_STACK_BYTES = 8192
# Metadata flag bit in stage0_meta.flags (byte 133; matches boot/stage0/handoff.h)
STAGE0_META_FLAG_BC_REQUIRE_FORCE_NORMAL_BOOT = 0x01
# Known pre-Pitfall-#156 stage0.bin digests (v1.0.0..v1.0.6, ignore stage0_meta.flags byte 133)
LEGACY_STAGE0_NO_BOOTCONFIG_SHA256 = frozenset({
    "faf630d2054a4c1a25532a8361659c49adb42dc9bf9e19cc4d1a951efc3c14ef",
})
# ARM64 `ldrb Wt, [Xn, #0x85]` (unsigned immediate offset 133 = offsetof(stage0_meta, flags))
_ARM64_LDRB_IMM_0x85_MASK = 0xFFFFFC00
_ARM64_LDRB_IMM_0x85_OP = 0x39421400

ERHAI_RAMOOPS_BASE_U64 = struct.pack("<Q", 0xAFFF00000)
ERHAI_RAMOOPS_CONSOLE_U64 = struct.pack("<Q", 0xAFFFA0000)
ELDEN_RAMOOPS_BASE_U64 = struct.pack("<Q", 0xC2000000)

# PMK8550 SDAM2 reserved cells verified from stock-elden.dts (pmk8550_sdam_2@7100)
SDAM_STOCK_DT_CELLS = {0x48, 0x58, *range(0x76, 0x7C), 0x9A, 0x9C, 0x9F, 0xA2}
SDAM_RESERVED = SDAM_STOCK_DT_CELLS | {0x49, 0x4E, 0x55, *range(0x5A, 0x62), 0x67, 0x7C}

# Exact struct stage0_meta tail layout from boot/stage0/handoff.h (256 B after 16 B magic = 272 B)
# Byte 132 = sdam_stage_offset, Byte 133 = flags (STAGE0_META_FLAG_*), Bytes 134..143 = reserved0[10]
META_TAIL = struct.Struct("<QII4Q7QHHH8B10x64s64s")
assert 16 + META_TAIL.size == STAGE0_META_BYTES

# Verified SM8750P / TB322FC defaults when omitted from boards/elden/board.toml [boot.stage0]
TB322FC_STAGE0_DEFAULTS = {
    "kernel_load": 0xA8000000,
    "initrd_top": 0xB7FFF000,
    "dtb_window": 0x201000,
    "boot_bytes": PARTITION_BYTES,
    "sdam_of_suffix": "pmic@0/nvram@7100",
    "sdam_header_offset": 0x44,
    "sdam_header_value": 0x04,
    "charger_bootargs": ["androidboot.mode=charger", "ufsffu.boot_mode=charger"],
    "recovery_bootargs": ["androidboot.mode=recovery"],
    "bootconfig_require_force_normal_boot": True,
}

_REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_BOARD_TOML = _REPO_ROOT / "boards/elden/board.toml"
DEFAULT_GOP_TOML = _REPO_ROOT / "boards/elden/gop.toml"
DEFAULT_SIGN_SCRIPT = _REPO_ROOT / "scripts/elden-sign-boot.py"


def _align(size: int, boundary: int = PAGE) -> int:
    return ((size + boundary - 1) // boundary) * boundary


def _u32(data: bytes, offset: int) -> int:
    return struct.unpack_from("<I", data, offset)[0]


def _encode_bootarg_tokens(tokens: list[str], field: str) -> bytes:
    if not isinstance(tokens, list) or not all(isinstance(t, str) and t and not any(c.isspace() for c in t) for t in tokens):
        raise ValueError(f"{field}: expected list of non-empty whitespace-free strings")
    joined = " ".join(tokens).encode("ascii")
    if len(joined) >= STAGE0_BOOTARG_CAP:
        raise ValueError(f"{field}: encoded length {len(joined)} >= {STAGE0_BOOTARG_CAP}")
    return joined.ljust(STAGE0_BOOTARG_CAP, b"\x00")


def load_elden_stage0_board(
    board_path: Path = DEFAULT_BOARD_TOML,
    gop_path: Path | None = None,
    *,
    charger_bootargs: list[str] | None = None,
    recovery_bootargs: list[str] | None = None,
    bootconfig_require_force_normal_boot: bool | None = None,
) -> dict:
    """Load and redline-validate TB322FC Stage 0 hardware parameters from boards/elden/board.toml."""
    raw = tomllib.loads(board_path.read_text(encoding="utf-8"))
    boot = raw.get("boot", {})
    stage0 = boot.get("stage0") or {}
    inp = raw.get("input") or {}
    torch = raw.get("adt", {}).get("chosen", {}).get("erhai-torch", {}).get("u64", {})

    for key in ("mailbox_base", "boot_bytes", "sdam_ppid", "sdam_offset", "sdam_stage_offset"):
        if key not in stage0:
            raise ValueError(f"{board_path}: missing [boot.stage0].{key}")
    for key in ("spmi-core", "spmi-config", "spmi-observer", "spmi-channels"):
        if key not in torch:
            raise ValueError(f"{board_path}: missing [adt.chosen.erhai-torch.u64].{key}")
    for key in ("pon_ppid", "gpio_ppid", "pon_power_bit", "pon_vol_up_bit", "pon_vol_down_bit", "gpio_vol_up_bit", "gpio_vol_down_bit"):
        if key not in inp:
            raise ValueError(f"{board_path}: missing [input].{key}")

    gop_file = gop_path or (board_path.parent / "gop.toml")
    if not gop_file.is_file():
        raise ValueError(f"Missing TB322FC GOP contract: {gop_file}")
    gop = tomllib.loads(gop_file.read_text(encoding="utf-8"))["arm-io"]["gop-display"]["u64"]
    splash_base = int(gop["framebuffer-base"])
    splash_size = int(gop["framebuffer-size"])

    mailbox_base = int(stage0["mailbox_base"])
    if mailbox_base == 0 or mailbox_base % PAGE != 0:
        raise ValueError(f"Invalid mailbox_base={mailbox_base:#x}")
    for entry in raw.get("sensors", {}).get("reserved", []):
        if len(entry) == 3 and entry[0] == "cvp":
            cvp_base, cvp_size = int(entry[1]), int(entry[2])
            if not (cvp_base <= mailbox_base and mailbox_base + PAGE <= cvp_base + cvp_size):
                raise ValueError(f"mailbox_base {mailbox_base:#x} lies outside cvp [{cvp_base:#x}..{cvp_base + cvp_size:#x}]")

    sdam_offset = int(stage0["sdam_offset"])
    sdam_stage_offset = int(stage0["sdam_stage_offset"])
    for label, off in (("sdam_offset", sdam_offset), ("sdam_stage_offset", sdam_stage_offset)):
        if not (0x45 <= off <= 0x7E):
            raise ValueError(f"{label}={off:#x} must lie in 0x45..0x7e")
        if any(b in SDAM_RESERVED for b in (off, off + 1)):
            raise ValueError(f"{label}={off:#x}..{off + 1:#x} overlaps reserved PMK8550 SDAM2 cell")
    if abs(sdam_offset - sdam_stage_offset) < 2:
        raise ValueError("sdam_offset and sdam_stage_offset overlap")

    chg_list = charger_bootargs if charger_bootargs is not None else stage0.get("charger_bootargs", TB322FC_STAGE0_DEFAULTS["charger_bootargs"])
    rec_list = recovery_bootargs if recovery_bootargs is not None else stage0.get("recovery_bootargs", TB322FC_STAGE0_DEFAULTS["recovery_bootargs"])
    if bootconfig_require_force_normal_boot is None:
        bc_req = bool(
            stage0.get(
                "bootconfig_require_force_normal_boot",
                TB322FC_STAGE0_DEFAULTS["bootconfig_require_force_normal_boot"],
            )
        )
    else:
        bc_req = bool(bootconfig_require_force_normal_boot)
    stage0_flags = STAGE0_META_FLAG_BC_REQUIRE_FORCE_NORMAL_BOOT if bc_req else 0

    return {
        "kernel_load": int(stage0.get("kernel_load", TB322FC_STAGE0_DEFAULTS["kernel_load"])),
        "initrd_top": int(stage0.get("initrd_top", TB322FC_STAGE0_DEFAULTS["initrd_top"])),
        "dtb_window": int(stage0.get("dtb_window", TB322FC_STAGE0_DEFAULTS["dtb_window"])),
        "boot_bytes": int(stage0.get("boot_bytes", TB322FC_STAGE0_DEFAULTS["boot_bytes"])),
        "spmi_core": int(torch["spmi-core"]),
        "spmi_cnfg": int(torch["spmi-config"]),
        "spmi_obsv": int(torch["spmi-observer"]),
        "spmi_chnl": int(torch["spmi-channels"]),
        "mailbox_base": mailbox_base,
        "splash_base": splash_base,
        "splash_size": splash_size,
        "pon_ppid": int(inp["pon_ppid"]),
        "gpio_ppid": int(inp["gpio_ppid"]),
        "sdam_ppid": int(stage0["sdam_ppid"]),
        "sdam_offset": sdam_offset,
        "sdam_stage_offset": sdam_stage_offset,
        "stage0_flags": stage0_flags,
        "sdam_of_suffix": str(stage0.get("sdam_of_suffix", TB322FC_STAGE0_DEFAULTS["sdam_of_suffix"])),
        "sdam_header_offset": int(stage0.get("sdam_header_offset", TB322FC_STAGE0_DEFAULTS["sdam_header_offset"])),
        "sdam_header_value": int(stage0.get("sdam_header_value", TB322FC_STAGE0_DEFAULTS["sdam_header_value"])),
        "pon_power_bit": int(inp["pon_power_bit"]),
        "pon_vol_up_bit": int(inp["pon_vol_up_bit"]),
        "pon_vol_down_bit": int(inp["pon_vol_down_bit"]),
        "gpio_vol_up_bit": int(inp["gpio_vol_up_bit"]),
        "gpio_vol_down_bit": int(inp["gpio_vol_down_bit"]),
        "charger_args": _encode_bootarg_tokens(list(chg_list), "charger_bootargs"),
        "recovery_args": _encode_bootarg_tokens(list(rec_list), "recovery_bootargs"),
    }


def check_bootshim_elden_ramoops(shim_bytes: bytes) -> None:
    """Enforce Pitfall #71: block OnePlus erhai ramoops and require TB322FC 0xC2000000."""
    fvh_pos = shim_bytes.find(b"_FVH")
    head = shim_bytes[: max(0, fvh_pos - 40)] if fvh_pos >= 40 else shim_bytes[: min(len(shim_bytes), 32768)]
    if ERHAI_RAMOOPS_BASE_U64 in head or ERHAI_RAMOOPS_CONSOLE_U64 in head:
        raise ValueError(
            "PITFALL #71 BLOCKED: BootShim embeds OnePlus erhai ramoops (0xAFFF00000/0xAFFFA0000) "
            "instead of TB322FC elden 0xC2000000!"
        )
    if ELDEN_RAMOOPS_BASE_U64 not in head:
        raise ValueError(
            "PITFALL #71 BLOCKED: BootShim is missing TB322FC elden ramoops 0xC2000000!"
        )


def load_prebuilt_boot_archive(archive_path: Path) -> dict[str, bytes]:
    """Extract stage0.bin, esp-shim.bin, erhai-esp.fd, UniXNU.efi, Ext4Dxe.efi from elden-prebuilt-boot.tar.zst."""
    try:
        from compression import zstd
    except ImportError:
        raw_tar = subprocess.check_output(["zstd", "-dc", str(archive_path)])
    else:
        raw_tar = zstd.decompress(archive_path.read_bytes())
    members: dict[str, bytes] = {}
    with tarfile.open(fileobj=io.BytesIO(raw_tar), mode="r:") as tf:
        for m in tf.getmembers():
            if m.isfile():
                fobj = tf.extractfile(m)
                if fobj is not None:
                    members[m.name] = fobj.read()
    for req in ("stage0.bin", "erhai-esp.fd", "boot-inputs/esp-shim.bin", "UniXNU.efi"):
        if req not in members:
            raise ValueError(f"{archive_path}: missing required member '{req}'")
    return members


def compose_bootshim_uefi(esp_shim_bytes: bytes, esp_fd_bytes: bytes) -> bytes:
    """Concatenate esp-shim.bin + erhai-esp.fd and verify ARM64 Image header & Pitfall #71."""
    combined = esp_shim_bytes + esp_fd_bytes
    if len(combined) < 64 or combined[56:60] != b"ARMd":
        raise ValueError("Composed BootShim+UEFI does not carry an ARM64 'ARMd' header")
    img_sz = struct.unpack_from("<Q", combined, 16)[0]
    if img_sz != len(combined):
        # Changing the header cannot change the FD copy length compiled into BootShim.
        raise ValueError(f"BootShim IMAGE_BYTES={img_sz} differs from shim + FD size {len(combined)} (Pitfall #77)")
    check_bootshim_elden_ramoops(combined)
    return combined


def extract_bootshim_from_uefi_input(data: bytes) -> bytes:
    """Accept raw ARM64 BootShim+FD, Android v2, or Android v4 (optionally AVB-sealed) UEFI image."""
    body = strip_avb_footer_if_present(data)["body"]
    if len(body) >= PAGE and body[:8] == b"ANDROID!":
        hv = _u32(body, 40)
        ksz = _u32(body, 8)
        if hv not in (2, 4) or ksz == 0 or PAGE + ksz > len(body):
            raise ValueError(f"Unsupported Android UEFI container header_version={hv}, kernel_size={ksz}")
        kernel = body[PAGE : PAGE + ksz]
        if kernel[:2] == b"\x1f\x8b":
            kernel = zlib.decompress(kernel, wbits=31)
        unhooked = try_unhook_kernel(kernel)
        shim = unhooked["shim"] if unhooked else kernel
    else:
        unhooked = try_unhook_kernel(body)
        shim = unhooked["shim"] if unhooked else body
    if len(shim) < 64 or shim[56:60] != b"ARMd":
        raise ValueError("UEFI BootShim payload is missing ARM64 'ARMd' header")
    check_bootshim_elden_ramoops(shim)
    return shim


def validate_stage0_template(stage0: bytes) -> int:
    if not (STAGE0_META_BYTES + STAGE0_STACK_BYTES < len(stage0) <= STAGE0_LIMIT) or len(stage0) % 4 != 0:
        raise ValueError(f"Invalid stage0.bin length ({len(stage0)} B)")
    pos = stage0.find(STAGE0_META_MAGIC)
    if pos < 0 or stage0.find(STAGE0_META_MAGIC, pos + 1) >= 0:
        raise ValueError("stage0.bin must contain STAGE0-META-V1 marker exactly once")
    if pos % 16 != 0:
        raise ValueError(f"stage0.bin STAGE0-META-V1 at {pos} is not 16-byte aligned")
    if pos + STAGE0_META_BYTES + STAGE0_STACK_BYTES > len(stage0):
        raise ValueError("stage0.bin metadata/stack extends past EOF")
    if any(stage0[pos + 16 : pos + STAGE0_META_BYTES]):
        raise ValueError("stage0.bin template metadata is already populated")
    stack_off = pos + STAGE0_META_BYTES
    if any(stage0[stack_off : stack_off + STAGE0_STACK_BYTES]):
        raise ValueError("stage0.bin stack region is non-zero")
    return pos


def stage0_supports_bootconfig(stage0: bytes) -> bool:
    """Verify a stage0.bin template includes Pitfall #156 GKI v4 bootconfig/flags support."""
    pos = validate_stage0_template(stage0)
    if hashlib.sha256(stage0).hexdigest() in LEGACY_STAGE0_NO_BOOTCONFIG_SHA256:
        return False
    code_regions = (
        stage0[:pos],
        stage0[pos + STAGE0_META_BYTES + STAGE0_STACK_BYTES :],
    )
    for region in code_regions:
        usable = len(region) - (len(region) % 4)
        for off in range(0, usable, 4):
            insn = struct.unpack_from("<I", region, off)[0]
            if (insn & _ARM64_LDRB_IMM_0x85_MASK) == _ARM64_LDRB_IMM_0x85_OP:
                return True
    return False


def recovery_header_has_no_kernel(hdr: bytes) -> bool:
    """Return True when a GKI v4 recovery partition header carries no kernel (stock TB322FC)."""
    if len(hdr) >= 44 and hdr[:8] == b"ANDROID!":
        kernel_size = struct.unpack_from("<I", hdr, 8)[0]
        header_version = struct.unpack_from("<I", hdr, 40)[0]
        if header_version >= 3 and kernel_size > 0:
            return False
    return True


def inspect_stage0_recovery_status(
    data: bytes,
    *,
    board_toml: Path = DEFAULT_BOARD_TOML,
    gop_toml: Path | None = None,
    recovery_has_no_kernel: bool | None = None,
) -> dict:
    """Classify whether a TB322FC boot image carries legacy pre-Pitfall-#156 Stage 0 metadata."""
    info = inspect_elden_boot_image(data, board_toml=board_toml, gop_toml=gop_toml)
    meta = info.get("stage0_meta") or {}
    flags = meta.get("stage0_flags") if info.get("stage0_present") else None
    charger_tokens = str(meta.get("charger_args") or "").split() if info.get("stage0_present") else []
    has_bc_flag = bool(isinstance(flags, int) and (flags & STAGE0_META_FLAG_BC_REQUIRE_FORCE_NORMAL_BOOT))
    has_ufsffu = "ufsffu.boot_mode=charger" in charger_tokens

    legacy = False
    if info.get("stage0_present") and info.get("have_android"):
        if recovery_has_no_kernel is False:
            legacy = has_bc_flag or (not has_ufsffu)
        else:
            legacy = (not has_bc_flag) or (not has_ufsffu)

    info["stage0_flags"] = flags
    info["has_bootconfig_flag"] = has_bc_flag
    info["has_ufsffu_charger_arg"] = has_ufsffu
    info["recovery_has_no_kernel"] = recovery_has_no_kernel
    info["legacy_recovery_stage0"] = legacy
    return info


def strip_avb_footer_if_present(data: bytes) -> dict:
    """Parse minimal AVB v1.0 footer metadata if present and return raw payload slice."""
    if len(data) < 64 or data[-64:-60] != b"AVBf":
        return {"avb": None, "body": data}
    f_maj, f_min, orig_size, vb_off, vb_len = struct.unpack_from(">IIQQQ", data[-64:], 4)
    if (f_maj, f_min) != (1, 0) or not (0 < orig_size <= vb_off and vb_off + vb_len <= len(data) - 64):
        raise ValueError("Corrupt AVB v1.0 footer bounds")
    vb = data[vb_off : vb_off + vb_len]
    if vb[:4] != b"AVB0":
        raise ValueError("AVB footer points to missing AVB0 header")
    auth_sz, aux_sz = struct.unpack_from(">QQ", vb, 12)
    alg = struct.unpack_from(">I", vb, 28)[0]
    desc_off, desc_len = struct.unpack_from(">QQ", vb, 96)
    rb = struct.unpack_from(">Q", vb, 112)[0]
    flags, loc = struct.unpack_from(">II", vb, 120)
    aux = vb[256 + auth_sz : 256 + auth_sz + aux_sz]
    desc = aux[desc_off : desc_off + desc_len]
    props: dict[str, str] = {}
    cur = 0
    while cur + 16 <= len(desc):
        tag, flen = struct.unpack_from(">QQ", desc, cur)
        if flen % 8 != 0 or cur + 16 + flen > len(desc):
            break
        d = desc[cur : cur + 16 + flen]
        if tag == 0 and len(d) >= 32:
            kl, vl = struct.unpack_from(">QQ", d, 16)
            k = d[32 : 32 + kl].decode("utf-8", "replace")
            v = d[32 + kl + 1 : 32 + kl + 1 + vl].decode("utf-8", "replace")
            props[k] = v
        cur += 16 + flen
    return {
        "avb": {
            "original_size": orig_size,
            "partition_size": len(data),
            "algorithm": alg,
            "rollback_index": rb,
            "flags": flags,
            "location": loc,
            "props": props,
        },
        "body": data[:orig_size],
    }


def try_unhook_kernel(kernel: bytes) -> dict | None:
    """If kernel carries Stage 0, validate metadata and restore original Android kernel (if any)."""
    pos = kernel.find(STAGE0_META_MAGIC)
    if pos < 0:
        return None
    if kernel.find(STAGE0_META_MAGIC, pos + 1) >= 0:
        raise ValueError("Corrupt Stage 0 image: duplicate STAGE0-META-V1 markers")
    if len(kernel) < pos + STAGE0_META_BYTES or len(kernel) < 64 or kernel[56:60] != b"ARMd":
        raise ValueError("Corrupt Stage 0 ARM64 header")
    fields = META_TAIL.unpack_from(kernel, pos + 16)
    (
        stage0_off,
        orig_code1,
        have_android,
        uefi_off,
        uefi_size,
        orig_img_size,
        orig_kern_size,
        spmi_core,
        spmi_cnfg,
        spmi_obsv,
        mailbox_base,
        splash_base,
        splash_size,
        spmi_chnl,
        pon_ppid,
        gpio_ppid,
        sdam_ppid,
        sdam_offset,
        pon_power_bit,
        pon_vol_up_bit,
        pon_vol_down_bit,
        gpio_vol_up_bit,
        gpio_vol_down_bit,
        sdam_stage_offset,
        stage0_flags,
        charger_args,
        recovery_args,
    ) = fields

    code1 = _u32(kernel, 4)
    if (code1 >> 26) != 0b000101 or 4 + ((code1 & 0x03FFFFFF) << 2) != stage0_off:
        raise ValueError("Stage 0 hooked kernel code1 does not branch to stage0_offset")
    if not (stage0_off <= pos and uefi_size > 0 and uefi_off + uefi_size <= len(kernel)):
        raise ValueError("Stage 0 / UEFI offset bounds invalid")

    shim = bytes(kernel[uefi_off : uefi_off + uefi_size])
    orig_kernel: bytes | None = None
    if have_android:
        if not (64 <= orig_kern_size <= orig_img_size <= stage0_off):
            raise ValueError("Invalid original Android kernel bounds in STAGE0-META-V1")
        if any(kernel[orig_kern_size:stage0_off]):
            raise ValueError("Non-zero padding between original Android kernel and Stage 0")
        restored = bytearray(kernel[:orig_kern_size])
        struct.pack_into("<I", restored, 4, orig_code1)
        struct.pack_into("<Q", restored, 16, orig_img_size)
        orig_kernel = bytes(restored)

    return {
        "have_android": int(have_android),
        "stage0_offset": stage0_off,
        "uefi_offset": uefi_off,
        "uefi_size": uefi_size,
        "orig_image_size": orig_img_size,
        "orig_kernel_size": orig_kern_size,
        "orig_code1": orig_code1,
        "orig_kernel": orig_kernel,
        "shim": shim,
        "meta": {
            "spmi_core": spmi_core,
            "spmi_cnfg": spmi_cnfg,
            "spmi_obsv": spmi_obsv,
            "spmi_chnl": spmi_chnl,
            "mailbox_base": mailbox_base,
            "splash_base": splash_base,
            "splash_size": splash_size,
            "pon_ppid": pon_ppid,
            "gpio_ppid": gpio_ppid,
            "sdam_ppid": sdam_ppid,
            "sdam_offset": sdam_offset,
            "sdam_stage_offset": sdam_stage_offset,
            "stage0_flags": stage0_flags,
            "pon_power_bit": pon_power_bit,
            "pon_vol_up_bit": pon_vol_up_bit,
            "pon_vol_down_bit": pon_vol_down_bit,
            "gpio_vol_up_bit": gpio_vol_up_bit,
            "gpio_vol_down_bit": gpio_vol_down_bit,
            "charger_args": charger_args.rstrip(b"\x00").decode("ascii", "replace"),
            "recovery_args": recovery_args.rstrip(b"\x00").decode("ascii", "replace"),
        },
    }


def _pack_stage0_meta(
    stage0: bytes,
    meta_pos: int,
    board: dict,
    *,
    stage0_off: int,
    orig_code1: int,
    have_android: int,
    uefi_off: int,
    uefi_size: int,
    orig_img_size: int,
    orig_kern_size: int,
) -> bytes:
    buf = bytearray(stage0)
    META_TAIL.pack_into(
        buf,
        meta_pos + 16,
        stage0_off,
        orig_code1,
        have_android,
        uefi_off,
        uefi_size,
        orig_img_size,
        orig_kern_size,
        board["spmi_core"],
        board["spmi_cnfg"],
        board["spmi_obsv"],
        board["mailbox_base"],
        board["splash_base"],
        board["splash_size"],
        board["spmi_chnl"],
        board["pon_ppid"],
        board["gpio_ppid"],
        board["sdam_ppid"],
        board["sdam_offset"],
        board["pon_power_bit"],
        board["pon_vol_up_bit"],
        board["pon_vol_down_bit"],
        board["gpio_vol_up_bit"],
        board["gpio_vol_down_bit"],
        board["sdam_stage_offset"],
        board.get("stage0_flags", 0),
        board["charger_args"],
        board["recovery_args"],
    )
    return bytes(buf)


def _write_gki_v4(kernel: bytes, ramdisk: bytes = b"", header_template: bytes | None = None) -> bytes:
    """Wrap kernel (+ optional ramdisk) in strict TB322FC GKI v4 container (zero embedded DTB)."""
    if header_template is not None:
        hdr = bytearray(header_template[:V4_HEADER_BYTES])
        struct.pack_into("<I", hdr, 8, len(kernel))
        struct.pack_into("<I", hdr, 12, len(ramdisk))
        struct.pack_into("<I", hdr, V4_HEADER_BYTES - 4, 0)  # Clear GKI signature_size
        page0 = bytes(hdr).ljust(PAGE, b"\x00")
    else:
        hdr = bytearray(PAGE)
        struct.pack_into("<8sIIII16sI", hdr, 0, b"ANDROID!", len(kernel), len(ramdisk), 0, V4_HEADER_BYTES, b"\x00" * 16, 4)
        page0 = bytes(hdr)
    out = bytearray(page0)
    for sec in (kernel, ramdisk):
        if sec:
            out += sec + b"\x00" * ((-len(sec)) % PAGE)
    return bytes(out)


def _seal_avb_none(payload: bytes, *, capacity: int, props: dict[str, str], rollback_index: int = 0) -> bytes:
    """Pure-Python deterministic AVB v1.0 SHA-256 hash footer (algorithm=NONE, for Route 2 Unlocked BL)."""
    orig_size = len(payload)
    vb_off = _align(orig_size, PAGE)
    salt_seed = bytearray(b"elden-multiboot-avb-none\x00boot\x00") + hashlib.sha256(payload).digest()
    for k in sorted(props):
        salt_seed += k.encode("utf-8") + b"\x00" + props[k].encode("utf-8") + b"\x00"
    salt = hashlib.sha256(salt_seed).digest()

    pb = b"boot"
    digest = hashlib.sha256(salt + payload).digest()
    alg_field = b"sha256".ljust(32, b"\x00")
    inner = struct.pack(">Q32sIIII60s", orig_size, alg_field, len(pb), len(salt), len(digest), 0, b"\x00" * 60)
    hbody = inner + pb + salt + digest
    hbody += b"\x00" * ((-len(hbody)) % 8)
    desc_blob = struct.pack(">QQ", 2, len(hbody)) + hbody

    for k in sorted(props):
        kb, vb = k.encode("utf-8"), props[k].encode("utf-8")
        pbody = struct.pack(">QQ", len(kb), len(vb)) + kb + b"\x00" + vb + b"\x00"
        pbody += b"\x00" * ((-len(pbody)) % 8)
        desc_blob += struct.pack(">QQ", 0, len(pbody)) + pbody

    aux_sz = _align(len(desc_blob), 64)
    aux = desc_blob.ljust(aux_sz, b"\x00")
    release = b"elden-multiboot 1.0".ljust(48, b"\x00")
    header = struct.pack(
        ">4sIIQQIQQQQQQQQQQQII48s80s",
        b"AVB0", 1, 0,
        0, aux_sz, 0,  # auth_sz=0, algorithm=NONE(0)
        0, 0, 0, 0,
        0, 0, 0, 0,
        0, len(desc_blob),
        rollback_index, 0, 0,
        release, b"\x00" * 80,
    )
    assert len(header) == 256
    vbmeta_blob = header + aux
    if vb_off + len(vbmeta_blob) + 64 > capacity:
        raise ValueError(f"Hooked payload ({orig_size} B) exceeds {capacity} B boot_a capacity")

    footer = struct.pack(">4sIIQQQ28s", b"AVBf", 1, 0, orig_size, vb_off, len(vbmeta_blob), b"\x00" * 28)
    out = bytearray(capacity)
    out[:orig_size] = payload
    out[vb_off : vb_off + len(vbmeta_blob)] = vbmeta_blob
    out[-64:] = footer
    return bytes(out)


def _load_sign_module(sign_script: Path = DEFAULT_SIGN_SCRIPT):
    spec = importlib.util.spec_from_file_location("elden_sign_boot_mod", sign_script)
    if not spec or not spec.loader:
        raise RuntimeError(f"Cannot load {sign_script}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules["elden_sign_boot_mod"] = mod
    spec.loader.exec_module(mod)
    return mod


def build_multiboot_boot_a(
    *,
    stage0_bytes: bytes,
    bootshim_uefi_bytes: bytes,
    out_path: Path,
    android_boot_path: Path | None = None,
    board_toml: Path = DEFAULT_BOARD_TOML,
    gop_toml: Path | None = None,
    avb_key_path: Path | None = None,
    reference_boot_path: Path | None = None,
    match_reference_rollback: bool = True,
    unsigned_avb: bool = False,
    raw_only: bool = False,
    charger_bootargs: list[str] | None = None,
    recovery_bootargs: list[str] | None = None,
    bootconfig_require_force_normal_boot: bool | None = None,
) -> dict:
    """Build TB322FC GKI v4 Stage 0 + BootShim/UEFI boot_a (with or without Android kernel)."""
    if sum(bool(x) for x in (avb_key_path is not None, unsigned_avb, raw_only)) != 1:
        raise ValueError("Specify exactly one sealing mode: avb_key_path (Route 1 locked BL), unsigned_avb (Route 2), or raw_only")

    board = load_elden_stage0_board(
        board_toml,
        gop_toml,
        charger_bootargs=charger_bootargs,
        recovery_bootargs=recovery_bootargs,
        bootconfig_require_force_normal_boot=bootconfig_require_force_normal_boot,
    )
    meta_pos = validate_stage0_template(stage0_bytes)
    shim = extract_bootshim_from_uefi_input(bootshim_uefi_bytes)
    capacity = board["boot_bytes"]

    avb_ref_meta = None
    if android_boot_path is not None:
        raw_android = android_boot_path.read_bytes()
        stripped = strip_avb_footer_if_present(raw_android)
        avb_ref_meta = stripped["avb"]
        body = stripped["body"]
        if len(body) < PAGE or body[:8] != b"ANDROID!" or _u32(body, 40) != 4:
            raise ValueError(f"{android_boot_path}: expected Android GKI v4 boot_a image")
        ksz, rsz, _osv, hsz = struct.unpack_from("<4I", body, 8)
        if hsz != V4_HEADER_BYTES:
            raise ValueError(f"{android_boot_path}: expected v4 header_size={V4_HEADER_BYTES}, got {hsz}")
        kernel = bytes(body[PAGE : PAGE + ksz])
        if kernel[:2] == b"\x1f\x8b":
            kernel = zlib.decompress(kernel, wbits=31)
        unhooked = try_unhook_kernel(kernel)
        if unhooked is not None:
            if not unhooked["have_android"] or unhooked["orig_kernel"] is None:
                raise ValueError(f"{android_boot_path}: cannot hook --android onto a no-Android Stage 0 image")
            kernel = unhooked["orig_kernel"]
        if len(kernel) < 64 or kernel[56:60] != b"ARMd":
            raise ValueError(f"{android_boot_path}: Android kernel is not an uncompressed ARM64 Image")
        orig_code1, _text_off, orig_img_size, flags = struct.unpack_from("<IQQQ", kernel, 4)
        if (flags & 1) != 0 or orig_img_size < len(kernel) or (orig_code1 >> 26) != 0b000101:
            raise ValueError(f"{android_boot_path}: invalid ARM64 Android kernel header/branch")
        ramdisk_off = PAGE + _align(ksz)
        ramdisk = bytes(body[ramdisk_off : ramdisk_off + rsz])

        stage0_off = _align(orig_img_size, PAGE)
        if stage0_off - 4 >= BRANCH_LIMIT:
            raise ValueError("Stage 0 placement exceeds ARM64 128 MiB unconditional branch range")
        uefi_off = _align(stage0_off + len(stage0_bytes), SHIM_ALIGN)
        end = uefi_off + len(shim)
        total_img_size = _align(end, PAGE)
        window_limit = board["initrd_top"] - board["dtb_window"] - _align(len(ramdisk), PAGE)
        if board["kernel_load"] + total_img_size > window_limit:
            raise ValueError(f"Combined Android+UEFI image ({total_img_size:#x}) overflows ABL load window")

        populated = _pack_stage0_meta(
            stage0_bytes,
            meta_pos,
            board,
            stage0_off=stage0_off,
            orig_code1=orig_code1,
            have_android=1,
            uefi_off=uefi_off,
            uefi_size=len(shim),
            orig_img_size=orig_img_size,
            orig_kern_size=len(kernel),
        )
        combined = bytearray(end)
        combined[: len(kernel)] = kernel
        combined[stage0_off : stage0_off + len(populated)] = populated
        combined[uefi_off:end] = shim
        struct.pack_into("<I", combined, 4, 0x14000000 | ((stage0_off - 4) >> 2))
        struct.pack_into("<Q", combined, 16, total_img_size)
        raw_v4 = _write_gki_v4(bytes(combined), ramdisk, header_template=body[:V4_HEADER_BYTES])
    else:
        stage0_off = PAGE
        uefi_off = _align(stage0_off + len(stage0_bytes), SHIM_ALIGN)
        end = uefi_off + len(shim)
        total_img_size = _align(end, PAGE)
        if board["kernel_load"] + total_img_size > board["initrd_top"] - board["dtb_window"]:
            raise ValueError("Standalone Stage 0+UEFI image overflows ABL load window")
        populated = _pack_stage0_meta(
            stage0_bytes,
            meta_pos,
            board,
            stage0_off=stage0_off,
            orig_code1=0,
            have_android=0,
            uefi_off=uefi_off,
            uefi_size=len(shim),
            orig_img_size=0,
            orig_kern_size=0,
        )
        combined = bytearray(end)
        struct.pack_into("<IIQQQ", combined, 0, 0xD503201F, 0x14000000 | ((stage0_off - 4) >> 2), 0, total_img_size, 0x8)
        combined[56:60] = b"ARMd"
        combined[stage0_off : stage0_off + len(populated)] = populated
        combined[uefi_off:end] = shim
        raw_v4 = _write_gki_v4(bytes(combined))

    if raw_only or unsigned_avb:
        # Signed outputs pass the same checks inside sign_boot.
        issues = _load_sign_module().check_elden_boot_shim_payload(raw_v4)
        if issues:
            raise ValueError(issues[0]["message"])

    out_path.parent.mkdir(parents=True, exist_ok=True)
    if raw_only:
        out_path.write_bytes(raw_v4)
        sealing = "raw_gki_v4"
    elif unsigned_avb:
        ref_meta = avb_ref_meta
        if ref_meta is None and reference_boot_path is not None:
            ref_meta = strip_avb_footer_if_present(reference_boot_path.read_bytes())["avb"]
        props = dict(ref_meta["props"]) if ref_meta else {}
        rb = int(ref_meta["rollback_index"]) if (ref_meta and match_reference_rollback) else 0
        sealed = _seal_avb_none(raw_v4, capacity=capacity, props=props, rollback_index=rb)
        out_path.write_bytes(sealed)
        sealing = "avb_none_unlocked_bl"
    else:
        ref = reference_boot_path or android_boot_path
        if ref is None:
            raise ValueError("Route 1 locked-BL signing requires --reference-boot (or --android stock boot_a.img)")
        sign_mod = _load_sign_module()
        with tempfile.TemporaryDirectory(prefix="elden-multiboot-sign-") as td:
            raw_tmp = Path(td) / "hooked-v4-raw.img"
            raw_tmp.write_bytes(raw_v4)
            sign_mod.sign_boot(
                raw_path=raw_tmp,
                out_path=out_path,
                key_path=avb_key_path,
                ref_path=ref,
                match_reference_rollback=match_reference_rollback,
            )
        sealing = "avb_rsa4096_locked_bl"

    report = inspect_elden_boot_image(out_path.read_bytes(), board_toml=board_toml, gop_toml=gop_toml)
    report["output"] = str(out_path)
    report["sealing_mode"] = sealing
    if not report["passed"]:
        raise ValueError(f"Generated boot_a failed self-inspection: {report['errors']}")
    return report


def inspect_elden_boot_image(
    data: bytes,
    *,
    board_toml: Path = DEFAULT_BOARD_TOML,
    gop_toml: Path | None = None,
) -> dict:
    """Inspect a raw or AVB-sealed TB322FC Stage 0 boot_a image against all hardware invariants."""
    errors: list[str] = []
    warnings: list[str] = []
    board = load_elden_stage0_board(board_toml, gop_toml)
    stripped = strip_avb_footer_if_present(data)
    avb = stripped["avb"]
    body = stripped["body"]

    info: dict = {
        "total_bytes": len(data),
        "payload_bytes": len(body),
        "headroom_bytes": max(0, PARTITION_BYTES - len(body)),
        "sha256": hashlib.sha256(data).hexdigest(),
        "boot_header_version": None,
        "has_avb_footer": avb is not None,
        "avb": avb,
        "stage0_present": False,
        "have_android": False,
        "stage0_meta": None,
        "errors": errors,
        "warnings": warnings,
        "passed": False,
    }

    if len(body) < PAGE or body[:8] != b"ANDROID!":
        errors.append("Not an Android boot image (missing ANDROID! magic)")
        return info

    hv = _u32(body, 40)
    ksz, rsz, _osv, hsz = struct.unpack_from("<4I", body, 8)
    info["boot_header_version"] = hv
    if hv != 4 or hsz != V4_HEADER_BYTES:
        errors.append(f"Expected TB322FC GKI v4 (hv=4, hsz={V4_HEADER_BYTES}), got hv={hv}, hsz={hsz} (Pitfall #70)")
        return info
    if PAGE + ksz > len(body):
        errors.append(f"Truncated kernel payload ({ksz} B)")
        return info

    kernel = bytes(body[PAGE : PAGE + ksz])
    if kernel[:2] == b"\x1f\x8b":
        kernel = zlib.decompress(kernel, wbits=31)

    try:
        unhooked = try_unhook_kernel(kernel)
    except ValueError as exc:
        errors.append(str(exc))
        return info

    if unhooked is None:
        warnings.append("Image does not carry Stage 0 (plain Android or raw UEFI boot_a)")
        if b"_FVH" in kernel or b"UEFI SHIM armed" in kernel:
            try:
                check_bootshim_elden_ramoops(kernel)
            except ValueError as exc:
                errors.append(str(exc))
        info["passed"] = len(errors) == 0
        return info

    info["stage0_present"] = True
    info["have_android"] = bool(unhooked["have_android"])
    info["stage0_offset"] = unhooked["stage0_offset"]
    info["uefi_offset"] = unhooked["uefi_offset"]
    info["uefi_size"] = unhooked["uefi_size"]
    info["orig_kernel_size"] = unhooked["orig_kernel_size"]
    info["stage0_meta"] = unhooked["meta"]

    try:
        check_bootshim_elden_ramoops(unhooked["shim"])
    except ValueError as exc:
        errors.append(str(exc))

    # Cross-check STAGE0-META-V1 addresses against TB322FC boards/elden/board.toml
    m = unhooked["meta"]
    for key in (
        "spmi_core",
        "spmi_cnfg",
        "spmi_obsv",
        "spmi_chnl",
        "mailbox_base",
        "splash_base",
        "splash_size",
        "pon_ppid",
        "gpio_ppid",
        "sdam_ppid",
        "sdam_offset",
        "sdam_stage_offset",
    ):
        if m[key] != board[key]:
            errors.append(f"STAGE0-META-V1.{key}={m[key]:#x} != TB322FC board.toml {board[key]:#x}")

    if avb is not None:
        if len(data) != PARTITION_BYTES:
            errors.append(f"AVB-sealed boot_a size {len(data)} != {PARTITION_BYTES} B (96 MiB)")
        if avb["flags"] != 0 or avb["location"] != 0:
            errors.append(f"Refusing non-zero AVB flags={avb['flags']} / location={avb['location']}")
        if avb["algorithm"] == 0:
            warnings.append("Sealed with AVB algorithm=NONE (Route 2 Unlocked BL only; sign with --avb-key for Route 1 Locked BL)")

    info["passed"] = len(errors) == 0
    return info
