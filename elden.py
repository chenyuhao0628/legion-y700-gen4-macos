#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""联想拯救者 Y700 四代（TB322FC / elden）一键安装、更新与多系统向导。

把原本分散在 9 个脚本中的流程收口为统一中文交互向导（同时支持非交互命令行参数与 --dry-run）：
  1. 首次安装（单系统 macOS / Android+macOS 双系统 / Android+Linux+macOS 三系统 / 4-5 系统实验）
  2. 一键无损更新已装好的 macOS（拉最新预编译包 -> 本地快速重拼 BOOT.BIN -> 免 9008 机内 OTA）
  3. 一键安装/更新平板配套小工具（EldenStatus 含免 sudo 一键切系统、软键盘、EldenOta 等）
  4. 1 分钟无损恢复原厂安卓（自动识别槽位与 .259/.358 OEM 签名，先干跑校验再写回）
  5. 只读体检与排错工具箱（电脑依赖、原厂备份、10 固件体检、一键拉取平板黑匣子日志）

严守安全红线：
  - 绝不触碰 LUN0 保护分区 sda1..sda15（LBA 6..5,972,391）
  - 刷机前强制通过 verify_release.py / doctor / qdl -n 干跑门禁与人工红字确认
  - 100% 零专有固件分发合规：所有专有固件均从用户本机备份中提取校验
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import shlex
import sys
import time
from typing import Any

SCRIPTS_DIR = Path(__file__).resolve().parent / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

from elden_wizard import toolkit, updates
from elden_wizard.backup import (
    check_install_backups, classify_boot_avb_route, classify_boot_image_content, find_local_stock_android_boot,
    format_unsigned_boot_error, inactive_slot_is_blank, inspect_files_oem_resign_helper, inspect_gpt_sku,
    inspect_stock_boot, read_9008_backup, sku_gb_from_gpt_info, stage_oem_resign_installer_bundle,
)
from elden_wizard.commands import (
    build_assemble_cmd, build_installer_prep_cmd, build_multiboot_stage_cmd, build_restore_cmd,
    build_stage2b_cmd, copy_multiboot_store, macos_disk_geometry, stage_single_os_bundle,
    verify_installer_xml_cmd,
)
from elden_wizard.console import c_bold, c_cyan, c_green, c_red, c_yellow, display_command, print_banner, run_cmd
from elden_wizard.firehose import check_firehose_selection, stage_firehose_for_qdl
from elden_wizard.host import FIREHOSE_CANDIDATES, auto_discover_firehose, detect_host_environment
from elden_wizard.keys import AOSP_TESTKEY_PUB_SHA1, BUNDLED_AOSP_TESTKEY, ensure_aosp_testkey, verify_aosp_testkey_pem
from elden_wizard.network import (
    DEFAULT_RELEASE_TAG, GITHUB_API_LATEST, GITHUB_REPO, MIRROR_FALLBACK_ORDER, MIRROR_PRESETS,
    _build_url_opener, _release_download_url, build_network_env, candidate_mirror_modes, get_mirror_prefix,
    mirror_status_label, normalize_mirror_prefix, probe_mirrors, rewrite_github_url,
)
from elden_wizard.releases import (
    INSTALLER_IMG_NAME, INSTALLER_SHA_NAME, LINUX_PREBUILT_REQUIRED_FILES, PREBUILT_REQUIRED_FILES,
    ensure_linux_prebuilt_archive, ensure_on_device_installer_image, ensure_prebuilt_archives,
    select_prebuilt_release_assets,
)
from elden_wizard.state import DEFAULT_BOARD_TOML, DEFAULT_CONFIG, DEFAULT_PROFILE, DEFAULT_WORK_ROOT, REPO_ROOT, WizardState
from elden_wizard.upstream import (
    PATCH_SERIES_DIR, UPSTREAM_GIT_URL, UPSTREAM_PINNED_COMMIT, UPSTREAM_TARBALL_URL, ensure_patched_upstream,
)


def clean_dragged_path(raw: str) -> Path | None:
    """Clean a file/folder path dragged into macOS/Linux Terminal (quotes, \\ escapes, ~)."""
    text = raw.strip()
    if not text:
        return None
    try:
        parts = shlex.split(text)
        cleaned = parts[0] if len(parts) == 1 else text
    except ValueError:
        cleaned = text.strip("'\"")
        cleaned = re.sub(r"\\([ ()'\"&\[\]])", r"\1", cleaned)
    return Path(cleaned).expanduser().resolve()


def ask_choice(prompt: str, options: list[tuple[str, str]], default_idx: int = 1) -> str:
    """Prompt user to pick one numbered option; returns the chosen key."""
    print(f"\n{c_bold(prompt)}")
    for idx, (_key, label) in enumerate(options, 1):
        tag = c_green(" (推荐)") if idx == default_idx else ""
        print(f"  [{idx}] {label}{tag}")
    while True:
        raw = input(f"请输入序号 [默认 {default_idx}]: ").strip()
        if not raw:
            return options[default_idx - 1][0]
        if raw.isdigit():
            n = int(raw)
            if 1 <= n <= len(options):
                return options[n - 1][0]
        print(c_yellow(f"请输入 1 到 {len(options)} 之间的数字。"))


def ask_yes_no(prompt: str, default: bool = True) -> bool:
    hint = "Y/n" if default else "y/N"
    while True:
        raw = input(f"{prompt} [{hint}]: ").strip().lower()
        if not raw:
            return default
        if raw in ("y", "yes", "是"):
            return True
        if raw in ("n", "no", "否"):
            return False
        print(c_yellow("请输入 y 或 n。"))


def ask_text(prompt: str, default: str = "") -> str:
    suffix = f" [默认: {default}]" if default else ""
    raw = input(f"{prompt}{suffix}: ").strip()
    return raw if raw else default


def ask_int(prompt: str, default: int, min_val: int, max_val: int) -> int:
    while True:
        raw = input(f"{prompt} ({min_val}~{max_val}) [默认 {default}]: ").strip()
        if not raw:
            return default
        if raw.isdigit():
            val = int(raw)
            if min_val <= val <= max_val:
                return val
        print(c_yellow(f"请输入 {min_val} 到 {max_val} 之间的整数。"))


def ask_path(
    prompt: str,
    *,
    default: Path | None = None,
    must_exist: bool = True,
    expect_dir: bool = False,
    allow_empty: bool = False,
) -> Path | None:
    hint = f" [默认: {default}]" if default else ""
    while True:
        raw = input(f"{prompt}（可直接把文件/文件夹拖进窗口）{hint}: ").strip()
        if not raw:
            if default is not None and (not must_exist or default.exists()):
                return default
            if allow_empty:
                return None
            print(c_yellow("路径不能为空，请拖入或输入有效路径。"))
            continue
        p = clean_dragged_path(raw)
        if p is None:
            continue
        if must_exist and not p.exists():
            print(c_red(f"找不到路径：{p}"))
            continue
        if must_exist and expect_dir and not p.is_dir():
            print(c_red(f"需要文件夹路径，但传入的是文件：{p}"))
            continue
        if must_exist and not expect_dir and p.is_dir():
            print(c_red(f"需要文件路径，但传入的是文件夹：{p}"))
            continue
        return p


def ask_firehose(prompt: str, state: WizardState, *, dry_run: bool, allow_empty: bool = False) -> Path | None:
    default = Path(state.firehose_path) if state.firehose_path else None
    if default is None or (not default.is_file() and not dry_run):
        default = auto_discover_firehose()
    while True:
        path = ask_path(prompt, default=default, must_exist=not dry_run, allow_empty=allow_empty)
        if path is None:
            return None
        try:
            check_firehose_selection(path, dry_run=dry_run)
        except (ValueError, OSError) as exc:
            print(c_red(str(exc)))
            default = None
            continue
        state.firehose_path = str(path)
        return path


def run_9008_readonly_backup(state: WizardState, firehose: Path, *, slot: str = "a", dry_run: bool = False) -> Path:
    """Guided read-only 9008 backup of GPT + boot + vbmeta into ~/EldenMacOS-Work/backups/<ts>/."""
    print_banner("9008 只读备份向导（绝对不写入设备）")
    print("请按以下步骤让平板进入 9008（EDL）模式：")
    print("  1. 长按平板「电源键 + 音量减」约 10 秒彻底关机（黑屏后松手）；")
    print("  2. 只按住「音量加键」不放，将长边 Type-C 数据线直连电脑 USB 口（勿接扩展坞）；")
    print("  3. 保持 3～5 秒即可松手（屏幕保持黑屏属于正常现象）。")
    if not dry_run:
        input("\n平板进入 9008 并插好线后，按回车键开始只读备份...")

    bdir = read_9008_backup(state, firehose, slot=slot, qdl="qdl", dry_run=dry_run,
                           run=run_cmd, progress=lambda _, message: print(message))
    if not dry_run:
        print(c_green(f"  PASS 已备份 {state.slot.upper()} 槽引导和分区表到 {bdir}"))
    return bdir


