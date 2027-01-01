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
BOARD_TOML = SCRIPTS.parent / "boards/elden/board.toml"
NVRAM_SECTORS = 2048
NVRAM_BYTES = NVRAM_SECTORS * gpt.SECTOR_SIZE
NVRAM_HEAD_SECTORS = 2
NVRAM_MIN_START_SECTOR = 6_000_000
BOOT_SECTORS = 24576
BOOT_BYTES = BOOT_SECTORS * gpt.SECTOR_SIZE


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


def stage_repair_shared_data(stage: Path, primary: bytes, backup: bytes) -> Path:
    """Stage BackupGPT + PrimaryGPT XML flipping ONLY legacy 0700 shared_data Type GUID to Linux FS."""
    root = ET.Element("data")
    _stage_gpt(root, stage, *gpt.repair_shared_data_gpt_pair(primary, backup))
    xml = stage / "repair_shared_data.xml"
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


def read_lun4_boot_and_recovery_head(
    folder: Path,
    firehose: Path,
    qdl: str,
    run,
    *,
    slot: str | None = None,
) -> dict:
    """Read-only 9008 backup of LUN4 GPT, active boot_{slot}.img (96 MiB), and recovery_{slot} 4 KiB header."""
    from elden_wizard.backup import read_lun4_pair
    from multiboot.boot_hook_elden import recovery_header_has_no_kernel

    p4, b4 = read_lun4_pair(folder, firehose, qdl, run)
    validated = gpt.validate_lun4_backup_gpt(p4, b4)
    entries = validated["entries"]
    if slot is None:
        resolved_slot = gpt.active_boot_slot(entries)
    else:
        gpt.check_install_slot(entries, slot)
        resolved_slot = slot
    boot_label = f"boot_{resolved_slot}"
    if boot_label not in entries:
        raise ValueError(f"本机 LUN4 分区表缺少 {boot_label} 分区。")
    boot_first, boot_last, _ = entries[boot_label]
    boot_sectors = boot_last - boot_first + 1
    if boot_sectors != BOOT_SECTORS:
        raise ValueError(f"{boot_label} 分区大小异常（{boot_sectors} 扇区，预期 {BOOT_SECTORS} 扇区 = 96 MiB）。")

    rec_label = f"recovery_{resolved_slot}"
    rec_entry = entries.get(rec_label)
    boot_name = f"boot_{resolved_slot}.img"
    rec_name = f"recovery_{resolved_slot}_head.bin"

    loader = stage_firehose_for_qdl(firehose, folder, dry_run=False)
    cmd = [qdl, "-R", "-s", "ufs", loader, "read", f"4/{boot_first}+{BOOT_SECTORS}", boot_name]
    if rec_entry is not None:
        cmd.extend(["read", f"4/{rec_entry[0]}+1", rec_name])
    try:
        run(cmd, cwd=folder)
    finally:
        (folder / loader).unlink(missing_ok=True)

    boot_path = folder / boot_name
    if not boot_path.is_file() or boot_path.stat().st_size != BOOT_BYTES:
        actual = boot_path.stat().st_size if boot_path.is_file() else 0
        raise ValueError(f"{boot_name} 读取长度异常（{actual} B，预期 {BOOT_BYTES} B）。")

    rec_path: Path | None = None
    rec_no_kernel = True
    if rec_entry is not None:
        cand = folder / rec_name
        if not cand.is_file() or cand.stat().st_size != gpt.SECTOR_SIZE:
            actual = cand.stat().st_size if cand.is_file() else 0
            raise ValueError(f"{rec_name} 读取长度异常（{actual} B，预期 {gpt.SECTOR_SIZE} B）。")
        rec_path = cand
        rec_no_kernel = recovery_header_has_no_kernel(cand.read_bytes())

    return {
        "slot": resolved_slot,
        "gpt4_path": folder / "gpt_main4.bin",
        "gpt4_backup_path": folder / "gpt_backup4.bin",
        "gpt4_digest": hashlib.sha256(p4 + b4).hexdigest(),
        "boot_path": boot_path,
        "boot_sha256": sha256(boot_path),
        "boot_start_sector": boot_first,
        "boot_num_sectors": boot_sectors,
        "recovery_head_path": rec_path,
        "recovery_has_no_kernel": rec_no_kernel,
    }


