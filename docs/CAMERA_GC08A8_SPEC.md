# Front 8 MP Camera (`GC08A8`) Bring-Up Spec, Safety Gates & Counterexamples

> **Target**: Lenovo Legion Y700 Gen 4 (`TB322FC` / `elden`, SM8750P)
> **Machine-Checked Truth**: `boards/elden/board.toml` (`[camera]`, `[camera.wl2868c]`, `[camera.front]`), `config/pitfall_registry.toml` (Pitfall #33), `scripts/verify_release.py`, `tests/test_verify_release.py`.

---

## 1. Verified Hardware Contract (Primary Sources)

Upstream `onepluspad-2pro-macos v0.14.1` (`drivers/soc/camera/`) targets OnePlus Pad 2 Pro's RPMh-powered SmartSens `SC820CS`/`SC1300CS` sensors. On `TB322FC`, **~85% of the SM8750 CAMSS stack** (CAMCC/GCC/TITAN_TOP GDSC, MXC/MMCX votes, CSIPHY/CSID/TFE0 RAW10 double-buffered DMA, SMMU SID `0x1c00`, userspace ISP & `CMIOExtension`) is reusable, while **4 board-specific contracts differ**:

| Subsystem | OnePlus Pad 2 Pro (BANNED on `elden`) | Lenovo Y700 Gen 4 (`TB322FC` Verified Truth) |
| --- | --- | --- |
| **Sensor PMIC** | PMIC RPMh LDOs (`ldob4`, `ldoi1`, `ldob11`, `ldob16`) | External **WL2868C `@0x2f`** on shared **`i2c10` / SE2** (same bus as AW99706 backlight; Chip ID `0x00 -> 0x82` verified live on `c7af8daa`) |
| **Front Sensor Rails** | RPMh `ldob4`/`ldob11`/`ldob16` | WL2868C `DOVDD=LDO7` (`0x09`, sel `37`, 1.8 V), `DVDD=LDO2` (`0x04`, sel `99`, 1.2 V), `AVDD=LDO3` (`0x05`, sel `164`, 2.8 V); `LDO_ENABLE` reg `0x0e` (bit 7 = `SYS_ENABLE`, bits `6:0` = LDO1..7) |
| **Front Sensor IC** | SmartSens `SC820CS` (`0x10`, ID `0xd154`, BGGR) | GalaxyCore **GC08A8** (`0x31` = `0x62>>1`, reg `0x03f0` 2B BE -> **`0x08a8`**, RAW10 **RGGB**, physical rotation `270°`) |
| **Bus / Clock / PHY** | SW I2C GPIO 4/5, `MCLK4` 24 MHz, `csiphy5` | **CCI1 Master 1** (`GPIO 117/118`), **`MCLK4`** (`GPIO 93`, **19.2 MHz**), **`Reset GPIO 7`**, **`csiphy4`** (4-lane, `link_hz=336 MHz`) |

**Pin Isolation Guarantee**: Dedicated camera GPIOs `{7, 11, 92, 93, 113, 114, 117, 118}` have **zero overlap** with audio (`4, 5, 101`), touch SPI (`48..51, 162`), DP FSA4480 (`52, 53`), haptics (`56, 57`), LCD bias/reset (`72, 73, 98`), or AW99706 backlight `HWEN` (`88`).

---

## 2. Phased Bring-Up Plan & Acceptance Criteria

| Phase | Scope | Boot-Arg / Gate | Hardware Acceptance |
| --- | --- | --- | --- |
| **C0 (✅ Done `c7af8daa`)** | Read-only 2-byte WL2868C `@0x2f` probe inside `ErhaiBacklight` under `hwLock` | `elden-cam-probe=1` + `EldenCameraC0:` | `EldenCamWl2868cOk=Yes`, `ChipID=0x82`, `LdoEnable=0x80` (`ZeroLeak=Yes`), `elden-aw99706-error=0` |
| **C1 (✅ Done `be3245ca`)** | Locked `ErhaiBacklight` `EldenCameraPower` WL2868C front LDO7/2/3 sequencing + clean-room `Gc08a8.h`/`EldenCamera.cpp` (`MXC`/`MMCX` + `TITAN_TOP` GDSC + `MCLK4` 19.2 MHz `hid=1`/`HW_CLK_CTRL=0` + `EGPIO_ENABLE` + `GPIO 117/118` I2C + `Reset GPIO 7`) | `elden-cam=1` + `EldenCameraGC08A8:` + zero SmartSens markers in `MH_FILESET` | Verified `0x08a8` (`2216`) across **10/10** cycles (`EldenCamC1Error=none`), `EndEnable=0x80` (`ZeroLeak=Yes`), `elden-aw99706-error=0` |
| **C2 (RAW10 30 fps DMA)** | Wire `csiphy4` 4-lane 336 MHz + `CSID`/`TFE0` + SMMU `0x1c00` + `gc08a8` 1632×1224 (2×2 bin, 30 fps) register table | Same + ASan/UBSan host tests (`CameraPower`, `Gc08a8`) | `erhai-camera --front out.png` captures clean non-corrupt RGB frame; 0 SMMU faults; power returns to baseline on close |
| **C3 (macOS `CMIOExtension`)** | Adapt `ErhaiCameraIsp.h` (RGGB + 270° rotation), rebuild `project.img` with front-only `ErhaiCameraExtension.systemextension` | Same + `tablet_selfcheck --live` | Photo Booth / Safari WebRTC live 30 fps preview; clean `s2idle` sleep/wake with 0 rail leak |

---

## 3. Mandatory Safety Gates (Machine-Enforced)

1. **Binary Gate (`verify_release.py`)**:
   - `elden-cam-probe` must be `0` or `1`; `1` requires `b"EldenCameraC0:"`.
   - `elden-cam` must be `0` or `1` (rejects unverified `2` / rear-cam modes until chartered); `1` requires BOTH `org.erhai.driver.Sm8750Camera` AND `b"EldenCameraGC08A8:"`.
   - Whenever `org.erhai.driver.Sm8750Camera` is linked in `BOOT.BIN`, **forbid OnePlus SmartSens markers** (`sc820cs`, `sc1300cs`, `SC820CS`, `SC1300CS`, `SmartSens`) and require `b"EldenCameraGC08A8:"`.
2. **Board Contract Gate (`test_verify_release.py`)**:
   - Validates `boards/elden/board.toml` `[camera]` constants (`wl2868c_addr=0x2f`, `wl2868c_chip_id=0x82`, `front.address=0x31`, `front.chip_id=0x08a8`, `front.phy=4`, `front.mclk=4`, `front.mclk_hz=19200000`, `front.reset_gpio=7`, `front.cci_gpios=[117, 118]`), WL2868C LDO7/2/3 register/selector table, zero OnePlus PMIC rails, and zero GPIO collision with other subsystems.
3. **WL2868C Shared-`i2c10` & `s2idle` Zero-Leak Protocol**:
   - All WL2868C I2C accesses MUST serialize through `ErhaiBacklight`'s `hwLock` (never map TLMM `i2c10` concurrently from a second driver).
   - Writable register allowlist: ONLY `{0x03..0x09, 0x0e}` (never write `0x00`..`0x02` or unknown regs).
   - Never clear `SYS_ENABLE` (bit 7 of `0x0e`) while any LDO bit `[6:0]` is enabled (`(en & 0x7f) != 0 && (en & 0x80) == 0` is an illegal fault state).
   - Mandatory forced power-off on probe error, client close, driver `stop()`, and `kIOMessageSystemWillSleep`, verified by readback `(LDO_ENABLE & 0x7f) == 0`.

---

## 4. Negative Counterexamples (反例矩阵 — All Must FAIL Gates / Tests)

| ID | Negative Counterexample (反例) | Why Dangerous | Guard / Test |
| --- | --- | --- | --- |
| **C-NEG-1** | Linking upstream `Sm8750Camera` without `EldenCameraGC08A8:` marker | Runs OnePlus SmartSens/RPMh code on TB322FC | `verify_release.py` + `test_elden_camera_gc08a8_binary_gates_and_counterexamples` |
| **C-NEG-2** | Leaked OnePlus `SC820CS`/`SC1300CS`/`SmartSens` strings inside `Sm8750Camera` | Touches GPIO 4/5 (AW88461 speaker bus!) and OnePlus PMIC LDOs | `verify_release.py` + `test_elden_camera_gc08a8_binary_gates_and_counterexamples` |
| **C-NEG-3** | Enabling `elden-cam=1` without linking `Sm8750Camera` or marker | Silent misconfiguration / broken expectation | `verify_release.py` + `test_elden_camera_gc08a8_binary_gates_and_counterexamples` |
| **C-NEG-4** | Setting unverified `elden-cam=2` (rear S5KJNS / dual-cam) | Unqualified `csiphy3`/LDO1/LDO4 path | `verify_release.py` + `test_elden_camera_gc08a8_binary_gates_and_counterexamples` |
| **C-NEG-5** | `board.toml` `[camera]` contains OnePlus PMIC sensor rail (`ldob4`/`ldoi1`/`ldob11`/`ldob16`) | Over-voltages or conflicts with unrelated TB322FC PMIC rails | `test_elden_camera_gc08a8_board_contract_and_pin_isolation` |
| **C-NEG-6** | Camera GPIO list overlaps audio/touch/DP/haptics/LCD-bias/backlight pins | Can corrupt AW88461 audio, NT36536 touch, or LCD bias VSP/VSN | `test_elden_camera_gc08a8_board_contract_and_pin_isolation` |
| **C-NEG-7** | WL2868C `LDO_ENABLE` has `(en & 0x7f) != 0` at idle/sleep, or `en == 0x46` (`SYS_ENABLE=0` with LDOs on) | Breaks `0.38%/hr` `s2idle` standby or corrupts PMIC state | `test_elden_camera_gc08a8_binary_gates_and_counterexamples` (WL2868C invariant helper) |
| **C-NEG-8** | Writing WL2868C register outside `{0x03..0x09, 0x0e}` (e.g. `0x00` ID or `0x01` DISCHARGE/OCP) | Unintended PMIC configuration or brownout on shared `i2c10` | `test_elden_camera_gc08a8_binary_gates_and_counterexamples` (WL2868C allowlist) |