# ---------------------------------------------------------------------------
# Flow 1: Guided First-Time Install (Single-OS or Multi-OS)
# ---------------------------------------------------------------------------

def flow_first_install(state: WizardState, env_info: dict[str, Any], *, dry_run: bool = False) -> int:
    print_banner("首次安装向导（单系统 macOS / 双系统 / 三系统）")
    if not env_info["supported_host"]:
        print(c_yellow("当前系统为 Windows（原生不支持本地 APFS 组装），推荐直接走「平板机内触控安装器」路线："))
        print("  • 只需 6 秒通过 9008 刷入机内安装器，无需 Mac / Linux / WSL2，也无需手动提取固件；")
        print("  • 平板直接进入 3K 触控界面，可自由选择单系统/双系统/三系统与自定义空间比例！")
        if ask_yes_no("是否立即启动「平板机内触控安装器」6 秒刷入向导？", default=True):
            return flow_tablet_installer(state, env_info, dry_run=dry_run)
        print(c_red("已取消。也可在 WSL2(KVM) 中运行本向导。"))
        return 1
    missing = env_info["missing_assemble"] + env_info["missing_pack"]
    if missing:
        print(c_red(f"缺少组装或打包工具：{', '.join(missing)}"))
        print(f"请先执行：{c_bold(env_info['install_hint'])}")
        return 1

    # Step 1: Choose OS combination
    preset = ask_choice(
        "第 1 步：选择你要安装的系统组合",
        [
            ("android-macos", "Android (ZUXOS) + macOS 27.3 双系统（保留原厂安卓，免解 BL 绿锁 + 3K 触控开机选单）"),
            ("macos-only", "纯单系统 macOS 27.3（空间最大化，仍可随时 1 分钟还原原厂安卓）"),
            ("android-linux-macos", "Android + Mainline Linux + macOS 三系统（免解 BL 绿锁）"),
            ("android-linux-macos-ipados", "四系统开发版（三系统 + 实验性 iPadOS 扩展槽位）"),
            ("all-5os-lab", "五系统研究版（四系统 + Windows ARM64 研究占位，仅建议 512GB/1TB）"),
        ],
        default_idx=1,
    )
    state.last_os_preset = preset
    is_multiboot = preset != "macos-only"
    allow_exp = preset in ("android-linux-macos-ipados", "all-5os-lab")
    allow_res = preset == "all-5os-lab"

    slot = ask_choice(
        "第 2 步：确认平板当前激活的安卓槽位（绝大多数出厂机器都是 A 槽）",
        [("a", "A 槽（默认，boot_a）"), ("b", "B 槽（boot_b，需提供 gpt_main4.bin）")],
        default_idx=1 if state.slot == "a" else 2,
    )
    state.slot = slot

    # Step 3: Backup files & Firehose
    firehose = ask_firehose("第 3 步：指定 Firehose 引导文件（prog_firehose_ddr.elf）", state, dry_run=dry_run)

    has_backup = ask_yes_no("你是否已经备份过原厂 gpt_main0.bin 和 boot_a/b.img？", default=bool(state.gpt_main0 and state.stock_boot))
    if not has_backup:
        if firehose is None:
            print(c_red("需要 Firehose 引导文件才能执行 9008 只读备份。"))
            return 1
        run_9008_readonly_backup(state, firehose, slot=slot, dry_run=dry_run)
        slot = state.slot

    gpt_main0 = ask_path(
        "指定原厂 LUN0 分区表备份（gpt_main0.bin）",
        default=Path(state.gpt_main0) if state.gpt_main0 else None,
        must_exist=not dry_run,
    )
    stock_boot = ask_path(
        f"指定原厂 boot_{slot}.img 备份（96 MiB）",
        default=Path(state.stock_boot) if state.stock_boot else None,
        must_exist=not dry_run,
    )
    gpt_main4 = ask_path(
        "指定本机 gpt_main4.bin（B 槽必选，A 槽可选）",
        default=Path(state.gpt_main4) if state.gpt_main4 else None,
        must_exist=not dry_run, allow_empty=slot == "a",
    )
    assert gpt_main0 is not None and stock_boot is not None
    state.gpt_main0 = str(gpt_main0)
    state.stock_boot = str(stock_boot)
    if gpt_main4:
        state.gpt_main4 = str(gpt_main4)
    state.save()

    # Auto-inspect SKU & AVB route
    sku_gb = 512
    unlocked_bl = state.unlocked_bl
    if not dry_run and gpt_main0.is_file():
        tail = Path(state.gpt_backup0) if state.gpt_backup0 else None
        check_install_backups(slot, gpt_main4, gpt_main0, tail)
        ginfo = inspect_gpt_sku(gpt_main0)
        sku_gb = sku_gb_from_gpt_info(ginfo)
        print(c_green(f"  [体检 PASS] 识别到 {sku_gb} GB 存储机型（可用 {ginfo.get('usable_after_protected_gib')} GiB），sda1..sda15 保护分区校验一致！"))
    if not dry_run and stock_boot.is_file():
        avb_rep = inspect_stock_boot(stock_boot)
        route = classify_boot_avb_route(avb_rep)
        print(f"  [AVB 路线] {route['summary']}")
        if route["needs_oem_resign"]:
            unlocked_choice = ask_choice(
                "检测到 .259/.358 OEM 签名，请选择你的 Bootloader 状态",
                [
                    ("unlocked", "我已解锁 Bootloader（走 Route 2，无需重签直接继续）"),
                    ("resign_guide", "我是原厂绿锁（需先完成免降级 LUN4 三分区重签，退出并打印准确命令）"),
                ],
                default_idx=1,
            )
            if unlocked_choice == "resign_guide":
                print(c_yellow("\n请先按 docs/FIRST_INSTALL.md §1.3 用 scripts/elden_resign_testkey_chain.py 完成 Stage A，再重新运行本向导！"))
                return 0
            unlocked_bl = True
        else:
            unlocked_bl = not ask_yes_no("是否保持原厂绿锁（免解 Bootloader，推荐选 Y）？", default=True)
            if not unlocked_bl and route.get("route") == "unsigned_or_unknown":
                print(c_red("\nERROR: " + format_unsigned_boot_error(avb_rep, slot=slot)))
                return 1
    state.unlocked_bl = unlocked_bl

    # Step 4: Firmware & sensors pack
    fw_dir = ask_path(
        "第 4 步：指定本机提取的 10 个专有固件目录",
        default=Path(state.fw_dir) if state.fw_dir else None,
        must_exist=not dry_run,
        expect_dir=True,
    )
    assert fw_dir is not None
    state.fw_dir = str(fw_dir)
    if not dry_run:
        run_cmd([
            sys.executable, str(SCRIPTS_DIR / "check_firmware_pins.py"),
            "--fw-root", str(fw_dir), "--require-video", "--require-audio",
        ])

    # Auto-detect erhai-sensors.pack & touch firmware inside fw_dir
    sensors_cand = fw_dir / "erhai-sensors.pack"
    if not sensors_cand.is_file() and state.sensors_pack and Path(state.sensors_pack).is_file():
        sensors_cand = Path(state.sensors_pack)
    sensors_pack = sensors_cand if sensors_cand.is_file() else ask_path(
        "可选：指定 erhai-sensors.pack（用于自动旋屏与自动亮度，直接回车跳过）",
        allow_empty=True,
        must_exist=not dry_run,
    )
    if sensors_pack:
        state.sensors_pack = str(sensors_pack)

    touch_fw: Path | None = None
    for cand in (fw_dir / "novatek_ts_csot_3k_fw.bin", fw_dir / "novatek/novatek_ts_csot_3k_fw.bin"):
        if cand.is_file():
            touch_fw = cand
            break

    # Step 5: Sizing, RAM & macOS login account
    ram_gb = ask_choice(
        "第 5 步：选择平板内存规格",
        [("16", "16 GB 内存（默认 GPU 预留 1536 MiB）"), ("12", "12 GB 内存（自动调整 GPU 预留 1024 MiB）")],
        default_idx=1,
    )
    gpu_ws_reserve = 1024 if ram_gb == "12" else None

    android_gib: int | None = None
    linux_gib: int | None = None
    shared_gib = 0
    include_linux_rootfs = False
    if is_multiboot:
        usable_est = 926 if sku_gb >= 900 else (448 if sku_gb >= 512 else 210)
        rec_and = 256 if sku_gb >= 900 else (128 if sku_gb >= 512 else 64)
        max_and = max(32, usable_est - 64 - (32 if ("linux" in preset or preset == "all-5os-lab") else 0))
        android_gib = ask_int("分配给原厂 Android 的空间 (GiB)", default=min(rec_and, max_and), min_val=16, max_val=max_and)
        if "linux" in preset or preset == "all-5os-lab":
            rec_lin = 128 if sku_gb >= 900 else (96 if sku_gb >= 512 else 56)
            max_lin = max(32, usable_est - android_gib - 64)
            linux_gib = ask_int("分配给 Mainline Linux 的空间 (GiB)", default=min(rec_lin, max_lin), min_val=32, max_val=max_lin)
            include_linux_rootfs = ask_yes_no(
                "是否一并自动下载零固件 Linux 预构建包、注入本机固件并打包直刷镜像（强烈推荐，开机即可直接进 Linux）？",
                default=True,
            )
        if ask_yes_no("是否顺带切出一个跨系统共享的 exFAT 分区（Android/macOS/Linux 互传文件）？", default=False):
            max_sh = max(4, min(256, usable_est - android_gib - (linux_gib or 0) - 64))
            shared_gib = ask_int("共享分区大小 (GiB)", default=min(32, max_sh), min_val=4, max_val=max_sh)
        mac_est = max(64, usable_est - android_gib - (linux_gib or 0) - shared_gib)
        summary_parts = [f"Android {android_gib} GiB ({android_gib * 100 // usable_est}%)"]
        if linux_gib:
            summary_parts.append(f"Linux {linux_gib} GiB ({linux_gib * 100 // usable_est}%)")
        if shared_gib:
            summary_parts.append(f"共享 {shared_gib} GiB ({shared_gib * 100 // usable_est}%)")
        summary_parts.append(f"macOS ~{mac_est} GiB ({mac_est * 100 // usable_est}%)")
        print(c_green("  [自定义分配预览] " + "  +  ".join(summary_parts)))

    mac_user = ask_text("设置 macOS 开机用户名（英文小写）", default="y700")
    mac_pass = ask_text("设置 macOS 开机登录密码", default="123456")

    # Step 6: Auto-fetch prebuilt archives + patched upstream + AOSP key
    print_banner("正在自动准备预编译包、上游代码树与分区规划")
    prebuilt_dir = ensure_prebuilt_archives(state, dry_run=dry_run)
    upstream_dir = ensure_patched_upstream(state, dry_run=dry_run)
    avb_key = None if unlocked_bl else ensure_aosp_testkey(state, dry_run=dry_run)

    # Step 7: Carve GPT & auto-read exact MACOS_DISK_SIZE_MIB / MACOS_PART_SECTORS
    plan_dir = Path(state.work_dir) / f"plan-{preset}"
    plan_dir.mkdir(parents=True, exist_ok=True)
    if is_multiboot:
        plan_cmd = [
            sys.executable, str(SCRIPTS_DIR / "elden_multiboot.py"), "plan",
            "--preset", preset, "--gpt-main", str(gpt_main0), "--slot", slot, "--out-dir", str(plan_dir),
        ]
        if android_gib is not None:
            plan_cmd.extend(["--android-gib", str(android_gib)])
        if linux_gib is not None:
            plan_cmd.extend(["--linux-gib", str(linux_gib)])
        if shared_gib > 0:
            plan_cmd.extend(["--shared-gib", str(shared_gib)])
        if gpt_main4:
            plan_cmd.extend(["--gpt4", str(gpt_main4)])
        if allow_exp:
            plan_cmd.append("--allow-experimental")
        if allow_res:
            plan_cmd.append("--allow-research")
        run_cmd(plan_cmd, dry_run=dry_run)
    else:
        carve_cmd = [
            sys.executable, str(SCRIPTS_DIR / "elden_gpt_carve.py"),
            "--gpt-main", str(gpt_main0), "--userdata-gib", "1", "--slot", slot, "--out-dir", str(plan_dir),
        ]
        if gpt_main4:
            carve_cmd.extend(["--gpt4", str(gpt_main4)])
        run_cmd(carve_cmd, dry_run=dry_run)

    disk_size_mib, part_sectors = macos_disk_geometry(plan_dir, sku_gb, dry_run=dry_run)
    print(c_green(f"  [自动算参] MACOS_DISK_SIZE_MIB={disk_size_mib}, MACOS_PART_SECTORS={part_sectors}"))

    # Step 8: Assemble macOS disk.img + BOOT.BIN natively
    print_banner("正在组装 macOS 系统盘与 BOOT.BIN（耗时约 3～8 分钟，视网速而定）")
    asm_work = Path(state.work_dir) / f"assemble-{preset}"
    asm_cmd = build_assemble_cmd(
        host_os=env_info["os"],
        prebuilt_dir=prebuilt_dir,
        upstream_dir=upstream_dir,
        fw_dir=fw_dir,
        work_dir=asm_work,
        profile=state.profile,
        disk_size_mib=disk_size_mib,
        sensors_pack=sensors_pack,
        user=mac_user,
        password=mac_pass,
        gpu_ws_reserve_mib=gpu_ws_reserve,
        use_sudo=(env_info["os"] == "Darwin"),
        dry_run=dry_run,
    )
    run_cmd(asm_cmd, env=build_network_env(state), dry_run=dry_run)

    disk_img = asm_work / "volumes/disk.img"
    boot_bin = asm_work / "release/BOOT.BIN"
    raw_esp_boot = asm_work / "release/boot-elden-esp-raw.img"
    unixnu_efi = asm_work / "out/UniXNU.efi"
    state.record_assembly(asm_work, dry_run=dry_run)

    # Step 9: Package Stage 2B sparse + final flash bundle
    print_banner("正在打包 Stage 2B 镜像与引导文件并跑安全红线体检")
    sparse_dir = Path(state.work_dir) / f"stage2b-{preset}"
    s2b_cmd = build_stage2b_cmd(
        work_dir=sparse_dir,
        boot_bin=boot_bin,
        unixnu_efi=unixnu_efi,
        profile=state.profile,
        disk_img=disk_img,
        partition_sectors=part_sectors,
        raw_esp_boot=None if is_multiboot else raw_esp_boot,
        stock_boot=None if is_multiboot else stock_boot,
        avb_key=None if is_multiboot else avb_key,
        unlocked_bl=unlocked_bl,
        sensors_pack=sensors_pack,
    )
    run_cmd(s2b_cmd, dry_run=dry_run)

    if is_multiboot:
        bundle_dir = Path(state.work_dir) / f"bundle-{preset}"
        mb_cmd = build_multiboot_stage_cmd(
            preset=preset,
            gpt_main0=gpt_main0,
            prebuilt_boot_archive=prebuilt_dir / "elden-prebuilt-boot.tar.zst",
            out_dir=bundle_dir,
            android_boot=stock_boot,
            avb_key=avb_key,
            unlocked_bl=unlocked_bl,
            boot_bin=boot_bin,
            identity_bin=sparse_dir / "IDENTITY.BIN",
            sensors_pack=sensors_pack,
            touch_fw=touch_fw,
            android_gib=android_gib,
            linux_gib=linux_gib,
            shared_gib=shared_gib,
            slot=slot,
            gpt4=gpt_main4,
            lang="zh",
            allow_experimental=allow_exp,
            allow_research=allow_res,
            build_esp_fat=True,
        )
        if not dry_run:
            copy_multiboot_store(sparse_dir, bundle_dir)
        run_cmd(mb_cmd, dry_run=dry_run)
        flash_xmls = ["flash_gpt0_multiboot.xml", "flash_stage2b_multiboot.xml"]
        if include_linux_rootfs:
            print_banner("正在准备 Mainline Linux 系统镜像（注入本机原厂固件 + 自动启用 Boot Guard）")
            linux_arc = ensure_linux_prebuilt_archive(state, dry_run=dry_run)
            if dry_run:
                print(c_cyan(f"  [DRY-RUN] 将解包 {linux_arc} -> 注入 {fw_dir} 固件 -> 生成 {bundle_dir / 'linux_rootfs.sparse'}"))
            else:
                from multiboot.linux_packager import build_linux_ext4_sparse  # noqa: E402

                lay_mb = json.loads((bundle_dir / "layout_summary.json").read_text(encoding="utf-8"))
                lin_part = lay_mb["by_name"]["linux_rootfs"]
                build_linux_ext4_sparse(
                    archive_path=linux_arc,
                    partition_sectors=int(lin_part["num_sectors"]),
                    out_sparse=bundle_dir / "linux_rootfs.sparse",
                    work_dir=Path(state.work_dir) / f"linux-stage-{preset}",
                    partlabel=str(lin_part["name"]),
                    fw_dir=fw_dir,
                    downloads_dir=Path(state.work_dir) / "downloads",
                    config_path=DEFAULT_CONFIG,
                    wizard_state=state,
                    allow_public_fallback=state.mirror_mode != "offline",
                )
            flash_xmls.append("flash_linux_rootfs.xml")
        run_cmd(
            [sys.executable, str(SCRIPTS_DIR / "elden_multiboot.py"), "doctor", "--bundle", str(bundle_dir), "--require-user-payloads"],
            dry_run=dry_run,
        )
    else:
        bundle_dir = sparse_dir
        flash_xmls = stage_single_os_bundle(plan_dir, bundle_dir, gpt4=gpt_main4, dry_run=dry_run, run=run_cmd)

    state.last_bundle_dir = str(bundle_dir)
    state.mark_step("bundle_ready")
    print(c_green(f"\nPASS 所有刷机文件已打包并体检通过：{bundle_dir}"))

    # Step 10: qdl -n dry-run + explicit human safety confirmation before flashing
    if firehose is None or not env_info["tools"].get("qdl"):
        print(c_yellow("未检测到 qdl 或 Firehose 文件，已完成离线打包，可稍后自行用 qdl 刷写。"))
        return 0

    loader = stage_firehose_for_qdl(firehose, bundle_dir, dry_run=dry_run)
    run_cmd(["qdl", "-n", "-s", "ufs", loader, *flash_xmls], cwd=bundle_dir, dry_run=dry_run)
    print_banner("最后确认：即将通过 9008 一次性写入平板（约 15～20 分钟）")
    print(c_red("请确认以下安全红线："))
    print("  1. 平板电量 >= 50%，数据线直连电脑主板原生 USB 口（不要用扩展坞）；")
    print("  2. 原厂备份已妥善留存；")
    print("  3. 写入期间切勿拔线或强制重启。")
    if is_multiboot:
        print(c_yellow("安卓分区缩小后，首次进入安卓前需在 Recovery 执行 Format data，清空安卓个人数据。请提前备份。"))
    if dry_run:
        run_cmd(["qdl", "-s", "ufs", loader, *flash_xmls], cwd=bundle_dir, dry_run=True)
        return 0
    if input("\n确认无误请输入大写的 YES 开始刷写（其他任意键取消，已生成的镜像会保留）: ").strip() != "YES":
        print(c_yellow(f"已取消刷写。所有已打包好的刷机包完好保存在：{bundle_dir}"))
        return 0

    run_cmd(["qdl", "-s", "ufs", loader, *flash_xmls], cwd=bundle_dir, dry_run=False)
    print(c_green("\n刷写完成！平板将自动重启进入新系统。"))
    if is_multiboot:
        print("\n【多系统首次使用提醒】")
        print("  - 开机将直接显示 3K 图形化多系统选单（触控点击或音量键选择，电源键确认）；")
        print("  - 安卓分区缩小后，首次进入安卓前请先在 Recovery 执行 Format data，按新容量重建数据分区。")
        print("  - 进 macOS 后可用本向导菜单 [3] 一键安装 EldenStatus（自带菜单栏免密码切换系统）。")
    return 0


