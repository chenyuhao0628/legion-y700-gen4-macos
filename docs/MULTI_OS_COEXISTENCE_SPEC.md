<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->

# Lenovo Legion Y700 Gen 4 (`TB322FC` / `elden`) — Multi-OS Coexistence Development Workflow & Toolkit Spec

[中文首页](../README.md) · [English Home](../README.en.md) · [中文多系统安装教程](MULTI_OS_GUIDE.zh.md) · [首次安装指南](FIRST_INSTALL.md) · [Prebuilt & Installer 架构](PREBUILT_AND_INSTALLER_SPEC.md) · [安全红线](../SECURITY.md)

> **Scope & Compliance**: This specification and its companion toolkit ([`scripts/elden_multiboot.py`](../scripts/elden_multiboot.py) + [`scripts/multiboot/`](../scripts/multiboot/)) provide a **100% local, zero-proprietary-asset** engineering workflow for community users and developers who want **multi-OS coexistence** (Android, macOS, Mainline Linux, experimental iPadOS, and research Windows on ARM slots) on `TB322FC` (`SM8750P`, 16+512 & 12+256). Single-OS macOS users do **not** need this workflow and can continue using [`docs/FIRST_INSTALL.md`](FIRST_INSTALL.md).

---

## 1. Evidence-Based 5-OS Feasibility & Maturity Matrix (`TB322FC` / `SM8750P`)

Every tier and blocker below is verified directly against `TB322FC` stock binaries, [`boards/elden/board.toml`](../boards/elden/board.toml), upstream `onepluspad-2pro-macos` firmware/boot-manager source, `elden-linux`, and `UniXNU_elden` — never extrapolated from x86 PCs or Snapdragon X Elite laptops.

| OS Target | Maturity Tier | Route 1 Locked-BL Green Lock | Boot Mechanism on `TB322FC` | Min / Rec (512 GB) | Verified Status & Hard Blockers |
| --- | --- | --- | --- | --- | --- |
| **Android (ZUXOS 15 / 16)** | **Tier 1 — Production** | **Yes** (`.096` / `.073` / `.259` LUN4 testkey chain) | **Stage 0** in `boot_a` jumps straight to embedded stock Android GKI v4 kernel (`34.77 MiB`) | `16` / `128 GiB` | Preserves off-mode charger, recovery, and one-shot SDAM2 switching (`boot-switch next android`). Shrinking encrypted `userdata` requires one Android Recovery format. |
| **macOS 27.3 (`Mac17,11`)** | **Tier 1 — Production** | **Yes** | `UniXNU.efi` → linked `DarwinLoader` → `/EFI/DARWIN/BOOT.BIN` (+ `BOOT.PREV.BIN` auto-rollback) | `64` / `200 GiB` | Full daily-driver stack (Adreno 830 TurnipMetal, 60–165 Hz UBWC, touch/pen, Wi-Fi 6/BT 6, dual AW88461, cameras, DP Alt-Mode, `s2idle state=3`). |
| **Mainline Linux (`elden-linux` 7.3/7.4+)** | **Tier 1 — Production** | **Yes** (no slot `_b` burn needed!) | `UniXNU.efi` + `Ext4Dxe.efi` → ARM64 **Linux EFI Stub** + live ABL FDT transplant (`/boot/elden/*`) | `32` / `96 GiB` | Daily-drivable Debian/Ubuntu/Phosh/ArmadaOS (Freedreno Adreno 830, Wi-Fi/BT, AudioReach, sensors, Waydroid/droidloom). **Constraints**: under UEFI `efifb` takes `card0` so `drm/msm` is **`card1`**; Gunyah holds EL2 (**no KVM**). |
| **iPadOS (`UniXNU_elden`, 17.7.11 / 26+)** | **Tier 2 — Experimental** | **Yes** (via UEFI chainload) | `UniXNU.efi` → `type = "efi"` chainload → `/EFI/IPADOS/UniXNU-iPadOS.efi` (`DarwinBoot.efi`) | `32` / `64 GiB` | Real bare-metal bring-up exists (`UniXNU_elden`: 21H461 GUI, Wi-Fi r98, VPU35 H.264, GPU Phase 1.5 headless). **Blockers**: GUI GPU display publication, speakers, and `s2idle` are incomplete; uses unpacked `DarwinBoot` sidecars rather than `BOOT.BIN`, so it must stay isolated on its own `ipados` partition and `/EFI/IPADOS/`. |
| **Windows 11 ARM64 (`WOA`)** | **Tier 3 — Research / Pre-Alpha** | **No** (needs custom ACPI UEFI & driver test-signing) | `UniXNU.efi` → `type = "efi"` chainload → ACPI-enabled UEFI / `/EFI/Microsoft/Boot/bootmgfw.efi` | `64` / `96 GiB` | **4 verified hard blockers**: (1) `erhai-esp.fd` explicitly comments out `AcpiTableDxe.inf`, `AcpiPlatformDxe.inf`, and `AcpiTables.inf` (`uefi-erhai.patch:1300-1302`), while `ntoskrnl.exe` strictly requires UEFI ACPI; (2) Qualcomm mobile `SM8750` lacks public Windows **PEP** (causes idle watchdog reset), **Adreno 830 mobile WDDM**, UFS+SMMU under Gunyah EL2, touch, Wi-Fi, and audio drivers; (3) community SM8750 WOA (`Project-Silicium` / `Mu-Aloha` / `SunUEFI`) is pre-shell / WinPE R&D only; (4) **Pitfall #115 (Issue #31)**: assigning `0700` (`EBD0A0A2-...`) to a LUN0 `windows` partition duplicates active LUN4 `modem_a`'s unique `0700` GUID, causing stock `uefi_a` `SPSSDxe.efi`/`PILDxe.efi` (`MaxHandles == 1`) to fail and stock Android to panic on `188101c.remoteproc-spss`. **Practical alternative today**: Wine/CrossOver on macOS or FEX/Box64 + Proton + Turnip Vulkan on `elden-linux`. |