def inspect_boot_for_stage0_upgrade(
    boot_path: Path,
    *,
    recovery_has_no_kernel: bool,
    board_toml: Path = BOARD_TOML,
) -> dict:
    """Validate an active boot_{slot}.img backup is a supported Stage 0 dual-boot image for lossless upgrade."""
    from elden_boot_image import boot_image_kind
    from multiboot.boot_hook_elden import inspect_stage0_recovery_status

    kind = boot_image_kind(boot_path)
    raw = boot_path.read_bytes()
    status = inspect_stage0_recovery_status(
        raw,
        board_toml=board_toml,
        recovery_has_no_kernel=recovery_has_no_kernel,
    )
    if not status.get("stage0_present"):
        kind_desc = {
            "stock_android": "纯原厂安卓引导（尚未安装双系统）",
            "macos_single_uefi": "单系统 macOS 引导（无安卓双系统分流）",
            "elden_installer": "平板 3K 触控安装器镜像",
        }.get(kind, "非双系统 Stage 0 引导镜像")
        raise ValueError(f"当前活动槽引导为{kind_desc}，无需也不能执行双系统引导无损升级。")
    if not status.get("have_android"):
        raise ValueError("当前活动槽为单系统 macOS Stage 0 引导（不含安卓内核），无需修复安卓 Recovery 放行。")
    if not status.get("passed"):
        raise ValueError(f"当前活动槽双系统引导自检未通过（{'; '.join(status.get('errors') or ['结构异常'])}），已拒绝原地改写。")

    avb_info = status.get("avb")
    res = subprocess.run(
        [sys.executable, str(SCRIPTS / "elden-sign-boot.py"), "inspect", str(boot_path)],
        check=True,
        capture_output=True,
        text=True,
    )
    sign_info = json.loads(res.stdout)
    if (
        sign_info.get("pubkey_matches_aosp_testkey")
        and sign_info.get("signature_valid")
        and sign_info.get("payload_hash_valid")
    ):
        sealing_mode = "avb_rsa4096_locked_bl"
        rollback_index = int(sign_info["rollback_index"])
    elif avb_info is not None and avb_info.get("algorithm") == 0:
        sealing_mode = "avb_none_unlocked_bl"
        rollback_index = int(avb_info["rollback_index"])
    else:
        raise ValueError(
            "当前活动槽引导的 AVB 签名模式既不是公开 AOSP 绿锁签名，也不是解锁 BL 无签名模式，已安全阻断以免破坏启动校验。"
        )

    return {
        "sealing_mode": sealing_mode,
        "rollback_index": rollback_index,
        "stage0_flags": status.get("stage0_flags"),
        "has_bootconfig_flag": bool(status.get("has_bootconfig_flag")),
        "has_ufsffu_charger_arg": bool(status.get("has_ufsffu_charger_arg")),
        "recovery_has_no_kernel": recovery_has_no_kernel,
        "legacy_recovery_stage0": bool(status.get("legacy_recovery_stage0")),
        "already_up_to_date": not bool(status.get("legacy_recovery_stage0")),
        "boot_sha256": hashlib.sha256(raw).hexdigest(),
        "orig_kernel_size": status.get("orig_kernel_size"),
    }


