# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Multi-OS ESP directory stager, Linux /boot/elden helper generator, and FAT32 packer for TB322FC."""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

from .boot_hook_elden import load_prebuilt_boot_archive
from .menu_builder import (
    EXT4_DRIVER_PATH,
    InstallerMenuSpec,
    IpadosMenuSpec,
    LinuxMenuSpec,
    MacosMenuSpec,
    WindowsMenuSpec,
    generate_multiboot_unixnu_toml,
)
from .os_catalog import GUID_MACOS_NVRAM, OS_CATALOG

REPO_ROOT = Path(__file__).resolve().parents[2]
NVRAM_BYTES = 8 * 1024 * 1024  # Exact 8 MiB
OPLUS_TOUCH_FW_SHA256_BANNED = "3e3596895975b28459b1937ea35c819b96386b82cbdcc9c61592af8488db702b"
MIN_LENOVO_TOUCH_FW_BYTES = 253952


def validate_touch_fw_file(path: Path) -> str:
    """Validate a locally extracted Lenovo TB322FC NT36536 touch firmware before staging to ESP."""
    data = path.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    if digest == OPLUS_TOUCH_FW_SHA256_BANNED:
        raise ValueError(f"Refusing banned OnePlus touch firmware ({digest[:12]}...): {path}")
    if len(data) < MIN_LENOVO_TOUCH_FW_BYTES or len(data) > 524288:
        raise ValueError(f"Unexpected TB322FC touch firmware size {len(data)} B (expected >= {MIN_LENOVO_TOUCH_FW_BYTES} B): {path}")
    return digest


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def render_linux_prepare_script(linux_part_name: str = "linux_rootfs") -> str:
    """Return a ready-to-run helper script that populates /boot/elden/* for UniXNU EFI-stub boot."""
    return f"""#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Stage an elden-linux mainline kernel + initrd + DTB + cmdline under /boot/elden/
# so UniXNU.efi (with Ext4Dxe.efi) detects and boots Linux on TB322FC (locked or unlocked BL).
#
# CRITICAL UniXNU.efi contract (ErhaiBootBridge.c::ProbeInstalledOs):
#   ALL FOUR files (/boot/elden/{{vmlinuz,initrd.img,dtb,cmdline}}) MUST exist on GPT partition
#   '{linux_part_name}', or UniXNU.efi will silently hide the Linux entry from the boot menu!
# CRITICAL UEFI DRM contract (elden-linux Pitfall #667):
#   Under UEFI boot, efifb binds /dev/dri/card0 first so drm/msm becomes /dev/dri/card1.
#   Do not hardcode /dev/dri/card0 in watchdogs or display scripts.
set -euo pipefail

BOOT_DIR="${{BOOT_DIR:-/boot/elden}}"
VMLINUZ="${{1:-}}"
INITRD="${{2:-}}"
DTB="${{3:-}}"
EXTRA_CMDLINE="${{EXTRA_CMDLINE:-}}"

if [[ -z "$VMLINUZ" || -z "$INITRD" || -z "$DTB" ]]; then
  echo "Usage: sudo $0 <Image-with-EFI-STUB> <initrd.img> <sm8750-lenovo-elden.dtb>" >&2
  exit 2
fi

# Verify ARM64 EFI stub PE/COFF MZ magic (CONFIG_EFI_STUB=y)
if [[ "$(head -c 2 "$VMLINUZ")" != "MZ" ]]; then
  echo "ERROR: $VMLINUZ lacks PE/COFF 'MZ' header (kernel must be built with CONFIG_EFI=y + CONFIG_EFI_STUB=y)." >&2
  exit 1
fi

mkdir -p "$BOOT_DIR"
install -m 0644 "$VMLINUZ" "$BOOT_DIR/vmlinuz.new"
install -m 0644 "$INITRD"  "$BOOT_DIR/initrd.img.new"
install -m 0644 "$DTB"     "$BOOT_DIR/dtb.new"

CMDLINE="console=ttyGS0,115200 console=tty0 earlycon=efifb keep_bootcon loglevel=8 ignore_loglevel printk.devkmsg=on panic=15 clk_ignore_unused pd_ignore_unused arm-smmu.disable_bypass=0 root=PARTLABEL={linux_part_name} elden_root=LABEL={linux_part_name} rootwait rw"
if [[ -n "$EXTRA_CMDLINE" ]]; then
  CMDLINE="$CMDLINE $EXTRA_CMDLINE"
fi
printf '%s\\n' "$CMDLINE" > "$BOOT_DIR/cmdline.new"

mv -f "$BOOT_DIR/vmlinuz.new"    "$BOOT_DIR/vmlinuz"
mv -f "$BOOT_DIR/initrd.img.new" "$BOOT_DIR/initrd.img"
mv -f "$BOOT_DIR/dtb.new"        "$BOOT_DIR/dtb"
mv -f "$BOOT_DIR/cmdline.new"    "$BOOT_DIR/cmdline"
sync

echo "PASS: staged all 4 UniXNU EFI-stub files under $BOOT_DIR:"
ls -lh "$BOOT_DIR/vmlinuz" "$BOOT_DIR/initrd.img" "$BOOT_DIR/dtb" "$BOOT_DIR/cmdline"
"""


