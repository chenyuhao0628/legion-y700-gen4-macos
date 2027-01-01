# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Inspect A/B boot images and independently remove selected extra partition entries."""
from __future__ import annotations

import hashlib
from pathlib import Path
import re
import struct
import tempfile
import uuid
import zlib

import elden_gpt_carve as gpt
import elden_restore
from elden_boot_image import BOOT_PARTITION_BYTES, boot_image_kind
from multiboot.os_catalog import GUID_ANDROID_USERDATA, GUID_MS_RESERVED, OS_CATALOG
from .backup import read_lun0_pair, read_lun4_pair
from .firehose import stage_firehose_for_qdl

SLOTS = ("a", "b")
BOOT_SECTORS = BOOT_PARTITION_BYTES // gpt.SECTOR_SIZE
FDT_MAGIC = b"\xd0\x0d\xfe\xed"
FDT_BEGIN_NODE = 1
FDT_END_NODE = 2
FDT_PROP = 3
FDT_NOP = 4
FDT_END = 9
BOOTCONFIG_MAGIC = b"#BOOTCONFIG\n"
BOOT_LABELS = {
    "invalid": "已占用，未知引导",
    "elden_installer": "平板安装器",
    "macos_single_uefi": "macOS 引导",
    "multiboot_with_android": "多系统引导（含安卓）",
    "stock_android": "Android 格式引导",
    "empty": "空槽",
}