# ---------------------------------------------------------------------------
# Flow 1B: Plan B On-Device 3K Touch Installer 6-Second Launcher (Win/Mac/Linux)
# ---------------------------------------------------------------------------

def flow_tablet_installer(state: WizardState, env_info: dict[str, Any], *, dry_run: bool = False) -> int:
    print_banner("平板机内触控安装器（Windows / Mac / Linux 通用 · 6 秒刷入）")
    print("  优势：无需 Mac/Linux/WSL2，无需手动提取原厂固件！刷入后平板直接进 3K 触控界面：")
    print("        • 自动从本机只读提取原厂固件（14/14）与传感器校准；")
    print("        • 触控自由选择单系统 / 双系统 / 三系统，并用 -16G / +16G 按钮自定义分配比例；")
    print("        • 连上 Wi-Fi 自动装齐 macOS + Mainline Linux + 绿锁多系统启动菜单！")

    slot = ask_choice(
        "第 1 步：确认平板当前激活槽位（绝大多数机器为 A 槽）",
        [("a", "A 槽（默认，boot_a）"), ("b", "B 槽（boot_b，需提供 gpt_main4.bin）")],
        default_idx=1 if state.slot == "a" else 2,
    )
    state.slot = slot

    firehose = ask_firehose(
        "第 2 步：指定 Firehose 引导文件（手动 Fastboot 可跳过）", state, dry_run=dry_run, allow_empty=True,
    )

    has_backup = ask_yes_no("是否已备份原厂 gpt_main0.bin 和 boot_a/b.img？（未备份将先执行只读备份）", default=bool(state.stock_boot))
    if not has_backup:
        if firehose is None:
            print(c_red("需要 Firehose 引导文件才能执行 9008 只读备份。"))
            return 1
        run_9008_readonly_backup(state, firehose, slot=slot, dry_run=dry_run)
        slot = state.slot

    stock_boot = ask_path(
        f"指定原厂 boot_{slot}.img 备份（用于自动继承防回滚号并验签）",
        default=Path(state.stock_boot) if state.stock_boot else None,
        must_exist=not dry_run,
    )
    assert stock_boot is not None
    state.stock_boot = str(stock_boot)

    unlocked_bl = state.unlocked_bl
    needs_oem_resign = False
    android_seed_boot: Path | None = None
    if not dry_run and stock_boot.is_file():
        avb_rep = inspect_stock_boot(stock_boot)
        route = classify_boot_avb_route(avb_rep)
        print(f"  [AVB 路线] {route['summary']}")
        if route["needs_oem_resign"]:
            oem_choice = ask_choice(
                "检测到 .259/.358 联想 OEM 签名，请选择 Bootloader 状态",
                [
                    ("oem_resign", "我是原厂绿锁（自动生成免降级 LUN4 三分区 testkey 替换链并刷入触控安装器）"),
                    ("unlocked", "我已解锁 Bootloader（直接制备带 AVB 页脚的安装器镜像，fastboot boot 或 9008 刷入）"),
                ],
                default_idx=1,
            )
            if oem_choice == "oem_resign":
                unlocked_bl = False
                needs_oem_resign = True
            else:
                unlocked_bl = True
        else:
            unlocked_bl = not ask_yes_no("是否保持原厂绿锁（免解 BL，推荐选 Y）？", default=True)
            if not unlocked_bl and route.get("route") == "unsigned_or_unknown":
                print(c_red("\nERROR: " + format_unsigned_boot_error(avb_rep, slot=slot)))
                return 1

        boot_cls = classify_boot_image_content(stock_boot)
        boot_kind = boot_cls["kind"]
        if boot_kind == "elden_installer" and boot_cls.get("has_embedded_android_seed"):
            print(c_green(f"  [安卓内核] 所选镜像为含随身安卓种子的触控安装器，重刷将自动幂等继承当前 {slot.upper()} 槽原厂安卓内核。"))
        elif boot_kind in ("stock_android", "multiboot_with_android"):
            print(c_green(f"  [安卓内核] 将把已核验的当前 {slot.upper()} 槽安卓内核压缩随身打包进活动槽安装器（不写入备用槽）。"))
        else:
            rescue_boot = find_local_stock_android_boot(Path(state.work_dir), exclude=stock_boot)
            if rescue_boot is not None:
                android_seed_boot = rescue_boot
                print(c_yellow(
                    f"  [自动救援] 所选 boot_{slot}.img（{boot_cls.get('label', boot_kind)}）不含安卓内核，"
                    f"已自动关联本地原厂备份 {rescue_boot} 随身打包进安装器，避免丢失安卓启动能力。"
                ))
            else:
                print(c_yellow(
                    f"  [警告] 所选 boot_{slot}.img（{boot_cls.get('label', boot_kind)}）不含安卓内核且未在本地 backups/ 找到纯原厂备份；"
                    "若需保留安卓双系统，请先改选首次备份的原厂 boot.img 再刷入。"
                ))
    state.unlocked_bl = unlocked_bl
    use_9008 = firehose is not None and bool(env_info["tools"].get("qdl"))
    gpt_main4 = Path(state.gpt_main4) if state.gpt_main4 else None
    if use_9008 or not unlocked_bl or needs_oem_resign:
        gpt_prompt = (
            "指定本机 gpt_main4.bin（.259/.358 免降级替换链必选）"
            if needs_oem_resign
            else "指定本机 gpt_main4.bin（B 槽必选，A 槽可选）"
        )
        gpt_main4 = ask_path(
            gpt_prompt, default=gpt_main4,
            must_exist=not dry_run, allow_empty=(slot == "a" and not needs_oem_resign),
        )
        state.gpt_main4 = str(gpt_main4 or "")
        if not dry_run:
            check_install_backups(slot, gpt_main4)
    state.save()

    installer_img = ensure_on_device_installer_image(state, dry_run=dry_run)
    avb_key = ensure_aosp_testkey(state, dry_run=dry_run)
    prep_dir = Path(state.work_dir) / f"installer-prep-{slot}"
    if needs_oem_resign:
        if gpt_main4 is None or not gpt_main4.is_file():
            print(c_red("ERROR: 免降级替换签名链需要 gpt_main4.bin（请先执行 9008 只读备份）。"))
            return 1
        oem_info = inspect_files_oem_resign_helper(
            stock_boot,
            slot=slot,
            work_dir=Path(state.work_dir),
            firehose_path=str(firehose) if firehose else "",
            stock_vbmeta_raw=state.stock_vbmeta,
        )
        if not oem_info["stock_vbmeta"]:
            vb_path = ask_path(
                f"指定本机 vbmeta_{slot}.img 备份（.259/.358 免降级重签必选）",
                default=Path(state.stock_vbmeta) if state.stock_vbmeta else None,
                must_exist=True,
            )
            assert vb_path is not None
            oem_info = inspect_files_oem_resign_helper(
                stock_boot,
                slot=slot,
                work_dir=Path(state.work_dir),
                firehose_path=str(firehose) if firehose else "",
                stock_vbmeta_raw=str(vb_path),
                testkey_abl_raw=oem_info["testkey_abl"],
            )
        if not oem_info["testkey_abl"] or not oem_info["abl_ok"]:
            if oem_info["abl_msg"]:
                print(c_yellow(f"  [绿锁引导提示] {oem_info['abl_msg']}"))
            abl_path = ask_path(
                "指定旧版绿锁引导 abl.elf / abl.img（来自 .073/.096/.138，约 1 MB）",
                must_exist=True,
            )
            assert abl_path is not None
            oem_info = inspect_files_oem_resign_helper(
                stock_boot,
                slot=slot,
                work_dir=Path(state.work_dir),
                firehose_path=str(firehose) if firehose else "",
                stock_vbmeta_raw=oem_info["stock_vbmeta"],
                testkey_abl_raw=str(abl_path),
            )
        if not oem_info["stock_vbmeta"] or not oem_info["abl_ok"]:
            print(c_red(f"\nERROR: {oem_info['abl_msg'] or '缺少有效的 vbmeta 或旧版绿锁 abl.elf'}"))
            return 1
        state.stock_vbmeta = oem_info["stock_vbmeta"]
        state.save()
        assert avb_key is not None
        manifest = stage_oem_resign_installer_bundle(
            stock_boot=stock_boot,
            stock_vbmeta=Path(oem_info["stock_vbmeta"]),
            testkey_abl=Path(oem_info["testkey_abl"]),
            avb_key=avb_key,
            installer_img=installer_img,
            gpt4=gpt_main4,
            out_dir=prep_dir,
            slot=slot,
            log_fn=lambda msg: print(c_yellow(f"  {msg}")),
        )
        xml_name = manifest["qdl_xml"]["flash_xml"]
        print(c_green(f"  PASS 免降级三分区绿锁替换链生成并通过核验（含一键回滚清单 restore_stock_lun4.xml）：{prep_dir}"))
    else:
        prep_cmd = build_installer_prep_cmd(
            installer_img=installer_img,
            out_dir=prep_dir,
            stock_boot=stock_boot,
            avb_key=avb_key,
            unlocked_bl=unlocked_bl,
            flash_via_9008=use_9008,
            slot=slot,
            gpt4=gpt_main4,
            seed_inactive_boot=False,
            android_seed_boot=android_seed_boot,
        )
        run_cmd(prep_cmd, dry_run=dry_run)

        if unlocked_bl and not use_9008:
            print(c_green("\nPASS 已就绪！已解锁 BL 可在 Fastboot 模式下零写入直接启动："))
            print(c_bold(f"  fastboot boot {shlex.quote(str(prep_dir / 'elden-installer-unlocked.img'))}"))
            return 0

        xml_name = f"flash_installer_boot_{slot}.xml"
        run_cmd(verify_installer_xml_cmd(prep_dir / xml_name, gpt_main4), dry_run=dry_run)

    if firehose is None or not env_info["tools"].get("qdl"):
        print(c_yellow(f"未检测到 qdl 或 Firehose，已将签好名的安装器与 XML 备妥在：{prep_dir}"))
        return 0

    loader = stage_firehose_for_qdl(firehose, prep_dir, dry_run=dry_run)
    run_cmd(["qdl", "-n", "-s", "ufs", loader, xml_name], cwd=prep_dir, dry_run=dry_run)
    if needs_oem_resign:
        print_banner(f"最后确认：刷入 .259/.358 免降级三分区绿锁替换链与触控安装器（仅写 LUN4 {slot.upper()} 槽，绝不触碰数据与 sda1..sda15）")
    else:
        print_banner("最后确认：6 秒刷入机内触控安装器（仅写 boot，绝不触碰数据与 sda1..sda15）")
    if dry_run:
        run_cmd(["qdl", "-s", "ufs", loader, xml_name], cwd=prep_dir, dry_run=True)
        return 0
    if input("\n确认电量 >= 50% 并已进入 9008 模式，输入大写 YES 开始刷入: ").strip() != "YES":
        print(c_yellow(f"已取消刷写。安装器文件完好保存在：{prep_dir}"))
        return 0

    run_cmd(["qdl", "-s", "ufs", loader, xml_name], cwd=prep_dir, dry_run=False)
    print(c_green("\nPASS 刷入完成！平板重启约 16 秒后将直接进入 3K 触控安装界面。"))
    print("  在平板屏幕上：选系统组合 → 点 -16G/+16G 调比例 → 连 Wi-Fi → 按住 2 秒开始即可！")
    return 0


