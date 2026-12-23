# Contributing to `legion-y700-gen4-macos`

Thank you for helping bring up native macOS 27.3 on the Lenovo Legion Y700 Gen 4 (`TB322FC` / `elden`)!

## Chartered Development Tracks

All active and planned tracks—with reference sources, safety gates, and hardware acceptance criteria—live in the machine-readable spec [`config/roadmap.toml`](config/roadmap.toml):

- **Near-term (`T1_near`)**: USB-C PD/PPS fast-charge survey & 80% charge limit / bypass power (`BATTMGR 0x31 prop=10`), 8.8-inch direct-touch ↔ virtual trackpad switch, Apple ID / iCloud / AirDrop verification, Liquid Glass touch lockscreen, Low Power Mode throttling, and upstream `v0.14.1+` baseline alignment.
- **Mid-term (`T2_mid`)**: Clean-room dual `AW88461` speaker amplifier & built-in dual-mic driver (`IOAudio2Device`, never reusing banned `ErhaiAudio*`), Lenovo active stylus (`AP501U`), and clean-room USB-C DisplayPort Alt-Mode (`QMP DP PHY` + `FSA4480`).
- **Long-term (`T3_long`)**: DPU zero-copy flip, GPU shader cache / `NativeMetal` tracking, front `GC08A8` / rear `S5KJNS` cameras, dual `AW86937` haptics, microSD/TF reader (read-only first), and seamless multi-boot / dual-slot `Boot Guard` / on-device OTA.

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
