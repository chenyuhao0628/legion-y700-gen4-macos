# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Resolve the running Android slot and choose a recoverable Android kernel for multiboot."""
from __future__ import annotations

import os
from pathlib import Path
import re

from elden_boot_image import boot_image_kind, extract_embedded_android_seed
from elden_gpt_carve import detect_active_boot_slot_from_gpt4
import elden_tablet_install as ti

DEFAULT_ABL_CMDLINE = Path("/run/erhai/abl-cmdline")


def _boot_kind(path: Path) -> str:
    try:
        return boot_image_kind(path)
    except OSError:
        return "invalid"


def is_installer_boot_image(path: Path) -> bool:
    return _boot_kind(path) == "elden_installer"


def _is_valid_android_gki_boot(path: Path) -> bool:
    """Stage 0 can recover Android from an earlier multiboot image."""
    return _boot_kind(path) in ("stock_android", "multiboot_with_android")


def _copy_boot_image_bounded(src: Path, dst: Path, max_bytes: int = ti.BOOT_PARTITION_BYTES) -> Path:
    """Copy a boot partition or file (up to 96 MiB) into RAM work storage."""
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_suffix(dst.suffix + ".tmp")
    copied = 0
    with src.open("rb") as fin, tmp.open("wb") as fout:
        while copied < max_bytes:
            chunk = fin.read(min(1 << 20, max_bytes - copied))
            if not chunk:
                break
            fout.write(chunk)
            copied += len(chunk)
    os.replace(tmp, dst)
    return dst


def saved_android_reference(backup: Path, slot: str, state: dict) -> Path | None:
    """Older installers always named the saved image boot_a_ref, even on slot B."""
    if state.get("slot") != slot:
        return None
    ref = backup / f"boot_{slot}_ref.img"
    digest = state.get("android_ref_sha256")
    if not digest:
        ref = backup / "boot_a_ref.img"
    if not _is_valid_android_gki_boot(ref):
        return None
    if digest and ti.sha256_file(ref) != digest:
        return None
    return ref


def save_android_reference(backup: Path, slot: str, source: Path) -> str:
    """Publish a verified copy, keeping the previous backup intact until readback."""
    digest = ti.sha256_file(source)
    target = backup / f"boot_{slot}_ref.img"
    if target.is_file() and ti.sha256_file(target) == digest:
        return digest
    staged = target.with_suffix(".img.new")
    try:
        _copy_boot_image_bounded(source, staged)
        if ti.sha256_file(staged) != digest:
            raise OSError(f"boot_{slot} 安卓备份回读校验失败。")
        os.replace(staged, target)
    finally:
        staged.unlink(missing_ok=True)
    return digest


def resolve_android_boot_source(
    *,
    active_slot: str,
    active_boot_ref: Path | None,
    active_boot_dev: Path,
    partlabel_dir: Path,
    ram_backup_dir: Path,
    esp_backup_ref: Path | None = None,
    saved_state: dict | None = None,
    standby_bootable: bool = True,
) -> tuple[Path | None, str]:
    """Prefer the current ROM. Reuse an AVB-bound embedded seed, a saved kernel, or a bootable standby."""
    current = active_boot_ref or active_boot_dev
    kind = _boot_kind(current)
    state = saved_state or {}
    if kind == "elden_installer":
        embedded_dst = ram_backup_dir / f"embedded_android_boot_{active_slot}.img"
        embedded = extract_embedded_android_seed(current, active_slot, embedded_dst)
        if embedded is not None:
            return embedded, f"installer_embedded_boot_{active_slot}"
    if esp_backup_ref and state.get("slot") == active_slot and _is_valid_android_gki_boot(esp_backup_ref):
        if kind in ("elden_installer", "macos_single_uefi"):
            return esp_backup_ref, "esp_backup"
        if kind == "multiboot_with_android" and state.get("android_ref_sha256") and (
            ti.sha256_file(current) == state.get("boot_a_sha256")
        ):
            return esp_backup_ref, "esp_backup"
    if kind in ("stock_android", "multiboot_with_android"):
        if active_boot_ref is not None:
            return active_boot_ref, f"boot_{active_slot}_ref"
        dst = ram_backup_dir / f"android_boot_{active_slot}.img"
        return _copy_boot_image_bounded(active_boot_dev, dst), f"boot_{active_slot}_dev"
    if state.get("slot") and state["slot"] != active_slot:
        raise ValueError("ESP 备份属于另一槽位。请提供当前槽位、当前 ROM 的安卓引导备份。")
    if kind == "macos_single_uefi":
        raise ValueError("当前 macOS 引导不含安卓内核，且没有同一槽位的已核验备份。请从本机 ROM 获取对应 boot 分区。")
    if state.get("android_ref_sha256") or not standby_bootable:
        raise ValueError("当前槽位缺少可核验的安卓内核，请检查本机同版本的引导备份。")
    other_slot = "b" if active_slot == "a" else "a"
    other_dev = partlabel_dir / f"boot_{other_slot}"
    if _is_valid_android_gki_boot(other_dev):
        dst = ram_backup_dir / f"android_boot_{other_slot}.img"
        return _copy_boot_image_bounded(other_dev, dst), f"boot_{other_slot}"
    return None, "missing"