# ---------------------------------------------------------------------------
# Flow 2: One-Click Lossless macOS OTA Update (Zero 9008!)
# ---------------------------------------------------------------------------

def flow_one_click_update(state: WizardState, env_info: dict[str, Any], *, dry_run: bool = False) -> int:
    print_banner("一键无损更新 macOS（免 9008 · 免丢数据 · 失败自动回滚）")
    if not env_info["supported_host"]:
        print(c_red("当前操作系统不支持本地增量组装：" + env_info["install_hint"]))
        return 1

    fw_dir = ask_path(
        "确认本机 10 个专有固件目录",
        default=Path(state.fw_dir) if state.fw_dir else None,
        must_exist=not dry_run,
        expect_dir=True,
    )
    disk_img = ask_path(
        "确认上次组装缓存的 disk.img（用于 1 分钟增量重拼 BOOT.BIN，无需重新下载 20GB 苹果系统）",
        default=Path(state.disk_img) if state.disk_img else None,
        must_exist=not dry_run,
    )
    root_inv = ask_path(
        "确认对应的 root-inventory.json",
        default=Path(state.root_inventory) if state.root_inventory else None,
        must_exist=not dry_run,
    )
    assert fw_dir is not None and disk_img is not None and root_inv is not None
    state.fw_dir = str(fw_dir)
    state.disk_img = str(disk_img)
    state.root_inventory = str(root_inv)
    state.save()

    boot_bin = updates.assemble_update(
        state, host_os=env_info["os"], fw_dir=fw_dir, disk_img=disk_img,
        root_inventory=root_inv, run=run_cmd, dry_run=dry_run,
    )
    channel = ask_choice(
        "选择推送到平板的方式",
        [
            ("ssh", "Wi-Fi / 局域网 SSH 机内原子更新（推荐，免插线）"),
            ("dbg3", "SSH 传输，USB 调试串口（DBG3）执行更新"),
            ("local_only", "仅本地生成并校验 BOOT.BIN，暂不推送"),
        ],
        default_idx=1,
    )
    if channel == "local_only":
        print(c_green(f"预演输出路径：{boot_bin}" if dry_run else f"PASS 已生成并通过体检：{boot_bin}"))
        return 0

    state.tablet_ssh_host = ask_text("输入平板 SSH 地址（用户名@IP或主机名）", default=state.tablet_ssh_host)
    state.save()
    reboot = ask_yes_no("更新写入校验完成后是否立即重启平板生效？", default=True)
    updates.push_update(
        state, boot_bin, channel=channel, host=state.tablet_ssh_host, reboot=reboot,
        run=run_cmd, dry_run=dry_run,
    )
    print(c_green("OTA 更新预演完成。" if dry_run else "PASS 无损 OTA 更新完成，旧版已保留为 BOOT.PREV.BIN。"))
    return 0


