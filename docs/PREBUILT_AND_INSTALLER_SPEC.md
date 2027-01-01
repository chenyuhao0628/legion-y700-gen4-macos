<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->

# Lenovo Legion Y700 Gen 4 (`TB322FC` / `elden`) — Zero-Linux Prebuilt & Installer Architecture Spec

- **Baseline Hardware & OS**: Lenovo Legion Y700 Gen 4 (`TB322FC` / `elden`, SM8750P, 16+512 & 12+256), macOS 27.3 (`26C62`), active release upstream `v1.0.0` (`4c19514f`, `v1.0.0-elden`; legacy `v0.17.0` `8ba1bacd`, `KNOWN_GOOD 9ad51f6b`), active profile `gpu_touch_wifi_usb_v017_dpuflip`.
- **Tracked Roadmap IDs**: `prebuilt_macos_assembly` (Plan A, `T1_near` / `P0`) & `on_device_installer_img` (Plan B, `T2_mid` / `P1`) in [`config/roadmap.toml`](../config/roadmap.toml).
- **Absolute Redlines Preserved**:
  - **Route 1 Locked-BL Green Boot**: Both Plan A and Plan B preserve locked Bootloader (`flash_locked=1`) on ZUXOS `1.5.10.096` (`rb=0`) and `1.1.11.073` (`rb=1738713600`, `--match-reference-rollback`) via AOSP `testkey` (`2597c218...`). Bootloader unlocking is optional, never mandatory.
  - **LUN0 Protected Partitions**: `sda1..sda15` (`LBA 6..5,972,391`) remain strictly read-only; all partitioning flows through [`scripts/elden_gpt_carve.py`](../scripts/elden_gpt_carve.py) (`24,576 B` primary GPT `LBA 0..5` only).
  - **Zero-Proprietary-Distribution Compliance**: GitHub Releases NEVER distribute Apple binaries (`desktop_collection.bin`, IPSW/DMG, `kernelcollection*.bin`, `BOOT.BIN`, `disk.img`, `*.trustcache`, Xcode SDK/KDK) or Lenovo/Qualcomm stock firmware (`.mbn`, `.elf`, `.bin`, compiled-in ACF register tables).

---

## 1. Root-Cause Diagnosis: Why Current First Install Requires x86_64 Linux + KVM

Today's source workflow ([`docs/FIRST_INSTALL.md`](FIRST_INSTALL.md)) couples two distinct phases on `x86_64` Linux:

1. **Compilation Phase** (`tools/build kernel|firmware|graphics|drivers`): Compiles XNU, 30+ unlinked kext `.o` objects, UEFI (`erhai-esp.fd`, `UniXNU.efi`, `esp-shim.bin`, `erhai-hw.dtb`), and TurnipMetal/userland inside a pinned `linux/amd64` Docker container requiring Xcode SDK + KDK + ~75 GiB disk.
2. **Assembly Phase** (`tools/build desktop` + `elden-pack-boot.sh` + `prepare_stage2b.py`):
   - **Already macOS-native**: Apple IPSW range fetch & `.aea` decryption (`apple_aea.py` already supports `liblzfse.dylib` on `darwin`), pure-Python kernelcollection linking (`collection.py`), `BOOT.BIN` packing (`boot-build-kc.py`, zero `dtc` needed once `erhai-hw.dtb` + `esp-shim.bin` are prebuilt), GPT carving (`elden_gpt_carve.py`), Stage 2B sparse + AVB signing (`prepare_stage2b.py` + `elden-sign-boot.py`), and release verification (`verify_release.py`).
   - **Sole Linux/KVM blocker**: `image/apfs_vm.py` boots a throwaway `qemu-system-x86_64` `/dev/kvm` guest with `linux-apfs-rw` (`apfs.ko`) only because Linux lacks native APFS support. macOS has native kernel APFS (`hdiutil` + `diskutil apfs`) and native `clang` (`macho-inventory`).

Separating **maintainer compilation** (compliance-gated Prebuilt archives) from **user-side assembly** eliminates Linux, Docker, KVM, Xcode, and KDK for end users without forcing an unstable macOS port of the entire upstream XNU/Mesa Docker toolchain.

---

## 2. Plan A (`prebuilt_macos_assembly`): Compliant Prebuilt Archives + macOS Native APFS Assembly

### 2.1 Architecture Overview

