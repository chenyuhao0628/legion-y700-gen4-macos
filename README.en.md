<div align="center">

# Native macOS on Lenovo Legion Y700 Gen 4

**Full bare-metal desktop macOS 27.3 on an 8.8-inch · 3K 165Hz Snapdragon 8 Elite compact tablet**

[中文](README.md) · [Safety Redlines](SECURITY.md) · [Developer & Structured Spec Guide](docs/DEVELOPERS.md)

<table>
  <tr>
    <td align="center" width="58%">
      <img src="docs/images/hero-handheld-landscape.webp" alt="Lenovo Legion Y700 Gen 4 running native macOS 27.3 in landscape" width="100%" /><br/>
      <b>Landscape Productivity (3040×1904 · 60–165Hz Adaptive)</b><br/>
      <sub>Real native framebuffer capture · <a href="docs/images/desktop-showcase.png">Lossless PNG original</a></sub>
    </td>
    <td align="center" width="42%">
      <img src="docs/images/hero-handheld-portrait.webp" alt="Lenovo Legion Y700 Gen 4 portrait mode with liquid-glass keyboard" width="100%" /><br/>
      <b>Portrait Handheld (Direct Touch · Liquid-Glass Keyboard)</b><br/>
      <sub>Real native framebuffer capture · <a href="docs/images/portrait-keyboard.png">Lossless PNG original</a></sub>
    </td>
  </tr>
</table>

<p>
  <img src="docs/images/about-system-settings.webp" alt="System Settings About This Mac real device capture" width="88%" /><br/>
  <sub><b>System Settings → About (Real Device Capture)</b>: Lenovo Legion Y700 Gen 4 · Snapdragon 8 Elite · 14.94 GB · 3040×1904 · 3.0 W idle at 60 Hz</sub>
</p>

</div>

> **Stock Green Bootloader Lock preserved**, all factory protected partitions untouched, and 100% reversible back to stock Android at any time.  
> Verified `KNOWN_GOOD` build: **`3fa7608f`** (`gpu_touch_wifi_usb_s4b6b_dpuflip` · `v0.15.0` TurnipMetal · **USB-C DP Alt-Mode 2K 60Hz native dual-display plug-and-play / 100% hardware UBWC 5.0 zero-copy / physical hotplug / docked sleep guard** · PD PPS direct-charge power telemetry fix · 100% DPU UBWC 5.0 compressed flip + 2-LM singlePair HW cursor with 0 underruns · 6 MiB Adreno 830 LLCC + IFPC · Wi-Fi PCIe0 MSI zero-loss IRQs · -20.7% touch SPI latency · 2× ARM NEON camera ISP · zero-churn `elden-refreshd` lockscreen sync · atomic `elden-ota` + UEFI rollback · dual AW86937 haptics · 2-ch `0x09` 500 mA rear torch · RO SDCC2 microSD · dual AW88461 speakers + WCD9395 mics · 80%/40–60%/bypass + 45°C charge protection · AP501U stylus · Dual Cameras GC08A8 + S5KJNS 30 fps CMIO · `asmb` SIP `0x86f` / `csrutil disabled`)

---

## What Works & What Doesn't

