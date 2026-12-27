# Developer & Agent Guide (`TB322FC` / `elden`)

[中文版](DEVELOPERS.zh.md) · [README](../README.en.md) · [SECURITY](../SECURITY.md) · [Troubleshooting](TROUBLESHOOTING.md)

This repository enforces hardware invariants via **executable configs, pre-flash gates, and unit tests** rather than prose documentation. Read the structured truth files below directly instead of searching for narrative docs.

## Single Source of Truth Map

| File | Purpose |
| --- | --- |
| [`boards/elden/board.toml`](../boards/elden/board.toml) + [`gop.toml`](../boards/elden/gop.toml) | Verified TB322FC hardware spec: panel (`CSOT PP8807HB1-1` `1904×3040` / 16:10 HiDPI, `v0.17.0` `gop.toml` + `pins/`), dual USB-C thermistors (`0x747`/`0x147`), sensors (`CB3`, `a-x+y-z`), RTC (`0xb0`), SIP (`lp-sip0=0x6f` + `lp-sip1/2/3=1` + `lp-smb1=1`), WCD9395 capture, camera `WL2868C`/`GC08A8`/`S5KJNS` |
| [`config/elden_config.toml`](../config/elden_config.toml) | Partition LBAs (`sda1..sda15` redlines, `sda17..sda19` macOS layout), AVB green-lock rules, Lenovo firmware SHA-256 pins, banned module list, and build profiles |
| [`config/pitfall_registry.toml`](../config/pitfall_registry.toml) | Machine-checked index of all 87 real-hardware pitfalls mapped 1:1 to executable guards in `verify_release.py`, `tablet_selfcheck.py`, `elden-pack-boot.sh`, `tests/test_verify_release.py`, `tests/test_elden_ota.py`, and `tests/test_haptic_recovery.py` |
| [`config/experiments.jsonl`](../config/experiments.jsonl) | Compact JSON-Lines bring-up ledger (`#1..#N`, profile, 8-char SHA-256, status, concise hardware outcome) |
| [`config/roadmap.toml`](../config/roadmap.toml) | Structured project roadmap spec (`T1_near` / `T2_mid` / `T3_long`): chartered tracks, upstream/reference sources, safety gates, and hardware acceptance criteria |
| [`patches/v0.17.0-elden/`](../patches/v0.17.0-elden/series) | Subsystem-split pure-text patch series (8 patches, 218 files, 0-fuzz, zero binary placeholders) on top of upstream `v0.17.0` (`8ba1bacd`, Metal 4 TurnipMetal) |
| [`docs/PERFORMANCE_OPTIMIZATION_SPEC.md`](PERFORMANCE_OPTIMIZATION_SPEC.md) · [`USB_HOST_DEBUG_SPEC.md`](USB_HOST_DEBUG_SPEC.md) · [`PREBUILT_AND_INSTALLER_SPEC.md`](PREBUILT_AND_INSTALLER_SPEC.md) | Perf ledger (Waves 1–16), USB-C debug spec, and Zero-Linux prebuilt/installer spec (Plans A & B) |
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
   (`elden-ota` backs up to `EFI/DARWIN/BOOT.PREV.BIN` for native UEFI `macos_nvram` 2-fail auto-rollback, clears `ErhaiBootMailbox`, and clears `autoLoginUserScreenLocked` unless `--keep-screen-lock` is passed. `EldenStatus` detects firmware 80% BATTMGR charge holds via `0x30 prop=24..26` and exposes an explicit one-click unlock via `elden-clear-fw-charge-ctrl=1` (`0x31 prop=24=0`, 0 boot auto-writes). When updating `EldenStatus.app`/`elden-refreshd`/`elden-ota`, replace in place and run `launchctl kickstart -k` without deleting existing `LaunchAgents/*.plist` so macOS BTM preserves its UUID.)
6. **Key board boot-args, runtime sysctls & camera CLI (`KNOWN_GOOD 9ad51f6b`, `33/33` live selfcheck)**:
   - Storage / Touch / CPU / Camera AF: `native-ufs-wb=1 native-ufs-deliver=1`, `elden-touch-dma=1 elden-touch-dma-hz=16000000`, `ml-timeout-debug-ack=0`, `elden-cam-af=1`.
   - Runtime tuning sysctls: `machdep.native_ufs_deliver={0,1,2}`, `kern.erhai_cpu.{interactive_floor_mode,up_rate_limit_us,down_rate_limit_us,thermal_smooth}`, `machdep.sm8750_wifi_{tx_opt,idle_tick,ps,poll_adapt}`, `kern.elden_dp_audio={0,1}`.
   - Camera CLI: `erhai-camera --rear|--front OUT.png [--frames N] [--focus 0..1023|--af] [--no-cal] [--no-chromatix]`, and standalone RO dump `erhai-camera --dump-eeprom rear|front [OUT.bin]`; CMIO plist kill-switches: `EepromCalibration` & `ChromatixPipeline` under `org.erhai.camera.extension`.
7. **Run all CI & consistency gates** (docs/pitfalls, Python unit tests, & C++ ASan+UBSan host tests):
   ```bash
   python3 scripts/check_docs_and_pitfalls.py && python3 -m unittest discover -s tests && bash scripts/run_upstream_host_tests.sh
   ```

## Adding a New Hardware Discovery or Fix

1. Add an executable guard in `scripts/verify_release.py`, `scripts/tablet_selfcheck.py`, or `tests/test_verify_release.py`.
2. Register it in `config/pitfall_registry.toml` (with `guards = [...]`).
3. Append one JSON line to `config/experiments.jsonl` after real-hardware verification.
4. Keep `boards/elden/`, `config/elden_config.toml`, and `patches/v0.17.0-elden/` strictly free of personal paths, serials, SSIDs, or LAN IPs.