def render_linux_boot_healthy_service() -> str:
    """Return systemd unit that clears macos_nvram boot-guard attempts after clean Linux boot."""
    return """# SPDX-License-Identifier: BSD-2-Clause-Patent
# Clears macos_nvram boot-guard attempt counters after TB322FC Linux reaches multi-user.target.
# Without this unit, UniXNU.efi pauses Linux auto-boot after 2 boots (ErhaiBootBridge.c::boot_guard_note_linux).
[Unit]
Description=TB322FC Multi-OS Boot Guard Health Confirmation (boot-switch clear-attempts)
After=local-fs.target multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/boot-switch clear-attempts
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
"""


def render_linux_guard_install_script() -> str:
    return f"""#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Install elden-linux-boot-healthy.service and verify macos_nvram GPT Type GUID on TB322FC.
set -euo pipefail

EXPECTED_NVRAM_GUID="{GUID_MACOS_NVRAM.lower()}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

if [[ ! -x /usr/local/bin/boot-switch ]]; then
  echo "WARNING: /usr/local/bin/boot-switch not installed yet. Build tools/boot-switch/boot-switch.c for aarch64-linux first." >&2
fi

if [[ -e /dev/disk/by-partlabel/macos_nvram ]]; then
  GOT_GUID="$(lsblk -dnro PARTTYPE /dev/disk/by-partlabel/macos_nvram | tr '[:upper:]' '[:lower:]')"
  if [[ "$GOT_GUID" != "$EXPECTED_NVRAM_GUID" ]]; then
    echo "ERROR: macos_nvram PARTTYPE is '$GOT_GUID', expected '$EXPECTED_NVRAM_GUID'!" >&2
    exit 1
  fi
  echo "PASS: macos_nvram GPT Type GUID verified ($GOT_GUID)"
fi

install -m 0644 "$SCRIPT_DIR/elden-linux-boot-healthy.service" /etc/systemd/system/elden-linux-boot-healthy.service
systemctl daemon-reload
systemctl enable elden-linux-boot-healthy.service
echo "PASS: enabled elden-linux-boot-healthy.service"
"""


def render_ipados_stage_readme(layout: dict) -> str:
    ipados_part = layout["by_name"].get("ipados", {})
    part_line = (
        f"`{ipados_part.get('partition', 'ipados')}` (`LBA {ipados_part.get('start_sector')}..{ipados_part.get('end_sector')}`, "
        f"{ipados_part.get('size_gib')} GiB)"
        if ipados_part
        else "(no ipados partition carved)"
    )
    return (
        "# TB322FC Experimental iPadOS Coexistence Slot (Tier 2)\n\n"
        f"- Dedicated LUN0 partition: {part_line}\n"
        "- Chainload path in `unixnu.toml`: `/EFI/IPADOS/UniXNU-iPadOS.efi` (`type = \"efi\"`)\n\n"
        "Place your locally assembled `UniXNU_elden` iPadOS loader and sidecars under `EFI/IPADOS/`:\n"
        "  - `EFI/IPADOS/UniXNU-iPadOS.efi` (UniXNU boot manager with DarwinBoot.efi)\n"
        "  - `EFI/IPADOS/unixnu.toml` (pointing to `EFI/IPADOS/Payloads/kernel.macho` + `.adt` + `.trustcache` + `data.packed`)\n"
        "  - Configure `unixnu-elden` Stage 3 persistent Data driver to target the carved `ipados` partition LBA/label.\n\n"
        "Do NOT overwrite `/EFI/DARWIN/BOOT.BIN` or `/EFI/UniXNU/UniXNU.efi` (those belong to macOS + primary menu).\n"
    )


