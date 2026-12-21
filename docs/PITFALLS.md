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