| Feature | Status | Details |
| --- | :---: | --- |
| **3K 16:10 Retina Display & 60–165 Hz Adaptive Refresh** | ✅ Works | Native `3040×1904` 16:10 Retina + full-screen DPU hardware zero-copy flip + 2-LM `singlePair` HW cursor (0 underruns across LM0/seam/LM1); menu-bar switching across 60–165 Hz + automatic idle drop to 60 Hz |
| **Night Shift, Auto-Brightness & Auto-Rotation** | ✅ Works | Hardware Night Shift (persists across sleep), ambient light sensor auto-brightness, and 4-way IMU auto-rotation (right-handed `a-x+y-z` verified across all 4 edges) with one-click rotation lock |
| **GPU Acceleration & 4K Hardware Video** | ✅ Works | Adreno 830 native **TurnipMetal** (45 ms cold open, 21.9 µs submit -88.7%, measured 1.88 TFLOPS FP32 FMA +75.1%, 6 MiB LLCC + IFPC) and Iris VPU 3.5 hardware video decode/encode |
| **Direct Multi-Touch, OSK & Active Stylus** | ✅ Works | Native multi-touch, **EldenKeyboard `v3.4`**, and **EldenStatus**; clean-room **AP501U** SPI HID (`19040×30400`, 4095 pressure, ±60° tilt; live pen-on-glass drawing verified without Bluetooth pairing) |
| **Dual Linear Haptics, Rear Torch & On-Device OTA** | ✅ Works | Dual AW86937 actuators (`0x5A/0x5B`, `0x9370`, 7.0 V boost cap, zero-sudo `elden-haptic`); PM8550 rear torch (TB322FC `led-sources=<1 4>` 2-ch `0x09`, 500 mA cap, zero-sudo 4-level control in `EldenStatus`); hardware-fenced `EldenEspDisk` & atomic `elden-ota` (UEFI `BOOT.PREV.BIN` auto-rollback) |
| **Built-In microSD / TF Reader (SDCC2)** | 🚧 RO Ready | Source-level `EldenSdhcDisk` (`ldob9`/`ldob8`, SDHCI-MSM v5 `0x7202`, RO-first `elden-sdhc=1`, dual-edge hotplug + 0-power empty-slot latch) verified online; pending physical TF card mount test |
| **Wi-Fi 6 & Bluetooth Audio / Peripherals** | ✅ Works | 5 GHz WPA3 Wi-Fi 6 with 5 GHz roaming, built-in Finder SMB file sharing, and Bluetooth headphones/peripherals |
| **USB-C Hubs & External Drives** | ✅ Works | Long-edge USB-C dynamically switches to USB Host for hubs, wireless mice, card readers, and external drives while charging simultaneously via the short-edge port |
| **Deep Sleep, Charge Protection & Buttons** | ✅ Works | One-press power-button deep sleep & wake (measured ~3% drain over 7h49m overnight with 87% CXSD/DDR residency), zero-sudo 80% / 40–60% / bypass + 45°C/42°C over-temp hold charge protection in EldenStatus, dual USB-C temperature telemetry, 16 s cold boot |
| **Built-in Stereo Speakers & Dual Mics** | ✅ Works | Dual AW88461 SmartPAs over Secondary MI2S SD1 (48 kHz L/R stereo, anti-burnout attenuation `atten=110 ≥ 107`) + WCD9395 built-in dual analog mics (AMIC1 + AMIC4 over SoundWire `swr2/swr1`, 48 kHz stereo capture) |
| **Cameras** | ✅ Dual Cameras | Both Front **GC08A8** (8 MP `3264×2448` RGGB10 · CSIPHY4) and Rear **S5KJNS** (50 MP / 12.5 MP 4-in-1 `4080×3072` GRBG10 · CSIPHY3) work natively at 30 fps via the Apple-signed Lenovo-branded CMIO system extension in `graphics.trustcache` (`Front Camera` & `Rear Camera` · `Lenovo Legion Y700 Gen 4`, AMFI-enforced): 36 MiB SMMU ping-pong DMA + smooth AE / 50·60 Hz anti-banding + per-channel highlight-clip recovery + seamless back-to-back switching and zero-leak stop/sleep teardown (`EndEnable=0x80`, `AW99706 err=0`) |
| **PD/PPS Fast Charge & Charge Limiting** | ✅ ~50 W Dual-Port | Incompatible OnePlus charge pumps remain banned while TB322FC ADSP autonomously runs PD/PPS 2:1 direct-charge: measured with stock 68W charger at 43%–49% SOC up to **49.6 W (short-edge) / 50.7 W (long-edge) net into battery** (~55–59 W wall input, 0 errors), plus safe 80% / 40–60% / bypass limiting |

---

## Safety First