def _align_up(size: int, page: int) -> int:
    return ((size + page - 1) // page) * page


def _validate_lun0_for_slot_cleanup(primary: bytes, tail: bytes) -> dict:
    try:
        info = gpt.inspect_lun0_gpt(primary)
    except gpt.PartitionOverlap as exc:
        raise gpt.PartitionOverlap(
            f"检测到分区重叠（{exc}），无法直接清理单个分区。请改用首页的「清理脏分区表（恢复原厂 16 分区布局）」或平板端全新安装。"
        ) from exc
    gpt.validate_backup_gpt(primary, tail, info)
    return info


def read_device(folder: Path, firehose: Path, qdl: str, run) -> None:
    primary, tail = read_lun0_pair(folder, firehose, qdl, run)
    # Fail fast before reading LUN4 or 192 MiB of boot_a/boot_b on overlapping or mismatched LUN0 GPTs.
    _validate_lun0_for_slot_cleanup(primary, tail)
    gpt4_primary, gpt4_backup = read_lun4_pair(folder, firehose, qdl, run)
    entries = gpt.validate_lun4_backup_gpt(gpt4_primary, gpt4_backup)["entries"]
    loader = stage_firehose_for_qdl(firehose, folder, dry_run=False)
    base = [qdl, "-R", "-s", "ufs", loader]
    try:
        reads = []
        for slot in SLOTS:
            name = f"boot_{slot}"
            if name not in entries:
                raise ValueError(f"分区表缺少 {name}，无法判断槽位占用。")
            first, end, _ = entries[name]
            if end - first + 1 != BOOT_SECTORS:
                raise ValueError(f"{name} 容量异常，请核对本机分区表。")
            reads.extend(["read", f"4/{first}+{BOOT_SECTORS}", f"{name}.img"])
        run([*base, *reads], cwd=folder)
    finally:
        (folder / loader).unlink(missing_ok=True)


def _parse_fdt_chosen_bootargs(blob: bytes, offset: int) -> tuple[list[str], int]:
    """Parse one FDT at `offset`, returning (/chosen/bootargs tokens, totalsize or 0)."""
    if offset + 40 > len(blob) or blob[offset : offset + 4] != FDT_MAGIC:
        return [], 0
    (
        _magic, totalsize, off_struct, off_strings, _off_rsvmap,
        version, last_comp, _boot_cpu, size_strings, size_struct,
    ) = struct.unpack_from(">10I", blob, offset)
    if (totalsize < 40 or offset + totalsize > len(blob) or version < 16 or last_comp > 17
            or off_struct < 40 or off_strings < 40
            or off_struct + size_struct > totalsize or off_strings + size_strings > totalsize
            or (off_struct & 3) != 0):
        return [], 0

    struct_base = offset + off_struct
    struct_end = struct_base + size_struct
    strings_base = offset + off_strings
    strings_end = strings_base + size_strings
    pos = struct_base
    stack: list[str] = []
    tokens: list[str] = []
    while pos + 4 <= struct_end:
        token = struct.unpack_from(">I", blob, pos)[0]
        pos += 4
        if token == FDT_BEGIN_NODE:
            nul = blob.find(b"\x00", pos, struct_end)
            if nul < 0:
                return [], 0
            stack.append(blob[pos:nul].decode("ascii", "replace"))
            pos = _align_up(nul - struct_base + 1, 4) + struct_base
        elif token == FDT_END_NODE:
            if not stack:
                return [], 0
            stack.pop()
        elif token == FDT_PROP:
            if pos + 8 > struct_end:
                return [], 0
            prop_len, nameoff = struct.unpack_from(">II", blob, pos)
            pos += 8
            if pos + prop_len > struct_end or strings_base + nameoff >= strings_end:
                return [], 0
            name_nul = blob.find(b"\x00", strings_base + nameoff, strings_end)
            if name_nul < 0:
                return [], 0
            prop_name = blob[strings_base + nameoff : name_nul].decode("ascii", "replace")
            if stack == ["", "chosen"] and prop_name == "bootargs":
                raw = blob[pos : pos + prop_len].split(b"\x00", 1)[0]
                tokens.extend(raw.decode("ascii", "replace").split())
            pos = _align_up(pos - struct_base + prop_len, 4) + struct_base
        elif token == FDT_NOP:
            continue
        elif token == FDT_END:
            return tokens, totalsize
        else:
            return [], 0
    return [], 0


def _extract_fdt_bootargs(blob: bytes) -> list[str]:
    """Scan a kernel or DTB blob for structurally valid FDTs and extract /chosen/bootargs."""
    tokens: list[str] = []
    pos = 0
    while True:
        idx = blob.find(FDT_MAGIC, pos)
        if idx < 0:
            break
        if (idx & 3) == 0:
            found, total = _parse_fdt_chosen_bootargs(blob, idx)
            if total:
                tokens.extend(found)
                pos = idx + _align_up(total, 4)
                continue
        pos = idx + 4
    return tokens


def _extract_bootconfig_args(ramdisk: bytes) -> list[str]:
    """Extract root= parameters from a checksum-verified Linux #BOOTCONFIG trailer."""
    if len(ramdisk) < 20 or not ramdisk.endswith(BOOTCONFIG_MAGIC):
        return []
    size, csum = struct.unpack_from("<II", ramdisk, len(ramdisk) - 20)
    if size <= 0 or size > len(ramdisk) - 20:
        return []
    payload = ramdisk[len(ramdisk) - 20 - size : len(ramdisk) - 20]
    if (sum(payload) & 0xFFFFFFFF) != csum:
        return []
    text = payload.decode("ascii", "replace")
    tokens: list[str] = []
    for line in text.splitlines():
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        m = re.match(r"^kernel\.root\s*=\s*(.+)$", line)
        if m:
            val = m.group(1).strip().strip('"\'')
            if val:
                tokens.append(f"root={val}")
            continue
        for tok in line.split():
            if tok.startswith("root="):
                tokens.append(tok)
    return tokens


def _boot_info(image: Path) -> tuple[str, list[str]]:
    if image.stat().st_size != BOOT_PARTITION_BYTES:
        raise ValueError(f"{image.name} 读取不完整，请重新检测。")
    with image.open("rb") as stream:
        header = stream.read(gpt.SECTOR_SIZE)
        if header in (bytes(len(header)), b"\xff" * len(header)):
            if all(block == header[:1] * len(block) for block in iter(lambda: stream.read(1 << 20), b"")):
                return "empty", []
    kind = boot_image_kind(image)
    # Read declared boot command line, structurally valid DTB /chosen/bootargs, and verified bootconfig.
    if header[:8] != b"ANDROID!":
        return kind, []
    version = struct.unpack_from("<I", header, 40)[0]
    if version in (3, 4):
        raw = header[44:1580]
        page = gpt.SECTOR_SIZE
        kernel_size, ramdisk_size = struct.unpack_from("<II", header, 8)
        dtb_off = dtb_size = 0
        ramdisk_off = page + _align_up(kernel_size, page)
    elif version <= 2:
        raw = header[64:576] + header[608:1632]
        kernel_size = struct.unpack_from("<I", header, 8)[0]
        ramdisk_size = struct.unpack_from("<I", header, 16)[0]
        second_size = struct.unpack_from("<I", header, 24)[0]
        page = struct.unpack_from("<I", header, 36)[0]
        if page < 2048 or page > 65536 or (page & (page - 1)) != 0:
            page = gpt.SECTOR_SIZE
        ramdisk_off = page + _align_up(kernel_size, page)
        dtb_off = dtb_size = 0
        if version == 2:
            dtbo_size = struct.unpack_from("<I", header, 1632)[0]
            dtb_size = struct.unpack_from("<I", header, 1648)[0]
            dtb_off = (
                page + _align_up(kernel_size, page) + _align_up(ramdisk_size, page)
                + _align_up(second_size, page) + _align_up(dtbo_size, page)
            )
    else:
        return kind, []

    tokens = raw.split(b"\0", 1)[0].decode("ascii", "replace").split()
    with image.open("rb") as stream:
        if 0 < kernel_size <= BOOT_PARTITION_BYTES - page:
            stream.seek(page)
            kernel = stream.read(kernel_size)
            tokens.extend(_extract_fdt_bootargs(kernel))
            if kernel.startswith(b"\x1f\x8b"):
                try:
                    decomp = zlib.decompressobj(wbits=31)
                    plain = decomp.decompress(kernel) + decomp.flush()
                except zlib.error:
                    plain = b""
                if plain:
                    tokens.extend(_extract_fdt_bootargs(plain))
        if dtb_size > 0 and dtb_off + dtb_size <= BOOT_PARTITION_BYTES:
            stream.seek(dtb_off)
            tokens.extend(_extract_fdt_bootargs(stream.read(dtb_size)))
        if version in (3, 4) and ramdisk_size > 0 and ramdisk_off + ramdisk_size <= BOOT_PARTITION_BYTES:
            stream.seek(ramdisk_off)
            tokens.extend(_extract_bootconfig_args(stream.read(ramdisk_size)))
    return kind, list(dict.fromkeys(tokens))


def _root_partition(args: list[str], parts: list[dict]) -> int | None:
    roots = list(dict.fromkeys(arg[5:].strip('"\'') for arg in args if arg.startswith("root=")))
    if len(roots) != 1:
        return None
    # Resolve only direct, unique GPT references. Device numbers and slot suffixes
    # alone do not identify a filesystem's owner.
    root = roots[0]
    matches = [part for part in parts if root in (
        "PARTLABEL=" + part["name"], "/dev/disk/by-partlabel/" + part["name"],
        "/dev/block/by-name/" + part["name"],
    ) or root.lower() in (
        "partuuid=" + part["unique_guid"], "/dev/disk/by-partuuid/" + part["unique_guid"],
    )]
    return matches[0]["number"] if len(matches) == 1 else None


def _partition_info(
    part: dict,
    roots: dict,
    current: str | None,
    current_kind: str | None = None,
    has_macos_support: bool = False,
) -> dict:
    name = part["name"]
    number = part["number"]
    type_guid = uuid.UUID(part["type_guid"])
    owners = [s for s in SLOTS if roots[s] == number]
    owner = owners[0] if len(owners) == 1 else None
    protected = ""
    if name == "shared_data" and type_guid == gpt.GUID_MS_BASIC_DATA:
        protected = "旧版 0700 共享分区（请回首页点「修复旧版共享盘」无损修正类型，无需删除）"
    elif (type_guid in (gpt.GUID_EFI_SYSTEM, gpt.GUID_MACOS_NVRAM,
                        uuid.UUID(GUID_ANDROID_USERDATA), uuid.UUID(GUID_MS_RESERVED))
            or re.search(r"(^|[_-])(shared|share|userdata|metadata|super|persist|esp|nvram|efi)([_-]|$)", name, re.I)):
        protected = "共享或基础分区"
    elif type_guid == gpt.GUID_APPLE_APFS or name.lower() == "macos":
        if not current or current_kind in ("empty", "invalid", "elden_installer"):
            protected = "引导槽位待确认"
        elif current_kind == "macos_single_uefi":
            protected = "当前单系统 macOS 使用，请先还原原厂引导"
        elif current_kind == "multiboot_with_android":
            protected = "当前多系统依赖 macOS 套件，请先还原原厂引导或改用清理脏分区表"
        elif has_macos_support:
            protected = "与 macos_esp / macos_nvram 绑定，单独移除会锁死安装器，请改用清理脏分区表"
    elif len(owners) > 1:
        protected = "两槽共用"
    elif owner and (not current or owner == current):
        protected = "当前槽使用" if current else "引导槽位待确认"

    system = next((target.display_name for target in OS_CATALOG.values() if name in target.partition_names), "")
    if owner:
        system = f"{owner.upper()} 槽直接引导"
    elif name.endswith("_data"):
        system = "独立数据分区"
    return {
        "number": number, "name": name, "blocked": protected, "label": system,
        "candidate": owner if not protected else None,
        "size": f"{part['num_sectors'] * gpt.SECTOR_SIZE / (1 << 30):.2f} GiB",
    }


def inspect_backup(folder: Path) -> dict:
    primary = (folder / "gpt_main0.bin").read_bytes()
    tail = (folder / "gpt_backup0.bin").read_bytes()
    info = _validate_lun0_for_slot_cleanup(primary, tail)
    gpt4_primary = (folder / "gpt_main4.bin").read_bytes()
    gpt4_backup = (folder / "gpt_backup4.bin").read_bytes()
    entries = gpt.validate_lun4_backup_gpt(gpt4_primary, gpt4_backup)["entries"]
    status = gpt.boot_slot_status(entries)
    active = [s for s in SLOTS if status[f"boot_{s}"]["active"]]
    current = active[0] if len(active) == 1 else None
    kinds, commands, hashes = {}, {}, {}
    for slot in SLOTS:
        path = folder / f"boot_{slot}.img"
        kinds[slot], commands[slot] = _boot_info(path)
        hashes[slot] = elden_restore.sha256(path)

    reason = ""
    if not current:
        reason = "当前槽位不明确，保留引导"
    elif status[f"boot_{current}"]["unbootable"]:
        reason = "当前激活槽已标记为不可启动，为保留回退通道暂不清空备用槽引导（下方独立额外分区仍可按需移除）"
    elif not status[f"boot_{current}"]["successful"]:
        reason = "当前激活槽尚未记录安卓启动成功，为保留回退通道暂不清空备用槽引导（下方独立额外分区仍可按需移除）"
    elif kinds[current] in ("empty", "invalid", "elden_installer"):
        reason = "当前槽引导待确认，保留引导"

    slots = []
    for slot in SLOTS:
        block = reason
        if slot == current:
            block = "当前使用，已保护"
        elif kinds[slot] == "empty":
            block = "已为空"
        slots.append({"slot": slot, "label": BOOT_LABELS[kinds[slot]], "blocked": block,
                      "successful": status[f"boot_{slot}"]["successful"],
                      "unbootable": status[f"boot_{slot}"]["unbootable"]})

    parts = info["partitions"]
    roots = {s: _root_partition(commands[s], parts) for s in SLOTS}
    has_macos_support = any(
        p["name"] in ("macos_esp", "macos_nvram")
        or uuid.UUID(p["type_guid"]) in (gpt.GUID_EFI_SYSTEM, gpt.GUID_MACOS_NVRAM)
        for p in parts[16:]
    )
    current_kind = kinds.get(current) if current else None
    extras = [_partition_info(part, roots, current, current_kind, has_macos_support) for part in parts[16:]]
    return {"current": current, "slots": slots, "extras": extras, "hashes": hashes,
            "gpt": hashlib.sha256(primary + tail + gpt4_primary + gpt4_backup).hexdigest()}


def execute(folder: Path, snapshot: dict, slot: str | None, numbers: list[int], *,
            config: Path, firehose: Path, qdl: str, run) -> str:
    if slot:
        target = next((item for item in snapshot["slots"] if item["slot"] == slot), None)
        if not target or target["blocked"]:
            raise ValueError("请选择已占用且允许清理的非当前槽位。")
    selected = set(numbers)
    parts = [p for p in snapshot["extras"] if p["number"] in selected]
    if len(parts) != len(numbers) or any(p["blocked"] for p in parts):
        raise ValueError("所选分区受保护或不在本次检测结果中。")
    if not slot and not parts:
        raise ValueError("请选择要清理的引导或分区。")
    if inspect_backup(folder) != snapshot:
        raise ValueError("槽位备份已变化，请重新检测。")

    gpt4_primary = (folder / "gpt_main4.bin").read_bytes()
    gpt4_backup = (folder / "gpt_backup4.bin").read_bytes()
    lun4_tables = None
    summary = []
    if slot:
        entries = gpt.validate_lun4_backup_gpt(gpt4_primary, gpt4_backup)["entries"]
        attrs = entries[f"boot_{slot}"][2]
        if ((attrs >> 48) & 0xFF) != 0x80:
            lun4_tables = gpt.mark_lun4_slot_unbootable(gpt4_primary, gpt4_backup, slot)
            summary.append(f"已将 {slot.upper()} 槽标记为不可启动并清空该槽引导。")
        else:
            summary.append(f"已清空 {slot.upper()} 槽引导。")
    tables = None
    if parts:
        tables = gpt.remove_extra_partitions(
            (folder / "gpt_main0.bin").read_bytes(), (folder / "gpt_backup0.bin").read_bytes(), selected,
        )
        names = "、".join(f"{part['name']}（{part['size']}）" for part in parts)
        summary.append(f"已移除 {names} 的分区表项（原空间已转为未分配空闲区，需重新分区或新建分区后方可使用）。")

    with tempfile.TemporaryDirectory(dir=folder) as tmp:
        stage = Path(tmp)
        table = stage / "gpt_main4.bin"
        table.write_bytes(gpt4_primary)

        def recheck() -> None:
            with tempfile.TemporaryDirectory(dir=stage) as check_dir:
                live = Path(check_dir)
                read_device(live, firehose, qdl, run)
                if (inspect_backup(live) != snapshot
                        or (live / "gpt_main4.bin").read_bytes() != gpt4_primary
                        or (live / "gpt_backup4.bin").read_bytes() != gpt4_backup):
                    raise ValueError("本机引导或分区表已变化，请重新检测。")

        xml = elden_restore.stage_slot_cleanup(stage, slot, table, tables, lun4_tables=lun4_tables)
        elden_restore.execute_plan(xml, config=config, qdl=qdl, firehose=firehose, serial="",
                                   flash=True, run=run, gpt4=table, recheck_slot=recheck)
    return "".join(summary) + "回读校验通过，平板仍在 9008 模式。"
