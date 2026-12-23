# Architecture & Hardware Delta Notes (`TB322FC` / `elden`)

This document captures verified hardware facts for the **Lenovo Legion Y700 Gen 4 (`TB322FC` / `elden`, SM8750P 16 GB + 512 GB)** relative to the upstream OnePlus Pad 2 Pro (`erhai`) baseline (`yzddmr6/onepluspad-2pro-macos v0.14.0`).

---

## 1. Route 1 (Green Lock / `flash_locked=1`) Boot Chain

1. **AVB Contract on `boot_a` (LUN4: LBA `113318`, `24576` sectors = `100,663,296 B`)**:
   - Signed with standard AOSP `testkey_rsa4096.pem` (`SHA256_RSA4096`, pubkey SHA-1 `2597c218aae470a130f61162feaae70afd97f011`).
   - `rollback_index = 0`, `flags = 0`, `rollback_location = 0` (chained by `vbmeta` parent location 3).
   - Enforced by both `scripts/elden-sign-boot.py` and `scripts/verify_release.py --boot-a`.
2. **LUN0 (`sda`, 4096 B/sector) Partition Layout**:
   - `sda1..sda15` (`6 .. 5,972,391`): Stock protected Lenovo partitions — **NEVER write**.
   - `sda16` (`userdata`): `5,972,392 .. 86,835,199` (308.47 GiB).
   - `sda17` (`macos_esp`): `86,835,200 .. 87,097,343` (1.00 GiB, 262,144 sectors) — holds `/EFI/DARWIN/BOOT.BIN` & `/EFI/UNIXNU/BOOT.BIN`.
   - `sda18` (`macos_nvram`): `87,097,344 .. 87,099,391` (8.00 MiB, 2,048 sectors).
   - `sda19` (`macos`): `87,099,392 .. 123,871,226` (140.27 GiB, 36,771,835 sectors) — APFS container (`Macintosh HD`, `Data`, `Preboot`, `VM`, `Project`).

---

## 2. Verified Hardware Deltas (`elden` vs `erhai`)

