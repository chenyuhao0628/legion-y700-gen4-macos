#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Reproducible Stage 2B media packager for Lenovo Legion Y700 Gen 4 (TB322FC / elden).

Assembles local build outputs into verified, 9008-flashable Stage 2B images without
requiring any redistributable proprietary archive:
  1. `esp.fat` (default 1024 MiB FAT32, 4096B logical sectors):
       - `/EFI/BOOT/BOOTAA64.EFI` + `/EFI/UNIXNU/UniXNU.efi`
       - `/EFI/UNIXNU/unixnu.toml`
       - `/EFI/DARWIN/BOOT.BIN` (and `/EFI/UNIXNU/BOOT.BIN`)
       - `/EFI/DARWIN/IDENTITY.BIN` (per-device deterministic/random identity via `elden_identity.py`)
       - optional `/EFI/DARWIN/erhai-sensors.pack`
  2. `macos_nvram.img` (8 MiB zeroed boot-guard / NVRAM partition image)
  3. Optional `disk.sparse` + `disk-header.sparse`: pure-Python UniXNU persistent store
     encoder (`SHNGDATA` + `SHNGEXT1`, matching upstream `image/system_disk.py::store_image`
     & `PersistOverlay.h`, 4096B blocks, zero external `img2simg` required):
       - `disk.sparse` clears block 0 (invalidating any stale store), writes the presence
         bitmap (`blocks 1..bitmap_blocks`), and writes every non-zero page of `disk.img`
         at `1 + bitmap_blocks + page_index`, spanning the full `macos` partition.
       - `disk-header.sparse` writes ONLY block 0 (`SHNGDATA` + `SHNGEXT1` header with
         CRC32) and marks the rest of the partition `DONT_CARE` so an interrupted flash
         never exposes a half-written system disk.
  4. Optional AVB-signed 96 MiB `boot-elden-esp-signed.img` (via `elden-sign-boot.py sign`,
     supporting both `rb=0` `.096` and `--match-reference-rollback` `.073`/`.063` locked-BL
     green boot, plus `--unlocked-bl` Route 2).
  5. Mandatory pre-flash gate verification (`verify_release.py`).
"""
from __future__ import annotations

import argparse
import errno
import hashlib
import json
import os
import shutil
import struct
import subprocess
import sys
import tomllib
import zlib
from pathlib import Path

SPARSE_MAGIC = 0xED26FF3A
CHUNK_TYPE_RAW = 0xCAC1
CHUNK_TYPE_DONT_CARE = 0xCAC3
BLOCK_SIZE = 4096
MIB = 1 << 20
RUN_PAGES = 1024  # 4 MiB read batch
MAX_RAW_PAGES = 4096  # 16 MiB hard cap per RAW chunk (prevents qdl 2 GiB / int32 overflow)
MAX_DONT_CARE_PAGES = 262144  # 1 GiB hard cap per DONT_CARE chunk (prevents Windows QFIL/fh_loader uint32/int32 byte-length overflow, Pitfall #118)
COALESCE_GAP_PAGES = 64  # Bridge <= 256 KiB DONT_CARE holes with zeros (cuts ~213k 4K chunks -> ~1k for fast qdl)
STORE_SELF_CONTAINED = 1
STORE_SYSTEM = 4
PLAIN_HASH_LIMIT = 2 * 1024**3

_SCRIPT_DIR = Path(__file__).resolve().parent
if not __package__ and str(_SCRIPT_DIR) not in sys.path:
    # Windows embedded Python runs the standalone packager with an isolated path.
    sys.path.insert(0, str(_SCRIPT_DIR))
_REPO_ROOT = _SCRIPT_DIR.parent
DEFAULT_CONFIG = _REPO_ROOT / "config/elden_config.toml"

DEFAULT_UNIXNU_TOML = """# SPDX-License-Identifier: BSD-2-Clause-Patent
version = 1

[boot]
default = "macos"
timeout = 0
fallback_timeout = 15
connect_all = true

[ui]
title = "Lenovo Y700 Gen 4"
console = "graphics"
layout = "auto"

[[entry]]
id = "macos"
title = "macOS"
type = "xnu"
path = "/EFI/DARWIN/BOOT.BIN"

[[entry]]
id = "reset"
title = "Restart"
type = "action"
action = "reset"

[[entry]]
id = "shutdown"
title = "Power off"
type = "action"
action = "shutdown"

