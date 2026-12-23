<div align="center">

# Legion Y700 Gen 4 (`TB322FC` / `elden`) — Bare-Metal macOS 27.3

**No Streaming · No VM · Reversible Green-Lock Route — Native Bare-Metal macOS 27.3 on the Lenovo Legion Y700 Gen 4 (Snapdragon 8 Elite / SM8750P)**

[![License: BSD-2-Clause-Patent](https://img.shields.io/badge/License-BSD--2--Clause--Patent-blue.svg)](LICENSE)
[![macOS 27.3](https://img.shields.io/badge/macOS-27.3%20(26C62)-black.svg)](#hardware-status-matrix)
[![Device: TB322FC](https://img.shields.io/badge/Device-Lenovo%20Y700%20Gen%204%20(elden)-red.svg)](#hardware-status-matrix)
[![Safety Gate](https://img.shields.io/badge/Pre--Flash%20Gate-verify__release.py-brightgreen.svg)](#safety-engineering--pre-flash-gates)

[简体中文](README.md) | **English**

</div>

---

<p align="center">
  <img src="docs/images/desktop-showcase.png" width="88%" alt="Lenovo Legion Y700 Gen 4 running bare-metal macOS 27.3 in 3040x1904 landscape mode" />
</p>
<p align="center">
  <img src="docs/images/system-info.png" width="88%" alt="macOS System Information showing Lenovo Legion Y700 Gen 4 with Snapdragon 8 Elite, 14.94 GB RAM, Wi-Fi 6, and live 95% 15W PD battery telemetry" />
</p>
<p align="center"><sub>Lossless native <code>3040×1904</code> Retina framebuffer captures taken directly on-device via adapted <code>gop-shot</code> (not VNC, not a VM)</sub></p>

> [!IMPORTANT]
> **Source & Tooling Only**: This repository contains ONLY source patches, board definitions, SHA-256 firmware pins, pre-flash safety gates, and documentation.
> It distributes **NO Apple macOS binaries/images/KDKs** and **NO proprietary Lenovo or Qualcomm firmware blobs** (`.mbn`, `.elf`, `.bin`, `.img`). Users must extract stock firmware from their own device locally and build for personal use only.

---

## Highlights

- **True Bare-Metal macOS 27.3 (`26C62`)** on an 8.8-inch Snapdragon 8 Elite (`SM8750P`, 16 GB + 512 GB) tablet with **`15.96 s` kernel-to-Desktop cold boot (`WindowServer @ 9.95 s`, `32.3 s` full reboot to Wi-Fi Desktop — `22.3×` faster than early `-v` boot) & full SIP disabled (`0x86f`)**, **Adreno 830 Metal GPU acceleration**, **SM8750 Iris VPU 3.5 hardware video decode & encode (1,436 frames, zero drops)**, **native `0°` landscape `3040×1904 @ 120 Hz` (4.15 ms mean frame copy / 84 FPS peak) & Novatek NT36536 multi-touch (`v0.14.1` event-driven `displayUUID` + ~1–2 ms instant wake)**, **live USB-C xHCI Host handoff (+0.6 s dock / wireless mouse / card reader / external HDD + simultaneous `+3.06 A` short-edge fast charging + automatic return to `ERHAIDBG`)**, **Qualcomm WCN7851 Wi-Fi 6 (5 GHz WPA3-SAE + `awdl0`)**, **Qualcomm WCN7861 native Bluetooth 6.0 (verified headset pairing)**, **AW99706 12-bit hardware backlight dimming & zero-error sleep/wake**, **8.8" `85°C` thermal throttling**, **ADSP read-only Lenovo battery & dual-port WLS telemetry (`4.11 W` / ~6.5 h unplugged screen-on idle, `BatteryTimeouts=0`)**, **physical buttons + power-key sleep/1.1 ms wake**, **kernel virtual HID keyboard (zero-TCC) + 6-row Liquid Glass `EldenKeyboard`**, and **native `3040×1904` Retina framebuffer capture (`gop-shot`)**.
- **Locked-Bootloader ("Green Lock", `flash_locked=1`) Route 1 & Lossless Stock Recovery**: Strictly preserves AVB `rollback_index=0` / `flags=0` and **never writes** to protected LUN0 partitions `sda1..sda15`. Stock Android can be restored in seconds with byte-for-byte SHA-256 readback verification.
- **Safety-First Engineering**: Hard pre-flash gate (`verify_release.py`), linker-level hazard guard (`ELDEN_SAFETY_GUARD_V1`), permanent ban on mismatched board hazard drivers (`ErhaiPump`, `ErhaiAudio`, etc.), `qdl -n` dry-run checks, and automated offline + live USB self-checks (`tablet_selfcheck.py`).

---

## Hardware Status Matrix

> Verified `KNOWN_GOOD` milestone: `4d0e805d` (profile `gpu_touch_wifi_usb_s4b5g_elden_clean`, `15.96 s` kernel-to-Desktop cold boot / full SIP off `0x86f` / **native 16:10 Retina HiDPI + dual USB-C thermistors + zero unadapted camera/auto-OSK + full Lenovo Y700 Gen 4 identity + native `3040×1904 @ 60–165 Hz` seamless adaptive refresh + 4-way IMU auto-rotation & native ALS auto-brightness + `v0.14.1` Wi-Fi 5 GHz early roam & Metal Performance HUD + Finder native SMB + hardware Night Shift + `s2idle state=3` `CXSD 99.0% + DDR 99.0%` deep sleep** / full offline + live self-check + 43/43 CI regression & Docs-as-Code gate tests passing; full bring-up log in [docs/EXPERIMENTS.md](docs/EXPERIMENTS.md)).

| Subsystem | Status | Verified Details |
| --- | :---: | --- |
| **Green-Lock UEFI (`boot_a` GKI v4)** | ✅ Working | `rb=0`, `flags=0`, AOSP `testkey_rsa4096`; native `1904×3040`; volume keys remapped per `dtbo_51.dts` |
| **16 GB RAM & 8-Core SMP** | ✅ Working | Dynamic FDT memory map + `elden` reserved memory ([boards/elden/elden.dts](boards/elden/elden.dts)) |
| **UFS & APFS Root (`sda17..sda19`)** | ✅ Working | Carved cleanly at the tail of `userdata`; protected `sda1..sda15` completely untouched |
| **Adreno 830 Metal GPU (`Sm8750Gpu`)** | ✅ Working | Lenovo-signed `gen80000_zap.mbn` (`Elden Attestation CA1`); updated to **`v0.14.1` `NativeAdrenoMetal.bundle`** (`MTL_HUD_ENABLED=1` Metal Performance HUD) |
| **Multi-Touch (`ErhaiTouch` / NT36536)** | ✅ Working | SPI4 (`GPIO 48..51`), `IRQ=GPIO 162`, `RST=GPIO 98`; Lenovo `novatek_ts_csot_3k_fw.bin`; ported `v0.14.1` event-driven `TouchDisplaySync` + `reloadOnWake` alive check (**~1–2 ms** instant wake instead of 2.8 s reload) |
| **Native `0°` Landscape `60–165 Hz` Adaptive & HW Night Shift** | ✅ Working | Unified `172.87 MHz` pixel-clock porch switching (`60/90/120/144/165 Hz`, zero flicker) + lock-free `<10 ms` `Sm8750Dpu ↔ NativeGopDisplay` VSync resync + `elden-refreshd` & `EldenStatus v2.2` (idle `60 Hz` `3.02 W` / daily `90`/`120 Hz` / Low Power `60 Hz` / gaming whitelist `165 Hz` `158 FPS` peak / 5 manual presets); hardware `DSPP0+DSPP1` PCC **Night Shift** (persists across wake); includes `EldenVirtualKbdHID` + `tools/EldenKeyboard` v3.4 & `gop-shot` |
| **HW Video Decode & Encode (`Sm8750Video` / Iris VPU 3.5)** | ✅ Working | Lenovo `vpu35_4v.mbn` (`a4ffc2ce...`) in `/Library/Firmware/Sm8750Video-elden/`, on-demand `sm8750-video=6 sm8750-video-vt=1`; verified **1,436-frame HW decode + 1,434-frame HW encode** (`fault-bits=0`, auto `OPP 6→0` collapse) |
| **USB-C Host & Dual-Port Coexistence (`Sm8750XhciHost` / `Sm8750Dwc3`)** | ✅ Working | `sm8750-usb-cold-steps=0x15` + `sm8750-usb-smmu=2` shared 36-bit SMMU (`fault_bits=0`) + `v0.14.1` role-swap fix + dual-port UCSI `DrainOther`: long-edge switches into Apple xHCI in **+0.6 s** (OTG VBUS `5.9 V`), enumerating USB hub, wireless mouse, card reader & **external HDD**; simultaneous **`+3.06 A` short-edge fast charging** with zero disconnects; auto-returns to `ERHAIDBG1`/`ERHAIDBG3` + CDC-NCM on Mac replug (`3 to host, 3 to device, 0 failed`) |
| **Wi-Fi 6 (`Sm8750Wifi` / WCN7851 `peach`) & Finder SMB** | ✅ Working | 6 Lenovo `modem_a` firmware files + **11 TB322FC protocol patches** + **`WifiDp.h` `decodeLinkCookie()` OOB fix** + **`v0.14.1` 5 GHz strong-signal selection & `-75 dBm` early roam**; 5 GHz WPA3-SAE + `awdl0` verified (0% loss, 0 faults); built-in `com.apple.filesystems.smbfs (7.0)` for zero-flash Finder SMB |
| **8.8" Thermal (`Sm8750Thermal`)** | ✅ Working | Tuned passive trips for the 8.8" chassis (`cpuPassive=85°C/5°C`, `gpuPassive=85°C/5°C`, `xoPassive=52°C/56°C`), eliminating HW over-temp resets and holding steady `56–76°C` |
| **Battery, `s2idle state=3` Deep Sleep & Runtime (`ErhaiAdsp` + `ErhaiPower` + `Sm8750Dpu` + `sm8750-sleep`)** | ✅ Working | `adspslpi=0x03a80000` + **`-DELDEN_POWER_READONLY=1`** (zero charger `SET` writes, zero OPLUS vendor GETs, opt-in `erhai-ucsi-observe=1`); **`sm8750-cpuidle=2`** + **`sm8750-gpu-idle=2`** + **`Sm8750Dpu` `CSOT PP8807HB1-1` Dual-DSI 3-Trio C-PHY Depth 3 cold restore (`225 ms`)** + **`ErhaiTouch` cold-wake auto-reload (`2.31 s`)** + **full `s2idle state=3` (`gpu-suspend-rails=0`)**: unplugged sleep verified **`CXSD 99.0% + DDR 99.0% + APSS 99.9%`** residency (`4 mAh` total over `160.4 s` incl. wake surge, `< 0.39 W` upper bound), **`3.96 W` screen-on idle (`98 nits`, ~6.8 h)**, 19/19 peripherals healthy on wake, `BatteryErrors=0, BatteryTimeouts=0` |
| **Physical Buttons & Power-Key Sleep/Wake** | ✅ Working | Read-only SPMI polling (`Vol+`/`Vol-`/`Power` remapped for `elden`); supports power-key display sleep (`pmset displaysleepnow`) and **1.1 ms** wake |
| **Bluetooth 6.0 (`Sm8750Bluetooth` / WCN7861)** | ✅ Working | Brahma v2 8 Mbps UART14 + live H4 IBS `0xfd→0xfc` (`capturePeri=true`) + 6 `_BCM_ByteStreamEventParser` VSC shims; `State: On`, live BLE scan & headset pairing verified (`Redmi Buds 6`), 0 drops |
| **Backlight (`AW99706`)** | ✅ Working | I2C10 (`0x00888000`, `0x76`, `HWEN=GPIO 88`) 12-bit hardware dimming + writable register whitelist + awake floor clamp (`code=35`) + single clear-on-read wake retry (**0 errors across 11+ sleep/wake cycles**) |
| **IMU Auto-Rotation & ALS (`Sm8750Sensors`)** | ✅ Working | `ERHAI_BOARD=elden` build + Lenovo `json.lst` support in `SensorsLoad.c` + per-unit `EFI/DARWIN/erhai-sensors.pack` (`vendor_a` + read-only `persist` + `soc0`, 511 entries) + landscape-calibrated `mount_matrix = [[0,-1,0],[1,0,0],[0,0,-1]]`; exposes `icm4x6xa` (accel/gyro), `qmc6308` (mag), `eminent mn` (ALS/prox), live `IOHIDEventService` auto-brightness, 4-way `sm8750-rotate=2` auto-rotation & `EldenStatus v2.2` lock toggle |
| **Speakers / Charge Pump / Pogo** | 🔴 Banned | `ErhaiPump`, `ErhaiAudio`, `ErhaiAudioOutput`, `ErhaiPenCharger`, `ErhaiKeyboard` permanently blocked to protect hardware |

---

## Safety Engineering & Pre-Flash Gates

Every hard-won hardware lesson is codified into automated checks:

- **[config/elden_config.toml](config/elden_config.toml)** — Single source of truth for LUN0 protected LBA boundaries, whitelisted flash targets, AVB invariants, firmware SHA-256 pins, banned modules, and build profiles.
- **[scripts/builder/patch_collection_guard.py](scripts/builder/patch_collection_guard.py)** — Refuses to link if `ERHAI_BOARD=elden` omits `ELDEN_MODULES` or includes any banned hardware-hazard driver.
- **[scripts/verify_release.py](scripts/verify_release.py)** — Zero-dependency Python 3.11+ pre-flash gate that scans `BOOT.BIN`, `boot_a` AVB headers, and `qdl` XMLs in ~2 seconds and hard-blocks flashing on any violation (including `native-gop-display-builtin=0` with touch, `sm8750-usb-cold-steps` bit 1 `kStepRepeater`, short watchdog timers, leaked OnePlus firmware hashes, or protected LBA overlap).
- **[scripts/tablet_selfcheck.py](scripts/tablet_selfcheck.py)** — Automated offline pin verification + live USB `DBG3` health audit + `--rotate 90` / `--keep-awake` / `--sync` helpers.
- **[config/pitfall_registry.toml](config/pitfall_registry.toml)** & **[scripts/check_docs_and_pitfalls.py](scripts/check_docs_and_pitfalls.py)** — Executable Docs-as-Code gate mapping every documented pitfall to verified AST/patch/live guards, catching stale counts, broken links, version drift, or privacy leaks in CI.
- **[scripts/restore_android_boot.sh](scripts/restore_android_boot.sh)** — Restores stock `boot_a` (and optional validated LBA 0..5 LUN0 GPT metadata via `--restore-gpt`) with pre-flash AVB verification and post-flash byte-for-byte SHA-256 readback check.

---

## Quick Reproduction Overview

1. Clone upstream [`yzddmr6/onepluspad-2pro-macos`](https://github.com/yzddmr6/onepluspad-2pro-macos) at `v0.14.0` (`190aa67ffd30`), apply [patches/onepluspad-2pro-macos-v0.14.0-elden.patch](patches/onepluspad-2pro-macos-v0.14.0-elden.patch), and copy `boards/elden/` and `scripts/elden-sign-boot.py`.
2. Extract stock GPU, Novatek touch, 6 WCN7851 Wi-Fi, and Iris VPU 3.5 (`vpu35_4v.mbn`) firmware files from your own `TB322FC` `vendor_a` and `modem_a` partitions (WCN7861 Bluetooth firmware is read directly from `bluetooth_a`/`modem_a` at boot), then verify with:
   ```bash
   python3 scripts/check_firmware_pins.py --fw-root /path/to/your_extracted_fw --require-video
   ```
3. Build on your Linux host with `scripts/builder/elden-pack-boot.sh --profile gpu_touch_wifi_usb_s4b5g_elden_clean --rebuild-project`, validate via `scripts/verify_release.py`, and flash only `macos_esp` + `macos_nvram` via `scripts/flash_esp.sh`.
4. Read [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) and [docs/PITFALLS.md](docs/PITFALLS.md) for full details (including the TB322FC EDL 9008 key sequence: **power off completely, hold ONLY Vol+, plug long-edge USB-C for 3–5s**).

---

## Credits & Legal

Huge thanks to the upstream and community authors whose work made this possible:

- **[yzddmr6/onepluspad-2pro-macos](https://github.com/yzddmr6/onepluspad-2pro-macos)** (`v0.14.0`, `BSD-2-Clause-Patent`) — Core SM8750 macOS 27.3 drivers, kernel collection linker, and build tooling.
- **[xiaquwan1001/lenovo-legion-y700-gen4-tb322fc-elden-linux](https://github.com/xiaquwan1001/lenovo-legion-y700-gen4-tb322fc-elden-linux)** — Mainline Linux DTS and `TB322FC` hardware documentation.
- **[jerry-2009/UNIXNU_elden](https://github.com/jerry-2009/UNIXNU_elden)** — `elden` UniXNU board & WCN7851 Peach protocol reference.

See [LICENSE](LICENSE), [NOTICE](NOTICE), and [SECURITY.md](SECURITY.md) for full licensing, attribution, and hardware safety terms.