| Subsystem | OnePlus Pad 2 Pro (`erhai`) | Lenovo Legion Y700 Gen 4 (`elden` / `TB322FC`) | Required Adaptation |
| --- | --- | --- | --- |
| **Display Panel** | `2400×3392` | `1904×3040` (stride `7616`, `x8r8g8b8`, FB `0xfc800000` size `0x2b00000`) | `boards/elden/gop.toml` & UEFI DSC geometry; keep `native-gop-display-builtin=1`, rotate via `sm8750-rotated --set 90 --touch` |
| **Volume Keys** | Standard `erhai` mapping | `RESIN 0x40` = Vol-, `PM8550 GPIO6` = Vol+ (`dtbo_51.dts`) | Updated in UEFI boot menu |
| **Adreno 830 GPU** | OPLUS `gen80000_zap.mbn` | Lenovo `gen80000_zap.mbn` (`12,088 B`, cert `Elden Attestation CA1`) | Replace `zap.mbn` + pin hash in `StockFirmware.h` & `vendor-firmware.lock.toml` |
| **Touch Controller** | Novatek `erhai` FW | Novatek NT36536 on SPI4 (`GPIO 48..51`), `IRQ=162`, `RST=98`, `novatek_ts_csot_3k_fw.bin` | `ErhaiBoard.h`, `Nt36536.cpp` (`1904×3040` portrait mapping), `ErhaiTouch.json` |
| **USB-C Topology** | Single USB-C + PMIC `@fd00` eUSB2 repeater | Dual USB-C muxed by `TLMM GPIO 29` (`low` = long-edge port0, `high` = short-edge port1) + external **NXP PTN3222** on `qupv3_se5_i2c` `@4f`; same rails (`ldod2`, `ldob15`, `ldob5`) | `sm8750-usb-cold-steps=0x15` (`kStepRails \| kStepPhy \| kStepRcg`), **forbid bit 1 (`kStepRepeater`)**; use long-edge port |
| **Wi-Fi 6 (`WCN7851`)** | OPLUS `amss20.bin` | Lenovo `modem_a ::/image/peach/` 6 files (`qca_cld3_peach_v2.ko` ABI) | Replace all 6 firmware blobs + apply all 11 TB322FC protocol patches (Section 3) |
| **Backlight** | `erhai` backlight IC | `AW99706` on I2C10 (`0x00888000`, `addr=0x76`, `HWEN=GPIO 88`) | ✅ Working (`erhai-backlight=2`): clear-on-read latch re-check, awake min clamped to `code=35` (`2.13 nits`), true dark sleep (`0x0d bit 7`), paired with `elden-powerkey-sleep` (`pmset displaysleepnow`) |
| **Bluetooth** | `gngbtfw20.mbn` (`WCN7860`) | `WCN7861` Brahma v2 (`bluetooth_a` + `modem_a`: `brhperifw20`/`brhperinv20`/`tmel_peach_20.elf`/`brhbtfw20.tlv`/`brhbtnv20.bin`) | ✅ Working (`sm8750-bt=1`): 8 Mbps read-only partition load, persistent IBS `0xfd → 0xfc` acks (`capturePeri=true`), and ≥2 B payload replies for 6 `_BCM_ByteStreamEventParser` VSCs (`0xfce2` et al.) |
| **Thermal (`Sm8750Thermal`)** | 13.2" chassis (`cpuPassive=118°C`, `gpuPassive=105°C`, `xoPassive=88°C/90°C`) | 8.8" compact chassis (hardware over-temp reset ~110–115°C; uncapped die spikes >103°C even with rear cooler) | ✅ **Fixed (`83500dc4`)**: lowered `ErhaiThermalBoard.h` passive trips (`cpuPassive=85°C/5°C`, `gpuPassive=85°C/5°C`, `xoPassive=52°C/56°C`), verified steady `41.3°C` with zero resets |
| **Audio / Charging** | `erhai` amps & charge pump | Different Lenovo ICs (`AW88461` amps) | Permanently banned: `ErhaiPump`, `ErhaiAudio`, `ErhaiAudioOutput`, `ErhaiPenCharger`, `ErhaiKeyboard` |

---

## 3. WCN7851 (`peach`) 11-Part TB322FC Protocol Patch Summary

Lenovo's `TB322FC` `amss20.bin` (`6,959,168 B`, `848a2f04...`) speaks the `qca_cld3_peach_v2.ko` ABI. Without all 11 patches below, association and EAPOL M1 succeed, but submitting the first TX frame (EAPOL M2) triggers `Q6-SFR: ExIPC cause=600a` + `SMMU bank 81 fsr=0x400`:

1. **`WifiHtt.h`**: Expand `htt_srng_setup` payload to **56 bytes** (`kHttSrngSetupWords + 1`).
2. **`WifiHw.h`**: Set `kDpBankStation = 0x0204` (`kDpBankEncapEthernet | kDpBankIndexLookup`, clearing `AddrY` and `VdevCheck`).
3. **`WifiDp.h`**: Use 1-based nonzero TX `sw_buffer_cookie` (`buffer + 1` on submit / `cookie - 1` on completion).
4. **`WifiDp.h`**: Populate `pdevId << 9` in TCL descriptor word 5.
5. **`WifiDp.h`**: Allocate and register all 3 Peach TX ring pairs (`tcl/tcl1/tcl2` + `txComp/txComp1/txComp2`, 16 shadow pointer slots).
6. **`WifiDp.h`**: Program `kDpBlockIdle` before `kDpBlockTcl`.
7. **`WifiDp.h`**: Use Peach 16K-page `idle-link` cookie base `((((i / 32) + 0x400) << 9) | (i & 31)) << 12` with matching `isOwnedLinkAddr` decode.
8. **`WifiDp.h`**: Configure `SW2WBM` ring with `ringId = 121` and 128 entries.
9. **`WifiWmi.h`**: Set `WMI_INIT_CFG` `cfg[67] = 0x0220` (`(1 << 9) | (2 << 4)`) and `cfg[68] = 0x10`, and append trailing empty `kWmiTagArrayStruct` to `VDEV_CREATE`.
10. **`WifiAssoc.h` (`OEM-WIRE`)**: Extend `VDEV_START` to 32 words + 12 B MLO TLV (`0x3d6`) + partner array, and `VDEV_UP` to 9 words.
11. **`WifiAssoc.h` (`OEM-WIRE`)**: Extend `PEER_ASSOC` to 62 words + 68 B MLO TLV (`0x3d0`) + empty TID-to-link array.

