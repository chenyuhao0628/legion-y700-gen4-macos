# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Read-only backup and inspection of Android boot images and partition tables."""
from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import shutil
import sys
import tempfile
import time
import uuid
import xml.etree.ElementTree as ET
from typing import Any

import elden_gpt_carve as gpt
from elden_boot_image import boot_image_kind, inspect_boot_kernel_details
from .console import run_cmd
from .firehose import stage_firehose_for_qdl
from .keys import AOSP_TESTKEY_PUB_SHA1
from .state import DEFAULT_BOARD_TOML, REPO_ROOT, SCRIPTS_DIR, WizardState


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
        details = inspect_boot_kernel_details(boot_path)
        kind = details["kind"]
    except OSError as exc:
        return {
            "kind": "invalid",
            "has_android_kernel": False,
            "has_embedded_android_seed": False,
            "likely_rooted": False,
            "ramdisk_size": 0,
            "kernel_compression": "unknown",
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
    has_embedded_seed = bool(details.get("has_embedded_android_seed"))
    likely_rooted = bool(details.get("likely_rooted_or_patched"))
    if kind == "elden_installer" and has_embedded_seed:
        label = "平板触控安装器（内含原厂安卓内核）"
        advice = "二次重刷时会自动继承其中已随身打包的原厂安卓内核，不会丢失安卓启动能力。"
    elif kind == "stock_android" and likely_rooted:
        label = "安卓引导镜像（含自定义 ramdisk / Root 补丁）"
        advice = (
            "检测到该 boot.img 含有自定义 ramdisk 或 Root 补丁（如 Magisk / KernelSU / APatch）。"
            "建议优先使用同 ROM 未修补原版 boot.img 安装双系统，装好后再对 ESP 内的 android-boot.img 打 Root 补丁。"
        )
    stage0_legacy_recovery = False
    if kind == "multiboot_with_android":
        try:
            from multiboot.boot_hook_elden import inspect_stage0_recovery_status

            st0 = inspect_stage0_recovery_status(boot_path.read_bytes(), board_toml=DEFAULT_BOARD_TOML)
            stage0_legacy_recovery = bool(st0.get("legacy_recovery_stage0"))
        except (OSError, ValueError):
            stage0_legacy_recovery = False
        if stage0_legacy_recovery:
            label = "多系统引导，内含安卓内核（旧版双系统引导，会拦截安卓 Recovery）"
            advice = (
                "检测到旧版双系统引导，在 Fastboot 选择 Recovery mode 时会被弹回双系统菜单。"
                "可直接点下方按钮 10 秒无损升级双系统引导（不丢安卓和 macOS 数据）。"
            )
    return {
        "kind": kind,
        "has_android_kernel": kind in ("stock_android", "multiboot_with_android") or has_embedded_seed,
        "has_embedded_android_seed": has_embedded_seed,
        "likely_rooted": likely_rooted,
        "stage0_legacy_recovery": stage0_legacy_recovery,
        "ramdisk_size": int(details.get("ramdisk_size", 0)),
        "kernel_compression": str(details.get("kernel_compression", "unknown")),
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

LUN0_RANGE_NOTICE = (
    "已备份当前槽引导和 LUN4 分区表。检测到 LUN0 的 sda16+ 分区范围异常"
    "（常见于第三方移植包刷完尚未进安卓展开 userdata，原厂 sda1..sda15 保护区完好），"
    "主表和尾表仅供诊断。现在可直接继续刷入平板 3K 触控安装器并选择「深度清理并全新安装」，"
    "或先在首页使用「清理脏分区表」一键修复。"
)


def _load_script_mod(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS_DIR / filename)
    if not spec or not spec.loader:
        raise RuntimeError(f"Cannot load {filename}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def find_local_stock_android_boot(work_dir: Path, *, exclude: Path | None = None) -> Path | None:
    """Search local backup directories for an intact stock Android boot_a/b.img (~96 MiB)."""
    excl = exclude.resolve() if exclude and exclude.exists() else None
    roots = [
        work_dir / "backups",
        REPO_ROOT.parent / "elden-9008",
        REPO_ROOT.parent / "elden-9008/stage2b",
        Path.home() / "Downloads",
        Path.home() / "Desktop",
    ]
    seen: set[Path] = set()
    for root in roots:
        if not root.is_dir():
            continue
        patterns = ("boot*.img", "*boot_a*.img", "*boot_b*.img", "*stock*boot*.img")
        for pat in patterns:
            for cand in list(root.glob(pat)) + list(root.glob(f"*/{pat}")):
                if not cand.is_file():
                    continue
                rc = cand.resolve()
                if rc in seen or (excl is not None and rc == excl):
                    continue
                seen.add(rc)
                try:
                    sz = rc.stat().st_size
                    if not (32 * 1024 * 1024 <= sz <= 110 * 1024 * 1024):
                        continue
                except OSError:
                    continue
                cls = classify_boot_image_content(rc)
                if cls["kind"] == "stock_android":
                    return rc
    return None


def _find_local_testkey_abl(search_dirs: list[Path]) -> Path | None:
    """Locate a verified AOSP-testkey abl (pubkey 2597c218...) in common user folders, regardless of filename."""
    diag_mod = _load_script_mod("elden_avb_diag_wizard", "elden_avb_downgrade_diag.py")
    seen: set[Path] = set()
    skip_tokens = ("firehose", "devprg", "xbl", "vbmeta", "dtbo", "boot", "recovery", "persist", "gpt_")

    def _iter_candidates(base: Path) -> list[Path]:
        raw_files: list[Path] = []
        try:
            for item in sorted(base.iterdir()):
                if item.is_file():
                    raw_files.append(item)
                elif item.is_dir() and not item.name.startswith("."):
                    try:
                        for sub in sorted(item.iterdir()):
                            if sub.is_file():
                                raw_files.append(sub)
                    except OSError:
                        continue
        except OSError:
            return []
        preferred: list[Path] = []
        fallback: list[Path] = []
        for f in raw_files:
            ln = f.name.lower()
            if ln.endswith(".x") or any(tok in ln for tok in skip_tokens):
                continue
            if not ln.endswith((".elf", ".img", ".bin", ".mbn", ".melf")):
                continue
            try:
                sz = f.stat().st_size
                if not (64 * 1024 <= sz <= 8 * 1024 * 1024):
                    continue
                with f.open("rb") as fh:
                    magic = fh.read(4)
                if magic != b"\x7fELF" and magic[:2] != b"MZ":
                    continue
            except OSError:
                continue
            if "abl" in ln:
                preferred.append(f)
            else:
                fallback.append(f)
        return preferred + fallback

    for base in search_dirs:
        if not base or not base.is_dir():
            continue
        for cand in _iter_candidates(base):
            rc = cand.resolve()
            if rc in seen:
                continue
            seen.add(rc)
            try:
                info = diag_mod.inspect_abl_image(cand)
                if info.get("linuxloader_found") and info.get("avb_key_sha1") == AOSP_TESTKEY_PUB_SHA1:
                    return cand
            except Exception:
                continue
    return None


def inspect_files_oem_resign_helper(
    stock_boot: Path,
    *,
    slot: str,
    work_dir: Path,
    firehose_path: str = "",
    stock_vbmeta_raw: str = "",
    testkey_abl_raw: str = "",
) -> dict[str, Any]:
    """Resolve and validate vbmeta_{slot} and AOSP-testkey abl.elf for .259/.358 zero-downgrade resign."""
    vb_path = Path(stock_vbmeta_raw).expanduser() if stock_vbmeta_raw else None
    if not (vb_path and vb_path.is_file()):
        meta_p = stock_boot.parent / "backup_meta.json"
        if meta_p.is_file():
            try:
                m = json.loads(meta_p.read_text(encoding="utf-8"))
                cand = Path(m.get("stock_vbmeta", ""))
                if cand.is_file():
                    vb_path = cand
            except (OSError, json.JSONDecodeError, TypeError, ValueError) as exc:
                print(f"[WARN] 读取 {meta_p} 失败（已回退目录搜索 vbmeta）：{exc}", file=sys.stderr)
        if not (vb_path and vb_path.is_file()):
            for nm in (f"vbmeta_{slot}.img", "vbmeta_a.img", "vbmeta.img"):
                c = stock_boot.parent / nm
                if c.is_file():
                    vb_path = c
                    break

    abl_path = Path(testkey_abl_raw).expanduser() if testkey_abl_raw else None
    auto_abl: Path | None = None
    if not (abl_path and abl_path.is_file()):
        dirs = [stock_boot.parent, work_dir]
        if firehose_path:
            dirs.insert(0, Path(firehose_path).expanduser().parent)
        auto_abl = _find_local_testkey_abl(dirs)
        if auto_abl is not None:
            abl_path = auto_abl

    abl_ok = False
    abl_msg = ""
    if abl_path and abl_path.is_file():
        try:
            diag_mod = _load_script_mod("elden_avb_diag_wizard", "elden_avb_downgrade_diag.py")
            info = diag_mod.inspect_abl_image(abl_path)
            key_sha1 = info.get("avb_key_sha1")
            ln = abl_path.name.lower()
            if info.get("linuxloader_found") and key_sha1 == AOSP_TESTKEY_PUB_SHA1:
                abl_ok = True
                abl_msg = f"绿锁引导核验通过（{abl_path.name} · AOSP testkey {AOSP_TESTKEY_PUB_SHA1[:12]}…）"
            elif ln.endswith(".x"):
                abl_msg = (
                    "所选文件是联想加密的 .x 固件，不能直接改名使用；"
                    "请选用未加密的旧版 .073/.096/.138 绿锁 abl.elf / abl.img（约 1 MB）。"
                )
            elif not info.get("linuxloader_found"):
                if (
                    "firehose" in ln
                    or "devprg" in ln
                    or str(info.get("sha256") or "").startswith("a3899380")
                ):
                    abl_msg = (
                        "你选成了 9008 线刷协议引导（prog_firehose_ddr.elf / xbl_s_devprg_ns.melf），它不是开机引导 abl！"
                        "请改选旧版 .073/.096/.138 的 1 MB 绿锁 abl.elf / abl.img。"
                    )
                else:
                    abl_msg = (
                        f"所选文件（{abl_path.name}）不是有效的安卓启动引导（未找到 LinuxLoader，"
                        "可能选成了 9008 Firehose 或加密文件）；请改选旧版 .073/.096/.138 的 1 MB abl.elf / abl.img。"
                    )
            elif key_sha1 == getattr(diag_mod, "LENOVO_OEM_KEY_SHA1", "8fcb864f11f53ed11284615fb67685522085d3a2"):
                abl_msg = (
                    f"所选 {abl_path.name} 是新版 .259/.358 联想正式签名 abl（公钥 {key_sha1[:12]}…），"
                    "不能用于绿锁替换；请改选旧版 .073/.096/.138 的 AOSP testkey 版 abl.elf / abl.img。"
                )
            else:
                abl_msg = (
                    f"所选 {abl_path.name} 不是旧版绿锁引导（公钥={key_sha1 or '未知'}，"
                    f"需要 .073/.096/.138 的 AOSP testkey 版 abl.elf / abl.img）"
                )
        except Exception as exc:
            abl_msg = f"abl 校验失败：{exc}"

    return {
        "needed": True,
        "stock_vbmeta": str(vb_path) if (vb_path and vb_path.is_file()) else "",
        "testkey_abl": str(abl_path) if (abl_path and abl_path.is_file()) else "",
        "auto_found_abl": str(auto_abl) if auto_abl else "",
        "abl_ok": abl_ok,
        "abl_msg": abl_msg,
    }


def stage_oem_resign_installer_bundle(
    *,
    stock_boot: Path,
    stock_vbmeta: Path,
    testkey_abl: Path,
    avb_key: Path,
    installer_img: Path,
    gpt4: Path,
    out_dir: Path,
    slot: str,
    log_fn=None,
) -> dict[str, Any]:
    """Build .259/.358 zero-downgrade 3-partition testkey chain bundle & stage 1-click rollback files."""
    resign_mod = _load_script_mod("elden_resign_chain_wizard", "elden_resign_testkey_chain.py")
    out_dir.mkdir(parents=True, exist_ok=True)
    manifest = resign_mod.build_testkey_chain_bundle(
        stock_vbmeta=stock_vbmeta,
        stock_boot=stock_boot,
        testkey_abl=testkey_abl,
        avb_key=avb_key,
        out_dir=out_dir,
        raw_esp_boot=installer_img,
        gpt4=gpt4,
        slot=slot,
    )
    shutil.copyfile(stock_boot, out_dir / f"stock_boot_{slot}.img")
    shutil.copyfile(stock_vbmeta, out_dir / f"stock_vbmeta_{slot}.img")
    meta_p = stock_boot.parent / "backup_meta.json"
    staged_stock_abl = False
    if meta_p.is_file():
        try:
            raw_abl = json.loads(meta_p.read_text(encoding="utf-8")).get("stock_abl", "")
        except (OSError, json.JSONDecodeError, AttributeError) as exc:
            raise RuntimeError(
                f"读取回滚元数据 {meta_p} 失败，无法准备原厂 stock_abl_{slot}.elf：{exc}"
            ) from exc
        if raw_abl:
            s_abl = Path(raw_abl)
            if not s_abl.is_file():
                raise FileNotFoundError(
                    f"backup_meta.json 指向的原厂 abl 备份不存在：{s_abl}，无法生成完整的一键回滚目录。"
                )
            shutil.copyfile(s_abl, out_dir / f"stock_abl_{slot}.elf")
            staged_stock_abl = True
    if not staged_stock_abl and log_fn is not None:
        log_fn(
            f"[警告] 未在备份目录找到原厂 stock_abl_{slot}.elf，如需通过 restore_stock_lun4.xml 回滚请确保另行留存原厂 abl。"
        )
    return manifest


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
        overlap = False
        lun0_range_error = ""
        try:
            entries = gpt.read_lun4_entries(gpt4)
            slot = gpt.active_boot_slot(entries)
            try:
                overlap = gpt.clean_install_input(primary, info) != primary
            except gpt.PartitionOverlap:
                raise
            except ValueError as lun0_exc:
                # read_lun0_metadata() already proved sda1..sda15 match board.toml; verify their
                # usable-range bounds as well. Non-overlap sda16+ range anomalies (e.g. unexpanded
                # userdata on a freshly flashed 3rd-party ROM, Issue #69) must NOT block backing up
                # LUN4 gpt_main4.bin and boot_{slot}.img.
                if "重叠" in str(lun0_exc):
                    raise
                gpt._validate_ranges(info["partitions"][:15], info["first_usable_lba"], info["last_usable_lba"])
                lun0_range_error = str(lun0_exc)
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
    lun0_unusable = overlap or bool(lun0_range_error)
    shared = next((p for p in info["partitions"] if p["name"] == "shared_data"), None)
    repair_path = None
    if not lun0_unusable and shared and uuid.UUID(shared["type_guid"]) == gpt.GUID_MS_BASIC_DATA:
        repair_path = bdir / "shared-data-repair"
        gpt.export_shared_data_repair(primary, tail.read_bytes(), repair_path)
    if not lun0_range_error:
        gpt.installed_partitions(info, allow_legacy_shared=True, allow_unknown_tail=True)
    metadata = {
        "partition_overlap": overlap,
        "lun0_range_error": lun0_range_error,
        "active_slot": slot, "other_slot": other, "slots": gpt.boot_slot_status(entries),
        "inactive_boot_empty": head.is_file() and head.read_bytes() == bytes(gpt.SECTOR_SIZE),
        "stock_vbmeta": str(vbmeta) if vbmeta.is_file() else "",
        "stock_abl": str(abl) if abl.is_file() else "",
        "unknown_partitions": gpt.check_known_tail(info),
        "shared_data_repair": str(repair_path) if repair_path else "",
    }
    (bdir / "backup_meta.json").write_text(json.dumps(metadata, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    state.backup_dir = str(bdir)
    state.gpt_main0 = "" if lun0_unusable else str(gpt0)
    state.gpt_backup0 = "" if lun0_unusable else str(tail)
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
