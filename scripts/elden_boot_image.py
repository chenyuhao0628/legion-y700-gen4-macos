# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Identify boot contents and pack/extract AVB-bound embedded Android kernel seeds."""
from __future__ import annotations

import hashlib
import lzma
import os
from pathlib import Path
import re
import struct
import zlib

BOOT_PARTITION_BYTES = 100_663_296
GKI_V4_PAGE_SIZE = 4096
GKI_V4_HEADER_BYTES = 1584
GKI_V4_CMDLINE_OFFSET = 44
GKI_V4_CMDLINE_SIZE = 1536
AVB_FOOTER_SIZE = 64

ANDROID_SEED_MAGIC = b"ELDENSD1"
ANDROID_SEED_VERSION = 1
ANDROID_SEED_CODEC_ZLIB = 1
ANDROID_SEED_CODEC_LZMA = 2
ANDROID_SEED_HEADER_FMT = "<8sIIIIII32s"
ANDROID_SEED_HEADER_SIZE = struct.calcsize(ANDROID_SEED_HEADER_FMT)
ANDROID_SEED_VBMETA_RESERVE = 65_536
ANDROID_SEED_CMDLINE_RE = re.compile(
    r"(?:^|\s)elden\.seed=v1:([ab]):(\d+):(\d+):([0-9a-f]{64})(?=\s|$)"
)


