# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Read-only backup and inspection of Android boot images and partition tables."""
from __future__ import annotations

import json
from pathlib import Path
import sys
import tempfile
import time
import uuid
import xml.etree.ElementTree as ET
from typing import Any

import elden_gpt_carve as gpt
from elden_boot_image import boot_image_kind
from .console import run_cmd
from .firehose import stage_firehose_for_qdl
from .keys import AOSP_TESTKEY_PUB_SHA1
from .state import DEFAULT_BOARD_TOML, SCRIPTS_DIR, WizardState


def classify_boot_avb_route(inspect_report: dict[str, Any]) -> dict[str, Any]:
    """Translate `elden-sign-boot.py inspect` output into a plain-Chinese routing decision."""
    pubkey = (inspect_report.get("pubkey_sha1") or "").lower()
    rb = inspect_report.get("rollback_index")
    passed = bool(inspect_report.get("passed"))

    if pubkey == AOSP_TESTKEY_PUB_SHA1:
        if rb == 0:
            return {
                "route": "route1_aosp_rb0",
                "locked_bl_direct": True,
                "needs_oem_resign": False,
                "rollback_index": 0,
                "summary": "原厂 AOSP testkey 绿锁（ZUXOS .096 风格，rb=0），可直接免解 BL 安装！",
            }
        return {
            "route": "route1_aosp_nonzero_rb",
            "locked_bl_direct": True,
            "needs_oem_resign": False,
            "rollback_index": rb,
            "summary": f"原厂 AOSP testkey 绿锁（ZUXOS .073/.063 风格，rb={rb}），向导会自动继承 rollback_index 免解 BL 安装！",
        }
    if pubkey:
        return {
            "route": "oem_key_259_or_358",
            "locked_bl_direct": False,
            "needs_oem_resign": True,
            "rollback_index": rb,
            "summary": (
                f"检测到联想 OEM 签名（ZUXOS .259/.358，pubkey={pubkey[:12]}..., rb={rb}）。"
                "锁 BL 需先走免降级 LUN4 三分区 testkey 重签（scripts/elden_resign_testkey_chain.py），"
                "已解锁 BL 可直接制备带 AVB 页脚的镜像。"
            ),
        }
    return {
        "route": "unsigned_or_unknown",
        "locked_bl_direct": passed,
        "needs_oem_resign": False,
        "rollback_index": rb,
        "summary": "未检测到标准 AVB 签名（可能已是未签名镜像或已解锁 BL 环境）。",
    }


def format_unsigned_boot_error(inspect_report: dict[str, Any], *, slot: str) -> str:
    """Format a clear locked-BL fail-closed message when stock boot lacks a valid AVB route."""
    issues = "; ".join(
        str(item.get("message") or item.get("code") or "")
        for item in (inspect_report.get("issues") or [])[:2]
        if isinstance(item, dict)
    )
    detail = f"（{issues}）" if issues else ""
    return (
        f"原厂 boot_{slot}.img 缺少可识别的 AVB 签名路线{detail}（已阻断以防绿锁 AVB 校验失败），"
        f"请重新通过 9008 完整备份 96 MiB 原厂 boot_{slot}.img。"
    )


def require_locked_bl_stock_boot_route(
    stock_boot: Path,
    *,
    slot: str,
    allow_oem_resign: bool = True,
) -> dict[str, Any]:
    """Fail-closed AVB route validation for locked-BL installs before heavy assembly or flashing."""
    try:
        report = inspect_stock_boot(stock_boot)
        route = classify_boot_avb_route(report)
    except Exception as exc:
        raise RuntimeError(
            f"无法解析原厂 boot_{slot}.img 的 AVB 签名路线（已阻断以防绿锁 AVB 校验失败）：{exc}"
        ) from exc
    if route.get("route") == "unsigned_or_unknown":
        raise RuntimeError(format_unsigned_boot_error(report, slot=slot))
    if not allow_oem_resign and route.get("needs_oem_resign"):
        raise RuntimeError(
            f"检测到 boot_{slot}.img 为联想 .259/.358 OEM 签名（{route['summary']}）。"
            f"电脑端全量组装绿锁模式需先完成免降级 LUN4 三分区 testkey 重签（或改用「平板 3K 触控安装器」自动处理），"
            f"已提前阻断以避免耗时组装后失败。"
        )
    return route