def stage_upgrade_stage0(
    stage: Path,
    *,
    slot: str,
    boot_backup: Path,
    gpt4: Path,
    prebuilt_boot_archive: Path,
    recovery_has_no_kernel: bool,
    sealing_mode: str,
    avb_key_path: Path | None = None,
    expected_rollback_index: int | None = None,
    board_toml: Path = BOARD_TOML,
) -> tuple[Path, dict]:
    """Rebuild ONLY boot_{slot}.img with matched new stage0.bin + UEFI while preserving original Android kernel."""
    from multiboot.boot_hook_elden import (
        build_multiboot_boot_a,
        compose_bootshim_uefi,
        inspect_stage0_recovery_status,
        load_prebuilt_boot_archive,
        stage0_supports_bootconfig,
    )

    if sealing_mode == "avb_rsa4096_locked_bl":
        if avb_key_path is None or not avb_key_path.is_file():
            raise ValueError("锁 BL 绿锁重签缺少公开 AOSP testkey 密钥文件。")
    elif sealing_mode != "avb_none_unlocked_bl":
        raise ValueError(f"不支持的 AVB 封装模式：{sealing_mode}")

    parts = load_prebuilt_boot_archive(prebuilt_boot_archive)
    missing = [name for name in ("stage0.bin", "boot-inputs/esp-shim.bin", "erhai-esp.fd") if name not in parts]
    if missing:
        raise ValueError(f"预编译引导包缺少组件：{', '.join(missing)}")
    if not stage0_supports_bootconfig(parts["stage0.bin"]):
        raise ValueError(
            "预编译引导包中的 stage0.bin 仍是旧版，未包含安卓 Recovery 放行修复，已拒绝生成刷机包。"
        )

    target = gpt.resolve_lun4_boot_geometry(slot=slot, gpt4_path=gpt4)
    if target["num_sectors"] != BOOT_SECTORS:
        raise ValueError(f"Unexpected boot_{slot} partition size: {target['num_sectors']} sectors")

    out_boot = stage / f"boot_{slot}.img"
    build_rep = build_multiboot_boot_a(
        stage0_bytes=parts["stage0.bin"],
        bootshim_uefi_bytes=compose_bootshim_uefi(
            parts["boot-inputs/esp-shim.bin"],
            parts["erhai-esp.fd"],
        ),
        out_path=out_boot,
        android_boot_path=boot_backup,
        board_toml=board_toml,
        avb_key_path=avb_key_path if sealing_mode == "avb_rsa4096_locked_bl" else None,
        reference_boot_path=boot_backup,
        match_reference_rollback=True,
        unsigned_avb=(sealing_mode == "avb_none_unlocked_bl"),
        raw_only=False,
        bootconfig_require_force_normal_boot=recovery_has_no_kernel,
    )

    recheck = inspect_stage0_recovery_status(
        out_boot.read_bytes(),
        board_toml=board_toml,
        recovery_has_no_kernel=recovery_has_no_kernel,
    )
    if (
        not recheck.get("passed")
        or not recheck.get("have_android")
        or recheck.get("legacy_recovery_stage0")
        or recheck.get("total_bytes") != BOOT_BYTES
    ):
        raise ValueError(
            f"新生成的 boot_{slot}.img 复检未通过（errors={recheck.get('errors')}, legacy={recheck.get('legacy_recovery_stage0')}）。"
        )

    if sealing_mode == "avb_rsa4096_locked_bl":
        res = subprocess.run(
            [sys.executable, str(SCRIPTS / "elden-sign-boot.py"), "inspect", str(out_boot)],
            check=True,
            capture_output=True,
            text=True,
        )
        sign_info = json.loads(res.stdout)
        if not (
            sign_info.get("pubkey_matches_aosp_testkey")
            and sign_info.get("signature_valid")
            and sign_info.get("payload_hash_valid")
        ):
            raise ValueError(f"新生成的 boot_{slot}.img 绿锁 AVB 验签失败：{sign_info.get('issues')}")
        new_rb = int(sign_info["rollback_index"])
    else:
        avb = recheck.get("avb") or {}
        if avb.get("algorithm") != 0:
            raise ValueError("解锁 BL 模式下新生成的 boot 镜像 AVB 算法异常。")
        new_rb = int(avb["rollback_index"])

    if expected_rollback_index is not None and new_rb != expected_rollback_index:
        raise ValueError(
            f"新生成的 boot_{slot}.img rollback_index={new_rb} 与原引导 {expected_rollback_index} 不一致，已拒绝刷写。"
        )

    root = ET.Element("data")
    _program(root, target["label"], out_boot, 4, target["start_sector"], BOOT_SECTORS)
    xml = stage / f"upgrade_stage0_boot_{slot}.xml"
    ET.indent(root)
    ET.ElementTree(root).write(xml, encoding="utf-8", xml_declaration=True)
    return xml, {
        "slot": slot,
        "label": target["label"],
        "start_sector": target["start_sector"],
        "num_sectors": BOOT_SECTORS,
        "sealing_mode": sealing_mode,
        "rollback_index": new_rb,
        "recovery_has_no_kernel": recovery_has_no_kernel,
        "stage0_flags": recheck.get("stage0_flags"),
        "new_boot_sha256": build_rep["sha256"],
        "orig_kernel_size": build_rep.get("orig_kernel_size"),
    }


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
                 lun4_source: tuple[bytes, bytes] | None = None,
                 recheck_slot: Callable[[], None] | None = None,
                 keep_in_edl: bool = True) -> None:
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
    elif lun4_source is not None:
        if (
            len(targets) != 1
            or targets[0].get("label") not in ("boot_a", "boot_b")
            or targets[0].get("physical_partition_number") != "4"
            or targets[0].get("num_partition_sectors") != str(BOOT_SECTORS)
        ):
            raise ValueError("双系统引导升级任务只能写入本机单个 96 MiB 活动槽 boot 分区。")
        verify.append("--allow-boot-a")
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
    if (clean_source is not None and keep_in_edl) or recheck_slot is not None:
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
    if lun4_source is not None:
        from elden_wizard.backup import read_lun4_pair
        with tempfile.TemporaryDirectory(dir=stage) as tmp:
            live4 = read_lun4_pair(Path(tmp), stage / loader, qdl, run)
        if live4 != lun4_source:
            raise ValueError("本机 LUN4 引导分区表与预检快照不符，请返回重新读取。")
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
    parser.add_argument("--repair-shared-data", action="store_true",
                        help="Repair ONLY legacy 0700 shared_data Type GUID in LUN0 GPT (fixes Android CrashDump)")
    parser.add_argument("--upgrade-stage0", action="store_true",
                        help="Losslessly upgrade ONLY active dual-boot boot_{slot} to Pitfall #156 stage0 + matched UEFI (fixes Android Recovery bounce)")
    parser.add_argument("--prebuilt-boot", type=Path,
                        help="Local elden-prebuilt-boot.tar.zst (or directory containing it) for --upgrade-stage0")
    parser.add_argument("--release-tag", default=None,
                        help="Explicit release tag for --upgrade-stage0 (default: strictly official latest release)")
    parser.add_argument("--force", action="store_true",
                        help="Rebuild and flash even if active boot_{slot} already carries Pitfall #156 stage0 flags")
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
        if (args.restore_gpt is None) != (args.gpt_backup is None):
            raise ValueError("--restore-gpt 和 --gpt-backup 必须成对提供。")
        qdl = shutil.which("qdl")
        if not qdl and not args.dry_run:
            raise FileNotFoundError("qdl")
        with tempfile.TemporaryDirectory(dir=work, prefix="reset-nvram-") as tmp:
            tmp_dir = Path(tmp)
            if args.restore_gpt is not None and args.gpt_backup is not None:
                primary = args.restore_gpt.read_bytes()
                tail = args.gpt_backup.read_bytes()
            elif args.dry_run:
                if fh is None:
                    raise ValueError("Missing Firehose loader")
                stage_firehose_for_qdl(fh, tmp_dir, dry_run=True)
                print(
                    f"[DRY-RUN PASS] Boot Guard reset preview ready (loader: {fh.name}; "
                    "will read LUN0 GPT, zero ONLY 8 MiB macos_nvram, verify SHA-256 readback, and reboot)"
                )
                return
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

    if args.repair_shared_data:
        if (args.restore_gpt is None) != (args.gpt_backup is None):
            raise ValueError("--restore-gpt 和 --gpt-backup 必须成对提供。")
        qdl = shutil.which("qdl")
        if not qdl and not args.dry_run:
            raise FileNotFoundError("qdl")
        with tempfile.TemporaryDirectory(dir=work, prefix="repair-shared-") as tmp:
            tmp_dir = Path(tmp)
            if args.restore_gpt is not None and args.gpt_backup is not None:
                primary = args.restore_gpt.read_bytes()
                tail = args.gpt_backup.read_bytes()
            elif args.dry_run:
                if fh is None:
                    raise ValueError("Missing Firehose loader")
                stage_firehose_for_qdl(fh, tmp_dir, dry_run=True)
                print(
                    f"[DRY-RUN PASS] Legacy 0700 shared_data GPT repair preview ready (loader: {fh.name}; "
                    "will read LUN0 GPT, flip ONLY shared_data 16 B Type GUID in BackupGPT+PrimaryGPT 44 KiB, "
                    "verify SHA-256 readback, and reboot)"
                )
                return
            else:
                if fh is None:
                    raise ValueError("Missing Firehose loader")
                if not qdl:
                    raise FileNotFoundError("qdl")
                from elden_wizard.backup import read_lun0_pair
                primary, tail = read_lun0_pair(tmp_dir, fh, qdl, run)
            xml = stage_repair_shared_data(tmp_dir, primary, tail)
            execute_plan(
                xml, config=config, qdl=qdl or "qdl", firehose=fh if qdl else None,
                serial=args.serial, flash=not args.dry_run, run=run,
                clean_source=(primary, tail), keep_in_edl=False,
            )
            if args.dry_run:
                print("[DRY-RUN PASS] Legacy 0700 shared_data GPT repair verified (BackupGPT + PrimaryGPT, 44 KiB)")
            else:
                print("PASS Legacy 0700 shared_data Type GUID repaired (44 KiB SHA-256 readback OK, rebooting)")
        return

    if args.upgrade_stage0:
        from elden_wizard.backup import new_backup_dir
        from elden_wizard.keys import ensure_aosp_testkey
        from elden_wizard.releases import ensure_prebuilt_boot_archive
        from elden_wizard.state import WizardState

        qdl = shutil.which("qdl")
        if not qdl and not args.dry_run:
            raise FileNotFoundError("qdl")
        state = WizardState.load(work)
        pb_arg = args.prebuilt_boot.expanduser().resolve() if args.prebuilt_boot else None
        pb_archive = pb_arg if (pb_arg and pb_arg.is_file()) else None
        pb_dir = pb_arg if (pb_arg and pb_arg.is_dir()) else None
        if pb_arg is not None and not pb_arg.exists():
            raise FileNotFoundError(f"找不到指定的预编译引导包或目录：{pb_arg}")

        if args.dry_run and args.boot_img is None:
            if fh is None:
                raise ValueError("Missing Firehose loader")
            with tempfile.TemporaryDirectory(dir=work, prefix="upgrade-stage0-") as tmp:
                stage_firehose_for_qdl(fh, Path(tmp), dry_run=True)
            ensure_prebuilt_boot_archive(
                state,
                tag=args.release_tag,
                local_dir=pb_dir,
                boot_archive=pb_archive,
                require_bootconfig_stage0=True,
                dry_run=(pb_arg is None),
            )
            print(
                f"[DRY-RUN PASS] Dual-boot Stage 0 lossless upgrade preview ready (loader: {fh.name}; "
                "will back up active LUN4 boot_{slot}, unhook original Android kernel, re-pack matched stage0 + UEFI, "
                "verify 96 MiB SHA-256 readback, and reboot)"
            )
            return

        if args.boot_img is not None:
            if args.gpt4 is None:
                raise ValueError("离线 --upgrade-stage0 预演需同时提供 --boot-img 与 --gpt4。")
            boot_backup = args.boot_img.expanduser().resolve()
            gpt4_path = args.gpt4.expanduser().resolve()
            slot = args.slot
            rec_no_kernel = True
            lun4_pair = None
        else:
            if fh is None:
                raise ValueError("Missing Firehose loader")
            if not qdl:
                raise FileNotFoundError("qdl")
            backup_dir = new_backup_dir(work)
            print(f"已创建双系统引导升级备份目录：{backup_dir}")
            snap = read_lun4_boot_and_recovery_head(backup_dir, fh, qdl, run, slot=None)
            boot_backup = snap["boot_path"]
            gpt4_path = snap["gpt4_path"]
            slot = snap["slot"]
            rec_no_kernel = snap["recovery_has_no_kernel"]
            lun4_pair = (gpt4_path.read_bytes(), snap["gpt4_backup_path"].read_bytes())

        info = inspect_boot_for_stage0_upgrade(boot_backup, recovery_has_no_kernel=rec_no_kernel)
        if info["already_up_to_date"] and not args.force:
            print(
                f"当前活动槽 boot_{slot} 已包含新版安卓 Recovery 放行引导（flags={info['stage0_flags']:#x}, "
                f"rb={info['rollback_index']}），无需重复刷写（如需强制同步最新 UEFI 请加 --force）。"
            )
            return

        arc_path = ensure_prebuilt_boot_archive(
            state,
            tag=args.release_tag,
            local_dir=pb_dir,
            boot_archive=pb_archive,
            require_bootconfig_stage0=True,
            dry_run=False,
        )
        avb_key = (
            ensure_aosp_testkey(state, dry_run=False)
            if info["sealing_mode"] == "avb_rsa4096_locked_bl"
            else None
        )
        with tempfile.TemporaryDirectory(dir=work, prefix="upgrade-stage0-") as tmp:
            xml, meta = stage_upgrade_stage0(
                Path(tmp),
                slot=slot,
                boot_backup=boot_backup,
                gpt4=gpt4_path,
                prebuilt_boot_archive=arc_path,
                recovery_has_no_kernel=rec_no_kernel,
                sealing_mode=info["sealing_mode"],
                avb_key_path=avb_key,
                expected_rollback_index=info["rollback_index"],
            )
            execute_plan(
                xml,
                config=config,
                qdl=qdl or "qdl",
                firehose=fh if qdl else None,
                serial=args.serial,
                flash=not args.dry_run,
                run=run,
                gpt4=gpt4_path,
                lun4_source=lun4_pair,
                keep_in_edl=False,
            )
            if args.dry_run:
                print(
                    f"[DRY-RUN PASS] Dual-boot Stage 0 upgrade verified for boot_{slot} "
                    f"({meta['sealing_mode']}, rb={meta['rollback_index']}, flags={meta['stage0_flags']:#x})"
                )
            else:
                print(
                    f"PASS Dual-boot Stage 0 upgraded on boot_{slot} "
                    f"(96 MiB SHA-256 readback OK, rb={meta['rollback_index']}, rebooting)"
                )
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
