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

---

## 13. 8.8" `elden` Inheriting 13.2" `erhai` Thermal Limits (`cpuPassive = 118°C`) → Silent Over-Temperature Hard Reset (P0)
- **Symptom**: On warm consecutive boots (even on unchanged `KNOWN_GOOD`), the tablet hard-resets ~300s after boot right as the graphical desktop comes up — with **zero kernel panic** and **zero `DiagnosticReports`**.
- **Root Cause & Hardware Evidence (`ERHAIDBG1` passive capture)**:
  - `drivers/soc/thermal/ErhaiThermalBoard.h` inherited OnePlus Pad 2 Pro's 13.2" chassis thresholds (`cpuPassive{118000, 8000}`, `gpuPassive{105000, 5000}`, `xoPassive0{88000, 8000}`, `xoPassive1{90000, 10000}`).
  - Live `ERHAIDBG1` telemetry right before reset showed: `TSENS0 = 104.2°C`, `TSENS1 = 105.8°C`, `GPU = 85.3°C`, `XO = 53.1°C`, while `Sm8750Thermal` stayed at `thermal state 0 (states 0/0)` (zero throttling). Eleven seconds later Qualcomm's hardware thermal shutdown (~110–115°C on the 8.8" chassis) tripped.
- **Fix & Automated Guard**:
  - Lower `ErhaiThermalBoard.h` passive trips for 8.8" `elden` to `cpuPassive{85000, 5000}`, `gpuPassive{85000, 5000}`, `xoPassive0{52000, 4000}`, `xoPassive1{56000, 4000}`.
  - Guarded by thermal threshold parser tests in `tests/test_verify_release.py` (`cpuPassive <= 95°C`, `xoPassive0 <= 60°C`) and live `THERM` checks in `scripts/tablet_selfcheck.py --live`.

## 14. `NativeGopDisplay::composeBand()` Per-Frame `IOMalloc(194 KB)` Kernel-Map Contention (P0)
- **Symptom**: Implementing 16×16 tiled 90° scanout rotation by calling `IOMalloc(lineBytes * 16)` (~194 KB) inside `composeBand()` per worker per frame slows boot (`WindowServer` delayed to ~216s) and amplifies CPU heat.
- **Root Cause**: Allocations > 32 KB in XNU `IOMalloc()` fall back to `kmem_alloc` / `kmem_free`, taking the global `kernel_map` lock and issuing 8-core TLB shootdowns on every frame.
- **Fix & Automated Guard**: Pre-allocate per-worker rotation scratch buffers once at driver init so `composeBand()` does zero per-frame allocations; guarded by static invariant checks in `tests/test_verify_release.py` and `scripts/tablet_selfcheck.py --offline`.

## 15. macOS 27.3 `Assistive Control` Native Bug Under Software `90°` Rotation (`AXESidecarTouchEvent`)
- **Symptom**: At `0°` portrait, Apple's `Assistive Control` virtual keyboard types accurately. At `90°` landscape via `sm8750-rotated`, normal AppKit windows receive 100% accurate touch coordinates, yet `Assistive Control` mis-maps keys by 90° (tapping `-` triggers media mute at `+121ms`, tapping `⇪`/`a` misses the panel entirely, and tapping *outside* the keyboard triggers brightness-down at `+3ms`).
- **Root Cause (verified by disassembling tablet macOS 27.3 `Assistive Control.app`)**:
  - macOS 27.3 unconditionally registers `registerSidecarTouchEventListener:listenOnly:YES` → `eventTapManager:passivelyTappedSidecarTouchEvent:withProxy:`, which feeds raw unrotated `[path pathLocation]` straight into `denormalizePoint:toScreen:` (`1520×952`) without applying `CGDisplayRotation = 90°`.
  - Meanwhile `ACAPPanelWindow -sendEvent:` calls `_isDirectTouchClickOnButtonView:` to actively drop AppKit's accurately-rotated emulated clicks.