def classify_boot_image_content(boot_path: Path) -> dict[str, Any]:
    """Explain which installation paths can use this backup."""
    try:
        kind = boot_image_kind(boot_path)
    except OSError as exc:
        return {
            "kind": "invalid",
            "has_android_kernel": False,
            "label": "无法读取引导文件",
            "advice": str(exc),
        }

    labels = {
        "invalid": ("引导镜像格式异常", "请选择完整的安卓 boot_a.img 或 boot_b.img 备份。"),
        "elden_installer": ("平板触控安装器", "要保留安卓，请选用安装前的原厂引导备份或对应系统的 boot.img。"),
        "macos_single_uefi": ("单系统 macOS 引导", "要保留安卓，请选用安装前的原厂引导备份或对应系统的 boot.img。"),
        "multiboot_with_android": ("多系统引导，内含安卓内核", "重装时可以提取其中的安卓内核。"),
        "stock_android": ("安卓引导镜像", "可用于单系统、安卓和 macOS 双系统或三系统安装。"),
    }
    label, advice = labels[kind]
    return {
        "kind": kind,
        "has_android_kernel": kind in ("stock_android", "multiboot_with_android"),
        "label": label,
        "advice": advice,
    }


def inspect_stock_boot(boot_img: Path) -> dict[str, Any]:
    res = run_cmd(
        [sys.executable, str(SCRIPTS_DIR / "elden-sign-boot.py"), "inspect", str(boot_img)],
        capture=True,
    )
    return json.loads(res.stdout)


def inspect_gpt_sku(gpt_main0: Path) -> dict[str, Any]:
    from multiboot.gpt_planner import inspect_lun0_gpt  # noqa: E402

    return inspect_lun0_gpt(gpt_main0.read_bytes(), board_toml=DEFAULT_BOARD_TOML)


def inspect_layout(primary: Path, backup: Path | None = None, *, allow_unknown: bool = True) -> dict[str, Any]:
    raw = primary.read_bytes()
    info = gpt.inspect_lun0_gpt(raw, DEFAULT_BOARD_TOML)
    if backup is not None:
        gpt.validate_backup_gpt(raw, backup.read_bytes(), info)
    parts = gpt.installed_partitions(info, allow_legacy_shared=True, allow_unknown_tail=allow_unknown)
    unknown = gpt.check_known_tail(info)
    installed = "macos" in parts
    systems = []
    if not installed or parts["userdata"]["num_sectors"] * gpt.SECTOR_SIZE > (1 << 30):
        systems.append("android")
    if installed:
        systems.append("macos")
    if "linux_rootfs" in parts:
        systems.append("linux")
    usable = info["last_usable_lba"] - gpt.USERDATA_FIRST_LBA + 1
    return {
        "ok": True, "sku_gb": sku_gb_from_gpt_info(info),
        "usable_gib": round(usable * gpt.SECTOR_SIZE / (1 << 30), 2),
        "already_carved": installed, "existing_systems": systems,
        "backup_checked": backup is not None, "shared": "shared_data" in parts,
        "legacy_shared_data": "shared_data" in parts
            and uuid.UUID(parts["shared_data"]["type_guid"]) == gpt.GUID_MS_BASIC_DATA,
        "unknown_partitions": unknown,
    }


def check_install_backups(slot: str, gpt4: Path | None, primary: Path | None = None,
                          backup: Path | None = None) -> None:
    if primary is not None:
        report = inspect_layout(primary, backup)
        if report["unknown_partitions"]:
            raise ValueError("将重建 LUN0 分区表，发现未知分区 "
                             + ", ".join(report["unknown_partitions"]) + "，请先保留分区表并确认用途。")
    if gpt4 is not None:
        gpt.check_install_slot(gpt.read_lun4_entries(gpt4), slot)


def inspect_slots(path: Path, slot: str) -> dict:
    entries = gpt.read_lun4_entries(path)
    report = {"slots": gpt.boot_slot_status(entries)}
    try:
        gpt.check_install_slot(entries, slot)
        return {**report, "ok": True, "active_slot": slot}
    except ValueError as exc:
        return {**report, "ok": False, "error": str(exc)}


