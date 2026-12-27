#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Safe LUN0 GPT inspector & macOS partition carver for Lenovo Legion Y700 Gen 4 (TB322FC / elden).

Zero external dependencies (Python 3.11+ stdlib only).

Reads a 9008 backup of TB322FC LUN0 primary GPT (`gpt_main0.bin`, 4096-byte sectors),
cryptographically verifies CRC32 headers/entries and proves protected Lenovo partitions
`sda1..sda15` (`LBA 6..5,972,391`) match `boards/elden/board.toml` 100% unchanged, then
carves `sda16` (`userdata`) into:
  - `sda16` `userdata`    (shrunk Android userdata placeholder, default 1 GiB -> ends at 6,234,535)
  - `sda17` `macos_esp`   (1 GiB FAT32 EFI System Partition, starts at >= 6,000,000)
  - `sda18` `macos_nvram` (8 MiB raw boot-guard / NVRAM partition)
  - `sda19` `macos`       (remaining UFS capacity for Apple APFS container:
                           447.74 GiB on 512 GB SKU / 209.40 GiB on 256 GB SKU at --userdata-gib 1)

Safety guarantees:
  - Primary output `gpt0_macos_primary.bin` is STRICTLY 24,576 bytes (LBA 0..5 ONLY:
    Protective MBR + Primary GPT Header + 128-entry Partition Array). It contains ZERO
    bytes at LBA 6+, making it physically impossible to overwrite `sda1` (`proinfo`).
  - Original 128-byte descriptors for `sda1..sda15` are copied byte-for-byte verbatim.
  - All generated qdl XMLs carry `file_sector_offset="0"` and pass `verify_release.py --xml`.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import struct
import sys
import tomllib
import uuid
import xml.etree.ElementTree as ET
import zlib
from pathlib import Path

SECTOR_SIZE = 4096
GPT_HEADER_FMT = "<8sIIIIQQQQ16sQIII"
GPT_HEADER_SIZE = 92
GPT_ENTRY_SIZE = 128
MAX_ENTRIES_4_SECTORS = (4 * SECTOR_SIZE) // GPT_ENTRY_SIZE  # 128 entries in LBA 2..5
PRIMARY_GPT_BYTES = 6 * SECTOR_SIZE  # 24,576 B (LBA 0..5)
BACKUP_GPT_BYTES = 5 * SECTOR_SIZE   # 20,480 B (4 entry sectors + 1 backup header sector)

PROTECTED_FIRST_LBA = 6
PROTECTED_LAST_LBA = 5_972_391
USERDATA_FIRST_LBA = 5_972_392
MIN_ESP_START_LBA = 6_000_000  # Matches elden-ota kMinAllowedEspStartLba safety fence
ALIGN_SECTORS = (2 * 1024 * 1024) // SECTOR_SIZE  # 2 MiB = 512 x 4K sectors
MIN_MACOS_GIB = 64
MIB = 1024 * 1024