- **Workaround & Root Fix**:
  - **Userland workaround**: Custom floating AppKit OSK (`EldenOSK.app`, requires macOS 27.3 Accessibility "覆盖系统保护" approval; avoid ad-hoc re-signing so TCC CDHash remains intact).
  - **Kernel root fix (SIP-safe)**: Pair `native-gop-display-rotate=90` (exposing native `0°` `3040×1904` landscape to macOS) strictly with `erhai-touch-fixed-rotate=90` (and reset persisted `WindowServer` rotation to `0°` before reboot).
  - **Hard Gate**: `scripts/verify_release.py` hard-blocks any `BOOT.BIN` where `native-gop-display-rotate=90` and `erhai-touch-fixed-rotate=90` are not paired in lockstep.

## 16. `Assistive Control` Preference Domain Case & `launchd` Overwrite Trap
- **Symptom**: Editing `com.apple.AssistiveControl.virtualkeyboard` (lowercase `k`) has no effect; killing `Assistive Control` with `SIGTERM` lets it write its old coordinates back before `launchd` restarts it.
- **Fix**: The real domain uses capital **`K`**: `com.apple.AssistiveControl.virtualKeyboard`. Stop/SIGKILL cleanly before editing and always verify the resulting frame via `CGWindowList` or `gop-shot-elden`.

## 17. `AW99706` Backlight: Clear-On-Read Latched Faults, Zero-Slider Blackout & Wake Error
- **Symptom 1**: UEFI leaves clear-on-read fault bits (`open=0x3c`, `flags=0x09`) latched on `AW99706`; failing on the first read aborts probe with `err=-5`. **Fix**: Clear-on-read then re-read live status before failing.
- **Symptom 2**: Dragging Control Center brightness to 0% wrote `code=0`, turning the awake screen completely black. **Fix**: Clamp awake minimum to `code = 35` (`2.134 nits`) while still clearing `0x0d bit 7` (true dark) on display sleep.
- **Symptom 3**: Occasional transient `elden-aw99706-error = -5` observed immediately after wake when `applyAw99706()` failed on latched clear-on-read bits. **Fix**: Perform a single clear-on-read re-read inside `applyAw99706()` while still aborting with `-5` (zero I2C writes) on persistent faults — verified **0 errors across 11+ sleep/wake cycles** (`53530c9c`), guarded by `check_aw99706_apply_clear_on_read()` and `tablet_selfcheck.py --live` (`BL`).

## 18. `WCN7861` Bluetooth Brahma v2: IBS `0xfd → 0xfc`, `capturePeri`, and 6 `_BCM_ByteStreamEventParser` VSCs
- **Symptom 1 & 2 (Bring-up steps 402 & 404)**: Both TME-L ready wait and the tail of `brhbtfw20.tlv` 903-segment download stall if the host fails to reply `0xfc` (WAKE_ACK) to controller IBS `0xfd` (WAKE_IND).
- **Symptom 3 (Live H4 stall)**: Both `brhperinv20.bin` and `brhbtnv20.bin` set `tag 27 = 01 01` (IBS enabled), yet `BtBringup.h::controllerUp()` reset `capturePeri = false` on completion, causing `bluetoothd`'s initial `HCI_Reset` to time out. Keeping `capturePeri = true` yields zero drops (`IBS=0`, `resyncs=0`).
- **Symptom 4 (`VSCommandStall ErrorCode: 247` every 15s)**: After `Stack initialization complete`, `bluetoothd` sends `0xfce2` (`p=42 00 00 00 01`, `_BCM_OlympicDisableDiagDebugEventWakeUpAP`). Its parser `_BCM_ByteStreamEventParser` requires **≥2 bytes of payload after `status`** (`evLen >= 9`) or it logs `Invalid data size 0`, skips `hlCb`, and stalls 15s.
- **Fix & Guard**: Return `status=0x01` + ≥2 B payload (`evLen=9..11`) for all **6** `_BCM_ByteStreamEventParser` VSCs (`0xfce2`, `0xfc4d`, `0xfd1b`, `0xfd21`, `0xfe07`, `0xfe64`) in `ErhaiBtHciShim.h`, locked by `hci_shim.cpp` and regression tests.

