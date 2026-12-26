<div align="center">

# Native macOS on Lenovo Legion Y700 Gen 4

**Full desktop-class macOS 27.3 in an 8.8-inch pocketable gaming tablet**

Not a VM, not remote desktop, and not an emulator — native macOS 27.3 runs directly on the Lenovo Legion Y700 Gen 4 (`TB322FC`, Snapdragon 8 Elite) bare-metal hardware.

**No Bootloader Unlock Needed · Keeps Stock Green Lock · Lossless One-Command Return to Android**

[中文](README.md) · [Highlights](#why-run-it) · [What Works](#whats-working) · [Get Started](#how-to-get-started) · [First-Time Install](docs/FIRST_INSTALL.md) · [Gen 2 / 3 / 5](#other-y700-generations) · [Companion Tools (Releases)](https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases) · [Troubleshooting](docs/TROUBLESHOOTING.md) · [Developer Guide](docs/DEVELOPERS.md)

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
  <sub><b>System Settings → About (real device capture)</b>: Lenovo Legion Y700 Gen 4 · Snapdragon 8 Elite · macOS 27.3 · Stable build <code>f600f13c</code></sub>
</p>

</div>

---

## Why Run It?

- **True Native Performance**: macOS XNU runs directly on all 8 Snapdragon 8 Elite cores with Adreno 830 Metal GPU acceleration — snappy for coding, browsing, and 4K media.
- **Keep Your Bootloader Locked**: Works with the factory green lock intact — no unlock request required, and you can restore stock Android losslessly anytime.
- **Handheld on the Go, Dual-Display at Your Desk**: Enjoy an 8.8-inch 3K 165Hz Retina touchscreen with native 5-step refresh switching, or plug a single USB-C cable into the long-edge port for instant 2K 60Hz dual-display desktop mode.
- **Great Without Any Peripherals**: Direct multi-touch, a compact 6-row liquid-glass on-screen keyboard, Bluetooth-free AP501U stylus support, touch PIN lockscreen, autofocus dual cameras, stereo speakers, dual mics, linear haptics, and a rear flashlight.
- **16-Second Cold Boot & All-Night Deep Sleep**: Press power to sleep and wake instantly (~3% overnight battery drain), charge on either USB-C port with the 68W charger, and toggle 80% / bypass charging from the menu bar.
- **No More Repeated Cable Flashing**: Once installed, update macOS kernel builds right on the tablet with automatic rollback protection.

---

## What's Working

| Experience | Status | What You Get |
| --- | :---: | --- |
| **3K 165Hz Display & Night Shift** | ✅ Ready | Native `3040×1904` 16:10 Retina display, **native System Settings 60 / 90 / 120 / 144 / 165Hz switching** (persists across sleep), smart power-saving VRR, hardware Night Shift, auto-brightness & 4-way auto-rotation |
| **Single-Cable 2K External Display** | ✅ Ready | Plug a USB-C monitor or dock into the long-edge port for instant 2K 60Hz dual-display desktop extension with external display audio support |
| **Metal GPU & 4K Hardware Video** | ✅ Ready | Adreno 830 TurnipMetal acceleration for smooth desktop & graphics apps, plus hardware 4K 10-bit HEVC decode and encode |
| **Touch, On-Screen Keyboard & Stylus** | ✅ Ready | Fast direct multi-touch with palm rejection and instant wake, paired with **EldenKeyboard `v3.4`** liquid-glass keyboard and **AP501U** pressure/tilt stylus |
| **Speakers, Mics & Dual Cameras** | ✅ Ready | Dual stereo speakers + dual microphones; front (8MP) & rear (12.5MP, autofocus + color calibration) cameras work directly in FaceTime and browsers |
| **Wi-Fi 6, Bluetooth 6 & Fast Storage** | ✅ Ready | Fast 5 GHz WPA3 Wi-Fi 6, Bluetooth 6 audio/peripherals, and full-speed UFS 4.1 storage |
| **USB-C Hubs & 68W Fast Charging** | ✅ Ready | Long-edge USB-C works with docks, keyboards, mice, drives, and USB Ethernet; both ports support 68W PD/PPS charging (~50W into battery) |
| **Deep Sleep, Battery Care & On-Device OTA** | ✅ Ready | 16 s cold boot, power-key instant deep sleep (~3% overnight), 80% / bypass charge toggle in the menu bar, and cable-free on-device updates with automatic rollback |
| **Linear Haptics & Flashlight** | ✅ Ready | Dual X-axis linear haptics and a 4-level rear flashlight from the menu bar |
| **Built-in microSD Reader** | 🚧 Ready | Driver and hotplug detection built in; ongoing real-card read/write validation |

---

## Companion Desktop Tools

Grab prebuilt packages directly from [Releases](https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases):

- **EldenStatus** ([tools/EldenStatus](tools/EldenStatus)): Menu bar control center for refresh rate, 80% / bypass charging, 4-level flashlight, rotation lock, live dual-port wattage & temperature.
- **EldenKeyboard `v3.4`** ([tools/EldenKeyboard](tools/EldenKeyboard)): 6-row liquid-glass keyboard tuned for 8.8-inch screens with zero Accessibility popups.
- **EldenOta** ([tools/EldenOta](tools/EldenOta)): Safe on-device `BOOT.BIN` updater & one-command rollback — no 9008 cable needed for daily updates.
- **EldenPowerKeySleep** ([tools/EldenPowerKeySleep](tools/EldenPowerKeySleep)): Power-key instant lock curtain, `s2idle` handshake, and display-only sleep daemon when docked or when system sleep is disabled.
- **EldenUnlock** ([tools/EldenUnlock](tools/EldenUnlock)) & **EldenHaptics** ([tools/EldenHaptics](tools/EldenHaptics)): Touch-friendly PIN lockscreen and dual linear-motor haptics utility.

---

## What You'll Need

- A **Lenovo Legion Y700 Gen 4 (`TB322FC`)** and a data-capable USB-C cable;
- A computer (macOS, Windows, or Linux to stage & flash; Linux or Docker if compiling the kernel locally from source);
- **Storage & ZUXOS versions**: Full-stack hardware testing was done on **16+512 · ZUXOS `1.5.10.096`**.
  - **12+256 & 16+512 automatic GPT carving**: The 15 protected system partitions are identical on both SKUs — run `scripts/elden_gpt_carve.py` on your backed-up `gpt_main0.bin` to safely carve 512 GB (447.74 GiB) or 256 GB (209.40 GiB) macOS partitions (see [First-Time Install](docs/FIRST_INSTALL.md)).
  - **Newer ZUXOS builds** (e.g. Android 16 `.259` / `.358`, which use a Lenovo OEM AVB key): TB322FC has no rollback-index downgrade fuse block — 9008 full-flash official AOSP-`testkey` ZUXOS `1.1.11.073` (or `1.5.10.096`), then choose either locked-BL green boot (`--match-reference-rollback`) or BL unlock (see [First-Time Install](docs/FIRST_INSTALL.md) and [Troubleshooting](docs/TROUBLESHOOTING.md#avb-rollback-index)).
- Back up your factory `boot_a`, `vbmeta_a`, and LUN0 partition table before starting, and keep battery ≥ 50% when flashing (built-in safety gates block accidental writes to protected partitions).

---

## How to Get Started

### Option 1 (Recommended): Let an AI Assistant Guide You

Using **Claude Code, Cursor, Codex, Antigravity, or Gemini CLI**? Paste this prompt and let it inspect your device read-only first, then guide you step by step according to your storage size and ZUXOS version:

```text
Help me set up or update native macOS (v0.15.0 / f600f13c) on my Lenovo Legion Y700 Gen 4 (TB322FC / elden) using https://github.com/chenyuhao0628/legion-y700-gen4-macos.
Read docs/FIRST_INSTALL.md, docs/TROUBLESHOOTING.md, SECURITY.md, docs/DEVELOPERS.md, and config/elden_config.toml first, and run read-only checks first:
- python3 scripts/elden-sign-boot.py inspect <boot_a.img>
- python3 scripts/elden_gpt_carve.py --gpt-main <gpt_main0.bin> --inspect-only
- python3 scripts/check_firmware_pins.py --fw-root <fw-dir> --require-video --require-audio
Confirm my storage layout and ZUXOS version, strictly protect sda1..sda15, and walk me through building, verifying, and flashing step by step.
```

### Option 2: DIY Source Build & CLI Commands

> **First-Time Installers Read First**: Stock LUN0 only has `sda1..sda16` — **never run `scripts/flash_esp.sh` before carving `sda17..sda19`** (it would write into Android `userdata`). Follow **[`docs/FIRST_INSTALL.md`](docs/FIRST_INSTALL.md)** (`scripts/elden_gpt_carve.py` + `scripts/prepare_stage2b.py`) for your initial Stage 2B install; Step 3 below is for updates on an already-partitioned tablet.

<details>
<summary><b>Expand manual build, flash, and lossless Android restore commands</b></summary>

1. **Inspect & verify your locally extracted stock firmware** (from your tablet's `vendor_a` and `modem_a`):
   ```bash
   python3 scripts/elden-sign-boot.py inspect <stock-boot_a.img>
   python3 scripts/check_firmware_pins.py --fw-root <local-fw-dir> --require-video --require-audio
   ```
2. **Clone upstream (`v0.15.0`), apply `elden` patches, and pack `BOOT.BIN`**:
   ```bash
   git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git && cd onepluspad-2pro-macos
   git checkout c5dee36
   git apply <this-repo>/patches/v0.15.0-elden/*.patch
   cp -r <this-repo>/boards/elden boards/
   <this-repo>/scripts/builder/elden-pack-boot.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip --rebuild-project
   ```
3. **Run pre-flash checks & write the boot partition** (~6 seconds; after initial install, use `scripts/ota_push.sh` on-device without 9008):
   ```bash
   scripts/stage_esp.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip
   scripts/flash_esp.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip
   ```
   > Enter 9008 mode: power off completely (hold Power + Vol− ~10 s), then hold **only Vol+** while plugging into the long-edge USB-C port for 3–5 s.
4. **Restore stock Android losslessly anytime** (pass `--expected-rollback-index 1738713600` for `.073` or `--allow-stock-oem` for `.259`/`.358` OEM backups):
   ```bash
   scripts/restore_android_boot.sh --boot-img <stock-boot_a.img> [--restore-gpt <stock-gpt_main0.bin>]
   ```

</details>

---

## Other Y700 Generations

> **Cross-Generation Safety Warning**: This repository targets **Lenovo Legion Y700 Gen 4 (`TB322FC` / Snapdragon 8 Elite `SM8750P`) only**. Because each generation uses a different SoC, GPU, peripheral set, and partition table, **never flash Gen 4 images, GPT layouts, patches, or flashing scripts onto Gen 2, Gen 3, or Gen 5 hardware**.

| Generation | Typical Model (verify on-device) | SoC / GPU | Status |
| --- | --- | --- | :---: |
| **Y700 Gen 2 (2023)** | `TB320FC` | Snapdragon 8+ Gen 1 (`SM8475`) / Adreno 730 | 🟡 Conditional Go — M0 dossier ([TB320FC](docs/cross-gen/TB320FC-gen2.md) · [Issue #7](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/7)) |
| **Y700 Gen 3 (2024/2025)** | `TB321FU` | Snapdragon 8 Gen 3 (`SM8650`) / Adreno 750 | 🔍 Seeking read-only hardware audit ([Issue #7](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/7)) |
| **Y700 Gen 4 (2025)** | `TB322FC` (`elden`) | Snapdragon 8 Elite (`SM8750P`) / Adreno 830 | ✅ **Fully supported (`main`)** |
| **Y700 Gen 5 / Wuji (2026)** | `TB323FU` / `TB324ZC` | Snapdragon 8 Elite Gen 5 (`SM8850P`) / Adreno 840(v2) | 🟡 Cross-gen dossiers ([Overview](docs/cross-gen/README.md) · [Interactive](https://chenyuhao0628.github.io/legion-y700-gen4-macos/cross-gen/)) |

The author does not currently own Gen 2 / Gen 3 / Gen 5 hardware. If you have one of these tablets and want to help evaluate porting feasibility, see pinned **[Issue #7: Multi-Generation Read-Only Hardware Audit & AI Prompt](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/7)** — copy the 100% read-only AI prompt there to generate a privacy-redacted hardware dossier and share it in the thread.

---

## FAQ

- **Can this brick my tablet? Can I go back to stock Android?**  
  Pre-flash gates check target sectors and signatures before anything is written and block writes to protected partitions. With your stock `boot_a` and GPT backup, one `restore_android_boot.sh` command returns the tablet cleanly to stock Android.
- **Does 12+256 or newer ZUXOS work?**  
  Yes — RAM is detected dynamically at boot, 256 GB just needs matching partition offsets, and newer ZUXOS builds can either 9008-downgrade to `1.5.10.096` or follow the [Troubleshooting Guide](docs/TROUBLESHOOTING.md) to adapt in place.
- **Why aren't pre-packaged macOS system images hosted here?**  
  To stay 100% clean on open-source licensing and copyright, this repo distributes zero Apple binaries or proprietary Lenovo/Qualcomm firmware — firmware is extracted from your own tablet and assembled locally.
- **Hit an error in a script?**  
  Scripts print actionable hints directly, and common errors are indexed in [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md). Feel free to open an [Issue](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues) if you get stuck.

---

## Developer Docs & Credits

- Hardware contracts, build pipeline, and automated safety gates: [First-Time Install](docs/FIRST_INSTALL.md) · [Developer Guide](docs/DEVELOPERS.md) · [Safety Redlines](SECURITY.md) · [Troubleshooting](docs/TROUBLESHOOTING.md) · [USB Debug Spec](docs/USB_HOST_DEBUG_SPEC.md)
- Built on the shoulders of **[yzddmr6/onepluspad-2pro-macos](https://github.com/yzddmr6/onepluspad-2pro-macos)** and the UniXNU / Snapdragon SM8750 community.
- Original scripts, companion tools, and patches are licensed under **BSD-2-Clause-Patent** (see [LICENSE](LICENSE) and [NOTICE](NOTICE)).
