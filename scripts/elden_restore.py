#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""One verified Android restore plan for the desktop wizard and the shell entry point."""
from __future__ import annotations

import argparse
from collections.abc import Callable
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

SCRIPTS = Path(__file__).resolve().parent
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))
import elden_gpt_carve as gpt
from elden_wizard.firehose import FIREHOSE_CANDIDATES, first_valid_firehose, read_firehose, stage_firehose_for_qdl


CONFIG = SCRIPTS.parent / "config/elden_config.toml"
NVRAM_SECTORS = 2048
NVRAM_BYTES = NVRAM_SECTORS * gpt.SECTOR_SIZE
NVRAM_HEAD_SECTORS = 2
NVRAM_MIN_START_SECTOR = 6_000_000


def sha256(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def _program(root: ET.Element, label: str, file: Path, lun: int, start: int, count: int) -> None:
    if file.stat().st_size != count * gpt.SECTOR_SIZE:
        raise ValueError(f"Incorrect size for {file.name}")
    ET.SubElement(root, "program", label=label, filename=file.name, file_sector_offset="0",
                  SECTOR_SIZE_IN_BYTES=str(gpt.SECTOR_SIZE), physical_partition_number=str(lun),
                  start_sector=str(start), num_partition_sectors=str(count))


def _stage_gpt(root: ET.Element, stage: Path, raw: bytes, tail: bytes | None) -> None:
    info = gpt.inspect_lun0_gpt(raw)
    start = info["last_usable_lba"] + 1
    layout = {
        "sector_size": gpt.SECTOR_SIZE,
        "backup_header_lba": info["backup_lba"],
        "last_usable_lba": info["last_usable_lba"],
        "backup_gpt_start_lba": start,
        "backup_gpt_num_sectors": 5,
    }
    (stage / "layout_summary.json").write_text(json.dumps(layout, indent=2) + "\n", encoding="utf-8")
    if tail is not None:
        gpt.validate_backup_gpt(raw, tail, info)
        backup = stage / "gpt_backup0.bin"
        backup.write_bytes(tail)
        _program(root, "BackupGPT", backup, 0, start, 5)
    primary = stage / "gpt_main0.bin"
    primary.write_bytes(raw[:gpt.PRIMARY_GPT_BYTES])
    _program(root, "PrimaryGPT", primary, 0, 0, 6)


def stage_clean_gpt(stage: Path, primary: bytes, backup: bytes) -> Path:
    root = ET.Element("data")
    _stage_gpt(root, stage, *gpt.clean_stock_gpt_pair(primary, backup))
    xml = stage / "clean_gpt.xml"
    ET.indent(root)
    ET.ElementTree(root).write(xml, encoding="utf-8", xml_declaration=True)
    return xml


def inspect_nvram_for_boot_guard_reset(primary: bytes, tail: bytes) -> dict:
    """Validate LUN0 Primary+Backup GPT and locate the exact 8 MiB macos_nvram partition (Pitfall #151)."""
    try:
        info = gpt.inspect_lun0_gpt(primary)
    except gpt.PartitionOverlap as exc:
        raise gpt.PartitionOverlap(
            f"检测到本机分区表存在重叠异常（{exc}），无法单独重置启动保护；请返回首页点「清理脏分区表（恢复原厂 16 分区布局）」后再重装。"
        ) from exc
    gpt.validate_backup_gpt(primary, tail, info)
    nvram = next((p for p in info["partitions"] if p["name"] == "macos_nvram"), None)
    if nvram is None:
        raise ValueError("当前平板分区表中未找到 macos_nvram 启动保护分区（说明平板尚未安装 macOS，请返回首页点「给新平板装系统」）。")
    if str(nvram["type_guid"]).upper() != str(gpt.GUID_MACOS_NVRAM).upper():
        raise ValueError(
            f"macos_nvram 分区类型 GUID 异常（{nvram['type_guid']}，预期 {gpt.GUID_MACOS_NVRAM}），已拒绝写入。"
        )
    start = int(nvram["first_lba"])
    count = int(nvram["num_sectors"])
    if start < NVRAM_MIN_START_SECTOR:
        raise ValueError(f"macos_nvram 起始扇区 {start} 落入原厂保护区，已拒绝写入。")
    if count != NVRAM_SECTORS:
        raise ValueError(f"macos_nvram 容量异常（{count} 扇区，预期 {NVRAM_SECTORS} 扇区 = 8 MiB），已拒绝写入。")
    return {
        "sku_guess": info["sku_guess"],
        "start_sector": start,
        "end_sector": int(nvram["last_lba"]),
        "num_sectors": count,
        "type_guid": nvram["type_guid"],
        "gpt_digest": hashlib.sha256(primary + tail).hexdigest(),
    }


def read_nvram_head(folder: Path, firehose: Path, qdl: str, start_sector: int, run) -> bytes:
    """Read-only diagnostic snapshot of the first 8 KiB (2 boot-guard slots) of macos_nvram."""
    if start_sector < NVRAM_MIN_START_SECTOR:
        raise ValueError(f"Refusing to read macos_nvram below {NVRAM_MIN_START_SECTOR}: {start_sector}")
    loader = stage_firehose_for_qdl(firehose, folder, dry_run=False)
    head_name = "macos_nvram_head.bin"
    try:
        run([qdl, "-R", "-s", "ufs", loader, "read", f"0/{start_sector}+{NVRAM_HEAD_SECTORS}", head_name], cwd=folder)
    finally:
        (folder / loader).unlink(missing_ok=True)
    head = (folder / head_name).read_bytes()
    if len(head) != NVRAM_HEAD_SECTORS * gpt.SECTOR_SIZE:
        raise ValueError(f"{head_name} 读取长度异常（{len(head)} B）。")
    return head


def stage_reset_boot_guard(stage: Path, primary: bytes, tail: bytes) -> tuple[Path, dict]:
    """Stage an exact 8 MiB zeroed macos_nvram.img targeting ONLY this tablet's verified macos_nvram LBA."""
    meta = inspect_nvram_for_boot_guard_reset(primary, tail)
    nvram_img = stage / "macos_nvram.img"
    with nvram_img.open("wb") as stream:
        stream.truncate(NVRAM_BYTES)
    root = ET.Element("data")
    _program(root, "macos_nvram", nvram_img, 0, meta["start_sector"], NVRAM_SECTORS)
    xml = stage / "reset_boot_guard.xml"
    ET.indent(root)
    ET.ElementTree(root).write(xml, encoding="utf-8", xml_declaration=True)
    return xml, meta


def stage_slot_cleanup(stage: Path, slot: str | None, gpt4: Path,
                       tables: tuple[bytes, bytes] | None,
                       lun4_tables: tuple[bytes, bytes, dict] | None = None) -> Path:
    root = ET.Element("data")
    if slot:
        from elden_boot_image import BOOT_PARTITION_BYTES

        if lun4_tables is not None:
            p4, b4, meta4 = lun4_tables
            gpt.validate_lun4_backup_gpt(p4, b4)
            bak4 = stage / "gpt_backup4_unbootable.bin"
            pri4 = stage / "gpt_main4_unbootable.bin"
            bak4.write_bytes(b4)
            pri4.write_bytes(p4)
            # Mark target slot unbootable in LUN4 backup+primary GPT BEFORE zeroing boot_{slot}.
            _program(root, "BackupGPT4", bak4, 4, meta4["backup_gpt4_start_lba"], meta4["backup_gpt4_num_sectors"])
            _program(root, "PrimaryGPT4", pri4, 4, 0, 6)

        target = gpt.resolve_lun4_boot_geometry(slot=slot, gpt4_path=gpt4)
        blank = stage / f"boot_{slot}.img"
        with blank.open("wb") as stream:
            stream.truncate(BOOT_PARTITION_BYTES)
        _program(root, target["label"], blank, 4, target["start_sector"], target["num_sectors"])
    if tables:
        _stage_gpt(root, stage, *tables)
    xml = stage / "clean_slot.xml"
    ET.indent(root)
    ET.ElementTree(root).write(xml, encoding="utf-8", xml_declaration=True)
    return xml


def stage_plan(stage: Path, slot: str, stock_boot: Path, gpt4: Path | None,
               primary: Path | None, backup: Path | None, boot_start: int | None = None) -> Path:
    if boot_start is None or gpt4 is not None:
        target = gpt.resolve_lun4_boot_geometry(slot=slot, gpt4_path=gpt4)
        if target["num_sectors"] != 24576:
            raise ValueError(f"Unexpected boot_{slot} partition size")
        boot_start = target["start_sector"]
    root = ET.Element("data")

    boot_name = f"boot_{slot}.img"
    shutil.copyfile(stock_boot, stage / boot_name)
    _program(root, f"boot_{slot}", stage / boot_name, 4, boot_start, 24576)
    if backup is not None and primary is None:
        raise ValueError("--gpt-backup requires --restore-gpt")
    if primary is not None:
        _stage_gpt(root, stage, primary.read_bytes(), backup.read_bytes() if backup else None)
    xml = stage / f"restore_boot_{slot}.xml"
    ET.indent(root)
    ET.ElementTree(root).write(xml, encoding="utf-8", xml_declaration=True)
    return xml


def execute_plan(xml: Path, *, config: Path, qdl: str, firehose: Path | None,
                 serial: str, flash: bool, run, gpt4: Path | None = None,
                 clean_source: tuple[bytes, bytes] | None = None,
                 nvram_source: tuple[bytes, bytes] | None = None,
                 recheck_slot: Callable[[], None] | None = None) -> None:
    stage = xml.parent
    targets = ET.parse(xml).findall("program")
    verify = [sys.executable, str(SCRIPTS / "verify_release.py"), "--config", str(config),
              "--xml", str(xml)]
    if clean_source is not None:
        if [item.get("label") for item in targets] != ["BackupGPT", "PrimaryGPT"]:
            raise ValueError("清理任务只能写入本机 LUN0 尾表和主表。")
    elif nvram_source is not None:
        if (
            [item.get("label") for item in targets] != ["macos_nvram"]
            or targets[0].get("physical_partition_number") != "0"
            or targets[0].get("num_partition_sectors") != str(NVRAM_SECTORS)
            or int(targets[0].get("start_sector", "0")) < NVRAM_MIN_START_SECTOR
        ):
            raise ValueError("启动保护重置任务只能写入本机 8 MiB macos_nvram 分区。")
    elif any(item.get("label") in ("boot_a", "boot_b") for item in targets):
        verify.append("--allow-boot-a")
    if gpt4:
        verify.extend(["--gpt4", str(gpt4)])
    if len(targets) > 1 or nvram_source is not None:
        verify.append("--custom-gpt")
    run(verify)
    if firehose is None:
        if flash:
            raise ValueError("Missing Firehose loader")
        return

    loader = stage_firehose_for_qdl(firehose, stage, dry_run=False)
    args = ["-s", "ufs"]
    if clean_source is not None or recheck_slot is not None:
        args.append("-R")
    if serial:
        args.extend(["-S", serial])
    args.append(loader)
    readbacks = {}
    for entry in targets:
        item = entry.attrib
        address = f"{item['physical_partition_number']}/{item['start_sector']}"
        name = item["filename"]
        readback = stage / f"readback_{name}"
        readbacks[readback] = sha256(stage / name)
        args.extend(["write", address, name, "read", f"{address}+{item['num_partition_sectors']}", readback.name])
    run([qdl, "-n", *args], cwd=stage)
    if not flash:
        return
    if clean_source is not None or nvram_source is not None:
        from elden_wizard.backup import read_lun0_pair
        expected_gpt = clean_source if clean_source is not None else nvram_source
        with tempfile.TemporaryDirectory(dir=stage) as tmp:
            live = read_lun0_pair(Path(tmp), stage / loader, qdl, run)
        if live != expected_gpt:
            raise ValueError("本机分区表与确认页不符，请返回重新读取。")
    if recheck_slot is not None:
        recheck_slot()
    # qdl -n can create dummy readbacks. Only files produced by this write count.
    for path in readbacks:
        path.unlink(missing_ok=True)
    run([qdl, *args], cwd=stage)
    for path, digest in readbacks.items():
        if not path.is_file() or sha256(path) != digest:
            raise RuntimeError(f"{path.name} 回读 SHA-256 校验失败")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workdir", type=Path, default=os.getenv("ELDEN_WORKDIR", SCRIPTS.parent / "work"))
    parser.add_argument("--boot-img", type=Path, default=os.getenv("ELDEN_STOCK_BOOT"))
    parser.add_argument("--slot", choices=("a", "b"), default="a")
    parser.add_argument("--gpt4", type=Path)
    parser.add_argument("--boot-start-sector", type=int)
    parser.add_argument("--restore-gpt", type=Path)
    parser.add_argument("--gpt-backup", type=Path)
    parser.add_argument("--expected-rollback-index", type=lambda x: int(x, 0))
    parser.add_argument("--allow-stock-oem", action="store_true")
    parser.add_argument("--firehose", type=Path, default=os.getenv("ELDEN_FIREHOSE") or None)
    parser.add_argument("--serial", default=os.getenv("ELDEN_EDL_SERIAL", ""))
    parser.add_argument("--reset-boot-guard", action="store_true",
                        help="Reset ONLY 8 MiB macos_nvram Boot Guard counters (fixes 'macOS' returned: Not Found)")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    config = Path(os.getenv("ELDEN_CONFIG", CONFIG))
    work = args.workdir.resolve()
    work.mkdir(parents=True, exist_ok=True)
    fh = args.firehose
    if fh and not fh.is_file():
        fh = work / fh
        if not fh.is_file():
            raise FileNotFoundError(f"Firehose loader not found: {fh}")
    if not fh:
        fh = first_valid_firehose(work / name for name in FIREHOSE_CANDIDATES)
    else:
        read_firehose(fh)

    def run(cmd, **kwargs):
        subprocess.run(cmd, check=True, **kwargs)

    if args.reset_boot_guard:
        qdl = shutil.which("qdl")
        if not qdl and not args.dry_run:
            raise FileNotFoundError("qdl")
        with tempfile.TemporaryDirectory(dir=work, prefix="reset-nvram-") as tmp:
            tmp_dir = Path(tmp)
            if args.restore_gpt is not None and args.gpt_backup is not None:
                primary = args.restore_gpt.read_bytes()
                tail = args.gpt_backup.read_bytes()
            else:
                if fh is None:
                    raise ValueError("Missing Firehose loader")
                if not qdl:
                    raise FileNotFoundError("qdl")
                from elden_wizard.backup import read_lun0_pair
                primary, tail = read_lun0_pair(tmp_dir, fh, qdl, run)
            xml, meta = stage_reset_boot_guard(tmp_dir, primary, tail)
            execute_plan(
                xml, config=config, qdl=qdl or "qdl", firehose=fh if qdl else None,
                serial=args.serial, flash=not args.dry_run, run=run, nvram_source=(primary, tail),
            )
            if args.dry_run:
                print(f"[DRY-RUN PASS] Boot Guard reset verified for macos_nvram LBA {meta['start_sector']} (8 MiB)")
            else:
                print(f"PASS macos_nvram Boot Guard cleared (LBA {meta['start_sector']}, 8 MiB SHA-256 readback OK)")
        return

    with tempfile.TemporaryDirectory(dir=work, prefix="restore-") as tmp:
        xml = stage_plan(Path(tmp), args.slot, args.boot_img or work / "boot.img", args.gpt4,
                         args.restore_gpt, args.gpt_backup, args.boot_start_sector)
        boot = xml.parent / f"boot_{args.slot}.img"
        verify_stock_boot(boot, config, args.allow_stock_oem, args.expected_rollback_index, run)
        qdl = shutil.which("qdl")
        if not qdl and not args.dry_run:
            raise FileNotFoundError("qdl")
        execute_plan(xml, config=config, qdl=qdl or "qdl", firehose=fh if qdl else None,
                     serial=args.serial, flash=not args.dry_run, run=run, gpt4=args.gpt4)
        if args.dry_run:
            loader = f" (loader: {fh.name})" if fh else ""
            print(f"[DRY-RUN PASS] Stock backup verified{loader}")
        else:
            print("PASS Stock Android restore verified by SHA-256 readback")


def verify_stock_boot(boot: Path, config: Path, allow_oem: bool | None, expected_rb: int | None, run) -> None:
    result = subprocess.run([sys.executable, str(SCRIPTS / "elden-sign-boot.py"), "inspect", str(boot)],
                            check=True, capture_output=True, text=True)
    info = json.loads(result.stdout)
    if allow_oem is None:
        allow_oem = not info["pubkey_matches_aosp_testkey"]
    issues = [it["code"] for it in info["issues"] if not (allow_oem and it["code"] == "pubkey_mismatch")]
    if issues or not info["signature_valid"] or not info["payload_hash_valid"]:
        hint = " (OEM backups require --allow-stock-oem)" if "pubkey_mismatch" in issues else ""
        raise ValueError(f"Stock boot AVB verification failed: {issues}{hint}")
    if expected_rb is not None and info["rollback_index"] != expected_rb:
        raise ValueError(f"Unexpected rollback_index {info['rollback_index']}")
    if not allow_oem and expected_rb is None:
        run([sys.executable, str(SCRIPTS / "verify_release.py"), "--config", str(config), "--boot-a", str(boot)])


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as exc:
        sys.exit(f"ERROR: {exc}")