## 19. Apple Silicon Power-Key Short-Press Display Sleep (`pmset displaysleepnow` vs `IODisplayWrangler`)
- **Symptom**: Calling kernel `IODisplayWrangler::IORequestIdle` returns `kIOReturnSuccess` (`0x0`) without turning off the display.
- **Root Cause**: Disassembly of macOS 27.3 `/usr/bin/pmset` shows Apple Silicon display sleep calls userland WindowServer private API `_SLSDisplayManagerRequestDisplaysIdle`.
- **Fix**: `Sm8750Policy` publishes `sm8750-policy-display-sleep-seq`, watched by a minimal LaunchDaemon (`elden-powerkey-sleep`) that invokes `pmset displaysleepnow`.

## 20. Incremental Compilation, Wi-Fi & Serial Tooling Traps
- **Driver-specific macros**: Generic `elden-compile-driver.sh` does not automatically supply custom flags from `tools/build-support/drivers.py` (e.g., `-DELDEN_BT_WCN7861` for `Sm8750Bluetooth`, `-DNATIVE_GOP_IOMFB_ABI=2` + `userland/gop-shot` include for `NativeGopDisplay`). Always verify against `drivers.py`.
- **Wi-Fi SSID/PSK**: `Sm8750Wifi` SSID matching is case-sensitive (`MyWiFi` ≠ `mywifi`); after updating `/private/var/db/sm8750-wifi/profile`, restart `sm8750-wifi-supplicant` so it reloads the PSK.
- **USB `DBG3` & tablet rootfs**: Keep serial commands `< 220` chars (enforced by unit test); note `DBG3` helper sends `\x03` before each command (which kills foreground jobs like `sm8750-wifi-join`); never invoke `python3` on the tablet (no Xcode CLT).
- **macOS `qdl` SIGSEGV**: Occasional `qdl` segfault during USB re-enumeration occurs before any write; simply re-run `flash_esp.sh`.

## 21. WCN7861 `WifiDp.h` Paged Link-Descriptor Cookie OOB Kernel Panic (P0)
- **Symptom**: Even with `85°C` thermal throttling and an external cooler attached (`XO ~33°C`), connecting Wi-Fi triggers a sudden reboot ~2–5 minutes after boot with *zero* panic text visible on `ERHAIDBG1` (the last lines always show `Sm8750AirLink` / `awdl0` activity).
- **Forensic Proof (via `erhai-reset-cause-sdam=0x6e` + `erhai-panic-record=0xc2200000`)**:
  - `machdep.sm8750_last_reset` reported `kernel panic (SDAM2 0x6e = 0x70)`.
  - `machdep.sm8750_last_console` captured an intact `Kernel data abort` (`esr=0x96000007`) at `Sm8750Wifi::sm8750wifi::dpdetail::countOwnedLinkChain + 0xc0` called from `level8Turn()` on `kHttErrDst` (AWDL / non-AST frame entrance ring), reading `far = dp.linkVa + 0x4680c80 + 4 + 7` (`0x8d019 × 128` = **+70.5 MiB out-of-bounds**!).
  - Why USB `ERHAIDBG1` never printed the panic: `Sm8750Dwc3` stops polling USB the instant XNU enters `panic()`, making a kernel panic look like a silent hard reset unless `erhai-panic-record` is enabled in ramoops (`0xc2200000`, disjoint from `pstore-console=0xc2000000`).