---

## 2. Unified `TB322FC` Multi-OS Boot Architecture

### 2.1 Single-`boot_a` Stage 0 Chain (Why Locked Bootloader Works for 3–4 OSes)

Empirical measurement on stock `TB322FC` ZUXOS `boot_a.img`:
- **Partition capacity**: `96 MiB` (`100,663,296 B`, LUN4 `113318+24576`)
- **Stock Android GKI v4 kernel**: `34.77 MiB` uncompressed ARM64 `Image` (`ARMd`, `code1 = 0x1472a419`, `img_sz = 35.38 MiB`, `header_version = 4`, `header_size = 1584`, `ramdisk_size = 0`)
- **Stage 0 (`stage0.bin`) + 2 MiB alignment + `BootShim` (`esp-shim.bin`) + `erhai-esp.fd`**: `~2.67 MiB` (`2,794,544 B`)
- **Combined Stage 0 + Android + UEFI GKI v4 payload**: **`~38.67 MiB`**, leaving **`~57.3 MiB` free headroom** inside `96 MiB` `boot_a`!

```text
Qualcomm XBL -> ABL (Route 1 Locked-BL Green Lock [AOSP testkey] OR Route 2 Unlocked BL)
  └─▶ LUN4 boot_a (96 MiB GKI v4: Stock Android kernel + Stage 0 + BootShim [0xC2000000] + erhai-esp.fd)
       ├─▶ [Charger / Recovery / SDAM2 one-shot=android]
       │     └─▶ Stage 0 restores orig_code1 target -> Stock Android (ZUXOS) directly (0 ms UEFI overhead)
       └─▶ [Normal boot / Vol key held / SDAM2 one-shot=macos|linux|menu|fastboot]
             └─▶ Stage 0 writes DRAM handoff (0x9cb00000+0x40) -> BootShim -> erhai-esp.fd -> UniXNULaunchDxe
                   └─▶ macos_esp:/EFI/UniXNU/UniXNU.efi (reads unixnu.toml + macos_nvram Boot Guard)
                         ├─▶ [Tier 1] macOS   (type="xnu",   /EFI/DARWIN/BOOT.BIN, auto-fallback BOOT.PREV.BIN)
                         ├─▶ [Tier 1] Linux   (type="linux", Ext4Dxe.efi + linux_rootfs:/boot/elden/* + ABL FDT transplant)
                         ├─▶ [Tier 1] Android (type="action", action="android" -> writes SDAM2 0x071@0x50 & cold resets)
                         ├─▶ [Tier 2] iPadOS  (type="efi",   /EFI/IPADOS/UniXNU-iPadOS.efi -> DarwinBoot.efi + ipados part)
                         ├─▶ [Tier 3] Windows (type="efi",   /EFI/Microsoft/Boot/bootmgfw.efi [requires ACPI-enabled UEFI])
                         └─▶ [Rescue] Installer / Restart / Power off / Fastboot
```