def _align_up(size: int, align: int = GKI_V4_PAGE_SIZE) -> int:
    return ((size + align - 1) // align) * align


def boot_image_kind(path: Path) -> str:
    """Classify the declared kernel, excluding partition padding and AVB metadata."""
    with path.open("rb") as stream:
        header = stream.read(4096)
        if len(header) != 4096 or header[:8] != b"ANDROID!":
            return "invalid"
        if b"erhai.installer=1" in header[44:1580]:
            return "elden_installer"
        size = struct.unpack_from("<I", header, 8)[0]
        if not 0 < size <= BOOT_PARTITION_BYTES - len(header):
            return "invalid"
        kernel = stream.read(size)
    if len(kernel) != size:
        return "invalid"
    if kernel.startswith(b"\x1f\x8b"):
        try:
            kernel = zlib.decompress(kernel, wbits=31)
        except zlib.error:
            return "invalid"
    if b"erhai.installer=1" in kernel or b"-elden-inst" in kernel:
        return "elden_installer"
    if struct.unpack_from("<I", header, 40)[0] != 4 or struct.unpack_from("<I", header, 20)[0] != 1584:
        return "invalid"
    if kernel[56:60] != b"ARMd":
        return "invalid"
    from multiboot.boot_hook_elden import try_unhook_kernel

    try:
        hooked = try_unhook_kernel(kernel)
    except ValueError:
        return "invalid"
    if hooked is not None:
        return "multiboot_with_android" if hooked["have_android"] else "macos_single_uefi"
    if b"UEFI SHIM armed" in kernel or b"_FVH" in kernel[:2 << 20]:
        return "macos_single_uefi"
    return "stock_android"


def _classify_gki_v4_bytes(blob: bytes) -> str:
    if len(blob) < GKI_V4_PAGE_SIZE or blob[:8] != b"ANDROID!":
        return "invalid"
    header = blob[:GKI_V4_PAGE_SIZE]
    if b"erhai.installer=1" in header[44:1580]:
        return "elden_installer"
    ksz = struct.unpack_from("<I", header, 8)[0]
    if not 0 < ksz <= BOOT_PARTITION_BYTES - GKI_V4_PAGE_SIZE or GKI_V4_PAGE_SIZE + ksz > len(blob):
        return "invalid"
    kernel = blob[GKI_V4_PAGE_SIZE : GKI_V4_PAGE_SIZE + ksz]
    if kernel.startswith(b"\x1f\x8b"):
        try:
            kernel = zlib.decompress(kernel, wbits=31)
        except zlib.error:
            return "invalid"
    if b"erhai.installer=1" in kernel or b"-elden-inst" in kernel:
        return "elden_installer"
    if struct.unpack_from("<I", header, 40)[0] != 4 or struct.unpack_from("<I", header, 20)[0] != GKI_V4_HEADER_BYTES:
        return "invalid"
    if len(kernel) < 64 or kernel[56:60] != b"ARMd":
        return "invalid"
    from multiboot.boot_hook_elden import try_unhook_kernel

    try:
        hooked = try_unhook_kernel(kernel)
    except ValueError:
        return "invalid"
    if hooked is not None:
        return "multiboot_with_android" if hooked["have_android"] else "macos_single_uefi"
    if b"UEFI SHIM armed" in kernel or b"_FVH" in kernel[:2 << 20]:
        return "macos_single_uefi"
    return "stock_android"


def extract_stock_android_gki_v4_payload(path: Path) -> bytes | None:
    """Extract a clean GKI v4 stock Android boot payload (without AVB padding or Stage 0 hook)."""
    kind = boot_image_kind(path)
    if kind not in ("stock_android", "multiboot_with_android"):
        return None
    with path.open("rb") as stream:
        header = bytearray(stream.read(GKI_V4_PAGE_SIZE))
        if len(header) != GKI_V4_PAGE_SIZE or header[:8] != b"ANDROID!":
            return None
        ksz, rsz, os_ver, hsz = struct.unpack_from("<4I", header, 8)
        hv = struct.unpack_from("<I", header, 40)[0]
        if hv != 4 or hsz != GKI_V4_HEADER_BYTES or ksz == 0:
            return None
        kernel_padded = stream.read(_align_up(ksz))
        if len(kernel_padded) < ksz:
            return None
        ramdisk_padded = stream.read(_align_up(rsz)) if rsz > 0 else b""
        if len(ramdisk_padded) < rsz:
            return None

    if kind == "stock_android":
        payload = bytes(header) + kernel_padded + ramdisk_padded
    else:
        raw_kernel = kernel_padded[:ksz]
        if raw_kernel.startswith(b"\x1f\x8b"):
            raw_kernel = zlib.decompress(raw_kernel, wbits=31)
        from multiboot.boot_hook_elden import try_unhook_kernel

        hooked = try_unhook_kernel(raw_kernel)
        if not hooked or not hooked.get("have_android") or not hooked.get("orig_kernel"):
            return None
        orig_kernel = bytes(hooked["orig_kernel"])
        new_hdr = bytearray(GKI_V4_PAGE_SIZE)
        new_hdr[:GKI_V4_HEADER_BYTES] = header[:GKI_V4_HEADER_BYTES]
        struct.pack_into("<8sIIII", new_hdr, 0, b"ANDROID!", len(orig_kernel), rsz, os_ver, GKI_V4_HEADER_BYTES)
        struct.pack_into("<I", new_hdr, 40, 4)
        k_pad = orig_kernel + b"\x00" * (_align_up(len(orig_kernel)) - len(orig_kernel))
        payload = bytes(new_hdr) + k_pad + ramdisk_padded

    if _classify_gki_v4_bytes(payload) != "stock_android":
        return None
    return payload


def prepare_installer_with_embedded_android_seed(
    installer_payload: bytes,
    stock_boot: Path,
    slot: str,
    *,
    partition_bytes: int = BOOT_PARTITION_BYTES,
) -> tuple[bytes, dict] | None:
    """Pack stock Android kernel into an ELDENSD1 container and bind its SHA-256 into GKI v4 cmdline."""
    if slot not in ("a", "b"):
        raise ValueError(f"Unsupported Android slot {slot!r} (expected 'a' or 'b')")
    if len(installer_payload) < GKI_V4_PAGE_SIZE or installer_payload[:8] != b"ANDROID!":
        raise ValueError("Installer payload is not a valid Android boot image")
    if struct.unpack_from("<I", installer_payload, 40)[0] != 4:
        raise ValueError("Embedded Android seed requires a GKI v4 installer payload")

    stock_payload = extract_stock_android_gki_v4_payload(stock_boot)
    if stock_payload is None:
        return None

    vb_off = _align_up(len(installer_payload))
    vb_reserve = min(ANDROID_SEED_VBMETA_RESERVE, max(8192, _align_up(partition_bytes // 16)))
    seed_off = _align_up(vb_off + vb_reserve)
    max_container = partition_bytes - AVB_FOOTER_SIZE - seed_off
    if max_container <= ANDROID_SEED_HEADER_SIZE:
        raise ValueError(
            f"安装器镜像体积过大（{len(installer_payload):,} B），96 MiB 分区末尾已无空间随身打包本机安卓内核。"
            "请改用电脑端离线打包方案。"
        )

    codec = ANDROID_SEED_CODEC_ZLIB
    comp = zlib.compress(stock_payload, level=6)
    if ANDROID_SEED_HEADER_SIZE + len(comp) > max_container:
        codec = ANDROID_SEED_CODEC_LZMA
        comp = lzma.compress(stock_payload, preset=3)
    if ANDROID_SEED_HEADER_SIZE + len(comp) > max_container:
        raise ValueError(
            f"安装器镜像与压缩后的本机安卓内核合计超出 96 MiB 分区上限"
            f"（需要 {ANDROID_SEED_HEADER_SIZE + len(comp):,} B，剩余 {max_container:,} B）。"
            "请改用电脑端离线打包方案。"
        )

    stock_sha_raw = hashlib.sha256(stock_payload).digest()
    hdr = struct.pack(
        ANDROID_SEED_HEADER_FMT,
        ANDROID_SEED_MAGIC,
        ANDROID_SEED_VERSION,
        codec,
        ord(slot),
        len(comp),
        len(stock_payload),
        0,
        stock_sha_raw,
    )
    container = hdr + comp
    container_sha = hashlib.sha256(container).hexdigest()

    out_payload = bytearray(installer_payload)
    old_cmd = bytes(
        out_payload[GKI_V4_CMDLINE_OFFSET : GKI_V4_CMDLINE_OFFSET + GKI_V4_CMDLINE_SIZE]
    ).split(b"\x00", 1)[0].decode("ascii", "strict")
    cleaned = ANDROID_SEED_CMDLINE_RE.sub("", old_cmd).strip()
    token = f"elden.seed=v1:{slot}:{seed_off}:{len(container)}:{container_sha}"
    new_cmd = f"{cleaned} {token}".strip() if cleaned else token
    new_cmd_b = new_cmd.encode("ascii")
    if len(new_cmd_b) >= GKI_V4_CMDLINE_SIZE:
        raise ValueError("GKI v4 cmdline buffer overflow while binding embedded Android seed")
    out_payload[GKI_V4_CMDLINE_OFFSET : GKI_V4_CMDLINE_OFFSET + GKI_V4_CMDLINE_SIZE] = new_cmd_b.ljust(
        GKI_V4_CMDLINE_SIZE, b"\x00"
    )

    meta = {
        "slot": slot,
        "offset": seed_off,
        "size": len(container),
        "codec": "zlib" if codec == ANDROID_SEED_CODEC_ZLIB else "lzma",
        "sha256": container_sha,
        "uncompressed_size": len(stock_payload),
        "uncompressed_sha256": stock_sha_raw.hex(),
        "headroom_bytes": partition_bytes - AVB_FOOTER_SIZE - (seed_off + len(container)),
        "container": container,
    }
    return bytes(out_payload), meta


def embed_android_seed_into_signed_boot(
    signed_boot_path: Path,
    seed_meta: dict,
    *,
    partition_bytes: int = BOOT_PARTITION_BYTES,
) -> None:
    """Write the verified ELDENSD1 container into [vbmeta_end .. EOF - 64] of an AVB-signed boot image."""
    buf = bytearray(signed_boot_path.read_bytes())
    if len(buf) != partition_bytes:
        raise ValueError(f"Expected {partition_bytes}-byte boot image, got {len(buf)}")
    footer = buf[-AVB_FOOTER_SIZE:]
    if footer[:4] != b"AVBf":
        raise ValueError("Signed boot image is missing AVBf footer")
    f_maj, f_min, _f_orig, f_vboff, f_vblen = struct.unpack_from(">IIQQQ", footer, 4)
    if (f_maj, f_min) != (1, 0):
        raise ValueError(f"Unsupported AVB footer version {f_maj}.{f_min}")
    seed_off = int(seed_meta["offset"])
    container = bytes(seed_meta["container"])
    if f_vboff + f_vblen > seed_off:
        raise ValueError(
            f"AVB vbmeta [{f_vboff}..{f_vboff + f_vblen}) overlaps embedded Android seed at {seed_off}"
        )
    if seed_off + len(container) > partition_bytes - AVB_FOOTER_SIZE:
        raise ValueError("Embedded Android seed overlaps AVBf footer")
    buf[seed_off : seed_off + len(container)] = container
    tmp = signed_boot_path.with_suffix(signed_boot_path.suffix + ".seedtmp")
    try:
        tmp.write_bytes(buf)
        os.replace(tmp, signed_boot_path)
    finally:
        tmp.unlink(missing_ok=True)


def extract_embedded_android_seed(
    boot_path: Path,
    expected_slot: str,
    out_path: Path,
    *,
    partition_bytes: int | None = None,
) -> Path | None:
    """Verify AVB-bound elden.seed metadata in boot_path and extract the stock Android GKI v4 boot image.

    Returns None if boot_path does not declare an embedded seed (legacy installer).
    Raises ValueError (fail-closed) on slot mismatch, bounds overlap, hash mismatch, or corrupt payload.
    """
    if expected_slot not in ("a", "b"):
        raise ValueError(f"Unsupported Android slot {expected_slot!r}")
    if partition_bytes is None:
        partition_bytes = boot_path.stat().st_size if boot_path.is_file() else BOOT_PARTITION_BYTES
    with boot_path.open("rb") as stream:
        header = stream.read(GKI_V4_PAGE_SIZE)
        if len(header) != GKI_V4_PAGE_SIZE or header[:8] != b"ANDROID!":
            return None
        if struct.unpack_from("<I", header, 40)[0] != 4 or struct.unpack_from("<I", header, 20)[0] != GKI_V4_HEADER_BYTES:
            return None
        cmdline = header[
            GKI_V4_CMDLINE_OFFSET : GKI_V4_CMDLINE_OFFSET + GKI_V4_CMDLINE_SIZE
        ].split(b"\x00", 1)[0].decode("ascii", "ignore")
        match = ANDROID_SEED_CMDLINE_RE.search(cmdline)
        if not match:
            return None
        seed_slot, off_s, len_s, expected_sha = match.groups()
        if seed_slot != expected_slot:
            raise ValueError(
                f"安装器随身携带的安卓内核属于 {seed_slot.upper()} 槽，与当前 {expected_slot.upper()} 槽不匹配。"
                "请用当前槽位的原厂引导重新生成安装器。"
            )
        seed_off = int(off_s)
        seed_len = int(len_s)
        if (
            seed_off < GKI_V4_PAGE_SIZE
            or seed_len <= ANDROID_SEED_HEADER_SIZE
            or seed_off + seed_len > partition_bytes - AVB_FOOTER_SIZE
        ):
            raise ValueError("安装器随身安卓内核偏移或长度越界。")

        # Verify AVB footer bounds when inspecting a full boot image/block device.
        try:
            stream.seek(partition_bytes - AVB_FOOTER_SIZE)
            footer = stream.read(AVB_FOOTER_SIZE)
        except OSError:
            footer = b""
        if len(footer) == AVB_FOOTER_SIZE and footer[:4] == b"AVBf":
            f_maj, f_min, f_orig, f_vboff, f_vblen = struct.unpack_from(">IIQQQ", footer, 4)
            if (f_maj, f_min) != (1, 0) or f_vboff + f_vblen > seed_off or f_orig > seed_off:
                raise ValueError("安装器随身安卓内核与 AVB 元数据区重叠。")

        stream.seek(seed_off)
        container = stream.read(seed_len)
        if len(container) != seed_len:
            raise ValueError("安装器随身安卓内核读取不完整。")

    if hashlib.sha256(container).hexdigest() != expected_sha:
        raise ValueError("安装器随身安卓内核 SHA-256 校验失败，镜像可能已损坏。")

    magic, version, codec, slot_ord, comp_sz, uncomp_sz, _reserved, expected_payload_sha = struct.unpack_from(
        ANDROID_SEED_HEADER_FMT, container, 0
    )
    if (
        magic != ANDROID_SEED_MAGIC
        or version != ANDROID_SEED_VERSION
        or slot_ord != ord(expected_slot)
        or comp_sz != seed_len - ANDROID_SEED_HEADER_SIZE
        or not (GKI_V4_PAGE_SIZE < uncomp_sz <= BOOT_PARTITION_BYTES - ANDROID_SEED_VBMETA_RESERVE)
    ):
        raise ValueError("安装器随身安卓内核容器头校验失败。")

    comp_data = container[ANDROID_SEED_HEADER_SIZE:]
    try:
        if codec == ANDROID_SEED_CODEC_ZLIB:
            raw_boot = zlib.decompress(comp_data)
        elif codec == ANDROID_SEED_CODEC_LZMA:
            raw_boot = lzma.decompress(comp_data)
        else:
            raise ValueError(f"不支持的随身内核压缩格式 codec={codec}")
    except (zlib.error, lzma.LZMAError) as exc:
        raise ValueError(f"安装器随身安卓内核解压失败：{exc}") from exc

    if len(raw_boot) != uncomp_sz or hashlib.sha256(raw_boot).digest() != expected_payload_sha:
        raise ValueError("安装器随身安卓内核解压后完整性校验失败。")
    if _classify_gki_v4_bytes(raw_boot) != "stock_android":
        raise ValueError("安装器随身携带的镜像不是有效的原厂安卓 GKI v4 内核。")

    out_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = out_path.with_suffix(out_path.suffix + ".tmp")
    try:
        tmp.write_bytes(raw_boot)
        os.replace(tmp, out_path)
    finally:
        tmp.unlink(missing_ok=True)
    return out_path