- **Root Cause**: When porting WCN7861's paged idle-link cookie encoding `(((i / 32) + 0x400) << 9) | (i & 31)` to `WifiDp.h`, `isOwnedLinkAddr()` decoded `(page - 0x400) * 32 + (cookie & 31)`, but 4 other sites still multiplied raw `cookieOf(...)` / `curHi >> 12` (`>= 0x80000`) by `kDpLinkDescBytes` (128): `isOwnedLinkDesc()`, `countOwnedLinkChain()`, the `reoExc` loop, and the `errDst` chain walk.
- **Fix & Guard**: Introduce a single `decodeLinkCookie(cookie, dp.linkDescs, indexOut)` helper (validating `page >= 0x400u`, `(cookie & 0x1ffu) < 32u`, and `index < linkDescs`) and use it at all 5 decode/index sites while returning original raw `curLo/curHi` to hardware `SW2WBM0`. Guarded statically by `check_wifi_link_cookie_patch()` in `scripts/verify_release.py`, `scripts/tablet_selfcheck.py` (`--offline` + live `RESET` black-box check), and `tests/test_verify_release.py`.

## 22. `drivers.py:video_driver()` Hardcoded `boards/erhai` & `sm8750-dpu-ahb-vote=1` Boot Loop
- **Symptom**: Enabling `sm8750-video=6` with unpatched `drivers.py` embeds OnePlus `vpu35_4v.mbn` (`4fbe0a97...`), which fails Lenovo TZ/PAS authentication. Separately, mixing `sm8750-dpu-ahb-vote=1` with `sm8750-video=6` while `Sm8750Dpu` still uses OnePlus `ErhaiDpuBoard.h` caused a verbose boot hang before USB enumeration.
- **Fix & Guard**: Patch `video_driver()` to respect `ERHAI_BOARD`, deploy stock Lenovo `vpu35_4v.mbn` (`a4ffc2ce...`) to writable `/Library/Firmware/Sm8750Video-elden/vpu35_4v.mbn` (zero touch to `sda19`), enforce the N4 binary gate in `verify_release.py` (requiring Lenovo `vpu35` hash and banning OnePlus `4fbe0a97...`), and strictly isolate one new hardware subsystem per flash.

## 23. `NativeGopDisplay` 43 ms/Frame Uncached WC `fScanout` Readback & `ErhaiTouch` 2.8 s Wake Reload Freeze
- **Symptom 1 (Display capped at ~19 FPS)**: Even with 6 copy threads and zero-alloc 64-bit tiled transpose, `NativeGopDisplay` logged `copies mean = 52 ms`. Root cause: `sample = full && (!refresh || thumb)` executed `476 × 760 = 361,760` strided `volatile uint32_t` reads from uncached Write-Combining `fScanout` on a single core **every single frame** (~43 ms wasted), while `fCopyMode = 0` read GPU IOSurfaces uncached (~40 ms CPU-sum).
- **Symptom 2 (Touch dead for 2.8 s after screen wake)**: `ErhaiTouchWake.h` unconditionally set `forceReload = true` on `Asleep → Wake`, re-downloading 254 KB SPI firmware (`500 ms + 2,269 ms`) even though TDDI SRAM never lost power under `sm8750-dpu-panel=0`.
- **Fix & Guard (`d13439ec`)**: Gate `sample` on `full && (!fFirstLitLogged || thumb)` + enable `native-gop-display-copy=2` (cuts mean copy from **52.2 ms → 3.85–4.31 ms**, **84 FPS peak**, 0 drops); add `TouchWakeMachine::reloadOnWake = (sm8750-dpu-panel == 1)` so alive SRAM skips reload via `checkFirmwareAlive()` in **~1–2 ms** while still falling back automatically if SRAM resets. Covered by host `wake.cpp` tests and workspace regression guards.