All 11 patches are archived cleanly in [`patches/onepluspad-2pro-macos-v0.14.0-elden.patch`](../patches/onepluspad-2pro-macos-v0.14.0-elden.patch).

---

## 4. Charging Architecture & Green-Lock Offline Dual-Boot Feasibility Notes

### 4.1 Charging Topology (`SMB1501` × 2 Managed by ADSP, Not `ErhaiPump`)
- **Stock Hardware Truth**: Unlike the OnePlus Pad 2 Pro (`erhai`) which relies on AP-driven OPLUS charge pumps (`ErhaiPump`, permanently banned on `elden`), Lenovo `TB322FC` stock DTS (`pmic_glink_debug` `i2c@106`) uses **two Qualcomm `SMB1501` parallel charge pumps (`qcom,smb1501@68` and `@69`) fully managed by the stock ADSP charger firmware**, with a 20-step `qcom,thermal-mitigation` table peaking at `0xc65d40` (`13,000,000 µA` = `13 A` battery current, corresponding to the 68W adapter class) and ADSP-owned `StepChgJeit` thermal/OVP protection.
- **Cross-Project Hardware Evidence**:
  - Mainline Linux on `TB322FC` (`elden-linux`) verified that plugging a wall PD/PPS adapter into the long-edge port (with zero custom charge-pump register writes) allows ADSP to negotiate `9.4 V / 5 A` (`I_batt = +9.5 A`, `60% → 63%` in 1 min).
  - `UNIXNU_elden` confirmed that when the long-edge port is connected to a PC (USB 2.0 SDP), ADSP's shared `iusb0_tot` voter enforces `i_sdp = 500 mA` across shared input; it also verified Lenovo's PMIC-GLINK vendor interface (`owner = 32778`, `GET 0x60 / SET 0x61`, properties `28/29`) for stock bypass charging and 80%/40–60% charge-limit windows while keeping all ADSP hardware protections intact.
- **Current Safety Posture**: `ErhaiPower` remains strictly read-only (`-DELDEN_POWER_READONLY=1`, plus opt-in read-only `erhai-ucsi-observe=1`) until single-port wall-adapter power negotiation and safe `BATTMGR` / `0x60`/`0x61` controls are independently qualified on macOS.

### 4.2 Green-Lock (`flash_locked=1`) Offline Dual-Boot Feasibility (`Stage 0` in `boot_a`)
- Upstream `onepluspad-2pro-macos` implements `Stage 0` (`boot/stage0/stage0.c` + `tools/boot-hook.py --android`), which prepends a tiny selector + board UEFI ahead of the stock Android GKI v4 kernel inside the **same `96 MiB` `boot_a` partition** and signs the combined image with the exact AOSP `testkey_rsa4096.pem` (`rb=0, flags=0`) contract already accepted by Lenovo's green-locked ABL.
- When `PMIC SDAM2` carries a one-shot `STAGE0_ID_ANDROID` request (or on charger/recovery boot), `Stage 0` restores entry registers and jumps directly to the bundled stock Android kernel, preserving `vbmeta` / `dm-verity` / `verifiedbootstate=green` without a PC or EDL 9008 (requires a dual-boot LUN0 partition layout such as the `308 GiB userdata + 140 GiB macOS` template).
