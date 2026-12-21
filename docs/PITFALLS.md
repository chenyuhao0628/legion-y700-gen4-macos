# Real-Hardware Pitfalls & Engineering Safeguards / 真机踩坑复盘与防呆守则

Every item below was hit on real `TB322FC` (`elden`) hardware during bring-up and subsequently encoded into `scripts/verify_release.py` or `scripts/tablet_selfcheck.py`.

---

## 1. Never Set `native-gop-display-builtin=0` When Touch Is Enabled
- **Symptom**: Setting `native-gop-display-builtin=0` exposes rotation options as an external monitor, but macOS 27.3 `WindowServer` stops routing direct-touch events from `ErhaiTouch` (`DisplayIntegrated + Built-In`).
- **Fix & Guard**: Always keep `native-gop-display-builtin=1` (hard-enforced in `verify_release.py`). Rotate display and touch coordinates in lockstep via:
  ```bash
  python3 scripts/tablet_selfcheck.py --rotate 90
  # Runs: launchctl asuser $(id -u erhai) /opt/erhai/libexec/sm8750-rotated --set 90 --touch
  ```

## 2. Idle Display Sleep Leaves Black Screen Unrecoverable (Until Button/DPU Wake)
- **Symptom**: Once macOS idles into display sleep, `NativeGopDisplay` reports `"sm8750-display-power" = No`. Without an adapted power-button / DPU wake driver, touching the screen or pressing buttons will not wake the panel.
- **Fix**: Immediately after boot, disable sleep and keep a background `caffeinate` process alive via USB `DBG3` (note that `nohup` is not present in the minimal rootfs, so use a subshell `&`):
  ```bash
  python3 scripts/tablet_selfcheck.py --keep-awake
  ```

## 3. Watchdog `erhai-boot-guard=180` Can Trip After Unclean Power-Off
- **Symptom**: After a hard power-off (holding Power + Vol-), APFS `fsck` on the next boot takes 10–40 seconds longer, pushing `WindowServer` launch close to 180s and causing the boot guard to reboot the device.
- **Fix & Guard**: `elden-pack-boot.sh` defaults to `erhai-boot-guard=300` (`verify_release.py` hard-blocks `< 180` and warns on `< 300`). Before shutting down or entering 9008, run `python3 scripts/tablet_selfcheck.py --sync` to flush APFS cleanly.

## 4. USB-C Cold Boot Enumeration Requires `sm8750-usb-cold-steps=0x15` (Forbid Bit 1)
- **Symptom**:
  - `0x14` skips bit 0 (`kStepRails`), leaving `ldod2`/`ldob15`/`ldob5` unpowered so the host never sees USB serial or NCM.
  - Enabling bit 1 (`kStepRepeater`) touches the OnePlus PMIC `@fd00` repeater, which does **not** exist on `elden` (`elden` uses an external NXP PTN3222 on I2C5 `@4f`).
- **Fix & Guard**: Use `sm8750-usb-cold-steps=0x15` (`kStepRails | kStepPhy | kStepRcg`, bit 1 strictly cleared — hard-checked by `verify_release.py`) and plug into the **long-edge USB-C port** (`TLMM GPIO 29` low). `ERHAIDBG1`/`ERHAIDBG3` and CDC-NCM enumerate reliably ~48–52s after boot.

## 5. WCN7851 Wi-Fi Joins Only When All 11 `TB322FC` Protocol Patches Are Present
- **Symptom**: AP scanning, WPA3-SAE authentication, association, and EAPOL M1 reception all succeed, but the very first TX frame (EAPOL M2) crashes the WCN7851 firmware (`Q6-SFR: ExIPC cause=600a` + `SMMU bank 81 fsr=0x400`), hanging the macOS Wi-Fi dialog for ~8s before re-prompting for the password.
- **Fix**: Apply all 11 `qca_cld3_peach_v2.ko` ABI adjustments in [`patches/onepluspad-2pro-macos-v0.14.0-elden.patch`](../patches/onepluspad-2pro-macos-v0.14.0-elden.patch) (summarized in [ARCHITECTURE.md](ARCHITECTURE.md)) and verify all 6 Lenovo `modem_a ::/image/peach/` firmware hashes with `scripts/verify_release.py`.

## 6. TB322FC EDL 9008 Entry Key Sequence
- **Symptom**: Holding both Vol+ and Vol- while plugging USB-C (the common Qualcomm sequence) does **not** enter EDL 9008 on `TB322FC`.
- **Verified Sequence**:
  1. Unplug USB-C;
  2. Power off completely (if running, hold **Power + Vol-** ~10s until black screen);
  3. Release, then hold **ONLY Vol+** and plug into the **long-edge USB-C port** for 3–5 seconds.

## 7. 9008 Flashing Stability Over USB Hubs
- **Symptom**: Flashing 1 GiB `macos_esp` through a USB hub or USB 2.0 cable may intermittently hit `qdl: bulk write failed: Input/Output Error` mid-transfer (harmless, as `flash_esp.xml` only targets `macos_esp` and `macos_nvram`).
- **Fix**: Connect directly to a native host USB-C port with a short data cable (~340 MiB/s, finishes in ~6 seconds).