def render_windows_blockers_readme(layout: dict) -> str:
    win_part = layout["by_name"].get("windows", {})
    part_line = (
        f"`{win_part.get('partition', 'windows')}` (`LBA {win_part.get('start_sector')}..{win_part.get('end_sector')}`, "
        f"{win_part.get('size_gib')} GiB)"
        if win_part
        else "(no windows partition carved)"
    )
    return (
        "# TB322FC Windows 11 ARM64 (WOA) Research Slot — Known Hard Blockers (Tier 3)\n\n"
        f"- Reserved LUN0 partition: {part_line} (+ 16 MiB `windows_msr`)\n"
        "- Chainload path in `unixnu.toml`: `/EFI/Microsoft/Boot/bootmgfw.efi` (`type = \"efi\"`)\n\n"
        "## Verified Hard Blockers on SM8750 / TB322FC\n"
        "1. **Missing `AcpiTableDxe` in `erhai-esp.fd`**: `firmware/erhai/uefi-erhai.patch:1300-1302` comments out "
        "`AcpiTableDxe.inf`, `AcpiPlatformDxe.inf`, and `AcpiTables.inf`. Windows ARM64 strictly requires UEFI ACPI "
        "(`FADT`/`MADT`/`GTDT`/`DSDT`) and cannot boot from Device Tree (`.dtb`).\n"
        "2. **Missing Qualcomm SM8750 Mobile Windows Drivers**: No public Qualcomm SM8750 PEP (idle power engine -> "
        "watchdog reset), Adreno 830 mobile WDDM GPU driver, UFS+SMMU under Gunyah EL2, NT36536 touch, WCN7851 Wi-Fi, "
        "or AW88461 audio drivers exist.\n"
        "3. **Practical Usable Alternative Today**: Run Windows x86/ARM apps inside macOS (CrossOver/Wine/GPTK) or "
        "Mainline Linux (`elden-linux` + FEX/Box64 + Proton + Freedreno/Turnip Vulkan).\n"
    )