## 24. Dual-Port USB-C UCSI `UCSIError = 4`, `drivers.py:usb_host()` Hardcoding, `repeaterMode()` & Short-Edge Input Power Telemetry
- **Symptom 1 (Short-edge plug breaks long-edge UCSI with `UCSIError = 4`)**: `TB322FC` ADSP exposes **2 UCSI connectors** (`Connector 1` = long-edge full USB 3.x/DP port, `Connector 2` = short-edge USB 2.0/charging port). Upstream `ChargeContract.h:378` assumes a single-port tablet and immediately fails with `SM8750_CONTRACT_CCI (4)` whenever `CCI[7:1] == 2`, dropping `ConnectorStatusKnown` to `No`.
- **Symptom 2 (OnePlus board leak & PMIC repeater writes)**: `drivers.py:usb_host()` hardcoded `boards/erhai/board.toml` (leaking `wcd9395-usbss` and PMIC repeater tuning), and `Sm8750Dwc3::repeaterMode()` unconditionally attempted SPMI writes to nonexistent PMIC `0x7fd` during role handoff.
- **Symptom 3 (Short-edge charger shows ~0.1 W `SystemPowerIn` while actually fast-charging)**: Qualcomm's `PBM_USB_VOLTAGE`/`PBM_USB_CURRENT` fields report the primary long-edge USB1 path (`5.9 V × 0.012 A ≈ 0.07 W` when long-edge is in OTG host mode), whereas short-edge charging routes via the secondary `WLS` input path — the battery fuel gauge still shows real net pack charging (`NetChargeCurrentUA = +3.06 A`, ~12 W+ into pack).
- **Fix & Guard (`dd833956`)**:
  1. Add `Sm8750ContractDrainOther` in `ChargeContract.h` so multi-port PPMs (`cap_connectors > 1`) drain & ACK sibling connector notifications (`GET_CONNECTOR_STATUS(2)` + `ACK_CC_CI`) without invalidating Connector 1's snapshot (verified by `dualConnectorDrain()` host TDD and live dual-port dock + `+3.06 A` short-edge charging).
  2. Respect `ERHAI_BOARD=elden` in `drivers.py:usb_host()`, export `repeaterCount = 0` (`none-elden-ptn3222`) in `board-header.py`, guard `Sm8750Dwc3::repeaterMode()` behind `cold::kStepRepeater`, and keep `ErhaiPower` strictly read-only (`ELDEN_POWER_READONLY=1`, opt-in `erhai-ucsi-observe=1`, `erhai-port-events=0`).

## 25. Verbose `-v` 22.1 MiB Uncached WC Framebuffer Scroll Stall (`5m 56s → 15.96s`) & `iSCPreboot` 30 s Wait
- **Symptom**: Desktop cold boot took 4.5–6 minutes (`356 s` `boottime -> Dock`, `WindowServer` delayed to `268 s`, single `posix_spawn(WindowServer)` stalled `21.6 s`, `erhai-boot-guard` timer gap `12.9 s`).
- **Root Cause**:
  1. **Primary (`~308 s`)**: `elden-pack-boot.sh` hardcoded `-v`, whereas upstream `onepluspad-2pro-macos` omits `-v` on persistent desktop boots. With `-v`, XNU `PE_create_console()` selects `kPETextMode`, scrolling the uncached Write-Combining `1904×3040×4 = 22.1 MiB` framebuffer synchronously (~0.6–0.7 s/line) until `WindowServer`'s first frame. Removing `-v` switches to `kPEGraphicsMode` while `console_pstore_put()` and `ERHAIDBG1` continue capturing 100% of kernel logs.
  2. **Secondary (`30.07 s` / 63% of remaining boot)**: `apfs_boot_util: mount_phase_one` retries 10 × 3 s looking for role `0x10` (`iSCPreboot`) in `Apple_APFS_ISC` (`disk3`), which `mkapfs` created at 1 GiB with `nx_max_file_systems = 2` (`xART` + `Hardware`).