# ---------------------------------------------------------------------------
# Flow 3: One-Click Companion Toolkit Sync (EldenStatus + BootSwitch + ...)
# ---------------------------------------------------------------------------

def flow_toolkit_sync(state: WizardState, env_info: dict[str, Any], *, dry_run: bool = False) -> int:
    print_banner("一键安装 / 更新平板配套工具（含 EldenStatus 免密多系统切换）")
    host = ask_text("输入平板 SSH 地址（用户名@IP或主机名）", default=state.tablet_ssh_host)
    state.tablet_ssh_host = host
    state.save()

    has_toolkit = (REPO_ROOT / "README-TOOLKIT.md").is_file()
    if has_toolkit and ask_yes_no("是否传输工具包并在平板上选择组件？选否只同步状态中心。", default=True):
        toolkit.open_toolkit_menu(host, run=run_cmd, dry_run=dry_run)
        return 0

    builder = REPO_ROOT / "tools/EldenStatus/build_elden_status.sh"
    if env_info["os"] == "Darwin" and builder.is_file() and ask_yes_no("是否先在本机 Mac 编译最新版 EldenStatus？"):
        run_cmd(["bash", str(builder)], dry_run=dry_run)

    toolkit.sync_status(host, run=run_cmd, dry_run=dry_run)
    print(c_green("状态中心同步预演完成。" if dry_run else "已同步 EldenStatus.app 到平板 /Applications/。"))
    if not has_toolkit:
        print("如需选装其他组件，请从解压后的 Toolkit 运行向导。")
    return 0