def render_deployment_runbook(
    layout: dict,
    *,
    boot_report: dict | None,
    esp_built: bool,
    menu_summary: dict,
) -> str:
    """Generate a tailored deployment & 1-minute rollback runbook for the staged workspace."""
    sys_list = ", ".join(layout["systems"])
    lines = [
        f"# TB322FC Multi-OS Deployment Runbook ({sys_list})",
        "",
        f"- **Detected SKU**: `{layout['sku_guess']}` (`{layout['sector_size']}` B sectors)",
        f"- **Selected OSes**: `{sys_list}` (auto-grow partition: `{layout['grow_target']}`)",
        f"- **Protected Lenovo Redline**: `sda1..sda15` (`LBA 6..5,972,391`) — 100% untouched",
        f"- **Default Boot Entry**: `{menu_summary.get('default')}` (timeout=`{menu_summary.get('timeout')}` s, fallback_timeout=`{menu_summary.get('fallback_timeout')}` s)",
        "",
        "## 1. Partition Table Summary (LUN0 `/dev/sda`)",
        "",
        "| Partition | Name | Role | Start LBA | End LBA | Size (GiB) | GPT Type GUID |",
        "| --- | --- | --- | ---: | ---: | ---: | --- |",
    ]
    for p in layout["partitions"]:
        lines.append(
            f"| `{p['partition']}` | `{p['name']}` | `{p['role']}` | `{p['start_sector']}` | "
            f"`{p['end_sector']}` | `{p['size_gib']}` | `{p['type_guid']}` |"
        )
    if "macos" in layout["by_name"]:
        msz = layout["by_name"]["macos"].get("macos_disk_size_mib")
        lines.extend([
            "",
            f"> **macOS Assembly Parameter**: pass `--disk-size-mib {msz}` to `scripts/elden-assemble-macos.py` "
            "(or `tools/build desktop`) so the APFS store fills `macos` cleanly.",
        ])

    lines.extend([
        "",
        "## 2. Preflight & Dry-Run (Mandatory Before Any Flash)",
        "",
        "```bash",
        "# 1. Run offline multi-OS safety doctor (must report 0 errors):",
        "python3 scripts/elden_multiboot.py doctor --bundle <THIS_BUNDLE_DIR>",
        "",
        "# 2. Confirm battery >= 50%, direct USB (no hub), and run qdl dry-run (-n) on combined XMLs:",
        "qdl -n -s ufs <prog_firehose_ddr.elf> flash_gpt0_multiboot.xml flash_multiboot_esp_boot.xml",
        "```",
        "",
        "## 3. Staged Flash Order",
        "",
        "1. Keep two verified copies of your original stock backups (`gpt_main0.bin`, `gpt_backup0.bin`, stock `boot_a.img`).",
        "2. Flash LUN0 GPT metadata (`LBA 0..5` + backup GPT) **in the same qdl session** as the ESP/boot XML (or pass `-R` / `--skip-reset` on the GPT step so `qdl` never resets the tablet out of 9008 mid-flash, Pitfall #78): `qdl -s ufs <prog_firehose_ddr.elf> flash_gpt0_multiboot.xml flash_multiboot_esp_boot.xml` (or `flash_stage2b_multiboot.xml` for full macOS install; if flashing GPT alone first, use `qdl -R -s ufs <prog_firehose_ddr.elf> flash_gpt0_multiboot.xml`).",
    ])
    if "android" in layout["systems"]:
        lines.append(
            "3. If shrinking an existing encrypted Android `userdata`, boot Android Recovery once and wipe/format `userdata` "
            "so FBE metadata aligns with the new `sda16` end LBA."
        )
    if "macos" in layout["systems"]:
        lines.append(
            "4. Populate `esp.fat` with your locally built `BOOT.BIN` + `IDENTITY.BIN` (or pass `--boot-bin` to `stage`), "
            "then flash `flash_stage2b_multiboot.xml` (or `flash_multiboot_esp_boot.xml` if `macos` disk is already flashed)."
        )
    else:
        lines.append("4. Flash `flash_multiboot_esp_boot.xml` to install `macos_esp`, `macos_nvram`, and Stage 0 `boot_a`.")
    if "linux" in layout["systems"]:
        lines.append(
            "5. Format `linux_rootfs` as ext4, unpack your `elden-linux` rootfs, run `linux_kit/elden-linux-prepare-boot.sh` "
            "to populate `/boot/elden/{vmlinuz,initrd.img,dtb,cmdline}`, and run `linux_kit/install-linux-boot-guard.sh`."
        )
    if boot_report:
        lines.extend([
            "",
            f"- **Staged `boot_a` Mode**: `{boot_report.get('sealing_mode')}` "
            f"(GKI v{boot_report.get('boot_header_version')}, `have_android={boot_report.get('have_android')}`, "
            f"payload={boot_report.get('payload_bytes', 0) / (1024*1024):.2f} MiB / 96 MiB)",
        ])
    if not esp_built:
        lines.append("- **ESP Image Note**: `esp_root/` was staged cleanly; pass `--build-esp-fat` to emit a 4096B-sector `esp.fat`.")

    lines.extend([
        "",
        "## 4. Daily OS Switching & 1-Minute Rollback",
        "",
        "- **Hold Vol+ or Vol- at cold boot**: Stage 0 enters `UniXNU.efi` menu immediately.",
        "- **From macOS or Linux**: `sudo boot-switch next <macos|linux|android|menu|fastboot>`.",
        "- **From macOS to Android (zero-re-flash)**: Stage 0 reads the PMIC SDAM2 one-shot byte (`0x071 @ 0x50..0x51`), clears it, and jumps straight to the embedded stock Android kernel.",
        "- **1-Minute Full Stock Rollback**: `scripts/restore_android_boot.sh --boot-img <stock_boot_a.img> --restore-gpt <stock_gpt_main0.bin> --gpt-backup <stock_gpt_backup0.bin>`.",
        "",
    ])
    return "\n".join(lines)


