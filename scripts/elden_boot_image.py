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


LZ4_LEGACY_MAGIC = b"\x02\x21\x4c\x18"
LZ4_FRAME_MAGIC = b"\x04\x22\x4d\x18"
_ROOT_PATCH_MARKERS = (b"magisk", b"kernelsu", b"ksu_", b"apatch")


def _lz4_decompress_block(
    src: bytes,
    out: bytearray,
    max_out: int = 128 << 20,
    *,
    independent: bool = True,
) -> None:
    """Pure-Python LZ4 raw block decompressor appending in-place to ``out`` (zero third-party deps).

    When ``independent=True`` (LZ4 Legacy or LZ4 Frame with FLG B.Indep=1), match offsets are
    bounded by the current block. When ``independent=False`` (LZ4 Frame with B.Indep=0), matches
    may reference previously decoded bytes in ``out`` across block boundaries (64 KiB window).
    """
    block_start = len(out)
    pos = 0
    n = len(src)
    while pos < n:
        token = src[pos]
        pos += 1
        lit_len = token >> 4
        if lit_len == 15:
            while True:
                if pos >= n:
                    raise ValueError("Truncated LZ4 literal length")
                extra = src[pos]
                pos += 1
                lit_len += extra
                if extra != 255:
                    break
        if pos + lit_len > n:
            raise ValueError("Truncated LZ4 literals")
        if len(out) + lit_len > max_out:
            raise ValueError("LZ4 block exceeds output limit")
        out.extend(src[pos : pos + lit_len])
        pos += lit_len
        if pos >= n:
            break
        if pos + 2 > n:
            raise ValueError("Truncated LZ4 match offset")
        offset = src[pos] | (src[pos + 1] << 8)
        pos += 2
        avail = (len(out) - block_start) if independent else len(out)
        if offset == 0 or offset > avail:
            raise ValueError("Invalid LZ4 match offset")
        match_len = (token & 0x0F) + 4
        if (token & 0x0F) == 15:
            while True:
                if pos >= n:
                    raise ValueError("Truncated LZ4 match length")
                extra = src[pos]
                pos += 1
                match_len += extra
                if extra != 255:
                    break
        if len(out) + match_len > max_out:
            raise ValueError("LZ4 output exceeds limit")
        # Copy overlapping or non-overlapping match
        start = len(out) - offset
        if offset >= match_len:
            out.extend(out[start : start + match_len])
        else:
            for _ in range(match_len):
                out.append(out[start])
                start += 1


def _decompress_lz4_kernel(blob: bytes, max_out: int = 128 << 20) -> bytes:
    """Decompress Android kernel compressed in LZ4 legacy (magiskboot) or standard LZ4 frame format."""
    if blob.startswith(LZ4_LEGACY_MAGIC):
        pos = 4
        out = bytearray()
        n = len(blob)
        while pos + 4 <= n:
            blk_sz = struct.unpack_from("<I", blob, pos)[0]
            pos += 4
            if blk_sz == 0:
                break
            if blk_sz == 0x184C2102:  # concatenated legacy magic
                continue
            if pos + blk_sz > n:
                raise ValueError("Truncated LZ4 legacy block")
            _lz4_decompress_block(blob[pos : pos + blk_sz], out, max_out=max_out, independent=True)
            pos += blk_sz
            if len(out) > max_out:
                raise ValueError("LZ4 legacy stream exceeds limit")
        return bytes(out)
    if blob.startswith(LZ4_FRAME_MAGIC):
        if len(blob) < 7:
            raise ValueError("Truncated LZ4 frame header")
        flg = blob[4]
        pos = 6
        if flg & 0x08:  # content size present
            pos += 8
        if flg & 0x01:  # dict id present
            pos += 4
        pos += 1  # header checksum byte
        n = len(blob)
        if pos > n:
            raise ValueError("Truncated LZ4 frame header")
        blk_indep = bool(flg & 0x20)
        has_blk_cksum = bool(flg & 0x10)
        out = bytearray()
        while pos + 4 <= n:
            raw_sz = struct.unpack_from("<I", blob, pos)[0]
            pos += 4
            if raw_sz == 0:
                break
            uncompressed = bool(raw_sz & 0x80000000)
            blk_sz = raw_sz & 0x7FFFFFFF
            if pos + blk_sz > n:
                raise ValueError("Truncated LZ4 frame block")
            chunk = blob[pos : pos + blk_sz]
            pos += blk_sz
            if has_blk_cksum:
                pos += 4
            if uncompressed:
                if len(out) + len(chunk) > max_out:
                    raise ValueError("LZ4 frame stream exceeds limit")
                out.extend(chunk)
            else:
                _lz4_decompress_block(chunk, out, max_out=max_out, independent=blk_indep)
            if len(out) > max_out:
                raise ValueError("LZ4 frame stream exceeds limit")
        return bytes(out)
    raise ValueError("Not an LZ4 stream")