# ---------------------------------------------------------------------------
# Flow 4: One-Minute Lossless Restore to Stock Android
# ---------------------------------------------------------------------------

def flow_restore_android(state: WizardState, *, dry_run: bool = False) -> int:
    print_banner("1 分钟无损恢复原厂单系统安卓")
    stock_boot = ask_path(
        "指定原厂 boot_a/b.img 备份",
        default=Path(state.stock_boot) if state.stock_boot else None,
        must_exist=not dry_run,
    )
    assert stock_boot is not None
    restore_gpt = ask_yes_no("是否同时恢复原厂分区表以回收全部存储空间给安卓？", default=True)
    gpt_main0 = None
    gpt_backup0 = None
    if restore_gpt:
        gpt_main0 = ask_path(
            "指定原厂 gpt_main0.bin 备份",
            default=Path(state.gpt_main0) if state.gpt_main0 else None,
            must_exist=not dry_run,
        )
        gpt_backup0 = ask_path(
            "可选：指定原厂 gpt_backup0.bin 备份（回车跳过）",
            default=Path(state.gpt_backup0) if state.gpt_backup0 and Path(state.gpt_backup0).is_file() else None,
            allow_empty=True,
            must_exist=not dry_run,
        )
    firehose = ask_firehose("指定 Firehose 引导文件", state, dry_run=dry_run)

    allow_oem = False
    if not dry_run and stock_boot.is_file():
        route = classify_boot_avb_route(inspect_stock_boot(stock_boot))
        allow_oem = bool(route["needs_oem_resign"])

    gpt4 = Path(state.gpt_main4) if state.gpt_main4 else None
    cmd_dry = build_restore_cmd(
        stock_boot=stock_boot,
        gpt_main0=gpt_main0,
        gpt_backup0=gpt_backup0,
        slot=state.slot,
        gpt4=gpt4,
        firehose=firehose,
        allow_stock_oem=allow_oem,
        dry_run=True,
    )
    run_cmd(cmd_dry, dry_run=dry_run)
    if dry_run:
        return 0
    if input("\n干跑校验通过！请让平板进入 9008 后输入 YES 开始恢复原厂安卓: ").strip() != "YES":
        print(c_yellow("已取消恢复，未对平板进行任何写入。"))
        return 0

    cmd_real = build_restore_cmd(
        stock_boot=stock_boot,
        gpt_main0=gpt_main0,
        gpt_backup0=gpt_backup0,
        slot=state.slot,
        gpt4=gpt4,
        firehose=firehose,
        allow_stock_oem=allow_oem,
        dry_run=False,
    )
    run_cmd(cmd_real, dry_run=False)
    print(c_green("PASS 原厂安卓引导与分区表已逐字节回读验证恢复成功！"))
    return 0


def flow_reset_boot_guard(state: WizardState, *, dry_run: bool = False) -> int:
    print_banner("一键重置 macOS 启动保护（修复 'macOS' returned: Not Found）")
    print("  说明：仅清零 8 MiB macos_nvram 启动保护计数分区，绝不触碰系统盘、安卓数据或个人文件。")
    firehose = ask_firehose("指定 Firehose 引导文件", state, dry_run=dry_run)
    cmd_base = [
        sys.executable,
        str(SCRIPTS_DIR / "elden_restore.py"),
        "--reset-boot-guard",
        "--workdir", str(state.work_dir),
        "--firehose", str(firehose),
    ]
    if dry_run:
        run_cmd([*cmd_base, "--dry-run"], dry_run=True)
        return 0
    if input("\n请让平板进入 9008 后输入 YES 开始无损重置启动保护（完成后自动重启）: ").strip() != "YES":
        print(c_yellow("已取消操作，未对平板进行任何写入。"))
        return 0
    run_cmd(cmd_base, dry_run=False)
    print(c_green("PASS macOS 启动保护已重置并通过 SHA-256 回读校验，平板正在自动重启！"))
    return 0


def flow_repair_shared_data(state: WizardState, *, dry_run: bool = False) -> int:
    print_banner("一键无损修复旧版 0700 共享盘（解决切安卓 remoteproc-spss CrashDump）")
    print("  说明：仅修改 LUN0 GPT 中 shared_data 分区的 16 字节类型 GUID（0700 → Linux FS），")
    print("        只写 44 KiB 分区表（BackupGPT + PrimaryGPT），绝不触碰 sda1..sda15、boot 与双系统数据。")
    firehose = ask_firehose("指定 Firehose 引导文件", state, dry_run=dry_run)
    cmd_base = [
        sys.executable,
        str(SCRIPTS_DIR / "elden_restore.py"),
        "--repair-shared-data",
        "--workdir", str(state.work_dir),
        "--firehose", str(firehose),
    ]
    if dry_run:
        run_cmd([*cmd_base, "--dry-run"], dry_run=True)
        return 0
    if input("\n请让平板进入 9008 后输入 YES 开始无损修复旧版共享盘（完成后自动重启）: ").strip() != "YES":
        print(c_yellow("已取消操作，未对平板进行任何写入。"))
        return 0
    run_cmd(cmd_base, dry_run=False)
    print(c_green("PASS 旧版 0700 共享盘类型已修正并通过 44 KiB SHA-256 回读校验，平板正在自动重启！"))
    return 0