- **Fix & Guard (`64ad04b7` → `130ef481`)**:
  1. Default desktop profiles in `elden-pack-boot.sh` to quiet graphics boot (no `-v`, keeping `--verbose` and `minimal_9` opt-in) and enforce via `test_verify_release.py` (`356 s → 47.8 s`, **7.4× faster**).
  2. Raise `nx_max_file_systems: 2 -> 4` on `disk2s1`'s 11 `NXSB` blocks offline (or format with `ISC_BYTES = 1536 MiB`), then add `disk3s3` via native `diskutil apfs addVolume disk3 APFS Preboot -role B -nomount` (`fsck_apfs -n -l` 0 errors). Verified live: `mount-phase-1` dropped **`62.1 s → 0.034 s`**, `kern.boottime -> WindowServer` **`9.95 s`**, `kern.boottime -> Dock` **`15.96 s` (22.3× faster, full reboot 32.3 s)**, with `lp-sip0 = 0x6f` disabling all 7 SIP flags (`csr_get_active_config() = 0x86f`).

## 26. `s2idle` `state=3 (ss3)` / Default `gpu-suspend-rails=0` Black-Wake Without DPU C-PHY Cold Panel Restore
- **Symptom**: Enabling `sm8750-sleep=1 sm8750-sleep-state=3` on `TB322FC` cleanly reserves `LLCC ISLAND1 (0x7fffffff/0)` at EARLY_BOOT and hits **96.5% `CXSD` + 96.6% `DDR` collapse** (`28.97 s / 28.99 s` out of `30.00 s` asleep, `aborted=0`), and software resumes 100% cleanly (`AW99706 code=1539 err=0`, `NativeGopDisplay` 100 FPS non-black swaps, `SystemPowerIn 1.85 W → 9.28 W`), yet the physical LCD remains completely black until reboot.
- **Root Cause**:
  1. `sm8750-sleep-state=3 (ss3)` replays APPS RSC's RPMh sleep set, collapsing `CX` and `DDR`; additionally, `Sm8750Gpu.cpp` defaults `sm8750-gpu-suspend-rails` to `0` (dropping `CX/MX` during suspend).
  2. Until `Sm8750Dpu` is adapted to `elden`'s bonded dual-DSI + 3-trio C-PHY + DSC 1.2 panel cold-restart sequence (`sm8750-dpu-panel=1`), collapsing `CX/DDR` breaks the bootloader-initialized MDSS/DSI video-mode scanout link with nothing to rebuild it on wake.
- **Fix & Guard (`6f175d5a` → `e66cdf08` → `bc475ec5`)**:
  1. Without `Sm8750Dpu` C-PHY cold restore, lock to `sm8750-sleep-state=2` + `sm8750-gpu-suspend-rails=0x140` + `sm8750-sleep-wake=0x1`; once `elden` `CSOT PP8807HB1-1` `Sm8750Dpu` Depth 3 cold restore is verified, upgrade to `sm8750-dpu=2 sm8750-dpu-cold=3` + `sm8750-sleep-state=3` + `sm8750-gpu-suspend-rails=0` (`bc475ec5`).
  2. Hard-enforced in `scripts/verify_release.py` (requiring `org.erhai.driver.Sm8750Dpu` + `sm8750-dpu>=2` + `sm8750-dpu-cold>=3` before permitting `state>=3` or `gpu-suspend-rails=0`, and blocking hall/kbd wake bits) and locked by `test_blocks_s2idle_ss3_or_zero_gpu_rails_without_dpu_panel`.