def _decompress_kernel_if_needed(kernel: bytes) -> tuple[bytes, str]:
    """Decompress GZIP or LZ4 (legacy/frame) Android kernels; return (raw_kernel, codec_name)."""
    if kernel.startswith(b"\x1f\x8b"):
        return zlib.decompress(kernel, wbits=31), "gzip"
    if kernel.startswith((LZ4_LEGACY_MAGIC, LZ4_FRAME_MAGIC)):
        return _decompress_lz4_kernel(kernel), "lz4"
    return kernel, "raw"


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
    try:
        kernel, _ = _decompress_kernel_if_needed(kernel)
    except (zlib.error, ValueError):
        return "invalid"
    if b"erhai.installer=1" in kernel or b"-elden-inst" in kernel:
        return "elden_installer"
    if struct.unpack_from("<I", header, 40)[0] != 4 or struct.unpack_from("<I", header, 20)[0] != 1584:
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


def inspect_boot_kernel_details(path: Path) -> dict:
    """Inspect compression, custom ramdisk, Root patch markers, and embedded ELDENSD1 seed status."""
    kind = boot_image_kind(path)
    details = {
        "kind": kind,
        "kernel_compression": "unknown",
        "ramdisk_size": 0,
        "likely_rooted_or_patched": False,
        "root_markers": [],
        "has_embedded_android_seed": False,
    }
    if kind == "invalid":
        return details
    with path.open("rb") as stream:
        header = stream.read(GKI_V4_PAGE_SIZE)
        ksz, rsz = struct.unpack_from("<2I", header, 8)
        details["ramdisk_size"] = int(rsz)
        kernel_raw = stream.read(min(ksz, BOOT_PARTITION_BYTES - GKI_V4_PAGE_SIZE))
        ramdisk_sample = b""
        if rsz > 0:
            pad_skip = _align_up(ksz) - len(kernel_raw)
            if pad_skip > 0:
                stream.seek(pad_skip, os.SEEK_CUR)
            ramdisk_sample = stream.read(min(rsz, 2 << 20))
    if kernel_raw.startswith(b"\x1f\x8b"):
        details["kernel_compression"] = "gzip"
    elif kernel_raw.startswith((LZ4_LEGACY_MAGIC, LZ4_FRAME_MAGIC)):
        details["kernel_compression"] = "lz4"
    else:
        details["kernel_compression"] = "raw"

    if kind == "elden_installer":
        try:
            details["has_embedded_android_seed"] = extract_embedded_android_seed_bytes(path) is not None
        except (OSError, ValueError):
            details["has_embedded_android_seed"] = False
        return details

    if kind == "stock_android":
        cmdline_l = header[GKI_V4_CMDLINE_OFFSET : GKI_V4_CMDLINE_OFFSET + GKI_V4_CMDLINE_SIZE].lower()
        rd_l = ramdisk_sample.lower()
        if rd_l.startswith(b"\x1f\x8b"):
            try:
                rd_l = zlib.decompress(rd_l, wbits=31)[:2 << 20].lower()
            except zlib.error:
                pass
        found = [m.decode("ascii") for m in _ROOT_PATCH_MARKERS if m in cmdline_l or m in rd_l]
        details["root_markers"] = found
        details["likely_rooted_or_patched"] = bool(rsz > 0 or found)
    return details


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
    try:
        kernel, _ = _decompress_kernel_if_needed(kernel)
    except (zlib.error, ValueError):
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


def extract_stock_android_gki_v4_payload(path: Path, *, expected_slot: str | None = None) -> bytes | None:
    """Extract a clean GKI v4 stock Android boot payload (without AVB padding or Stage 0 hook).

    Supports stock Android boot images, earlier multiboot Stage 0 images, and elden_installer images
    carrying an AVB-bound ELDENSD1 embedded Android kernel seed (so re-flashing the installer is idempotent).
    """
    kind = boot_image_kind(path)
    if kind == "elden_installer":
        return extract_embedded_android_seed_bytes(path, expected_slot=expected_slot)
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
        try:
            raw_kernel, _ = _decompress_kernel_if_needed(raw_kernel)
        except (zlib.error, ValueError):
            return None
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

    stock_payload = extract_stock_android_gki_v4_payload(stock_boot, expected_slot=slot)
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


def extract_embedded_android_seed_bytes(
    boot_path: Path,
    expected_slot: str | None = None,
    *,
    partition_bytes: int | None = None,
) -> bytes | None:
    """Verify AVB-bound elden.seed metadata in boot_path and return the raw stock Android GKI v4 payload.

    Returns None if boot_path does not declare an embedded seed (legacy installer).
    Raises ValueError (fail-closed) on slot mismatch, bounds overlap, hash mismatch, or corrupt payload.
    """
    if expected_slot is not None and expected_slot not in ("a", "b"):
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
        target_slot = expected_slot or seed_slot
        if seed_slot != target_slot:
            raise ValueError(
                f"安装器随身携带的安卓内核属于 {seed_slot.upper()} 槽，与当前 {target_slot.upper()} 槽不匹配。"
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
        or slot_ord != ord(target_slot)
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
    return raw_boot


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
    raw_boot = extract_embedded_android_seed_bytes(boot_path, expected_slot, partition_bytes=partition_bytes)
    if raw_boot is None:
        return None
    out_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = out_path.with_suffix(out_path.suffix + ".tmp")
    try:
        tmp.write_bytes(raw_boot)
        os.replace(tmp, out_path)
    finally:
        tmp.unlink(missing_ok=True)
    return out_path
