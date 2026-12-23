# Contributing to `legion-y700-gen4-macos`

Thank you for helping bring up native macOS 27.3 on the Lenovo Legion Y700 Gen 4 (`TB322FC` / `elden`)!

## High-Priority Open Hardware Tracks

1. **USB-C PD/PPS Fast Charge & 80% Charge Limit / Bypass Power**: Verify safe Lenovo `battmgr` write opcodes before enabling any charge-control writes (`ChargeCell.h` is pre-sized for `7600 mAh`).
2. **USB-C DisplayPort Alt-Mode (`Sm8750Dp`)**: External monitor bring-up over the USB-C DisplayPort lanes.
3. **Built-in Speaker Amplifier**: Board-specific reverse engineering & safe bring-up for the TB322FC speaker amp (never re-enable banned `ErhaiAudio*` / `ErhaiPump` modules).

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
