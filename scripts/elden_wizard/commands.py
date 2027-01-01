# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Assembly, staging, verification and restore commands for both desktop interfaces."""
from __future__ import annotations

import json
import os
from pathlib import Path
import platform
import shutil
import sys
import xml.etree.ElementTree as ET

from .state import DEFAULT_CONFIG, DEFAULT_PROFILE, SCRIPTS_DIR


def build_assemble_cmd(
    *,
    host_os: str,
    prebuilt_dir: Path,
    upstream_dir: Path,
    fw_dir: Path,
    work_dir: Path,
    profile: str = DEFAULT_PROFILE,
    disk_size_mib: int | None = None,
    existing_disk: Path | None = None,
    existing_root_inventory: Path | None = None,
    existing_apple_trustcache: Path | None = None,
    existing_desktop_collection: Path | None = None,
    sensors_pack: Path | None = None,
    user: str | None = None,
    password: str | None = None,
    language: str = "zh-Hans",
    locale: str = "zh_CN",
    gpu_ws_reserve_mib: int | None = None,
    bundle_runtime: bool = True,
    runtime_mirror: str | None = None,
    use_sudo: bool = False,
    dry_run: bool = False,
) -> list[str]:
    """Construct exact CLI arguments for elden-assemble-macos.py or elden-assemble-linux.py."""
    script = SCRIPTS_DIR / ("elden-assemble-macos.py" if host_os == "Darwin" else "elden-assemble-linux.py")
    cmd: list[str] = []
    if use_sudo and host_os == "Darwin" and os.geteuid() != 0:
        cmd.append("sudo")
    cmd.extend([
        sys.executable,
        str(script),
        "--prebuilt", str(prebuilt_dir),
        "--upstream", str(upstream_dir),
        "--fw-dir", str(fw_dir),
        "--work", str(work_dir),
        "--profile", profile,
    ])
    if existing_disk is not None and existing_root_inventory is not None:
        cmd.extend([
            "--existing-disk", str(existing_disk),
            "--existing-root-inventory", str(existing_root_inventory),
        ])
        if existing_apple_trustcache is not None and existing_apple_trustcache.is_file():
            cmd.extend(["--existing-apple-trustcache", str(existing_apple_trustcache)])
        if existing_desktop_collection is not None and existing_desktop_collection.is_file():
            cmd.extend(["--existing-desktop-collection", str(existing_desktop_collection)])
    elif disk_size_mib is not None:
        cmd.extend(["--disk-size-mib", str(disk_size_mib)])
    if sensors_pack is not None:
        cmd.extend(["--sensors-pack", str(sensors_pack)])
    if user:
        cmd.extend(["--user", user])
    if password:
        cmd.extend(["--password", password])
    if existing_disk is None:
        cmd.extend(["--language", language, "--locale", locale])
        if host_os == "Darwin" and bundle_runtime:
            cmd.append("--bundle-runtime")
            if runtime_mirror:
                cmd.extend(["--runtime-mirror", runtime_mirror])
    if gpu_ws_reserve_mib is not None:
        cmd.extend(["--gpu-ws-reserve-mib", str(gpu_ws_reserve_mib)])
    if dry_run:
        cmd.append("--dry-run")
    return cmd


def build_stage2b_cmd(
    *,
    work_dir: Path,
    boot_bin: Path,
    unixnu_efi: Path,
    profile: str = DEFAULT_PROFILE,
    disk_img: Path | None = None,
    partition_sectors: int | None = None,
    raw_esp_boot: Path | None = None,
    stock_boot: Path | None = None,
    avb_key: Path | None = None,
    unlocked_bl: bool = False,
    sensors_pack: Path | None = None,
) -> list[str]:
    """Construct exact CLI arguments for scripts/prepare_stage2b.py."""
    cmd = [
        sys.executable,
        str(SCRIPTS_DIR / "prepare_stage2b.py"),
        "--work-dir", str(work_dir),
        "--profile", profile,
        "--boot-bin", str(boot_bin),
        "--unixnu-efi", str(unixnu_efi),
        "--allow-unlisted-lenovo-mbn",
    ]
    if disk_img is not None:
        cmd.extend(["--disk-img", str(disk_img)])
    if partition_sectors is not None:
        cmd.extend(["--partition-sectors", str(partition_sectors)])
    if raw_esp_boot is not None:
        cmd.extend(["--raw-esp-boot", str(raw_esp_boot)])
    if stock_boot is not None:
        cmd.extend(["--stock-boot", str(stock_boot)])
    if unlocked_bl:
        cmd.append("--unlocked-bl")
    elif avb_key is not None:
        cmd.extend(["--avb-key", str(avb_key), "--match-reference-rollback"])
    if sensors_pack is not None:
        cmd.extend(["--sensors-pack", str(sensors_pack)])
    return cmd


