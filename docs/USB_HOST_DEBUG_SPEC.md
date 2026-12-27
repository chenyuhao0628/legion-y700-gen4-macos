<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->

# Lenovo Legion Y700 Gen 4 (`TB322FC` / `elden`) — Tablet-as-USB-Debugger Engineering Spec, User Guide & USB 3.0 Host Verdict

- **Target Hardware**: Lenovo Legion Y700 Gen 4 (`TB322FC` / `elden`, SM8750P 16+512, dual USB-C ports: long-edge `connector@0` / UCSI connector `1` with USB 3.2 + DP Alt-Mode + `FSA4480 @ 0x43`, short-edge `connector@1` / UCSI connector `2` with USB 2.0 + 68 W PD + `FSA4480 @ 0x42`; shared single DWC3 `usb@a600000` behind TLMM GPIO 29 HS mux + external I2C5 NXP `PTN3222 @ 0x4f` eUSB2 repeater).
- **Target OS & Baseline**: macOS 27.3 (`26C62`, `v0.15.0` `z2` baseline `e6211ed`, active profile `gpu_touch_wifi_usb_s4b6b_dpuflip`).
- **Deliverable Patch**: `usb-debug-kckeep.patch` (`kernel/config/desktop-kc-keep.txt`, 0-fuzz `git apply --check` on `e6211ed`; zero C/C++ edits in `drivers/soc/usb/`).
- **Preserved Redlines**: Pitfall #4 (`sm8750-usb-cold-steps=0x15`, no `kStepRepeater`), Pitfall #24 (dual-port UCSI `DrainOther`, `PTN3222`, `ELDEN_POWER_READONLY`, GPIO 29 mux), Pitfall #49/#50 (`Sm8750Dp` 2K60 UBWC + `usbHostOrDpDockActive()` docked sleep guard + `DBG1`/`DBG3`/`en1` device fallback).

---

## 1. Audit of macOS 27.3 USB Debugging, Serial, Mobile & Networking Kexts (`desktop_collection.bin`)

We performed a full read-only Mach-O `MH_FILESET` + `__PRELINK_INFO` + `kc-build.py::dependency_closure()` and kernel-segment overlap audit of all **391** bundles (`370` executable + `21` codeless) in `out-v0.15.0/driver-inputs/desktop_collection.bin` against `kernel.macho` and active profile `gpu_touch_wifi_usb_s4b6b_dpuflip` (`48 -> 55` seeds; `99 -> 103` non-KPI Apple bundles, or `106 -> 110` total `kc-build.py::dependency_closure()` entries including 7 `com.apple.kpi.*`; `missing_deps = []`).

### 1.1 Crucial macOS 27.3 Architecture Fact: Where Are FTDI / CH340 / CP210x / PL2303?

Inspection of all 391 bundle IDs in `desktop_collection.bin` confirms that **zero** classic kernel kexts named `AppleUSBFTDI`, `AppleUSBCHCOM`, `AppleUSBPL2303`, `AppleUSBCP210x`, or `AppleUSBSLCOM` exist in the macOS 27.3 kernel collection. On modern macOS (11 through 27.3), USB serial and debugging drivers are split across three mechanisms:

| Device / Protocol Class | macOS 27.3 Driver Path | Kernel Collection Backing Bundle(s) | Status on `e6211ed` |
|---|---|---|---|
| **Standard USB CDC-ACM Serial** (ESP32-S3/C3, RP2040, Arduino Uno R4/Leonardo, STM32 VCP, Android CDC-ACM, another TB322FC `DBG1`/`DBG3`) | In-kernel `AppleUSBACMControl` + `AppleUSBACMData` -> `/dev/cu.usbmodem*` | `com.apple.driver.usb.cdc.acm` (20,360 B) -> `usb.serial` (32,573 B) + `IOSerialFamily` (60,548 B) | **Already kept** |
| **Vendor USB-to-UART Bridges** (FTDI FT232R/FT2232H, WCH CH340/CH341, Prolific PL2303, Silicon Labs CP2102/CP2104) | Built-in Apple DriverKit `.dext` extensions in `/System/Library/DriverExtensions/` -> `/dev/cu.usbserial-*` | `com.apple.driver.driverkit.serial` (`IOUserSerial` / `IOUserSerialUserClient`, 35,007 B) + `IOSerialFamily` + `IOUSBHostFamily` | **Already kept** |
| **Android `adb` / `fastboot` / Qualcomm EDL 9008 `qdl` / `libusb` / OpenOCD / DFU** | User-space `IOUSBHostDeviceUserClient` / `IOUSBHostInterfaceUserClient` | `com.apple.iokit.IOUSBHostFamily` (829,320 B) + `AppleUSBHostCompositeDevice` (21,541 B) + `AppleUSBXHCI` (399,864 B) | **Already kept** |
| **iPhone / iPad `usbmuxd` / Xcode / `libimobiledevice` / DFU / Recovery** | `AppleUSBHostiOSDevice` (`0x05ac:0x129x/0x12ax/0x12bx`) + `usbmuxd` | `com.apple.driver.usb.AppleUSBHostiOSDevice` (13,430 B) + `IOUSBHostFamily` | **Already kept** |
| **iPhone / iPad USB Tethering & iOS USB Ethernet** | `AppleUSBEthernetHostAQM` (`0x05ac:0x129x/0x12ax`, class `255/253/1`) | `com.apple.macos.driver.AppleUSBEthernetHost` (30,096 B) | **MISSING -> Added in patch** |
| **DriverKit USB-Ethernet `.dext`** (RTL8156 2.5GbE, AX88179A, Marvell/Aquantia USB NICs, third-party DriverKit Android RNDIS) | User-space `IOUserNetworkEthernet` / `IOUserEthernetResourceUserClient` | `com.apple.iokit.IOUserEthernet` (42,881 B) | **MISSING -> Added in patch** |
| **USB CDC-NCM / CDC-ECM / ASIX / Realtek RTL8153 Ethernet** | In-kernel `AppleUSBNCM*`, `AppleUSBECM*`, `AppleUSBEthernetControllerAX88*`, `AppleUSBRealtek8153Patcher` | `usb.cdc.ncm` (88,022 B), `usb.cdc.ecm` (30,872 B), `usb.ethernet.asix` (89,944 B), `usb.realtek8153patcher` (34,596 B) | `realtek8153patcher` in `keep`; NCM/ECM/ASIX only implicit via `Sm8750UsbHostStackA2.json` -> **Explicitly pinned in patch (+0 B)** |
| **USB Protocol Packet Capture (`tcpdump` / Wireshark `XHC` BPF tap)** | `AppleUSBHostPacketFilter` (`ifnet` + BPF tap on `AppleUSBHostController`) | `com.apple.driver.usb.AppleUSBHostPacketFilter` (16,281 B) | **MISSING -> Added in patch** |
| **USB-C Alternate Mode Billboard Diagnostics** (USB-C hubs, DP adapters, PD debug docks) | `AppleUSBHostBillboardDevice` (`bDeviceClass=17`, `bInterfaceClass=17`) | `com.apple.driver.usb.AppleUSBHostBillboardDevice` (12,041 B) | **MISSING -> Added in patch** |