```text
Maintainer (Linux builder, once per release)
  └─ scripts/builder/elden-pack-prebuilt.py
       ├─ elden-prebuilt-boot.tar.zst       (erhai-esp.fd, UniXNU.efi, esp-shim.bin, erhai-hw.dtb, erhai-abl.dtb)
       ├─ elden-prebuilt-kernel.tar.zst     (kernel.macho + unlinked persistent .o/.json for active elden profile)
       ├─ elden-prebuilt-userland.tar.zst   (TurnipMetal.bundle, adreno-firmware, wifi/rotate/utilities — 0 vendor FW)
       ├─ prebuilt-manifest.json            (profile, upstream commit, component hashes, archive digests)
       └─ PREBUILT-SHA256SUMS               (mandatory compliance gate: 0 Apple files, 0 vendor FW, 0 host paths)

End User on macOS (Apple Silicon or Intel, no Linux/Docker/KVM/Xcode/KDK, locked BL preserved)
  ├─ Input 1: GitHub Release elden-prebuilt-*.tar.zst (~14-18 MiB)
  ├─ Input 2: 10 stock TB322FC firmware files extracted locally from own tablet (vendor_a + modem_a)
  ├─ Input 3: Apple CDN macOS 27.3 (26C62) IPSW members (fetched & SHA-256 verified locally)
  └─ scripts/elden-assemble-macos.py
       1. Hydrate & verify elden-prebuilt-* (compliance + SHA-256 gate) + verify 10 local firmware pins
       2. Fetch/decrypt Apple IPSW members + desktop_collection.bin (native liblzfse.dylib)
       3. Build disk.img (iBootSystemContainer + Container: System/Data Volume Group + Preboot + VM)
          using native macOS hdiutil + diskutil apfs + pure-Python Fletcher-64 UUID pinning
       4. Build project.img + DBRDISK1 scratch-project.img (userland + 10 local FW + display override)
       5. Run native macOS macho-inventory -> inventory.json + graphics.trustcache + apple.trustcache
       6. Link kernelcollection-elden.bin (pure Python collection.py) & pack BOOT.BIN + boot-elden-esp-raw.img
       7. Optionally chain scripts/prepare_stage2b.py + scripts/verify_release.py -> ready for 9008 qdl / OTA
```

### 2.2 Prerequisite A1 — Decouple `aw882xx_acf.bin` from Compile-Time Embedding

Audit of all 10 TB322FC vendor firmware files in [`config/elden_config.toml`](../config/elden_config.toml):
- **9 files already runtime-only** (loaded from `/Library/Firmware/` via `project.img`; source contains only sizes/SHA-256 pins): `gen80000_zap.mbn`, `vpu35_4v.mbn`, `novatek_ts_csot_3k_fw.bin`, and 6 WCN7851 Wi-Fi files.
- **1 file currently compile-time embedded**: `drivers/soc/audio/acf.py` parses `firmware/vendor/elden/audio/aw882xx_acf.bin` (1,792 B) into `AwProfile.h` (`elden_aw88461_profile[2][74]`, `LicenseRef-Lenovo-TB322FC-Stock`).

