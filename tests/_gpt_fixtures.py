# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Pure-stdlib synthetic GPT, LUN4, Stage 0, BootShim and Android v4 fixtures.

Kept free of third-party imports (such as ``cryptography``) so GPT/layout/GUI unit tests
never fail with cascading ``ImportError`` when optional crypto packages are absent.
"""
from __future__ import annotations

from pathlib import Path
import struct
import sys
import uuid
import zlib

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

from multiboot.boot_hook_elden import (  # noqa: E402
    ELDEN_RAMOOPS_BASE_U64,
    ERHAI_RAMOOPS_CONSOLE_U64,
    STAGE0_META_MAGIC,
    V4_HEADER_BYTES,
)
from multiboot.gpt_planner import (  # noqa: E402
    GPT_ENTRY_SIZE,
    GPT_HEADER_FMT,
    GPT_HEADER_SIZE,
    SECTOR_SIZE,
    USERDATA_FIRST_LBA,
    load_protected_contract,
)
from multiboot.os_catalog import GUID_ANDROID_USERDATA  # noqa: E402

BOARD_TOML = REPO_ROOT / "boards/elden/board.toml"


def _crc32(data: bytes) -> int:
    return zlib.crc32(data) & 0xFFFFFFFF


def make_synthetic_stock_lun0_gpt(total_sectors: int = 123_871_232, num_entries: int = 32) -> bytes:
    """Build a valid TB322FC stock LUN0 primary GPT (24 KiB) matching boards/elden/board.toml."""
    prot = load_protected_contract(BOARD_TOML)
    last_usable = total_sectors - 6
    backup_lba = total_sectors - 1
    disk_guid = uuid.UUID("11223344-5566-7788-99aa-bbccddeeff00")

    entries = bytearray(4 * SECTOR_SIZE)
    for item in prot:
        idx0 = item["number"] - 1
        tguid = uuid.uuid5(uuid.NAMESPACE_DNS, f"elden.type.{item['name']}")
        uguid = uuid.uuid5(uuid.NAMESPACE_DNS, f"elden.uniq.{item['name']}")
        name_raw = item["name"].encode("utf-16-le").ljust(72, b"\x00")
        entries[idx0 * GPT_ENTRY_SIZE : (idx0 + 1) * GPT_ENTRY_SIZE] = struct.pack(
            "<16s16sQQQ72s", tguid.bytes_le, uguid.bytes_le, item["first"], item["last"], 0, name_raw
        )

    # sda16 userdata
    ud_type = uuid.UUID(GUID_ANDROID_USERDATA)
    ud_uniq = uuid.UUID("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
    ud_name = "userdata".encode("utf-16-le").ljust(72, b"\x00")
    entries[15 * GPT_ENTRY_SIZE : 16 * GPT_ENTRY_SIZE] = struct.pack(
        "<16s16sQQQ72s", ud_type.bytes_le, ud_uniq.bytes_le, USERDATA_FIRST_LBA, last_usable, 0, ud_name
    )

    entries_crc = _crc32(bytes(entries[: num_entries * GPT_ENTRY_SIZE]))
    hdr_wo_crc = struct.pack(
        GPT_HEADER_FMT,
        b"EFI PART", 0x00010000, GPT_HEADER_SIZE, 0, 0,
        1, backup_lba, 6, last_usable, disk_guid.bytes_le, 2, num_entries, GPT_ENTRY_SIZE, entries_crc,
    )
    hdr_crc = _crc32(hdr_wo_crc)
    hdr = (hdr_wo_crc[:16] + struct.pack("<I", hdr_crc) + hdr_wo_crc[20:]).ljust(SECTOR_SIZE, b"\x00")

    mbr = bytearray(SECTOR_SIZE)
    mbr[510:512] = b"\x55\xaa"
    return bytes(mbr) + hdr + bytes(entries)


def overlapping_pair(carved: dict, *, extend_to: int | None = None, edit=None) -> tuple[bytes, bytes]:
    """Simulate userdata being extended without removing the old entries in either GPT."""
    main = bytearray(carved["primary_blob"])
    backup = bytearray(carved["backup_blob"])
    count = struct.unpack_from("<I", main, SECTOR_SIZE + 80)[0]
    last = struct.unpack_from("<Q", main, SECTOR_SIZE + 48)[0]
    entries = main[2 * SECTOR_SIZE:]
    struct.pack_into("<Q", entries, 15 * GPT_ENTRY_SIZE + 40, last if extend_to is None else extend_to)
    if edit:
        edit(entries)
    for buf, start, header in ((main, 2 * SECTOR_SIZE, SECTOR_SIZE), (backup, 0, 4 * SECTOR_SIZE)):
        buf[start:start + len(entries)] = entries
        struct.pack_into("<I", buf, header + 88, _crc32(entries[:count * GPT_ENTRY_SIZE]))
        struct.pack_into("<I", buf, header + 16, 0)
        struct.pack_into("<I", buf, header + 16, _crc32(buf[header:header + GPT_HEADER_SIZE]))
    return bytes(main), bytes(backup)


def make_synthetic_stage0(*, bootconfig_support: bool = True) -> bytes:
    """Build a structurally valid Stage 0 template binary (aligned STAGE0-META-V1 + 8 KiB stack)."""
    code = bytearray(144)
    tail = bytearray(128)
    if bootconfig_support:
        # ARM64 `ldrb w0, [x0, #0x85]` reading `stage0_meta.flags` (Pitfall #156)
        struct.pack_into("<I", tail, 0, 0x39421400)
    return bytes(code) + STAGE0_META_MAGIC + (b"\x00" * (256 + 8192)) + bytes(tail)


def make_synthetic_bootshim(*, poison_erhai: bool = False) -> bytes:
    """Build a synthetic ARM64 BootShim + UEFI FD blob."""
    shim_head = bytearray(4096)
    shim_head[128:143] = b"UEFI SHIM armed"
    if poison_erhai:
        shim_head[256:264] = ERHAI_RAMOOPS_CONSOLE_U64
    else:
        shim_head[256:264] = ELDEN_RAMOOPS_BASE_U64
    fd = bytearray(65536)
    fd[40:44] = b"_FVH"
    total = len(shim_head) + len(fd)
    struct.pack_into("<IIQQQ", shim_head, 0, 0xD503201F, 0x14000010, 0, total, 0x8)
    shim_head[56:60] = b"ARMd"
    return bytes(shim_head) + bytes(fd)


def make_synthetic_android_v4_boot() -> tuple[bytes, bytes]:
    """Build a synthetic stock Android GKI v4 boot_a image and return (boot_v4_bytes, orig_kernel)."""
    klen = 256 * 1024
    kern = bytearray(klen)
    orig_code1 = 0x14000040  # b +0x100
    struct.pack_into("<IIQQQ", kern, 0, 0xFA405A4D, orig_code1, 0, klen, 0xA)
    kern[56:60] = b"ARMd"
    for off in range(64, klen, 64):
        kern[off : off + 4] = struct.pack("<I", off)
    hdr = bytearray(4096)
    struct.pack_into("<8sIIII16sI", hdr, 0, b"ANDROID!", klen, 0, 0, V4_HEADER_BYTES, b"\x00" * 16, 4)
    return bytes(hdr) + bytes(kern), bytes(kern)


def build_synthetic_lun4_gpt(boot_a_start: int = 113318, boot_b_start: int = 200000) -> bytes:
    """Build a valid 4096-byte-sector LUN4 primary GPT (6 sectors) with boot_a and boot_b."""
    sec = 4096
    mbr = bytearray(sec)
    mbr[510:512] = b"\x55\xaa"

    entries = bytearray(4 * sec)
    for idx, (name, first_lba) in enumerate((("boot_a", boot_a_start), ("boot_b", boot_b_start))):
        last_lba = first_lba + 24576 - 1
        tguid = uuid.UUID("11111111-2222-3333-4444-555555555555").bytes_le
        uguid = uuid.uuid4().bytes_le
        raw_name = name.encode("utf-16-le").ljust(72, b"\x00")
        entries[idx * 128 : (idx + 1) * 128] = struct.pack(
            "<16s16sQQQ72s", tguid, uguid, first_lba, last_lba, 0, raw_name
        )

    num_entries = 128
    entries_crc = _crc32(bytes(entries[: num_entries * 128]))
    hdr_wo_crc = struct.pack(
        "<8sIIIIQQQQ16sQIII",
        b"EFI PART",
        0x00010000,
        92,
        0,
        0,
        1,
        1_000_000,
        6,
        999_995,
        uuid.uuid4().bytes_le,
        2,
        num_entries,
        128,
        entries_crc,
    )
    hdr_crc = _crc32(hdr_wo_crc)
    hdr = (hdr_wo_crc[:16] + struct.pack("<I", hdr_crc) + hdr_wo_crc[20:]).ljust(sec, b"\x00")
    return bytes(mbr) + hdr + bytes(entries)


def make_lun4_backup_from_primary(primary: bytes) -> bytes:
    """Build a matching 5-sector LUN4 backup GPT blob from a valid 6-sector primary GPT."""
    sec = 4096
    entries = primary[2 * sec : 6 * sec]
    hdr = bytearray(primary[sec : sec + 92])
    current, backup, _first, last = struct.unpack_from("<QQQQ", hdr, 24)
    struct.pack_into("<QQ", hdr, 24, backup, current)
    struct.pack_into("<Q", hdr, 72, last + 1)
    struct.pack_into("<I", hdr, 16, 0)
    struct.pack_into("<I", hdr, 16, _crc32(bytes(hdr)))
    return entries + bytes(hdr).ljust(sec, b"\x00")


def make_gpt4(path: Path, active: str, *, boot_a_start: int = 113318, unbootable: bool = False,
              inactive_flags: int = 0x3B, backup_path: Path | None = None) -> None:
    """Write a synthetic LUN4 GPT with active slot flags and updated header/entry CRC32."""
    buf = bytearray(build_synthetic_lun4_gpt(boot_a_start, 213318))
    for idx, slot in enumerate(("a", "b")):
        flags = (0xB7 if unbootable else 0x7F) if active == slot else inactive_flags
        struct.pack_into("<Q", buf, 8192 + idx * 128 + 48, flags << 48)
    struct.pack_into("<I", buf, 4096 + 88, _crc32(bytes(buf[8192:])))
    struct.pack_into("<I", buf, 4096 + 16, 0)
    struct.pack_into("<I", buf, 4096 + 16, _crc32(bytes(buf[4096 : 4096 + 92])))
    raw = bytes(buf)
    path.write_bytes(raw)
    if backup_path is not None:
        backup_path.write_bytes(make_lun4_backup_from_primary(raw))