### 1.2 Exact Additions in `usb-debug-kckeep.patch` & Verification Matrix

| Added Bundle ID | Active Closure Delta | Keep-Only Delta | Transitive New Deps | Missing Deps | `stands_in_for` Hit | Kernel Segment Overlap | Runtime Matching & Safety |
|---|---:|---:|---|---|---|---|---|
| `com.apple.driver.usb.cdc.ncm` | **+0 B** | +88,022 B | None (already in `Sm8750UsbHostStackA2`) | `[]` | `[]` | `[]` | `IOUSBHostInterface` class `2/13` (on-demand host only) |
| `com.apple.driver.usb.cdc.ecm` | **+0 B** | +30,872 B | None (already in `Sm8750UsbHostStackA2`) | `[]` | `[]` | `[]` | `IOUSBHostInterface` class `2/6` (on-demand host only) |
| `com.apple.driver.usb.ethernet.asix` | **+0 B** | +89,944 B | None (already in `Sm8750UsbHostStackA2`) | `[]` | `[]` | `[]` | ASIX VID/PIDs on `IOUSBHostInterface` (on-demand host only) |
| `com.apple.macos.driver.AppleUSBEthernetHost` | **+30,096 B** | +30,096 B | None (`IONetworkingFamily`, `IOUSBHostFamily` already kept) | `[]` | `[]` | `[]` | Apple VID `0x05ac` PID `0x1290`/`0x12a0` (mask `0xfff0`), class `255/253/1` only |
| `com.apple.iokit.IOUserEthernet` | **+42,881 B** | +42,881 B | None (`AppleMobileFileIntegrity`, `IONetworkingFamily` already kept) | `[]` | `[]` | `[]` | Passive `IOUserEthernetResource` on `IOResources`; requires `com.apple.networking.ethernet.user-access`; zero effect on `en0`/`en1` |
| `com.apple.driver.usb.AppleUSBHostPacketFilter` | **+16,281 B** | +16,281 B | None (`AppleUSBCommon`, `IOUSBHostFamily` already kept) | `[]` | `[]` | `[]` | Passive on `IOResources (IOBSD)`; hooks `AppleUSBHostController` (`Sm8750XhciHost`) only when userland brings up BPF capture interface; zero interaction with `Sm8750Dwc3` |
| `com.apple.driver.usb.AppleUSBHostBillboardDevice` | **+12,041 B** | +12,041 B | None (`AppleUSBCommon`, `IOUSBHostFamily` already kept) | `[]` | `[]` | `[]` | USB class `17` (`0x11` Billboard) on `IOUSBHostDevice`/`IOUSBHostInterface` only |
| **TOTAL (7 lines, 4 new KC entries)** | **+101,299 B (+98.9 KiB)** | +310,137 B | **0** | **`[]`** | **`[]`** | **`[]`** | **Zero boot-time bloat; zero conflict with `Sm8750Dwc3` / `Sm8750XhciHost` / `en0` / `en1` / `DBG1` / `DBG3`** |

### 1.3 Explicitly Excluded Kexts (Verified Unneeded, Harmful, or Forbidden)

