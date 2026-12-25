<div align="center">

# Native macOS on Lenovo Legion Y700 Gen 4

**Full bare-metal desktop macOS 27.3 on an 8.8-inch · 3K 165Hz Snapdragon 8 Elite compact tablet**

[中文](README.md) · [Download Toolkit (Releases)](https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases) · [Safety Redlines](SECURITY.md) · [Troubleshooting](docs/TROUBLESHOOTING.md) · [Developer Guide](docs/DEVELOPERS.md)

<table>
  <tr>
    <td align="center" width="58%">
      <img src="docs/images/hero-handheld-landscape.webp" alt="Lenovo Legion Y700 Gen 4 running native macOS 27.3 in landscape" width="100%" /><br/>
      <b>Landscape Desktop (3040×1904 · 60–165Hz Adaptive)</b><br/>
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
  <img src="docs/images/about-system-settings.webp" alt="System Settings About This Mac real device capture" width="88%" /><br/>
  <sub><b>System Settings → About (Real Device Capture)</b>: Lenovo Legion Y700 Gen 4 · Snapdragon 8 Elite · 14.94 GB · 3040×1904</sub>
</p>

</div>

> **Stock Green Bootloader Lock preserved**, all factory protected partitions untouched, and 100% reversible back to stock Android anytime.  
> Latest verified build: **`c07917cb`** (upstream `v0.15.0` TurnipMetal + native System Settings 5-Hz / DP audio / UFS 4.1 pri-93 / Wi-Fi 1-copy TX / DVFS & thermal smooth · 219-file patch series · `33/33` live selfcheck PASS)

---

## Why It Actually Feels Usable

- **Pocket handheld on the go, dual-screen 2K desktop at your desk**: Plug a USB-C dock or monitor into the long-edge port and a native 2K 60Hz extended display lights up automatically with zero commands—unplug and replug anytime.
- **3K 165Hz Retina + Full Metal GPU Acceleration**: Native 16:10 display with 60–165Hz adaptive refresh and automatic idle drop to 60Hz; Adreno 830 now runs `v0.15.0` **TurnipMetal** (1.88 TFLOPS FP32 measured) alongside 4K hardware video decode/encode.
- **Built for Touch & Pen, Not Just a Mouse**: Direct multi-touch, a 6-row liquid-glass floating keyboard tuned for 8.8 inches, and direct **AP501U** stylus support (pressure + tilt, no Bluetooth pairing required)—plus stereo speakers, dual mics, front/rear cameras, dual linear haptics, and rear torch.
- **Real Battery Life & ~50 W Fast Charging**: 16-second cold boot, one-press deep sleep (~3% overnight drain), up to ~50 W net battery charging on the stock 68 W PD/PPS adapter, and one-click 80% / bypass charge limiting from the menu bar.

---

## Hardware Support Matrix

| Feature | Status | Real-World Experience |
| --- | :---: | --- |
| **External 2K Display (USB-C DP Video & Audio)** | ✅ Works | Plug-and-play native `2560×1440@60Hz` zero-copy dual-screen; in-kernel DP audio driver ready (Gate A unplugged PASS; Gate B playback pending audio-capable DP monitor) |
| **3K 165Hz Display, Night Shift & Auto-Rotate** | ✅ Works | Native `3040×1904` Retina with zero-copy flip & HW cursor, **native System Settings 60/90/120/144/165Hz switching (persists across `s2idle`)**, Smart VRR, Night Shift, ALS & 4-way rotate |
| **GPU Acceleration & 4K Hardware Video** | ✅ Works | Adreno 830 **TurnipMetal** (`device_type=sgx`, 45 ms open, 1.88 TFLOPS) & Iris VPU 3.5 4K 10-bit HEVC zero-copy decode/encode (Open-GOP seek fix) |
| **Multi-Touch, Touch Keyboard & Stylus** | ✅ Works | **QUPv3 GENI SE4 SE-DMA 16 MHz** (`1058→101 µs` read, `408→131 ms` cold-wake, palm rejection) + **EldenKeyboard `v3.4`** + **AP501U** stylus (4095 pressure) |
| **Stereo Speakers, Dual Mics & Dual Cameras** | ✅ Works | Dual stereo speakers & mics; Front 8 MP & Rear 12.5 MP 30 fps CMIO cameras with **Rear GT9764 VCM AF (NEON CDAF)**, **runtime EEPROM LSC/AWB/AF cal**, & **5-CCT NEON Chromatix**, zero leak |
| **Wi-Fi 6, Bluetooth 6 & UFS 4.1 Storage** | ✅ Works | 5 GHz WPA3 Wi-Fi 6 (PCIe0 MSI + 1-copy direct-DMA TX `259.6 Mbps` + idle tick) & BT 6; UFS 4.1 **WriteBooster** + pri-93 delivery pool (Q16 `140K IOPS`, `irq2cb 12.4 µs`) |
| **USB-C Hubs, Debugging & Fast Charging** | ✅ Works | Long-edge USB-C hosts hubs, storage, USB Ethernet/serial debug ([USB Debug Spec](docs/USB_HOST_DEBUG_SPEC.md); USB 3.0 deferred to `v0.16.0`); both ports support stock 68 W PD/PPS (~50 W net) |
| **Deep Sleep, Thermal Tuning & On-Device OTA** | ✅ Works | Instant deep sleep & wake; idle DVFS churn `-48.6%`, sustained CPU sawtooth `-62.5%`; menu bar for Smart VRR & 80%/bypass charge limits; atomic on-device OTA with UEFI rollback |
| **Dual Linear Haptics & Rear Torch** | ✅ Works | Dual X-axis linear haptics (`elden-haptic`) and 4-level rear LED torch controlled directly from the menu bar |
| **Built-In microSD Reader** | 🚧 Driver Ready | Read-only storage driver and hotplug detection are live; pending physical TF card mount test |