def sku_gb_from_gpt_info(ginfo: dict[str, Any]) -> int:
    """Return canonical SKU GB (256 / 512 / 1024) from inspect_lun0_gpt() output."""
    disk_gib = int(ginfo.get("total_sectors", 0)) * 4096 / (1 << 30)
    if disk_gib > 700:
        return 1024
    if disk_gib > 350:
        return 512
    return 256


OVERLAP_NOTICE = (
    "已备份当前槽引导。安卓数据区与 macOS 引导分区重叠，主表和尾表仅供诊断。"
    "要保留资料请停止安装。确认可清空数据后，只在平板显示分区重叠提示时选择全新安装。"
)


def new_backup_dir(work_dir: Path) -> Path:
    backups = work_dir / "backups"
    backups.mkdir(parents=True, exist_ok=True)
    return Path(tempfile.mkdtemp(dir=backups, prefix=time.strftime("%Y%m%d-%H%M%S-")))


def read_lun0_pair(directory: Path, firehose: Path, qdl: str, run) -> tuple[bytes, bytes]:
    """Ask the programmer for the physical end, independent of the primary's backup LBA."""
    return _read_lun_gpt_pair(directory, 0, "gpt_main0.bin", "gpt_backup0.bin", "read_lun0.xml", firehose, qdl, run)


def read_lun4_pair(directory: Path, firehose: Path, qdl: str, run) -> tuple[bytes, bytes]:
    """Read both primary (LBA 0..5) and physical tail (5 sectors) GPT blobs from LUN4."""
    return _read_lun_gpt_pair(directory, 4, "gpt_main4.bin", "gpt_backup4.bin", "read_lun4.xml", firehose, qdl, run)


def _read_lun_gpt_pair(
    directory: Path,
    lun: int,
    main_name: str,
    backup_name: str,
    xml_name: str,
    firehose: Path,
    qdl: str,
    run,
) -> tuple[bytes, bytes]:
    root = ET.Element("data")
    for label, name, start, count in (
        ("PrimaryGPT", main_name, "0", 6),
        ("BackupGPT", backup_name, "NUM_DISK_SECTORS-5.", 5),
    ):
        ET.SubElement(root, "read", label=label, filename=name, file_sector_offset="0",
                      SECTOR_SIZE_IN_BYTES=str(gpt.SECTOR_SIZE), physical_partition_number=str(lun),
                      start_sector=start, num_partition_sectors=str(count))
    xml = directory / xml_name
    ET.ElementTree(root).write(xml, encoding="utf-8", xml_declaration=True)
    loader = stage_firehose_for_qdl(firehose, directory, dry_run=False)
    try:
        run([qdl, "-R", "-s", "ufs", loader, xml.name], cwd=directory)
    finally:
        (directory / loader).unlink(missing_ok=True)
    main = (directory / main_name).read_bytes()
    tail = (directory / backup_name).read_bytes()
    if len(main) != gpt.PRIMARY_GPT_BYTES or len(tail) != gpt.BACKUP_GPT_BYTES:
        raise ValueError(f"未能完整读取本机 LUN{lun} 主表和尾表，请重新备份。")
    return main, tail