- **`com.apple.driver.AppleOnboardSerial`** (113,168 B): **FORBIDDEN** — listed in `ARMPlatformStandIn`'s `stands_in_for`; retaining it fails `collection.py::verify_bluetooth_stack()`.
- **`com.apple.iokit.IOUSBDeviceFamily`**, **`AppleUSBXDCI`**, **`AppleUSBXDCIARM`**, **`AppleUSBDeviceMux`**, **`AppleUSBDeviceNCM`** (~936 KiB combined): Apple Silicon's USB **Device-mode** stack; dead hardware on SM8750 and architecturally superseded by our native `Sm8750Dwc3` gadget (`DBG1`/`DBG3`/`en1`).
- **`AppleEmbeddedUSBHost`**, **`AppleSynopsysUSBXHCI`**, **`AppleSynopsysUSB40XHCI`**, **`AppleUSBXHCIPCI`**, **`AppleUSBXHCIAUSS`**: Apple Silicon / PCIe xHCI hardware drivers; we use `Sm8750XhciHost` subclassing `AppleUSBXHCI`.
- **`com.apple.driver.DeviceInterface-IOUSBHostFamily`** (0 B codeless): Only merges `UsbUserClientEntitlementRequired = com.apple.private.debug-usb.access` onto Apple internal probe PID `0x1881` (`6273`); not needed for `adb`/`fastboot`/`usbmuxd`/`libusb`.
- **`com.apple.driver.usb.AppleUSBRecoveryHost`** (71,554 B): Binds to `IORSMChannel` (`IORSMFamily`, Apple internal Remote Service Module), **not** standard USB iPhone DFU/Recovery (which works over plain `IOUSBHostFamily` + `usbmuxd`/`irecovery`).
- **`com.apple.driver.usb.AppleUSBUserHCI`** (144,268 B): Virtual software HCI for simulators, not physical USB debugging.
- **`com.apple.driver.AppleUSBLightningAdapter`** (42,893 B): Only for Apple A2868/A2869 adapter firmware updates via `AppleUVDM`.

---

## 2. C-to-C DRP Role Negotiation, UCSI `SET_UOR`/`SET_PDR`, and `Sm8750XhciHost` Audit

### 2.1 What Happens Today When Debugging Another Phone (Android / iPhone) Over USB-C

Active profile `gpu_touch_wifi_usb_s4b6b_dpuflip` already ships with full live host hand-off enabled on the **long-edge USB-C port (`connector 1`, TLMM GPIO 29 `out low`)**:
```text
sm8750-usb=2 sm8750-usb-net=1 sm8750-usb-net-txflow=1 sm8750-usb-shell=1
sm8750-usb-cold-steps=0x15 sm8750-usb-handoff=1 sm8750-usb-smmu=2
sm8750-power=2 erhai-ucsi-observe=1 erhai-port-events=1
sm8750-usbhost=4 sm8750-usbhost-handoff=6 sm8750-usbhost-a2=1
```

#### Scenario A: Partner Negotiates UFP (`partnerType = 2 UFP` or `4 Cable+UFP`) — Automatic Host Entry
This covers **all** of the following out of the box:
- Android phones in **fastboot**, **recovery**, or **Qualcomm EDL 9008** (bootloaders present pure `Rd` UFP pulldowns, never DRP Source).
- iPhones in **DFU / Recovery** (pure UFP), or any Lightning iPhone connected via a **USB-C to Lightning** cable.
- Any Android phone or USB-C iPhone 15/16/17 connected via a **USB-C-to-USB-A OTG adapter (or USB-C hub) + USB-A-to-USB-C cable** (physically enforces `Rd` on the Y700 side -> 100% deterministic DFP/Host).
- Any booted Android phone on a bare C-to-C cable where either Y700 wins the DRP attach race or the user taps Android's USB notification -> *"USB controlled by: Connected device"*.
- All USB-UART serial adapters, JTAG/SWD probes, USB-Ethernet dongles, and USB-C hubs/docks (including PD pass-through docks where Y700 sinks power `vbus=0` while acting as USB data Host `partnerType=UFP`; `PortRole.h::hostGate()` explicitly decouples data role from power direction).

