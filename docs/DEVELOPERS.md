# Developer & Agent Guide (`TB322FC` / `elden`)

[中文版](DEVELOPERS.zh.md) · [README](../README.en.md) · [SECURITY](../SECURITY.md) · [Troubleshooting](TROUBLESHOOTING.md)

This repository enforces hardware invariants via **executable configs, pre-flash gates, and unit tests** rather than prose documentation. Read the structured truth files below directly instead of searching for narrative docs.

[Default-off v1 NPU releases, on-device switch tests and Metal diagnostics](../tools/EldenMetalNPU/README.md)

## Zero-Experience User & Immutable Release Rules

- **Zero-CLI / Zero-Tool First**: Target users with no coding background or CLI tools. Deliver install, backup, recovery, updates, and diagnostics as one-click GUI wizard / touch installer / `EldenToolbox` flows—minimize hand-written code or manual commands (CLI stays underlying plumbing).
- **Immutable Release Tags**: Never overwrite online/mirrored Release assets (`EldenToolbox`, toolkit, `elden-installer-gki-v4.img`, `PREBUILT-*`) on an existing tag; always bump the version tag to avoid mirror cache mismatches, `ota_revision` lockouts, and upload races.

## Single Source of Truth Map

| File | Purpose |
| --- | --- |
| [`boards/elden/board.toml`](../boards/elden/board.toml) + [`gop.toml`](../boards/elden/gop.toml) | TB322FC hardware spec: CSOT `1904×3040` HiDPI panel (`gop.toml` + `pins/`), USB-C thermistors (`0x747`/`0x147`), sensors (`a-x+y-z`), RTC (`0xb0`), SIP (`lp-sip0=0x6f`), WCD9395 mics, cameras (`WL2868C`/`GC08A8`/`S5KJNS`) |
| [`config/elden_config.toml`](../config/elden_config.toml) | Partition LBAs (`sda1..sda15` redlines, `sda17..sda19` macOS), AVB rules, firmware SHA-256 pins, banned modules & profiles |
| [`config/pitfall_registry.toml`](../config/pitfall_registry.toml) | Machine-checked index of all 181 real-hardware pitfalls, enforcement policies and regression guards. |
| [`config/experiments.jsonl`](../config/experiments.jsonl) | Bring-up ledger (`#1..#N`, profile, SHA-256, status, hardware outcome) |
| [`config/roadmap.toml`](../config/roadmap.toml) | Roadmap spec (`T1_near` / `T2_mid` / `T3_long`): tracks, safety gates & acceptance criteria |
| [`patches/v1.0.0-elden/`](../patches/v1.0.0-elden/series) · [`v0.17.0-elden/`](../patches/v0.17.0-elden/series) | Active `v1.0.0` (`4c19514f`, [split_elden_patch.py](../scripts/split_elden_patch.py)) + legacy `v0.17.0` (`8ba1bacd`, 8 patches, 218 files) |
| [`docs/PERFORMANCE_OPTIMIZATION_SPEC.md`](PERFORMANCE_OPTIMIZATION_SPEC.md) · [`USB_HOST_DEBUG_SPEC.md`](USB_HOST_DEBUG_SPEC.md) · [`PREBUILT_AND_INSTALLER_SPEC.md`](PREBUILT_AND_INSTALLER_SPEC.md) | Perf ledger, USB-C debug spec, and Zero-Linux prebuilt/installer spec (Plans A & B) |
| [`SECURITY.md`](../SECURITY.md) | Hardware safety redlines, banned modules, and lossless stock Android recovery |

## Standard Build, Gate & Flash Workflow

1. **Incremental driver compile (Linux builder)**:
   ```bash
   scripts/builder/elden-compile-driver.sh <Driver> <RelativeCpp> <DescriptorJson>
   ```
   Check `tools/build-support/drivers.py` and `drivers/soc/power/compile.py` for driver-specific flags (`ERHAI_BOARD=elden`, `ELDEN_POWER_READONLY=1`, `ELDEN_BT_WCN7861=1`, `NATIVE_GOP_IOMFB_ABI=2`).
2. **Relink kernel & pack `BOOT.BIN`** (pass `--rebuild-project` when `project.img` payload or `ELDEN_HIDPI_PORTRAIT` orientation changes; `disk.img` inode/mtime is hard-locked):
   ```bash
   scripts/builder/elden-pack-boot.sh --profile gpu_touch_wifi_usb_v017_dpuflip [--rebuild-project]
   ```
3. **Pull, gate-check & stage `esp.fat` (host)**:
   ```bash
   scripts/stage_esp.sh --profile gpu_touch_wifi_usb_v017_dpuflip
   ```
4. **Update ESP — on-device OTA (recommended) or 6-second 9008 flash**:
   ```bash
   scripts/ota_push.sh --profile gpu_touch_wifi_usb_v017_dpuflip --reboot
   # Or initial/recovery EDL 9008 flash (power off -> hold ONLY Vol+ while plugging long-edge USB-C):
   scripts/flash_esp.sh --profile gpu_touch_wifi_usb_v017_dpuflip
   ```
5. **Build macOS companion utilities** (on macOS):
   ```bash
   bash tools/EldenOta/build_elden_ota.sh && bash tools/EldenHaptics/build_elden_haptic.sh && bash tools/EldenStatus/build_elden_status.sh
   ```
   (`elden-ota` backs up to `BOOT.PREV.BIN` and clears `ErhaiBootMailbox` / `autoLoginUserScreenLocked`. `EldenStatus` detects firmware 80% holds via `0x30 prop=24..26` and unlocks via `elden-clear-fw-charge-ctrl=1`. Replace binaries in place and run `launchctl kickstart -k` without deleting `LaunchAgents/*.plist`.)
6. **Key board boot-args, runtime sysctls & camera CLI (`KNOWN_GOOD b80c3c3f`, live selfcheck)**:
   - Storage / Touch / CPU / AF: `native-ufs-wb=1 native-ufs-deliver=1`, `elden-touch-dma=1 elden-touch-dma-hz=16000000`, `ml-timeout-debug-ack=0`, `elden-cam-af=1`.
   - Sysctls: `machdep.native_ufs_deliver={0,1,2}`, `kern.erhai_cpu.*`, `machdep.sm8750_wifi_*`, `kern.elden_dp_audio={0,1}`.
   - Camera CLI: `erhai-camera --rear|--front OUT.png [--frames N] [--focus 0..1023|--af]`, standalone RO dump `erhai-camera --dump-eeprom rear|front [OUT.bin]`; CMIO toggles: `EepromCalibration` & `ChromatixPipeline`.
7. **Run all CI & consistency gates** (docs/pitfalls, Python unit tests, & C++ ASan+UBSan host tests):
   ```bash
   python3 scripts/check_docs_and_pitfalls.py && python3 -m unittest discover -s tests && bash scripts/run_upstream_host_tests.sh
   ```

## Adding a New Hardware Discovery or Fix

1. Add an executable guard in `scripts/verify_release.py`, `scripts/tablet_selfcheck.py`, or `tests/test_verify_release.py`.
2. Register it in `config/pitfall_registry.toml` (with `guards = [...]`).
3. Append one JSON line to `config/experiments.jsonl` after real-hardware verification.
4. Keep `boards/elden/`, `config/elden_config.toml`, and `patches/` strictly free of personal paths, serials, SSIDs, or LAN IPs.

Double-tap wake: opt-in `elden-double-tap=1` (`v1.0.0`/`v1.1.0`). Sleep/cover park touch.