def macos_disk_geometry(plan_dir: Path, sku_gb: int, *, dry_run: bool) -> tuple[int, int | None]:
    if dry_run:
        return (946609 if sku_gb >= 900 else 458472 if sku_gb == 512 else 214415), None
    layout = json.loads((plan_dir / "layout_summary.json").read_text(encoding="utf-8"))
    part = layout.get("by_name", layout)["macos"]
    disk_mib = part["macos_disk_size_mib"] if "by_name" in layout else part["disk_size_mib"]
    return int(disk_mib), int(part["num_sectors"])


def stage_single_os_bundle(plan_dir: Path, bundle_dir: Path, *, dry_run: bool, run, gpt4: Path | None = None) -> list[str]:
    xmls = ["flash_gpt0_macos.xml", "flash_stage2b_full.xml"]
    if not dry_run:
        for name in ("gpt0_macos_primary.bin", "gpt0_macos_backup.bin", "layout_summary.json", *xmls):
            shutil.copy2(plan_dir / name, bundle_dir / name)
        for name in xmls:
            for entry in ET.parse(bundle_dir / name).findall("program"):
                payload = bundle_dir / entry.attrib["filename"]
                if not payload.is_file() or not payload.stat().st_size:
                    raise FileNotFoundError(f"刷机清单缺少文件 {payload.name}")
    for name in xmls:
        run([*verify_installer_xml_cmd(bundle_dir / name, gpt4), "--custom-gpt"], dry_run=dry_run)
    return xmls


def copy_multiboot_store(sparse_dir: Path, bundle_dir: Path) -> None:
    """Replace a previous run's store before stage audits the bundle."""
    bundle_dir.mkdir(parents=True, exist_ok=True)
    for name in ("disk.sparse", "disk-header.sparse"):
        shutil.copy2(sparse_dir / name, bundle_dir / name)


def build_multiboot_stage_cmd(
    *,
    preset: str,
    gpt_main0: Path,
    prebuilt_boot_archive: Path,
    out_dir: Path,
    android_boot: Path | None = None,
    avb_key: Path | None = None,
    unlocked_bl: bool = False,
    boot_bin: Path | None = None,
    identity_bin: Path | None = None,
    sensors_pack: Path | None = None,
    touch_fw: Path | None = None,
    android_gib: int | None = None,
    linux_gib: int | None = None,
    shared_gib: int = 0,
    slot: str = "a",
    gpt4: Path | None = None,
    lang: str = "zh",
    allow_experimental: bool = False,
    allow_research: bool = False,
    build_esp_fat: bool = True,
) -> list[str]:
    """Construct exact CLI arguments for scripts/elden_multiboot.py stage."""
    cmd = [
        sys.executable,
        str(SCRIPTS_DIR / "elden_multiboot.py"),
        "stage",
        "--preset", preset,
        "--gpt-main", str(gpt_main0),
        "--prebuilt-boot", str(prebuilt_boot_archive),
        "--out-dir", str(out_dir),
        "--slot", slot,
        "--lang", lang,
        "--theme", "picker",
    ]
    if android_boot is not None:
        cmd.extend(["--android-boot", str(android_boot)])
    if unlocked_bl:
        cmd.append("--unsigned-avb")
    elif avb_key is not None:
        cmd.extend(["--avb-key", str(avb_key)])
    if boot_bin is not None:
        cmd.extend(["--boot-bin", str(boot_bin)])
    if identity_bin is not None:
        cmd.extend(["--identity-bin", str(identity_bin)])
    if sensors_pack is not None:
        cmd.extend(["--sensors-pack", str(sensors_pack)])
    if touch_fw is not None:
        cmd.extend(["--touch-fw", str(touch_fw)])
    if android_gib is not None:
        cmd.extend(["--android-gib", str(android_gib)])
    if linux_gib is not None:
        cmd.extend(["--linux-gib", str(linux_gib)])
    if shared_gib > 0:
        cmd.extend(["--shared-gib", str(shared_gib)])
    if gpt4 is not None:
        cmd.extend(["--gpt4", str(gpt4)])
    if allow_experimental:
        cmd.append("--allow-experimental")
    if allow_research:
        cmd.append("--allow-research")
    if build_esp_fat:
        cmd.append("--build-esp-fat")
    return cmd