**Required refactor for 100% zero-vendor-firmware `elden-prebuilt-kernel.tar.zst`**:
1. Move ACF v1 directory parsing into pure portable C++ in `drivers/soc/audio/Aw88461Logic.h` (`parseAcfProfile(const uint8_t *buf, size_t len, RegPair out[2][74])`), enforcing identical magic (`0x0a15f908`), version (`1`), `aw88461` chip identity, sentinel `(0xff, 0)`, 74 pairs/channel, register range `0x03..0x6d`, `SYSCTRL=0xf240`, `SYSCTRL2=11`, and anti-burnout sanitization (`atten >= 53` with on-chip Hardware RMS AGC `HAGCE=1|RMSE=1`, or `>= 107` legacy open-loop).
2. Keep only the pinned 32-byte SHA-256 (`elden_aw88461_acf_digest_pin[32]`) and expected size (`1792`) in `Aw88461.cpp` (preserving `verify_release.py` binary marker parity).
3. Load `/Library/Firmware/EldenAudio/aw882xx_acf.bin` at runtime via kernel VFS (`vnode_open` / `vn_rdwr`, matching `Sm8750Video/VideoFirmware.h`) in `Aw88461::ampsProbe()` (which executes only after ADSP SPF readiness, well after `project.img` is mounted, and automatically retries on next open). Verify exact byte length + SHA-256 (`libkern/crypto/sha2.h`) before touching I2C.
4. Stage `Library/Firmware/EldenAudio/aw882xx_acf.bin` in `project.img` (`PROJECT_MOUNTS += "Library/Firmware/EldenAudio"`) and enforce it in `verify_release.py` and `elden-pack-boot.sh` (mirroring Pitfall #66 for `Sm8750Video-elden`).
5. Add ASan/UBSan host unit tests in `drivers/soc/audio/tests/aw88461_host.cpp` (valid ACF parse, corrupt magic/truncation/bad-channel/out-of-range reg/missing sentinel rejection) and verify on live TB322FC hardware (stereo playback + s2idle state=3 wake replay) before publishing any Release archive.

### 2.3 Deliverable A2 — Compliant Prebuilt Packer (`scripts/builder/elden-pack-prebuilt.py`)

The CLI, GUI and on-tablet updater share [wizard services](../scripts/elden_wizard/). Change mirror policy in `network.py`, release selection and cache updates in `releases.py`, and source preparation in `upstream.py`. The [patch series](../patches/v1.0.0-elden/series) maps each driver to its patch.

Before publishing a v1 bundle, run `python3 scripts/builder/elden-pack-prebuilt.py verify --dist <dir> --require-current-drivers` on the assembled assets. This checks the DP, display audio, BLE, Wi-Fi and AirLink objects even when only userland was replaced. Ordinary verification also supports older installations.

- Packs only active-profile `elden` open-source/self-built outputs from `$OUT` into deterministic `.tar.zst` archives (`uid=0, gid=0, mtime=0`).
- **Hard compliance scanner** (runs automatically before writing `PREBUILT-SHA256SUMS` and independently in unit tests):
  - Rejects all banned substrings (`kernelcollection`, `boot.bin`, `disk.img`, `trustcache`, `macosx`, `iphoneos`, `kdk`, `library/firmware/`, `firmware/vendor/`, `gen80000_`, `vpu35_4v`, `amss20`, `bdwlan`, `novatek_ts`, `aw882xx_acf`, `identity.bin`, `erhai-sensors.pack`) and banned suffixes (`.dmg`, `.ipsw`, `.pkg`, `.aea`, `.mbn`, `.mdt`, `.elf` outside approved `erhai-*` ELF/Mach-O).
  - Rejects banned OnePlus modules (`ErhaiPump`, `ErhaiPenCharger`, `ErhaiKeyboard`, `Aw88261.o`) and verifies `Aw88461.o` contains zero `elden_aw88461_profile` register table literals.
  - Scans all members for Apple compiler-rt markers (`libclang_rt.cc_kext`, `__llvm_prf_`) and personal host paths (`/Users/<user>/`, `/home/<user>/`).
  - Records exact `prebuilt-manifest.json` metadata (`profile`, `upstream_commit`, `elden_patch_sha256`, `board_sha256`, `firmware_pins`, `archives`).

### 2.4 Deliverable A3 — macOS Native APFS & `BOOT.BIN` Assembler (`scripts/elden-assemble-macos.py`)

Replaces `volumes.py` + `apfs_vm.py` + `trust_gate.py`'s Linux KVM guest on macOS while producing byte-contract-compatible artifacts:

1. **System Disk (`disk.img`, `disk.json`, `scratch-disk.img`)**:
   - Computes exact GPT geometry (`1 MiB` alignment, `1024 MiB` `Apple_APFS_ISC` + main `Apple_APFS` filling `--disk-size-mib`) identical to `image/system_disk.py::geometry()`.
   - Writes protective MBR + primary/backup GPT in pure Python (`system_disk.gpt()`).
   - Creates `iBootSystemContainer` (`1 GiB`) via `hdiutil attach -imagekey diskimage-class=CRawDiskImage` + `diskutil apfs create` + `diskutil apfs addVolume` (`xART` `-role X`, `Hardware` `-role H`), copies raw APFS into the ISC partition slice.
   - Copies Apple's decrypted `OS` raw APFS container into the main `Apple_APFS` partition, attaches, runs `diskutil apfs resizeContainer <mainRef> 0`, and adds:
     - `Data`: `diskutil apfs addVolume <mainRef> APFS Data -role D -groupWith <systemSlice>`
     - `Preboot`: `diskutil apfs addVolume <mainRef> APFS Preboot -role B`
     - `VM`: `diskutil apfs addVolume <mainRef> APFS VM -role V`
   - Populates `Data` (Apple `/System/Library/Templates/Data`, `/usr/share/firmlinks` dirs, localized User Template, `seed_settings.py` account/locale/loginwindow overlay, `/private/etc/rc.server`, `chown 501:20`) and `Preboot` (`Cryptexes/App` + `Cryptexes/OS` excluding `dyld_shared_cache_x86_64*` / `aot_shared_cache*`) directly on the native macOS APFS mounts (`sudo` for ownership preservation on `Data`).
   - Detaches cleanly, then runs a pure-Python **APFS Checkpoint UUID Pinner** (reusing `apfs-add-volumes.py` Fletcher-64 `checksum()`/`seal()`): pins the latest checkpoint's `APSB_UUID` (and `APSB_GROUP` on both `System` and `Data`) to the exact UUIDs required by XNU (`Data=8748FE31-7E7F-4BFA-A7E2-7A4F5E14D0F6`, `Preboot=owner-preboot-uuid`, `VM=94D9A681-30FD-4E05-A25B-CCC880E223F4`, `xART=BEAD0774-B5B1-4340-AA3E-281CFF2E0EF1`, `Hardware=309C890D-A9BD-4465-9741-9826BB6C3C70`), then validates with `fsck_apfs -n` and writes `disk.json` + `scratch-disk.img` (`DBRDISK1` empty seed).
   - Supports `--project-only` / cached `disk.img` reuse so subsequent kernel/driver/firmware updates take seconds without rebuilding the ~21 GiB system disk.
2. **Project Image (`project.img` + `DBRDISK1` `scratch-project.img`)**:
   - Creates a raw APFS image (e.g., `256 MiB`), formats as `Project`, writes `.project-mounts` + prebuilt userland + user's verified 10 local TB322FC firmware files (including `Library/Firmware/EldenAudio/aw882xx_acf.bin` and `Library/Firmware/Sm8750Video-elden/vpu35_4v.mbn`) + `display-override.plist` + `identity`, unmounts, pins `APSB_UUID = 5E1D2B7C-93A4-4F06-8C2E-6B0F4D9A71C3`, runs `fsck_apfs -n`, and packs via `packed_ramdisk.pack()`.
3. **TrustCache & Mach-O Inventory**:
   - Compiles `image/macho_inventory.c` natively with macOS `clang` (cached in work dir; zero Docker).
   - Mounts `OS`, `Preboot`, `Data`, `Project` read-only, runs native `macho-inventory`, normalizes mount prefixes to `/image/{OS,Preboot,Data,Project}/...`, and generates `root-inventory.json`, `inventory.json`, `apple.trustcache`, and `graphics.trustcache` using upstream `trust_gate.py` & `apple_trust.py`.
4. **Kernel Linking, `BOOT.BIN` & Stage 2B Packaging**:
   - Runs pure-Python `collection.py` (with `ERHAI_BOARD=elden`, `ELDEN_AUDIO_AW88461=1`, `ELDEN_MODULES=<profile>`) -> `kernelcollection-elden.bin`.
   - Runs `boot-build-kc.py` using prebuilt `erhai-esp.fd`, `esp-shim.bin`, `erhai-hw.dtb`, `erhai-abl.dtb` -> `BOOT.BIN` + `boot-elden-esp-raw.img` (no `dtc` or `clang` cross-compiler required).
   - Runs `verify_release.py` + optional `prepare_stage2b.py` (producing `esp.fat`, `macos_nvram.img`, `disk.sparse`, `disk-header.sparse`, and AVB green-locked `boot-elden-esp-signed.img`).

### 2.5 Plan A Safety Gates & Acceptance Criteria

- **Gate 1 (Compliance)**: `elden-pack-prebuilt.py --verify` & unit tests confirm zero Apple binaries, zero vendor firmware bytes, zero banned OnePlus modules, and zero personal paths across all archives.
- **Gate 2 (APFS Structural Parity)**: `fsck_apfs -n` passes on both `iBootSystemContainer` and `Container` inside macOS-built `disk.img` and on `project.img`; `disk.json` UUIDs, roles, Volume Group flags (`APFS_FEATURE_VOLGRP_SYSTEM_INO_SPACE`), and `DBRDISK1` headers match Linux-built expectations.
- **Gate 3 (Release & Pitfall Parity)**: macOS-assembled `BOOT.BIN` and Stage 2B XML pass `scripts/verify_release.py` (all 68+ pitfall guards, including Pitfall #46/#47/#66 and `EldenAudio` runtime ACF check).
- **Gate 4 (Real-Hardware Proof)**:
  - Runtime-ACF `Aw88461` `BOOT.BIN` verified live via `elden-ota` (stereo AW88461 playback + WCD9395 mic + s2idle state=3 wake replay + `33/33` live selfcheck).
  - macOS-assembled `BOOT.BIN` (`--project-only` against existing `disk.img` first, then full `disk.img` verification) boots cleanly on TB322FC with zero regressions.

### 2.6 Current Implementation Status (Plan A — **DONE & LIVE-VERIFIED, `KNOWN_GOOD f600f13c`**)

- **A1 (`Aw88461` runtime VFS ACF load)**: **DONE & LIVE-VERIFIED** (`z2` commit `31b603b`, synced to `patches/v0.15.0-elden/`). `aw88461_host.cpp` (ASan+UBSan) passed on synthetic + real 1,792 B `aw882xx_acf.bin`; locked Docker `ErhaiAudio` compiled cleanly with zero `elden_aw88461_profile` / zero `Aw88261.o`; verified on live TB322FC hardware (`f600f13c`, Exp `#118`) across boot + 42.82 s `s2idle state=3` wake replay (`SYSST=0211/0211`, `atten=110`, audible stereo chimes, `0` dropped/missing frames).
- **A2 (`scripts/builder/elden-pack-prebuilt.py`)**: **DONE & VERIFIED** on final `z2` `60485b8` outputs (`13,120,818 B` total across 3 deterministic `.tar.zst` archives: `boot` 318,778 B `19369f24...` + `kernel` 9,113,459 B `fe6539a7...` + `userland` 3,688,581 B `85d4d894...`; zero Apple files, zero vendor firmware, zero host paths) + unit tests in `tests/test_prebuilt_and_macos_assembly.py`.
- **A3 (`scripts/elden-assemble-macos.py`)**: **DONE & END-TO-END MACOS-VERIFIED** (28 s on Apple Silicon macOS with zero Linux/Docker/KVM/Xcode/KDK/`dtc`): hydrated 13.1 MB prebuilt archives, verified 13 firmware pins, built `fsck_apfs -n`-clean `project.img` + `DBRDISK1` + `disk-e2e.img` (16 KiB-aligned Fletcher-64 UUID/Role/VolumeGroup pinning), ran native macOS `clang` `macho-inventory` (`15,408/15,408` Mach-O slices, 0 missing), linked `kernelcollection-elden.bin`, packed `BOOT.BIN` + `boot-elden-esp-raw.img`, and passed `scripts/verify_release.py` (`PASS`).
- **A4 (`scripts/elden-assemble-linux.py`)**: **DONE** — zero-Docker / zero-Xcode / zero-KDK Linux prebuilt assembler for x86_64 Linux / cloud Linux / WSL2(KVM) users without a Mac. Hydrates the exact same compliance-audited `elden-prebuilt-*.tar.zst` archives, verifies 10 local TB322FC firmware files (with multi-ZUXOS 3-tier PIL + NT36536 dynamic header support), builds APFS volumes via upstream `apfs_vm.py` + `build_volumes.py` (KVM guest by default, optional `--apfs-prebuilt-dir` or root `--apfs-local`), compiles `macho-inventory` on the host, links `kernelcollection-persistent.bin` using `boards/elden/modules.toml` ordering, packs `BOOT.BIN` + Pitfall `#70` GKI v4 `boot-elden-esp-raw.img`, and runs `scripts/verify_release.py`.
- **Live Hardware Gate 4 (`f600f13c`, Exp `#118`)**: **PASS & PROMOTED TO `KNOWN_GOOD`**. Also caught and fixed Pitfall `#69` (`z2` `60485b8`): pure USB-C PD wall chargers (`provider=0, PD, partnerFlags=0`) now stay in Device mode (`sm8750-policy-usb-sleep-hold=No`), enabling 42.82 s `s2idle state=3` deep sleep (`cxsd 39.89 s`, `ddr 39.94 s`, `aborted=0`) while charging; live selfcheck `31 PASS / 0 FAIL` over Wi-Fi SSH. Prebuilt release archives are staged and ready to publish on GitHub Releases.

---

## 3. Plan B (`on_device_installer_img`): Y700 Gen 4 On-Device Linux RAM Installer (`installer.img`)

### 3.1 Goal & Dual-Mode Entry (Zero BL Unlock Required on `.096`/`.073`)

Port upstream `tools/installer-build` + `tools/build-support/tablet.py` + `tools/installer/` to `TB322FC` so **Windows, macOS, and Linux** users can install or update macOS directly on the tablet without PC-side compilation or APFS assembly:

- **Route 1 (Locked Bootloader / Verified Green on `.096` or `.073`)**:
  1. Host runs read-only 9008 backup of `gpt_main0.bin`, `gpt_backup0.bin`, and stock `boot_a.img` (mandatory rescue kit).
  2. Host signs the `96 MiB` `elden-installer.img` with AOSP `testkey` via `scripts/elden-sign-boot.py sign --reference <stock_boot_a.img>` (inheriting `props` and `rollback_index`; embeds stock `boot_a` AVB metadata into initramfs/ESP staging so the tablet can AVB-sign the final macOS `boot_a`).
  3. Host flashes signed `elden-installer.img` to `boot_a` via 6-second 9008 (`qdl` / QFIL); tablet boots directly into the touch installer UI.
- **Route 2 (Unlocked Bootloader, e.g. `.073`)**:
  - Single zero-write host command `fastboot boot elden-installer.img` (identical to OnePlus UX).

### 3.2 On-Tablet Pipeline & TB322FC-Specific Hardening

In [scripts/installer](../scripts/installer/), the setup server and installation engine share `elden_install_layout.py` for sizes and menu recovery, `elden_boot_source.py` for slot and boot selection, `elden_firmware.py` for firmware staging and `elden_clock.py` for time synchronization. The image builder stages these modules together.

1. **Kernel & 96 MiB Budget**: Minimal SM8750P arm64 mainline kernel + `elden` DTB from `refs/elden-linux` supporting CSOT 3K panel (`1904×3040` simpledrm/MSM), NT36536 touch, WCN7851 Wi-Fi, UFS 4.1, and battery/charger telemetry, plus matching arm64 `apfs.ko` + static `mkapfs`/`apfsck`/`macho-inventory` + Python 3.12 + `erhai-installer-ui`, strictly bounded to `< 92 MiB` so AVB v1.0 footer fits within `96 MiB` (`100,663,296 B`).
2. **Automatic Read-Only Stock Firmware Extraction**: Instead of manual PC extraction, the on-tablet installer mounts `vendor_a` and `modem_a` **strictly read-only**, reads all 10 TB322FC firmware files (including `aw882xx_acf.bin`), verifies every SHA-256 against [`config/elden_config.toml`](../config/elden_config.toml) (rejecting banned OnePlus hashes), and stages them into `project.img`.
3. **Protected LUN0 GPT Carving**: Replaces upstream OnePlus layout logic with [`scripts/elden_gpt_carve.py`](../scripts/elden_gpt_carve.py) invariants — asserts `sda1..sda15` (`LBA 6..5,972,391`) byte-for-byte identity against `boards/elden/board.toml`, supports both 512 GB (`447.74 GiB`) and 256 GB (`209.40 GiB`), and writes `macos_esp` only at `LBA >= 6,000,000`.
4. **In-Place Assembly & Signed Final `boot_a` Switchover**:
   - Downloads Apple IPSW + `elden-prebuilt-*.tar.zst` (pinned by `/opt/erhai/prebuilt.sha256` embedded inside `elden-installer.img`) over Wi-Fi.
   - Assembles `macos` APFS store in-place (`system_disk.assemble` -> `finish()`), links `kernelcollection-elden.bin`, packs `BOOT.BIN` + `boot-elden-esp-raw.img`, and writes `macos_esp` + `macos_nvram`.
   - Signs final `boot_a` on-tablet with AOSP `testkey` (matching device's reference `props` and `rollback_index`), runs `elden-sign-boot.py verify` + full-partition readback verification, and reboots into macOS.
   - Failure recovery: `macos_esp` records resumable `state.json`; on locked BL, host 9008 `restore_android_boot.sh` restores stock `boot_a` + `gpt_main0.bin` at any point.

### 3.3 Plan B Safety Gates & Acceptance Criteria

- Hard assertion in installer before any UFS write: battery ≥ 50% (or charger attached), `sda1..sda15` byte-exact match, zero writes to `vendor_a`/`modem_a`/`vbmeta_a`/`xbl`/`abl`, and full readback verification of `boot_a` AVB signature before reboot.
- End-to-end smoke test under `qemu-user` (`aarch64`) + real-hardware cold-boot verification of `elden-installer.img` display, touch, Wi-Fi, read-only firmware extraction, and clean resume/abort recovery.

### 3.4 Current Implementation Status (Plan B — **B1–B5 Live Hardware UI/HW Verified & E2E Engine Complete, Exp `#119`**)

- **B1 (`scripts/installer/elden_fw_extract.py`)**: **DONE & LIVE-HARDWARE VERIFIED** on TB322FC (`RO=1`): `PASS ✅ Extracted 14/14 TB322FC firmware files (adsp=60)` (exact SHA-256 matches on GPU ZAP/GMU, Iris VPU35 `vpu35_4v.mbn`, AW88461 `aw882xx_acf.bin`, NT36536 `novatek_ts_csot_3k_fw.bin`, and all 7 WCN7851 `PEACH/hw2.0` files incl. `tmel.bin`), with hard OnePlus hash bans.
- **B2 (`scripts/elden-installer-prep.py`, `scripts/installer/{elden_tablet_install,elden_on_device_engine,elden_setup_server}.py`)**: **DONE & DE-MOCKED E2E-TESTED** (`tests/test_on_device_installer.py`: 8/8 tests PASS, zero firmware mocking).
  - Enforces **GKI v4** (`header_version=4, header_size=1584, ramdisk_size=0`, ARM64 `ARMd` magic, Pitfall `#70`) + elden ramoops `0xC2000000` verification (Pitfall `#71`).
  - Complete end-to-end on-device install orchestrator (`elden_on_device_engine.py`) covering `update`, `reinstall-macos`, and `install` modes with full real-user compatibility hardening (Issues `#1`/`#4`/`#8`/`#9`):
    - **Dynamic Release `PREBUILT-SHA256SUMS` refresh** with `prebuilt-manifest.json` cross-check and fail-closed `verify_prebuilt_dist()` audit (hotfix releases never brick older `elden-installer.img`).
    - **Multi-ZUXOS firmware resolution (`resolve_tb322fc_firmware`)**: unconditionally blocks OnePlus banned hashes (and OnePlus `amss20.bin` byte size), matches registered `.096` / `.063` / `.096_ST_260201` pins, and automatically accepts future unlisted Lenovo `gen80000_zap.mbn` / `vpu35_4v.mbn` via 3-tier PIL ELF certificate-chain verification (`Elden Attestation CA1` + `Elden Root CA1`, hardware-verified by QTEE PAS at runtime), allows non-banned ZUXOS OTA touch/Wi-Fi hashes with warnings, and auto-fetches SHA-256-pinned Adreno microcode (`gen80000_sqe.fw`/`gen80000_aqe.fw`, plus `gen80000_gmu.bin` fallback) from upstream public raw URL at install time (keeping `0` proprietary firmware inside `elden-installer.img`).
    - **Ext4 scratch filesystem on `macos` (`sda19`) tail** matching upstream `tablet.py::assemble()` so 12 GB + 256 GB and 16 GB + 512 GB tablets never OOM `tmpfs` during ~23 GiB Apple IPSW/OS assembly.
    - **Dynamic A/B slot (`_a`/`_b`) detection** from `androidboot.slot_suffix` across `/init` (`elden_fw_extract.py --slot`) and `elden_on_device_engine.py` (`boot_{slot}`).
    - **Dual-route Bootloader support**: Route 1 locked BL signs with public AOSP `testkey` inheriting `.096` (`rb=0`) / `.073` (`rb=1738713600`) props & rollback_index (and points `.259`/`.358` locked-BL users to `scripts/elden_resign_testkey_chain.py`); Route 2 unlocked BL (`orange`/`flash.locked=0`) backs up OEM-key stock `boot_{slot}` as `boot_oem_orig.img` and writes a Pitfall `#70`/`#71`-verified 96 MiB GKI v4 image cleanly.
- **B3 (Single-Payload GKI v4 Linux `7.4-rc6-elden-inst` Kernel + Embedded DTB & Initramfs + 6 `.ko` Modules)**: **DONE & LIVE-BOOT VERIFIED** on locked-BL TB322FC. Built from `linux-7.4-rc6` + all 16 `replay-20261210-74` patches + `arch/arm64/kernel/elden_dtb.S` + `elden_merge_abl_into_builtin_dtb()` (embeds `sm8750-lenovo-elden.dtb`, copies live ABL `/memory` & `/chosen/bootargs`, sets `CONFIG_DRM_MSM_DP=n`/`CONFIG_FB_EFI=n` for `0.557 s` `/dev/dri/card0` bring-up) + `CONFIG_INITRAMFS_SOURCE="/work/initramfs.cpio.xz"` (~`67.7 MiB` raw, ~`28.3 MiB` free inside `96 MiB` `boot_a`), plus 6 stripped `.ko` modules (`apfs.ko`, `ath12k.ko`, `ath12k_wifi7.ko`, `novatek-nvt36xxx-spi.ko`, `pci-pwrctrl-pwrseq.ko`, `socinfo.ko`).
- **B4 (`scripts/builder/elden-installer-build.py` + Purpose-Built FreeType 2 `scripts/builder/elden-ui/`)**: **DONE, COMPLIANCE-AUDITED, QEMU-VERIFIED & AVB-VERIFIED**:
  - Real **FreeType 2** (`libfreetype6` 2.13.2, 2048-glyph cache, `16 MiB` LVGL cache, 960-line partial buffer, `VSYNC=0`, CPU `performance` governor) purpose-built for 8.8" `3040×1904` with 1-tap `180°` display+touch rotation, persistent top bar (`Wi-Fi/battery pill`, `EN/中文`, `Reboot`, `Poweroff`), non-blocking async Wi-Fi pre-warm/scan/connect, and zero-dead-end `Back` navigation.
  - Stages pure-Python ASN.1 DER verified public AOSP `testkey` (`SHA-1 2597c218...`) at `/opt/erhai/keys/aosp_testkey_rsa4096.pem` for standalone Route 1 locked-BL signing while keeping `0` proprietary firmware, `0` Apple binaries, and `0` personal paths.
  - Passes `llvm-readelf -ldW` ELF audit, QEMU `aarch64` smoke (`busybox`, `sgdisk`, `mkfs.fat`, `mke2fs`, `wpa_supplicant`, `mkapfs`, `apfsck`, `macho-inventory`, `python3.12` + `AESGCM` + `liblzfse.so.1` + `elden_on_device_engine --self-test` + `elden_setup_server --self-test`, and 6 visually verified `3040×1904` FreeType 2 PNG screens), `elden-sign-boot.py verify`, `verify_release.py`, and `qdl -n`.
- **B5 (Live Non-Destructive Hardware Boot & UI Verification — Exp `#119`)**: **PASS ON REAL LOCKED-BL TB322FC** (LUN4 `boot_a` only, `3.2 s` flash, LUN0 `RO=1` untouched). Cold-booted in `16.48 s` to `drm_msm` 3K display + `aw99706` (`2600/4095`), CPU `3.53/4.09 GHz`, `14/14` RO stock FW extraction (`adsp=60`), all 6 `.ko` modules, live `100%` battery, `ath12k` Wi-Fi 7 scan, USB Gadget ACM, and user-approved crisp FreeType 2 UI/layout/touch/rotation; cleanly restored `KNOWN_GOOD` macOS `boot_a` in `3.2 s`.
- **Pre-Release Closure Checklist for Publishing `elden-installer-gki-v4.img` on GitHub Releases**:
  - [x] Code hardening aligned with `v0.17.0-elden-toolkit5.3` (Pitfall `#76` + `#77`): `oplus_touch_fw_sha256_banned` + Pitfall `#76` NT36536 header validation, `boards/elden/modules.toml` link ordering, conditional `--dtb erhai-abl.dtb`, `Path` `recipe['base']` fix for `build_volumes.overlay()`, 1 TB SKU split in `userdata_gib_for_layout()`, `DEFAULT_RELEASE_URL` / `--version` bumped to `v0.17.0-elden-toolkit5.3`, and direct `--gki-v4-image` GKI v4 packing in `elden-installer-build.py`.
  - [x] Rebuild `elden-installer-gki-v4.img` on `z2` against `v0.17.0-elden-toolkit5.5` `PREBUILT-SHA256SUMS` & updated `/opt/erhai/elden/` scripts (incl. Pitfall `#78` `installer_session_hold`, Pitfall `#79` `no-effaceable-storage = 1`, Pitfall `#80/#81` PR #12 drivers, Pitfall `#82` `elden_sensor_pack.py` auto-extraction, Pitfall `#83` multi-display/initial-rotation, and Pitfall `#84` AW86937 lock-safe wake recovery; `71,168,000 B`, `29,495,296 B` free in 96 MiB, `sha256=acb6064e330c...`, compliance + ELF + QEMU aarch64 6-screen UI + GKI v4 inspection PASS).
  - [x] Toolkit 5.6 beta (`a88321bff42528e0018a0caa3fe27292242857e21d078e408db7ca64215eab83`). Verified ARM64 startup under QEMU and all three assembly entry points extracted from the final image. Replayed the update with cached system, project and inventory data through kernel linking, boot package checks and version recording.
  - [ ] Execute live on-device end-to-end transaction verification (non-destructive `update` mode on current tablet or destructive clean-tablet `install` soak) before attaching `elden-installer-gki-v4.img` to a stable GitHub Release.