def detect_active_slot(
    cmdline_path: Path = DEFAULT_ABL_CMDLINE,
    *,
    partlabel_dir: Path | None = None,
    lun4_dev: Path | None = None,
) -> str:
    """Detect active Android A/B slot ('a' or 'b') from ABL cmdline, bootconfig, LUN4 GPT, or installer partition."""
    sources = [cmdline_path]
    if cmdline_path == DEFAULT_ABL_CMDLINE:
        sources.append(Path("/proc/bootconfig"))
    for src in sources:
        if src.is_file():
            txt = src.read_text(errors="ignore")
            m = re.search(r"(?:^|[\s,])androidboot\.slot_suffix\s*=\s*\"?_([ab])\"?(?:[\s,]|$)", txt)
            if m:
                return m.group(1)

    # An installer left on the inactive slot can survive an Android slot change.
    l4 = lun4_dev if lun4_dev is not None else (Path("/dev/sde") if cmdline_path == DEFAULT_ABL_CMDLINE else None)
    if l4 is not None and l4.exists():
        return detect_active_boot_slot_from_gpt4(l4)

    pdir = partlabel_dir if partlabel_dir is not None else (Path("/dev/disk/by-partlabel") if cmdline_path == DEFAULT_ABL_CMDLINE else None)
    if pdir is not None and pdir.is_dir():
        ba = pdir / "boot_a"
        bb = pdir / "boot_b"
        if ba.exists() and bb.exists():
            a_inst = is_installer_boot_image(ba)
            b_inst = is_installer_boot_image(bb)
            if b_inst and not a_inst:
                return "b"
            if a_inst and not b_inst:
                return "a"

    raise RuntimeError("无法识别当前启动槽位，请检查启动参数和 LUN4 分区表。")


def detect_bootloader_unlocked(
    cmdline_path: Path = DEFAULT_ABL_CMDLINE,
    *,
    boot_dev: Path | None = None,
    probe_boot_dev: bool = False,
) -> bool:
    """Return True when booted on an unlocked Bootloader (Route 2).

    Handles Android 15/16 GKI v4 tablets where ABL places `androidboot.verifiedbootstate=orange`
    in bootconfig rather than `/chosen/bootargs`: on live hardware, if active `boot_{slot}` does
    not carry a valid AOSP-testkey signature (e.g. `fastboot boot` over stock .259 OEM boot or
    unsigned installer flash), the running installer is mathematical proof of an unlocked BL.
    """
    sources = [cmdline_path]
    if cmdline_path == DEFAULT_ABL_CMDLINE:
        sources.append(Path("/proc/bootconfig"))
    for src in sources:
        if src.is_file():
            txt = src.read_text(errors="ignore")
            if re.search(r"androidboot\.verifiedbootstate\s*=\s*\"?orange\"?", txt) or re.search(
                r"androidboot\.flash\.locked\s*=\s*\"?0\"?", txt
            ):
                return True
            if re.search(r"androidboot\.verifiedbootstate\s*=\s*\"?green\"?", txt) or re.search(
                r"androidboot\.flash\.locked\s*=\s*\"?1\"?", txt
            ):
                return False

    if boot_dev is not None and boot_dev.exists() and (probe_boot_dev or boot_dev.is_block_device()):
        try:
            sign_mod = ti._load_module("elden_sign_boot_probe", ti.REPO_ROOT / "scripts/elden-sign-boot.py")
            info = sign_mod.inspect_avb_boot(boot_dev, expected_rollback_index=None, check_shim_payload=False)
            props = info.get("props") or {}
            if not info.get("passed") or props.get("com.elden.bl_mode") == "unlocked":
                return True
        except Exception:
            pass
    return False
