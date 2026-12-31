<div align="center">

# Native macOS on Lenovo Legion Y700 Gen 4

**Full desktop-class macOS 27.3 in an 8.8-inch pocketable gaming tablet**

Not a VM, not remote desktop, and not an emulator — native macOS 27.3 runs directly on the Lenovo Legion Y700 Gen 4 (`TB322FC`, Snapdragon 8 Elite) bare-metal hardware.

**No Bootloader Unlock Needed · Keeps Stock Green Lock · Multi-ZUXOS Ready · Lossless Return to Android**

[中文](README.md) · [Highlights](#why-run-it) · [Feature Matrix](#support-status-by-module) · [Companion Tools](#companion-desktop-tools) · [Get Started](#how-to-get-started) · [First-Time Install](docs/FIRST_INSTALL.md) · [Multi-OS](docs/MULTI_OS_COEXISTENCE_SPEC.md) · [Gen 2 / 3 / 5](#other-y700-generations) · [Spec Board](https://github.com/users/chenyuhao0628/projects/1) · [Releases](https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases) · [Troubleshooting](docs/TROUBLESHOOTING.md) · [QQ Group: 1139398175](#community--credits)

<table>
  <tr>
    <td align="center" width="58%">
      <img src="docs/images/hero-handheld-landscape.webp" alt="Lenovo Legion Y700 Gen 4 running native macOS 27.3 in landscape" width="100%" /><br/>
      <b>Landscape Desktop (3040×1904 · 60–165Hz)</b><br/>
      <sub>Real native framebuffer capture · <a href="docs/images/desktop-showcase.png">Original PNG</a></sub>
    </td>
    <td align="center" width="42%">
      <img src="docs/images/hero-handheld-portrait.webp" alt="Lenovo Legion Y700 Gen 4 portrait mode with liquid-glass keyboard" width="100%" /><br/>
      <b>Portrait Handheld (Direct Touch · Liquid-Glass Keyboard)</b><br/>
      <sub>Real native framebuffer capture · <a href="docs/images/portrait-keyboard.png">Original PNG</a></sub>
    </td>
  </tr>
</table>

<p>
  <img src="docs/images/about-system-settings.webp" alt="macOS About This Mac screenshot on Lenovo Legion Y700 Gen 4" width="88%" /><br/>
  <sub><b>System Settings → About (real device capture)</b>: Lenovo Legion Y700 Gen 4 · Snapdragon 8 Elite · macOS 27.3 · Latest release <code>v1.0.6-elden</code> (baseline <code>b80c3c3f</code>)</sub>
</p>

</div>

---

## Why Run It?

- **True Native Performance**: macOS XNU runs directly on all 8 Snapdragon 8 Elite cores with Adreno 830 Metal 4 GPU acceleration — snappy for coding, browsing, and 4K media.
- **Works Across ZUXOS Versions & Storage SKUs, Keeping Green Lock**: Automatically recognizes genuine Lenovo firmware across ZUXOS updates, supports **12+256 / 16+512 / 16+1TB**, **Slot A / B**, and both **Locked BL (Green Boot)** and **Unlocked BL** setups — and restores stock Android losslessly anytime.
- **Handheld on the Go, Dual-Display at Your Desk**: 8.8-inch 3K 165Hz Retina touchscreen with native 5-step refresh switching, fixed-Hz sync, and tear-free scaling (including 250% HiDPI) — or plug one USB-C cable into the long-edge port for 2K 60Hz dual-display desktop mode with automatic mode-switch rollback protection.
- **Great Without Any Peripherals**: Direct multi-touch, a 6-row liquid-glass on-screen keyboard (auto-hides with physical keyboards; Chromium/Electron/Spotlight focus ready), Bluetooth-free AP501U stylus support, touch PIN lockscreen, autofocus dual cameras, stereo speakers, dual mics, linear haptics, and a rear flashlight.
- **16-Second Cold Boot, Screen-Off Background Work & Deep Sleep**: Independent display-off, lock, and sleep policies per power source (with audio/file-transfer keep-running holds, quick-wake, and touch-unlock after auto-sleep), 68W dual-port charging, and menu-bar 80% / bypass power control.
- **Easy Setup & Cable-Free Updates**: Assemble locally on a Mac with zero Linux/Docker/KVM using our open-source prebuilt bundles, enjoy multi-OS coexistence, and update right on the tablet with automatic rollback protection.

---

## Support Status (By Module)

✅ Supported　🟡 Partial / Ongoing　❌ Not Supported

### System & Performance

| Status | Module | Details |
| :---: | --- | --- |
| ✅ | **macOS System** | Native macOS 27.3 (26C62), ~16 s cold boot straight to desktop; runs native arm64 & ad-hoc signed apps |
| ✅ | **CPU & Memory** | All 8 Snapdragon 8 Elite cores active; 12 GB / 16 GB RAM detected dynamically at boot |
| ✅ | **Internal Storage** | Full-speed UFS 4.1 persistent storage; supports 12+256 / 16+512 / 16+1TB and custom partition sizes |
| ✅ | **Multi-OS & A/B Slots** | Coexists with Android and Mainline Linux; supports tablets booted on either Slot A or Slot B |
| ✅ | **Locked BL & Restore** | Keeps factory green lock (zero-downgrade re-sign for `.259`/`.358`) and also supports Unlocked BL; one-command lossless Android restore |
| ✅ | **On-Device Updates** | Cable-free updates right inside macOS with automatic rollback to the previous working build on failure |
| ✅ | **Device Identity & AirDrop** | Per-device identity with two-way AirDrop to nearby Macs and iPhones (set visibility to Everyone) |
| ❌ | **Limitations** | macOS OTA system updates, FileVault, and x86/Rosetta apps are not supported (arm64 only) |

### Display & Input

| Status | Module | Details |
| :---: | --- | --- |
| ✅ | **3K 165Hz Panel** | Native `3040×1904` 16:10 Retina display, **native System Settings 60 / 90 / 120 / 144 / 165Hz switching**, persistent fixed-Hz sync, tear-free scaling (incl. 250% HiDPI) & ghost-free cursor |
| ✅ | **Metal 4 Graphics** | Native Adreno 830 **Metal 4** GPU acceleration with crash-quarantined shader warmup for smooth desktop animations and graphics apps |
| ✅ | **Brightness, Night Shift & Rotation** | Brightness control, auto-brightness, fail-open independent panel blanking, hardware Night Shift, smart power-saving VRR & 4-way auto-rotation |
| ✅ | **Touchscreen & On-Screen Keyboard** | Fast direct multi-touch with palm rejection & instant wake, paired with **EldenKeyboard `v3.4`** 6-row liquid-glass keyboard (auto-hides with physical keyboards; Chromium/Electron/Spotlight ready) |
| ✅ | **Active Stylus** | Lenovo **AP501U** stylus support (Bluetooth-free, with pressure and tilt) |
| ✅ | **External 2K Display** | Single-cable USB-C monitor or dock on the long-edge port for 2K 60Hz dual-display extension & external audio, with automatic rollback on failed mode switches and built-in touch isolation |

### Network & Peripherals

| Status | Module | Details |
| :---: | --- | --- |
| ✅ | **Wi-Fi 6** | System menu 5 GHz Open / WPA2 / WPA3 connections with automatic reconnect after sleep |
| ✅ | **Bluetooth 6** | Classic & BLE audio, keyboards, and mice with persistent pairing across reboots |
| ✅ | **USB-C Hubs & Debugging** | Long-edge supports hubs, drives, Ethernet & host debugging; DP-only cables automatically yield USB host to the short-edge port, alongside USB 2.0 peripherals + long-edge PD charging |
| 🟡 | **Built-in microSD Reader** | Both dpuflip profiles enable writes by default (`elden-sdhc=2`). Small files passed on one exFAT card under v0.17.0. Hardware validation on v1.0.0 is pending. [Writes may be lost](config/roadmap.toml). Back up your data and eject the card before removal. For read-only access, set `elden-sdhc=1` in your [build profile](config/elden_config.toml), rebuild, install and reboot. |

### Power & Sleep

| Status | Module | Details |
| :---: | --- | --- |
| ✅ | **Battery & 68W Dual-Port Charging** | Live dual-port wattage & temperature; either port supports 68W PD/PPS (~50W into battery); note: long-edge PC + short-edge PD is ADSP long-edge-priority limited ([details](docs/TROUBLESHOOTING.md#dual-usbc-charging)) |
| ✅ | **Battery Care & Bypass Power** | Menu bar toggle for **80% / 40–60% charge limits & bypass charging**, plus one-click firmware charge-limit unlock |
| ✅ | **Display Off, Lock & Deep Sleep** | Separate battery/AC power-key policies, timed sleep, quick-wake, and touch-unlock after auto-sleep; screen-off background keep-running for audio/transfers, ~3% overnight deep sleep |
| ✅ | **Low Power Mode & Thermals** | Native Low Power Mode plus hardware thermal monitoring and automatic overheat protection |

### Audio, Video, Camera & Haptics

| Status | Module | Details |
| :---: | --- | --- |
| ✅ | **Stereo Speakers & Dual Mics** | Dual stereo speakers + dual microphones with clean post-wake audio replay |
| ✅ | **4K Hardware Video** | Hardware 4K 10-bit HEVC decode and encode for smooth local and web playback |
| ✅ | **Front & Rear Cameras** | Front (8MP) & rear (12.5MP, autofocus + color calibration) exposed as native system cameras for FaceTime & browsers |
| ✅ | **Linear Haptics & Flashlight** | Dual X-axis linear motor haptics and a 4-level rear flashlight from the menu bar |

---

## Companion Desktop Tools

On existing installations, download **EldenToolbox** from the [latest release](https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases/latest). Open **组件与自启** → **一键对齐** to update installed tools, then check for system updates. Fresh installs include the toolbox.

Choose the [official mirror](https://elden.0v0.live/download) or GitHub under **更新下载源** in the toolbox or EldenStatus.

- **EldenStatus** ([tools/EldenStatus](tools/EldenStatus)): Menu bar control center for 60–165Hz refresh rate, separate battery/AC display & sleep policies, touchpad mode, 80%/bypass charging, firmware charge-limit unlock, 4-level flashlight, rotation lock, live dual-port wattage & temperature, and a default-off experimental NPU toggle.
- **EldenPower** ([tools/EldenPower](tools/EldenPower)): Standalone power and frequency tuner — custom CPU cluster caps/fixed clocks, GPU ceiling and boost policy, optionally taking over power control from `elden-refreshd`.
- **EldenKeyboard `v3.4`** ([tools/EldenKeyboard](tools/EldenKeyboard)): 6-row liquid-glass keyboard tuned for 8.8-inch screens (auto-hides when a physical keyboard is attached; Chromium/Electron/Spotlight focus support).
- **EldenOta** ([tools/EldenOta](tools/EldenOta)): Safe on-device updater & automatic rollback — no 9008 cable needed for daily updates.
- **EldenPowerKeySleep** ([tools/EldenPowerKeySleep](tools/EldenPowerKeySleep)): Keeps physical power-button screen-off and instant lock working even while docked or with system sleep disabled.
- **EldenUnlock** ([tools/EldenUnlock](tools/EldenUnlock)) & **EldenHaptics** ([tools/EldenHaptics](tools/EldenHaptics)): Touch-friendly PIN/pattern lockscreen and dual linear-motor haptics utility.

Source builds of EldenKeyboard and [EldenVoice](tools/EldenVoice) support [TinyASR offline dictation](tools/TinyASR), with Chinese and English recommended.

---

## What You'll Need

- A **Lenovo Legion Y700 Gen 4 (`TB322FC`)** and a data-capable USB-C cable;
- A computer (**both Mac and Linux / WSL2(KVM) users can assemble directly from our prebuilt bundle with zero Docker / Xcode / KDK or kernel compilation**; Windows users can also use WSL2(KVM) / a Linux VM or the upcoming on-device installer);
- **Storage, A/B Slots & ZUXOS Versions (De-Hardcoded)**:
  - **12+256 / 16+512 / 16+1TB & Slot A/B**: The 15 protected system partitions are identical across SKUs — `scripts/elden_gpt_carve.py` automatically carves 1 TB (~924 GiB), 512 GB (447.74 GiB), or 256 GB (209.40 GiB) layouts, and Slot B devices are supported via `--slot b --gpt4 <stock-gpt_main4.bin>`.
  - **Automatic Multi-ZUXOS Recognition**: Genuine Lenovo firmware extracted from your own Y700 Gen 4 is recognized automatically via the Lenovo certificate chain across ZUXOS updates. On newer OEM-signed builds (`.259` / `.358`), **zero-downgrade LUN4 re-signing** is recommended over full ROM downgrades (see [First-Time Install](docs/FIRST_INSTALL.md) and [Troubleshooting](docs/TROUBLESHOOTING.md#avb-rollback-index)), alongside full Unlocked-BL support.
- Back up your factory `boot_a` (or `boot_b`), `vbmeta_a`, and LUN0 partition table before starting, and keep battery ≥ 50% when flashing.

---

## How to Get Started

### Option 1 (Recommended · Graphical Step-by-Step Wizard)

- **Cross-Platform GUI**: Double-click **[`Elden一键向导.command`](Elden一键向导.command)** (macOS), **[`Elden一键向导.bat`](Elden一键向导.bat)** (Windows), or run `python3 elden_gui.py` (`--cli` for terminal). Bundles the public AOSP green-boot testkey (`keys/aosp_testkey_rsa4096.pem`), live 9008 detection, native file pickers, storage ratio sliders, mirror speed test, OTA updates, and 1-minute Android restore.
- **Fastest Route (Win / Mac / Linux)**: Pick **On-Device 3K Touch Installer (~6 s flash)** in Step 1 to skip WSL2 and manual firmware extraction, then pick single/dual/triple-OS and custom storage splits directly on the tablet screen.

### Option 2: Let an AI Assistant Guide You

Using **Claude Code / Cursor / Codex / Antigravity / Gemini CLI**? Point it to [`docs/AI_AGENT_PLAYBOOK.md`](docs/AI_AGENT_PLAYBOOK.md) with this prompt:

```text
Help me install or update native macOS (v1.0.6-elden / b80c3c3f) on my Lenovo Legion Y700 Gen 4 (TB322FC / elden) following https://github.com/chenyuhao0628/legion-y700-gen4-macos/blob/main/docs/AI_AGENT_PLAYBOOK.md.
Run read-only checks and 9008 backup first; confirm my SKU, A/B slot, Bootloader state (Locked BL / .259-.358 LUN4 re-sign / Unlocked BL), and single vs multi-OS choice, then guide me through `python3 elden.py` while strictly protecting LUN0 sda1..sda15.
```

### Option 3: DIY Prebuilt Assembly / Source Build CLI

> **First-Time Installers Read First**: Stock LUN0 only has `sda1..sda16` — **never run `scripts/flash_esp.sh` before carving `sda17..sda19`**. Follow **[`docs/FIRST_INSTALL.md`](docs/FIRST_INSTALL.md)** (`scripts/elden_gpt_carve.py` + `scripts/prepare_stage2b.py`) for initial install; Step 3 below is for updates on an already-partitioned tablet.

<details>
<summary><b>Expand manual assembly / source build, flash, and lossless Android restore commands</b></summary>

1. **Inspect & verify your locally extracted stock firmware** (from your tablet's `vendor_a` and `modem_a`; unlisted Lenovo ZUXOS batches auto-verify via cert chain):
   ```bash
   python3 scripts/elden-sign-boot.py inspect <stock-boot-img>
   python3 scripts/check_firmware_pins.py --fw-root <local-fw-dir> --require-video --require-audio
   ```
2. **Build / Assemble `BOOT.BIN` (choose one)**:
   - **Path A1 (macOS · Zero-Linux native assembly using Releases `v1.0.6-elden` prebuilt archives)**:
     ```bash
     git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git && cd onepluspad-2pro-macos
     git checkout 4c19514fc7847b5dd0d81e6828c0347e28923fb3 && git apply <this-repo>/patches/v1.0.0-elden/*.patch && cp -r <this-repo>/boards/elden boards/
     # Use --disk-size-mib 946609 (1TB), 458472 (512GB), or 214415 (256GB), reserving store header+bitmap; 12GB RAM users may add --gpu-ws-reserve-mib 1024
     sudo python3 <this-repo>/scripts/elden-assemble-macos.py \
       --prebuilt <prebuilt-dir> --upstream . --fw-dir <local-fw-dir> --work /tmp/elden-work --disk-size-mib 458472
     ```
   - **Path A2 (Linux / WSL2-KVM · Zero-Docker / Zero-Xcode / Zero-KDK `v1.0.6-elden` prebuilt assembly)**:
     ```bash
     sudo apt install -y qemu-system-x86 busybox-static cpio build-essential git zstd liblzfse1 python3-cryptography mtools dosfstools
     python3 <this-repo>/scripts/elden-assemble-linux.py \
       --prebuilt <prebuilt-dir> --upstream . --fw-dir <local-fw-dir> --work /tmp/elden-linux-work --disk-size-mib 458472
     ```
   - **Path B (Linux / Docker full source build — only needed when editing kernel/drivers)**:
     ```bash
     git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git && cd onepluspad-2pro-macos
     git checkout 4c19514fc7847b5dd0d81e6828c0347e28923fb3 && git apply <this-repo>/patches/v1.0.0-elden/*.patch && cp -r <this-repo>/boards/elden boards/
     <this-repo>/scripts/builder/elden-pack-boot.sh --profile gpu_touch_wifi_usb_v017_dpuflip --rebuild-project
     ```
3. **Run pre-flash checks & write the boot partition** (add `--custom-gpt` to `flash_esp.sh` for 256GB/custom GPT; after initial install, use `ota_push.sh` without 9008):
   ```bash
   scripts/stage_esp.sh --profile gpu_touch_wifi_usb_v017_dpuflip
   scripts/flash_esp.sh --profile gpu_touch_wifi_usb_v017_dpuflip
   # Daily cable-free on-device OTA update after initial install:
   scripts/ota_push.sh --profile gpu_touch_wifi_usb_v017_dpuflip --reboot
   ```
   > Enter 9008 mode: power off completely (hold Power + Vol− ~10 s), then hold **only Vol+** while plugging into the long-edge USB-C port for 3–5 s.
4. **Restore stock Android losslessly anytime** (`.096`/`.073`/`.063` are auto-accepted; add `--slot b --gpt4 <stock-gpt_main4.bin>` for Slot B or `--allow-stock-oem` for `.259`/`.358` OEM backups):
   ```bash
   scripts/restore_android_boot.sh --boot-img <stock-boot-img> [--restore-gpt <stock-gpt_main0.bin>]
   ```

</details>

---

## Other Y700 Generations

> **Cross-Generation Safety Warning**: This repository targets **Lenovo Legion Y700 Gen 4 (`TB322FC` / Snapdragon 8 Elite `SM8750P`) only**. **Never flash Gen 4 images, GPT layouts, patches, or scripts onto Gen 2, Gen 3, or Gen 5 hardware**.

| Generation | Typical Model (verify on-device) | SoC / GPU | Status |
| --- | --- | --- | :---: |
| **Y700 Gen 2 (2023)** | `TB320FC` | Snapdragon 8+ Gen 1 (`SM8475`) / Adreno 730 | 🟡 Conditional Go ([TB320FC](docs/cross-gen/TB320FC-gen2.md) · [Issue #7](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/7)) |
| **Y700 Gen 3 (2024/2025)** | `TB321FU` | Snapdragon 8 Gen 3 (`SM8650`) / Adreno 750 | 🔍 Seeking hardware audit ([Issue #7](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/7)) |
| **Y700 Gen 4 (2025)** | `TB322FC` (`elden`) | Snapdragon 8 Elite (`SM8750P`) / Adreno 830 | ✅ **Fully supported (`main`)** |
| **Y700 Gen 5 / Wuji (2026)** | `TB323FU` / `TB324ZC` | Snapdragon 8 Elite Gen 5 (`SM8850P`) / Adreno 840(v2) | 🟡 Cross-gen dossiers ([Overview](docs/cross-gen/README.md) · [Interactive](https://chenyuhao0628.github.io/legion-y700-gen4-macos/cross-gen/)) |

---

## FAQ

- **Can this brick my tablet? Can I go back to stock Android?**  
  Pre-flash gates check target sectors and signatures before anything is written and block writes to protected partitions. With your stock `boot_a`/`boot_b` and GPT backup, one `restore_android_boot.sh` command returns the tablet cleanly to stock Android.
- **Does 12+256, Slot B, or newer ZUXOS work?**  
  Yes — RAM is detected dynamically at boot, 256 GB and custom layouts are carved automatically, Slot B works with your backed-up `gpt_main4.bin`, genuine Lenovo firmware across ZUXOS updates is recognized automatically, and `.259`/`.358` tablets can use zero-downgrade re-signing (see [First-Time Install](docs/FIRST_INSTALL.md) and [Troubleshooting](docs/TROUBLESHOOTING.md)).
- **Why aren't pre-packaged macOS system images hosted here?**  
  To stay 100% compliant on licensing and copyright, this repo distributes zero Apple binaries or proprietary Lenovo/Qualcomm firmware — firmware is extracted from your own tablet and assembled locally.

---

## Community & Credits

- **QQ Group**: **`1139398175`** (community discussion, build help & troubleshooting)
- **Spec Task Board (Claim or Post Tasks)**: [Open Kanban Board](https://github.com/users/chenyuhao0628/projects/1) · [Post / Self-Claim a Task](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/new?template=spec_task.yml) · [Contributors](CONTRIBUTORS.md) (see [CONTRIBUTING.md](CONTRIBUTING.md))
- **Issues & Device Reports**: Open an issue on [GitHub Issues](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues)
- **Developer Docs**: [First-Time Install](docs/FIRST_INSTALL.md) · [Developer Guide](docs/DEVELOPERS.md) · [Safety Redlines](SECURITY.md) · [Troubleshooting](docs/TROUBLESHOOTING.md) · [USB Debug Spec](docs/USB_HOST_DEBUG_SPEC.md)
- Built on the shoulders of **[yzddmr6/onepluspad-2pro-macos](https://github.com/yzddmr6/onepluspad-2pro-macos)** and the UniXNU / Snapdragon SM8750 community. Original scripts, companion tools, and patches are licensed under **BSD-2-Clause-Patent** (see [LICENSE](LICENSE) and [NOTICE](NOTICE)).