def flow_upgrade_stage0(
    state: WizardState,
    *,
    dry_run: bool = False,
    prebuilt_boot: Path | None = None,
    release_tag: str | None = None,
    force: bool = False,
) -> int:
    print_banner("一键无损升级双系统引导（修复进不去安卓 Recovery）")
    print("  说明：自动从平板当前活动槽 boot 中备份并无损剥离原安卓内核，整套换入最新版双系统引导，")
    print("        仅刷写单个 96 MiB 活动槽 boot 分区并逐字节回读校验，绝不触碰分区表与双系统数据。")
    firehose = ask_firehose("指定 Firehose 引导文件", state, dry_run=dry_run)
    cmd_base = [
        sys.executable,
        str(SCRIPTS_DIR / "elden_restore.py"),
        "--upgrade-stage0",
        "--workdir", str(state.work_dir),
        "--firehose", str(firehose),
    ]
    if prebuilt_boot is not None:
        cmd_base.extend(["--prebuilt-boot", str(prebuilt_boot.expanduser().resolve())])
    if release_tag:
        cmd_base.extend(["--release-tag", release_tag])
    if force:
        cmd_base.append("--force")
    if dry_run:
        run_cmd([*cmd_base, "--dry-run"], dry_run=True)
        return 0
    if input("\n请让平板进入 9008 后输入 YES 开始无损升级双系统引导（完成后自动重启）: ").strip() != "YES":
        print(c_yellow("已取消操作，未对平板进行任何写入。"))
        return 0
    run_cmd(cmd_base, dry_run=False)
    print(c_green("PASS 双系统引导已完成无损升级并通过 96 MiB SHA-256 回读校验，平板正在自动重启！"))
    return 0


# ---------------------------------------------------------------------------
# Flow 5: Read-Only Doctor & Troubleshooting Toolbox
# ---------------------------------------------------------------------------

def flow_doctor(state: WizardState, env_info: dict[str, Any], *, dry_run: bool = False) -> int:
    print_banner("只读体检与排错工具箱")
    print(f"  宿主机系统 : {env_info['os']} ({env_info['arch']})" + (" [WSL2]" if env_info["is_wsl"] else ""))
    print(f"  Python     : {env_info['python_version']}")
    for name, path in sorted(env_info["tools"].items()):
        status = c_green(f"OK ({path})") if path else c_yellow("缺失")
        print(f"  工具 {name:<18}: {status}")
    if env_info["missing_assemble"] or env_info["missing_pack"]:
        print(c_yellow(f"\n  建议安装缺失工具：{env_info['install_hint']}"))

    sub = ask_choice(
        "选择要执行的只读体检项目",
        [
            ("backup", "检查原厂备份（gpt_main0.bin / boot_a.img）与固件目录"),
            ("blackbox", "通过 SSH 一键拉取平板黑匣子排错日志到桌面"),
            ("back", "返回主菜单"),
        ],
        default_idx=1,
    )
    if sub == "back":
        return 0
    if sub == "backup":
        gpt_p = ask_path("拖入 gpt_main0.bin（回车跳过）", default=Path(state.gpt_main0) if state.gpt_main0 else None, allow_empty=True, must_exist=not dry_run)
        if gpt_p and not dry_run:
            run_cmd([sys.executable, str(SCRIPTS_DIR / "elden_gpt_carve.py"), "--gpt-main", str(gpt_p), "--inspect-only"])
        boot_p = ask_path("拖入原厂 boot_a/b.img（回车跳过）", default=Path(state.stock_boot) if state.stock_boot else None, allow_empty=True, must_exist=not dry_run)
        if boot_p and not dry_run:
            rep = inspect_stock_boot(boot_p)
            print("  " + classify_boot_avb_route(rep)["summary"])
        fw_p = ask_path("拖入本地 10 固件目录（回车跳过）", default=Path(state.fw_dir) if state.fw_dir else None, allow_empty=True, must_exist=not dry_run, expect_dir=True)
        if fw_p and not dry_run:
            run_cmd([sys.executable, str(SCRIPTS_DIR / "check_firmware_pins.py"), "--fw-root", str(fw_p), "--require-video", "--require-audio"])
        return 0
    if sub == "blackbox":
        host = ask_text("输入平板 SSH 地址", default=state.tablet_ssh_host)
        state.tablet_ssh_host = host
        state.save()
        out_dir = Path.home() / "Desktop" / f"elden-blackbox-{time.strftime('%Y%m%d-%H%M%S')}"
        run_cmd(["scp", "-q", str(SCRIPTS_DIR / "collect_blackbox_logs.sh"), f"{host}:/tmp/collect_blackbox_logs.sh"], dry_run=dry_run)
        run_cmd(["ssh", "-t", host, "sudo bash /tmp/collect_blackbox_logs.sh /tmp/elden-blackbox.tar.gz"], dry_run=dry_run)
        if not dry_run:
            out_dir.mkdir(parents=True, exist_ok=True)
        run_cmd(["scp", "-q", f"{host}:/tmp/elden-blackbox.tar.gz", str(out_dir / "elden-blackbox.tar.gz")], dry_run=dry_run)
        print(c_green(f"PASS 黑匣子日志已保存到：{out_dir / 'elden-blackbox.tar.gz'}"))
        return 0
    return 0


# ---------------------------------------------------------------------------
# Flow 6: Network Mirror / Proxy Switcher & Speed Probe
# ---------------------------------------------------------------------------

def flow_mirror_settings(state: WizardState, *, dry_run: bool = False) -> int:
    print_banner("网络与镜像源设置（解决国内 GitHub 连接慢 / 超时）")
    print(f"  当前镜像源 : {c_bold(mirror_status_label(state))}")
    print("  安全说明   : 无论选哪个加速站，预编译包都会强制核对 PREBUILT-SHA256SUMS + 合规扫描，")
    print("               上游源码强制锁定精确 Commit SHA，AOSP 密钥强制核验公钥 SHA-1，镜像站无法篡改。")

    action = ask_choice(
        "请选择配置方式",
        [
            ("probe", "一键测速所有可用源，并自动切换最快镜像（推荐）"),
            ("ghproxy_org", "切换至国内加速源 1（gh-proxy.org）"),
            ("wget_la", "切换至国内加速源 2（wget.la）"),
            ("hk_ghproxy", "切换至国内加速源 3（hk.gh-proxy.org）"),
            ("direct", "切换至直连 GitHub 官方"),
            ("proxy", "配置本地 HTTP / SOCKS5 代理（如 Clash/v2ray 127.0.0.1:7890）"),
            ("custom", "配置自定义 GitHub 加速前缀（如自建 Cloudflare Worker）"),
            ("offline", "配置纯离线模式（直接指定本地预编译包与上游仓库目录）"),
            ("back", "返回主菜单"),
        ],
        default_idx=1,
    )
    if action == "back":
        return 0
    if action == "probe":
        if dry_run:
            print(c_cyan("  [DRY-RUN] 将并发测速 direct / ghproxy_org / wget_la / hk_ghproxy"))
            return 0
        print("\n  正在并发测速并校验 PREBUILT-SHA256SUMS 完整性（单源超时 6 秒）...")
        res = probe_mirrors(custom_prefix=state.custom_mirror_prefix, proxy_url=state.proxy_url)
        fastest: str | None = None
        for r in res:
            if r["ok"]:
                if fastest is None:
                    fastest = r["mode"]
                print(c_green(f"  [可用] {r['mode']:<12}  {r['latency_ms']:>4d} ms  ({MIRROR_PRESETS[r['mode']]['label']})"))
            else:
                print(c_yellow(f"  [失败] {r['mode']:<12}  {r['latency_ms']:>4d} ms  ({r['error']})"))
        if fastest is None:
            print(c_red("\n  当前测速均未连通，建议改用 [6] 配置本地代理或纯离线模式。"))
            return 1
        if ask_yes_no(f"\n是否立即切换为当前最快的「{fastest}」？", default=True):
            state.mirror_mode = fastest
            state.save()
            print(c_green(f"  PASS 已切换镜像源：{mirror_status_label(state)}"))
        return 0

    if action in ("direct", "ghproxy_org", "wget_la", "hk_ghproxy"):
        state.mirror_mode = action
        state.save()
        print(c_green(f"  PASS 已切换镜像源：{mirror_status_label(state)}"))
        return 0
    if action == "proxy":
        px = ask_text("输入本地代理地址", default=state.proxy_url or "http://127.0.0.1:7890")
        state.mirror_mode = "proxy"
        state.proxy_url = px
        state.save()
        print(c_green(f"  PASS 已启用本地代理：{px}（自动对下载、git 和苹果镜像生效）"))
        return 0
    if action == "custom":
        pref = ask_text("输入自定义 GitHub 加速前缀（如 https://gh.mydomain.com/）", default=state.custom_mirror_prefix)
        state.mirror_mode = "custom"
        state.custom_mirror_prefix = normalize_mirror_prefix(pref)
        state.save()
        print(c_green(f"  PASS 已启用自定义镜像前缀：{state.custom_mirror_prefix}"))
        return 0
    if action == "offline":
        pb = ask_path("拖入本地已下载的预编译包目录（含 PREBUILT-SHA256SUMS）", default=Path(state.prebuilt_dir) if state.prebuilt_dir else None, expect_dir=True, must_exist=not dry_run)
        up = ask_path("可选：拖入本地已克隆的 onepluspad-2pro-macos 目录（回车跳过）", default=Path(state.upstream_dir) if state.upstream_dir else None, expect_dir=True, allow_empty=True, must_exist=not dry_run)
        state.mirror_mode = "offline"
        if pb:
            state.prebuilt_dir = str(pb)
        if up:
            state.upstream_dir = str(up)
        state.save()
        print(c_green("  PASS 已切换为纯离线模式。"))
        return 0
    return 0