> [!CAUTION]
> For advanced users only. Before flashing:
> 1. **Only for Lenovo Legion Y700 Gen 4 (`TB322FC`)** — do not flash onto other models.
> 2. **Back up your factory `boot_a`, `vbmeta_a`, and LUN0 GPT** first, and keep battery **≥ 50%**.
> 3. This repo ships **zero Apple macOS binaries and zero Lenovo/Qualcomm proprietary firmware** — extract all firmware directly from your own device.
> 4. Built-in pre-flash gates strictly block writes to factory partitions `sda1..sda15`. See [SECURITY.md](SECURITY.md).

---

## Quick Start (4 Steps)

See [docs/DEVELOPERS.md](docs/DEVELOPERS.md) for the complete technical layout and build setup.

1. **Extract & verify your device's firmware**:
   ```bash
   python3 scripts/check_firmware_pins.py --fw-root <your-firmware-dir> --require-video --require-audio
   ```
2. **Clone upstream (`v0.15.0`), apply the `elden` patch & board files, and build**:
   ```bash
   git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git && cd onepluspad-2pro-macos
   git checkout c5dee36
   git apply <this-repo>/patches/v0.15.0-elden/*.patch
   cp -r <this-repo>/boards/elden boards/
   <this-repo>/scripts/builder/elden-pack-boot.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip --rebuild-project
   ```
3. **Run the mandatory pre-flash gate & flash ESP (~6 s; subsequent updates can use `scripts/ota_push.sh` without 9008)**:
   ```bash
   scripts/stage_esp.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip
   scripts/flash_esp.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip
   ```
   > Entering EDL 9008 on `TB322FC`: power off completely, then **hold ONLY Vol+** while plugging the long-edge USB-C cable for 3–5 s.
4. **Lossless restore back to stock Android anytime**:
   ```bash
   scripts/restore_android_boot.sh --boot-img <stock-boot_a.img> [--restore-gpt <stock-gpt_main0.bin>]
   ```
   The script verifies AVB Green Lock metadata (96 MiB size, `rb=0`, pubkey SHA-1) before flashing and compares byte-for-byte SHA-256 readbacks (including optional GPT backups).

---

## Included macOS Utilities

- **EldenKeyboard `v3.4`** ([tools/EldenKeyboard](tools/EldenKeyboard)): Compact 6-row MacBook-style liquid-glass touch keyboard backed by a kernel virtual HID device (no TCC prompts).
- **EldenStatus** ([tools/EldenStatus](tools/EldenStatus)): Menu-bar panel for 60–165 Hz adaptive refresh, 80%/bypass charge limits, rotation lock, dual USB-C status, and thermal/power telemetry.
- **EldenOta** ([tools/EldenOta](tools/EldenOta)): Hands-free on-device `BOOT.BIN` updater & rollback CLI (`verify`/`apply`/`rollback`) with lease-fenced ESP, `F_FULLFSYNC`+`F_NOCACHE` verification, and atomic `rename`.
- **EldenHaptics** ([tools/EldenHaptics](tools/EldenHaptics)) & **EldenUnlock** ([tools/EldenUnlock](tools/EldenUnlock)): Zero-sudo dual AW86937 haptics CLI (`elden-haptic`) and PIN touch lockscreen plugin.

---

## Developers & Structured Specs

Hardware invariants, regression rules, and experiment logs are stored as machine-checked configs and unit tests rather than sprawling Markdown prose:

- **Developer quick map**: [docs/DEVELOPERS.md](docs/DEVELOPERS.md)
- **Board hardware spec**: [boards/elden/board.toml](boards/elden/board.toml) · **Single source of truth**: [config/elden_config.toml](config/elden_config.toml)
- **Executable pitfall registry**: [config/pitfall_registry.toml](config/pitfall_registry.toml) · **Experiment ledger**: [config/experiments.jsonl](config/experiments.jsonl)
- **Run all gates**: `python3 scripts/check_docs_and_pitfalls.py && python3 -m unittest discover -s tests`

---

## Credits & License

- Built on top of **[yzddmr6/onepluspad-2pro-macos](https://github.com/yzddmr6/onepluspad-2pro-macos)** and the broader UniXNU / SM8750 community.
- Original scripts, utilities, configs, and patches are licensed under **BSD-2-Clause-Patent**. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