def read_9008_backup(state: WizardState, firehose: Path, *, slot: str, qdl: str, dry_run: bool,
                     run, progress) -> Path:
    if dry_run:
        bdir = Path(state.work_dir) / "backups" / "preview"
    else:
        bdir = new_backup_dir(Path(state.work_dir))
    loader = stage_firehose_for_qdl(firehose, bdir, dry_run=dry_run)
    base = [qdl, "-R", "-s", "ufs", loader]
    gpt0 = bdir / "gpt_main0.bin"
    gpt4 = bdir / "gpt_main4.bin"
    tail = bdir / "gpt_backup0.bin"
    try:
        progress(25, "正在读取 LUN0 和 LUN4 主分区表…")
        run([*base, "read", "0/0+6", gpt0.name, "read", "4/0+6", gpt4.name], cwd=bdir, dry_run=dry_run)
        if dry_run:
            run([*base, "read", "0/<尾表位置>+5", tail.name, "read", f"4/<boot_{slot}位置>+24576",
                 f"boot_{slot}.img"], cwd=bdir, dry_run=True)
            return bdir
        primary = gpt0.read_bytes()
        info = gpt.read_lun0_metadata(primary)
        entries = {}
        try:
            entries = gpt.read_lun4_entries(gpt4)
            overlap = gpt.clean_install_input(primary, info) != primary
            slot = gpt.active_boot_slot(entries)
        except ValueError as exc:
            run([*base, "read", f"0/{info['last_usable_lba'] + 1}+5", tail.name], cwd=bdir)
            report = {"slots": gpt.boot_slot_status(entries) if entries else {}, "error": str(exc)}
            (bdir / "diagnosis.json").write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
            gpt.validate_backup_gpt(primary, tail.read_bytes(), info)
            raise ValueError(f"{exc} 已保留本机分区表和槽位诊断：{bdir}") from exc
        other = "b" if slot == "a" else "a"
        boot = bdir / f"boot_{slot}.img"
        head = bdir / f"boot_{other}_head.bin"
        vbmeta = bdir / f"vbmeta_{slot}.img"
        abl = bdir / f"stock_abl_{slot}.elf"
        first, last, _ = entries[f"boot_{slot}"]
        if last - first + 1 != 24576:
            raise ValueError(f"boot_{slot} 分区大小异常")
        reads = [*base, "read", f"0/{info['last_usable_lba'] + 1}+5", tail.name,
                 "read", f"4/{first}+24576", boot.name]
        if f"boot_{other}" in entries:
            reads.extend(["read", f"4/{entries[f'boot_{other}'][0]}+1", head.name])
        for name, dst in ((f"vbmeta_{slot}", vbmeta), (f"abl_{slot}", abl)):
            if name in entries:
                start, end, _ = entries[name]
                reads.extend(["read", f"4/{start}+{end - start + 1}", dst.name])
        progress(65, f"已识别 {slot.upper()} 槽，正在备份 boot_{slot} 和尾部分区表…")
        run(reads, cwd=bdir)
    finally:
        if not dry_run:
            (bdir / loader).unlink(missing_ok=True)

    gpt.validate_backup_gpt(primary, tail.read_bytes(), info)
    if boot.stat().st_size != 24576 * gpt.SECTOR_SIZE:
        raise IOError(f"boot_{slot} 备份不完整")
    shared = next((p for p in info["partitions"] if p["name"] == "shared_data"), None)
    repair_path = None
    if not overlap and shared and uuid.UUID(shared["type_guid"]) == gpt.GUID_MS_BASIC_DATA:
        repair_path = bdir / "shared-data-repair"
        gpt.export_shared_data_repair(primary, tail.read_bytes(), repair_path)
    gpt.installed_partitions(info, allow_legacy_shared=True, allow_unknown_tail=True)
    metadata = {
        "partition_overlap": overlap,
        "active_slot": slot, "other_slot": other, "slots": gpt.boot_slot_status(entries),
        "inactive_boot_empty": head.is_file() and head.read_bytes() == bytes(gpt.SECTOR_SIZE),
        "stock_vbmeta": str(vbmeta) if vbmeta.is_file() else "",
        "stock_abl": str(abl) if abl.is_file() else "",
        "unknown_partitions": gpt.check_known_tail(info),
        "shared_data_repair": str(repair_path) if repair_path else "",
    }
    (bdir / "backup_meta.json").write_text(json.dumps(metadata, indent=2) + "\n", encoding="utf-8")
    state.backup_dir = str(bdir)
    state.gpt_main0 = "" if overlap else str(gpt0)
    state.gpt_backup0 = "" if overlap else str(tail)
    state.gpt_main4 = str(gpt4)
    state.stock_boot = str(boot)
    state.stock_vbmeta = metadata["stock_vbmeta"]
    state.slot = slot
    state.mark_step("backup_done")
    return bdir


def inactive_slot_is_blank(stock: Path | None, gpt4: Path | None, slot: str) -> bool:
    if stock is None or gpt4 is None or stock.parent != gpt4.parent:
        return False
    meta = stock.parent / "backup_meta.json"
    if not meta.is_file():
        return False
    info = json.loads(meta.read_text(encoding="utf-8"))
    other = "b" if slot == "a" else "a"
    head = stock.parent / f"boot_{other}_head.bin"
    return (
        info.get("active_slot") == slot and info.get("other_slot") == other
        and info.get("inactive_boot_empty") is True
        and gpt4.is_file() and head.is_file() and head.read_bytes() == bytes(4096)
        and classify_boot_image_content(stock)["kind"] == "stock_android"
    )
