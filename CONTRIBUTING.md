# Contributing to `legion-y700-gen4-macos`

Thank you for helping bring up native macOS 27.3 on the Lenovo Legion Y700 Gen 4 (`TB322FC` / `elden`)!

## High-Priority Open Hardware Tracks

1. **Bluetooth (`Sm8750Bluetooth` / WCN7851)**: Adapt `QcaCodec.h` firmware loader for Lenovo's `bluetooth_a` prefix (`brhbtfw10.tlv` / `brhbtnv10.b*`).
2. **Backlight Control (`AW99706`)**: Implement/adapt I2C10 (`0x00888000`, addr `0x76`, `HWEN = GPIO 88`) backlight control.
3. **Display Wake & Power/Volume Buttons**: Safe `elden`-specific wake handling without touching mismatched `erhai` PMIC rails.
4. **Battery Telemetry & Audio**: Strictly board-verified `elden` drivers only — never re-enable banned `ErhaiPump` or `ErhaiAudio*` modules.

## Hard Rules for Every PR

1. **Source & Text Only**: Never commit proprietary binaries, `.img`, `.bin`, `.mbn`, `.elf`, `.dmg`, `BOOT.BIN`, or secrets. CI automatically blocks forbidden file types and patterns.
2. **Preserve Safety Gates**: Any new boot-arg, firmware pin, or driver profile must be added to `config/elden_config.toml` and covered by `scripts/verify_release.py` and `tests/`.
3. **Hardware Evidence**: If claiming a peripheral works on real hardware, append a row to `docs/EXPERIMENTS.md` describing the profile, delta, and observed `dmesg`/`tablet_selfcheck.py` results (with personal serials and Wi-Fi SSIDs/passwords scrubbed).
4. **License & Attribution**: Include `SPDX-License-Identifier: BSD-2-Clause-Patent` (or the appropriate upstream SPDX tag) on new files and update `NOTICE` when referencing third-party work.

## Running Local Checks Before Opening a PR

```bash
python3 -m unittest discover -s tests -v
bash -n scripts/*.sh scripts/builder/*.sh
python3 scripts/verify_release.py --xml templates/qdl/flash_esp.xml
```