def build_fat32_image_4k(esp_root: Path, out_fat: Path, *, size_mib: int = 1024) -> None:
    """Create a 4096-byte logical sector FAT32 esp.fat from esp_root (zero-sudo on macOS & Linux)."""
    size_bytes = size_mib * 1024 * 1024
    out_fat.parent.mkdir(parents=True, exist_ok=True)
    if out_fat.exists():
        out_fat.unlink()

    mmd = shutil.which("mmd")
    mcopy = shutil.which("mcopy")
    mkfs_fat = shutil.which("mkfs.fat") or shutil.which("mkfs.vfat")
    newfs_msdos = shutil.which("newfs_msdos")
    mformat = shutil.which("mformat")

    if not mmd or not mcopy:
        raise RuntimeError(
            "Missing 'mmd'/'mcopy' from mtools (install via 'brew install mtools' on macOS or 'apt install mtools' on Linux); "
            "omit --build-esp-fat to stage esp_root/ directory only."
        )

    with out_fat.open("wb") as f:
        f.truncate(size_bytes)

    tot_4k = size_bytes // 4096
    if mkfs_fat:
        subprocess.run([mkfs_fat, "-F", "32", "-S", "4096", "-s", "1", "-n", "MACOS_ESP", str(out_fat)], check=True)
    elif mformat:
        subprocess.run(
            [mformat, "-i", str(out_fat), "-F", "-M", "4096", "-c", "1", "-T", str(tot_4k), "-v", "MACOS_ESP", "::"],
            check=True,
        )
    elif newfs_msdos:
        # 1 GiB / 4096 B = 262,144 sectors; FAT32 requires >= 65,525 clusters -> 1 sector/cluster (-c 1)
        # Regular files on macOS lack DKIOCGETBLOCKCOUNT, so pass explicit total sectors (-s).
        subprocess.run(
            [newfs_msdos, "-F", "32", "-S", "4096", "-c", "1", "-s", str(tot_4k), "-v", "MACOS_ESP", str(out_fat)],
            check=True,
            stdout=subprocess.DEVNULL,
        )
    else:
        raise RuntimeError("No FAT32 formatter found (need mkfs.fat, mformat, or newfs_msdos)")

    env = dict(os.environ, MTOOLS_SKIP_CHECK="1")
    for root_dir, _dirs, files in os.walk(esp_root):
        rel_dir = Path(root_dir).relative_to(esp_root)
        if rel_dir != Path("."):
            subprocess.run([mmd, "-D", "s", "-i", str(out_fat), f"::/{rel_dir.as_posix()}"], check=True, env=env)
        for fname in sorted(files):
            src = Path(root_dir) / fname
            rel_file = (rel_dir / fname).as_posix() if rel_dir != Path(".") else fname
            subprocess.run([mcopy, "-o", "-i", str(out_fat), str(src), f"::/{rel_file}"], check=True, env=env)


def render_ipados_example_toml() -> str:
    return (
        "# SPDX-License-Identifier: BSD-2-Clause-Patent\n"
        "# Template EFI/IPADOS/unixnu.toml for Tier 2 experimental UniXNU-elden (iPadOS 17.7.11 21H461)\n"
        "# Place your locally assembled UniXNU-elden payloads under /EFI/IPADOS/Payloads/.\n"
        "version = 1\n\n"
        "[boot]\n"
        'default = "ipados"\n'
        "timeout = 3\n"
        "fallback_timeout = 10\n\n"
        "[[entry]]\n"
        'id = "ipados"\n'
        'title = "iPadOS (UniXNU-elden)"\n'
        'type = "xnu"\n'
        'path = "/EFI/IPADOS/Payloads/kernel.macho"\n'
        'adt = "/EFI/IPADOS/Payloads/elden.adt"\n'
        'trustcache = "/EFI/IPADOS/Payloads/static.trustcache"\n'
        'ramdisk = "/EFI/IPADOS/Payloads/data.packed"\n'
    )