## 27. Portrait DPU SMMU `slot_bytes` Overflow & Dead Touch After `sm8750-dpu-cold` Power-Off
- **Symptoms**:
  1. Widening `max_render_w = max_render_h = 4096` for 90° portrait panels (`ph > pw`) in `drivers/soc/display/dpu/board-header.py` *before* computing `needed_bytes` inflated `slot_bytes` from `64 MiB` to `128 MiB`, tripping `DpuSmmu.h:92` `static_assert(805306368 <= 536870912)`. Meanwhile `drivers.py:205` hardcoded `boards/erhai/board.toml` (OnePlus `vsp=111/vsn=14`).
  2. Bonded dual-DSI `NT36536` panels can suffer occasional first-DCS timeouts on cold wake (`elden-linux` Q28).
  3. After verified Depth 1/2/3 cold wakes (`c3926ae0`), the screen lit up cleanly at 120 Hz, but touch was completely dead (`TouchWakeAliveSkips=3, TouchWakeReloads=0`) because `Nt36536.cpp` only forced reload when `sm8750-dpu-panel=1`, ignoring `sm8750-dpu-cold>=1` even though `ldob12`/`VSP`/`VSN` power-off wipes TDDI SRAM.
- **Fix & Guard (`bc475ec5`)**:
  1. Populate `boards/elden/board.toml` (`CSOT PP8807HB1-1`, `vddio="ldob12"`, `vsp_gpio=72`, `vsn_gpio=73`, `reset_gpio=98`, 37 DCS commands), compute `needed_bytes` before widening `max_render_w` in `board-header.py`, and add bounded 3-attempt reset+retry in `DpuCold.h::panelOn()` (`cold-path` 184/184 PASS on both `erhai` & `elden`).
  2. Add `dpuColdEnabled = (sm8750-dpu>=2 && sm8750-dpu-cold>=1)` + `coldWakeReloadPending` in `Nt36536.cpp`, armed exclusively on `kIOMessageSystemHasPoweredOn` (preserving 1 ms alive-skip on shallow display-off while auto-reloading 254 KB TDDI FW in `2.31 s` after cold sleep). Locked by `test_dpu_cold_path_and_touch_cold_wake_reload_invariants`.

---

## 28. `Sm8750Sensors` on `TB322FC`: `ERHAI_BOARD` Header, Lenovo `json.lst`, and Native Landscape `mount_matrix` (P1 — Fixed)
- **Symptoms**: (1) Upstream `drivers.py` hardcoded `boards/erhai/board.toml` for `Sm8750Sensors`; (2) `SensorsLoad.c` only checked OnePlus's `/odm/etc/sensor/config/json_list`, rejecting Lenovo's `/vendor/etc/sensors/config/json.lst`; (3) `elden-linux`'s portrait `ACCEL_MOUNT_MATRIX = [[-1,0,0],[0,1,0],[0,0,-1]]` caused normal landscape (`native-gop-display-rotate=90`) to report `left` and rotate 90° sideways.
- **Root Cause & Fix**: Respect `ERHAI_BOARD` in `sensors_driver()`, accept both `json_list` and `json.lst` in `SensorsLoad.c`, pack `EFI/DARWIN/erhai-sensors.pack` from stock `vendor_a` + read-only `persist` + `soc0`, and set landscape-calibrated `mount_matrix = [[0, -1, 0], [1, 0, 0], [0, 0, -1]]` (`PS_ACCEL_AXES="a-y-x-z"`). Verified live across all 4 orientations + native ALS (`Sm8750AlsService`) on `7cf1b355` / `e98d8860`.

## 29. Adaptive Refresh Rate VSync Resync, Sticky `/Users/Shared` Permissions & Zero-Audio `NSBeep()` Flash (P1 — Fixed)
- **Symptoms**: (1) `NativeGopDisplay`'s `VblankPeriodTracker` rejects VSync edges outside `±12.5%` of boot `fRefreshHz` during live `machdep.sm8750_dpu_mode` switches; (2) root-owned `/Users/Shared/elden-refresh.json` inside sticky (`1777`) `/Users/Shared` blocks non-root `.atomic` rename from `EldenStatus.app`; (3) with speaker kexts banned (0 audio outputs), pressing Accessibility Keyboard keys with no focused input triggers `NSBeep()` visual full-screen flash (confirmed independent of refresh switching via fixed-120 Hz A/B control).
- **Root Cause & Fix**: Expose lock-free `Sm8750DpuVsyncRequest.activeHzPtr` (`gDpuActiveHz`) so `NativeGopDisplay::vsyncAction()` instantaneously resyncs `fRefreshHz` and resets `fPeriodTracker` with `<10 ms` runtime mode switching; write `/Users/Shared/elden-refresh.json` directly in-place (`chmod 666` / `chown erhai:staff`); disable `Assistive Control` autostart (`virtualKeyboardOnOff=0`, `virtualKeyboardEnabledByAccessibility=0`).