def build_installer_prep_cmd(
    *,
    installer_img: Path,
    out_dir: Path,
    stock_boot: Path | None = None,
    avb_key: Path | None = None,
    unlocked_bl: bool = False,
    flash_via_9008: bool = False,
    slot: str = "a",
    gpt4: Path | None = None,
    seed_inactive_boot: bool = False,
    android_seed_boot: Path | None = None,
) -> list[str]:
    """Construct exact CLI arguments for scripts/elden-installer-prep.py (Plan B 6s host prep)."""
    cmd = [
        sys.executable,
        str(SCRIPTS_DIR / "elden-installer-prep.py"),
        "--installer", str(installer_img),
        "--out", str(out_dir),
    ]
    if unlocked_bl:
        cmd.append("--unlocked-9008")
        if not flash_via_9008:
            cmd.append("--image-only")
    if stock_boot is not None:
        cmd.extend(["--stock-boot", str(stock_boot)])
    if avb_key is not None:
        cmd.extend(["--key", str(avb_key)])
    if slot == "b":
        cmd.extend(["--slot", "b"])
    if gpt4 is not None:
        cmd.extend(["--gpt4", str(gpt4)])
    if seed_inactive_boot and (not unlocked_bl or flash_via_9008):
        cmd.append("--seed-inactive-boot")
    if android_seed_boot is not None:
        cmd.extend(["--android-seed-boot", str(android_seed_boot)])
    return cmd


def verify_installer_xml_cmd(xml: Path, gpt4: Path | None = None) -> list[str]:
    cmd = [sys.executable, str(SCRIPTS_DIR / "verify_release.py"), "--config", str(DEFAULT_CONFIG),
           "--xml", str(xml), "--allow-boot-a"]
    if gpt4:
        cmd.extend(["--gpt4", str(gpt4)])
    return cmd


def build_restore_cmd(
    *,
    stock_boot: Path,
    gpt_main0: Path | None = None,
    gpt_backup0: Path | None = None,
    slot: str = "a",
    gpt4: Path | None = None,
    firehose: Path | None = None,
    allow_stock_oem: bool = False,
    dry_run: bool = False,
) -> list[str]:
    """Construct exact CLI arguments for scripts/restore_android_boot.sh."""
    if platform.system() == "Windows":
        cmd = [sys.executable, str(SCRIPTS_DIR / "elden_restore.py")]
    else:
        cmd = ["bash", str(SCRIPTS_DIR / "restore_android_boot.sh")]
    cmd += [
        "--boot-img", str(stock_boot),
        "--slot", slot,
    ]
    if gpt_main0 is not None:
        cmd.extend(["--restore-gpt", str(gpt_main0)])
        if gpt_backup0 is not None:
            cmd.extend(["--gpt-backup", str(gpt_backup0)])
    if gpt4 is not None:
        cmd.extend(["--gpt4", str(gpt4)])
    if firehose is not None:
        cmd.extend(["--firehose", str(firehose)])
    if allow_stock_oem:
        cmd.append("--allow-stock-oem")
    if dry_run:
        cmd.append("--dry-run")
    return cmd