## 8. Never Apply `pat_rotate()` to Finger Contacts in `Nt36536.cpp` (Double-Rotation Trap)
- **Symptom**: Adding `pat_rotate()` to `ErhaiTouchHID::processContacts()` and rotating with `sm8750-rotated --set 90 --touch` rotates finger touches **twice** (driver +90° + macOS `BackBoard` +90° = 180° inverted/scrambled coordinates).
- **Root Cause**: `TouchNative.h` uses macOS native direct-touch (`ErhaiTouchNativeDisplayIntegrated = Yes` + `ErhaiTouchNativeDisplayUUID = 4E474F50-4449-5350-0000-000000008750`). macOS `BackBoard` **already rotates finger coordinates automatically** whenever `MPDisplay -setOrientation:` rotates display `0x1`. The `erhai-touch-rotation` property is strictly for the active stylus (`ErhaiStylusHID`), not fingers.
- **Automated Regression Tests**:
  - `tests/test_verify_release.py::TestEldenPatchRegressionInvariants::test_nt36536_never_double_rotates_finger_touch` (fails CI if `pat_rotate(` or `pat_latch(` is ever added to `Nt36536.cpp`);
  - `scripts/tablet_selfcheck.py --offline` (static patch invariant check) and `--live` (verifies `ErhaiTouchNativeDisplayIntegrated = Yes` and `ErhaiTouchNativeDisplayUUID == NativeGopDisplay.IOMFBUUID`).

## 9. `autoLoginUserScreenLocked = 1` + Lock-Screen OSK Trap
- **Symptom**: Hard-powering off or rebooting while macOS is locked leaves `autoLoginUserScreenLocked = 1` in `/Library/Preferences/com.apple.loginwindow.plist`. On the next boot, macOS auto-logs in `erhai` behind `LWDefaultScreenLockUI`, where Aqua's `Assistive Control` virtual keyboard is blocked by Secure Event Input — tapping keys fires `sendAction:` locally but never submits the password to `loginwindow`/`opendirectoryd`.
- **Fix & Automated Check**:
  - `scripts/tablet_selfcheck.py --sync` automatically deletes `autoLoginUserScreenLocked` before `sync; sync`;
  - `scripts/tablet_selfcheck.py --keep-awake` sets `com.apple.screensaver idleTime = 0` and `askForPassword = 0` in addition to `pmset displaysleep=0` + `caffeinate`;
  - `scripts/tablet_selfcheck.py --live` flags `autoLoginUserScreenLocked = 1` as a `[FAIL]` before reboot.

## 10. `GopShot.h` Panel Dimensions Hardcoded to `3392×2400` (`gop-shot` `ENXIO`)
- **Symptom**: Running `/opt/erhai/bin/gop-shot` on `elden` even with `native-gop-display-shot=1` fails with `gop-shot: no readable scanout` (`ENXIO`).
- **Root Cause**: `userland/gop-shot/GopShot.h` hardcoded OnePlus Pad 2 Pro's `3392×2400` instead of `elden`'s `1904×3040`, and `NativeGopDisplay::shotSysctl()` only fell back to GOP boot scanout on `kIOReturnNotFound` rather than any non-success when `Sm8750Dpu` is registered without active DPU flips.
- **Fix & Automated Test**: Patched `GopShot.h` to `1904×3040`, fell back to `shotRead()` on `result != kIOReturnSuccess`, rebuilt matching userland `gop-shot-elden`, and locked both in `tests/test_verify_release.py::TestEldenPatchRegressionInvariants::test_gop_shot_dimensions_match_elden_panel`.

## 11. `Policy.h` Power-Key Display Wake Blocked When `sm8750-sleep=0`
- **Symptom**: With `erhai-buttons=2 sm8750-policy=2` and `sm8750-sleep=0` (default safe bring-up), pressing the physical Power key while the display is off (`sm8750-display-power = No`) does nothing.
- **Root Cause**: `Sm8750Policy/Policy.h` returned early on `if (!in.sleepOn)` **before** checking `if (in.screen == Screen::off)`.
- **Fix & Automated Test**: Moved `if (in.screen == Screen::off)` above `if (!in.sleepOn)` (verified 1.1 ms hardware wake) and locked in `tests/test_verify_release.py::TestEldenPatchRegressionInvariants::test_policy_screen_off_wakes_with_sleep_disabled`.

## 12. Boot-Args > 896 Bytes Split Into ADT `/chosen/erhai-boot-args`
- **Symptom**: Once Phase 3 boot-args pushed the kernel command line past 896 bytes, `boot-build-kc.py` split the tail into ADT `/chosen/erhai-boot-args`, causing naive `CommandLine`-only parsers to miss trailing guard flags.
- **Fix & Automated Test**: `scripts/verify_release.py` parses and merges both `CommandLine` and `/chosen/erhai-boot-args`, covered by `tests/test_verify_release.py::TestEldenSafetyGates::test_adt_split_boot_args_merging`.