def stage_multiboot_esp_and_kits(
    *,
    out_dir: Path,
    layout: dict,
    prebuilt_boot_archive: Path | None = None,
    unixnu_efi_path: Path | None = None,
    ext4_dxe_path: Path | None = None,
    boot_bin_path: Path | None = None,
    identity_bin_path: Path | None = None,
    sensors_pack_path: Path | None = None,
    touch_fw_path: Path | None = None,
    ipados_efi_path: Path | None = None,
    windows_efi_path: Path | None = None,
    default_os: str | None = None,
    remember_last: bool | None = None,
    timeout: int | None = None,
    theme: str | None = None,
    lang: str = "en",
    rotation: int | None = None,
    invert: bool | None = None,
    include_edl: bool = False,
    include_installer_entry: bool = False,
    build_esp_fat: bool = False,
    allow_experimental: bool = False,
    allow_research: bool = False,
) -> dict:
    """Stage esp_root/, macos_nvram.img, optional linux_kit/, and optional esp.fat."""
    systems = tuple(layout["systems"])
    esp_root = out_dir / "esp_root"
    (esp_root / "EFI/BOOT").mkdir(parents=True, exist_ok=True)
    (esp_root / "EFI/UniXNU").mkdir(parents=True, exist_ok=True)
    (esp_root / "EFI/DARWIN").mkdir(parents=True, exist_ok=True)

    pb_members: dict[str, bytes] = {}
    if prebuilt_boot_archive is not None:
        pb_members = load_prebuilt_boot_archive(prebuilt_boot_archive)

    # 1. Stage UniXNU.efi (both /EFI/BOOT/BOOTAA64.EFI and /EFI/UniXNU/UniXNU.efi)
    if __package__ == "scripts.multiboot":
        from ..verify_release import requires_gunyah_pair
    else:
        from verify_release import requires_gunyah_pair
    paired = boot_bin_path is not None and requires_gunyah_pair(boot_bin_path)
    if unixnu_efi_path is not None:
        unixnu_bytes = unixnu_efi_path.read_bytes()
    else:
        unixnu_bytes = pb_members.get("factory-docker/UniXNU.efi" if paired else "UniXNU.efi")
    if paired != (b"elden-gh-abi-" in (unixnu_bytes or b"")):
        raise ValueError("Multi-OS staging requires the matching Gunyah BOOT.BIN and UniXNU.efi together")
    if unixnu_bytes is not None:
        (esp_root / "EFI/BOOT/BOOTAA64.EFI").write_bytes(unixnu_bytes)
        (esp_root / "EFI/UniXNU/UniXNU.efi").write_bytes(unixnu_bytes)

    # 2. Stage Ext4Dxe.efi whenever Linux is selected
    if "linux" in systems:
        ext4_bytes: bytes | None = None
        if ext4_dxe_path is not None:
            ext4_bytes = ext4_dxe_path.read_bytes()
        elif "Ext4Dxe.efi" in pb_members:
            ext4_bytes = pb_members["Ext4Dxe.efi"]
        if ext4_bytes is not None:
            dst_ext4 = esp_root / EXT4_DRIVER_PATH.lstrip("/")
            dst_ext4.parent.mkdir(parents=True, exist_ok=True)
            dst_ext4.write_bytes(ext4_bytes)

    # 3. Stage optional macOS local artifacts (never redistributed in repo)
    if boot_bin_path is not None:
        shutil.copy2(boot_bin_path, esp_root / "EFI/DARWIN/BOOT.BIN")
        if paired:
            shutil.copy2(boot_bin_path, esp_root / "EFI/UniXNU/BOOT.BIN")
        # Seed BOOT.PREV.BIN alongside BOOT.BIN so 2 interrupted first boots never lock onto
        # "'macOS' returned: Not Found" (Pitfall #151); first OTA atomically replaces it.
        esp_mib = int(layout.get("by_name", {}).get("macos_esp", {}).get("size_mib", 1024))
        boot_copies = 3 if paired else 2
        if boot_bin_path.stat().st_size * boot_copies + 64 * 1024 * 1024 <= esp_mib * 1024 * 1024:
            shutil.copy2(boot_bin_path, esp_root / "EFI/DARWIN/BOOT.PREV.BIN")
    if identity_bin_path is not None:
        shutil.copy2(identity_bin_path, esp_root / "EFI/DARWIN/IDENTITY.BIN")
    if touch_fw_path is not None:
        validate_touch_fw_file(touch_fw_path)
        shutil.copy2(touch_fw_path, esp_root / "EFI/UniXNU/touch.bin")
    if sensors_pack_path is not None:
        import importlib.util

        sp_path = REPO_ROOT / "scripts/elden_sensor_pack.py"
        if sp_path.is_file():
            spec = importlib.util.spec_from_file_location("elden_sensor_pack", sp_path)
            assert spec is not None and spec.loader is not None
            sp_mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(sp_mod)
            sp_info = sp_mod.inspect_sensor_pack(sensors_pack_path)
            if not sp_info["ok"]:
                raise ValueError(f"Invalid erhai-sensors.pack ({sensors_pack_path}): " + "; ".join(sp_info["errors"]))
        shutil.copy2(sensors_pack_path, esp_root / "EFI/DARWIN/erhai-sensors.pack")

    # 4. Stage optional Tier 2 iPadOS / Tier 3 Windows directories & clear READMEs
    if "ipados" in systems:
        ipados_dir = esp_root / "EFI/IPADOS"
        ipados_dir.mkdir(parents=True, exist_ok=True)
        (ipados_dir / "README_IPADOS_STAGE.md").write_text(render_ipados_stage_readme(layout), encoding="utf-8")
        (ipados_dir / "unixnu-ipados.toml.example").write_text(render_ipados_example_toml(), encoding="utf-8")
        if ipados_efi_path is not None:
            shutil.copy2(ipados_efi_path, ipados_dir / "UniXNU-iPadOS.efi")

    if "windows" in systems:
        win_dir = esp_root / "EFI/Microsoft/Boot"
        win_dir.mkdir(parents=True, exist_ok=True)
        (win_dir / "README_WOA_BLOCKERS.md").write_text(render_windows_blockers_readme(layout), encoding="utf-8")
        if windows_efi_path is not None:
            shutil.copy2(windows_efi_path, win_dir / "bootmgfw.efi")

    # 5. Generate validated unixnu.toml
    linux_part_name = "linux_rootfs"
    for p in layout["partitions"]:
        if p["role"] == "linux_rootfs":
            linux_part_name = p["name"]
            break

    toml_text = generate_multiboot_unixnu_toml(
        systems,
        default=default_os,
        remember_last=remember_last,
        timeout=timeout,
        theme=theme,
        lang=lang,
        rotation=rotation,
        invert=invert,
        include_edl=include_edl,
        macos=MacosMenuSpec(),
        linux=LinuxMenuSpec(volume=linux_part_name),
        ipados=IpadosMenuSpec(),
        windows=WindowsMenuSpec(),
        installer=InstallerMenuSpec(enabled=include_installer_entry),
        allow_experimental=allow_experimental,
        allow_research=allow_research,
    )
    toml_path = esp_root / "EFI/UniXNU/unixnu.toml"
    toml_path.write_text(toml_text, encoding="utf-8")

    # 6. Write zeroed 8 MiB macos_nvram.img (clean boot-guard store)
    nvram_path = out_dir / "macos_nvram.img"
    with nvram_path.open("wb") as f:
        f.truncate(NVRAM_BYTES)

    # 7. Stage Linux coexistence helper kit
    linux_kit_dir: Path | None = None
    if "linux" in systems:
        linux_kit_dir = out_dir / "linux_kit"
        linux_kit_dir.mkdir(parents=True, exist_ok=True)
        prep_sh = linux_kit_dir / "elden-linux-prepare-boot.sh"
        prep_sh.write_text(render_linux_prepare_script(linux_part_name), encoding="utf-8")
        prep_sh.chmod(0o755)
        svc = linux_kit_dir / "elden-linux-boot-healthy.service"
        svc.write_text(render_linux_boot_healthy_service(), encoding="utf-8")
        inst_sh = linux_kit_dir / "install-linux-boot-guard.sh"
        inst_sh.write_text(render_linux_guard_install_script(), encoding="utf-8")
        inst_sh.chmod(0o755)

    # 8. Optionally pack esp.fat (4096 B sectors)
    esp_fat_path: Path | None = None
    if build_esp_fat:
        esp_mib = int(layout["by_name"]["macos_esp"]["size_mib"])
        esp_fat_path = out_dir / "esp.fat"
        build_fat32_image_4k(esp_root, esp_fat_path, size_mib=esp_mib)

    if paired:
        subprocess.run([
            sys.executable, str(REPO_ROOT / "scripts/verify_release.py"), "--factory-docker",
            "--boot-bin", str(esp_root / "EFI/DARWIN/BOOT.BIN"),
            "--unixnu-efi", str(esp_root / "EFI/UniXNU/UniXNU.efi"),
            *(["--esp-fat", str(esp_fat_path)] if esp_fat_path else []),
        ], check=True)

    files_inventory = {}
    for p in sorted(esp_root.rglob("*")):
        if p.is_file():
            rel = "/" + p.relative_to(esp_root).as_posix()
            files_inventory[rel] = {"bytes": p.stat().st_size, "sha256": _sha256_file(p)}

    manifest = {
        "systems": list(systems),
        "esp_root": str(esp_root),
        "unixnu_toml": str(toml_path),
        "macos_nvram_img": str(nvram_path),
        "linux_kit_dir": str(linux_kit_dir) if linux_kit_dir else None,
        "esp_fat": str(esp_fat_path) if esp_fat_path else None,
        "esp_files": files_inventory,
        "os_tiers": {s: OS_CATALOG[s].tier for s in systems},
    }
    (out_dir / "esp_manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    return manifest