### 2.2 Critical Hardware & Firmware Contracts Verified in Source Code

1. **`macos_nvram` GPT Type GUID (`7E0056A9-C6BC-4A77-BDBA-D5535F1C827B`)**:
   - `ErhaiGuardStore.h`, `EspVolume.c`, `NativeUfs`, and `tools/boot-switch/boot-switch.c` ALL require `macos_nvram` to match **BOTH** partition name `macos_nvram` **AND** exact Type GUID `7E0056A9-C6BC-4A77-BDBA-D5535F1C827B` (`BOOT_GUARD_PART_TYPE`), sized to exactly `8 MiB` (`2048 × 4096 B` sectors).
   - Giving `macos_nvram` a generic Linux/Basic-Data GUID causes `UniXNU.efi` to print `Menu guard unavailable: no macos_nvram`, disabling Boot Guard and `boot-switch clear-attempts`. `scripts/multiboot/gpt_planner.py` enforces the exact canonical GUID unconditionally.
2. **Strict `EF00` Uniqueness (`macos_esp` Only) & Zero LUN0 `0700` (`EBD0A0A2-...`) Rule (Pitfall #115 / Issue #31)**:
   - Only `macos_esp` (`LBA >= 6,000,000`, `1 GiB` FAT32 with `4096 B` logical sectors) may carry `EF00` (`C12A7328-F81F-11D2-BA4B-00A0C93EC93B`) so `UniXNULaunchDxe::FindEsp()` is unambiguous.
   - **NEVER assign `0700` Microsoft Basic Data (`EBD0A0A2-B9E5-4433-87C0-68B6B72699C7`) to `shared_data` or any Android-coexisting LUN0 partition!** Stock TB322FC `uefi_a` (`SPSSDxe.efi::SPSSLib_BuildLoadCfg` → `PILDxe.efi::MountFatPartition`) locates `\image\spss` solely by `PartitionType == 0700` (with empty `PartiLabel` & `PartiRootGuid`) and requires `MaxHandles == 1` (`cmp w8, #1`). Active LUN4 `modem_a` is the sole stock `0700` partition across all 6 LUNs; adding any `0700` partition on LUN0 makes `PILDxe` return `EFI_NOT_FOUND` and causes stock Android to panic on `188101c.remoteproc-spss` (`auth and reset failed`). `shared_data` therefore uses `0FC63DAF-8483-4772-8E79-3D69D8477DE4` (Linux Filesystem Data), which macOS, Linux, and Android all mount as exFAT by superblock content while remaining invisible to `SPSSDxe`. `ipados` uses `7C3457EF-...` (Apple APFS).
3. **Zero Protected-Partition Writes (`sda1..sda15`)**:
   - Every carved primary GPT is strictly `24,576 B` (`LBA 0..5` only); `sda1..sda15` (`LBA 6..5,972,391`) are verified against [`boards/elden/board.toml`](../boards/elden/board.toml) and copied verbatim byte-for-byte.
4. **Pitfall #70 & Pitfall #71 Enforcement in `boot_hook_elden.py`**:
   - Both `--android` and standalone `--no-android` outputs use **GKI v4** (`header_version=4`, `header_size=1584`, zero embedded DTB).
   - `BootShim` is statically audited to reject OnePlus `erhai` ramoops (`0xAFFF00000` / `0xAFFFA0000`) and require `TB322FC` `0xC2000000`.
   - `STAGE0-META-V1` (272 B) is populated from `TB322FC` SPMI (`0x0c400000`), CVP mailbox (`0x9cb00000`), GOP splash (`0xfc800000`, `0x2b00000`), PMK8550 SDAM2 (`0x071 @ 0x50`, stage `0x70`), and PON/GPIO button bits.
5. **`UniXNU.efi` 3K Rotated Graphical Touch Picker (`BootHandoff.h`, `PickerLogic.h`, `UiPicker.c`, `ErhaiTouch.c`)**:
   - `FilterUninstalledEntries()` (`BootHandoff.h:406-413`) keeps custom entry IDs (`ipados`, `windows`, `installer`) untouched while excluding them from automatic fallback countdown (so experimental OSes can never hijack primary OS recovery).
   - Upgraded `UiPicker.c` + `PickerLogic.h` detect `TB322FC`'s portrait `1904×3040` GOP (`picker_is_portrait_rotatable`) and rotate the graphical card picker 90°/270° CW in software to `3040×1904` landscape (`PICKER_MAX_OS = 6`), matching macOS `native-gop-display-rotate=90` and supporting 1–6 OS cards in one row. Both `theme = "picker"` and `theme = "minimal"` expose a top-right Settings gear button to configure default OS (`remember_last = true` using `macos_nvram` slot 2 vs fixed OS), wait time (default `10 s` for multi-OS, `0 s` for single-OS), and live-switchable UI theme (`picker` / `minimal` light / `minimal` dark) persisted atomically to `unixnu.toml`.
   - To preserve 100% zero-proprietary-firmware compliance inside distributed `UniXNU.efi`, `ErhaiTouch.c` loads `/EFI/UniXNU/touch.bin` at runtime from `macos_esp` (`--touch-fw <novatek_ts_csot_3k_fw.bin>`), dynamically validates NT36536 headers, rejects banned OnePlus CRCs (`0xa6b863ae` / `0xdf14ad7e`), and maps portrait sensor coordinates via the exact 90° inverse (`lx = 3039 - raw_y`, `ly = raw_x`). When `/EFI/UniXNU/touch.bin` is absent, hardware Volume+/Volume-/Power keys remain active seamlessly.
   - `[boot].fallback_timeout` must stay in `1..15 s` to avoid tripping the `30 s` Gunyah hardware watchdog bark.
   - Linux entries require **all 4 files** (`/boot/elden/{vmlinuz,initrd.img,dtb,cmdline}`) on the `linux_rootfs` ext4 partition, AND Linux must run `boot-switch clear-attempts` on boot (`elden-linux-boot-healthy.service`) or `macos_nvram` Boot Guard will pause Linux auto-boot after 2 boots.
   - In-OS switching on macOS works both via CLI (`sudo boot-switch next <os>`) and **zero-sudo GUI** inside [`tools/EldenStatus/BootSwitch.swift`](../tools/EldenStatus/BootSwitch.swift) (reads `have-android` / `have-linux` / `pending-next` and writes `request-next` directly through `ErhaiBootMailbox` console-user privilege).
6. **Stock LUN0 `num_entries = 32` Capacity**:
   - Stock `TB322FC` LUN0 GPT carries `32` entry slots (`sda1..sda15` protected + `sda16` `userdata` = 16 used, leaving **16 free slots `sda17..sda32`**). Even a full 5-OS + `shared_data` lab layout (`macos_esp`, `macos_nvram`, `linux_rootfs`, `linux_data`, `ipados`, `windows_msr`, `windows`, `shared_data`, `macos` = 9 extra partitions → `sda17..sda25`) fits comfortably inside stock `32` entries with zero header expansion!

---

## 3. LUN0 Partition Layout Reference (512 GB & 256 GB SKUs)

Stock protected prefix `sda1..sda15` (`LBA 6..5,972,391`, ~22.8 GiB) is always untouched. Remaining usable space is **~449.75 GiB** (512 GB SKU) or **~211.41 GiB** (256 GB SKU).

| Preset | Included OSes | Extra Partitions (`sda17+`) | 512 GB Example Split | 256 GB Example Split |
| --- | --- | --- | --- | --- |
| `android-macos` | Android + macOS | `macos_esp`, `macos_nvram`, `macos` | 128G Android + 1G ESP + 8M NVRAM + ~320G macOS | 64G Android + 1G ESP + 8M NVRAM + ~146G macOS |
| `linux-macos` | Linux + macOS | `macos_esp`, `macos_nvram`, `linux_rootfs`, `macos` | 1G placeholder + 1G ESP + 8M NVRAM + 96G Linux + ~351G macOS | 1G placeholder + 1G ESP + 8M NVRAM + 56G Linux + ~153G macOS |
| `android-linux` | Android + Linux | `macos_esp`, `macos_nvram`, `linux_rootfs` | 128G Android + 1G ESP + 8M NVRAM + ~320G Linux | 64G Android + 1G ESP + 8M NVRAM + ~146G Linux |
| `android-linux-macos` | Android + Linux + macOS *(Recommended)* | `macos_esp`, `macos_nvram`, `linux_rootfs`, `macos` | 128G Android + 96G Linux + ~224G macOS | 64G Android + 56G Linux + ~90G macOS |
| `android-linux-macos-ipados` | + Experimental iPadOS (`--allow-experimental`) | + `ipados` (`APFS`) | 128G Android + 96G Linux + 64G iPadOS + ~160G macOS | 32G Android + 40G Linux + 32G iPadOS + ~106G macOS *(custom sizing)* |
| `all-5os-lab` | + Research WOA (`--allow-experimental --allow-research`) | + `ipados`, `windows_msr` (16M), `windows` (NTFS) | 64G Android + 64G Linux + 48G iPadOS + 80G Windows + ~192G macOS | Not recommended on 256 GB (exceeds minimum budgets without dropping an OS) |

Add `--shared-gib <N>` (e.g. `32`) to carve a cross-OS `shared_data` exFAT partition (`0FC63DAF-8483-4772-8E79-3D69D8477DE4`, deliberately NOT `0700` to satisfy Pitfall #115 / `SPSSDxe`) readable/writable from Android, macOS, and Linux.

---

## 4. End-to-End Developer & User Workflow (`scripts/elden_multiboot.py`)

### Step 0 — Inspect Supported Matrix & Presets

```bash
python3 scripts/elden_multiboot.py matrix
```

### Step 1 — Mandatory 9008 Read-Only Backup

Follow [`docs/FIRST_INSTALL.md`](FIRST_INSTALL.md) §1 to dump and keep two copies of:
- `gpt_main0.bin` (`0/0+6`), `gpt_backup0.bin`, and stock `boot_a.img` (`4/113318+24576`, 96 MiB).

### Step 2 — One-Command Offline Multi-OS Bundle Staging

Example: **Tier 1 Production Triple-Boot (`Android + Linux + macOS`)** on **Route 1 Locked Bootloader**:

```bash
python3 scripts/elden_multiboot.py stage \
  --preset android-linux-macos \
  --gpt-main <stock_gpt_main0.bin> \
  --prebuilt-boot <elden-prebuilt-boot.tar.zst> \
  --android-boot <stock_boot_a.img> \
  --avb-key <AOSP_testkey_rsa4096.pem> \
  --android-gib 128 \
  --linux-gib 96 \
  --shared-gib 32 \
  --boot-bin <your_local_BOOT.BIN> \
  --identity-bin <your_local_IDENTITY.BIN> \
  --touch-fw <your_local_novatek_ts_csot_3k_fw.bin> \
  --build-esp-fat \
  --out-dir /tmp/elden-tripleboot
```

For **Route 2 Unlocked Bootloader**, replace `--avb-key ...` with `--unsigned-avb`.
For **experimental 4-OS / 5-OS lab layouts**, add `--allow-experimental` (for `ipados`) and/or `--allow-research` (for `windows`).

What `stage` produces inside `/tmp/elden-tripleboot/`:
- `gpt0_multiboot_primary.bin` (exact `24,576 B`, `LBA 0..5`) + `gpt0_multiboot_backup.bin` (`20,480 B`)
- `layout_summary.json` (with exact `--disk-size-mib` for macOS APFS assembly)
- `flash_gpt0_multiboot.xml`, `flash_multiboot_esp_boot.xml`, `flash_stage2b_multiboot.xml`, `multiboot_partitions_snippet.toml`
- `boot-elden-multiboot-signed.img` (96 MiB GKI v4 Stage 0 + Stock Android + `erhai-esp.fd`, AVB-signed)
- `esp_root/` (and optional 4096 B-sector `esp.fat`) with `UniXNU.efi`, `Ext4Dxe.efi`, validated `unixnu.toml`, and `BOOT.BIN`
- `macos_nvram.img` (exact `8 MiB` zeroed Boot Guard store)
- `linux_kit/` (`elden-linux-prepare-boot.sh`, `elden-linux-boot-healthy.service`, `install-linux-boot-guard.sh`)
- `MULTIBOOT_RUNBOOK.md` (tailored step-by-step flash & 1-minute rollback guide)

### Step 3 — Run Offline Safety Doctor & `qdl -n` Dry-Run

```bash
python3 scripts/elden_multiboot.py doctor --bundle /tmp/elden-tripleboot
python3 scripts/elden_multiboot.py inspect-boot /tmp/elden-tripleboot/boot-elden-multiboot-signed.img
cd /tmp/elden-tripleboot
qdl -n -s ufs <prog_firehose_ddr.elf> flash_gpt0_multiboot.xml flash_multiboot_esp_boot.xml
# Always flash GPT + payload in ONE qdl session (or pass -R on GPT first) so qdl never auto-resets out of 9008 mid-flash (Pitfall #78).
```

### Step 4 — Linux Partition & Boot-Guard Setup (When `linux` Is Selected)

1. Format `linux_rootfs` as `ext4` (`mkfs.ext4 -L linux_rootfs /dev/sda<N>`) and extract your `elden-linux` Debian/Ubuntu/Phosh arm64 rootfs (with locally extracted `adsp`/`cdsp`/`peach`/`bt`/`vpu35`/`novatek` firmware under `/lib/firmware`).
2. Run `sudo linux_kit/elden-linux-prepare-boot.sh <Image-EFI-STUB> <initrd.img> <sm8750-lenovo-elden.dtb>` to populate all 4 required files under `/boot/elden/`.
3. Build `tools/boot-switch/boot-switch.c` for `aarch64-linux-gnu`, install to `/usr/local/bin/boot-switch`, and run `sudo linux_kit/install-linux-boot-guard.sh` to enable `elden-linux-boot-healthy.service`.

### Step 5 — Recover Original Stock Android Kernel or Roll Back Completely

```bash
# Extract byte-exact original stock Android kernel from a Stage 0 hooked boot_a:
python3 scripts/elden_multiboot.py unhook-boot /tmp/elden-tripleboot/boot-elden-multiboot-signed.img -o /tmp/restored-android-Image

# 1-minute full hardware rollback to single-OS Stock Android:
scripts/restore_android_boot.sh \
  --boot-img <stock_boot_a.img> \
  --restore-gpt <stock_gpt_main0.bin> \
  --gpt-backup <stock_gpt_backup0.bin>
```

---

## 5. Developer Extension Workflow: Adding or Graduating an OS Target

Contributors extending `TB322FC` multi-OS support (for example, graduating `ipados` to Tier 1 or prototyping ACPI UEFI for `windows`) follow a strict 5-gate loop:

1. **Register contract in [`scripts/multiboot/os_catalog.py`](../scripts/multiboot/os_catalog.py)**: declare tier, partition names, canonical GPT Type GUID (never `EF00`), minimum GiB, prerequisites, and honest blockers.
2. **Add partition & menu generation in [`scripts/multiboot/gpt_planner.py`](../scripts/multiboot/gpt_planner.py) & [`scripts/multiboot/menu_builder.py`](../scripts/multiboot/menu_builder.py)**: prove zero overlap with `sda1..sda15`, `macos_esp >= 6,000,000`, `num_entries <= 32`, and safe `fallback_timeout <= 15`.
3. **Encode offline assertions in [`scripts/multiboot/doctor.py`](../scripts/multiboot/doctor.py) & [`tests/test_multiboot_toolkit.py`](../tests/test_multiboot_toolkit.py)**: include at least one negative counterexample test per safety invariant.
4. **Verify Windows / iPadOS Graduation Criteria**:
   - **iPadOS Tier 2 → Tier 1**: GPU GUI display publication, hardware-attenuated AW88461 speakers, `s2idle` wake, and partition-label-driven persistent Data (no hardcoded LBA) verified across 2 consecutive cold boots alongside macOS/Android.
   - **Windows Tier 3 → Tier 2**: ACPI-enabled SM8750 Project Mu / Silicium FD (`AcpiTableDxe` + `TB322FC` `DSDT`/`MADT`/`GTDT`/`FADT`), stable UFS+SMMU boot past WinPE into shell without PEP watchdog reset, and verified coexistence with `macos_esp`.
5. **Upstream Integration Checklist (Zero-Conflict Follow-Up)**:
   - Once concurrent workspace branches merge, two optional upstream alignments make single-OS and multi-OS tooling share 100% identical contracts:
     1. Update `scripts/elden_gpt_carve.py` so `sda18` `macos_nvram` writes `7E0056A9-C6BC-4A77-BDBA-D5535F1C827B` (`BOOT_GUARD_PART_TYPE`) instead of `0FC63DAF-...` (preserving backward compatibility for existing disks).
     2. Add the remaining 8 `[boot.stage0]` fields (`kernel_load`, `initrd_top`, `dtb_window`, `sdam_of_suffix`, `sdam_header_offset`, `sdam_header_value`, `charger_bootargs`, `recovery_bootargs`) to `boards/elden/board.toml` so upstream `tools/boot-hook.py` also consumes `boards/elden/board.toml` directly without defaults.