---

## Safety First

> [!CAUTION]
> For experienced tinkerers. Before flashing:
> 1. **Only for Lenovo Legion Y700 Gen 4 (`TB322FC`)** — never flash onto other devices.
> 2. **Back up first**: dump your factory `boot_a`, `vbmeta_a`, and LUN0 GPT table, and keep battery **≥ 50%**.
> 3. **Zero proprietary binaries**: this repo ships no Apple macOS images and no Lenovo/Qualcomm firmware—extract everything from your own tablet.
> 4. Pre-flash gates strictly forbid writing to factory partitions `sda1..sda15`. See [SECURITY.md](SECURITY.md).

---

## Quick Start (4 Steps)

Pre-built macOS companion apps are ready on [Releases](https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases). To build from source (full details in [docs/DEVELOPERS.md](docs/DEVELOPERS.md)):

1. **Extract & verify your tablet's firmware**:
   ```bash
   python3 scripts/check_firmware_pins.py --fw-root <your-firmware-dir> --require-video --require-audio
   ```
2. **Clone upstream (`v0.15.0`), apply the `elden` patch series, and pack**:
   ```bash
   git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git && cd onepluspad-2pro-macos
   git checkout c5dee36
   git apply <this-repo>/patches/v0.15.0-elden/*.patch
   cp -r <this-repo>/boards/elden boards/
   <this-repo>/scripts/builder/elden-pack-boot.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip --rebuild-project
   ```
3. **Run pre-flash checks & flash ESP** (~6 s; later updates can use `scripts/ota_push.sh` on-device without 9008):
   ```bash
   scripts/stage_esp.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip
   scripts/flash_esp.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip
   ```
   > EDL 9008 combo on `TB322FC`: power off completely, then **hold ONLY Vol+** while plugging the long-edge USB-C cable for 3–5 s.
4. **Restore stock Android losslessly anytime**:
   ```bash
   scripts/restore_android_boot.sh --boot-img <stock-boot_a.img> [--restore-gpt <stock-gpt_main0.bin>]
   ```

### Hand It to Your AI Coding Agent (Copy & Paste)

Using Claude Code, Cursor, Codex, Antigravity, or Gemini CLI? Paste this prompt so your agent reads the hardware safety redlines and guides you step by step:

```text
Help me set up or update native macOS (v0.15.0 / c07917cb) on my Lenovo Legion Y700 Gen 4 (TB322FC / elden) using https://github.com/chenyuhao0628/legion-y700-gen4-macos.
First read SECURITY.md, docs/DEVELOPERS.md, config/elden_config.toml, and config/pitfall_registry.toml. Strictly enforce the LUN0 sda1..sda15 no-write redline, pass check_firmware_pins.py and verify_release.py before any flashing, and guide me step by step.
```

---

## Included macOS Utilities

- **EldenStatus** ([tools/EldenStatus](tools/EldenStatus)): Menu-bar hub for 60–165Hz refresh rate, 80%/bypass charge limits & one-click firmware charge-limit unlock, 4-level torch, rotation lock, and live power/thermal readout.
- **EldenKeyboard `v3.4`** ([tools/EldenKeyboard](tools/EldenKeyboard)): 6-row liquid-glass floating keyboard backed by a kernel virtual HID device (zero TCC prompts).
- **EldenOta** ([tools/EldenOta](tools/EldenOta)): Hands-free on-device `BOOT.BIN` updater & one-command rollback without entering 9008.
- **EldenHaptics** ([tools/EldenHaptics](tools/EldenHaptics)) & **EldenUnlock** ([tools/EldenUnlock](tools/EldenUnlock)): Zero-sudo dual linear haptics CLI and touch PIN lockscreen plugin.

---

## Developers & Structured Specs

Hardware specs, partition layouts, all 60 automated hardware-pitfall guards, 112 experiment records, and 104+13 gate unit tests are maintained as structured configs:

- **Developer guide**: [docs/DEVELOPERS.md](docs/DEVELOPERS.md)
- **Board spec & single source of truth**: [boards/elden/board.toml](boards/elden/board.toml) · [config/elden_config.toml](config/elden_config.toml)
- **Pitfall registry & experiment ledger**: [config/pitfall_registry.toml](config/pitfall_registry.toml) · [config/experiments.jsonl](config/experiments.jsonl)
- **Run all gates**: `python3 scripts/check_docs_and_pitfalls.py && python3 -m unittest discover -s tests`

---

## Credits & License

- Built on **[yzddmr6/onepluspad-2pro-macos](https://github.com/yzddmr6/onepluspad-2pro-macos)** and the UniXNU / Snapdragon SM8750 open-source community.
- Original scripts, utilities, configs, and patches are licensed under **BSD-2-Clause-Patent**. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