Verified kernel execution path (`ErhaiPower.cpp` -> `PortRole.h` -> `Sm8750UsbHost.cpp:1965-2065`):
1. `ErhaiPower` receives a UCSI connector 1 `GET_CONNECTOR_STATUS` with `connected=1, partnerType=UFP` (while draining any sibling connector 2 events via `Sm8750ContractDrainOther`, Pitfall #24), updates `Sm8750UsbcObservation` and `UsbcPresence`, and wakes `Sm8750UsbHost` via `sm8750_usbc_wake_attach`.
2. `PortRole.h::decideRole()` returns `Role::host`; `RoleSwitch::step()` waits the `1000 ms` debounce (`sm8750-usbhost-debounce`) so a dock's USB PD `DR_Swap` settles first.
3. `Sm8750UsbHost` calls `dwc3Ask(kAskRelease, 2000)` -> `Sm8750Dwc3` halts device mode, masks events, parks its USB thread, releases SPI 133, and keeps its identity-mapped coherent Stage-1 SMMU bank (`sm8750-usb-smmu=2`) pinned.
4. `XhciHost.h::hostSwitch()` clears QSCRATCH VBUS/session overrides only behind `glueClocked()` (`K:7dffd78b342d`), retains UTMI-as-PIPE (USB 2.0 High-Speed), executes `DCTL.CSFTRST`, and sets `GCTL.PRTCAPDIR=host`, `GUCTL.HSTINAUTORETRY`, and `GUCTL1.RESUME_OPMODE_HS_HOST`.
5. `Sm8750UsbHost` validates xHCI ring DMA with a quick H5 No-Op probe, stops H5, publishes resource `Sm8750UsbHostStack`, and registers `Sm8750UsbHostNub` (`usb-host0`, SPI 133, `UsbHostControllerUSB2LPMPolicy=0`) -> **`Sm8750XhciHost`** attaches -> Apple's `IOUSBHostFamily` enumerates the phone/device at 480 Mbps High-Speed.
6. **Sleep safety (Pitfall #50)**: While `sm8750-usbhost-role == "host"`, `Sm8750Policy::usbHostOrDpDockActive()` automatically downgrades `kIOPMSleepNow` to display-only sleep so `Sm8750XhciHost` never hangs `setPowerState(0)` into the 32 s hardware watchdog.
7. **Clean unplug fallback (Pitfall #50)**: Unplugging increments `UsbcPresence::detaches`, ends `ControllerLoan` (`LoanEnd::unplug`), synchronously terminates `Sm8750UsbHostNub`, runs `xhciStop()` + `backToDevice()`, and calls `dwc3Ask(kAskReclaim, 5000)` -> `Sm8750Dwc3` (`DBG1`/`DBG3`/`en1`) is immediately re-armed and undocked `s2idle state=3` is restored.

#### Scenario B: Bare C-to-C DRP Coin-Flip Where the Other Phone Wins DFP (`partnerType = 1 DFP`) & `SET_UOR`/`SET_PDR` Audit
- **What happens today**: Both TB322FC and a booted Android phone or USB-C iPhone 15/16/17 are USB Type-C Dual-Role-Port (DRP) devices. If the remote phone wins DFP (`kUcsiDfp`), `decideRole()` selects `Role::device`, keeping Y700 in `Sm8750Dwc3` Device mode (so the remote phone sees Y700's `DBG1`/`DBG3`/`en1` instead of Y700 hosting the phone).
- **Can `Sm8750UsbHost` trigger UCSI `SET_UOR` (`0x09`, Swap to DFP) today? NO — and blind UCSI writes are explicitly prohibited**:
  1. Verified at `Sm8750UsbHost.cpp:1938`: `if (gArgs.uor) note("ucsi: SET_UOR disabled: Sm8750Power owns the mailbox");`.
  2. Verified in `drivers/soc/power/Sm8750Power/ChargeContract.h`: `ErhaiPower` is the **sole serialized owner** of PMIC GLINK `0x800b` (`SM8750_CONTRACT_OWNER`) and is deliberately status-only (`PPM_RESET`, `SET_NOTIFICATION_ENABLE`, `GET_CAPABILITY`, `GET_CONNECTOR_STATUS`, `DrainOther`, `ACK_CC_CI`). It does **not** issue `GET_CONNECTOR_CAPABILITY (0x07)` (so whether TB322FC's UCSI 1.1 PPM advertises `kCapSwapToDfp = 1<<10` on connector 1 is currently unprobed on macOS), nor does it expose a command-injection RPC.
  3. Sending `SET_UOR` directly from `Sm8750UsbHost` would collide with `ErhaiPower`'s unsequenced GLINK `0x800b` transactions and quarantine UCSI until link reset (violating Pitfall #24). Furthermore, auto-issuing `SET_UOR` on attach would break Mac host connections (`DBG1`/`DBG3`/`en1`, violating Pitfall #50).
  4. **Strict scope compliance**: Adding a serialized `SET_UOR` RPC requires modifying `drivers/soc/power/Sm8750Power/ChargeContract.h` and `drivers/soc/power/ErhaiPower.cpp` (owned by `pwr-vrr-therm`, outside our `desktop-kc-keep.txt` + `drivers/soc/usb/` boundary).
- **Immediate Zero-Risk Workarounds Today**:
  1. **Android phone (bare C-to-C)**: Open Android USB Preferences -> tap **"USB controlled by: Connected device"** (sends USB PD `DR_Swap` from the phone -> TB322FC ADSP flips `partnerType` to `UFP` -> `Sm8750UsbHost` switches to Host within 1 s).
  2. **USB-C iPhone 15/16/17 & 100% deterministic Android/board attach**: Use a **USB-C-to-USB-A OTG adapter (or USB-C hub) + USB-A-to-USB-C cable** on Y700's long-edge port. This eliminates the DRP coin-flip physically by presenting `Rd` to Y700 and `Rp` to the phone.
- **Future Safe On-Demand `SET_UOR` Design (For Future Coordinated `ErhaiPower` + `Sm8750UsbHost` Track)**:
  1. During `ChargeContract` init on `connector 1`, query `GET_CONNECTOR_CAPABILITY (0x07)` once (read-only) and publish `UCSIConnector1Caps` (`kCapSwapToDfp = 1<<10`, `kCapSwapToSrc = 1<<12`).
  2. Only if `kCapSwapToDfp` is advertised, expose an **explicit, manual, root-only sysctl** (e.g., `kern.sm8750_usbhost_swap_dfp=1`, **never automatic on connect**, preserving Mac `DBG1`/`DBG3`/`en1` 100%) that asks `ErhaiPower` to enqueue a single serialized `SET_UOR(connector=1, DFP=1, acceptSwaps=1)` on GLINK `0x800b` when idle.
  3. On `kCciError` / `kCciNotSupported` (e.g., partner is a fixed-DFP Mac or rejects `DR_Swap`), drain `GET_ERROR_STATUS (0x13)` + `ACK_CC_CI` cleanly **without** quarantining UCSI. If accepted, the PPM's normal connector-change notification transitions `partnerType -> UFP` and drives `Sm8750UsbHost`'s existing `RoleSwitch` state machine.

### 2.2 `Sm8750XhciHost` Bulk / Interrupt / Composite Transfer Audit

Audited `Sm8750XhciHost.cpp`, `Sm8750XhciHost.json`, `Sm8750UsbHostStackA2.json`, `NubInterrupt.h`, `XhciHost.h`, and `tooling/k27/xhci-abi.py`:
- **Full xHCI Transfer Engine**: `Sm8750XhciHost` subclasses Apple's production `com.apple.driver.usb.AppleUSBXHCI` (427 vtable slots, PAC-verified against `abi-26C62-mac17j.json`) with only 4 targeted overrides:
  - Slot 292 `XHCI_DESIRED_POWER()` -> returns `3` (keeps controller powered while host loan is active).
  - Slot 395 `XHCI_PRIMARY_INTERRUPT()` -> invokes `AppleUSBXHCI::XHCI_PRIMARY_INTERRUPT` + drains isochronous completions (`xhci-abi.py route-ir0` routes all interrupter targets to IR0 -> SPI 133).
  - Slot 419 `XHCI_READ64()` / Slot 421 `XHCI_WRITE64()` -> split 32-bit lo-hi read and DWC3-required hi-lo write with `dsb sy`.
- **Bulk, Interrupt, Control, ZLP & Hub Transfers**: Handled natively by Apple's `AppleUSBXHCI` + `IOUSBHostFamily` + `AppleUSBHub` over coherent identity-mapped SMMU Stage-1 DMA (`sm8750-usb-smmu=2`).
- **USB 2.0 LPM Disabled (`UsbHostControllerUSB2LPMPolicy = 0`)**: Already set in both `Sm8750XhciHost.json` and `Sm8750UsbHost.cpp:1355` (matching SM8750's `snps,usb2-lpm-disable`), avoiding USB 2.0 LPM bulk-endpoint stalls notorious with `adb`, `fastboot`, and USB-UART bridges.
- **Composite Devices**: `AppleUSBHostCompositeDevice`, `AppleUSBCDCCompositeDevice`, and `AppleUSBHostiOSDevice` are all linked and active, properly fanning out multi-interface devices (Android ADB + MTP + CDC, iPhone usbmux + PTP + Ethernet, dual-channel FT2232H UART/JTAG).
- **Verdict on `drivers/soc/usb/`**: **Zero driver bugs found blocking USB debugging.** Leaving `drivers/soc/usb/` untouched avoids unnecessary risk to `xhci-abi.py` PAC gates and Pitfalls #4/#24/#50.

### 2.3 Dual-Port Physical & Firmware Constraints on TB322FC (Silicon-Verified)
- **Long-Edge (`connector 1`, GPIO 29 LOW) vs Short-Edge (`connector 2`, GPIO 29 HIGH) Data Routing**:
  - **USB Host (peripherals / hubs / dongles)**: `EldenUsbMux.h` (`v0.15.0+` / `v0.17.0`, Exp `#113`) dynamically switches TLMM GPIO 29 so **long-edge PD charging + short-edge USB 2.0 Host** (keyboards, mice, 2.4G receivers, flash drives) works automatically (`auto` / `long` / `short` via `EldenStatus` or `kern.sm8750_usbhost_mux`). DisplayPort Alt-Mode and SuperSpeed wiring exist on the long-edge port only.
  - **USB Device (`Sm8750Dwc3` — connecting the tablet to a host PC/Mac for `DBG1`/`DBG3`/`en1`)**: Device mode currently stays bound to the **long-edge port (`connector 1`, GPIO 29 LOW)** (`EldenUsbMux.h` switches GPIO 29 HIGH only for Host sessions).
- **Why "Long-Edge Connected to PC + Short-Edge PD Charger" Cannot Fast-Charge**:
  - Hardware tests archived in `elden-linux` (`usb-dual-port-test-protocol-20261029.md` §8 and `usb-charging-dualport-20261126.md`) confirmed that TB322FC's ADSP `battery_charger` firmware enforces a **"long-edge first"** charging-port priority whenever **both ports receive external VBUS simultaneously**: short-edge PD negotiates its contract (`ucsi2`), but ADSP refuses to draw battery current from the short-edge port and locks input charging to the long-edge PC SDP port (100–500 mA, below active display load, causing net discharge under `ELDEN_POWER_READONLY=1`).
  - **Contrast**: When the long-edge port is a **USB Host** sourcing OTG power to a passive peripheral/hub (not receiving external VBUS), plugging a charger into the short-edge port delivers normal charging (`+3.06 A`, Exp `#35`). Alternatively, use a **powered USB-C PD pass-through hub** on the long-edge port when acting as USB Host, or use **Wi-Fi SSH / SMB + single-port 68 W PD charging** when you need fast charging alongside computer debugging/file transfer.

---

## 3. User Guide: Using Y700 Gen 4 (macOS 27.3) to Debug Phones, Dev Boards & Computers

> **Prerequisite**: Connect all USB debugging targets to the **long-edge USB-C port**. Check current port role anytime on the tablet via:
> ```bash
> ioreg -r -n Sm8750UsbHost -d 1 | grep sm8750-usbhost-
> ```
> Expect `sm8750-usbhost-role = "host"` and `sm8750-usbhost-handoff = "Apple's xHCI: controller host, ..."` when hosting a phone/adapter, or `device` when plugged into a host computer.

### 3.1 Debugging an Android Phone (`adb`, `fastboot`, Qualcomm EDL 9008 `qdl`)
1. **Install native arm64 tools on Y700** (e.g., Homebrew `brew install android-platform-tools scrcpy` or Google SDK Platform Tools; `qdl` built for arm64 macOS).
2. **Plug the Android phone into Y700's long-edge USB-C port**:
   - **Fastboot / Recovery / EDL 9008**: Plug directly with a C-to-C cable -> phone presents `Rd` (UFP) -> Y700 enters Host mode automatically after 1 s -> run `fastboot devices` or `qdl`.
   - **Booted Android (ADB)**: Plug directly with C-to-C. If `ioreg` shows `role = "device"` (the phone won DRP DFP), either tap Android's USB notification -> **"USB controlled by: Connected device"**, OR connect via a **USB-C-to-A OTG adapter + A-to-C cable** for 100% deterministic Host mode.
3. **Verify & debug**:
   ```bash
   system_profiler SPUSBDataType
   adb devices
   adb shell
   adb logcat
   ```

### 3.2 Debugging an iPhone / iPad (`usbmuxd`, `libimobiledevice`, USB Ethernet Tethering)
1. **Install tools on Y700**: `brew install libimobiledevice ideviceinstaller` (macOS's built-in `usbmuxd` runs automatically when `AppleUSBHostiOSDevice` matches).
2. **Connect the iPhone**:
   - **Lightning iPhone**: Direct USB-C-to-Lightning cable -> automatic Host mode.
   - **USB-C iPhone (15/16/17) booted**: Because iOS offers no manual DR_Swap toggle, use a **USB-C-to-A OTG adapter (or USB-C hub) + A-to-C cable** to force Y700 = Host deterministically. (In iPhone DFU/Recovery mode, direct C-to-C works directly.)
3. **Verify & debug**:
   ```bash
   idevice_id -l
   idevicesyslog
   # With usb-debug-kckeep.patch applied, iPhone USB Personal Hotspot / USB Ethernet
   # also binds automatically via com.apple.macos.driver.AppleUSBEthernetHost:
   ifconfig | grep -A3 "status: active"
   ```

### 3.3 Debugging Dev Boards & USB-to-UART Serial Adapters (ESP32, RP2040, STM32, FTDI, CH340, CP210x, PL2303)
1. Plug the dev board or USB-UART dongle into Y700's long-edge port (directly or via USB-C hub).
2. **CDC-ACM boards** (ESP32-S3/C3, RP2040, STM32 VCP, Arduino, another TB322FC `DBG1`/`DBG3`) appear as `/dev/cu.usbmodem*` via `com.apple.driver.usb.cdc.acm`.
3. **Vendor UART bridges** (FTDI, CH340/CH341, CP2102/CP2104, PL2303) appear as `/dev/cu.usbserial-*` via macOS 27.3's built-in DriverKit `.dext` extensions backed by `com.apple.driver.driverkit.serial` (`IOUserSerial`).
4. **Connect**:
   ```bash
   ls -la /dev/cu.usb*
   screen /dev/cu.usbserial-* 115200
   # Or: picocom -b 115200 /dev/cu.usbmodem*
   # Live USB protocol capture (with usb-debug-kckeep.patch AppleUSBHostPacketFilter):
   # sudo ifconfig XHC0 up && sudo tcpdump -i XHC0 -w usb_trace.pcap
   ```

### 3.4 Debugging Another Computer (Mac / Linux / Windows) Over USB-C

There are **two** complementary paths depending on whether the target computer is booted with an OS or bare-metal/headless:

#### Path 1: Direct USB-C Cable (Zero Dongle, Zero Wi-Fi — Using Y700's Existing `en1` CDC-NCM Link)
When plugged into a Mac, Linux, or Windows PC via a plain USB-C cable (long-edge port), the PC is DFP/Host and Y700 remains in **`Sm8750Dwc3` Device mode** (VID `0x1209`, PID `0x0001`, 480 Mbps High-Speed). This exposes `DBG1`, `DBG3`, and a full-duplex **CDC-NCM 1.0 point-to-point Ethernet link** (`MTU 1500`, `sm8750-usb-net=1`, `sm8750-usb-net-txflow=1`):
- **Tablet interface**: `en1` (fixed locally-administered MAC `02:50:49:41:4e:02`, EUI-64 link-local `fe80::50:49ff:fe41:4e02`).
- **Remote PC interface**: fixed locally-administered MAC `02:50:49:41:4e:03` (EUI-64 link-local `fe80::50:49ff:fe41:4e03` when EUI-64 is active).
- **Bonus advantages**: The PC charges Y700 simultaneously (500–900 mA SDP), `DBG1`/`DBG3` stay available for recovery, and undocked/device-mode sleep is unaffected by Pitfall #50.

| Remote Target OS | Built-In Host Driver | Zero-Config Discovery & Connection From Y700 (`en1`) |
|---|---|---|
| **macOS** | Inbox `AppleUSBNCM` (plug-and-play) | 1. Discover peer link-local IPv6 (works for both EUI-64 & RFC 7217 privacy IIDs):<br>`ping6 -c 2 ff02::1%en1 && ndp -an \| grep en1`<br>2. SSH: `ssh user@fe80::<peer_iid>%en1` (or `ssh user@<TargetMac>.local` via mDNS over `en1`)<br>3. Screen Sharing / VNC: `open "vnc://[fe80::<peer_iid>%en1]"`<br>4. Remote ADB tunnel: `ssh -L 5037:127.0.0.1:5037 user@fe80::<peer_iid>%en1` |
| **Linux** | Inbox `cdc_ncm` (plug-and-play; interface has MAC `02:50:49:41:4e:03`) | 1. Bring link up if NetworkManager leaves it unmanaged: `sudo ip link set <iface> up`<br>2. From Y700: `ssh user@fe80::50:49ff:fe41:4e03%en1` (or discover via `ndp -an \| grep en1`)<br>3. Optional static IPv4 `/30` (RFC 5737 example):<br>   - Linux PC: `sudo ip addr add 198.51.100.1/30 dev <iface>`<br>   - Y700: `sudo ifconfig en1 198.51.100.2/30 up` -> `ssh user@198.51.100.1` |
| **Windows 10/11** | Inbox `UsbNcm` (`usbncm.sys`, Windows 10 1903+ / 11; zero third-party driver) | 1. Windows creates a "USB NCM Host Device" Ethernet adapter with link-local IPv6 (`fe80::...`, RFC 7217 IID) + APIPA `169.254.x.x`.<br>2. From Y700: `ping6 -c 2 ff02::1%en1 && ndp -an \| grep en1` -> `ssh user@fe80::<win_iid>%en1` (with Windows OpenSSH Server enabled) or RDP/VNC to the APIPA/static IPv4 address. |

#### Path 2: Y700 in USB Host Mode + USB-UART or USB-Ethernet Dongle (Bare-Metal / BIOS / Linux Serial / Air-Gapped PC)
Plug a USB-to-RS232/TTL serial dongle or a USB-Ethernet dongle (ASIX AX88178/AX88772, Realtek RTL8153/RTL8156, CDC-NCM/ECM) into Y700's long-edge USB-C port:
- Y700 switches to xHCI Host mode automatically.
- Debug target PC BIOS/UEFI/kernel serial consoles directly via `screen /dev/cu.usbserial-* 115200`, or connect a direct Ethernet cable to the target computer's NIC/BMC/IPMI port!

---

## 4. Honest Technical Verdict: Standalone USB 3.0 SuperSpeed Host on `v0.15.0`

### Verdict: **NO — Do NOT bolt standalone USB 3.0 SuperSpeed Host onto `v0.15.0`; defer cleanly to the `v0.16.0` rebase.**

We audited upstream commit `387a5fba` (`usb: USB 3 on the USB-C port, on the PHY it shares with the display`, `+490/-169` across 20 files, built on top of the 7-commit unified port-owner rewrite `9ea54d66..cd82b82c`, `+1,571/-2,080` across 64 files) side-by-side against TB322FC's `v0.15.0` `Sm8750Dp.cpp`, `EldenDpS1.h`, `EldenFsa4480.h`, `Sm8750UsbHost.cpp`, `dtbo_51.dts`, and `elden-linux` hardware reports. Five concrete, silicon-verified blockers prove a standalone `v0.15.0` add-on is unsafe and architecturally coupled to upstream's unified port-owner rewrite:

1. **Direct QMP Combo PHY (`0x088e8000`) Ownership Collision with Our Working 2K60 DP Alt-Mode (`elden-dp-mode=6`)**:
   - On `v0.15.0`, our custom TB322FC `Sm8750Dp.cpp` (`+1,825` lines) + `EldenDpS1.h` directly owns `QMP @ 0x088e8000` (`DP_COM_PHY_MODE`, `SW_RESET`, `POWER_DOWN`, `TYPEC_CTRL`, `RESET_OVRD_CTRL`), `GCC_USB3_PHY_GDSC @ 0x50018`, `GCC_USB3_PRIM_PHY_{AUX,COM_AUX,PIPE}`, RPMh rails (`ldod2` 0.88 V / `ldog3` 1.2 V), and `FSA4480 @ 0x43`.
   - At `Sm8750Dp.cpp:1347`, `planQmpComForDp(prevComMode & 0xffu, comboTwoLane, reverseOrient, /*usb3Live=*/false)` hardcodes `usb3Live = false` and asserts full `kEldenComSwReset` on 4-lane DP bring-up, with zero lock or state-machine handoff to `Sm8750UsbHost` (`v0.15.0` has no `Sm8750UsbcPort.h` unified port thread or `sm8750_port_phy()` arbitration).
   - Touching QMP registers from `Sm8750UsbHost` without refactoring `Sm8750Dp.cpp` into a single port-owner thread creates direct MMIO reset/power-domain races that jeopardize our hardware-verified 2K60 UBWC external display and physical hotplug (Pitfalls #49/#50).

2. **TB322FC Has NO Orientation Input GPIO for Plain USB 3.0 Devices (Critical Board Divergence from OnePlus `erhai`)**:
   - Upstream `387a5fba` explicitly notes: *"The plug's side comes from the firmware with a display and from the PMIC's orientation pin without one, because the firmware reports none for a plain USB device."* Its `usb3Orientation()` reads `erhaiusb::orientationGpio` (OnePlus Pad 2 Pro TLMM **GPIO 61**), because Qualcomm's UCSI 1.1 PPM does **not** report CC1/CC2 orientation in `GET_CONNECTOR_STATUS` (bit 86 is UCSI 2.0+ only).
   - Verified directly in `UsbHostSurvey.h:356` (`// This board has no orientation GPIO`), `dtbo_51.dts` (`fragment@33`), and `elden-linux` (`dwc3-v18-hwtest-plan-20261216.md` & `dwc3-v18-host-role-result-20261220.md`): on TB322FC, **TLMM GPIO 29 (`0x1d`) is the dual-port USB 2.0 HS mux OUTPUT select line** (`out low` = long-edge `connector@0`, `out high` = short-edge `connector@1`), **not** a CC1/CC2 orientation input pin.
   - While `elden-linux` confirmed TB322FC's long-edge port is physically SuperSpeed-capable (`usb 2-1: new SuperSpeed USB device`), macOS `v0.15.0` currently forces `sm8750-usbhost-spmi=0` whenever `sm8750-power=2` is running and has not empirically verified whether TB322FC's ADSP `0x800c` PAN reports orientation (`mux = 1 USB3 only`) for plain non-DP USB 3.0 plugs. Without a verified plain-USB3 orientation witness, SuperSpeed lane steering fails on 50% of cable insertions (reversed CC2).

3. **Heavy Architectural Coupling to Upstream's 64-File Unified Port-Owner Rewrite (`v0.16.0`)**:
   - Upstream `387a5fba` cannot be cherry-picked standalone: it depends on `9ea54d66`, `85505357`, `8cdb78d1`, `68230b42`, `4a07c1b1`, and `cd82b82c`, which unify `Sm8750UsbHost`, `Sm8750Dp`, `ErhaiPower`, and `Sm8750Dwc3` behind `Sm8750UsbcPort.h` (11 heavy overlaps with TB322FC's custom `FSA4480` + `PTN3222` + dual-port UCSI patches).

4. **License Boundary (`GPL-2.0-only` Upstream PHY Tables)**:
   - Upstream `387a5fba` adds `ComboPhy.h` and `ComboPhyTables.h` under **`SPDX-License-Identifier: GPL-2.0-only`** (derived from Linux `drivers/phy/qualcomm/phy-qcom-qmp-combo.c`). Incorporating them into a `BSD-2-Clause-Patent` patch violates project license hygiene; at `v0.16.0` rebase time, USB 3.0 QMP PHY bring-up can be adapted cleanly with proper board separation and license provenance.

5. **Zero Practical Bottleneck for USB Debugging Today**:
   - USB 2.0 High-Speed (480 Mbps, ~35–42 MB/s bulk throughput) already runs cleanly without touching QMP PHY or DP Alt-Mode, and completely saturates every debugging workflow (`adb`, `fastboot`, EDL 9008 `qdl`, iPhone `usbmuxd`/tethering, USB-UART up to 3 Mbps, JTAG/SWD, and USB-C `en1` NCM SSH/VNC).
   - **Action Plan for `v0.16.0` Rebase**: (i) Empirically log `0x800c` PAN (`mux=1`) vs serialized PMIC Type-C `CCOUT` on TB322FC for plain USB 3.0 plugs in both CC1/CC2 orientations; (ii) adopt upstream's unified `Sm8750UsbcPort` thread and `sm8750_port_phy()` arbitration; (iii) keep TB322FC's `FSA4480 @ 0x43` SBU switch, external `PTN3222 @ 0x4f` (`cold-steps=0x15`), and TLMM GPIO 29 mux cleanly abstracted in the board layer.

---

## 5. Verification Checklist (Before & After Applying `usb-debug-kckeep.patch`)

1. **0-Fuzz Patch Check on `z2` (`e6211ed`)**: `git apply --check usb-debug-kckeep.patch` -> PASS (0 fuzz, touches `kernel/config/desktop-kc-keep.txt` only).
2. **KC Closure & Overlap Gate**: Re-verified against `desktop_collection.bin` + `kernel.macho`: 4 new executable bundles (`+101,299 B` / `+98.9 KiB`), `missing_deps == []`, `stands_in_for` hits `== []`, kernel segment overlaps `== []`.
3. **Single-Variable Hardware A/B Plan (For `@integrator`)**:
   - Apply `usb-debug-kckeep.patch` -> repack via `elden-pack-boot.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip` (no driver recompile required; KC relink only).
   - Verify `verify_release.py` + `qdl -n` / atomic `elden-ota` + `tablet_selfcheck.py --live` (`32/32 PASS`, `en1` active, `DBG1`/`DBG3` live, 0 idle kext errors).
   - Optional physical USB Host verification: plug USB-UART dongle / Android phone / iPhone into long-edge USB-C -> confirm `Sm8750UsbHost` transitions `device -> host -> device`, `/dev/cu.usb*` or `adb devices` / `idevice_id` enumerates, and unplugging restores `DBG1`/`DBG3`/`en1` cleanly.