[[entry]]
id = "fastboot"
title = "Fastboot"
type = "action"
action = "fastboot"
"""


def store_bitmap_blocks(pages: int, block_size: int = BLOCK_SIZE) -> int:
    bits_per_block = 8 * block_size
    return (pages + bits_per_block - 1) // bits_per_block


def store_required_blocks(pages: int, block_size: int = BLOCK_SIZE) -> int:
    return 1 + store_bitmap_blocks(pages, block_size) + pages


def max_store_disk_mib(partition_sectors: int, block_size: int = BLOCK_SIZE) -> int:
    """Largest whole-MiB disk.img whose persistent store fits inside `partition_sectors`."""
    if partition_sectors <= 2:
        return 0
    bits_per_block = 8 * block_size
    pages = partition_sectors - 1 - -(-partition_sectors // (bits_per_block + 1))
    while 1 + store_bitmap_blocks(pages, block_size) + pages > partition_sectors:
        pages -= 1
    pages_per_mib = MIB // block_size
    return pages // pages_per_mib


def empty_seed_hash(logical_bytes: int) -> bytes:
    """Bit-exact equivalent of upstream `packed_ramdisk.logical_hash(logical_bytes, [])`."""
    if logical_bytes > PLAIN_HASH_LIMIT:
        return hashlib.sha256(b"SHNGSEED2" + struct.pack("<Q", logical_bytes)).digest()
    digest = hashlib.sha256()
    zero_mib = bytes(MIB)
    rem = logical_bytes
    while rem > 0:
        n = min(MIB, rem)
        digest.update(memoryview(zero_mib)[:n])
        rem -= n
    return digest.digest()


def build_store_header(pages: int, present_pages: int, block_size: int = BLOCK_SIZE) -> bytes:
    """Build UniXNU PersistOverlay v1 self-contained system-disk header (SHNGDATA + SHNGEXT1)."""
    block = bytearray(block_size)
    seed_digest = empty_seed_hash(pages * block_size)
    struct.pack_into("<8sIIQ32sI", block, 0, b"SHNGDATA", 1, 64, pages, seed_digest, 1)
    struct.pack_into("<I", block, 60, zlib.crc32(block[:60]) & 0xFFFFFFFF)
    struct.pack_into("<8sIIQ", block, 64, b"SHNGEXT1", STORE_SELF_CONTAINED | STORE_SYSTEM, 0, present_pages)
    struct.pack_into("<I", block, 124, zlib.crc32(block[:60] + block[64:124]) & 0xFFFFFFFF)
    return bytes(block)


def _iter_data_ranges(stream, logical_bytes: int):
    """Yield (start, end) byte ranges holding non-hole data (uses SEEK_DATA/SEEK_HOLE when supported)."""
    if not (hasattr(os, "SEEK_DATA") and hasattr(os, "SEEK_HOLE")):
        yield 0, logical_bytes
        return
    fd = stream.fileno()
    pos = 0
    while pos < logical_bytes:
        here = os.lseek(fd, 0, os.SEEK_CUR)
        try:
            start = os.lseek(fd, pos, os.SEEK_DATA)
            end = min(os.lseek(fd, start, os.SEEK_HOLE), logical_bytes)
        except OSError as exc:
            if exc.errno == errno.ENXIO:
                return
            if exc.errno in (errno.EINVAL, errno.ENOTSUP, errno.EOPNOTSUPP):
                yield pos, logical_bytes
                return
            raise
        finally:
            os.lseek(fd, here, os.SEEK_SET)
        if end <= start:
            break
        yield start, end
        pos = end


def write_android_sparse_pair(
    raw_disk_path: Path,
    body_sparse_path: Path,
    header_sparse_path: Path,
    *,
    partition_sectors: int | None = None,
    block_size: int = BLOCK_SIZE,
    require_mib_aligned: bool = False,
    max_raw_pages: int = MAX_RAW_PAGES,
    max_dont_care_pages: int = MAX_DONT_CARE_PAGES,
    coalesce_gap_pages: int = COALESCE_GAP_PAGES,
) -> dict:
    """Encode raw APFS `disk.img` into UniXNU persistent store `disk.sparse` + `disk-header.sparse`.

    Produces bit-exact `SHNGDATA` + `SHNGEXT1` store images matching upstream `image/system_disk.py`:
      - Block 0: store header (zeroed in `disk.sparse`, written last in `disk-header.sparse`)
      - Blocks 1..bitmap_blocks: presence bitmap (1 bit per 4 KiB disk page; ONLY true non-zero pages set)
      - Blocks (1 + bitmap_blocks)..(1 + bitmap_blocks + pages - 1): non-zero disk pages
      - Bridges small zero gaps (<= `coalesce_gap_pages`, default 256 KiB) with zero pages inside RAW chunks
        while keeping every RAW chunk (including 1TB+ metadata/bitmap) strictly <= `max_raw_pages` (default 16 MiB)
        and every DONT_CARE chunk strictly <= `max_dont_care_pages` (default 1 GiB, < 2 GiB int32/uint32 limit),
        preventing 213k tiny-chunk qdl flashes, >= 2 GiB RAW overflows, and Windows QFIL/fh_loader 32-bit DONT_CARE
        byte-length overflows (Pitfall #118).
    """
    total_bytes = raw_disk_path.stat().st_size
    if total_bytes == 0 or total_bytes % block_size != 0:
        raise ValueError(f"{raw_disk_path}: size {total_bytes} must be non-zero and {block_size}-byte aligned")
    if require_mib_aligned and total_bytes % MIB != 0:
        raise ValueError(
            f"{raw_disk_path}: size {total_bytes} B must be whole-MiB aligned for UniXNU system disk"
        )
    if max_raw_pages < 1 or max_raw_pages > 16384:
        raise ValueError(f"max_raw_pages must be in 1..16384 (<= 64 MiB), got {max_raw_pages}")
    max_dc_limit = 0x7FFFFFFF // block_size
    if max_dont_care_pages < 1 or max_dont_care_pages > max_dc_limit:
        raise ValueError(f"max_dont_care_pages must be in 1..{max_dc_limit} (< 2 GiB), got {max_dont_care_pages}")
    if coalesce_gap_pages < 0:
        raise ValueError(f"coalesce_gap_pages must be >= 0, got {coalesce_gap_pages}")

    pages = total_bytes // block_size
    bmp_blocks = store_bitmap_blocks(pages, block_size)
    first_page = 1 + bmp_blocks
    min_blocks = first_page + pages

    part_blocks = min_blocks if partition_sectors is None else int(partition_sectors)
    if part_blocks < min_blocks:
        shortfall = min_blocks - part_blocks
        max_mib = max_store_disk_mib(part_blocks, block_size)
        raise ValueError(
            f"STORE OVERFLOW (Pitfall #74): {raw_disk_path.name} ({total_bytes // MIB} MiB = {pages} pages) "
            f"needs {min_blocks} x {block_size}B blocks (1 header + {bmp_blocks} bitmap + {pages} pages), "
            f"exceeding macos partition ({part_blocks} sectors) by {shortfall} sectors "
            f"({shortfall * block_size / MIB:.2f} MiB). Rebuild disk.img with --disk-size-mib {max_mib} "
            f"(or enlarge sda19 macos partition)."
        )

    zero_block = bytes(block_size)
    bitmap = bytearray(bmp_blocks * block_size)
    chunks = 0
    cursor = first_page
    present = 0
    bridged_zero_pages = 0
    max_emitted_raw_blocks = 0
    max_emitted_dont_care_blocks = 0
    meta_spans: list[tuple[int, int, int]] = []  # (file_offset, meta_blk_start, blk_count)

    # 1. Stream-write disk.sparse: zero block 0 + full bitmap (split <= max_raw_pages) + data runs + split DONT_CARE.
    with raw_disk_path.open("rb") as src, body_sparse_path.open("wb") as out:
        out.write(bytes(28))
        meta_rem = first_page
        meta_blk = 0
        while meta_rem > 0:
            take = min(max_raw_pages, meta_rem)
            out.write(struct.pack("<2H2I", CHUNK_TYPE_RAW, 0, take, 12 + take * block_size))
            meta_spans.append((out.tell(), meta_blk, take))
            out.write(bytes(take * block_size))
            chunks += 1
            if take > max_emitted_raw_blocks:
                max_emitted_raw_blocks = take
            meta_blk += take
            meta_rem -= take

        def _skip_to(target_block: int) -> None:
            nonlocal chunks, cursor, max_emitted_dont_care_blocks
            while target_block > cursor:
                take = min(max_dont_care_pages, target_block - cursor)
                out.write(struct.pack("<2H2I", CHUNK_TYPE_DONT_CARE, 0, take, 12))
                chunks += 1
                cursor += take
                if take > max_emitted_dont_care_blocks:
                    max_emitted_dont_care_blocks = take

        def _emit_raw(page_index: int, run_pages_buf: list[bytes]) -> None:
            nonlocal chunks, cursor, max_emitted_raw_blocks
            _skip_to(first_page + page_index)
            n = len(run_pages_buf)
            out.write(struct.pack("<2H2I", CHUNK_TYPE_RAW, 0, n, 12 + n * block_size))
            out.write(b"".join(run_pages_buf))
            chunks += 1
            cursor += n
            if n > max_emitted_raw_blocks:
                max_emitted_raw_blocks = n

        run: list[bytes] = []
        run_start = 0

        for start, end in _iter_data_ranges(src, total_bytes):
            page_start = start // block_size
            if first_page + page_start < cursor:
                page_start = cursor - first_page
            if run and page_start < run_start + len(run):
                page_start = run_start + len(run)
            page_end = (end + block_size - 1) // block_size
            if page_start >= page_end:
                continue
            src.seek(page_start * block_size)
            index = page_start
            while index < page_end:
                batch_pages = min(RUN_PAGES, page_end - index)
                buf = src.read(batch_pages * block_size)
                if len(buf) != batch_pages * block_size:
                    raise ValueError(f"Short read on {raw_disk_path} at page {index}")
                for at in range(0, len(buf), block_size):
                    page = buf[at : at + block_size]
                    if page != zero_block:
                        bitmap[index >> 3] |= 1 << (index & 7)
                        present += 1
                        if run:
                            gap = index - (run_start + len(run))
                            if gap <= coalesce_gap_pages and len(run) + gap + 1 <= max_raw_pages:
                                if gap > 0:
                                    run.extend([zero_block] * gap)
                                    bridged_zero_pages += gap
                                run.append(page)
                            else:
                                _emit_raw(run_start, run)
                                run_start = index
                                run = [page]
                        else:
                            run_start = index
                            run = [page]
                        if len(run) >= max_raw_pages:
                            _emit_raw(run_start, run)
                            run = []
                    index += 1
        if run:
            _emit_raw(run_start, run)
            run = []

        _skip_to(part_blocks)
        # Backfill exact metadata region (block 0 zeroed + blocks 1..bmp_blocks bitmap) across metadata RAW spans.
        meta_blob = memoryview(zero_block + bytes(bitmap))
        for file_off, blk_start, blk_cnt in meta_spans:
            out.seek(file_off)
            out.write(meta_blob[blk_start * block_size : (blk_start + blk_cnt) * block_size])
        out.seek(0)
        out.write(struct.pack("<I4H4I", SPARSE_MAGIC, 1, 0, 28, 12, block_size, part_blocks, chunks, 0))

    # 2. Write disk-header.sparse: block 0 store header (RAW) + remaining partition (split DONT_CARE <= max_dont_care_pages).
    header_block = build_store_header(pages, present, block_size)
    header_dc_rem = part_blocks - 1
    header_dc_chunks = (header_dc_rem + max_dont_care_pages - 1) // max_dont_care_pages if header_dc_rem > 0 else 0
    header_total_chunks = 1 + header_dc_chunks
    with header_sparse_path.open("wb") as hf:
        hf.write(struct.pack("<I4H4I", SPARSE_MAGIC, 1, 0, 28, 12, block_size, part_blocks, header_total_chunks, 0))
        hf.write(struct.pack("<2H2I", CHUNK_TYPE_RAW, 0, 1, 12 + block_size))
        hf.write(header_block)
        while header_dc_rem > 0:
            take = min(max_dont_care_pages, header_dc_rem)
            hf.write(struct.pack("<2H2I", CHUNK_TYPE_DONT_CARE, 0, take, 12))
            header_dc_rem -= take

    return {
        "format": "unixnu_persistent_store_v1",
        "total_blocks": part_blocks,
        "partition_sectors": part_blocks,
        "disk_pages": pages,
        "bitmap_blocks": bmp_blocks,
        "first_page_block": first_page,
        "present_pages": present,
        "bridged_zero_pages": bridged_zero_pages,
        "raw_blocks_written": first_page + present + bridged_zero_pages,
        "max_raw_blocks": max_emitted_raw_blocks,
        "max_dont_care_blocks": max_emitted_dont_care_blocks,
        "chunks": chunks,
        "header_chunks": header_total_chunks,
        "store_meta_sha256": hashlib.sha256(header_block + bytes(bitmap)).hexdigest(),
        "body_sparse_bytes": body_sparse_path.stat().st_size,
        "header_sparse_bytes": header_sparse_path.stat().st_size,
    }


def _resolve_macos_partition_sectors(
    *,
    cli_partition_sectors: int | None,
    config_path: Path,
    work_dir: Path,
) -> int:
    if cli_partition_sectors is not None:
        if cli_partition_sectors <= 2:
            raise ValueError(f"--partition-sectors must be > 2 (got {cli_partition_sectors})")
        return int(cli_partition_sectors)

    cfg = tomllib.loads(config_path.resolve().read_text(encoding="utf-8"))
    cfg_sectors = int(cfg["partitions"]["allowed_targets"]["macos"]["num_sectors"])
    layout_path = work_dir / "layout_summary.json"
    layout_sectors: int | None = None
    if layout_path.is_file():
        try:
            lay = json.loads(layout_path.read_text(encoding="utf-8"))
            layout_sectors = int(lay["macos"]["num_sectors"])
        except (OSError, ValueError, KeyError, TypeError):
            layout_sectors = None

    config_is_default = config_path.resolve() == DEFAULT_CONFIG.resolve()
    if layout_sectors is not None:
        if config_is_default:
            return layout_sectors
        if layout_sectors != cfg_sectors:
            raise ValueError(
                f"Partition sector mismatch between {config_path} (macos.num_sectors={cfg_sectors}) and "
                f"{layout_path} (macos.num_sectors={layout_sectors}). Pass --partition-sectors explicitly "
                f"or pass the matching --config updated by elden_gpt_carve.py --update-config."
            )
    return cfg_sectors


def _format_fat32_image(esp_path: Path, esp_mib: int) -> None:
    size_bytes = esp_mib * 1024 * 1024
    with esp_path.open("wb") as f:
        f.truncate(size_bytes)

    mkfs_fat = shutil.which("mkfs.fat") or shutil.which("mkfs.vfat")
    mformat = shutil.which("mformat")
    newfs_msdos = shutil.which("newfs_msdos")

    # 1 GiB / 4096 B = 262,144 sectors; FAT32 requires >= 65,525 clusters.
    # 8 sectors/cluster yields only 32,768 clusters and fails macOS newfs_msdos, so use 1 sector/cluster
    # and prefer mformat over newfs_msdos (matching scripts/multiboot/esp_packager.py).
    tot_4k = size_bytes // 4096
    if mkfs_fat:
        subprocess.run([mkfs_fat, "-F", "32", "-S", "4096", "-s", "1", "-n", "MACOS_ESP", str(esp_path)], check=True)
    elif mformat:
        subprocess.run(
            [mformat, "-i", str(esp_path), "-F", "-M", "4096", "-c", "1", "-T", str(tot_4k), "-v", "MACOS_ESP", "::"],
            check=True,
        )
    elif newfs_msdos:
        subprocess.run(
            [newfs_msdos, "-F", "32", "-S", "4096", "-c", "1", "-s", str(tot_4k), "-v", "MACOS_ESP", str(esp_path)],
            check=True,
            stdout=subprocess.DEVNULL,
        )
    else:
        raise RuntimeError(
            "No FAT32 formatter found (install 'dosfstools' + 'mtools' on Linux, or 'brew install mtools' on macOS)"
        )


def _load_sensor_pack_mod():
    import importlib.util

    path = _SCRIPT_DIR / "elden_sensor_pack.py"
    spec = importlib.util.spec_from_file_location("elden_sensor_pack", path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Cannot load {path}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def build_esp_fat(
    esp_path: Path,
    *,
    boot_bin: Path,
    unixnu_efi: Path,
    identity_file: Path,
    unixnu_toml_text: str = DEFAULT_UNIXNU_TOML,
    sensors_pack: Path | None = None,
    scan_dir: Path | None = None,
    esp_mib: int = 1024,
) -> None:
    mmd = shutil.which("mmd")
    mcopy = shutil.which("mcopy")
    if not mmd or not mcopy:
        raise RuntimeError("Missing 'mmd'/'mcopy' from mtools (install via 'apt install mtools' or 'brew install mtools')")

    if sensors_pack is not None:
        sp_mod = _load_sensor_pack_mod()
        sp_info = sp_mod.inspect_sensor_pack(sensors_pack)
        if not sp_info["ok"]:
            raise ValueError(f"Invalid erhai-sensors.pack ({sensors_pack}): " + "; ".join(sp_info["errors"]))

    _format_fat32_image(esp_path, esp_mib)
    for d in ("::/EFI", "::/EFI/BOOT", "::/EFI/UNIXNU", "::/EFI/DARWIN"):
        subprocess.run([mmd, "-i", str(esp_path), d], check=True)

    toml_tmp = esp_path.parent / "unixnu.toml"
    toml_tmp.write_text(unixnu_toml_text, encoding="utf-8")

    subprocess.run([mcopy, "-o", "-i", str(esp_path), str(unixnu_efi), "::/EFI/BOOT/BOOTAA64.EFI"], check=True)
    subprocess.run([mcopy, "-o", "-i", str(esp_path), str(unixnu_efi), "::/EFI/UNIXNU/UniXNU.efi"], check=True)
    subprocess.run([mcopy, "-o", "-i", str(esp_path), str(toml_tmp), "::/EFI/UNIXNU/unixnu.toml"], check=True)
    subprocess.run([mcopy, "-o", "-i", str(esp_path), str(boot_bin), "::/EFI/DARWIN/BOOT.BIN"], check=True)
    # Seed BOOT.PREV.BIN alongside BOOT.BIN when ESP has sufficient headroom so 2 interrupted first boots
    # never lock users onto "'macOS' returned: Not Found" (Pitfall #151); first OTA atomically replaces it.
    boot_size = boot_bin.stat().st_size
    esp_bytes = esp_mib * MIB
    if (esp_mib >= 512 and boot_size * 3 + 64 * MIB <= esp_bytes) or (
        esp_mib < 512 and boot_size * 2 + 16 * MIB <= esp_bytes
    ):
        subprocess.run([mcopy, "-o", "-i", str(esp_path), str(boot_bin), "::/EFI/DARWIN/BOOT.PREV.BIN"], check=True)
    if esp_mib >= 512:
        subprocess.run([mcopy, "-o", "-i", str(esp_path), str(boot_bin), "::/EFI/UNIXNU/BOOT.BIN"], check=True)
    if sensors_pack:
        subprocess.run([mcopy, "-o", "-i", str(esp_path), str(sensors_pack), "::/EFI/DARWIN/erhai-sensors.pack"], check=True)
    if scan_dir is not None and (scan_dir / "disk.json").is_file() and (scan_dir / "root-inventory.json").is_file():
        subprocess.run([mmd, "-i", str(esp_path), "::/EFI/DARWIN/scan"], check=True)
        for fname in ("disk.json", "root-inventory.json", "apple.trustcache"):
            fp = scan_dir / fname
            if fp.is_file():
                subprocess.run([mcopy, "-o", "-i", str(esp_path), str(fp), f"::/EFI/DARWIN/scan/{fname}"], check=True)

    subprocess.run(
        [sys.executable, str(_SCRIPT_DIR / "elden_identity.py"), "ensure", "--file", str(identity_file), "--esp-fat", str(esp_path)],
        check=True,
    )


def main() -> int:
    for _stream in (sys.stdout, sys.stderr):
        if _stream is not None and hasattr(_stream, "reconfigure"):
            try:
                _stream.reconfigure(encoding="utf-8", errors="replace")
            except Exception:
                pass
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--work-dir", type=Path, required=True, help="Output directory for Stage 2B flash artifacts")
    ap.add_argument("--boot-bin", type=Path, required=True, help="Path to built BOOT.BIN")
    ap.add_argument("--unixnu-efi", type=Path, required=True, help="Path to built UniXNU.efi ($OUT/UniXNU.efi)")
    ap.add_argument("--config", type=Path, default=DEFAULT_CONFIG, help="Path to config/elden_config.toml")
    ap.add_argument("--profile", default="gpu_touch_wifi_usb_v017_dpuflip", help="Profile in elden_config.toml")
    ap.add_argument("--disk-img", type=Path, default=None, help="Optional $OUT/desktop/volumes/disk.img to encode into UniXNU store disk.sparse + disk-header.sparse")
    ap.add_argument(
        "--partition-sectors",
        type=int,
        default=None,
        help="Exact 4096B sector count of LUN0 sda19 macos partition (auto-read from layout_summary.json / --config when omitted)",
    )
    ap.add_argument("--raw-esp-boot", type=Path, default=None, help="Optional unsigned ESP-loader boot image ($REL/boot-elden-esp-raw.img) to AVB-sign (or pad for --unlocked-bl)")
    ap.add_argument("--stock-boot", type=Path, default=None, help="Backed-up stock boot_a/boot_b.img (--reference for elden-sign-boot.py)")
    ap.add_argument("--avb-key", type=Path, default=None, help="AOSP testkey_rsa4096.pem private key for Route 1 locked-BL signing")
    ap.add_argument("--match-reference-rollback", action="store_true", default=True, help="Inherit stock rollback_index from --stock-boot (default: enabled for .096/.063/.073/.096_ST_260201 compatibility)")
    ap.add_argument("--require-rollback-zero", action="store_true", help="Strictly enforce rollback_index=0 when signing boot_a (disables auto-matching non-zero stock rollback_index)")
    ap.add_argument("--unlocked-bl", action="store_true", help="Route 2 unlocked bootloader: repack raw boot to 96 MiB GKI v4 without AOSP testkey signing")
    ap.add_argument("--allow-unlisted-lenovo-mbn", action="store_true", help="Pass --allow-unlisted-lenovo-mbn to verify_release.py for unlisted TB322FC ZUXOS ZAP/VPU35 batches")
    ap.add_argument("--signed-boot-name", default="boot-elden-esp-signed.img", help="Output filename for 96 MiB boot_a/boot_b image")
    ap.add_argument("--sensors-pack", type=Path, default=None, help="Path to TB322FC erhai-sensors.pack for ::/EFI/DARWIN/ (required for auto-rotation & ALS)")
    ap.add_argument("--scan-dir", type=Path, default=None, help="Optional directory with disk.json + root-inventory.json (+ apple.trustcache) to seed ::/EFI/DARWIN/scan/ for zero-PC on-tablet OTA")
    ap.add_argument("--vendor-dir", type=Path, default=None, help="Optional extracted TB322FC vendor_a root (or vendor_a/etc/sensors) to build erhai-sensors.pack on the fly")
    ap.add_argument("--persist-dir", type=Path, default=None, help="Optional extracted TB322FC persist (sda6) root for factory IMU calibration (used with --vendor-dir)")
    ap.add_argument("--esp-mib", type=int, default=1024, help="esp.fat size in MiB (default: 1024)")
    ap.add_argument("--nvram-mib", type=int, default=8, help="macos_nvram.img size in MiB (default: 8)")
    ap.add_argument("--skip-gate", action="store_true", help="Skip verify_release.py gate (for synthetic unit tests only)")
    args = ap.parse_args()

    for req_label, req_p in (("BOOT.BIN", args.boot_bin), ("UniXNU.efi", args.unixnu_efi)):
        if not req_p.is_file():
            sys.exit(f"ERROR: {req_label} not found: {req_p}")

    work = args.work_dir.resolve()
    work.mkdir(parents=True, exist_ok=True)

    sp_mod = _load_sensor_pack_mod()
    resolved_sensors_pack: Path | None = None
    if args.sensors_pack is not None:
        if not args.sensors_pack.is_file():
            sys.exit(f"ERROR: --sensors-pack not found: {args.sensors_pack}")
        sp_info = sp_mod.inspect_sensor_pack(args.sensors_pack)
        if not sp_info["ok"]:
            sys.exit("ERROR: Invalid --sensors-pack: " + "; ".join(sp_info["errors"]))
        resolved_sensors_pack = args.sensors_pack.resolve()
        print(
            f"[sensors] Using erhai-sensors.pack: {resolved_sensors_pack} "
            f"({sp_info['size_bytes']:,} B, {sp_info['file_count']} files, registry={sp_info['registry_file_count']})"
        )
    elif args.vendor_dir is not None:
        built_pack = work / "erhai-sensors.pack"
        sp_info = sp_mod.build_elden_sensor_pack(
            vendor_sensors_root=args.vendor_dir,
            out_path=built_pack,
            persist_root=args.persist_dir,
        )
        resolved_sensors_pack = built_pack
        print(
            f"[sensors] Built erhai-sensors.pack: {built_pack} "
            f"({sp_info['size_bytes']:,} B, {sp_info['file_count']} files, registry={sp_info['registry_file_count']})"
        )
    else:
        sibling_pack = args.boot_bin.resolve().parent / "erhai-sensors.pack"
        if sibling_pack.is_file():
            sp_info = sp_mod.inspect_sensor_pack(sibling_pack)
            if sp_info["ok"]:
                resolved_sensors_pack = sibling_pack
                print(
                    f"[sensors] Auto-detected sibling erhai-sensors.pack: {sibling_pack} "
                    f"({sp_info['size_bytes']:,} B, {sp_info['file_count']} files, registry={sp_info['registry_file_count']})"
                )
            else:
                print(
                    f"[WARN] Ignoring invalid sibling {sibling_pack}: " + "; ".join(sp_info["errors"]),
                    file=sys.stderr,
                )

    if resolved_sensors_pack is None:
        print(
            "[WARN] Pitfall #82: No erhai-sensors.pack staged into ::/EFI/DARWIN/erhai-sensors.pack!\n"
            "       On fresh installs, auto-rotation (sm8750-rotated) and ALS auto-brightness WILL NOT WORK without it.\n"
            "       Pass --sensors-pack <path> or --vendor-dir <vendor_a_dir> [--persist-dir <persist_dir>].",
            file=sys.stderr,
        )

    esp_path = work / "esp.fat"
    nvram_path = work / "macos_nvram.img"
    id_path = work / "IDENTITY.BIN"

    resolved_scan_dir: Path | None = None
    if args.scan_dir is not None:
        if not ((args.scan_dir / "disk.json").is_file() and (args.scan_dir / "root-inventory.json").is_file()):
            sys.exit(f"ERROR: --scan-dir must contain disk.json and root-inventory.json: {args.scan_dir}")
        resolved_scan_dir = args.scan_dir.resolve()
    else:
        for cand_scan in (args.boot_bin.resolve().parent.parent / "volumes", args.boot_bin.resolve().parent / "scan"):
            if (cand_scan / "disk.json").is_file() and (cand_scan / "root-inventory.json").is_file():
                resolved_scan_dir = cand_scan
                print(f"[ota-scan] Auto-detected diskless OTA scan anchor: {resolved_scan_dir}")
                break

    print(f"[1/4] Building {args.esp_mib} MiB FAT32 esp.fat + {args.nvram_mib} MiB macos_nvram.img...")
    build_esp_fat(
        esp_path,
        boot_bin=args.boot_bin,
        unixnu_efi=args.unixnu_efi,
        identity_file=id_path,
        sensors_pack=resolved_sensors_pack,
        scan_dir=resolved_scan_dir,
        esp_mib=args.esp_mib,
    )
    with nvram_path.open("wb") as nf:
        nf.truncate(args.nvram_mib * 1024 * 1024)

    disk_sparse_path: Path | None = None
    disk_header_path: Path | None = None
    part_sectors: int | None = None
    if args.disk_img:
        if not args.disk_img.is_file():
            sys.exit(f"ERROR: --disk-img not found: {args.disk_img}")
        part_sectors = _resolve_macos_partition_sectors(
            cli_partition_sectors=args.partition_sectors,
            config_path=args.config,
            work_dir=work,
        )
        print(
            f"[2/4] Encoding {args.disk_img} into UniXNU persistent store "
            f"(disk.sparse + disk-header.sparse for {part_sectors} x 4K sectors)..."
        )
        disk_sparse_path = work / "disk.sparse"
        disk_header_path = work / "disk-header.sparse"
        sp = write_android_sparse_pair(
            args.disk_img,
            disk_sparse_path,
            disk_header_path,
            partition_sectors=part_sectors,
            require_mib_aligned=True,
        )
        print(
            f"  Store ready: {sp['disk_pages']} disk pages + 1 header + {sp['bitmap_blocks']} bitmap blocks "
            f"(<= {sp['partition_sectors']} partition sectors), {sp['present_pages']} non-zero pages -> "
            f"disk.sparse ({sp['body_sparse_bytes']:,} B, {sp['chunks']} chunks) + "
            f"disk-header.sparse ({sp['header_sparse_bytes']:,} B)"
        )
    else:
        print("[2/4] Skipping disk.sparse (pass --disk-img $OUT/desktop/volumes/disk.img for full Stage 2B).")

    signed_boot = None
    match_rb = args.match_reference_rollback and not args.require_rollback_zero
    if args.raw_esp_boot:
        signed_boot = work / args.signed_boot_name
        if args.unlocked_bl:
            print(f"[3/4] Packing 96 MiB unlocked-BL GKI v4 boot image -> {signed_boot.name}...")
            tmp_v4 = work / ".boot-elden-esp-v4.raw"
            subprocess.run(
                [
                    sys.executable,
                    str(_SCRIPT_DIR / "elden-sign-boot.py"),
                    "repack-v4",
                    "--input",
                    str(args.raw_esp_boot),
                    "--output",
                    str(tmp_v4),
                ],
                check=True,
            )
            raw_v4 = tmp_v4.read_bytes()
            tmp_v4.unlink(missing_ok=True)
            part_bytes = 100_663_296
            if len(raw_v4) > part_bytes:
                sys.exit(f"ERROR: GKI v4 boot payload ({len(raw_v4)} B) exceeds 96 MiB ({part_bytes} B)")
            signed_boot.write_bytes(raw_v4 + b"\x00" * (part_bytes - len(raw_v4)))
        else:
            bundled_key = _SCRIPT_DIR.parent / "keys/aosp_testkey_rsa4096.pem"
            resolved_avb_key = args.avb_key or (bundled_key if bundled_key.is_file() else None)
            if not args.stock_boot or not resolved_avb_key:
                sys.exit("ERROR: --raw-esp-boot requires both --stock-boot and --avb-key (or pass --unlocked-bl for Route 2)")
            print(f"[3/4] Signing 96 MiB ESP-loader boot image -> {signed_boot.name}...")
            sign_cmd = [
                sys.executable,
                str(_SCRIPT_DIR / "elden-sign-boot.py"),
                "sign",
                "--input",
                str(args.raw_esp_boot),
                "--output",
                str(signed_boot),
                "--key",
                str(resolved_avb_key),
                "--reference",
                str(args.stock_boot),
            ]
            if match_rb:
                sign_cmd.append("--match-reference-rollback")
            subprocess.run(sign_cmd, check=True)
    else:
        print("[3/4] Skipping boot_a signing (pass --raw-esp-boot + --stock-boot + --avb-key, or --unlocked-bl).")

    if __package__:
        from .verify_release import requires_gunyah_pair
    else:
        from verify_release import requires_gunyah_pair
    factory_docker = requires_gunyah_pair(args.unixnu_efi) or requires_gunyah_pair(args.boot_bin)
    if factory_docker or not args.skip_gate:
        print("[4/4] Running mandatory pre-flash gate (verify_release.py)...")
        gate_cmd = [
            sys.executable,
            str(_SCRIPT_DIR / "verify_release.py"),
            "--config",
            str(args.config),
            "--boot-bin",
            str(args.boot_bin),
            "--profile",
            args.profile,
            "--esp-fat",
            str(esp_path),
        ]
        if factory_docker:
            gate_cmd.extend(["--factory-docker", "--unixnu-efi", str(args.unixnu_efi)])
        if resolved_sensors_pack:
            gate_cmd.extend(["--sensors-pack", str(resolved_sensors_pack)])
        if args.allow_unlisted_lenovo_mbn:
            gate_cmd.append("--allow-unlisted-lenovo-mbn")
        if signed_boot:
            gate_cmd.extend(["--boot-a", str(signed_boot)])
            if args.unlocked_bl:
                gate_cmd.append("--unlocked-bl")
            elif match_rb and args.stock_boot:
                gate_cmd.extend(["--match-reference", str(args.stock_boot)])
        if disk_sparse_path and disk_header_path:
            gate_cmd.extend([
                "--disk-sparse",
                str(disk_sparse_path),
                "--disk-header-sparse",
                str(disk_header_path),
            ])
            if part_sectors is not None:
                gate_cmd.extend(["--macos-partition-sectors", str(part_sectors)])
        subprocess.run(gate_cmd, check=True)

    print(f"PASS ✅ Stage 2B artifacts ready in {work}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