# ---------------------------------------------------------------------------
# Entrypoint
# ---------------------------------------------------------------------------

def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(
        description="联想拯救者 Y700 四代（TB322FC / elden）一键安装、更新与多系统向导"
    )
    ap.add_argument(
        "action",
        nargs="?",
        choices=("menu", "install", "tablet-installer", "update", "toolkit", "restore", "reset-boot-guard", "repair-shared-data", "upgrade-stage0", "doctor", "mirror", "monitor", "mcp"),
        default="menu",
        help="默认 menu 打开交互菜单，monitor 输出只读 JSON，mcp 启动只读 stdio 服务",
    )
    ap.add_argument("--work-dir", type=Path, default=Path(os.environ.get("ELDEN_WIZARD_WORK", str(DEFAULT_WORK_ROOT))), help="向导工作与缓存目录")
    ap.add_argument("--dry-run", action="store_true", help="仅预演命令，不下载、不写盘、不刷机")
    ap.add_argument("--prebuilt-boot", type=Path, default=None, help="配合 upgrade-stage0 指定本地 elden-prebuilt-boot.tar.zst 或目录")
    ap.add_argument("--release-tag", default=None, help="配合 upgrade-stage0 显式指定发行版本 Tag（默认严格只用最新正式版）")
    ap.add_argument("--force", action="store_true", help="配合 upgrade-stage0 强制重刷双系统引导")
    ap.add_argument("--check-env", action="store_true", help="输出本机环境体检 JSON 并退出")
    ap.add_argument("--probe-mirrors", action="store_true", help="并发测速所有 GitHub 镜像源并输出 JSON")
    ap.add_argument("--mirror", choices=tuple(MIRROR_PRESETS), default=None, help="直接切换并保存镜像源模式")
    ap.add_argument("--custom-mirror", default=None, help="自定义 GitHub 加速前缀（配合 --mirror custom）")
    ap.add_argument("--proxy", default=None, help="本地 HTTP/SOCKS5 代理地址（配合 --mirror proxy）")
    ap.add_argument("--watch", action="store_true", help="配合 monitor 持续输出 JSON Lines")
    args = ap.parse_args(argv)
    if args.watch and args.action != "monitor":
        ap.error("--watch 仅适用于 monitor")
    if args.action in ("monitor", "mcp"):
        from elden_wizard import monitor

        work = args.work_dir.expanduser().resolve()
        if args.action == "mcp":
            return monitor.serve(work)
        return monitor.run(work, watch=args.watch)

    env_info = detect_host_environment()
    if args.check_env:
        print(json.dumps(env_info, indent=2, ensure_ascii=False))
        return 0

    state = WizardState.load(args.work_dir.expanduser().resolve())
    if args.mirror is not None:
        state.mirror_mode = args.mirror
        if args.custom_mirror is not None:
            state.custom_mirror_prefix = normalize_mirror_prefix(args.custom_mirror)
        if args.proxy is not None:
            state.proxy_url = args.proxy.strip()
        state.save()
    if args.probe_mirrors:
        res = probe_mirrors(custom_prefix=state.custom_mirror_prefix, proxy_url=state.proxy_url)
        print(json.dumps(res, indent=2, ensure_ascii=False))
        return 0 if any(r["ok"] for r in res) else 1

    if args.action == "install":
        return flow_first_install(state, env_info, dry_run=args.dry_run)
    if args.action == "tablet-installer":
        return flow_tablet_installer(state, env_info, dry_run=args.dry_run)
    if args.action == "update":
        return flow_one_click_update(state, env_info, dry_run=args.dry_run)
    if args.action == "toolkit":
        return flow_toolkit_sync(state, env_info, dry_run=args.dry_run)
    if args.action == "restore":
        return flow_restore_android(state, dry_run=args.dry_run)
    if args.action == "reset-boot-guard":
        return flow_reset_boot_guard(state, dry_run=args.dry_run)
    if args.action == "repair-shared-data":
        return flow_repair_shared_data(state, dry_run=args.dry_run)
    if args.action == "upgrade-stage0":
        return flow_upgrade_stage0(
            state,
            dry_run=args.dry_run,
            prebuilt_boot=args.prebuilt_boot,
            release_tag=args.release_tag,
            force=args.force,
        )
    if args.action == "doctor":
        return flow_doctor(state, env_info, dry_run=args.dry_run)
    if args.action == "mirror":
        return flow_mirror_settings(state, dry_run=args.dry_run)

    while True:
        print_banner("联想拯救者 Y700 四代 · 原生 macOS & 多系统一键向导")
        print(f"  宿主机: {env_info['os']} ({env_info['arch']})  |  镜像源: {mirror_status_label(state)}")
        print(f"  工作缓存: {state.work_dir}")
        if state.completed_steps:
            print(c_green(f"  断点记忆: 已完成 {', '.join(state.completed_steps[-3:])}"))
        choice = ask_choice(
            "请选择你要执行的操作",
            [
                ("install", "电脑端一键首次安装（单系统 macOS / 双系统 / 含 Linux 三系统自定义比例）"),
                ("tablet-installer", "平板机内触控安装器（Windows/Mac/Linux 通用 · 6 秒刷入 · 免提固件 · 自定义比例三系统）"),
                ("update", "一键无损更新 macOS（免 9008 · 1 分钟增量重拼 · 机内自动回滚）"),
                ("toolkit", "安装 / 更新平板配套小工具（EldenStatus 一键切系统、软键盘等）"),
                ("restore", "1 分钟无损恢复原厂单系统安卓"),
                ("reset-boot-guard", "一键重置 macOS 启动保护（修复开机菜单 'macOS' returned: Not Found）"),
                ("repair-shared-data", "修复旧版 0700 共享盘（解决切安卓 CrashDump，无损保留双系统）"),
                ("upgrade-stage0", "无损升级双系统引导（修复进不去安卓 Recovery，不丢数据）"),
                ("doctor", "只读体检与排错工具箱（备份/固件体检、拉黑匣子日志）"),
                ("mirror", "网络与镜像源设置（国内 GitHub 加速 / 本地代理 / 一键测速 / 离线模式）"),
                ("quit", "退出向导"),
            ],
            default_idx=1,
        )
        try:
            if choice == "quit":
                print("已退出向导。")
                return 0
            if choice == "install":
                flow_first_install(state, env_info, dry_run=args.dry_run)
            elif choice == "tablet-installer":
                flow_tablet_installer(state, env_info, dry_run=args.dry_run)
            elif choice == "update":
                flow_one_click_update(state, env_info, dry_run=args.dry_run)
            elif choice == "toolkit":
                flow_toolkit_sync(state, env_info, dry_run=args.dry_run)
            elif choice == "restore":
                flow_restore_android(state, dry_run=args.dry_run)
            elif choice == "reset-boot-guard":
                flow_reset_boot_guard(state, dry_run=args.dry_run)
            elif choice == "repair-shared-data":
                flow_repair_shared_data(state, dry_run=args.dry_run)
            elif choice == "upgrade-stage0":
                flow_upgrade_stage0(
                    state,
                    dry_run=args.dry_run,
                    prebuilt_boot=args.prebuilt_boot,
                    release_tag=args.release_tag,
                    force=args.force,
                )
            elif choice == "doctor":
                flow_doctor(state, env_info, dry_run=args.dry_run)
            elif choice == "mirror":
                flow_mirror_settings(state, dry_run=args.dry_run)
        except KeyboardInterrupt:
            print(c_yellow("\n已中断当前步骤，进度已自动保存，可随时重开继续。"))
        except Exception as exc:
            print(c_red(f"\n执行失败：{exc}"))
            print(c_yellow("已保留中间缓存，排错后可直接重新进入继续。"))


if __name__ == "__main__":
    raise SystemExit(main())