## 30. Upstream OnePlus Leftovers: `erhai-osk` Respawn, 7:5 HiDPI Override, Unadapted Camera & `power/compile.py` Missing `ELDEN_POWER_READONLY` (P0 — Fixed & Guarded)
- **Symptoms**: (1) `/System/Library/LaunchAgents/org.erhai.osk.plist` re-enables `Assistive Control` 1 s after login because `EldenVirtualKbdHID` is marked `external=no`; (2) `desktop.py`, `drivers.py`, and `rotate.py` hardcoded `boards/erhai/board.toml`, emitting 7:5 (`3392×2400`) `DisplayProductID-8750` HiDPI presets and reading OnePlus `0x74c` instead of Y700's second USB-C thermistor (`0x147 gen3`); (3) unadapted `Sm8750Camera` + `ErhaiCameraExtension` ran in the background exposing a bogus `OnePlus Pad 2 Pro` camera wired to OnePlus GPIO/LDO rails; (4) `drivers/soc/power/compile.py` omitted `-DELDEN_POWER_READONLY=1` under `ERHAI_BOARD=elden`, silently reverting `ErhaiPower` to `oplus-battmgr` with `BatteryErrors=114` (`cbe5cdf3`).
- **Fix & Guard (`4d0e805d`)**: Honor `ERHAI_BOARD=elden` across `desktop.py`, `drivers.py`, `rotate.py`, `drivers/soc/power/compile.py` (passing `ELDEN_POWER_READONLY=1`), and `elden-pack-boot.sh`; add `native_active=[3040,1904]` + dual USB-C `[thermal]` connectors in `boards/elden/board.toml`; exclude `org.erhai.osk`/`org.erhai.camera.extension`/`org.erhai.status` from `Project` and remove unadapted `Sm8750Camera`/`Sm8750Torch`; update Display/Touch/Battery (`ELDEN-BATTERY-INTERNAL`, `7600 mAh`)/Firmware/`erhai-persist` identity to Lenovo. Locked by `test_batch5g_elden_localization_and_power_readonly_invariants`.

---

## Bring-Up Debugging Methodology & Anti-Loop Playbook

Lessons distilled from multi-hour live bring-up sessions on `TB322FC`:

1. **Always inspect the target OS binary**: Never assume the host Mac's macOS build (e.g. 27.2.1) matches the tablet's macOS 27.3 binary (`AXESidecarTouchEvent` exists in 27.3, not 27.2.1).
2. **Run a 10-second A/B control before deep disassembly**: Never test a 90° rotation bug at screen center (center is invariant under rotation!). Switch to `0°` portrait or tap asymmetric corners first.
3. **Instrument instead of blind-grepping**: If 2–3 log queries don't expose the exact failing opcode or crash, stop grepping and add ~15 lines of read-only telemetry (caught `0xfce2` in 1 boot) or run a continuous passive `ERHAIDBG1` capture (caught `105.8°C` thermal reset in 1 boot).
4. **Verify UI/preference changes empirically**: Always confirm with `CGWindowList`, `gop-shot-elden`, or `ioreg` before claiming a change took effect.
5. **Flush pitfalls to docs & tests before switching milestones**: Keep session contexts lean (~250k–300k tokens max) and encode every real-hardware discovery into `verify_release.py`, `tablet_selfcheck.py`, or `tests/test_verify_release.py`.
