# Contributing to `legion-y700-gen4-macos`

Thank you for helping bring up native macOS 27.3 on the Lenovo Legion Y700 Gen 4 (`TB322FC` / `elden`)!

## Chartered Development Tracks

All completed and open tracks—with reference sources, safety gates, and hardware acceptance criteria—live in the machine-readable spec [`config/roadmap.toml`](config/roadmap.toml):

- **Completed baseline (`ee5d8b62`, `v0.14.1`)**: 60–165 Hz full-screen DPU zero-copy flip + 2-LM `singlePair` HW cursor, dual `AW88461` speakers + `WCD9395` dual analog mics, `80%`/`40–60%`/bypass + 45 °C charge protection, `EldenUnlock` PIN lockscreen, Low Power Mode sync, 6× faster touch cold wake, `AP501U` active stylus SPI HID, dual `AW86937` haptics, Adreno 830 Metal tuning, atomic `elden-ota` + UEFI `BOOT.PREV.BIN` auto-rollback, and front `GC08A8` Camera Phase C0/C1.
- **Open for contribution (`in_progress` / `planned`)**:
  - **USB-C DisplayPort Alt-Mode (`DP-1..DP-4`)**: external monitor HPD, AUX/EDID, QMP DP PHY link training, and MDSS DP0 scanout (clean-room `DP-0` FSA4480 `@0x43/@0x42` read-only probe is already landed).
  - **Front `GC08A8` Camera (`Phase C2–C3`) & Rear `S5KJNS`**: `csiphy4` 4-lane 336 MHz + `CSID`/`TFE0` RAW10 30 fps DMA and `CMIOExtension` (`docs/CAMERA_GC08A8_SPEC.md`).
  - **Built-in microSD / TF reader (`sdhci-msm`)**: strictly read-only bring-up first until write stability is proven.
  - **Optional Apple ID / App Store sign-in & multi-boot OS switcher** (`IDENTITY.BIN` persistence and native `awdl0` AirDrop are already verified).

## Hard Rules for Every PR

1. **Source & Text Only**: Never commit proprietary binaries, `.img`, `.bin`, `.mbn`, `.elf`, `.dmg`, `BOOT.BIN`, or secrets. CI automatically blocks forbidden file types and patterns.
2. **Preserve Safety Gates**: Any new boot-arg, firmware pin, or driver profile must be added to `config/elden_config.toml` and covered by `scripts/verify_release.py` and `tests/`.
3. **Hardware Evidence**: If claiming a peripheral works on real hardware, append one JSON line to `config/experiments.jsonl` (and register any new pitfall + automated guard in `config/pitfall_registry.toml`) with personal serials, paths, and Wi-Fi SSIDs/IPs scrubbed.
4. **License & Attribution**: Include `SPDX-License-Identifier: BSD-2-Clause-Patent` (or the appropriate upstream SPDX tag) on new files and update `NOTICE` when referencing third-party work.

## Running Local Checks Before Opening a PR

```bash
python3 scripts/check_docs_and_pitfalls.py
python3 -m unittest discover -s tests -v
bash -n scripts/*.sh scripts/builder/*.sh
python3 scripts/verify_release.py --xml templates/qdl/flash_esp.xml
```