def macos_store_capacity_mib(macos_partition_bytes: int) -> int:
    """Compute the largest whole-MiB macOS disk.img whose UniXNU persistent store fits in macos_partition_bytes.

    Mirrors upstream `image/system_disk.py::store_pages()` (PersistOverlay.h):
      total_blocks = 1 (SHNGDATA header) + ceil(pages / (8 * 4096)) (bitmap) + pages
    """
    blocks = macos_partition_bytes // SECTOR_SIZE
    if blocks <= 2:
        return 0
    pages = blocks - 1 - -(-blocks // (8 * SECTOR_SIZE + 1))
    while 1 + -(-pages // (8 * SECTOR_SIZE)) + pages > blocks:
        pages -= 1
    pages_per_mib = MIB // SECTOR_SIZE  # 256
    return pages // pages_per_mib

GUID_EFI_SYSTEM = uuid.UUID("C12A7328-F81F-11D2-BA4B-00A0C93EC93B")
GUID_BASIC_DATA = uuid.UUID("0FC63DAF-8483-4772-8E79-3D69D8477DE4")
GUID_MACOS_NVRAM = uuid.UUID("7E0056A9-C6BC-4A77-BDBA-D5535F1C827B")
GUID_APPLE_APFS = uuid.UUID("7C3457EF-0000-11AA-AA11-00306543ECAC")

_REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_BOARD_TOML = _REPO_ROOT / "boards/elden/board.toml"


def _crc32(data: bytes) -> int:
    return zlib.crc32(data) & 0xFFFFFFFF


def _decode_gpt_name(raw72: bytes) -> str:
    txt = raw72.decode("utf-16-le", errors="replace")
    nul = txt.find("\x00")
    return txt[:nul] if nul >= 0 else txt


def _encode_gpt_name(name: str) -> bytes:
    enc = name.encode("utf-16-le")
    if len(enc) > 72:
        raise ValueError(f"GPT partition name too long ({name!r})")
    return enc.ljust(72, b"\x00")


def _deterministic_part_guid(disk_guid: uuid.UUID, label: str, first_lba: int) -> uuid.UUID:
    digest = hashlib.sha256(disk_guid.bytes + f":{label}:{first_lba}".encode("utf-8")).digest()
    b = bytearray(digest[:16])
    b[6] = (b[6] & 0x0F) | 0x50  # RFC 4122 version 5
    b[8] = (b[8] & 0x3F) | 0x80  # RFC 4122 variant
    return uuid.UUID(bytes=bytes(b))


def _pack_entry(
    type_guid: uuid.UUID,
    unique_guid: uuid.UUID,
    first_lba: int,
    last_lba: int,
    attrs: int,
    name: str,
) -> bytes:
    return struct.pack(
        "<16s16sQQQ72s",
        type_guid.bytes_le,
        unique_guid.bytes_le,
        first_lba,
        last_lba,
        attrs,
        _encode_gpt_name(name),
    )


def _unpack_entry(raw128: bytes, index_1based: int) -> dict | None:
    t_le, u_le, first_lba, last_lba, attrs, name_raw = struct.unpack("<16s16sQQQ72s", raw128)
    if t_le == b"\x00" * 16:
        return None
    return {
        "number": index_1based,
        "type_guid": str(uuid.UUID(bytes_le=t_le)),
        "unique_guid": str(uuid.UUID(bytes_le=u_le)),
        "first_lba": first_lba,
        "last_lba": last_lba,
        "num_sectors": last_lba - first_lba + 1,
        "attrs": attrs,
        "name": _decode_gpt_name(name_raw),
        "raw": raw128,
    }


def load_protected_contract(board_toml: Path) -> list[dict]:
    cfg = tomllib.loads(board_toml.read_text(encoding="utf-8"))
    prot = cfg.get("installer", {}).get("protected", [])
    if len(prot) != 15:
        raise ValueError(f"{board_toml}: expected 15 [[installer.protected]] entries, found {len(prot)}")
    return prot


def inspect_lun0_gpt(gpt_main_bytes: bytes, board_toml: Path = DEFAULT_BOARD_TOML) -> dict:
    """Validate a LUN0 primary GPT binary and verify sda1..sda15 match board.toml."""
    if len(gpt_main_bytes) < PRIMARY_GPT_BYTES or len(gpt_main_bytes) % SECTOR_SIZE != 0:
        raise ValueError(
            f"GPT image size {len(gpt_main_bytes)} must be >= {PRIMARY_GPT_BYTES} B (6x4K sectors) "
            f"and a multiple of {SECTOR_SIZE} B"
        )

    mbr = gpt_main_bytes[:SECTOR_SIZE]
    if mbr[510:512] != b"\x55\xaa":
        raise ValueError("Missing Protective MBR signature 0x55AA at LBA 0 offset 510")

    hdr_sector = gpt_main_bytes[SECTOR_SIZE : 2 * SECTOR_SIZE]
    (
        sig,
        rev,
        hdr_size,
        hdr_crc,
        reserved,
        current_lba,
        backup_lba,
        first_usable,
        last_usable,
        disk_guid_le,
        part_entry_lba,
        num_entries,
        entry_size,
        entries_crc,
    ) = struct.unpack(GPT_HEADER_FMT, hdr_sector[:GPT_HEADER_SIZE])

    if sig != b"EFI PART":
        raise ValueError(f"Missing 'EFI PART' signature at LBA 1 (4K offset 4096); got {sig!r}")
    if hdr_size != GPT_HEADER_SIZE:
        raise ValueError(f"Unexpected GPT header_size={hdr_size} (expected {GPT_HEADER_SIZE})")

    zeroed_hdr = hdr_sector[:16] + b"\x00\x00\x00\x00" + hdr_sector[20:hdr_size]
    calc_hdr_crc = _crc32(zeroed_hdr)
    if calc_hdr_crc != hdr_crc:
        raise ValueError(f"Primary GPT header CRC32 mismatch: got {calc_hdr_crc:#010x}, expected {hdr_crc:#010x}")

    if current_lba != 1 or first_usable != PROTECTED_FIRST_LBA or part_entry_lba != 2:
        raise ValueError(
            f"Unexpected LUN0 GPT geometry: current_lba={current_lba}, first_usable={first_usable}, "
            f"part_entry_lba={part_entry_lba} (expected 1, 6, 2)"
        )
    if entry_size != GPT_ENTRY_SIZE or not (16 <= num_entries <= MAX_ENTRIES_4_SECTORS):
        raise ValueError(
            f"Unsupported GPT entry table: num_entries={num_entries}, entry_size={entry_size} "
            f"(expected <= {MAX_ENTRIES_4_SECTORS} entries of {GPT_ENTRY_SIZE} B in LBA 2..5)"
        )

    entries_bytes_len = num_entries * entry_size
    entries_raw = gpt_main_bytes[2 * SECTOR_SIZE : 2 * SECTOR_SIZE + entries_bytes_len]
    calc_entries_crc = _crc32(entries_raw)
    if calc_entries_crc != entries_crc:
        raise ValueError(
            f"Primary GPT partition array CRC32 mismatch: got {calc_entries_crc:#010x}, expected {entries_crc:#010x}"
        )

    partitions: list[dict] = []
    for idx in range(num_entries):
        raw128 = entries_raw[idx * GPT_ENTRY_SIZE : (idx + 1) * GPT_ENTRY_SIZE]
        ent = _unpack_entry(raw128, idx + 1)
        if ent is not None:
            partitions.append(ent)

    expected_prot = load_protected_contract(board_toml)
    if len(partitions) < 16:
        raise ValueError(f"Expected at least 16 partitions (sda1..sda16) on TB322FC LUN0, found {len(partitions)}")

    for exp, got in zip(expected_prot, partitions[:15]):
        if (
            got["number"] != exp["number"]
            or got["name"] != exp["name"]
            or got["first_lba"] != exp["first"]
            or got["last_lba"] != exp["last"]
        ):
            raise ValueError(
                f"REDLINE MISMATCH on protected partition sda{exp['number']}: "
                f"got ({got['name']!r}, {got['first_lba']}..{got['last_lba']}), "
                f"expected ({exp['name']!r}, {exp['first']}..{exp['last']})"
            )

    p16 = partitions[15]
    if p16["number"] != 16 or p16["name"] != "userdata" or p16["first_lba"] != USERDATA_FIRST_LBA:
        raise ValueError(
            f"Unexpected sda16 entry: got ({p16['name']!r}, {p16['first_lba']}..{p16['last_lba']}), "
            f"expected ('userdata', {USERDATA_FIRST_LBA}..)"
        )

    if backup_lba != last_usable + 5:
        raise ValueError(
            f"Unexpected backup_lba={backup_lba} vs last_usable_lba={last_usable} (expected last_usable + 5)"
        )

    total_sectors = backup_lba + 1
    approx_gb = round((total_sectors * SECTOR_SIZE) / 1_000_000_000)
    if total_sectors > 180_000_000:
        sku = "1TB"
    elif total_sectors > 90_000_000:
        sku = "512GB"
    else:
        sku = "256GB"
    return {
        "sku_guess": sku,
        "approx_decimal_gb": approx_gb,
        "total_sectors": total_sectors,
        "revision": rev,
        "reserved": reserved,
        "current_lba": current_lba,
        "backup_lba": backup_lba,
        "first_usable_lba": first_usable,
        "last_usable_lba": last_usable,
        "disk_guid": str(uuid.UUID(bytes_le=disk_guid_le)),
        "num_entries": num_entries,
        "entry_size": entry_size,
        "partitions": [{k: v for k, v in p.items() if k != "raw"} for p in partitions],
    }


def resolve_lun4_boot_geometry(
    *,
    slot: str = "a",
    gpt4_path: Path | None = None,
    rawprogram4_path: Path | None = None,
) -> dict:
    """Resolve LUN4 boot_{a,b} start_sector & num_sectors from device gpt_main4.bin / rawprogram4.xml."""
    if slot not in ("a", "b"):
        raise ValueError(f"Unsupported Android slot {slot!r} (expected 'a' or 'b')")
    label = f"boot_{slot}"
    if gpt4_path is not None:
        data = gpt4_path.read_bytes()
        if len(data) < SECTOR_SIZE * 2 or data[SECTOR_SIZE : SECTOR_SIZE + 8] != b"EFI PART":
            raise ValueError(f"Invalid LUN4 GPT header in {gpt4_path}")
        num_entries, entry_sz = struct.unpack_from("<II", data, SECTOR_SIZE + 80)
        entries_lba = struct.unpack_from("<Q", data, SECTOR_SIZE + 72)[0]
        base = entries_lba * SECTOR_SIZE
        for i in range(num_entries):
            off = base + i * entry_sz
            if off + 128 > len(data):
                break
            if data[off : off + 16] == b"\x00" * 16:
                continue
            first_lba, last_lba = struct.unpack_from("<QQ", data, off + 32)
            name = data[off + 56 : off + 128].decode("utf-16-le", "replace").rstrip("\x00")
            if name == label:
                return {"label": label, "lun": 4, "start_sector": first_lba, "num_sectors": last_lba - first_lba + 1}
        raise ValueError(f"Partition '{label}' not found in LUN4 GPT {gpt4_path}")
    if rawprogram4_path is not None:
        root = ET.parse(rawprogram4_path).getroot()
        for elem in root.iter("program"):
            if elem.attrib.get("physical_partition_number") == "4" and elem.attrib.get("label") == label:
                return {
                    "label": label,
                    "lun": 4,
                    "start_sector": int(elem.attrib["start_sector"]),
                    "num_sectors": int(elem.attrib["num_partition_sectors"]),
                }
        raise ValueError(f"Partition '{label}' not found in LUN4 XML {rawprogram4_path}")
    if slot == "b":
        raise ValueError(
            "Slot 'b' requires --gpt4 <gpt_main4.bin> or --rawprogram4 <rawprogram4.xml> "
            "so boot_b start_sector comes directly from your tablet's LUN4 GPT (never hardcoded)."
        )
    return {"label": "boot_a", "lun": 4, "start_sector": 113318, "num_sectors": 24576}


def carve_lun0_gpt(
    gpt_main_bytes: bytes,
    *,
    board_toml: Path = DEFAULT_BOARD_TOML,
    userdata_gib: int = 1,
    macos_esp_start_lba: int | None = None,
    esp_mib: int = 1024,
    nvram_mib: int = 8,
    boot_target: dict | None = None,
) -> dict:
    """Build primary (24 KiB, LBA 0..5) & backup (20 KiB) LUN0 GPT blobs carving sda17..sda19."""
    info = inspect_lun0_gpt(gpt_main_bytes, board_toml=board_toml)
    if esp_mib < 512 or (esp_mib * 1024 * 1024) % (ALIGN_SECTORS * SECTOR_SIZE) != 0:
        raise ValueError(f"esp_mib={esp_mib} must be >= 512 MiB and 2 MiB-aligned")
    if nvram_mib != 8:
        raise ValueError(f"nvram_mib={nvram_mib} must be 8 MiB (2048 x 4K sectors) for boot-guard contract")

    esp_sectors = (esp_mib * 1024 * 1024) // SECTOR_SIZE
    nvram_sectors = (nvram_mib * 1024 * 1024) // SECTOR_SIZE

    if macos_esp_start_lba is not None:
        if macos_esp_start_lba % ALIGN_SECTORS != 0:
            raise ValueError(f"macos_esp_start_lba={macos_esp_start_lba} must be 2 MiB ({ALIGN_SECTORS}-sector) aligned")
        esp_start = macos_esp_start_lba
        userdata_sectors = esp_start - USERDATA_FIRST_LBA
    else:
        if userdata_gib < 1:
            raise ValueError(
                f"userdata_gib={userdata_gib} must be >= 1 GiB so macos_esp starts at LBA >= {MIN_ESP_START_LBA}"
            )
        userdata_sectors = (userdata_gib * 1024 * 1024 * 1024) // SECTOR_SIZE
        esp_start = USERDATA_FIRST_LBA + userdata_sectors

    if esp_start < MIN_ESP_START_LBA or userdata_sectors < 65536:
        raise ValueError(
            f"Refusing macos_esp start LBA {esp_start} (< {MIN_ESP_START_LBA} safety fence)"
        )

    userdata_end = esp_start - 1
    esp_end = esp_start + esp_sectors - 1
    nvram_start = esp_end + 1
    nvram_end = nvram_start + nvram_sectors - 1
    macos_start = nvram_end + 1
    macos_end = info["last_usable_lba"]
    macos_sectors = macos_end - macos_start + 1

    min_macos_sectors = (MIN_MACOS_GIB * 1024 * 1024 * 1024) // SECTOR_SIZE
    if macos_sectors < min_macos_sectors:
        raise ValueError(
            f"Carved sda19 macos partition is too small ({macos_sectors * SECTOR_SIZE / (1024**3):.2f} GiB < {MIN_MACOS_GIB} GiB); "
            f"reduce --userdata-gib"
        )

    # Strict redline assertion: zero overlap with protected sda1..sda15 [6..5,972,391].
    for label, s_lba, e_lba in (
        ("userdata", USERDATA_FIRST_LBA, userdata_end),
        ("macos_esp", esp_start, esp_end),
        ("macos_nvram", nvram_start, nvram_end),
        ("macos", macos_start, macos_end),
    ):
        if s_lba <= PROTECTED_LAST_LBA or e_lba > info["last_usable_lba"] or s_lba > e_lba:
            raise AssertionError(f"REDLINE VIOLATION on {label}: [{s_lba}..{e_lba}]")

    num_entries = info["num_entries"]
    if num_entries < 19:
        raise ValueError(f"GPT num_entries={num_entries} < 19; cannot hold sda1..sda19")

    orig_entries = gpt_main_bytes[2 * SECTOR_SIZE : 2 * SECTOR_SIZE + num_entries * GPT_ENTRY_SIZE]
    new_entries = bytearray(4 * SECTOR_SIZE)
    # Copy sda1..sda15 (indices 0..14) verbatim byte-for-byte.
    new_entries[: 15 * GPT_ENTRY_SIZE] = orig_entries[: 15 * GPT_ENTRY_SIZE]

    # Preserve sda16 userdata's original type_guid, unique_guid, and attrs; update only ending_lba.
    orig_p16 = orig_entries[15 * GPT_ENTRY_SIZE : 16 * GPT_ENTRY_SIZE]
    p16_t_le, p16_u_le, _p16_first, _p16_last, p16_attrs, _p16_name = struct.unpack("<16s16sQQQ72s", orig_p16)
    new_entries[15 * GPT_ENTRY_SIZE : 16 * GPT_ENTRY_SIZE] = _pack_entry(
        uuid.UUID(bytes_le=p16_t_le),
        uuid.UUID(bytes_le=p16_u_le),
        USERDATA_FIRST_LBA,
        userdata_end,
        p16_attrs,
        "userdata",
    )

    disk_uuid = uuid.UUID(info["disk_guid"])
    s17_entry = _pack_entry(
        GUID_EFI_SYSTEM,
        _deterministic_part_guid(disk_uuid, "macos_esp", esp_start),
        esp_start,
        esp_end,
        0,
        "macos_esp",
    )
    s18_entry = _pack_entry(
        GUID_MACOS_NVRAM,
        _deterministic_part_guid(disk_uuid, "macos_nvram", nvram_start),
        nvram_start,
        nvram_end,
        0,
        "macos_nvram",
    )
    s19_entry = _pack_entry(
        GUID_APPLE_APFS,
        _deterministic_part_guid(disk_uuid, "macos", macos_start),
        macos_start,
        macos_end,
        0,
        "macos",
    )
    new_entries[16 * GPT_ENTRY_SIZE : 17 * GPT_ENTRY_SIZE] = s17_entry
    new_entries[17 * GPT_ENTRY_SIZE : 18 * GPT_ENTRY_SIZE] = s18_entry
    new_entries[18 * GPT_ENTRY_SIZE : 19 * GPT_ENTRY_SIZE] = s19_entry

    active_entries_slice = bytes(new_entries[: num_entries * GPT_ENTRY_SIZE])
    entries_crc = _crc32(active_entries_slice)

    def _build_hdr_sector(cur_lba: int, alt_lba: int, pe_lba: int) -> bytes:
        hdr_wo_crc = struct.pack(
            GPT_HEADER_FMT,
            b"EFI PART",
            info["revision"],
            GPT_HEADER_SIZE,
            0,
            info["reserved"],
            cur_lba,
            alt_lba,
            info["first_usable_lba"],
            info["last_usable_lba"],
            disk_uuid.bytes_le,
            pe_lba,
            num_entries,
            GPT_ENTRY_SIZE,
            entries_crc,
        )
        crc = _crc32(hdr_wo_crc)
        hdr = hdr_wo_crc[:16] + struct.pack("<I", crc) + hdr_wo_crc[20:]
        return hdr.ljust(SECTOR_SIZE, b"\x00")

    backup_lba = info["backup_lba"]
    backup_pe_lba = backup_lba - 4
    primary_hdr_sec = _build_hdr_sector(1, backup_lba, 2)
    backup_hdr_sec = _build_hdr_sector(backup_lba, 1, backup_pe_lba)

    # Primary blob: strictly 6 sectors (LBA 0..5 = 24,576 B); LBA 0 protective MBR preserved verbatim.
    primary_blob = gpt_main_bytes[:SECTOR_SIZE] + primary_hdr_sec + bytes(new_entries)
    assert len(primary_blob) == PRIMARY_GPT_BYTES
    # Verify sda1..sda15 bytes in primary_blob are 100% byte-identical to input.
    assert primary_blob[2 * SECTOR_SIZE : 2 * SECTOR_SIZE + 15 * GPT_ENTRY_SIZE] == orig_entries[: 15 * GPT_ENTRY_SIZE]

    # Backup blob: 4 entry sectors (backup_lba-4 .. backup_lba-1) + 1 backup header sector (backup_lba).
    backup_blob = bytes(new_entries) + backup_hdr_sec
    assert len(backup_blob) == BACKUP_GPT_BYTES

    # Self-verify generated primary GPT against board.toml redlines before returning.
    verified_info = inspect_lun0_gpt(primary_blob, board_toml=board_toml)

    macos_partition_bytes = macos_sectors * SECTOR_SIZE
    macos_disk_size_mib = macos_store_capacity_mib(macos_partition_bytes)
    macos_disk_pages = (macos_disk_size_mib * MIB) // SECTOR_SIZE
    macos_bitmap_blocks = (macos_disk_pages + (8 * SECTOR_SIZE) - 1) // (8 * SECTOR_SIZE)
    macos_store_overhead_sectors = 1 + macos_bitmap_blocks

    layout = {
        "sku_guess": verified_info["sku_guess"],
        "disk_guid": verified_info["disk_guid"],
        "sector_size": SECTOR_SIZE,
        "backup_gpt_start_lba": backup_pe_lba,
        "backup_gpt_num_sectors": 5,
        "backup_header_lba": backup_lba,
        "last_usable_lba": macos_end,
        "userdata": {
            "partition": "sda16",
            "start_sector": USERDATA_FIRST_LBA,
            "end_sector": userdata_end,
            "num_sectors": userdata_sectors,
            "size_gib": round(userdata_sectors * SECTOR_SIZE / (1024**3), 2),
        },
        "macos_esp": {
            "partition": "sda17",
            "lun": 0,
            "start_sector": esp_start,
            "end_sector": esp_end,
            "num_sectors": esp_sectors,
            "size_mib": (esp_sectors * SECTOR_SIZE) // (1024 * 1024),
        },
        "macos_nvram": {
            "partition": "sda18",
            "lun": 0,
            "start_sector": nvram_start,
            "end_sector": nvram_end,
            "num_sectors": nvram_sectors,
            "size_mib": (nvram_sectors * SECTOR_SIZE) // (1024 * 1024),
        },
        "macos": {
            "partition": "sda19",
            "lun": 0,
            "start_sector": macos_start,
            "end_sector": macos_end,
            "num_sectors": macos_sectors,
            "partition_size_mib": macos_partition_bytes // MIB,
            "size_mib": macos_disk_size_mib,
            "disk_size_mib": macos_disk_size_mib,
            "store_overhead_sectors": macos_store_overhead_sectors,
            "size_gib": round(macos_partition_bytes / (1024**3), 2),
        },
        "boot_a": boot_target or {
            "label": "boot_a",
            "lun": 4,
            "start_sector": 113318,
            "num_sectors": 24576,
        },
    }
    return {
        "primary_blob": primary_blob,
        "backup_blob": backup_blob,
        "layout": layout,
        "inspected": verified_info,
    }


def render_qdl_xmls(layout: dict, signed_boot_filename: str = "boot-elden-esp-signed.img") -> dict[str, str]:
    esp = layout["macos_esp"]
    nvr = layout["macos_nvram"]
    mac = layout["macos"]
    ba = layout["boot_a"]
    bak_start = layout["backup_gpt_start_lba"]
    bak_cnt = layout["backup_gpt_num_sectors"]

    gpt_xml = (
        '<?xml version="1.0" ?>\n'
        "<!-- LUN0 GPT metadata update ONLY (LBA 0..5 primary + 5-sector backup GPT).\n"
        "     Contains ZERO writes to protected Lenovo partitions sda1..sda15 (LBA 6..5,972,391).\n"
        "     Pitfall #78: Flash in ONE qdl session with flash_stage2b_full.xml\n"
        "     (`qdl -s ufs <prog> flash_gpt0_macos.xml flash_stage2b_full.xml`), or pass `-R` (skip-reset)\n"
        "     when flashing GPT alone so qdl does not reset the tablet out of 9008 mid-install! -->\n"
        "<data>\n"
        f'  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="gpt0_macos_primary.bin" label="PrimaryGPT" num_partition_sectors="6" physical_partition_number="0" start_sector="0"/>\n'
        f'  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="gpt0_macos_backup.bin" label="BackupGPT" num_partition_sectors="{bak_cnt}" physical_partition_number="0" start_sector="{bak_start}"/>\n'
        "</data>\n"
    )
    boot_label = ba.get("label", "boot_a")
    stage2b_xml = (
        '<?xml version="1.0" ?>\n'
        f'<!-- Full Stage 2B initial install ({mac["size_gib"]} GiB macOS partition sda19 + 1 GiB ESP + 8 MiB NVRAM + signed {boot_label}).\n'
        "     Combine with flash_gpt0_macos.xml in ONE qdl call: `qdl -s ufs <prog> flash_gpt0_macos.xml flash_stage2b_full.xml`\n"
        "     (or pass `-R` on the GPT step first); NEVER touches sda1..sda15. -->\n"
        "<data>\n"
        f'  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="esp.fat" label="macos_esp" num_partition_sectors="{esp["num_sectors"]}" physical_partition_number="0" sparse="false" start_sector="{esp["start_sector"]}"/>\n'
        f'  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="macos_nvram.img" label="macos_nvram" num_partition_sectors="{nvr["num_sectors"]}" physical_partition_number="0" sparse="false" start_sector="{nvr["start_sector"]}"/>\n'
        f'  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="disk.sparse" label="macos" num_partition_sectors="{mac["num_sectors"]}" physical_partition_number="0" sparse="true" start_sector="{mac["start_sector"]}"/>\n'
        f'  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="disk-header.sparse" label="macos" num_partition_sectors="{mac["num_sectors"]}" physical_partition_number="0" sparse="true" start_sector="{mac["start_sector"]}"/>\n'
        f'  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="{signed_boot_filename}" label="{boot_label}" num_partition_sectors="{ba["num_sectors"]}" physical_partition_number="{ba["lun"]}" sparse="false" start_sector="{ba["start_sector"]}"/>\n'
        "</data>\n"
    )
    esp_xml = (
        '<?xml version="1.0" ?>\n'
        "<!-- Fast iterative flash: updates ONLY macos_esp + macos_nvram (never touches sda1..sda15, sda19, or boot_a). -->\n"
        "<data>\n"
        f'  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="stage2b/esp.fat" label="macos_esp" num_partition_sectors="{esp["num_sectors"]}" physical_partition_number="0" start_sector="{esp["start_sector"]}"/>\n'
        f'  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="stage2b/macos_nvram.img" label="macos_nvram" num_partition_sectors="{nvr["num_sectors"]}" physical_partition_number="0" start_sector="{nvr["start_sector"]}"/>\n'
        "</data>\n"
    )
    toml_snippet = (
        "[partitions.allowed_targets.macos_esp]\n"
        "lun = 0\n"
        f'start_sector = {esp["start_sector"]}\n'
        f'num_sectors = {esp["num_sectors"]}\n\n'
        "[partitions.allowed_targets.macos_nvram]\n"
        "lun = 0\n"
        f'start_sector = {nvr["start_sector"]}\n'
        f'num_sectors = {nvr["num_sectors"]}\n\n'
        "[partitions.allowed_targets.macos]\n"
        "lun = 0\n"
        f'start_sector = {mac["start_sector"]}\n'
        f'num_sectors = {mac["num_sectors"]}\n'
    )
    return {
        "flash_gpt0_macos.xml": gpt_xml,
        "flash_stage2b_full.xml": stage2b_xml,
        "flash_esp.xml": esp_xml,
        "elden_partitions_snippet.toml": toml_snippet,
    }


def update_elden_config_targets(config_path: Path, layout: dict) -> None:
    txt = config_path.read_text(encoding="utf-8")
    for key in ("macos_esp", "macos_nvram", "macos"):
        spec = layout[key]
        pat = re.compile(
            rf"(\[partitions\.allowed_targets\.{re.escape(key)}\]\s*\nlun\s*=\s*0\s*\n)"
            rf"start_sector\s*=\s*\d+\s*\nnum_sectors\s*=\s*\d+",
            re.M,
        )
        if not pat.search(txt):
            raise ValueError(f"Could not locate [partitions.allowed_targets.{key}] block in {config_path}")
        txt = pat.sub(
            rf"\g<1>start_sector = {spec['start_sector']}\nnum_sectors = {spec['num_sectors']}",
            txt,
            count=1,
        )
    config_path.write_text(txt, encoding="utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--gpt-main", type=Path, required=True, help="Backed-up LUN0 primary GPT binary (gpt_main0.bin)")
    ap.add_argument("--board-toml", type=Path, default=DEFAULT_BOARD_TOML, help="Path to boards/elden/board.toml")
    ap.add_argument("--inspect-only", action="store_true", help="Inspect & verify sda1..sda15 redlines without writing")
    ap.add_argument("--out-dir", type=Path, help="Output directory for carved GPT blobs and qdl XMLs")
    ap.add_argument(
        "--userdata-gib",
        type=int,
        default=1,
        help="Shrunk Android sda16 userdata size in GiB (default: 1 GiB pure-macOS layout -> ~920 GiB on 1TB / 447.74 GiB on 512GB / 209.40 GiB on 256GB)",
    )
    ap.add_argument(
        "--macos-esp-start-lba",
        type=int,
        default=None,
        help="Optional explicit 2 MiB-aligned start LBA for sda17 macos_esp (overrides --userdata-gib)",
    )
    ap.add_argument("--esp-mib", type=int, default=1024, help="macos_esp size in MiB (default: 1024)")
    ap.add_argument("--nvram-mib", type=int, default=8, help="macos_nvram size in MiB (must be 8)")
    ap.add_argument(
        "--signed-boot-name",
        default="boot-elden-esp-signed.img",
        help="Filename for boot_{a,b} in generated flash_stage2b_full.xml",
    )
    ap.add_argument("--slot", choices=("a", "b"), default="a", help="Active Android A/B boot slot on LUN4 (default: a)")
    ap.add_argument("--gpt4", type=Path, default=None, help="Optional LUN4 gpt_main4.bin to read exact boot_a/boot_b LBA")
    ap.add_argument("--rawprogram4", type=Path, default=None, help="Optional LUN4 rawprogram4.xml to read exact boot_a/boot_b LBA")
    ap.add_argument(
        "--update-config",
        type=Path,
        default=None,
        help="Optional config/elden_config.toml copy to update [partitions.allowed_targets.*] in place",
    )
    args = ap.parse_args()

    raw = args.gpt_main.read_bytes()
    if args.inspect_only:
        info = inspect_lun0_gpt(raw, board_toml=args.board_toml)
        print(json.dumps(info, indent=2))
        return 0

    if not args.out_dir:
        ap.error("--out-dir is required unless --inspect-only is passed")

    boot_target = resolve_lun4_boot_geometry(slot=args.slot, gpt4_path=args.gpt4, rawprogram4_path=args.rawprogram4)
    res = carve_lun0_gpt(
        raw,
        board_toml=args.board_toml,
        userdata_gib=args.userdata_gib,
        macos_esp_start_lba=args.macos_esp_start_lba,
        esp_mib=args.esp_mib,
        nvram_mib=args.nvram_mib,
        boot_target=boot_target,
    )
    out = args.out_dir
    out.mkdir(parents=True, exist_ok=True)
    (out / "gpt0_macos_primary.bin").write_bytes(res["primary_blob"])
    (out / "gpt0_macos_backup.bin").write_bytes(res["backup_blob"])
    (out / "layout_summary.json").write_text(json.dumps(res["layout"], indent=2) + "\n", encoding="utf-8")

    rendered = render_qdl_xmls(res["layout"], signed_boot_filename=args.signed_boot_name)
    for fname, content in rendered.items():
        (out / fname).write_text(content, encoding="utf-8")

    if args.update_config:
        update_elden_config_targets(args.update_config, res["layout"])

    lay = res["layout"]
    print(f"PASS ✅ Carved LUN0 GPT for TB322FC ({lay['sku_guess']}, protected sda1..sda15 100% untouched):")
    print(f"  sda16 userdata    : LBA {lay['userdata']['start_sector']}..{lay['userdata']['end_sector']} ({lay['userdata']['num_sectors']} sectors, {lay['userdata']['size_gib']} GiB)")
    print(f"  sda17 macos_esp   : LBA {lay['macos_esp']['start_sector']}..{lay['macos_esp']['end_sector']} ({lay['macos_esp']['num_sectors']} sectors, {lay['macos_esp']['size_mib']} MiB)")
    print(f"  sda18 macos_nvram : LBA {lay['macos_nvram']['start_sector']}..{lay['macos_nvram']['end_sector']} ({lay['macos_nvram']['num_sectors']} sectors, {lay['macos_nvram']['size_mib']} MiB)")
    print(
        f"  sda19 macos       : LBA {lay['macos']['start_sector']}..{lay['macos']['end_sector']} "
        f"({lay['macos']['num_sectors']} sectors, {lay['macos']['size_gib']} GiB / "
        f"--disk-size-mib {lay['macos']['disk_size_mib']}, reserving {lay['macos']['store_overhead_sectors']} store blocks)"
    )
    print(f"  Outputs written to: {out}")
    print("  Recommended single-session 9008 flash (Pitfall #78 — avoids mid-flash qdl auto-reset):")
    print(f"    cd {out} && qdl -s ufs <prog_firehose_ddr.elf> flash_gpt0_macos.xml flash_stage2b_full.xml")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
