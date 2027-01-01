// SPDX-License-Identifier: BSD-2-Clause-Patent
// EldenStatus.app v2.3.0 — Compact native macOS Control-Center popover for Legion Y700 Gen 4.
// - Zero subprocess forks on hot path: reads IOKit & sysctl directly.
// - Direct selection of adaptive or fixed display refresh rates.
// - Safe Aqua-session EldenUnlock integration (never calls SACSwitchToLoginWindow mid-sleep fade).

import AppKit
import AudioToolbox
import CoreAudio
import SwiftUI
import Darwin
import Foundation
import IOKit
import IOKit.hid
import CoreServices
import QuartzCore
import SystemConfiguration
import notify

// MARK: - Direct IOKit Reader (cached service handles, zero fork overhead)

@MainActor
enum IOKitReader {
    private static var serviceCache: [String: io_service_t] = [:]

    private static func cachedService(for className: String) -> io_service_t {
        if let existing = serviceCache[className], existing != IO_OBJECT_NULL {
            return existing
        }
        guard let matching = IOServiceMatching(className) else { return IO_OBJECT_NULL }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        if service != IO_OBJECT_NULL {
            serviceCache[className] = service
        }
        return service
    }

    private static func invalidateService(_ className: String) {
        if let old = serviceCache.removeValue(forKey: className), old != IO_OBJECT_NULL {
            IOObjectRelease(old)
        }
    }

    static func properties(ofClass className: String) -> [String: Any]? {
        for attempt in 0..<2 {
            let service = cachedService(for: className)
            guard service != IO_OBJECT_NULL else { return nil }
            var propsRef: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let dict = propsRef?.takeRetainedValue() as? [String: Any] {
                return dict
            }
            if attempt == 0 { invalidateService(className) }
        }
        return nil
    }

    static func property(ofClass className: String, key: String) -> AnyObject? {
        for attempt in 0..<2 {
            let service = cachedService(for: className)
            guard service != IO_OBJECT_NULL else { return nil }
            if let prop = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() {
                return prop
            }
            if attempt == 0 { invalidateService(className) }
        }
        return nil
    }

    static func int64(_ dict: [String: Any]?, _ key: String) -> Int64? {
        guard let val = dict?[key] else { return nil }
        if let n = val as? NSNumber { return n.int64Value }
        return nil
    }

    static func bool(_ dict: [String: Any]?, _ key: String) -> Bool? {
        guard let val = dict?[key] else { return nil }
        if let b = val as? Bool { return b }
        if let n = val as? NSNumber { return n.int64Value != 0 }
        return nil
    }

    static func string(_ dict: [String: Any]?, _ key: String) -> String? {
        dict?[key] as? String
    }

    @discardableResult
    static func setProperty(ofClass className: String, key: String, value: Any) -> Bool {
        guard let matching = IOServiceMatching(className) else { return false }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(service) }
        let dict: NSDictionary = [key: value]
        return IORegistryEntrySetCFProperties(service, dict) == KERN_SUCCESS
    }

    static func usbHostDeviceNames() -> [String] {
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { return [] }
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iter) }
        var names: [String] = []
        while true {
            let obj = IOIteratorNext(iter)
            if obj == IO_OBJECT_NULL { break }
            defer { IOObjectRelease(obj) }
            var propsRef: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(obj, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let dict = propsRef?.takeRetainedValue() as? [String: Any] {
                let prod = (dict["USB Product Name"] as? String) ?? (dict["kUSBProductString"] as? String)
                if let p = prod?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
                    names.append(p)
                }
            }
        }
        return names
    }
}

// MARK: - Telemetry Snapshot Model

struct EldenSnapshot {
    var uptimeStr: String = "--"

    // Battery & Power
    var percent: Int = 0
    var isCharging: Bool = false
    var externalConnected: Bool = false
    var packVoltageV: Double = 0
    var packCurrentA: Double = 0
    var packPowerW: Double = 0
    var systemInW: Double = 0
    var systemLoadW: Double = 0
    var batteryTempC: Double = 0
    var fullCapacityMah: Int = 0
    var designCapacityMah: Int = 7600
    var chargeCtrlEnabled: Bool = false
    var chargeModeCode: Int = 0
    var chargeHeld: Bool = false
    var chargeLimitPct: Int = 0
    var fwChargeActive: Bool = false
    var fwChargeHeld: Bool = false
    var fwChargeLimitPct: Int = 0
    var fwChargeSource: String = "none"
    var torchAvailable: Bool = false
    var torchLit: Bool = false
    var torchMa: Int = 0

    // USB-C Ports
    var longOnline: Bool = false
    var longPowerW: Double = 0
    var shortOnline: Bool = false
    var shortPowerW: Double = 0
    var lenovoIbusTotalMa: Int = 0
    var lenovoCp1IbusMa: Int = 0
    var lenovoCp2IbusMa: Int = 0
    var lenovoPpsStatus: Int = 0
    var lenovoTotalInW: Double = 0
    var usbHostRole: String = "device"
    var usbMuxAvailable: Bool = false
    var usbMuxPolicyCode: Int = 0
    var usbMuxPort: Int = 1
    var usbMuxGpio29: Int = 0
    var usbDevices: [String] = []

    // Core Hardware (condensed)
    var cpuTempC: Double = 0
    var skinTempC: Double = 0
    var brightnessNits: Double = 0

    // Refresh Rate & Display Pipeline Telemetry
    var refreshHz: Int = 165
    var wsRefreshHz: Int = 0
    var dpuFlips: Int64 = 0
    var dpuCompressedFlips: Int64 = 0
    var refreshReason: String = ""
    var powerProfile = ""
    var powerNote = ""
    var wifiLowLatency: Bool? = nil
    var wifiLowLatencyMode: String = ""
    var wifiLowLatencyReason: String = ""
    var wifiLowLatencyDispatched: Bool? = nil
    var wifiLowLatencyOk: Bool? = nil
    var experimental: [String: ExperimentalState] = [:]

    struct ExperimentalState {
        var available: Bool = false
        var enabled: Bool = false
        var busy: Bool = false
        var ok: Bool = true
    }

    var activeDisplayPowerW: Double {
        let bestInW = max(systemInW, max(lenovoTotalInW, max(shortPowerW, longPowerW)))
        if isCharging {
            return max(bestInW, max(0, packPowerW))
        } else if externalConnected && bestInW >= 0.5 {
            return bestInW
        } else {
            return systemLoadW >= 0.3 ? systemLoadW : abs(packPowerW)
        }
    }

    // Mirrors PowerSourceMap.h dual-port input selection: requires at least one online USB-C sink
    // and prefers whichever online port has fast-charge HV (>= 7.5 V) or higher measured power.
    @MainActor
    private mutating func applyLenovoIbusTelemetry(ep: [String: Any], longV lv: Double) {
        guard (longOnline || shortOnline),
              let totalMa = IOKitReader.int64(ep, "LenovoIbusTotalMA"),
              totalMa > 0, totalMa <= 10_000 else { return }
        lenovoIbusTotalMa = Int(totalMa)
        let sv = Double(IOKitReader.int64(ep, "ShortPortVoltageUV") ?? 0) / 1_000_000.0
        let useShort = shortOnline && (!longOnline || (sv >= 7.5 && lv < 7.5) || shortPowerW > longPowerW)
        let activeV = useShort ? sv : lv
        if activeV >= 3.5 {
            lenovoTotalInW = activeV * Double(totalMa) / 1000.0
        }
    }

    var batteryHealthPct: Int {
        guard designCapacityMah > 0, fullCapacityMah > 0 else { return 0 }
        return min(100, Int(round(Double(fullCapacityMah) * 100.0 / Double(designCapacityMah))))
    }

    /// Read-only JSON-serializable telemetry dictionary exposed to plugins with `telemetry.read`.
    func toPluginDictionary() -> [String: Any] {
        [
            "uptime": uptimeStr,
            "battery_percent": percent,
            "is_charging": isCharging,
            "external_connected": externalConnected,
            "pack_power_w": (packPowerW * 10).rounded() / 10,
            "display_power_w": (activeDisplayPowerW * 10).rounded() / 10,
            "system_load_w": (systemLoadW * 10).rounded() / 10,
            "battery_temp_c": (batteryTempC * 10).rounded() / 10,
            "battery_health_pct": batteryHealthPct,
            "cpu_temp_c": (cpuTempC * 10).rounded() / 10,
            "skin_temp_c": (skinTempC * 10).rounded() / 10,
            "brightness_nits": Int(round(brightnessNits)),
            "refresh_hz": refreshHz,
            "ws_refresh_hz": wsRefreshHz,
            "power_profile": powerProfile,
            "charge_mode_code": chargeModeCode,
            "wifi_low_latency_mode": wifiLowLatencyMode,
            "torch_lit": torchLit,
        ]
    }

    var powerState: String {
        if chargeHeld && externalConnected {
            if chargeModeCode == 1 { return "插电直供" }
            if chargeLimitPct > 0 { return "限充 \(chargeLimitPct)%" }
            return "暂停充电"
        }
        if fwChargeHeld && externalConnected {
            if fwChargeLimitPct > 0 { return "固件限充 \(fwChargeLimitPct)%" }
            return "固件停充"
        }
        if isCharging { return "充电中" }
        if externalConnected { return percent >= 99 ? "已充满" : "外接供电" }
        return "电池供电"
    }

    var portStatus: String {
        if shortOnline { return "短边 USB-C" }
        if usbHostRole == "host" { return usbDevices.first ?? "长边外设" }
        if longOnline { return "长边 USB-C" }
        return ""
    }

    struct RefreshDaemonState {
        var activeHz: Int = 0
        var configMode: String = ""
        var reason: String = ""
        var idleDropped: Bool? = nil
        var displayOn: Bool = true
        var powerProfile: String = ""
        var powerNote: String = ""
        var wifiLowLatency: Bool? = nil
        var wifiLowLatencyMode: String = ""
        var wifiLowLatencyReason: String = ""
        var wifiLowLatencyDispatched: Bool? = nil
        var wifiLowLatencyOk: Bool? = nil
        var experimental: [String: ExperimentalState] = [:]
    }

    @MainActor
    private static var cachedRefreshStateMtime: Double = -1
    @MainActor
    private static var cachedRefreshState = RefreshDaemonState()

    @MainActor
    static func readRefreshDaemonStateCached() -> RefreshDaemonState {
        let path = "/Users/Shared/elden-refresh-state.json"
        var st = stat()
        let mtime: Double = (stat(path, &st) == 0)
            ? (Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) * 1e-9)
            : -1
        if mtime != cachedRefreshStateMtime {
            cachedRefreshStateMtime = mtime
            var fresh = RefreshDaemonState()
            if mtime >= 0,
               let stData = try? Data(contentsOf: URL(fileURLWithPath: path)),
               let obj = try? JSONSerialization.jsonObject(with: stData) as? [String: Any] {
                fresh.powerProfile = obj["power_profile"] as? String ?? ""
                fresh.powerNote = obj["power_note"] as? String ?? ""
                if let r = obj["reason"] as? String { fresh.reason = r }
                if let ah = obj["active_hz"] as? Int, ah > 0 { fresh.activeHz = ah }
                if let cm = obj["config_mode"] as? String { fresh.configMode = cm }
                if let id = obj["idle_dropped"] as? Bool { fresh.idleDropped = id }
                if let disp = obj["display_on"] as? Bool { fresh.displayOn = disp }
                if let wll = obj["wifi_low_latency"] as? Bool { fresh.wifiLowLatency = wll }
                if let wlm = obj["wifi_low_latency_mode"] as? String { fresh.wifiLowLatencyMode = wlm }
                if let wlr = obj["wifi_low_latency_reason"] as? String { fresh.wifiLowLatencyReason = wlr }
                if let wld = obj["wifi_low_latency_dispatched"] as? Bool { fresh.wifiLowLatencyDispatched = wld }
                if let wlo = obj["wifi_low_latency_ok"] as? Bool { fresh.wifiLowLatencyOk = wlo }
                if let expObj = obj["experimental"] as? [String: [String: Any]] {
                    var parsed: [String: ExperimentalState] = [:]
                    for (k, v) in expObj {
                        parsed[k] = ExperimentalState(
                            available: (v["available"] as? Bool) ?? false,
                            enabled: (v["enabled"] as? Bool) ?? false,
                            busy: (v["busy"] as? Bool) ?? false,
                            ok: (v["ok"] as? Bool) ?? true
                        )
                    }
                    fresh.experimental = parsed
                }
            }
            cachedRefreshState = fresh
        }
        return cachedRefreshState
    }

    @MainActor
    private static func readRefreshStateCached(into s: inout EldenSnapshot) {
        let st = readRefreshDaemonStateCached()
        s.powerProfile = st.powerProfile
        s.powerNote = st.powerNote
        s.wifiLowLatency = st.wifiLowLatency
        s.wifiLowLatencyMode = st.wifiLowLatencyMode
        s.wifiLowLatencyReason = st.wifiLowLatencyReason
        s.wifiLowLatencyDispatched = st.wifiLowLatencyDispatched
        s.wifiLowLatencyOk = st.wifiLowLatencyOk
        s.experimental = st.experimental
        if !st.reason.isEmpty { s.refreshReason = st.reason }
        if st.activeHz > 0 { s.refreshHz = st.activeHz }
    }

    @MainActor
    static func collectMenuBar(thermal: Bool = false) -> EldenSnapshot {
        var s = EldenSnapshot()

        if let sb = IOKitReader.properties(ofClass: "AppleSmartBattery") {
            s.percent = Int(IOKitReader.int64(sb, "CurrentCapacity") ?? 0)
            s.batteryTempC = Double(IOKitReader.int64(sb, "Temperature") ?? 0) / 100.0
            s.isCharging = IOKitReader.bool(sb, "IsCharging") ?? false
            s.externalConnected = IOKitReader.bool(sb, "ExternalConnected") ?? false
            s.packVoltageV = Double(IOKitReader.int64(sb, "Voltage") ?? 0) / 1000.0
            let rawAmp = IOKitReader.int64(sb, "InstantAmperage") ?? 0
            s.packCurrentA = Double(rawAmp) / 1000.0
            s.packPowerW = s.packVoltageV * s.packCurrentA
            if let td = sb["PowerTelemetryData"] as? [String: Any] {
                s.systemInW = Double(IOKitReader.int64(td, "SystemPowerIn") ?? 0) / 1000.0
                s.systemLoadW = Double(IOKitReader.int64(td, "SystemLoad") ?? 0) / 1000.0
            }
        }

        if let ep = IOKitReader.properties(ofClass: "ErhaiPower") {
            if let pv = IOKitReader.int64(ep, "PackVoltageUV"), pv > 0 {
                s.packVoltageV = Double(pv) / 1_000_000.0
            }
            if let nc = IOKitReader.int64(ep, "NetChargeCurrentUA") {
                s.packCurrentA = Double(nc) / 1_000_000.0
                s.packPowerW = s.packVoltageV * s.packCurrentA
            }
            s.longOnline = (IOKitReader.int64(ep, "ExternalOnline") ?? 0) != 0
            let lv = Double(IOKitReader.int64(ep, "VBUSMicrovolts") ?? 0) / 1_000_000.0
            let la = Double(max(0, IOKitReader.int64(ep, "IBUSMicroamps") ?? 0)) / 1_000_000.0
            s.longPowerW = lv * la
            if let shortOn = IOKitReader.int64(ep, "ShortPortOnline") {
                s.shortOnline = shortOn != 0
                let sv = Double(IOKitReader.int64(ep, "ShortPortVoltageUV") ?? 0) / 1_000_000.0
                let sa = Double(max(0, IOKitReader.int64(ep, "ShortPortCurrentUA") ?? 0)) / 1_000_000.0
                s.shortPowerW = sv * sa
            }
            s.applyLenovoIbusTelemetry(ep: ep, longV: lv)
        }

        if let role = IOKitReader.property(ofClass: "Sm8750UsbHost", key: "sm8750-usbhost-role") as? String {
            s.usbHostRole = role
        }
        if let hzNum = IOKitReader.property(ofClass: "Sm8750Dpu", key: "sm8750-dpu-mode-hz") as? NSNumber,
           hzNum.int64Value > 0 {
            s.refreshHz = Int(hzNum.int64Value)
        }
        if thermal, let th = IOKitReader.properties(ofClass:"Sm8750Thermal") {
            s.cpuTempC = Double(IOKitReader.int64(th,"hottest-cpu-deci-c") ?? 0) / 10
            s.skinTempC = Double(IOKitReader.int64(th,"skin-mC") ?? 0) / 1000
        }
        readRefreshStateCached(into: &s)
        return s
    }

    @MainActor
    static func collect() -> EldenSnapshot {
        var s = EldenSnapshot()

        var tv = timeval()
        var sz = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        if sysctl(&mib, 2, &tv, &sz, nil, 0) == 0 {
            let secs = max(0, Int(Date().timeIntervalSince1970) - tv.tv_sec)
            let h = secs / 3600
            let m = (secs % 3600) / 60
            s.uptimeStr = h > 0 ? "\(h)h \(m)m" : "\(m)m"
        }

        if let sb = IOKitReader.properties(ofClass: "AppleSmartBattery") {
            s.percent = Int(IOKitReader.int64(sb, "CurrentCapacity") ?? 0)
            s.isCharging = IOKitReader.bool(sb, "IsCharging") ?? false
            s.externalConnected = IOKitReader.bool(sb, "ExternalConnected") ?? false
            s.packVoltageV = Double(IOKitReader.int64(sb, "Voltage") ?? 0) / 1000.0
            let rawAmp = IOKitReader.int64(sb, "InstantAmperage") ?? 0
            s.packCurrentA = Double(rawAmp) / 1000.0
            s.packPowerW = s.packVoltageV * s.packCurrentA
            s.batteryTempC = Double(IOKitReader.int64(sb, "Temperature") ?? 0) / 100.0
            s.designCapacityMah = Int(IOKitReader.int64(sb, "DesignCapacity") ?? 7600)
            s.fullCapacityMah = Int(IOKitReader.int64(sb, "AppleRawMaxCapacity") ?? 0)
            if let td = sb["PowerTelemetryData"] as? [String: Any] {
                s.systemInW = Double(IOKitReader.int64(td, "SystemPowerIn") ?? 0) / 1000.0
                s.systemLoadW = Double(IOKitReader.int64(td, "SystemLoad") ?? 0) / 1000.0
            }
        }

        if let ep = IOKitReader.properties(ofClass: "ErhaiPower") {
            if let pv = IOKitReader.int64(ep, "PackVoltageUV"), pv > 0 {
                s.packVoltageV = Double(pv) / 1_000_000.0
            }
            if let nc = IOKitReader.int64(ep, "NetChargeCurrentUA") {
                s.packCurrentA = Double(nc) / 1_000_000.0
                s.packPowerW = s.packVoltageV * s.packCurrentA
            }
            s.longOnline = (IOKitReader.int64(ep, "ExternalOnline") ?? 0) != 0
            let lv = Double(IOKitReader.int64(ep, "VBUSMicrovolts") ?? 0) / 1_000_000.0
            let la = Double(max(0, IOKitReader.int64(ep, "IBUSMicroamps") ?? 0)) / 1_000_000.0
            s.longPowerW = lv * la
            if let shortOn = IOKitReader.int64(ep, "ShortPortOnline") {
                s.shortOnline = shortOn != 0
                let sv = Double(IOKitReader.int64(ep, "ShortPortVoltageUV") ?? 0) / 1_000_000.0
                let sa = Double(max(0, IOKitReader.int64(ep, "ShortPortCurrentUA") ?? 0)) / 1_000_000.0
                s.shortPowerW = sv * sa
            }
            s.applyLenovoIbusTelemetry(ep: ep, longV: lv)
            s.lenovoCp1IbusMa = Int(max(0, IOKitReader.int64(ep, "LenovoCp1IbusMA") ?? 0))
            s.lenovoCp2IbusMa = Int(max(0, IOKitReader.int64(ep, "LenovoCp2IbusMA") ?? 0))
            s.lenovoPpsStatus = Int(IOKitReader.int64(ep, "LenovoPpsStatus") ?? 0)
            s.chargeCtrlEnabled = IOKitReader.bool(ep, "EldenChargeCtrlEnabled") ?? false
            s.chargeModeCode = Int(IOKitReader.int64(ep, "EldenChargeModeCode") ?? 0)
            s.chargeHeld = IOKitReader.bool(ep, "EldenChargeHeld") ?? false
            s.chargeLimitPct = Int(IOKitReader.int64(ep, "EldenChargeLimitPercent") ?? 0)
            s.fwChargeActive = IOKitReader.bool(ep, "EldenFirmwareProtectionActive") ?? false
            s.fwChargeHeld = IOKitReader.bool(ep, "EldenFirmwareProtectionHeld") ?? false
            s.fwChargeLimitPct = Int(IOKitReader.int64(ep, "EldenFirmwareProtectionEndPct") ?? 0)
            s.fwChargeSource = IOKitReader.string(ep, "EldenFirmwareProtectionSource") ?? "none"
        }

        if let uh = IOKitReader.properties(ofClass: "Sm8750UsbHost") {
            s.usbHostRole = IOKitReader.string(uh, "sm8750-usbhost-role") ?? "device"
            s.usbMuxAvailable = IOKitReader.bool(uh, "sm8750-usbhost-mux-available") ?? false
            s.usbMuxPolicyCode = Int(IOKitReader.int64(uh, "sm8750-usbhost-mux-policy-code") ?? 0)
            s.usbMuxPort = Int(IOKitReader.int64(uh, "sm8750-usbhost-mux-port") ?? 1)
            s.usbMuxGpio29 = Int(IOKitReader.int64(uh, "sm8750-usbhost-mux-gpio29") ?? 0)
        }
        if let tr = IOKitReader.properties(ofClass: "Sm8750Torch") {
            let level = Int(IOKitReader.int64(tr, "sm8750-torch") ?? 0)
            s.torchAvailable = (level >= 2)
            s.torchLit = IOKitReader.bool(tr, "sm8750-torch-lit") ?? false
            s.torchMa = Int(IOKitReader.int64(tr, "sm8750-torch-ma") ?? 0)
        }
        if s.usbHostRole == "host" {
            s.usbDevices = IOKitReader.usbHostDeviceNames()
        }

        if let th = IOKitReader.properties(ofClass: "Sm8750Thermal") {
            s.cpuTempC = Double(IOKitReader.int64(th, "hottest-cpu-deci-c") ?? 0) / 10.0
            s.skinTempC = Double(IOKitReader.int64(th, "skin-mC") ?? 0) / 1000.0
        }

        if let bl = IOKitReader.properties(ofClass: "ErhaiBacklight") {
            if let params = bl["IODisplayParameters"] as? [String: Any],
               let bn = params["BrightnessMilliNits"] as? [String: Any],
               let val = IOKitReader.int64(bn, "value") {
                s.brightnessNits = Double(val) / 1000.0
            }
        }
        if let gop = IOKitReader.properties(ofClass: "NativeGopDisplay"), s.brightnessNits == 0 {
            if let nitsFix = IOKitReader.int64(gop, "erhai-swap-brightness-nits-16.16") {
                s.brightnessNits = Double(nitsFix) / 65536.0
            }
        }

        if let dpu = IOKitReader.properties(ofClass: "Sm8750Dpu") {
            if let hzVal = IOKitReader.int64(dpu, "sm8750-dpu-mode-hz"), hzVal > 0 {
                s.refreshHz = Int(hzVal)
            }
            s.dpuFlips = max(0, IOKitReader.int64(dpu, "sm8750-dpu-flips") ?? 0)
            s.dpuCompressedFlips = max(0, IOKitReader.int64(dpu, "sm8750-dpu-compressed-flips") ?? 0)
        }
        s.wsRefreshHz = DisplayRefreshSync.currentInternalPanelHz() ?? 0
        readRefreshStateCached(into: &s)
        return s
    }
}

// MARK: - WindowServer Refresh-Rate Sync (Internal TB322FC Panel Only, Pitfall #83/#87)

enum DisplayRefreshSync {
    private static let kEldenVendor: UInt32 = 0x0610
    private static let kEldenModel: UInt32 = 0x8750
    private static let kConfigPath = "/Users/Shared/elden-refresh.json"

    /// Debouncer for daemon-driven WindowServer refresh-rate switches (e.g. auto game boost
    /// 120 -> 165 Hz and game exit 165 -> 120 Hz) so rapid Alt-Tab never thrashes display
    /// reconfiguration while sustained mode changes still converge cleanly.
    struct Debouncer {
        let dwellSec: TimeInterval
        let cooldownSec: TimeInterval
        private(set) var pendingHz: Int?
        private(set) var pendingSince: TimeInterval = 0
        private(set) var lastCommitTime: TimeInterval = -.infinity

        init(dwellSec: TimeInterval = 1.0, cooldownSec: TimeInterval = 1.5) {
            self.dwellSec = dwellSec
            self.cooldownSec = cooldownSec
        }

        mutating func recordExternalCommit(at now: TimeInterval) {
            pendingHz = nil
            pendingSince = 0
            lastCommitTime = now
        }

        mutating func evaluate(desiredHz: Int?, now: TimeInterval) -> Int? {
            guard let desired = desiredHz else {
                pendingHz = nil
                pendingSince = 0
                return nil
            }
            if pendingHz != desired {
                pendingHz = desired
                pendingSince = now
                return nil
            }
            guard (now - pendingSince) >= dwellSec,
                  (now - lastCommitTime) >= cooldownSec else {
                return nil
            }
            pendingHz = nil
            pendingSince = 0
            lastCommitTime = now
            return desired
        }
    }

    @MainActor private static var debouncer = Debouncer()
    @MainActor private static var cachedCfgMtime: Double = -1
    @MainActor private static var cachedCfgMode: String = "auto"
    @MainActor private static var cachedDailyHz: Int = 120

    /// Pure decision helper: returns the WindowServer CGDisplayMode Hz to switch to, or nil if no change is needed.
    /// - Fixed mode ("60".."165"): always return target when `userInitiated` (so selecting Fixed 165 Hz during a
    ///   session-only Auto 165 Hz boost still commits permanently), or on passive checks when Hz differs.
    /// - Auto mode (`userInitiated == true`): always restore & persist dailyHz (90/120), including fixed 60 Hz -> auto 120 Hz.
    /// - Auto mode (`userInitiated == false`): passive launch guard that fixes non-integer beat-frequency
    ///   mismatches (e.g. 144/165 Hz vs 120 Hz) while leaving exact integer divisors (60 divides 120) untouched.
    static func targetWsHz(
        configMode: String,
        dailyHz: Int,
        currentWsHz: Int,
        userInitiated: Bool = false
    ) -> Int? {
        guard currentWsHz > 0 else { return nil }
        switch configMode {
        case "60", "90", "120", "144", "165":
            guard let fixed = Int(configMode), (userInitiated || currentWsHz != fixed) else { return nil }
            return fixed
        default: // "auto"
            let ceiling = (dailyHz == 90) ? 90 : 120
            if userInitiated { return ceiling }
            if currentWsHz == ceiling { return nil }
            // Avoid non-integer beat frequencies (e.g. 144/165 Hz WindowServer vs 120 Hz DPU).
            if currentWsHz > ceiling || (ceiling % currentWsHz != 0) {
                return ceiling
            }
            return nil
        }
    }

    /// Pure decision helper for syncing WindowServer to elden-refreshd's active non-idle target Hz
    /// (covers auto-mode game boost 120 -> 144/165 Hz, exit back to 120/90 Hz, and sustained
    /// thermal/battery/low-power caps while explicitly excluding transient idle drops and dark screen).
    static func daemonTargetWsHz(
        configMode: String,
        dailyHz: Int,
        daemonHz: Int,
        daemonConfigMode: String,
        daemonReason: String,
        idleDropped: Bool?,
        displayOn: Bool,
        currentWsHz: Int
    ) -> Int? {
        guard displayOn, currentWsHz > 0 else { return nil }
        // Wait for elden-refreshd to reload elden-refresh.json after a config mode change.
        if !daemonConfigMode.isEmpty && daemonConfigMode != configMode {
            return nil
        }
        switch configMode {
        case "60", "90", "120", "144", "165":
            guard let fixed = Int(configMode), currentWsHz != fixed else { return nil }
            return fixed
        default: // "auto"
            let isIdle = (idleDropped == true) || daemonReason.contains("静置")
            if isIdle {
                return nil
            }
            guard daemonHz > 0 else {
                return targetWsHz(configMode: configMode, dailyHz: dailyHz, currentWsHz: currentWsHz, userInitiated: false)
            }
            return (currentWsHz != daemonHz) ? daemonHz : nil
        }
    }

    static func internalPanelDisplayID() -> CGDirectDisplayID? {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var list = Array(repeating: CGDirectDisplayID(0), count: Int(count))
        guard CGGetActiveDisplayList(count, &list, &count) == .success else { return nil }
        let active = list.prefix(Int(count))
        if let builtin = active.first(where: { CGDisplayIsBuiltin($0) != 0 }) {
            return builtin
        }
        if let matched = active.first(where: { CGDisplayVendorNumber($0) == kEldenVendor && CGDisplayModelNumber($0) == kEldenModel }) {
            return matched
        }
        return nil
    }

    static func currentInternalPanelHz() -> Int? {
        guard let id = internalPanelDisplayID(),
              let mode = CGDisplayCopyDisplayMode(id) else { return nil }
        let hz = Int(llround(mode.refreshRate))
        return hz > 0 ? hz : nil
    }

    @discardableResult
    static func syncInternalPanel(toHz targetHz: Int, persist: Bool = true) -> Bool {
        guard targetHz > 0,
              let id = internalPanelDisplayID(),
              let current = CGDisplayCopyDisplayMode(id) else { return false }
        // Only skip equal-rate commits for non-persistent (.forSession) requests; persistent
        // commits must still run so a manual fixed mode overwrites a prior permanent DisplaySets rate.
        if !persist, Int(llround(current.refreshRate)) == targetHz { return true }
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue as Any] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode] else { return false }
        let w = current.width, h = current.height, pw = current.pixelWidth, ph = current.pixelHeight
        guard let desired = modes.first(where: {
            $0.width == w && $0.height == h &&
            $0.pixelWidth == pw && $0.pixelHeight == ph &&
            Int(llround($0.refreshRate)) == targetHz
        }) else { return false }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg else { return false }
        guard CGConfigureDisplayWithDisplayMode(cfg, id, desired, nil) == .success else {
            CGCancelDisplayConfiguration(cfg)
            return false
        }
        let opt: CGConfigureOption = persist ? .permanently : .forSession
        return CGCompleteDisplayConfiguration(cfg, opt) == .success
    }

    @MainActor
    private static func readConfigCached() -> (mode: String, dailyHz: Int) {
        var st = stat()
        let mtime: Double = (stat(kConfigPath, &st) == 0)
            ? (Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) * 1e-9)
            : -1
        if mtime != cachedCfgMtime {
            cachedCfgMtime = mtime
            cachedCfgMode = "auto"
            cachedDailyHz = 120
            if mtime >= 0,
               let data = try? Data(contentsOf: URL(fileURLWithPath: kConfigPath)),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                cachedCfgMode = (dict["mode"] as? String) ?? "auto"
                cachedDailyHz = (dict["daily_hz"] as? Int) ?? 120
            }
        }
        return (cachedCfgMode, cachedDailyHz)
    }

    @MainActor
    @discardableResult
    static func syncIfNeeded(
        configMode: String,
        dailyHz: Int,
        userInitiated: Bool = false,
        persist: Bool = true
    ) -> Bool {
        if userInitiated {
            debouncer.recordExternalCommit(at: ProcessInfo.processInfo.systemUptime)
        }
        guard let cur = currentInternalPanelHz(),
              let target = targetWsHz(
                  configMode: configMode,
                  dailyHz: dailyHz,
                  currentWsHz: cur,
                  userInitiated: userInitiated
              ) else {
            return false
        }
        let ok = syncInternalPanel(toHz: target, persist: persist)
        if ok {
            debouncer.recordExternalCommit(at: ProcessInfo.processInfo.systemUptime)
        }
        return ok
    }

    @MainActor
    @discardableResult
    static func syncFromDaemon(
        daemonHz: Int,
        daemonConfigMode: String,
        daemonReason: String,
        idleDropped: Bool?,
        displayOn: Bool,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        let cfg = readConfigCached()
        guard let cur = currentInternalPanelHz() else { return false }
        let desired = daemonTargetWsHz(
            configMode: cfg.mode,
            dailyHz: cfg.dailyHz,
            daemonHz: daemonHz,
            daemonConfigMode: daemonConfigMode,
            daemonReason: daemonReason,
            idleDropped: idleDropped,
            displayOn: displayOn,
            currentWsHz: cur
        )
        guard let target = debouncer.evaluate(desiredHz: desired, now: now) else {
            return false
        }
        // In auto mode, dynamic game-boost / thermal / low-power switches use .forSession
        // to avoid DisplaySets plist churn on Alt-Tab and preserve daily_hz across reboots.
        return syncInternalPanel(toHz: target, persist: cfg.mode != "auto")
    }
}

/// Wake-time Metal shader cache page preloader (iDroid #5145/#5402):
/// asynchronously advises the kernel to page in hot shader caches after display/system wake,
/// with cooldown and power/thermal guards so it never adds contention under load.
enum ShaderCacheWakePreloader {
    struct Gate {
        let cooldownSec: TimeInterval
        private(set) var lastTriggeredAt: TimeInterval = -.infinity

        init(cooldownSec: TimeInterval = 20.0) {
            self.cooldownSec = cooldownSec
        }

        mutating func shouldTrigger(
            now: TimeInterval,
            lowPowerMode: Bool,
            thermalState: ProcessInfo.ThermalState
        ) -> Bool {
            guard !lowPowerMode else { return false }
            guard thermalState == .nominal || thermalState == .fair else { return false }
            guard now - lastTriggeredAt >= cooldownSec else { return false }
            lastTriggeredAt = now
            return true
        }
    }

    private static let binaryPath = "/usr/local/bin/elden-shader-warmup"
    @MainActor private static var gate = Gate()

    @MainActor
    static func triggerIfEligible(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let pi = ProcessInfo.processInfo
        guard gate.shouldTrigger(now: now, lowPowerMode: pi.isLowPowerModeEnabled, thermalState: pi.thermalState) else {
            return
        }
        guard FileManager.default.isExecutableFile(atPath: binaryPath) else { return }
        DispatchQueue.global(qos: .utility).async {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: binaryPath)
            task.arguments = ["--preload-caches"]
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            try? task.run()
            task.waitUntilExit()
        }
    }
}

// MARK: - Panel components

@MainActor
private enum Theme {
    static func isDark(_ view: NSView) -> Bool {
        view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static func symbol(_ name: String, size: CGFloat = 12, weight: NSFont.Weight = .medium) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        return img
    }

    static func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .medium,
                      color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        return label
    }

    static func number(_ size: CGFloat, weight: NSFont.Weight = .semibold) -> NSTextField {
        let field = label("—")
        field.font = .monospacedDigitSystemFont(ofSize: size, weight: weight)
        return field
    }

    static func icon(_ name: String, size: CGFloat = 13) -> NSImageView {
        let view = NSImageView()
        view.image = symbol(name, size: size)
        view.contentTintColor = .secondaryLabelColor
        return view
    }

    static func row(_ items: [NSView], spacing: CGFloat = 6) -> NSStackView {
        let row = NSStackView(views: items)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = spacing
        return row
    }

    static func spacer() -> NSView {
        let space = NSView()
        space.setContentHuggingPriority(.init(1), for: .horizontal)
        return space
    }
}

@MainActor
private final class PanelSection: NSStackView {
    static var activeCornerRadius: CGFloat = 13
    static var activeCustomOpacity: Double? = nil
    static var activeCenterTheme: CenterThemeSpec = CenterThemeSpec.builtinThemes[0]

    init(rows: [NSView], spacing: CGFloat = 10, paddingV: CGFloat = 9, paddingH: CGFloat = 13) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        self.spacing = spacing
        edgeInsets = NSEdgeInsets(top: paddingV, left: paddingH, bottom: paddingV, right: paddingH)
        for item in rows {
            addArrangedSubview(item)
            item.widthAnchor.constraint(equalTo: widthAnchor, constant: -(paddingH * 2)).isActive = true
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let theme = Self.activeCenterTheme
        let r = theme.id == CenterThemeSpec.defaultGlassId ? Self.activeCornerRadius : theme.clampedCornerRadius
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: r, yRadius: r)
        if theme.id == CenterThemeSpec.defaultGlassId {
            let alpha: CGFloat
            if let custom = Self.activeCustomOpacity {
                alpha = CGFloat(min(0.85, max(0.25, custom)))
            } else {
                alpha = Theme.isDark(self) ? 0.42 : 0.62
            }
            NSColor.controlBackgroundColor.withAlphaComponent(alpha).setFill()
            path.fill()
            NSColor.separatorColor.withAlphaComponent(0.16).setStroke()
            path.lineWidth = 0.5
            path.stroke()
        } else {
            let palette = theme.palette(isDark: Theme.isDark(self))
            palette.cardFill.nsColor.setFill()
            path.fill()
            let bw = theme.clampedBorderWidth
            if bw > 0 {
                palette.cardBorder.nsColor.setStroke()
                path.lineWidth = bw
                path.stroke()
            }
        }
    }
}

@MainActor
private final class PluginRingGaugeView: NSView {
    var progress: Double = 0 { didSet { needsDisplay = true } }
    var tint: NSColor = .controlAccentColor { didSet { needsDisplay = true } }

    override var intrinsicContentSize: NSSize { NSSize(width: 26, height: 26) }

    override func draw(_ dirtyRect: NSRect) {
        let clamped = max(0.0, min(1.0, progress.isFinite ? progress : 0.0))
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let radius = max(4.0, min(bounds.width, bounds.height) * 0.5 - 3.0)
        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = 3.0
        NSColor.labelColor.withAlphaComponent(0.12).setStroke()
        track.stroke()
        guard clamped > 0.005 else { return }
        let arc = NSBezierPath()
        arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - CGFloat(360.0 * clamped), clockwise: true)
        arc.lineWidth = 3.0
        arc.lineCapStyle = .round
        tint.setStroke()
        arc.stroke()
    }
}

@MainActor
private final class PluginSparklineView: NSView {
    var values: [Double] = [] { didSet { needsDisplay = true } }
    var tint: NSColor = .controlAccentColor { didSet { needsDisplay = true } }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 26) }

    override func draw(_ dirtyRect: NSRect) {
        let bg = NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4)
        NSColor.labelColor.withAlphaComponent(0.06).setFill()
        bg.fill()
        let finite = values.filter(\.isFinite)
        guard finite.count >= 2 else { return }
        let minV = finite.min() ?? 0
        let maxV = finite.max() ?? 1
        let span = max(0.0001, maxV - minV)
        let padX: CGFloat = 4
        let padY: CGFloat = 4
        let w = max(1, bounds.width - padX * 2)
        let h = max(1, bounds.height - padY * 2)
        let line = NSBezierPath()
        for (i, v) in finite.enumerated() {
            let x = padX + w * CGFloat(i) / CGFloat(finite.count - 1)
            let y = padY + h * CGFloat((v - minV) / span)
            if i == 0 { line.move(to: NSPoint(x: x, y: y)) }
            else { line.line(to: NSPoint(x: x, y: y)) }
        }
        line.lineWidth = 1.6
        line.lineJoinStyle = .round
        line.lineCapStyle = .round
        tint.setStroke()
        line.stroke()
    }
}

@MainActor
private final class BatteryLevel: NSView {
    var percent = 0 { didSet { needsDisplay = true } }
    var tint = NSColor.systemTeal { didSet { needsDisplay = true } }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 8) }

    override func draw(_ dirtyRect: NSRect) {
        let track = NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4)
        NSColor.labelColor.withAlphaComponent(0.09).setFill()
        track.fill()
        let width = bounds.width * CGFloat(min(100, max(0, percent))) / 100
        guard width > 0 else { return }
        let fill = NSRect(x: 0, y: 0, width: width, height: bounds.height)
        let path = NSBezierPath(roundedRect: fill, xRadius: 4, yRadius: 4)
        tint.setFill()
        path.fill()
    }
}

@MainActor
private final class Reading: NSStackView {
    private let value = Theme.number(16, weight: .medium)
    private let icon: NSImageView

    init(_ title: String, symbol: String) {
        icon = Theme.icon(symbol, size: 11.5)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .centerX
        spacing = 2
        addArrangedSubview(Theme.row([icon, Theme.label(title, size: 11.5, color: .secondaryLabelColor)], spacing: 4))
        addArrangedSubview(value)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ text: String, warning: NSColor? = nil) {
        value.stringValue = text
        value.textColor = warning ?? .labelColor
        icon.contentTintColor = warning ?? .secondaryLabelColor
    }
}

@MainActor
private final class RefreshSelector: NSSegmentedControl {
    static let modes = ["auto", "60", "90", "120", "144", "165"]
    private var scroll: CGFloat = 0

    init() {
        super.init(frame: .zero)
        segmentCount = Self.modes.count
        trackingMode = .selectOne
        for (index, mode) in Self.modes.enumerated() {
            setLabel(mode == "auto" ? "自动" : mode, forSegment: index)
        }
        segmentStyle = .rounded
        segmentDistribution = .fillEqually
        controlSize = .regular
        selectedSegmentBezelColor = .controlAccentColor
        setAccessibilityLabel("刷新率，单位赫兹")
    }
    required init?(coder: NSCoder) { fatalError() }

    override func scrollWheel(with event: NSEvent) {
        if let panel = enclosingScrollView, let document = panel.documentView,
           document.frame.height > panel.contentSize.height,
           abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) {
            scroll = 0
            panel.scrollWheel(with: event)
            return
        }
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
            ? event.scrollingDeltaX : event.scrollingDeltaY
        if event.phase == .began { scroll = 0 }
        scroll -= delta
        guard abs(scroll) >= (event.hasPreciseScrollingDeltas ? 28 : 1) else { return }
        let next = selectedSegment + (scroll > 0 ? 1 : -1)
        scroll = 0
        guard Self.modes.indices.contains(next) else { return }
        selectedSegment = next
        sendAction(action, to: target)
    }
}

@MainActor
private final class ShortcutButton: NSButton {
    private let icon = NSImageView()
    private let caption: NSTextField
    private var heightConstraint: NSLayoutConstraint?
    var isToggled: Bool {
        get { state == .on }
        set {
            state = newValue ? .on : .off
            updateStyle()
        }
    }

    func setCaption(_ text: String) {
        if caption.stringValue != text {
            caption.stringValue = text
            setAccessibilityLabel(text)
        }
    }

    init(_ title: String, symbol: String, toggle: Bool = false) {
        caption = Theme.label(title, size: 11.5)
        super.init(frame: .zero)
        setButtonType(toggle ? .toggle : .momentaryChange)
        isBordered = false
        self.title = ""
        icon.image = Theme.symbol(symbol, size: 15.5)
        let content = NSStackView(views: [icon, caption])
        content.orientation = .vertical
        content.alignment = .centerX
        content.spacing = 3
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        let hc = heightAnchor.constraint(equalToConstant: 47)
        heightConstraint = hc
        NSLayoutConstraint.activate([
            hc,
            icon.heightAnchor.constraint(equalToConstant: 19),
            content.centerXAnchor.constraint(equalTo: centerXAnchor),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        setAccessibilityLabel(title)
        updateStyle()
    }

    func applyCompact(_ compact: Bool) {
        heightConstraint?.constant = compact ? 44 : 54
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStyle()
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        alphaValue = flag ? 0.65 : 1
    }

    func refreshThemeStyle() {
        updateStyle()
    }

    private func updateStyle() {
        let theme = PanelSection.activeCenterTheme
        let isDark = theme.wantsDarkAppearance || Theme.isDark(self)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if theme.id == CenterThemeSpec.defaultGlassId {
                let fill = NSColor.controlBackgroundColor.withAlphaComponent(isDark ? 0.42 : 0.56)
                layer?.backgroundColor = isToggled ? NSColor.controlAccentColor.cgColor : fill.cgColor
                layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.14).cgColor
                layer?.borderWidth = 0.5
                layer?.cornerRadius = 12
                icon.contentTintColor = isToggled ? .white : .labelColor
                caption.textColor = isToggled ? .white : .labelColor
            } else {
                let pal = theme.palette(isDark: isDark)
                let accLum = 0.2126 * pal.accentColor.r + 0.7152 * pal.accentColor.g + 0.0722 * pal.accentColor.b
                let toggledFg = accLum > 0.65 ? NSColor(white: 0.08, alpha: 1.0) : NSColor.white
                let normalFg = pal.primaryText.nsColor
                layer?.backgroundColor = isToggled ? pal.accentColor.nsColor.cgColor : pal.cardFill.nsColor.cgColor
                layer?.borderColor = pal.cardBorder.nsColor.cgColor
                layer?.borderWidth = theme.clampedBorderWidth
                layer?.cornerRadius = min(12, theme.clampedCornerRadius)
                icon.contentTintColor = isToggled ? toggledFg : normalFg
                caption.textColor = isToggled ? toggledFg : normalFg
            }
        }
    }
}

/// Compact Control Center-style 2-column navigation tile that pushes an embedded subpage.
@MainActor
private final class NavigationRow: NSButton {
    private let iconView: NSImageView
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField
    private let chevron: NSImageView

    var detailText: String {
        get { detailLabel.stringValue }
        set {
            detailLabel.stringValue = newValue
            detailLabel.isHidden = newValue.isEmpty
        }
    }
    var detailColor: NSColor {
        get { detailLabel.textColor ?? .secondaryLabelColor }
        set { detailLabel.textColor = newValue }
    }

    init(_ title: String, symbol: String, detail: String = "") {
        iconView = Theme.icon(symbol, size: 14)
        titleLabel = Theme.label(title, size: 12.5, weight: .semibold)
        detailLabel = Theme.label(detail, size: 11, weight: .regular, color: .secondaryLabelColor)
        chevron = Theme.icon("chevron.right", size: 10)
        super.init(frame: .zero)
        isBordered = false
        self.title = ""
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.cornerCurve = .continuous
        iconView.widthAnchor.constraint(equalToConstant: 18).isActive = true
        detailLabel.isHidden = detail.isEmpty
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chevron.contentTintColor = .tertiaryLabelColor

        let textStack = NSStackView(views: [titleLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1

        let row = Theme.row([iconView, textStack, Theme.spacer(), chevron], spacing: 6)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 46),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityLabel(title)
        updateBackground(highlighted: false)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackground(highlighted: false)
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        updateBackground(highlighted: flag)
    }

    func refreshThemeStyle() {
        updateBackground(highlighted: false)
    }

    private func updateBackground(highlighted: Bool) {
        let theme = PanelSection.activeCenterTheme
        let isDark = theme.wantsDarkAppearance || Theme.isDark(self)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if theme.id == CenterThemeSpec.defaultGlassId {
                let base = NSColor.controlBackgroundColor.withAlphaComponent(isDark ? 0.42 : 0.62)
                layer?.backgroundColor = highlighted
                    ? NSColor.labelColor.withAlphaComponent(0.10).cgColor
                    : base.cgColor
                layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.16).cgColor
                layer?.borderWidth = 0.5
                layer?.cornerRadius = 11
                titleLabel.textColor = .labelColor
                iconView.contentTintColor = .labelColor
                chevron.contentTintColor = .tertiaryLabelColor
            } else {
                let pal = theme.palette(isDark: isDark)
                layer?.backgroundColor = highlighted
                    ? pal.accentColor.nsColor.withAlphaComponent(0.16).cgColor
                    : pal.cardFill.nsColor.cgColor
                layer?.borderColor = pal.cardBorder.nsColor.cgColor
                layer?.borderWidth = theme.clampedBorderWidth
                layer?.cornerRadius = min(12, theme.clampedCornerRadius)
                titleLabel.textColor = pal.primaryText.nsColor
                iconView.contentTintColor = pal.primaryText.nsColor
                chevron.contentTintColor = pal.secondaryText.nsColor
            }
        }
    }
}

/// Shared keyboard auto-show bridge (`org.elden.EldenKeyboard` preference + DistributedNotification).
private enum KeyboardAutoShowBridge {
    private static let domain = "org.elden.EldenKeyboard" as CFString
    private static let key = "AutoShowOnFocus" as CFString
    private static let setNotification = NSNotification.Name("org.elden.EldenKeyboard.setAutoShow")

    static func isEnabled() -> Bool {
        CFPreferencesAppSynchronize(domain)
        guard let raw = CFPreferencesCopyAppValue(key, domain) else { return true }
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.boolValue }
        return true
    }

    static func setEnabled(_ enabled: Bool) {
        CFPreferencesSetAppValue(key, enabled as CFBoolean, domain)
        CFPreferencesAppSynchronize(domain)
        DistributedNotificationCenter.default().postNotificationName(
            setNotification,
            object: nil,
            userInfo: ["enabled": enabled],
            deliverImmediately: true
        )
    }
}

/// Centralized permission & background-service guidance with one-click System Settings deep links.
@MainActor
private enum PermissionGuide {
    static func openAccessibility(promptSystemDialog: Bool = false) {
        if promptSystemDialog {
            let key = "AXTrustedCheckOptionPrompt" as CFString
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func openLoginItems() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
        }
    }

    static var hostAppName: String {
        (Bundle.main.infoDictionary?["CFBundleName"] as? String) ?? "EldenCenter"
    }

    static func showAccessibilityGuide(feature: String, appName: String) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "「\(feature)」需要开启系统与App保护覆盖权限"
        alert.informativeText = """
        请前往“系统设置 → 隐私与安全性 → 系统与App保护覆盖”，打开「\(appName)」右侧的开关。

        如果列表里已经勾选但仍无反应，请先取消勾选再重新开启。
        """
        alert.addButton(withTitle: "前往开启权限")
        alert.addButton(withTitle: "稍后")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn {
            openAccessibility(promptSystemDialog: appName == hostAppName || appName == "EldenStatus" || appName == "EldenCenter")
        }
    }

    static func showSleepServiceGuide(detail: String? = nil) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "后台电源服务未运行"
        let extra = detail.map { "\n\n详细信息：\($0)" } ?? ""
        alert.informativeText = """
        「息屏保活」「熄屏 / 定时休眠」和电源键策略依赖 Elden 后台电源服务（elden-refreshd）。

        请前往“系统设置 → 通用 → 登录项与扩展”，确认已允许 Elden 后台项目运行；如刚更新系统，可重新运行工具包安装脚本。\(extra)
        """
        alert.addButton(withTitle: "打开登录项设置")
        alert.addButton(withTitle: "我知道了")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn {
            openLoginItems()
        }
    }

    static func showSleepSaveError(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "无法保存休眠与保活设置"
        alert.informativeText = """
        写入共享配置文件 /Users/Shared/elden-sleep.json 失败：\(error.localizedDescription)

        通常是该文件权限被系统锁定或后台电源服务未就绪。你可以点下方按钮检查“登录项与扩展”是否已允许 Elden 后台运行，或在终端执行：
        sudo chmod 666 /Users/Shared/elden-sleep.json
        """
        alert.addButton(withTitle: "复制修复命令")
        alert.addButton(withTitle: "打开登录项设置")
        alert.addButton(withTitle: "关闭")
        NSApp.activate()
        let resp = alert.runModal()
        if resp == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("sudo chmod 666 /Users/Shared/elden-sleep.json", forType: .string)
        } else if resp == .alertSecondButtonReturn {
            openLoginItems()
        }
    }
}

/// Manages bare Mach-O worker processes under `Contents/Helpers/` spawned via `Process()`
/// (never LaunchServices) so workers inherit EldenStatus's single TCC Accessibility/PostEvent grant
/// while keeping full OS process isolation (kernel releases HID Seize & display leases on worker exit).
@MainActor
private final class HelperSupervisor: NSObject {
    static let shared = HelperSupervisor()

    private var padProc: Process?
    private var padOnExit: (() -> Void)?
    private var thirdPartyPadActive = false
    private var padDesired = false
    private var padSuspended = false
    private var padCrashTimes: [TimeInterval] = []
    private var padRespawnWork: DispatchWorkItem?
    private static let padMaxRespawnsInWindow = 3
    private static let padRespawnWindowSec: TimeInterval = 60.0
    private static let padRespawnDelaySec: TimeInterval = 0.6
    private var kbdProc: Process?
    private var centerUIProc: Process?
    private var unlockUIProc: Process?
    private var kbdCrashTimes: [TimeInterval] = []
    private var kbdSuppressedByUser = false
    private(set) var kbdFaulted = false

    private var helpersDir: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)
    }
    private var resourcesDir: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
    }

    var padWorkerURL: URL? {
        let u = helpersDir.appendingPathComponent("elden-pad-worker")
        return FileManager.default.isExecutableFile(atPath: u.path) ? u : nil
    }
    var kbdWorkerURL: URL? {
        let u = helpersDir.appendingPathComponent("elden-kbd-worker")
        return FileManager.default.isExecutableFile(atPath: u.path) ? u : nil
    }
    var centerUIURL: URL? {
        let u = helpersDir.appendingPathComponent("EldenCenter")
        return FileManager.default.isExecutableFile(atPath: u.path) ? u : nil
    }
    var unlockUIURL: URL? {
        let u = helpersDir.appendingPathComponent("EldenUnlock")
        return FileManager.default.isExecutableFile(atPath: u.path) ? u : nil
    }

    func openCenterUI(section: String? = nil) {
        if let worker = centerUIURL {
            if let existing = centerUIProc, existing.isRunning {
                DistributedNotificationCenter.default().postNotificationName(
                    NSNotification.Name("org.elden.EldenCenter.activateUI"),
                    object: section,
                    userInfo: nil,
                    deliverImmediately: true
                )
                NSRunningApplication(processIdentifier: existing.processIdentifier)?
                    .activate(options: [.activateAllWindows])
                return
            }
            let proc = Process()
            proc.executableURL = worker
            var args = ["--hosted-by-center", "--bundle-path", Bundle.main.bundlePath]
            if let section, !section.isEmpty {
                args.append(contentsOf: ["--section", section])
            }
            proc.arguments = args
            proc.terminationHandler = { [weak self] terminated in
                Task { @MainActor in
                    guard let self, self.centerUIProc === terminated else { return }
                    self.centerUIProc = nil
                }
            }
            do {
                try proc.run()
                centerUIProc = proc
            } catch {
                NSLog("[HelperSupervisor] failed to spawn elden-center-ui: %@", error.localizedDescription)
            }
            return
        }
        // Fallback when running as legacy standalone EldenStatus.app
        let url = URL(fileURLWithPath: "/Applications/EldenToolbox.app")
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    func openUnlockUI() {
        if let worker = unlockUIURL {
            if let existing = unlockUIProc, existing.isRunning {
                DistributedNotificationCenter.default().postNotificationName(
                    NSNotification.Name("org.elden.EldenCenter.activateUnlockUI"),
                    object: nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
                NSRunningApplication(processIdentifier: existing.processIdentifier)?
                    .activate(options: [.activateAllWindows])
                return
            }
            let proc = Process()
            proc.executableURL = worker
            proc.arguments = ["--hosted-by-center", "--bundle-path", Bundle.main.bundlePath]
            proc.terminationHandler = { [weak self] terminated in
                Task { @MainActor in
                    guard let self, self.unlockUIProc === terminated else { return }
                    self.unlockUIProc = nil
                }
            }
            do {
                try proc.run()
                unlockUIProc = proc
            } catch {
                NSLog("[HelperSupervisor] failed to spawn elden-unlock-ui: %@", error.localizedDescription)
            }
            return
        }
        let url = URL(fileURLWithPath: "/Applications/EldenUnlock.app")
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func handleOpenCenterUINotification(_ note: Notification) {
        openCenterUI(section: note.object as? String)
    }

    @objc func handleOpenUnlockUINotification(_ note: Notification) {
        openUnlockUI()
    }

    var isPadRunning: Bool {
        if thirdPartyPadActive { return true }
        if let p = padProc, p.isRunning { return true }
        return !NSRunningApplication.runningApplications(withBundleIdentifier: "org.elden.EldenPad").isEmpty
    }

    var isStandaloneKeyboardRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "org.elden.EldenKeyboard").isEmpty
    }

    var isKeyboardRunning: Bool {
        if let p = kbdProc, p.isRunning { return true }
        return isStandaloneKeyboardRunning
    }

    static func isPadSessionEligible() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session[kCGSessionOnConsoleKey as String] as? Bool == true
            && session[kCGSessionLoginDoneKey as String] as? Bool == true
            && session["CGSSessionScreenIsLocked"] as? Bool != true
    }

    private func terminatePadProcessOnly() {
        padRespawnWork?.cancel()
        padRespawnWork = nil
        padOnExit = nil
        if let p = padProc {
            padProc = nil
            if p.isRunning { p.terminate() }
        }
        for legacy in NSRunningApplication.runningApplications(withBundleIdentifier: "org.elden.EldenPad") {
            legacy.terminate()
        }
    }

    @discardableResult
    func startPad(arguments: [String] = [], auto: Bool = false, onExit: (() -> Void)? = nil) -> Bool {
        let isBuiltinInteractivePad = arguments.isEmpty
        if !isBuiltinInteractivePad {
            // Desktop display modes (--external-pad / --external-only) own their own reconcile/retry loop.
            stopPad()
        } else {
            padRespawnWork?.cancel()
            padRespawnWork = nil
            if !auto {
                padCrashTimes.removeAll()
            }
            if thirdPartyPadActive {
                thirdPartyPadActive = false
                _ = PluginSupervisor.shared.dispatchSlotEvent(slot: .slotTrackpad, event: "slot.trackpad.hide")
            }
            terminatePadProcessOnly()
        }
        if isBuiltinInteractivePad && !SlotManager.shared.isSafeModeActive {
            let activePadId = PluginSupervisor.shared.activeSlotProviderId(for: .slotTrackpad)
            if activePadId != EldenPluginSlot.slotTrackpad.defaultBuiltinId,
               PluginSupervisor.shared.dispatchSlotEvent(slot: .slotTrackpad, event: "slot.trackpad.show") {
                padDesired = false
                padSuspended = false
                thirdPartyPadActive = true
                return true
            }
        }
        if let worker = padWorkerURL {
            if isBuiltinInteractivePad {
                padDesired = true
                padSuspended = false
            }
            let proc = Process()
            proc.executableURL = worker
            proc.arguments = arguments
            proc.terminationHandler = { [weak self] terminated in
                Task { @MainActor in
                    guard let self, self.padProc === terminated else { return }
                    self.padProc = nil
                    let cb = self.padOnExit
                    self.padOnExit = nil
                    cb?()
                    guard isBuiltinInteractivePad, self.padDesired, !self.padSuspended else { return }
                    self.handleUnexpectedPadExit(status: terminated.terminationStatus)
                }
            }
            do {
                try proc.run()
                padProc = proc
                padOnExit = onExit
                return true
            } catch {
                if isBuiltinInteractivePad && !auto {
                    padDesired = false
                }
                NSLog("[HelperSupervisor] failed to spawn elden-pad-worker: %@", error.localizedDescription)
                return false
            }
        }
        // Fallback for legacy bundle layout with nested PlugIns/EldenPad.app
        if let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent("EldenPad.app"),
           FileManager.default.fileExists(atPath: url.path) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            cfg.arguments = arguments
            NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, err in
                if let err { NSLog("[HelperSupervisor] legacy EldenPad launch failed: %@", err.localizedDescription) }
            }
            return true
        }
        return false
    }

    private func handleUnexpectedPadExit(status: Int32) {
        guard padDesired, !padSuspended, !DesktopController.shared.ownsPointer else { return }
        // If lock/sleep happened right before host lifecycle callbacks arrived, defer to resumePadIfNeeded()
        // instead of counting an expected stop toward the crash breaker.
        guard Self.isPadSessionEligible(), CGDisplayIsAsleep(CGMainDisplayID()) == 0 else {
            NSLog("[HelperSupervisor] elden-pad-worker exited (%d) while session inactive/asleep; deferring resume", status)
            return
        }
        guard CGPreflightPostEventAccess() else {
            padDesired = false
            NSLog("[HelperSupervisor] elden-pad-worker exited (%d) without post-event access; returning to direct touch", status)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        padCrashTimes = padCrashTimes.filter { now - $0 < Self.padRespawnWindowSec }
        padCrashTimes.append(now)
        if padCrashTimes.count <= Self.padMaxRespawnsInWindow {
            NSLog("[HelperSupervisor] elden-pad-worker exited unexpectedly (%d); respawning (%d/%d)",
                  status, padCrashTimes.count, Self.padMaxRespawnsInWindow)
            padRespawnWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.padRespawnWork = nil
                    guard self.padDesired, !self.padSuspended, !self.isPadRunning,
                          !DesktopController.shared.ownsPointer,
                          Self.isPadSessionEligible(),
                          CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return }
                    guard CGPreflightPostEventAccess() else {
                        self.padDesired = false
                        return
                    }
                    _ = self.startPad(auto: true)
                }
            }
            padRespawnWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.padRespawnDelaySec, execute: work)
        } else {
            padDesired = false
            NSLog("[HelperSupervisor] elden-pad-worker faulted (>%d exits in %.0fs); circuit breaker tripped",
                  Self.padMaxRespawnsInWindow, Self.padRespawnWindowSec)
        }
    }

    func suspendPad() {
        padSuspended = true
        padRespawnWork?.cancel()
        padRespawnWork = nil
        if padDesired && padOnExit == nil {
            terminatePadProcessOnly()
        }
    }

    func resumePadIfNeeded() {
        padSuspended = false
        guard padDesired, !isPadRunning, !DesktopController.shared.ownsPointer else { return }
        guard Self.isPadSessionEligible(), CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return }
        guard CGPreflightPostEventAccess() else {
            padDesired = false
            return
        }
        padRespawnWork?.cancel()
        padRespawnWork = nil
        _ = startPad(auto: true)
    }

    func stopPad() {
        padDesired = false
        padSuspended = false
        padCrashTimes.removeAll()
        if thirdPartyPadActive {
            thirdPartyPadActive = false
            _ = PluginSupervisor.shared.dispatchSlotEvent(slot: .slotTrackpad, event: "slot.trackpad.hide")
        }
        terminatePadProcessOnly()
    }

    func startManagedKeyboardIfEligible(show: Bool = false, bypassSlotOverride: Bool = false) {
        if !bypassSlotOverride && !SlotManager.shared.secureFieldFallbackActive {
            let activeId = PluginSupervisor.shared.activeSlotProviderId(for: .slotKeyboard)
            if activeId != EldenPluginSlot.slotKeyboard.defaultBuiltinId {
                if show && PluginSupervisor.shared.dispatchSlotEvent(slot: .slotKeyboard, event: "slot.keyboard.show") {
                    return
                }
                if !show {
                    return
                }
            }
        }
        guard let worker = kbdWorkerURL else { return }
        if isStandaloneKeyboardRunning { return }
        if let p = kbdProc, p.isRunning {
            if show {
                DistributedNotificationCenter.default().postNotificationName(
                    NSNotification.Name("org.elden.EldenKeyboard.toggle"), object: nil)
            }
            return
        }
        kbdSuppressedByUser = false
        kbdFaulted = false
        spawnKeyboardWorker(worker: worker, show: show)
    }

    func toggleKeyboard() {
        if !SlotManager.shared.secureFieldFallbackActive {
            let activeId = PluginSupervisor.shared.activeSlotProviderId(for: .slotKeyboard)
            if activeId != EldenPluginSlot.slotKeyboard.defaultBuiltinId {
                if PluginSupervisor.shared.dispatchSlotEvent(slot: .slotKeyboard, event: "slot.keyboard.toggle") {
                    return
                }
                // Fall back to official builtin keyboard if third-party slot plugin is not ready.
            }
        }
        if let worker = kbdWorkerURL {
            if isKeyboardRunning {
                DistributedNotificationCenter.default().postNotificationName(
                    NSNotification.Name("org.elden.EldenKeyboard.toggle"), object: nil)
            } else {
                kbdSuppressedByUser = false
                kbdFaulted = false
                spawnKeyboardWorker(worker: worker, show: true)
            }
            return
        }
        // Fallback for standalone /Applications/EldenKeyboard.app
        if isStandaloneKeyboardRunning {
            DistributedNotificationCenter.default().postNotificationName(
                NSNotification.Name("org.elden.EldenKeyboard.toggle"), object: nil)
        } else {
            let url = URL(fileURLWithPath: "/Applications/EldenKeyboard.app")
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.arguments = ["--show"]
            NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        }
    }

    @objc func handleKeyboardRestartRequest(_ note: Notification) {
        guard let worker = kbdWorkerURL else { return }
        kbdSuppressedByUser = false
        kbdFaulted = false
        if let p = kbdProc, p.isRunning {
            p.terminate()
        }
        kbdProc = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, !self.isStandaloneKeyboardRunning else { return }
            self.spawnKeyboardWorker(worker: worker, show: false)
        }
    }

    private func spawnKeyboardWorker(worker: URL, show: Bool) {
        let proc = Process()
        proc.executableURL = worker
        var args = ["--managed-by-host", "--resource-dir", resourcesDir.path]
        args.append(show ? "--show" : "--background")
        proc.arguments = args
        proc.terminationHandler = { [weak self] terminated in
            Task { @MainActor in
                guard let self, self.kbdProc === terminated else { return }
                self.kbdProc = nil
                guard !self.kbdSuppressedByUser, terminated.terminationStatus != 0 else { return }
                let now = ProcessInfo.processInfo.systemUptime
                self.kbdCrashTimes = self.kbdCrashTimes.filter { now - $0 < 60.0 }
                self.kbdCrashTimes.append(now)
                if self.kbdCrashTimes.count <= 3 {
                    NSLog("[HelperSupervisor] elden-kbd-worker exited (%d); respawning (%d/3)",
                          terminated.terminationStatus, self.kbdCrashTimes.count)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        self?.startManagedKeyboardIfEligible(show: false)
                    }
                } else {
                    self.kbdFaulted = true
                    NSLog("[HelperSupervisor] elden-kbd-worker faulted (>=3 crashes in 60s); circuit breaker tripped")
                }
            }
        }
        do {
            try proc.run()
            kbdProc = proc
        } catch {
            NSLog("[HelperSupervisor] failed to spawn elden-kbd-worker: %@", error.localizedDescription)
        }
    }

    func stopAll() {
        kbdSuppressedByUser = true
        stopPad()
        if let p = kbdProc {
            kbdProc = nil
            if p.isRunning { p.terminate() }
        }
    }
}

// MARK: - Status popover

@MainActor
final class StatusPopoverController: NSViewController {
    private enum PanelPage: Equatable {
        case home
        case refreshDetails
        case advanced
        case displaySleep
        case bootSwitch
        case appearance
        case plugins
        case pluginDetail(String)
    }

    var dismiss: (() -> Void)?
    var openPreferences: (() -> Void)?
    var onRequestShowBootSwitch: (() -> Void)?
    fileprivate var preferencesProvider: (() -> StatusPreferences?)?

    func openBootSwitchPageFromBroker() {
        showPage(.bootSwitch)
    }

    private final class PanelStack: NSStackView {
        override var isFlipped: Bool { true }
    }
    private let stack = PanelStack()
    private let scroll = NSScrollView()
    private var stackWidthConstraint: NSLayoutConstraint?
    private weak var anchorButton: NSStatusBarButton?
    private var currentPage: PanelPage = .home
    private var lastSnapshot = EldenSnapshot()
    private var popoverLayout = EldenPopoverLayout.load()
    private var shortcutButtons: [ShortcutButton] = []
    private var segmentedControls: [NSSegmentedControl] = []
    private lazy var shortcutsSection = makeShortcuts()
    private lazy var refreshBlock = makeRefreshBlock()
    private lazy var controlsCard = makeControlsCard()
    private lazy var headerRow = makeHeader()

    // Page containers (only active page is visible inside `stack`)
    private lazy var homePage = makeHomePage()
    private lazy var refreshDetailsPage = makeRefreshDetailsPage()
    private lazy var advancedPage = makeAdvancedPage()
    private lazy var displaySleepPage = makeDisplaySleepPage()
    private lazy var bootSwitchPage = makeBootSwitchPage()
    private lazy var appearancePage = makeAppearancePage()
    private lazy var pluginsPage = makePluginsPage()
    private lazy var pluginDetailPage = makePluginDetailPage()

    // Home — Plugin Fault Banner & Declarative Plugin Cards / Dedicated Panels
    private let pluginFaultStack = NSStackView()
    private let homePluginCardsStack = NSStackView()
    private lazy var pagePluginPanelsHeader = makeSectionSubheader("插件专属面板", trailing: Theme.label("二级页 / 独立窗口", size: 11, color: .tertiaryLabelColor))
    private let pagePluginPanelsStack = NSStackView()
    private let pagePluginCardsStack = NSStackView()
    private let pluginDetailHeaderLabel = Theme.label("插件面板", size: 13.5, weight: .semibold)
    private let pluginDetailContentStack = NSStackView()
    private var pluginActionBindings: [ObjectIdentifier: (pluginId: String, actionId: String)] = [:]
    private var renderedFaultsCache: [PluginSupervisor.FaultedPluginBanner] = []
    private var renderedHomeCardsCache: [PluginSupervisor.RenderedPluginCard] = []
    private var renderedPageCardsCache: [PluginSupervisor.RenderedPluginCard] = []
    private var renderedPanelsCache: [PluginSupervisor.RenderedPluginPanel] = []
    private var renderedPendingCountCache: Int = -1

    // Home — Permission / Service Alert Banner (only shown when action is needed)
    private let bannerTitle = Theme.label("", size: 12.5, weight: .semibold, color: .systemOrange)
    private let bannerDetail = Theme.label("", size: 11.5, color: .secondaryLabelColor)
    private let bannerActionBtn = NSButton(title: "去开启", target: nil, action: nil)
    private var bannerActionKind: Int = 0 // 0=none, 1=sleepService, 2=accessibility
    private lazy var permissionBanner = makePermissionBanner()

    // Home — Overview
    private let uptime = Theme.label("", size: 11.5, color: .secondaryLabelColor)
    private let percent = Theme.number(26, weight: .semibold)
    private let powerState = Theme.label("", size: 12.5, weight: .semibold)
    private let power = Theme.number(18)
    private let batteryLevel = BatteryLevel()
    private let source = Theme.label("", size: 12, color: .secondaryLabelColor)
    private let batteryTemp = Theme.label("", size: 12, color: .secondaryLabelColor)
    private let health = Theme.label("", size: 12, color: .secondaryLabelColor)
    private let cpu = Reading("芯片", symbol: "cpu")
    private let body = Reading("机身", symbol: "thermometer.medium")
    private let brightness = Reading("亮度", symbol: "sun.max")
    private lazy var overview = makeOverview()

    // Home — Refresh & Power Profile
    private let refreshRate = Theme.number(15, weight: .semibold)
    private let refreshDetailBtn = NSButton(title: "策略 ›", target: nil, action: nil)
    private let refreshSelector = RefreshSelector()
    private let dailySeg = NSSegmentedControl(labels: ["90 Hz", "120 Hz"], trackingMode: .selectOne, target: nil, action: nil)
    private let idleDrop = NSSwitch()
    private let thermalCap = NSSwitch()
    private let batterySmart = NSSwitch()
    private let refreshConfigPath = "/Users/Shared/elden-refresh.json"

    private let npu = NPUControl()
    private let profileCodes = ["eco","balanced","performance"]
    private let profileSeg = NSSegmentedControl(labels:["省电","均衡","性能"],trackingMode:.selectOne,target:nil,action:nil)
    private let profileNote = Theme.label("",size:11.5,color:.secondaryLabelColor)

    // Home — Primary Hardware Controls (Touch, Refresh, Charge, Torch)
    private let pointerSeg = NSSegmentedControl(labels:["直接触控","触控板"],trackingMode:.selectOne,target:nil,action:nil)
    private lazy var pointerRow = controlRow("触控方式",symbol:"cursorarrow",control:pointerSeg,action:#selector(pointerChanged(_:)))
    private let chargeSeg = NSSegmentedControl(labels: ["充满", "80%", "60%", "直供"], trackingMode: .selectOne, target: nil, action: nil)
    private lazy var chargeRow = controlRow("充电保护", symbol: "battery.75percent", control: chargeSeg,
                                            action: #selector(chargeModeChanged(_:)))
    private let fwUnlockLabel = Theme.label("", size: 12, color: .secondaryLabelColor)
    private lazy var fwUnlockRow = makeFwUnlockRow()
    private let torchSeg = NSSegmentedControl(labels: ["关", "低", "中", "高"], trackingMode: .selectOne, target: nil, action: nil)
    private lazy var torchRow = controlRow("手电筒", symbol: "flashlight.on.fill", control: torchSeg,
                                           action: #selector(torchLevelChanged(_:)))

    // Home — Shortcuts (2x3 clear tiles)
    private let rotLockTile = ShortcutButton("方向锁定", symbol: "lock.rotation", toggle: true)
    private let caffeinateTile = ShortcutButton("屏幕常亮", symbol: "sun.max", toggle: true)
    private let keepTile = ShortcutButton("息屏保活", symbol: "bolt.horizontal", toggle: true)
    private let sleepMenuTile = ShortcutButton("熄屏 / 定时", symbol: "moon.zzz")

    // Home — Subpage Navigation Grid (2-column compact tiles)
    private let advancedNavRow = NavigationRow("高级与实验室", symbol: "slider.horizontal.3", detail: "Wi-Fi 自动")
    private let displaySleepNavRow = NavigationRow("显示与休眠", symbol: "display.2", detail: "")
    private let bootSwitchNavRow = NavigationRow("切换系统", symbol: "arrow.triangle.2.circlepath", detail: "")
    private let pluginsNavRow = NavigationRow("扩展插件", symbol: "puzzlepiece.extension", detail: "")
    private let appearanceNavRow = NavigationRow("外观与更新", symbol: "gearshape", detail: "菜单栏 · 更新")
    private let navGridStack = NSStackView()
    private var navGridVisibilityKey: String = ""

    // Subpage: Advanced & Labs
    private let wifiModeCodes = ["auto", "on", "off"]
    private let wifiLowLatencySeg = NSSegmentedControl(labels: ["自动", "始终开启", "省电"], trackingMode: .selectOne, target: nil, action: nil)
    private let wifiLowLatencyNote = Theme.label("", size: 11.5, color: .secondaryLabelColor)
    private var savedWifiLowLatencyMode = "auto"

    private let wifiTsoSwitch = NSSwitch()
    private let wifiTsoNote = Theme.label("", size: 11.5, color: .secondaryLabelColor)
    private let wifiLroSwitch = NSSwitch()
    private let wifiLroNote = Theme.label("", size: 11.5, color: .secondaryLabelColor)
    private let dpuExtVigSwitch = NSSwitch()
    private let dpuExtVigNote = Theme.label("", size: 11.5, color: .secondaryLabelColor)
    private let dpuYuvSwitch = NSSwitch()
    private let dpuYuvNote = Theme.label("", size: 11.5, color: .secondaryLabelColor)
    private let hdmi120Key = "elden-dp-1080p120"
    private let hdmi120Switch = NSSwitch()
    private let hdmi120Note = Theme.label("仅本次连接有效，遇外屏黑屏重插扩展坞恢复。", size: 11.5, color: .secondaryLabelColor)
    private lazy var hdmi120Block = makeSwitchBlock("补充 HDMI 1080p 120 Hz", symbol: "display", toggle: hdmi120Switch, note: hdmi120Note, action: #selector(hdmi120Changed(_:)))

    private let usbMuxSeg = NSSegmentedControl(labels: ["自动", "仅长边", "仅短边"], trackingMode: .selectOne, target: nil, action: nil)
    private let usbMuxNote = Theme.label("", size: 11.5, color: .secondaryLabelColor)
    private lazy var usbMuxBlock = makeUsbMuxBlock()
    private let kbAutoShowSwitch = NSSwitch()

    // Subpage: Display & Sleep (embedded)
    private let sleepStatusLabel = Theme.label("", size: 11.5, color: .secondaryLabelColor)
    private let keepAliveSeg = NSSegmentedControl(labels: ["标准深睡", "仅插电保活", "始终保活"], trackingMode: .selectOne, target: nil, action: nil)
    private let keepAliveNote = Theme.label("", size: 11.5, color: .secondaryLabelColor)
    private let policyDisclosureSummary = Theme.label("", size: 11.5, color: .secondaryLabelColor)
    private let policyDisclosureChevron = NSImageView()
    private var policyDetailStack = NSStackView()
    private var policyDetailExpanded = false
    private let policyOverrideNote = Theme.label("", size: 11, color: .secondaryLabelColor)
    private let desktopModeSeg = NSSegmentedControl(labels: ["双屏", "仅外屏", "黑屏触控板"], trackingMode: .selectOne, target: nil, action: nil)
    private let desktopModeNote = Theme.label("", size: 11.5, color: .secondaryLabelColor)
    private var sleepPopups = [(button: NSPopUpButton, path: WritableKeyPath<SleepSettings, SleepProfile>, row: Int)]()
    private var sleepSwitches = [(button: NSSwitch, path: WritableKeyPath<SleepSettings, Bool>)]()
    private var sleepOptSwitches = [(button: NSSwitch, path: WritableKeyPath<SleepSettings, Bool?>, live: (SleepReport?) -> Bool?)]()

    // Subpage: Boot Switch
    private let bootSwitchAndroidTile = ShortcutButton("Android", symbol: "candybarphone", toggle: true)
    private let bootSwitchLinuxTile = ShortcutButton("Linux", symbol: "terminal", toggle: true)
    private let bootSwitchMenuTile = ShortcutButton("启动菜单", symbol: "square.grid.2x2", toggle: true)
    private let bootSwitchNote = Theme.label("", size: 12, color: .secondaryLabelColor)
    private let bootSwitchCancelBtn = NSButton(title: "取消切换", target: nil, action: nil)
    private var bootSwitchState = BootSwitchState.unavailable

    // Subpage: Appearance & Updates
    private let barPreviewLabel = Theme.label("")
    private var barFieldLabels = [NSTextField]()
    private var barFieldValues = [NSTextField]()
    private var barFieldToggles = [NSSwitch]()
    private let quickWakeSwitch = NSSwitch()
    private let quickWakeNote = Theme.label("", size: 11, color: .secondaryLabelColor)
    private let axStatusLabel = Theme.label("", size: 11.5, color: .secondaryLabelColor)
    private let axGrantBtn = NSButton(title: "去授权", target: nil, action: nil)
    private let daemonStatusLabel = Theme.label("", size: 11.5, color: .secondaryLabelColor)
    private let daemonGrantBtn = NSButton(title: "登录项设置", target: nil, action: nil)
    private let updateSourcePopup = NSPopUpButton()
    private let checkUpdateBtn = NSButton(title: "检查系统更新…", target: nil, action: nil)
    private let layoutDensitySeg = NSSegmentedControl(labels: ["自动", "紧凑", "舒展"], trackingMode: .selectOne, target: nil, action: nil)
    private let navColumnsSeg = NSSegmentedControl(labels: ["双列磁贴", "单列列表"], trackingMode: .selectOne, target: nil, action: nil)
    private let safeModeEscapeBtn = NSButton(title: "", target: nil, action: nil)
    private let centerThemePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let overlayThemePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let safeModeSwitch = NSSwitch()
    private let widgetRowsStack = NSStackView()
    private var widgetToggles: [String: NSSwitch] = [:]
    private var orderedWidgetIds: [String] = EldenSlotSelectionStore.defaultWidgets

    private let backdropTintView = NSView()
    private var lastAppliedCenterThemeId: String = ""
    var onAppearanceChange: ((NSAppearance?) -> Void)?
    private var caffeinateProc: Process?
    private var pendingPadStartWork: DispatchWorkItem?

    @objc private func pointerChanged(_ sender:NSSegmentedControl) {
        guard !DesktopController.shared.ownsPointer else { return }
        pendingPadStartWork?.cancel()
        pendingPadStartWork = nil
        if sender.selectedSegment == 0 {
            HelperSupervisor.shared.stopPad()
        } else if !HelperSupervisor.shared.isPadRunning {
            dismiss?()
            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    self?.pendingPadStartWork = nil
                    guard !DesktopController.shared.ownsPointer else { return }
                    guard HelperSupervisor.isPadSessionEligible(),
                          CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return }
                    _ = HelperSupervisor.shared.startPad()
                }
            }
            pendingPadStartWork = work
            DispatchQueue.main.asyncAfter(deadline:.now()+0.25, execute: work)
        }
    }

    override func loadView() {
        let root = NSVisualEffectView()
        root.material = .popover
        root.blendingMode = .behindWindow
        root.state = .active
        backdropTintView.wantsLayer = true
        backdropTintView.autoresizingMask = [.width, .height]
        backdropTintView.frame = root.bounds
        backdropTintView.isHidden = true
        root.addSubview(backdropTintView)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 10, right: 12)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .none
        scroll.autoresizingMask = [.width, .height]
        root.addSubview(scroll)
        let wc = stack.widthAnchor.constraint(equalToConstant: popoverLayout.resolvedWidth)
        wc.isActive = true
        stackWidthConstraint = wc
        scroll.documentView = stack
        for page in [homePage, refreshDetailsPage, advancedPage, displaySleepPage, bootSwitchPage, appearancePage, pluginsPage, pluginDetailPage] {
            stack.addArrangedSubview(page)
            page.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        }
        view = root
        applyPopoverLayout(EldenPopoverLayout.load(), forceRebuild: true)
        refreshPluginUI()
        showPage(.home, animated: false)
    }

    func reloadPopoverLayout() {
        applyPopoverLayout(EldenPopoverLayout.load(), forceRebuild: true)
        refreshV2ThemeAndWidgetControls()
        refreshPluginUI()
        resizePanel()
    }

    private func invalidateAllDisplays(in root: NSView) {
        root.needsDisplay = true
        for sub in root.subviews {
            invalidateAllDisplays(in: sub)
        }
    }

    private func applyPopoverLayout(_ layout: EldenPopoverLayout, forceRebuild: Bool = false) {
        let activeCenter = CenterOverlayPackRegistry.activeCenterTheme().spec
        let themeChanged = (activeCenter.id != lastAppliedCenterThemeId)
        let changed = forceRebuild || themeChanged || (layout != popoverLayout)
        lastAppliedCenterThemeId = activeCenter.id
        popoverLayout = layout
        PanelSection.activeCenterTheme = activeCenter
        PanelSection.activeCornerRadius = layout.resolvedCornerRadius
        PanelSection.activeCustomOpacity = layout.cardOpacity
        let forcedAppearance: NSAppearance? = activeCenter.wantsDarkAppearance ? NSAppearance(named: .darkAqua) : nil
        view.appearance = forcedAppearance
        view.window?.appearance = forcedAppearance
        onAppearanceChange?(forcedAppearance)
        if let rootVFX = view as? NSVisualEffectView {
            rootVFX.wantsLayer = true
            rootVFX.layer?.backgroundColor = nil
            switch activeCenter.material {
            case "solid":
                rootVFX.material = .windowBackground
                let isDark = Theme.isDark(rootVFX)
                backdropTintView.isHidden = false
                backdropTintView.layer?.backgroundColor = (
                    activeCenter.palette(isDark: isDark).panelTint ?? (isDark ? .gray(0.06, 0.96) : .gray(0.95, 0.96))
                ).nsColor.cgColor
            case "frosted":
                rootVFX.material = .hudWindow
                let isDark = activeCenter.wantsDarkAppearance || Theme.isDark(rootVFX)
                backdropTintView.isHidden = false
                backdropTintView.layer?.backgroundColor = (
                    activeCenter.palette(isDark: isDark).panelTint ?? CenterColorRGBA(r: 0.08, g: 0.09, b: 0.11, a: 0.44)
                ).nsColor.cgColor
            default:
                rootVFX.material = .popover
                backdropTintView.isHidden = true
                backdropTintView.layer?.backgroundColor = nil
            }
        }
        let enabledWidgets = Set(CenterOverlayPackRegistry.resolvedEnabledWidgets())
        let safeOn = SlotManager.shared.isSafeModeActive
        safeModeEscapeBtn.contentTintColor = safeOn ? .systemOrange : .secondaryLabelColor
        safeModeEscapeBtn.toolTip = safeOn
            ? "安全模式已开启（点击退出或重置默认）"
            : "安全模式 / 一键重置全部样式与插槽为默认"

        stackWidthConstraint?.constant = layout.resolvedWidth

        let screenH = (anchorButton?.window?.screen ?? view.window?.screen ?? NSScreen.main)?.visibleFrame.height
        let compact = layout.isCompact(screenVisibleHeight: screenH)
        stack.edgeInsets = compact
            ? NSEdgeInsets(top: 8, left: 12, bottom: 10, right: 12)
            : NSEdgeInsets(top: 10, left: 14, bottom: 14, right: 14)
        homePage.spacing = compact ? 6 : 8
        for btn in shortcutButtons {
            btn.applyCompact(compact)
            btn.refreshThemeStyle()
        }
        let isDarkCenter = activeCenter.wantsDarkAppearance || Theme.isDark(view)
        let centerPal = activeCenter.palette(isDark: isDarkCenter)
        for seg in segmentedControls + [refreshSelector] {
            if activeCenter.id == CenterThemeSpec.defaultGlassId {
                seg.selectedSegmentBezelColor = nil
            } else {
                seg.selectedSegmentBezelColor = centerPal.accentColor.nsColor
            }
        }
        for nav in [advancedNavRow, displaySleepNavRow, bootSwitchNavRow, pluginsNavRow, appearanceNavRow] {
            nav.refreshThemeStyle()
        }
        for seg in segmentedControls { seg.controlSize = compact ? .regular : .large }
        refreshSelector.controlSize = compact ? .regular : .large
        percent.font = .monospacedDigitSystemFont(ofSize: compact ? 26 : 30, weight: .semibold)
        power.font = .monospacedDigitSystemFont(ofSize: compact ? 18 : 20, weight: .semibold)

        let hidden = layout.resolvedHiddenControls
        overview.isHidden = !enabledWidgets.contains("org.elden.builtin.widget.overview")
        pointerRow.isHidden = hidden.contains("pointer") || !enabledWidgets.contains("org.elden.builtin.widget.input_launchers")
        refreshBlock.isHidden = hidden.contains("refresh") || !enabledWidgets.contains("org.elden.builtin.widget.refresh")
        chargeRow.isHidden = hidden.contains("charge") || !lastSnapshot.chargeCtrlEnabled || !enabledWidgets.contains("org.elden.builtin.widget.performance")
        torchRow.isHidden = hidden.contains("torch") || !lastSnapshot.torchAvailable || !enabledWidgets.contains("org.elden.builtin.widget.brightness_torch")
        shortcutsSection.isHidden = !enabledWidgets.contains("org.elden.builtin.widget.input_launchers") && !enabledWidgets.contains("org.elden.builtin.widget.sleep_save")
        controlsCard.isHidden = pointerRow.isHidden && refreshBlock.isHidden && chargeRow.isHidden && fwUnlockRow.isHidden && torchRow.isHidden
        bootSwitchNavRow.isHidden = !enabledWidgets.contains("org.elden.builtin.widget.power_boot")

        if changed {
            rebuildHomeSectionOrder()
            navGridVisibilityKey = ""
            rebuildNavGrid()
            invalidateAllDisplays(in: view)
            view.window?.invalidateShadow()
        }
    }

    private func rebuildHomeSectionOrder() {
        for v in homePage.arrangedSubviews {
            homePage.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        var ordered: [NSView] = [headerRow, permissionBanner, pluginFaultStack]
        let map: [String: NSView] = [
            "overview": overview,
            "shortcuts": shortcutsSection,
            "controls": controlsCard,
            "plugins": homePluginCardsStack,
            "nav": navGridStack,
        ]
        for key in popoverLayout.resolvedHomeSections {
            if let v = map[key] { ordered.append(v) }
        }
        for v in ordered {
            homePage.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: homePage.widthAnchor).isActive = true
        }
    }

    func handleEscapeKey() -> Bool {
        guard currentPage != .home else { return false }
        showPage(.home)
        return true
    }

    private func showPage(_ page: PanelPage, animated: Bool = true) {
        currentPage = page
        homePage.isHidden = (page != .home)
        refreshDetailsPage.isHidden = (page != .refreshDetails)
        advancedPage.isHidden = (page != .advanced)
        displaySleepPage.isHidden = (page != .displaySleep)
        bootSwitchPage.isHidden = (page != .bootSwitch)
        appearancePage.isHidden = (page != .appearance)
        pluginsPage.isHidden = (page != .plugins)
        let isPluginDetail: Bool
        if case .pluginDetail(let pid) = page {
            isPluginDetail = true
            renderPluginDetailPage(pluginId: pid)
        } else {
            isPluginDetail = false
        }
        pluginDetailPage.isHidden = !isPluginDetail
        if page == .advanced { npu.update() }
        if page == .displaySleep { refreshEmbeddedSleepPage() }
        if page == .appearance { refreshAppearancePage(with: lastSnapshot) }
        if page == .plugins { refreshPluginUI() }
        stack.scroll(.zero)
        resizePanel()
        if animated {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    @objc private func goBackHome() { showPage(.home) }
    @objc private func openRefreshDetailsPage() { showPage(.refreshDetails) }
    @objc private func openAdvancedPage() { showPage(.advanced) }
    @objc private func openDisplaySleepPage() { showPage(.displaySleep) }
    @objc private func openBootSwitchPage() { showPage(.bootSwitch) }
    @objc private func openAppearancePage() { showPage(.appearance) }
    @objc private func openPluginsPage() { showPage(.plugins) }

    private func makePageStack(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = spacing
        for v in views {
            v.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true
        }
        return s
    }

    private func makeSubpageHeader(_ title: String, trailing: NSView? = nil) -> NSStackView {
        let back = NSButton(title: "返回", target: self, action: #selector(goBackHome))
        back.image = Theme.symbol("chevron.left", size: 12, weight: .semibold)
        back.imagePosition = .imageLeading
        back.isBordered = false
        back.font = .systemFont(ofSize: 13, weight: .medium)
        back.contentTintColor = .controlAccentColor
        back.widthAnchor.constraint(equalToConstant: 56).isActive = true
        back.heightAnchor.constraint(equalToConstant: 28).isActive = true
        let titleLbl = Theme.label(title, size: 15, weight: .semibold)
        var items: [NSView] = [back, Theme.spacer(), titleLbl, Theme.spacer()]
        if let trailing {
            items.append(trailing)
        } else {
            let balance = NSView()
            balance.widthAnchor.constraint(equalToConstant: 56).isActive = true
            items.append(balance)
        }
        let row = Theme.row(items, spacing: 6)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 2, right: 2)
        return row
    }

    private func makeGroupHeading(_ title: String) -> NSTextField {
        Theme.label(title, size: 11.5, weight: .semibold, color: .secondaryLabelColor)
    }

    private func makeSwitchBlock(_ title: String, symbol: String, badge: String? = nil,
                                 toggle: NSSwitch, note: NSTextField, action: Selector) -> NSStackView {
        toggle.target = self
        toggle.action = action
        toggle.setAccessibilityLabel(title)
        let icon = Theme.icon(symbol, size: 13)
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        var headerItems: [NSView] = [icon, Theme.label(title, size: 13, weight: .medium)]
        if let badge {
            let pill = Theme.label(badge, size: 10.5, weight: .medium, color: .secondaryLabelColor)
            headerItems.append(pill)
        }
        headerItems.append(Theme.spacer())
        headerItems.append(toggle)
        let top = Theme.row(headerItems, spacing: 6)
        note.maximumNumberOfLines = 2
        note.lineBreakMode = .byWordWrapping
        let noteWrap = NSStackView(views: [note])
        noteWrap.orientation = .horizontal
        noteWrap.edgeInsets = NSEdgeInsets(top: 0, left: 26, bottom: 0, right: 0)
        let box = NSStackView(views: [top, noteWrap])
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 3
        top.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
        noteWrap.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
        return box
    }

    private func makePermissionBanner() -> PanelSection {
        let icon = Theme.icon("exclamationmark.triangle.fill", size: 15)
        icon.contentTintColor = .systemOrange
        bannerActionBtn.target = self
        bannerActionBtn.action = #selector(handlePermissionBannerAction)
        bannerActionBtn.bezelStyle = .rounded
        bannerActionBtn.controlSize = .small
        bannerActionBtn.font = .systemFont(ofSize: 12, weight: .semibold)
        bannerDetail.maximumNumberOfLines = 2
        bannerDetail.lineBreakMode = .byWordWrapping
        let top = Theme.row([icon, bannerTitle, Theme.spacer(), bannerActionBtn], spacing: 6)
        let card = PanelSection(rows: [top, bannerDetail], spacing: 4)
        card.isHidden = true
        return card
    }

    @objc private func handlePermissionBannerAction() {
        let kind = bannerActionKind
        dismiss?()
        DispatchQueue.main.async {
            if kind == 1 {
                PermissionGuide.showSleepServiceGuide()
            } else if kind == 2 {
                PermissionGuide.showAccessibilityGuide(feature: "状态栏快捷键与全局触控", appName: PermissionGuide.hostAppName)
            }
        }
    }

    private func updatePermissionBanner() {
        let sleepReady = (SleepPreferences.shared.report != nil)
        let axTrusted = AXIsProcessTrusted()
        if !sleepReady {
            bannerActionKind = 1
            bannerTitle.stringValue = "后台电源服务未运行"
            bannerDetail.stringValue = "息屏保活与定时休眠暂不可用，请在“登录项与扩展”中允许 Elden 后台运行。"
            bannerActionBtn.title = "去开启"
            permissionBanner.isHidden = false
        } else if !axTrusted {
            bannerActionKind = 2
            bannerTitle.stringValue = "需要开启“系统与App保护覆盖”权限"
            bannerDetail.stringValue = "开启后状态栏快捷键、触控板与全局交互才能正常工作。"
            bannerActionBtn.title = "去授权"
            permissionBanner.isHidden = false
        } else {
            bannerActionKind = 0
            permissionBanner.isHidden = true
        }
    }

    // MARK: - Home Page

    private func makeRefreshBlock() -> NSStackView {
        let refreshHeader = makeRefreshInlineHeader()
        refreshSelector.target = self
        refreshSelector.action = #selector(changeRefreshMode(_:))
        let block = NSStackView(views: [refreshHeader, refreshSelector])
        block.orientation = .vertical
        block.alignment = .leading
        block.spacing = 5
        refreshHeader.widthAnchor.constraint(equalTo: block.widthAnchor).isActive = true
        refreshSelector.widthAnchor.constraint(equalTo: block.widthAnchor).isActive = true
        return block
    }

    private func makeControlsCard() -> PanelSection {
        chargeSeg.setToolTip("不限制充电上限，充满至 100%", forSegment: 0)
        chargeSeg.setToolTip("充到 80% 自动停充，延长电池寿命", forSegment: 1)
        chargeSeg.setToolTip("保持电量在 40%–60%，适合长期插电使用", forSegment: 2)
        chargeSeg.setToolTip("插电直供系统供电，不给电池充电", forSegment: 3)

        return PanelSection(rows: [pointerRow, refreshBlock, chargeRow, fwUnlockRow, torchRow], spacing: 6, paddingV: 8)
    }

    private func makeHomePage() -> NSStackView {
        advancedNavRow.target = self; advancedNavRow.action = #selector(openAdvancedPage)
        displaySleepNavRow.target = self; displaySleepNavRow.action = #selector(openDisplaySleepPage)
        bootSwitchNavRow.target = self; bootSwitchNavRow.action = #selector(openBootSwitchPage)
        pluginsNavRow.target = self; pluginsNavRow.action = #selector(openPluginsPage)
        pluginsNavRow.isHidden = true
        appearanceNavRow.target = self; appearanceNavRow.action = #selector(openAppearancePage)

        navGridStack.orientation = .vertical
        navGridStack.alignment = .leading
        navGridStack.spacing = 5
        rebuildNavGrid()

        pluginFaultStack.orientation = .vertical
        pluginFaultStack.alignment = .leading
        pluginFaultStack.spacing = 6
        pluginFaultStack.isHidden = true

        homePluginCardsStack.orientation = .vertical
        homePluginCardsStack.alignment = .leading
        homePluginCardsStack.spacing = 6
        homePluginCardsStack.isHidden = true

        return makePageStack([headerRow, permissionBanner, pluginFaultStack, overview, shortcutsSection, controlsCard, homePluginCardsStack, navGridStack], spacing: 6)
    }

    private func rebuildNavGrid() {
        let cols = popoverLayout.resolvedNavColumns
        let allTiles: [(String, NavigationRow)] = [
            ("disp", displaySleepNavRow),
            ("adv", advancedNavRow),
            ("boot", bootSwitchNavRow),
            ("app", appearanceNavRow),
            ("plug", pluginsNavRow),
        ]
        let visible = allTiles.filter { !$0.1.isHidden }
        let key = "\(cols):" + visible.map(\.0).joined(separator: ",")
        guard key != navGridVisibilityKey else { return }
        navGridVisibilityKey = key

        for row in navGridStack.arrangedSubviews {
            navGridStack.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        var idx = 0
        while idx < visible.count {
            if cols == 2 && idx + 1 < visible.count {
                let r = Theme.row([visible[idx].1, visible[idx + 1].1], spacing: 6)
                r.distribution = .fillEqually
                navGridStack.addArrangedSubview(r)
                r.widthAnchor.constraint(equalTo: navGridStack.widthAnchor).isActive = true
                idx += 2
            } else {
                let r = Theme.row([visible[idx].1], spacing: 6)
                r.distribution = .fillEqually
                navGridStack.addArrangedSubview(r)
                r.widthAnchor.constraint(equalTo: navGridStack.widthAnchor).isActive = true
                idx += 1
            }
        }
    }

    private func makeHeader() -> NSStackView {
        let title = Theme.label("Legion Y700", size: 16, weight: .semibold)
        let time = Theme.row([Theme.label("已运行", size: 12, color: .secondaryLabelColor), uptime], spacing: 4)
        safeModeEscapeBtn.image = Theme.symbol("shield.lefthalf.filled", size: 15)
        safeModeEscapeBtn.isBordered = false
        safeModeEscapeBtn.target = self
        safeModeEscapeBtn.action = #selector(openSafeModeMenu(_:))
        safeModeEscapeBtn.setAccessibilityLabel("安全模式与重置默认")
        safeModeEscapeBtn.contentTintColor = SlotManager.shared.isSafeModeActive ? .systemOrange : .secondaryLabelColor
        safeModeEscapeBtn.widthAnchor.constraint(equalToConstant: 28).isActive = true
        safeModeEscapeBtn.heightAnchor.constraint(equalToConstant: 28).isActive = true

        let gear = NSButton(title: "", target: self, action: #selector(openMainCenterSettings))
        gear.image = Theme.symbol("gearshape", size: 16)
        gear.isBordered = false
        gear.setAccessibilityLabel("打开主应用设置")
        gear.toolTip = HelperSupervisor.shared.centerUIURL != nil
            ? "打开 EldenCenter 主应用设置与管理中心"
            : "菜单栏显示、快速回亮、系统更新与退出"
        gear.widthAnchor.constraint(equalToConstant: 30).isActive = true
        gear.heightAnchor.constraint(equalToConstant: 30).isActive = true
        let row = Theme.row([Theme.icon("ipad.landscape", size: 18), title, Theme.spacer(), time, safeModeEscapeBtn, gear], spacing: 6)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0)
        return row
    }

    @objc private func openSafeModeMenu(_ sender: NSButton) {
        let menu = NSMenu()
        let active = SlotManager.shared.isSafeModeActive
        let toggleItem = menu.addItem(
            withTitle: active ? "退出安全模式（恢复已选插件与样式）" : "开启安全模式（仅运行官方默认）",
            action: #selector(toggleSafeModeAction),
            keyEquivalent: ""
        )
        toggleItem.target = self
        toggleItem.state = active ? .on : .off
        menu.addItem(.separator())
        let resetItem = menu.addItem(
            withTitle: "一键重置全部样式与插槽为默认",
            action: #selector(resetAllSlotsAndThemesAction),
            keyEquivalent: ""
        )
        resetItem.target = self
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func toggleSafeModeAction() {
        let next = !SlotManager.shared.isSafeModeActive
        SlotManager.shared.setSafeMode(next)
        DistributedNotificationCenter.default().postNotificationName(
            EldenPluginPaths.safeModeNotificationName, object: nil, userInfo: nil, deliverImmediately: true
        )
        reloadPopoverLayout()
    }

    @objc private func resetAllSlotsAndThemesAction() {
        SlotManager.shared.resetAllToDefaults()
        DistributedNotificationCenter.default().postNotificationName(
            EldenPluginPaths.reloadSlotsNotificationName, object: nil, userInfo: nil, deliverImmediately: true
        )
        reloadPopoverLayout()
    }

    @objc private func openMainCenterSettings() {
        if HelperSupervisor.shared.centerUIURL != nil {
            dismiss?()
            HelperSupervisor.shared.openCenterUI()
        } else {
            showPage(.appearance)
        }
    }

    @objc private func preferences() { showPage(.appearance) }

    private func makeOverview() -> PanelSection {
        let headline = Theme.row([percent, powerState, Theme.spacer(), power], spacing: 10)
        source.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let detail = Theme.row([source, Theme.spacer(), batteryTemp, health], spacing: 10)
        let readings = Theme.row([cpu, body, brightness])
        readings.distribution = .fillEqually
        let divider = NSBox()
        divider.boxType = .separator
        let profile = controlRow("性能模式", symbol: "speedometer", control: profileSeg, action: #selector(changePowerProfile(_:)))
        profileSeg.setToolTip("提前降低频率，优先续航与低温", forSegment: 0)
        profileSeg.setToolTip("按机身和芯片温度自动平衡性能与续航", forSegment: 1)
        profileSeg.setToolTip("常温开放原厂最高频率，仍保留壳温与过热保护", forSegment: 2)
        profileNote.alignment = .center
        profileNote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let group = NSStackView(views: [profile, profileNote])
        group.orientation = .vertical
        group.alignment = .centerX
        group.spacing = 3
        profile.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
        profileNote.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
        return PanelSection(rows: [headline, batteryLevel, detail, divider, readings, group], spacing: 6, paddingV: 8)
    }

    private func makeRefreshInlineHeader() -> NSStackView {
        let icon = Theme.icon("display", size: 13)
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let title = Theme.label("刷新率", size: 13, weight: .medium)
        refreshRate.alignment = .right
        refreshRate.stringValue = "120 Hz"
        refreshDetailBtn.target = self
        refreshDetailBtn.action = #selector(openRefreshDetailsPage)
        refreshDetailBtn.isBordered = false
        refreshDetailBtn.font = .systemFont(ofSize: 12, weight: .medium)
        refreshDetailBtn.contentTintColor = .controlAccentColor
        refreshDetailBtn.toolTip = "调整自动刷新率的日常档位、静置降频与温控策略"
        return Theme.row([icon, title, Theme.spacer(), refreshRate, refreshDetailBtn], spacing: 6)
    }

    private func makeFwUnlockRow() -> NSStackView {
        let btn = NSButton(title: "解除限充", target: self, action: #selector(clearFwChargeCtrl))
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        btn.font = .systemFont(ofSize: 12, weight: .medium)
        let row = Theme.row([Theme.icon("bolt.circle", size: 13), fwUnlockLabel, Theme.spacer(), btn], spacing: 7)
        row.isHidden = true
        return row
    }

    private func controlRow(_ title: String, symbol: String, control: NSSegmentedControl, action: Selector) -> NSStackView {
        let icon = Theme.icon(symbol)
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        control.controlSize = .regular
        control.font = .systemFont(ofSize: 12, weight: .medium)
        control.segmentStyle = .rounded
        control.segmentDistribution = .fillEqually
        control.widthAnchor.constraint(equalToConstant: 218).isActive = true
        control.setAccessibilityLabel(title)
        control.target = self
        control.action = action
        segmentedControls.append(control)
        return Theme.row([icon, Theme.label(title), Theme.spacer(), control], spacing: 6)
    }

    private func makeShortcuts() -> NSStackView {
        let keyboard = ShortcutButton("屏幕键盘", symbol: "keyboard")
        let lock = ShortcutButton("立即锁屏", symbol: "lock.fill")
        keyboard.action = #selector(toggleKeyboard)
        rotLockTile.action = #selector(toggleRotationLock)
        caffeinateTile.action = #selector(toggleCaffeinate)
        caffeinateTile.toolTip = "防止屏幕自动熄灭与休眠"
        keepTile.action = #selector(toggleRunning)
        lock.action = #selector(lockScreenNow)
        sleepMenuTile.action = #selector(openSleepActionMenu(_:))

        let row1Buttons = [keyboard, rotLockTile, caffeinateTile]
        let row2Buttons = [keepTile, lock, sleepMenuTile]
        shortcutButtons = row1Buttons + row2Buttons
        for button in shortcutButtons { button.target = self }
        let r1 = Theme.row(row1Buttons, spacing: 7)
        r1.distribution = .fillEqually
        let r2 = Theme.row(row2Buttons, spacing: 7)
        r2.distribution = .fillEqually
        let box = NSStackView(views: [r1, r2])
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 7
        r1.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
        r2.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
        return box
    }

    // MARK: - Subpage 1: Auto Refresh Details

    private func makeRefreshDetailsPage() -> NSStackView {
        dailySeg.segmentStyle = .rounded
        dailySeg.controlSize = .regular
        dailySeg.target = self
        dailySeg.action = #selector(refreshAutoOptionChanged(_:))
        dailySeg.setAccessibilityLabel("日常默认刷新率")
        let dailyIcon = Theme.icon("display", size: 13)
        dailyIcon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let dailyRow = Theme.row([dailyIcon, Theme.label("日常默认刷新率", size: 13, weight: .medium), Theme.spacer(), dailySeg], spacing: 6)
        let dailyNote = Theme.label("日常滑动目标刷新率，游戏或串流自动拉高", size: 11, color: .secondaryLabelColor)
        dailyNote.maximumNumberOfLines = 1
        dailyNote.lineBreakMode = .byTruncatingTail
        let dailyNoteWrap = NSStackView(views: [dailyNote])
        dailyNoteWrap.orientation = .horizontal
        dailyNoteWrap.edgeInsets = NSEdgeInsets(top: 0, left: 26, bottom: 0, right: 0)
        let dailyBox = NSStackView(views: [dailyRow, dailyNoteWrap])
        dailyBox.orientation = .vertical; dailyBox.alignment = .leading; dailyBox.spacing = 3
        dailyRow.widthAnchor.constraint(equalTo: dailyBox.widthAnchor).isActive = true
        dailyNoteWrap.widthAnchor.constraint(equalTo: dailyBox.widthAnchor).isActive = true
        dailyBox.toolTip = "日常滑动浏览时的目标刷新率；玩游戏或串流时仍会自动拉高。"

        let idleBlock = makeCompactSwitchRow(
            "静置降至 60 Hz", symbol: "hourglass",
            toggle: idleDrop,
            subtitle: "阅读静止数秒自动降刷，触屏秒恢复",
            tooltip: "阅读或画面静止几秒后自动降至 60 Hz 省电，触碰屏幕立即恢复高刷。",
            action: #selector(refreshAutoOptionChanged(_:))
        )
        let thermalBlock = makeCompactSwitchRow(
            "高负载温控降刷", symbol: "thermometer.medium",
            toggle: thermalCap,
            subtitle: "机身明显发烫时平滑降刷降温",
            tooltip: "机身明显发烫时平滑下调刷新率上限，降低发热与功耗。",
            action: #selector(refreshAutoOptionChanged(_:))
        )
        let battBlock = makeCompactSwitchRow(
            "离电智能省电", symbol: "battery.50percent",
            toggle: batterySmart,
            subtitle: "不插电更快降刷，低电量限制上限",
            tooltip: "不插电时更快进入静置降刷，电量偏低时自动限制高刷上限。",
            action: #selector(refreshAutoOptionChanged(_:))
        )

        let card = PanelSection(rows: [
            dailyBox,
            makeHairlineDivider(),
            idleBlock,
            makeHairlineDivider(),
            thermalBlock,
            makeHairlineDivider(),
            battBlock
        ], spacing: 7)
        return makePageStack([
            makeSubpageHeader("自动刷新率策略"),
            makeSectionSubheader("日常与省电策略", trailing: Theme.label("自动模式生效", size: 11, color: .tertiaryLabelColor)),
            card
        ], spacing: 6)
    }

    // MARK: - Subpage 2: Advanced & Labs

    private func makeUsbMuxBlock() -> NSStackView {
        let row = controlRow("USB 外设口", symbol: "cable.connector.horizontal", control: usbMuxSeg,
                             action: #selector(usbMuxChanged(_:)))
        usbMuxNote.maximumNumberOfLines = 1
        usbMuxNote.lineBreakMode = .byTruncatingTail
        let noteWrap = NSStackView(views: [usbMuxNote])
        noteWrap.orientation = .horizontal
        noteWrap.edgeInsets = NSEdgeInsets(top: 0, left: 26, bottom: 0, right: 0)
        let box = NSStackView(views: [row, noteWrap])
        box.orientation = .vertical; box.alignment = .leading; box.spacing = 3
        row.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
        noteWrap.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
        return box
    }

    private func makeAdvancedPage() -> NSStackView {
        // Group 1: Everyday Network, USB & Input (high-frequency tuning)
        let wifiRow = controlRow("Wi-Fi 低延迟", symbol: "wifi", control: wifiLowLatencySeg,
                                 action: #selector(wifiLowLatencyChanged(_:)))
        wifiLowLatencySeg.setToolTip("插电、性能模式、游戏或网络活跃时自动防卡顿，安静后自动省电", forSegment: 0)
        wifiLowLatencySeg.setToolTip("始终关闭 Wi-Fi 休眠，适合重度远程桌面或低延迟串流", forSegment: 1)
        wifiLowLatencySeg.setToolTip("优先延长电池续航，允许 Wi-Fi 随时休眠", forSegment: 2)
        wifiLowLatencyNote.maximumNumberOfLines = 1
        wifiLowLatencyNote.lineBreakMode = .byTruncatingTail
        let wifiNoteWrap = NSStackView(views: [wifiLowLatencyNote])
        wifiNoteWrap.orientation = .horizontal
        wifiNoteWrap.edgeInsets = NSEdgeInsets(top: 0, left: 26, bottom: 0, right: 0)
        let wifiBox = NSStackView(views: [wifiRow, wifiNoteWrap])
        wifiBox.orientation = .vertical; wifiBox.alignment = .leading; wifiBox.spacing = 3
        wifiRow.widthAnchor.constraint(equalTo: wifiBox.widthAnchor).isActive = true
        wifiNoteWrap.widthAnchor.constraint(equalTo: wifiBox.widthAnchor).isActive = true

        let kbAuthTarget = HelperSupervisor.shared.kbdWorkerURL != nil ? PermissionGuide.hostAppName : "EldenKeyboard"
        let kbAutoBlock = makeCompactSwitchRow(
            "输入框自动弹键盘", symbol: "keyboard",
            toggle: kbAutoShowSwitch,
            subtitle: "外接物理键盘时自动避让",
            tooltip: "仅需在“系统与App保护覆盖”中授权 \(kbAuthTarget)，外接物理键盘时自动避让。",
            action: #selector(kbAutoShowChanged(_:))
        )
        let kbAuthBtn = NSButton(title: "权限指引 ›", target: self, action: #selector(openKeyboardAccessibilityGuide))
        kbAuthBtn.isBordered = false
        kbAuthBtn.font = .systemFont(ofSize: 11.5, weight: .medium)
        kbAuthBtn.contentTintColor = .controlAccentColor
        let kbAuthWrap = NSStackView(views: [kbAuthBtn, Theme.spacer()])
        kbAuthWrap.orientation = .horizontal
        kbAuthWrap.edgeInsets = NSEdgeInsets(top: 0, left: 26, bottom: 0, right: 0)
        let kbBox = NSStackView(views: [kbAutoBlock, kbAuthWrap])
        kbBox.orientation = .vertical; kbBox.alignment = .leading; kbBox.spacing = 2
        kbAutoBlock.widthAnchor.constraint(equalTo: kbBox.widthAnchor).isActive = true
        kbAuthWrap.widthAnchor.constraint(equalTo: kbBox.widthAnchor).isActive = true

        let dailyCard = PanelSection(rows: [
            wifiBox,
            makeHairlineDivider(),
            usbMuxBlock,
            makeHairlineDivider(),
            kbBox
        ], spacing: 7)

        // Group 2: Display & External Screen
        let vigBlock = makeSwitchBlock(
            "外接屏硬件缩放", symbol: "rectangle.expand.vertical",
            toggle: dpuExtVigSwitch, note: dpuExtVigNote, action: #selector(experimentalToggleChanged(_:))
        )
        dpuExtVigSwitch.tag = 1
        let yuvBlock = makeSwitchBlock(
            "视频硬件直出 (NV12)", symbol: "film", badge: "实验性",
            toggle: dpuYuvSwitch, note: dpuYuvNote, action: #selector(experimentalToggleChanged(_:))
        )
        yuvBlock.toolTip = "即时生效。正在播放视频时无法直接关闭，请先暂停视频播放。"
        dpuYuvSwitch.tag = 2
        let dispCard = PanelSection(rows: [
            vigBlock,
            makeHairlineDivider(),
            yuvBlock,
            hdmi120Block
        ], spacing: 7)

        // Group 3: Kernel Labs (all experimental kernel accelerations consolidated cleanly)
        let tsoBlock = makeSwitchBlock(
            "Wi-Fi 发送加速 (TSO)", symbol: "arrow.up.circle", badge: "实验性",
            toggle: wifiTsoSwitch, note: wifiTsoNote, action: #selector(experimentalToggleChanged(_:))
        )
        wifiTsoSwitch.tag = 3
        let lroBlock = makeSwitchBlock(
            "Wi-Fi 接收加速 (LRO)", symbol: "arrow.down.circle", badge: "实验性",
            toggle: wifiLroSwitch, note: wifiLroNote, action: #selector(experimentalToggleChanged(_:))
        )
        wifiLroSwitch.tag = 4

        let npuIcon = Theme.icon("cpu", size: 13)
        npuIcon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let npuTop = Theme.row([npuIcon, Theme.label("NPU 硬件加速", size: 13, weight: .medium),
                                Theme.label("实验性", size: 10.5, weight: .medium, color: .secondaryLabelColor),
                                Theme.spacer(), npu.toggle], spacing: 6)
        let npuNoteWrap = NSStackView(views: [npu.note])
        npuNoteWrap.orientation = .horizontal
        npuNoteWrap.edgeInsets = NSEdgeInsets(top: 0, left: 26, bottom: 0, right: 0)
        let npuBox = NSStackView(views: [npuTop, npuNoteWrap])
        npuBox.orientation = .vertical; npuBox.alignment = .leading; npuBox.spacing = 3
        npuTop.widthAnchor.constraint(equalTo: npuBox.widthAnchor).isActive = true
        npuNoteWrap.widthAnchor.constraint(equalTo: npuBox.widthAnchor).isActive = true

        let labsCard = PanelSection(rows: [
            tsoBlock,
            makeHairlineDivider(),
            lroBlock,
            makeHairlineDivider(),
            npuBox
        ], spacing: 7)

        return makePageStack([
            makeSubpageHeader("高级与实验室"),
            makeSectionSubheader("网络、接口与输入", trailing: Theme.label("常用调节", size: 11, color: .tertiaryLabelColor)),
            dailyCard,
            makeSectionSubheader("显示管线", trailing: Theme.label("外接与视频", size: 11, color: .tertiaryLabelColor)),
            dispCard,
            makeSectionSubheader("内核实验室", trailing: Theme.label("实验性加速", size: 11, color: .tertiaryLabelColor)),
            labsCard
        ], spacing: 6)
    }

    // MARK: - Subpage 3: Display & Sleep (embedded)

    private func makeSectionSubheader(_ title: String, trailing: NSView? = nil) -> NSStackView {
        let heading = Theme.label(title, size: 11.5, weight: .semibold, color: .secondaryLabelColor)
        var items: [NSView] = [heading, Theme.spacer()]
        if let trailing { items.append(trailing) }
        let row = Theme.row(items, spacing: 6)
        row.edgeInsets = NSEdgeInsets(top: 3, left: 4, bottom: 0, right: 4)
        return row
    }

    private func makeHairlineDivider() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    private func makeCompactSwitchRow(_ title: String, symbol: String, badge: String? = nil,
                                      toggle: NSSwitch, subtitle: String, tooltip: String,
                                      action: Selector) -> NSStackView {
        let note = Theme.label(subtitle, size: 11, color: .secondaryLabelColor)
        note.maximumNumberOfLines = 1
        note.lineBreakMode = .byTruncatingTail
        let block = makeSwitchBlock(title, symbol: symbol, badge: badge, toggle: toggle, note: note, action: action)
        block.toolTip = tooltip
        return block
    }

    private func makeDisplaySleepPage() -> NSStackView {
        // 1. Primary section: Standby & Keep-Alive plan + collapsible fine-tuning matrix
        keepAliveSeg.target = self
        keepAliveSeg.action = #selector(embeddedKeepAliveChanged(_:))
        keepAliveSeg.controlSize = .regular
        keepAliveSeg.segmentStyle = .rounded
        keepAliveSeg.segmentDistribution = .fillEqually
        keepAliveNote.maximumNumberOfLines = 2
        keepAliveNote.lineBreakMode = .byWordWrapping

        func colLabel(_ text: String) -> NSTextField {
            let f = Theme.label(text, size: 11, weight: .medium, color: .secondaryLabelColor)
            f.alignment = .center
            f.widthAnchor.constraint(equalToConstant: 104).isActive = true
            return f
        }
        let times = [(30, "30 秒"), (60, "1 分钟"), (120, "2 分钟"), (300, "5 分钟"),
                     (600, "10 分钟"), (900, "15 分钟"), (1800, "30 分钟")]
        let fields = [
            ("短按电源键", [(0, "锁屏并休眠"), (1, "锁屏并息屏"), (2, "仅锁屏")]),
            ("自动息屏", [(0, "跟随系统")] + times),
            ("息屏后休眠", [(-1, "跟随系统")] + times)
        ]
        policyOverrideNote.maximumNumberOfLines = 2
        policyOverrideNote.lineBreakMode = .byWordWrapping
        var detailRows: [NSView] = [
            Theme.row([Theme.spacer(), colLabel("使用电池"), colLabel("接入电源")], spacing: 6)
        ]
        let sources = [\SleepSettings.battery, \SleepSettings.plugged]
        for (index, field) in fields.enumerated() {
            var controls: [NSView] = [Theme.label(field.0, size: 12), Theme.spacer()]
            for path in sources {
                let btn = NSPopUpButton()
                btn.controlSize = .small
                btn.font = .systemFont(ofSize: 11.5)
                btn.widthAnchor.constraint(equalToConstant: 104).isActive = true
                for (value, title) in field.1 {
                    btn.addItem(withTitle: title)
                    btn.lastItem?.tag = value
                }
                btn.target = self
                btn.action = #selector(embeddedSleepPopupChanged(_:))
                sleepPopups.append((btn, path, index))
                controls.append(btn)
            }
            detailRows.append(Theme.row(controls, spacing: 6))
        }
        detailRows.append(policyOverrideNote)
        policyDetailStack = NSStackView(views: detailRows)
        policyDetailStack.orientation = .vertical
        policyDetailStack.alignment = .leading
        policyDetailStack.spacing = 6
        policyDetailStack.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 2, right: 0)
        for v in detailRows {
            v.widthAnchor.constraint(equalTo: policyDetailStack.widthAnchor).isActive = true
        }
        policyDetailStack.isHidden = !policyDetailExpanded

        let tuneIcon = Theme.icon("slider.horizontal.3", size: 12.5)
        tuneIcon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        policyDisclosureSummary.alignment = .right
        policyDisclosureSummary.maximumNumberOfLines = 1
        policyDisclosureSummary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        policyDisclosureChevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        policyDisclosureChevron.contentTintColor = .secondaryLabelColor
        policyDisclosureChevron.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        let disclosureRow = Theme.row([
            tuneIcon,
            Theme.label("电源键与定时细调", size: 12.5, weight: .medium),
            Theme.spacer(),
            policyDisclosureSummary,
            policyDisclosureChevron
        ], spacing: 6)
        disclosureRow.toolTip = "点击展开或收起「使用电池 / 接入电源」的短按电源键与自动休眠时长"
        let disclosureClick = NSClickGestureRecognizer(target: self, action: #selector(togglePolicyDisclosure))
        disclosureRow.addGestureRecognizer(disclosureClick)

        let planCard = PanelSection(rows: [
            keepAliveSeg,
            keepAliveNote,
            makeHairlineDivider(),
            disclosureRow,
            policyDetailStack
        ], spacing: 7)

        func sleepToggle(_ name: String, _ symbol: String, badge: String? = nil,
                         _ key: WritableKeyPath<SleepSettings, Bool>,
                         _ shortDesc: String, tip: String) -> NSView {
            let sw = NSSwitch()
            sleepSwitches.append((sw, key))
            return makeCompactSwitchRow(name, symbol: symbol, badge: badge, toggle: sw,
                                        subtitle: shortDesc, tooltip: tip,
                                        action: #selector(embeddedSleepSwitchChanged(_:)))
        }
        func sleepOptToggle(_ name: String, _ symbol: String,
                            _ key: WritableKeyPath<SleepSettings, Bool?>,
                            live: @escaping (SleepReport?) -> Bool?,
                            _ shortDesc: String, tip: String) -> NSView {
            let sw = NSSwitch()
            sleepOptSwitches.append((sw, key, live))
            return makeCompactSwitchRow(name, symbol: symbol, toggle: sw,
                                        subtitle: shortDesc, tooltip: tip,
                                        action: #selector(embeddedSleepOptSwitchChanged(_:)))
        }

        // 2. Smart auto-guards (orthogonal to always-on keep-alive)
        let guardCard = PanelSection(rows: [
            sleepToggle("传输防休眠", "arrow.up.arrow.down", \.protectTransfers,
                        "网络或磁盘传输结束 30 秒后自动休眠",
                        tip: "检测到活跃网络（≥16 KB/s）或磁盘读写（≥1 MB/s）时暂缓休眠，结束后 30 秒自动恢复。"),
            makeHairlineDivider(),
            sleepToggle("播音频允许息屏", "speaker.wave.2", \.protectAudio,
                        "息屏保持播放，暂停后恢复休眠",
                        tip: "放歌或播客时可先熄灭屏幕，但保持音频播放不中断。"),
            makeHairlineDivider(),
            sleepToggle("低电强制深睡", "battery.25percent", badge: "≤10%", \.saveAtLowCharge,
                        "用电池低于 10% 时暂停保活防关机",
                        tip: "仅在使用电池且电量不超过 10% 时触发，暂停所有保活并尽快深睡。")
        ], spacing: 7)

        // 3. Background power reduction during dark-screen keep-alive
        let bgEcoCard = PanelSection(rows: [
            sleepToggle("息屏自动低电量", "leaf", \.darkLowPowerMode,
                        "保活期压制同步与索引，亮屏秒恢复",
                        tip: "息屏保活期间自动启用 macOS 低电量模式，压制 iCloud 同步、照片分析与重度后台任务，亮屏瞬间自动恢复你原本的设置。"),
            makeHairlineDivider(),
            sleepOptToggle("关闭 Power Nap", "moon.zzz", \.disablePowerNap, live: { $0?.powerNapDisabled },
                           "停用系统息屏后的定期后台唤醒",
                           tip: "关闭 macOS 息屏后的 Power Nap 定期后台同步与唤醒（邮件、iCloud、备份等）。"),
            makeHairlineDivider(),
            sleepOptToggle("暂停 Spotlight 索引", "magnifyingglass", \.disableSpotlightIndexing, live: { $0?.spotlightDisabled },
                           "暂停磁盘索引减少读写，随时可恢复",
                           tip: "暂停磁盘后台索引（mds_stores）减少息屏读写耗电；暂停期间新文件不更新聚焦搜索，随时可重新开启。")
        ], spacing: 7)

        // 4. External display & peripherals grouped cleanly together
        desktopModeSeg.controlSize = .regular
        desktopModeSeg.segmentStyle = .rounded
        desktopModeSeg.segmentDistribution = .fillEqually
        desktopModeSeg.target = self
        desktopModeSeg.action = #selector(embeddedDesktopModeChanged(_:))
        desktopModeNote.maximumNumberOfLines = 1
        desktopModeNote.alignment = .right
        desktopModeNote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let extCard = PanelSection(rows: [
            desktopModeSeg,
            makeHairlineDivider(),
            sleepToggle("外接键鼠唤亮", "keyboard", \.wakeWithKeyboard,
                        "USB 或蓝牙键鼠按键、移动可唤亮屏幕",
                        tip: "连接外接 USB 或蓝牙键鼠时保持监听，按键或移动鼠标可直接点亮屏幕。")
        ], spacing: 7)

        sleepStatusLabel.alignment = .right
        sleepStatusLabel.maximumNumberOfLines = 1
        sleepStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        return makePageStack([
            makeSubpageHeader("显示与休眠"),
            makeSectionSubheader("待机与息屏方案", trailing: sleepStatusLabel),
            planCard,
            makeSectionSubheader("智能守护", trailing: Theme.label("按需防打断", size: 11, color: .tertiaryLabelColor)),
            guardCard,
            makeSectionSubheader("后台降耗", trailing: Theme.label("压低息屏耗电", size: 11, color: .tertiaryLabelColor)),
            bgEcoCard,
            makeSectionSubheader("外接设备", trailing: desktopModeNote),
            extCard
        ], spacing: 6)
    }

    @objc private func togglePolicyDisclosure() {
        policyDetailExpanded.toggle()
        policyDetailStack.isHidden = !policyDetailExpanded
        policyDisclosureChevron.image = NSImage(
            systemSymbolName: policyDetailExpanded ? "chevron.down" : "chevron.right",
            accessibilityDescription: nil
        )
        resizePanel()
    }

    private func shortKeyLabel(_ key: ShortPress) -> String {
        switch key {
        case .sleep: return "深睡"
        case .display: return "息屏"
        case .lock: return "锁屏"
        }
    }

    private func refreshEmbeddedSleepPage() {
        let prefs = SleepPreferences.shared
        let current = prefs.report
        let saving = current?.saving == true
        let mode = prefs.settings.keepAliveMode
        sleepStatusLabel.stringValue = prefs.status
        desktopModeSeg.selectedSegment = DesktopController.shared.mode.rawValue
        desktopModeSeg.isEnabled = DesktopController.shared.supported
        desktopModeNote.stringValue = DesktopController.shared.status

        keepAliveSeg.selectedSegment = saving ? 0 : mode.rawValue
        keepAliveSeg.isEnabled = current != nil && !saving
        if saving {
            keepAliveNote.stringValue = "电量 ≤10%，已临时暂停保活并优先允许深度休眠。"
        } else {
            switch mode {
            case .off:
                keepAliveNote.stringValue = "正常进入深度休眠，过夜约 3% 耗电，适合拔电待机。"
            case .pluggedOnly:
                keepAliveNote.stringValue = "插电不断网保活，拔电用电池自动进入深度休眠（推荐）。"
            case .always:
                keepAliveNote.stringValue = "插电与电池下均保持运行不深睡，纯电池过夜耗电较高。"
            }
        }

        let battHeld = !saving && mode == .always
        let plugHeld = !saving && (mode == .pluggedOnly || mode == .always)
        let battText = battHeld ? "保活" : shortKeyLabel(prefs.settings.battery.key)
        let plugText = plugHeld ? "保活" : shortKeyLabel(prefs.settings.plugged.key)
        policyDisclosureSummary.stringValue = "电池\(battText) · 插电\(plugText)"
        policyDisclosureChevron.image = NSImage(
            systemSymbolName: policyDetailExpanded ? "chevron.down" : "chevron.right",
            accessibilityDescription: nil
        )

        for (btn, path, row) in sleepPopups {
            let profile = prefs.settings[keyPath: path]
            let sleepTag = profile.sleepSeconds == 0 ? -1 : profile.sleepSeconds
            let tags = [Int(profile.key.rawValue), profile.idleSeconds, sleepTag]
            if !btn.selectItem(withTag: tags[row]) { btn.selectItem(at: 0) }
            let colHeld = (path == \SleepSettings.battery) ? battHeld : plugHeld
            let overriddenByKeepAlive = colHeld && (row == 0 || row == 2)
            let baseEnabled = (row == 0) ? (current?.keyMode != nil) : (current != nil)
            btn.isEnabled = baseEnabled && !overriddenByKeepAlive
            btn.toolTip = overriddenByKeepAlive ? "当前由上方方案接管（短按仅息屏、不自动休眠）" : nil
        }
        if battHeld && plugHeld {
            policyOverrideNote.stringValue = "提示：两列电源键与休眠当前均由「始终保活」接管。"
            policyOverrideNote.isHidden = false
        } else if plugHeld {
            policyOverrideNote.stringValue = "提示：「接入电源」列由「仅插电保活」接管；电池列正常生效。"
            policyOverrideNote.isHidden = false
        } else {
            policyOverrideNote.isHidden = true
        }

        for (sw, path) in sleepSwitches {
            sw.state = prefs.settings[keyPath: path] ? .on : .off
            sw.isEnabled = current != nil
        }
        for (sw, path, live) in sleepOptSwitches {
            let effective = prefs.settings[keyPath: path] ?? live(current) ?? false
            sw.state = effective ? .on : .off
            sw.isEnabled = current != nil
        }
    }

    @objc private func embeddedKeepAliveChanged(_ sender: NSSegmentedControl) {
        guard let mode = SleepSettings.KeepAliveMode(rawValue: sender.selectedSegment) else { return }
        SleepPreferences.shared.change { settings in
            settings.keepAliveMode = mode
            // Normalize legacy "never sleep" (0) out of the per-source sleep dropdown so keep-alive is the single source of truth.
            if settings.battery.sleepSeconds == 0 { settings.battery.sleepSeconds = -1 }
            if settings.plugged.sleepSeconds == 0 { settings.plugged.sleepSeconds = -1 }
        }
        refreshEmbeddedSleepPage()
        updateSleepShortcuts()
        resizePanel()
    }

    @objc private func embeddedDesktopModeChanged(_ sender: NSSegmentedControl) {
        guard let mode = DesktopController.Mode(rawValue: sender.selectedSegment) else { return }
        DesktopController.shared.choose(mode)
        refreshEmbeddedSleepPage()
    }

    @objc private func embeddedSleepPopupChanged(_ sender: NSPopUpButton) {
        guard let entry = sleepPopups.first(where: { $0.button === sender }),
              let tag = sender.selectedItem?.tag else { return }
        SleepPreferences.shared.change { settings in
            switch entry.row {
            case 0: settings[keyPath: entry.path].key = ShortPress(rawValue: Int32(tag))!
            case 1: settings[keyPath: entry.path].idleSeconds = tag
            default: settings[keyPath: entry.path].sleepSeconds = tag
            }
        }
        refreshEmbeddedSleepPage()
        updateSleepShortcuts()
    }

    @objc private func embeddedSleepSwitchChanged(_ sender: NSSwitch) {
        guard let entry = sleepSwitches.first(where: { $0.button === sender }) else { return }
        SleepPreferences.shared.change { $0[keyPath: entry.path] = (sender.state == .on) }
        refreshEmbeddedSleepPage()
        updateSleepShortcuts()
    }

    @objc private func embeddedSleepOptSwitchChanged(_ sender: NSSwitch) {
        guard let entry = sleepOptSwitches.first(where: { $0.button === sender }) else { return }
        SleepPreferences.shared.change { $0[keyPath: entry.path] = (sender.state == .on) }
        refreshEmbeddedSleepPage()
        updateSleepShortcuts()
    }

    // MARK: - Subpage 4: Boot Switch

    private func makeBootSwitchPage() -> NSStackView {
        bootSwitchCancelBtn.target = self
        bootSwitchCancelBtn.action = #selector(cancelPendingBootSwitch)
        bootSwitchCancelBtn.bezelStyle = .rounded
        bootSwitchCancelBtn.controlSize = .small
        bootSwitchCancelBtn.font = .systemFont(ofSize: 11.5, weight: .medium)
        bootSwitchCancelBtn.isHidden = true

        bootSwitchAndroidTile.target = self
        bootSwitchAndroidTile.action = #selector(switchBootTarget(_:))
        bootSwitchAndroidTile.tag = 1
        bootSwitchAndroidTile.toolTip = "下次重启进入当前安装的 Android"

        bootSwitchLinuxTile.target = self
        bootSwitchLinuxTile.action = #selector(switchBootTarget(_:))
        bootSwitchLinuxTile.tag = 2
        bootSwitchLinuxTile.toolTip = "设置下次重启进入 Linux (elden-linux)"

        bootSwitchMenuTile.target = self
        bootSwitchMenuTile.action = #selector(switchBootTarget(_:))
        bootSwitchMenuTile.tag = 3
        bootSwitchMenuTile.toolTip = "设置下次重启停留 UniXNU 启动菜单"

        let tileRow = Theme.row([bootSwitchAndroidTile, bootSwitchLinuxTile, bootSwitchMenuTile], spacing: 8)
        tileRow.distribution = .fillEqually
        bootSwitchNote.maximumNumberOfLines = 2
        bootSwitchNote.lineBreakMode = .byWordWrapping
        let card = PanelSection(rows: [tileRow, makeHairlineDivider(), bootSwitchNote], spacing: 8)
        return makePageStack([
            makeSubpageHeader("切换系统", trailing: bootSwitchCancelBtn),
            makeSectionSubheader("下次重启进入", trailing: Theme.label("单次生效，不改默认系统", size: 11, color: .tertiaryLabelColor)),
            card
        ], spacing: 6)
    }

    // MARK: - Subpage 5: Appearance & System Updates

    private func makeAppearancePage() -> NSStackView {
        let resetBtn = NSButton(title: "恢复默认", target: self, action: #selector(restoreBarDefaults))
        resetBtn.isBordered = false
        resetBtn.font = .systemFont(ofSize: 11.5, weight: .medium)
        resetBtn.contentTintColor = .controlAccentColor

        barPreviewLabel.alignment = .center
        barPreviewLabel.lineBreakMode = .byTruncatingMiddle
        barPreviewLabel.heightAnchor.constraint(equalToConstant: 20).isActive = true

        var fieldRows: [NSView] = [barPreviewLabel, makeHairlineDivider()]
        for i in BarField.allCases.indices {
            let name = Theme.label("", size: 12.5)
            let value = Theme.label("", size: 11.5, color: .secondaryLabelColor)
            value.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
            value.alignment = .right
            value.widthAnchor.constraint(equalToConstant: 64).isActive = true
            let toggle = NSSwitch()
            toggle.tag = i
            toggle.target = self
            toggle.action = #selector(toggleBarFieldInline(_:))
            barFieldLabels.append(name); barFieldValues.append(value); barFieldToggles.append(toggle)

            func arrow(_ up: Bool) -> NSButton {
                let b = NSButton(title: "", target: self, action: up ? #selector(moveBarFieldUp(_:)) : #selector(moveBarFieldDown(_:)))
                b.image = Theme.symbol(up ? "chevron.up" : "chevron.down", size: 11)
                b.isBordered = false
                b.tag = i
                b.isEnabled = up ? i > 0 : (i + 1 < BarField.allCases.count)
                b.widthAnchor.constraint(equalToConstant: 24).isActive = true
                b.heightAnchor.constraint(equalToConstant: 24).isActive = true
                b.setAccessibilityLabel(up ? "左移" : "右移")
                return b
            }
            fieldRows.append(Theme.row([name, Theme.spacer(), value, arrow(true), arrow(false), toggle], spacing: 5))
        }
        let barCard = PanelSection(rows: fieldRows, spacing: 5)

        // Customizable Popover Layout card (user & community layout.json)
        let densityRow = controlRow("弹窗密度", symbol: "rectangle.compress.vertical", control: layoutDensitySeg,
                                    action: #selector(layoutDensityChanged(_:)))
        let navColRow = controlRow("底部导航", symbol: "square.grid.2x2", control: navColumnsSeg,
                                   action: #selector(navColumnsChanged(_:)))
        let editLayoutBtn = NSButton(title: "编辑 layout.json…", target: self, action: #selector(openLayoutJSONFile))
        editLayoutBtn.bezelStyle = .rounded; editLayoutBtn.controlSize = .small
        editLayoutBtn.toolTip = "自由自定义面板宽度、板块排序、圆角、透明度与隐藏项"
        let resetLayoutBtn = NSButton(title: "恢复默认", target: self, action: #selector(resetPopoverLayout))
        resetLayoutBtn.bezelStyle = .rounded; resetLayoutBtn.controlSize = .small
        let layoutCard = PanelSection(rows: [
            densityRow,
            navColRow,
            makeHairlineDivider(),
            Theme.row([editLayoutBtn, resetLayoutBtn, Theme.spacer()], spacing: 6),
        ], spacing: 7)

        // Protocol v2 Themes, Overlay Styles, Widget Order & Safe Mode
        centerThemePopup.target = self
        centerThemePopup.action = #selector(centerThemePopupChanged(_:))
        overlayThemePopup.target = self
        overlayThemePopup.action = #selector(overlayThemePopupChanged(_:))
        safeModeSwitch.target = self
        safeModeSwitch.action = #selector(toggleSafeModeAction)
        widgetRowsStack.orientation = .vertical
        widgetRowsStack.alignment = .leading
        widgetRowsStack.spacing = 4
        let resetAllV2Btn = NSButton(title: "重置全部样式与插槽", target: self, action: #selector(resetAllSlotsAndThemesAction))
        resetAllV2Btn.bezelStyle = .rounded; resetAllV2Btn.controlSize = .small
        let v2Card = PanelSection(rows: [
            Theme.row([Theme.icon("paintbrush", size: 13), Theme.label("控制中心主题", size: 12.5), Theme.spacer(), centerThemePopup], spacing: 6),
            Theme.row([Theme.icon("capsule", size: 13), Theme.label("悬浮提示样式", size: 12.5), Theme.spacer(), overlayThemePopup], spacing: 6),
            makeHairlineDivider(),
            Theme.label("内置小组件（勾选显示，可上下排序）", size: 11.5, color: .secondaryLabelColor),
            widgetRowsStack,
            makeHairlineDivider(),
            Theme.row([Theme.icon("shield.lefthalf.filled", size: 13), Theme.label("安全模式（仅官方默认）", size: 12.5), Theme.spacer(), safeModeSwitch], spacing: 6),
            Theme.row([resetAllV2Btn, Theme.spacer()], spacing: 6),
        ], spacing: 7)

        // Permissions & System Behavior
        axGrantBtn.target = self; axGrantBtn.action = #selector(openStatusAccessibilityGuide)
        axGrantBtn.bezelStyle = .rounded; axGrantBtn.controlSize = .small
        daemonGrantBtn.target = self; daemonGrantBtn.action = #selector(openDaemonLoginItemsGuide)
        daemonGrantBtn.bezelStyle = .rounded; daemonGrantBtn.controlSize = .small
        let axIcon = Theme.icon("hand.raised", size: 13)
        axIcon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let axRow = Theme.row([axIcon, Theme.label("系统与App保护覆盖", size: 12.5),
                               Theme.spacer(), axStatusLabel, axGrantBtn], spacing: 6)
        let daemonIcon = Theme.icon("bolt.shield", size: 13)
        daemonIcon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let daemonRow = Theme.row([daemonIcon, Theme.label("后台电源服务", size: 12.5),
                                   Theme.spacer(), daemonStatusLabel, daemonGrantBtn], spacing: 6)
        let quickWakeBlock = makeSwitchBlock(
            "锁屏后快速回亮", symbol: "moon.zzz.fill",
            toggle: quickWakeSwitch, note: quickWakeNote,
            action: #selector(quickWakeChanged(_:))
        )
        let permCard = PanelSection(rows: [
            axRow,
            makeHairlineDivider(),
            daemonRow,
            makeHairlineDivider(),
            quickWakeBlock
        ], spacing: 7)

        // Updates & Maintenance
        updateSourcePopup.controlSize = .regular
        updateSourcePopup.target = self
        updateSourcePopup.action = #selector(updateSourcePopupChanged(_:))
        for src in UpdateSource.allCases {
            updateSourcePopup.addItem(withTitle: src.title)
            updateSourcePopup.lastItem?.representedObject = src.rawValue
        }
        let srcIcon = Theme.icon("arrow.down.circle", size: 13)
        srcIcon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let sourceRow = Theme.row([srcIcon, Theme.label("更新下载源", size: 12.5),
                                   Theme.spacer(), updateSourcePopup], spacing: 6)

        checkUpdateBtn.target = self; checkUpdateBtn.action = #selector(openSelfUpdate)
        checkUpdateBtn.bezelStyle = .rounded; checkUpdateBtn.controlSize = .regular
        let sysSettingsBtn = NSButton(title: "系统设置…", target: self, action: #selector(openSettings))
        sysSettingsBtn.bezelStyle = .rounded; sysSettingsBtn.controlSize = .regular
        let quitBtn = NSButton(title: "退出状态栏", target: self, action: #selector(quitApp))
        quitBtn.bezelStyle = .rounded; quitBtn.controlSize = .regular
        let actionRow = Theme.row([checkUpdateBtn, sysSettingsBtn, Theme.spacer(), quitBtn], spacing: 6)

        let sysCard = PanelSection(rows: [sourceRow, makeHairlineDivider(), actionRow], spacing: 8)

        return makePageStack([
            makeSubpageHeader("外观与系统更新"),
            makeSectionSubheader("顶部菜单栏显示", trailing: resetBtn),
            barCard,
            makeSectionSubheader("弹窗布局", trailing: Theme.label("支持社区自定义", size: 11, color: .tertiaryLabelColor)),
            layoutCard,
            makeSectionSubheader("主题与小组件（Protocol v2）"),
            v2Card,
            makeSectionSubheader("权限与系统行为", trailing: Theme.label("单权限微内核", size: 11, color: .tertiaryLabelColor)),
            permCard,
            makeSectionSubheader("更新与维护"),
            sysCard
        ], spacing: 6)
    }

    @objc private func layoutDensityChanged(_ sender: NSSegmentedControl) {
        let modes: [EldenPopoverDensity] = [.auto, .compact, .comfortable]
        guard modes.indices.contains(sender.selectedSegment) else { return }
        var layout = EldenPopoverLayout.load()
        layout.density = modes[sender.selectedSegment].rawValue
        try? layout.save()
        applyPopoverLayout(layout, forceRebuild: true)
        resizePanel()
    }

    @objc private func navColumnsChanged(_ sender: NSSegmentedControl) {
        var layout = EldenPopoverLayout.load()
        layout.navColumns = (sender.selectedSegment == 1) ? 1 : 2
        try? layout.save()
        applyPopoverLayout(layout, forceRebuild: true)
        resizePanel()
    }

    @objc private func openLayoutJSONFile() {
        let url = EldenPopoverLayout.ensureTemplateFile()
        dismiss?()
        NSWorkspace.shared.open(url)
    }

    @objc private func resetPopoverLayout() {
        try? EldenPopoverLayout.default.save()
        applyPopoverLayout(.default, forceRebuild: true)
        refreshAppearancePage(with: lastSnapshot)
        resizePanel()
    }

    // MARK: - Subpage 6: Out-of-Process Plugins & Declarative Cards

    private func makePluginsPage() -> NSStackView {
        let manageBtn = NSButton(title: "工具箱管理", target: self, action: #selector(openToolboxPlugins))
        manageBtn.bezelStyle = .rounded
        manageBtn.controlSize = .small
        manageBtn.font = .systemFont(ofSize: 11.5, weight: .medium)
        pagePluginCardsStack.orientation = .vertical
        pagePluginCardsStack.alignment = .leading
        pagePluginPanelsStack.orientation = .vertical
        pagePluginPanelsStack.alignment = .leading
        pagePluginPanelsStack.spacing = 6
        pagePluginPanelsHeader.isHidden = true
        pagePluginPanelsStack.isHidden = true
        pagePluginCardsStack.spacing = 6
        return makePageStack([
            makeSubpageHeader("扩展插件", trailing: manageBtn),
            pagePluginPanelsHeader,
            pagePluginPanelsStack,
            makeSectionSubheader("已加载插件卡片", trailing: Theme.label("沙箱隔离运行", size: 11, color: .tertiaryLabelColor)),
            pagePluginCardsStack
        ], spacing: 6)
    }

    private func makePluginDetailPage() -> NSStackView {
        let back = NSButton(title: "‹ 扩展插件", target: self, action: #selector(openPluginsPage))
        back.isBordered = false
        back.font = .systemFont(ofSize: 12.5, weight: .medium)
        back.contentTintColor = .controlAccentColor
        let hdr = Theme.row([back, Theme.spacer(), pluginDetailHeaderLabel, Theme.spacer()], spacing: 6)
        pluginDetailContentStack.orientation = .vertical
        pluginDetailContentStack.alignment = .leading
        pluginDetailContentStack.spacing = 6
        return makePageStack([hdr, pluginDetailContentStack], spacing: 8)
    }

    private func renderPluginDetailPage(pluginId: String) {
        for v in pluginDetailContentStack.arrangedSubviews {
            pluginDetailContentStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        guard let panel = PluginSupervisor.shared.panel(for: pluginId) else {
            pluginDetailHeaderLabel.stringValue = "插件面板"
            let empty = PanelSection(rows: [Theme.label("该插件已停止或未注册面板内容。", size: 12, color: .secondaryLabelColor)], spacing: 6)
            pluginDetailContentStack.addArrangedSubview(empty)
            empty.widthAnchor.constraint(equalTo: pluginDetailContentStack.widthAnchor).isActive = true
            return
        }
        pluginDetailHeaderLabel.stringValue = panel.spec.title
        let pseudoCard = PluginSupervisor.RenderedPluginCard(
            pluginId: panel.pluginId,
            pluginName: panel.pluginName,
            spec: EldenPluginCardSpec(
                title: panel.spec.subtitle ?? panel.spec.title,
                symbol: panel.spec.symbol,
                placement: "plugins_page",
                items: panel.spec.items ?? []
            ),
            degradedNote: panel.degradedNote
        )
        let cardView = buildDeclarativePluginCard(pseudoCard)
        pluginDetailContentStack.addArrangedSubview(cardView)
        cardView.widthAnchor.constraint(equalTo: pluginDetailContentStack.widthAnchor).isActive = true
    }

    @objc private func openToolboxPlugins() {
        dismiss?()
        HelperSupervisor.shared.openCenterUI(section: "plugins")
    }

    func refreshPluginUI() {
        let faults = PluginSupervisor.shared.faultedBanners
        let homeCards = PluginSupervisor.shared.cards(for: .home)
        let pageCards = PluginSupervisor.shared.cards(for: .pluginsPage)
        let panels = PluginSupervisor.shared.panels
        let pending = PluginSupervisor.shared.pendingCount
        // Skip full view rebuild if declarative state is unchanged (preserves scroll position & zero CPU churn).
        if faults == renderedFaultsCache &&
           homeCards == renderedHomeCardsCache &&
           pageCards == renderedPageCardsCache &&
           panels == renderedPanelsCache &&
           pending == renderedPendingCountCache {
            return
        }
        renderedFaultsCache = faults
        renderedHomeCardsCache = homeCards
        renderedPageCardsCache = pageCards
        renderedPanelsCache = panels
        renderedPendingCountCache = pending

        pluginActionBindings.removeAll()

        // 1. Faulted plugin banners (circuit breaker tripped)
        for v in pluginFaultStack.arrangedSubviews { pluginFaultStack.removeArrangedSubview(v); v.removeFromSuperview() }
        for f in faults {
            let icon = Theme.icon("exclamationmark.octagon.fill", size: 14)
            icon.contentTintColor = .systemRed
            let title = Theme.label("插件「\(f.pluginName)」已自动停用", size: 12.5, weight: .semibold, color: .systemRed)
            let detail = Theme.label(f.reason, size: 11.5, color: .secondaryLabelColor)
            detail.maximumNumberOfLines = 2
            detail.lineBreakMode = .byWordWrapping
            let btn = NSButton(title: "重启", target: self, action: #selector(handlePluginFaultRestart(_:)))
            btn.bezelStyle = .rounded; btn.controlSize = .small
            pluginActionBindings[ObjectIdentifier(btn)] = (f.pluginId, "__restart__")
            let card = PanelSection(rows: [Theme.row([icon, title, Theme.spacer(), btn], spacing: 6), detail], spacing: 4)
            pluginFaultStack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: pluginFaultStack.widthAnchor).isActive = true
        }
        pluginFaultStack.isHidden = faults.isEmpty

        // 2. Home-placed declarative plugin cards (supports 1x1 side-by-side pairing & full width)
        for v in homePluginCardsStack.arrangedSubviews { homePluginCardsStack.removeArrangedSubview(v); v.removeFromSuperview() }
        addCardsWithTileGrid(homeCards, to: homePluginCardsStack)
        homePluginCardsStack.isHidden = homeCards.isEmpty

        // 2b. Dedicated plugin panels (independent window launchers or dedicated subpages)
        for v in pagePluginPanelsStack.arrangedSubviews { pagePluginPanelsStack.removeArrangedSubview(v); v.removeFromSuperview() }
        pagePluginPanelsHeader.isHidden = panels.isEmpty
        pagePluginPanelsStack.isHidden = panels.isEmpty
        if !panels.isEmpty {
            var panelRows: [NSView] = []
            for p in panels {
                let icon = Theme.icon(p.spec.symbol ?? "macwindow", size: 14)
                icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
                let title = Theme.label(p.spec.title, size: 13, weight: .medium)
                let btnTitle = p.spec.buttonTitle ?? (p.spec.resolvedMode == .subpage ? "进入 ›" : "打开面板")
                let btn = NSButton(title: btnTitle, target: self, action: #selector(handlePluginPanelOpen(_:)))
                btn.bezelStyle = .rounded; btn.controlSize = .small
                pluginActionBindings[ObjectIdentifier(btn)] = (p.pluginId, p.spec.resolvedMode == .subpage ? "__panel_subpage__" : "__panel_window__")
                let top = Theme.row([icon, title, Theme.spacer(), btn], spacing: 6)
                if let sub = p.spec.subtitle, !sub.isEmpty {
                    let subLbl = Theme.label(sub, size: 11.5, color: .secondaryLabelColor)
                    let box = NSStackView(views: [top, subLbl])
                    box.orientation = .vertical; box.alignment = .leading; box.spacing = 2
                    top.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
                    panelRows.append(box)
                } else {
                    panelRows.append(top)
                }
            }
            let panelCard = PanelSection(rows: panelRows, spacing: 8)
            pagePluginPanelsStack.addArrangedSubview(panelCard)
            panelCard.widthAnchor.constraint(equalTo: pagePluginPanelsStack.widthAnchor).isActive = true
        }

        // 3. Dedicated plugins subpage cards + pending count indicator
        for v in pagePluginCardsStack.arrangedSubviews { pagePluginCardsStack.removeArrangedSubview(v); v.removeFromSuperview() }
        if pageCards.isEmpty {
            let hint = Theme.label(
                pending > 0
                    ? "发现 \(pending) 个待信任社区插件，请点击右上角「工具箱管理」审批启用。"
                    : (panels.isEmpty ? "暂无分配到此页的插件卡片。可在 EldenCenter → 插件管理中添加社区插件。" : "已注册的插件面板请从上方入口进入。"),
                size: 12, color: .secondaryLabelColor
            )
            hint.maximumNumberOfLines = 3
            hint.lineBreakMode = .byWordWrapping
            let emptyCard = PanelSection(rows: [hint], spacing: 6)
            pagePluginCardsStack.addArrangedSubview(emptyCard)
            emptyCard.widthAnchor.constraint(equalTo: pagePluginCardsStack.widthAnchor).isActive = true
        } else {
            addCardsWithTileGrid(pageCards, to: pagePluginCardsStack)
        }

        if case .pluginDetail(let activeId) = currentPage {
            renderPluginDetailPage(pluginId: activeId)
        }

        let totalEntries = pageCards.count + panels.count
        let showNav = totalEntries > 0 || pending > 0
        pluginsNavRow.isHidden = !showNav
        if pending > 0 {
            pluginsNavRow.detailText = "\(pending) 个待信任"
            pluginsNavRow.detailColor = .systemOrange
        } else if totalEntries > 0 {
            pluginsNavRow.detailText = panels.isEmpty ? "\(pageCards.count) 个卡片" : "\(totalEntries) 项"
            pluginsNavRow.detailColor = .secondaryLabelColor
        }
        rebuildNavGrid()
        resizePanel()
    }

    private func addCardsWithTileGrid(_ cards: [PluginSupervisor.RenderedPluginCard], to container: NSStackView) {
        var idx = 0
        while idx < cards.count {
            let current = cards[idx]
            if current.spec.resolvedTileSize == .small {
                let leftView = buildDeclarativePluginCard(current)
                if idx + 1 < cards.count && cards[idx + 1].spec.resolvedTileSize == .small {
                    let rightView = buildDeclarativePluginCard(cards[idx + 1])
                    let pair = Theme.row([leftView, rightView], spacing: 6)
                    pair.distribution = .fillEqually
                    pair.alignment = .top
                    container.addArrangedSubview(pair)
                    pair.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
                    idx += 2
                } else {
                    let spacer = NSView()
                    let pair = Theme.row([leftView, spacer], spacing: 6)
                    pair.distribution = .fillEqually
                    pair.alignment = .top
                    container.addArrangedSubview(pair)
                    pair.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
                    idx += 1
                }
            } else {
                let cardView = buildDeclarativePluginCard(current)
                container.addArrangedSubview(cardView)
                cardView.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
                idx += 1
            }
        }
    }

    private func toneColor(_ tone: String?) -> NSColor {
        switch tone {
        case "green": return .systemGreen
        case "orange": return .systemOrange
        case "red": return .systemRed
        case "blue": return .systemBlue
        case "secondary": return .secondaryLabelColor
        default: return .labelColor
        }
    }

    private func buildDeclarativePluginCard(_ card: PluginSupervisor.RenderedPluginCard) -> PanelSection {
        let headerIcon = Theme.icon(card.spec.symbol ?? "puzzlepiece.extension", size: 13)
        headerIcon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let titleLbl = Theme.label(card.spec.title, size: 12.5, weight: .semibold, color: .secondaryLabelColor)
        var rows: [NSView] = [Theme.row([headerIcon, titleLbl, Theme.spacer()], spacing: 6)]

        if let degraded = card.degradedNote, !degraded.isEmpty {
            let warn = Theme.label(degraded, size: 11.5, color: .systemOrange)
            warn.maximumNumberOfLines = 2
            rows.append(warn)
        }

        for item in card.spec.items.prefix(12) {
            let iconName = item.symbol ?? "circle.fill"
            switch item.kind {
            case "metric":
                let icon = Theme.icon(iconName, size: 13)
                icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
                let val = Theme.label(item.value ?? "—", size: 12.5, weight: .medium, color: toneColor(item.tone))
                val.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
                val.alignment = .right
                rows.append(Theme.row([icon, Theme.label(item.title ?? "", size: 13), Theme.spacer(), val], spacing: 6))

            case "toggle":
                let sw = NSSwitch()
                sw.state = (item.boolValue == true) ? .on : .off
                sw.target = self
                sw.action = #selector(handlePluginToggle(_:))
                if let aid = item.id {
                    pluginActionBindings[ObjectIdentifier(sw)] = (card.pluginId, aid)
                }
                let icon = Theme.icon(iconName, size: 13)
                icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
                let top = Theme.row([icon, Theme.label(item.title ?? "", size: 13, weight: .medium), Theme.spacer(), sw], spacing: 6)
                if let sub = item.subtitle, !sub.isEmpty {
                    let subLbl = Theme.label(sub, size: 11.5, color: .secondaryLabelColor)
                    subLbl.maximumNumberOfLines = 2
                    let wrap = NSStackView(views: [subLbl])
                    wrap.orientation = .horizontal
                    wrap.edgeInsets = NSEdgeInsets(top: 0, left: 26, bottom: 0, right: 0)
                    let box = NSStackView(views: [top, wrap])
                    box.orientation = .vertical; box.alignment = .leading; box.spacing = 3
                    top.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
                    wrap.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
                    rows.append(box)
                } else {
                    rows.append(top)
                }

            case "segmented":
                let opts = Array((item.options ?? []).prefix(5))
                if !opts.isEmpty {
                    let seg = NSSegmentedControl(labels: opts, trackingMode: .selectOne, target: self, action: #selector(handlePluginSegmented(_:)))
                    seg.selectedSegment = max(0, min(opts.count - 1, item.intValue ?? 0))
                    if let aid = item.id {
                        pluginActionBindings[ObjectIdentifier(seg)] = (card.pluginId, aid)
                    }
                    rows.append(controlRow(item.title ?? "", symbol: iconName, control: seg, action: #selector(handlePluginSegmented(_:))))
                }

            case "button":
                let icon = Theme.icon(iconName, size: 13)
                icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
                let btn = NSButton(title: item.buttonTitle ?? "执行", target: self, action: #selector(handlePluginButton(_:)))
                btn.bezelStyle = .rounded
                btn.controlSize = .small
                if let aid = item.id {
                    pluginActionBindings[ObjectIdentifier(btn)] = (card.pluginId, aid)
                }
                rows.append(Theme.row([icon, Theme.label(item.title ?? "", size: 13), Theme.spacer(), btn], spacing: 6))

            case "slider":
                let minV = item.minValue ?? 0.0
                let maxV = max(minV + 0.01, item.maxValue ?? 1.0)
                let curV = min(maxV, max(minV, item.doubleValue ?? minV))
                let slider = NSSlider(value: curV, minValue: minV, maxValue: maxV, target: self, action: #selector(handlePluginSlider(_:)))
                slider.isContinuous = false
                if let aid = item.id {
                    pluginActionBindings[ObjectIdentifier(slider)] = (card.pluginId, aid)
                }
                let valText = item.value ?? String(format: "%.0f%%", (curV - minV) / (maxV - minV) * 100.0)
                let valLbl = Theme.label(valText, size: 11.5, weight: .medium, color: .secondaryLabelColor)
                let top = Theme.row([Theme.icon(iconName, size: 13), Theme.label(item.title ?? "", size: 12.5), Theme.spacer(), valLbl], spacing: 6)
                let wrap = NSStackView(views: [top, slider])
                wrap.orientation = .vertical; wrap.alignment = .leading; wrap.spacing = 4
                top.widthAnchor.constraint(equalTo: wrap.widthAnchor).isActive = true
                slider.widthAnchor.constraint(equalTo: wrap.widthAnchor).isActive = true
                rows.append(wrap)

            case "ring":
                let minV = item.minValue ?? 0.0
                let maxV = max(minV + 0.0001, item.maxValue ?? 1.0)
                let rawV = item.doubleValue ?? 0.0
                let progress = min(1.0, max(0.0, (rawV - minV) / (maxV - minV)))
                let ring = PluginRingGaugeView()
                ring.progress = progress
                ring.tint = toneColor(item.tone ?? "blue")
                let valLbl = Theme.label(item.value ?? "\(Int(round(progress * 100)))%", size: 12.5, weight: .semibold, color: toneColor(item.tone))
                valLbl.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
                rows.append(Theme.row([ring, Theme.label(item.title ?? "", size: 12.5), Theme.spacer(), valLbl], spacing: 8))

            case "sparkline":
                let spark = PluginSparklineView()
                spark.values = Array((item.series ?? []).filter(\.isFinite).prefix(32))
                spark.tint = toneColor(item.tone ?? "blue")
                let valLbl = Theme.label(item.value ?? "", size: 11.5, weight: .medium, color: toneColor(item.tone ?? "secondary"))
                let top = Theme.row([Theme.icon(iconName, size: 13), Theme.label(item.title ?? "", size: 12.5), Theme.spacer(), valLbl], spacing: 6)
                let wrap = NSStackView(views: [top, spark])
                wrap.orientation = .vertical; wrap.alignment = .leading; wrap.spacing = 4
                top.widthAnchor.constraint(equalTo: wrap.widthAnchor).isActive = true
                spark.widthAnchor.constraint(equalTo: wrap.widthAnchor).isActive = true
                rows.append(wrap)

            case "grid":
                let btns = Array((item.gridButtons ?? []).prefix(8))
                var idx = 0
                let gridStack = NSStackView()
                gridStack.orientation = .vertical; gridStack.alignment = .leading; gridStack.spacing = 4
                while idx < btns.count {
                    func makeGridBtn(_ spec: EldenPluginGridButton) -> NSButton {
                        let b = NSButton(title: spec.title, target: self, action: #selector(handlePluginButton(_:)))
                        b.bezelStyle = .rounded; b.controlSize = .small
                        if let sym = spec.symbol, !sym.isEmpty {
                            b.image = Theme.symbol(sym, size: 11)
                            b.imagePosition = .imageLeading
                        }
                        if spec.active == true { b.contentTintColor = toneColor(spec.tone ?? "blue") }
                        pluginActionBindings[ObjectIdentifier(b)] = (card.pluginId, spec.id)
                        return b
                    }
                    let left = makeGridBtn(btns[idx])
                    if idx + 1 < btns.count {
                        let right = makeGridBtn(btns[idx + 1])
                        let row = Theme.row([left, right], spacing: 6)
                        row.distribution = .fillEqually
                        gridStack.addArrangedSubview(row)
                        row.widthAnchor.constraint(equalTo: gridStack.widthAnchor).isActive = true
                        idx += 2
                    } else {
                        let row = Theme.row([left], spacing: 6)
                        gridStack.addArrangedSubview(row)
                        row.widthAnchor.constraint(equalTo: gridStack.widthAnchor).isActive = true
                        idx += 1
                    }
                }
                rows.append(gridStack)

            default: // "note"
                let note = Theme.label(item.title ?? item.subtitle ?? "", size: 11.5, color: toneColor(item.tone ?? "secondary"))
                note.maximumNumberOfLines = 2
                note.lineBreakMode = .byWordWrapping
                rows.append(note)
            }
        }
        return PanelSection(rows: rows, spacing: 8)
    }

    @objc private func handlePluginToggle(_ sender: NSSwitch) {
        guard let b = pluginActionBindings[ObjectIdentifier(sender)] else { return }
        PluginSupervisor.shared.dispatchUIAction(pluginId: b.pluginId, actionId: b.actionId, value: sender.state == .on)
    }

    @objc private func handlePluginSegmented(_ sender: NSSegmentedControl) {
        guard let b = pluginActionBindings[ObjectIdentifier(sender)] else { return }
        PluginSupervisor.shared.dispatchUIAction(pluginId: b.pluginId, actionId: b.actionId, value: sender.selectedSegment)
    }

    @objc private func handlePluginButton(_ sender: NSButton) {
        guard let b = pluginActionBindings[ObjectIdentifier(sender)] else { return }
        PluginSupervisor.shared.dispatchUIAction(pluginId: b.pluginId, actionId: b.actionId, value: true)
    }

    @objc private func handlePluginSlider(_ sender: NSSlider) {
        guard let b = pluginActionBindings[ObjectIdentifier(sender)] else { return }
        PluginSupervisor.shared.dispatchUIAction(pluginId: b.pluginId, actionId: b.actionId, value: sender.doubleValue)
    }

    @objc private func centerThemePopupChanged(_ sender: NSPopUpButton) {
        guard let id = sender.selectedItem?.representedObject as? String else { return }
        CenterOverlayPackRegistry.saveActiveCenterTheme(id)
        reloadPopoverLayout()
    }

    @objc private func overlayThemePopupChanged(_ sender: NSPopUpButton) {
        guard let id = sender.selectedItem?.representedObject as? String else { return }
        CenterOverlayPackRegistry.saveActiveOverlayTheme(id)
    }

    @objc private func toggleBuiltinWidget(_ sender: NSSwitch) {
        guard let id = sender.identifier?.rawValue else { return }
        var enabled = CenterOverlayPackRegistry.resolvedEnabledWidgets()
        if sender.state == .on {
            if !enabled.contains(id) { enabled.append(id) }
        } else {
            guard enabled.count > 1 || !enabled.contains(id) else {
                sender.state = .on
                return
            }
            enabled.removeAll { $0 == id }
        }
        _ = CenterOverlayPackRegistry.saveEnabledWidgets(enabled)
        reloadPopoverLayout()
        refreshAppearancePage(with: lastSnapshot)
    }

    @objc private func moveBuiltinWidget(_ sender: NSButton) {
        let raw = sender.tag
        let idx = abs(raw) - 1
        let delta = raw < 0 ? -1 : 1
        let next = idx + delta
        guard orderedWidgetIds.indices.contains(idx), orderedWidgetIds.indices.contains(next) else { return }
        let enabledSet = Set(CenterOverlayPackRegistry.resolvedEnabledWidgets())
        orderedWidgetIds.swapAt(idx, next)
        let savedOrder = orderedWidgetIds.filter { enabledSet.contains($0) }
        if !savedOrder.isEmpty {
            _ = CenterOverlayPackRegistry.saveEnabledWidgets(savedOrder)
        }
        reloadPopoverLayout()
        refreshAppearancePage(with: lastSnapshot)
    }

    private func refreshV2ThemeAndWidgetControls() {
        let safeOn = SlotManager.shared.isSafeModeActive
        safeModeSwitch.state = safeOn ? .on : .off

        let cThemes = CenterOverlayPackRegistry.loadCenterThemes(safeMode: safeOn)
        let activeCenterId = CenterOverlayPackRegistry.activeCenterTheme().id
        centerThemePopup.removeAllItems()
        for t in cThemes {
            let label = t.source == .builtin ? t.spec.name : "\(t.spec.name)（扩展）"
            centerThemePopup.addItem(withTitle: label)
            centerThemePopup.lastItem?.representedObject = t.id
            if t.id == activeCenterId { centerThemePopup.select(centerThemePopup.lastItem) }
        }

        let oThemes = CenterOverlayPackRegistry.loadOverlayThemes(safeMode: safeOn)
        let activeOverlayId = CenterOverlayPackRegistry.activeOverlayTheme().id
        overlayThemePopup.removeAllItems()
        for t in oThemes {
            let label = t.source == .builtin ? t.spec.name : "\(t.spec.name)（扩展）"
            overlayThemePopup.addItem(withTitle: label)
            overlayThemePopup.lastItem?.representedObject = t.id
            if t.id == activeOverlayId { overlayThemePopup.select(overlayThemePopup.lastItem) }
        }

        let enabled = CenterOverlayPackRegistry.resolvedEnabledWidgets()
        let enabledSet = Set(enabled)
        let remaining = CenterWidgetCatalog.all.map(\.id).filter { !enabledSet.contains($0) }
        orderedWidgetIds = enabled + remaining
        let descMap = Dictionary(uniqueKeysWithValues: CenterWidgetCatalog.all.map { ($0.id, $0) })

        for v in widgetRowsStack.arrangedSubviews {
            widgetRowsStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        widgetToggles.removeAll()
        for (i, wid) in orderedWidgetIds.enumerated() {
            guard let desc = descMap[wid] else { continue }
            let icon = Theme.icon(desc.symbol, size: 12)
            icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
            let lbl = Theme.label(desc.title, size: 12)
            let sw = NSSwitch()
            sw.controlSize = .mini
            sw.identifier = NSUserInterfaceItemIdentifier(wid)
            sw.state = enabledSet.contains(wid) ? .on : .off
            sw.isEnabled = enabledSet.count > 1 || !enabledSet.contains(wid)
            sw.target = self
            sw.action = #selector(toggleBuiltinWidget(_:))
            widgetToggles[wid] = sw
            let up = NSButton(title: "", target: self, action: #selector(moveBuiltinWidget(_:)))
            up.image = Theme.symbol("chevron.up", size: 9); up.bezelStyle = .inline; up.isBordered = false
            up.tag = -(i + 1); up.isEnabled = (i > 0)
            let down = NSButton(title: "", target: self, action: #selector(moveBuiltinWidget(_:)))
            down.image = Theme.symbol("chevron.down", size: 9); down.bezelStyle = .inline; down.isBordered = false
            down.tag = i + 1; down.isEnabled = (i + 1 < orderedWidgetIds.count)
            let r = Theme.row([icon, lbl, Theme.spacer(), up, down, sw], spacing: 5)
            widgetRowsStack.addArrangedSubview(r)
            r.widthAnchor.constraint(equalTo: widgetRowsStack.widthAnchor).isActive = true
        }
    }

    @objc private func handlePluginFaultRestart(_ sender: NSButton) {
        guard let b = pluginActionBindings[ObjectIdentifier(sender)] else { return }
        PluginSupervisor.shared.resetFaultAndRestart(pluginId: b.pluginId)
    }

    @objc private func handlePluginPanelOpen(_ sender: NSButton) {
        guard let b = pluginActionBindings[ObjectIdentifier(sender)] else { return }
        if b.actionId == "__panel_subpage__" {
            showPage(.pluginDetail(b.pluginId))
        } else {
            dismiss?()
            PluginSupervisor.shared.openPluginPanel(pluginId: b.pluginId)
        }
    }

    func applyPluginSystemControl(_ req: EldenPluginSystemControlRequest) -> Result<Void, EldenPluginSystemControlGate.GateError> {
        switch req {
        case .torchSet(let level):
            let maMap = [0, 80, 220, 450]
            let ma = maMap[max(0, min(maMap.count - 1, level))]
            guard IOKitReader.setProperty(ofClass: "Sm8750Torch", key: "sm8750-torch-set", value: NSNumber(value: ma)) else {
                return .failure(.init(code: "torch_unavailable"))
            }
        case .refreshSet(let mode):
            var dict = loadRefreshConfigDict()
            dict["mode"] = mode
            guard saveRefreshConfigDict(dict) else {
                return .failure(.init(code: "refresh_config_write_failed"))
            }
            let daily = (dict["daily_hz"] as? Int) ?? 120
            DisplayRefreshSync.syncIfNeeded(configMode: mode, dailyHz: daily, userInitiated: true, persist: true)
            syncRefreshControlsFromDisk()
        case .performanceSet(let profile):
            var dict = loadRefreshConfigDict()
            dict["power_profile"] = profile
            guard saveRefreshConfigDict(dict) else {
                return .failure(.init(code: "performance_config_write_failed"))
            }
            syncRefreshControlsFromDisk()
        case .keyboardToggle:
            HelperSupervisor.shared.toggleKeyboard()
        case .keyboardShow:
            HelperSupervisor.shared.startManagedKeyboardIfEligible(show: true)
        case .keyboardHide:
            let activeId = PluginSupervisor.shared.activeSlotProviderId(for: .slotKeyboard)
            if activeId != EldenPluginSlot.slotKeyboard.defaultBuiltinId {
                _ = PluginSupervisor.shared.dispatchSlotEvent(slot: .slotKeyboard, event: "slot.keyboard.hide")
            }
            DistributedNotificationCenter.default().postNotificationName(
                NSNotification.Name("org.elden.EldenKeyboard.hide"), object: nil, userInfo: nil, deliverImmediately: true
            )
        case .trackpadToggle:
            guard !DesktopController.shared.ownsPointer else {
                return .failure(.init(code: "trackpad_owned_by_desktop"))
            }
            if HelperSupervisor.shared.isPadRunning {
                HelperSupervisor.shared.stopPad()
            } else {
                _ = HelperSupervisor.shared.startPad()
            }
        case .rotationLock(let locked):
            CFPreferencesSetAppValue("Locked" as CFString, locked as CFBoolean, "org.erhai.sm8750-rotated" as CFString)
            CFPreferencesAppSynchronize("org.erhai.sm8750-rotated" as CFString)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/notifyutil")
            p.arguments = ["-p", "org.erhai.sm8750-rotated.prefs"]
            try? p.run()
        case .brightnessSet(let level):
            guard Self.setMainDisplayBrightness(Float(level)) else {
                return .failure(.init(code: "brightness_unavailable"))
            }
        case .volumeSet(let level):
            guard Self.setDefaultOutputVolume(Float(level)) else {
                return .failure(.init(code: "audio_unavailable"))
            }
        case .volumeMute(let muted):
            guard Self.setDefaultOutputMuted(muted) else {
                return .failure(.init(code: "audio_unavailable"))
            }
        case .wifiLowLatencySet(let mode):
            var dict = loadRefreshConfigDict()
            dict["wifi_low_latency_mode"] = mode
            dict["wifi_low_latency"] = (mode == "on")
            guard saveRefreshConfigDict(dict) else {
                return .failure(.init(code: "wifi_config_write_failed"))
            }
            savedWifiLowLatencyMode = mode
            syncRefreshControlsFromDisk()
        case .sleepSaveSet(let enabled):
            guard SleepPreferences.shared.report != nil else {
                return .failure(.init(code: "sleep_service_unavailable"))
            }
            SleepPreferences.shared.change { $0.darkLowPowerMode = enabled }
        case .screenLock:
            dismiss?()
            EldenLockManager.shared.lockScreenNow()
        case .systemSleep:
            guard SleepPreferences.shared.report != nil else {
                return .failure(.init(code: "sleep_service_unavailable"))
            }
            stopAlwaysOn()
            dismiss?()
            SleepPreferences.shared.change { $0.displayRequest = Date().timeIntervalSince1970 }
        case .bootSwitchPrompt:
            onRequestShowBootSwitch?()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
        return .success(())
    }

    private static func setMainDisplayBrightness(_ level: Float) -> Bool {
        let clamped = max(0.0, min(1.0, level))
        guard let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY) else {
            return false
        }
        defer { dlclose(handle) }
        guard let sym = dlsym(handle, "DisplayServicesSetBrightness") else {
            return false
        }
        typealias Fn = @convention(c) (CGDirectDisplayID, Float) -> Int32
        let fn = unsafeBitCast(sym, to: Fn.self)
        return fn(CGMainDisplayID(), clamped) == 0
    }

    private static func defaultOutputAudioDevice() -> AudioDeviceID? {
        var deviceId = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceId
        )
        guard status == noErr, deviceId != kAudioObjectUnknown else { return nil }
        return deviceId
    }

    private static func setDefaultOutputVolume(_ level: Float) -> Bool {
        guard let dev = defaultOutputAudioDevice() else { return false }
        var vol = max(0.0, min(1.0, level))
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(
            dev, &addr, 0, nil, UInt32(MemoryLayout<Float>.size), &vol
        )
        return status == noErr
    }

    private static func setDefaultOutputMuted(_ muted: Bool) -> Bool {
        guard let dev = defaultOutputAudioDevice() else { return false }
        var val: UInt32 = muted ? 1 : 0
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(
            dev, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &val
        )
        return status == noErr
    }

    private func refreshAppearancePage(with s: EldenSnapshot) {
        if let prefs = preferencesProvider?() {
            barPreviewLabel.attributedStringValue = prefs.layout.title(s)
            for (i, kind) in prefs.layout.order.enumerated() where i < barFieldLabels.count {
                barFieldLabels[i].stringValue = kind.label
                barFieldValues[i].stringValue = kind.value(s)
                barFieldToggles[i].state = prefs.layout.enabled.contains(kind) ? .on : .off
                barFieldToggles[i].isEnabled = prefs.layout.enabled.count > 1 || !prefs.layout.enabled.contains(kind)
            }
        }
        StatusPreferences.refreshQuickWake(quickWakeSwitch, note: quickWakeNote)
        let layout = EldenPopoverLayout.load()
        switch layout.parsedDensity {
        case .auto: layoutDensitySeg.selectedSegment = 0
        case .compact: layoutDensitySeg.selectedSegment = 1
        case .comfortable: layoutDensitySeg.selectedSegment = 2
        }
        navColumnsSeg.selectedSegment = (layout.resolvedNavColumns == 1) ? 1 : 0
        let axOk = AXIsProcessTrusted()
        axStatusLabel.stringValue = axOk ? "已授权" : "未授权"
        axStatusLabel.textColor = axOk ? .systemGreen : .systemOrange
        axGrantBtn.title = axOk ? "查看" : "去授权"
        let daemonOk = (SleepPreferences.shared.report != nil)
        daemonStatusLabel.stringValue = daemonOk ? "运行中" : "未运行"
        daemonStatusLabel.textColor = daemonOk ? .systemGreen : .systemOrange
        daemonGrantBtn.isHidden = daemonOk
        if let idx = UpdateSource.allCases.firstIndex(of: UpdateSource.selected) {
            updateSourcePopup.selectItem(at: idx)
        }
        checkUpdateBtn.title = SystemUpdate.checking ? "正在检查更新…" : "检查系统更新…"
        checkUpdateBtn.isEnabled = !SystemUpdate.checking
        refreshV2ThemeAndWidgetControls()
    }

    @objc private func openKeyboardAccessibilityGuide() {
        dismiss?()
        let ownerName = HelperSupervisor.shared.kbdWorkerURL != nil ? PermissionGuide.hostAppName : "EldenKeyboard"
        DispatchQueue.main.async {
            PermissionGuide.showAccessibilityGuide(feature: "点击输入框自动弹出键盘", appName: ownerName)
        }
    }

    @objc private func openStatusAccessibilityGuide() {
        dismiss?()
        DispatchQueue.main.async {
            PermissionGuide.openAccessibility(promptSystemDialog: !AXIsProcessTrusted())
        }
    }

    @objc private func openDaemonLoginItemsGuide() {
        dismiss?()
        DispatchQueue.main.async {
            PermissionGuide.showSleepServiceGuide()
        }
    }

    @objc private func restoreBarDefaults() {
        preferencesProvider?()?.resetLayout()
        refreshAppearancePage(with: lastSnapshot)
    }
    @objc private func toggleBarFieldInline(_ sender: NSSwitch) {
        preferencesProvider?()?.setFieldEnabled(at: sender.tag, enabled: sender.state == .on)
        refreshAppearancePage(with: lastSnapshot)
    }
    @objc private func moveBarFieldUp(_ sender: NSButton) {
        preferencesProvider?()?.moveField(at: sender.tag, delta: -1)
        refreshAppearancePage(with: lastSnapshot)
    }
    @objc private func moveBarFieldDown(_ sender: NSButton) {
        preferencesProvider?()?.moveField(at: sender.tag, delta: 1)
        refreshAppearancePage(with: lastSnapshot)
    }
    @objc private func quickWakeChanged(_ sender: NSSwitch) {
        UserDefaults.standard.set(sender.state == .on, forKey: "QuickWake")
    }
    @objc private func updateSourcePopupChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let src = UpdateSource(rawValue: raw) else { return }
        UpdateSource.selected = src
    }
    @objc private func openSelfUpdate() {
        dismiss?()
        SystemUpdate.check()
    }

    // MARK: - Boot Switch & Sleep Actions

    private func updateBootSwitchSection() {
        let state = BootSwitchBackend.readState()
        bootSwitchState = state
        bootSwitchNavRow.isHidden = !state.available
        rebuildNavGrid()
        guard state.available else { return }
        bootSwitchAndroidTile.isHidden = !state.haveAndroid
        bootSwitchLinuxTile.isHidden = !state.haveLinux
        bootSwitchMenuTile.isHidden = false
        bootSwitchAndroidTile.isToggled = (state.pendingNext == .android)
        bootSwitchLinuxTile.isToggled = (state.pendingNext == .linux)
        bootSwitchMenuTile.isToggled = (state.pendingNext == .menu)
        bootSwitchCancelBtn.isHidden = (state.pendingNext == nil)
        bootSwitchNote.stringValue = state.summaryNote
        bootSwitchNote.textColor = (state.pendingNext != nil) ? .systemOrange : .secondaryLabelColor
        if let pending = state.pendingNext {
            bootSwitchNavRow.detailText = "下次：\(pending.descriptionText)"
            bootSwitchNavRow.detailColor = .systemOrange
        } else {
            var targets: [String] = []
            if state.haveAndroid { targets.append("Android") }
            if state.haveLinux { targets.append("Linux") }
            bootSwitchNavRow.detailText = targets.isEmpty ? "启动菜单" : targets.joined(separator: " / ")
            bootSwitchNavRow.detailColor = .secondaryLabelColor
        }
    }

    @objc private func switchBootTarget(_ sender: NSButton) {
        let target: BootSwitchTarget
        switch sender.tag {
        case 1: target = .android
        case 2: target = .linux
        case 3: target = .menu
        default: return
        }
        guard bootSwitchState.canRequest(target) else { return }
        let ok = BootSwitchBackend.requestNext(target)
        updateBootSwitchSection()
        resizePanel()
        guard ok else {
            let err = NSAlert()
            err.alertStyle = .warning
            err.messageText = "无法写入多系统切换请求"
            err.informativeText = "ErhaiBootMailbox 拒绝了本次请求，请确认系统已通过 Stage 0 多系统引导启动。"
            err.runModal()
            return
        }
        dismiss?()
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "下次重启将进入 \(target.descriptionText)"
        alert.informativeText = "已写入一次性的启动切换标记。立即重启将打开系统重启确认窗口，未保存的工作不会被强行关闭。"
        alert.addButton(withTitle: "立即重启")
        alert.addButton(withTitle: "稍后重启")
        alert.addButton(withTitle: "取消切换")
        let resp = alert.runModal()
        if resp == .alertFirstButtonReturn {
            do {
                try PowerHold.dialog(kAEShowRestartDialog).sendEvent(options: [.noReply], timeout: 2)
            } catch {
                let fallback = NSAlert(error: error)
                fallback.messageText = "无法打开系统重启窗口"
                fallback.informativeText = "切换标记已保留，请通过左上角苹果菜单点击“重新启动”。"
                fallback.runModal()
            }
        } else if resp == .alertThirdButtonReturn {
            BootSwitchBackend.requestNext(.none)
            updateBootSwitchSection()
        }
    }

    @objc private func cancelPendingBootSwitch() {
        BootSwitchBackend.requestNext(.none)
        updateBootSwitchSection()
        resizePanel()
    }

    @objc private func toggleRunning() {
        guard SleepPreferences.shared.report != nil else {
            dismiss?()
            DispatchQueue.main.async { PermissionGuide.showSleepServiceGuide() }
            return
        }
        if SleepPreferences.shared.report?.saving == true {
            NSSound.beep()
            return
        }
        SleepPreferences.shared.change { $0.keepRunning.toggle() }
        updateSleepShortcuts()
    }

    @objc private func blankNow() {
        guard SleepPreferences.shared.report != nil else {
            dismiss?()
            DispatchQueue.main.async { PermissionGuide.showSleepServiceGuide() }
            return
        }
        stopAlwaysOn()
        dismiss?()
        SleepPreferences.shared.change { $0.displayRequest = Date().timeIntervalSince1970 }
    }

    @objc private func showSleepSettings() { showPage(.displaySleep) }

    @objc private func openSleepActionMenu(_ sender: NSButton) {
        guard SleepPreferences.shared.report != nil else {
            dismiss?()
            DispatchQueue.main.async { PermissionGuide.showSleepServiceGuide() }
            return
        }
        let menu = NSMenu()
        let blankItem = menu.addItem(withTitle: "立即熄灭屏幕", action: #selector(blankNow), keyEquivalent: "")
        blankItem.target = self
        menu.addItem(.separator())
        let docked = SleepPreferences.shared.report?.docked == true
        if docked {
            menu.addItem(withTitle: "使用扩展坞时仅支持熄屏", action: nil, keyEquivalent: "")
        } else {
            for (minutes, title) in [(0, "立即休眠"), (15, "15 分钟后休眠"), (30, "30 分钟后休眠"),
                                     (60, "1 小时后休眠"), (120, "2 小时后休眠")] {
                let item = menu.addItem(withTitle: title, action: #selector(setTimer(_:)), keyEquivalent: "")
                item.target = self
                item.tag = minutes
            }
        }
        if let time = SleepPreferences.shared.timerLabel {
            menu.addItem(.separator())
            let item = menu.addItem(withTitle: "取消 \(time) 休眠", action: #selector(setTimer(_:)), keyEquivalent: "")
            item.tag = -1
            item.target = self
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY), in: sender)
    }

    @objc private func setTimer(_ sender: NSMenuItem) {
        let minutes = sender.tag
        if minutes == 0 { stopAlwaysOn() }
        SleepPreferences.shared.change {
            $0.sleepAt = minutes < 0 ? nil : Date().timeIntervalSince1970 + Double(minutes * 60)
        }
        if minutes == 0 { dismiss?() }
        updateSleepShortcuts()
    }

    private func updateSleepShortcuts() {
        let prefs = SleepPreferences.shared
        let report = prefs.report
        keepTile.isToggled = prefs.settings.keepRunning && report != nil && report?.saving != true
        keepTile.setCaption(
            (prefs.settings.keepAliveMode == .pluggedOnly && report?.saving != true) ? "插电保活" : "息屏保活"
        )
        if report == nil {
            keepTile.toolTip = "后台电源服务未运行，点击查看开启引导"
            sleepMenuTile.toolTip = "后台电源服务未运行，点击查看开启引导"
        } else {
            if report?.saving == true {
                keepTile.toolTip = "电量 ≤10%，息屏保活已暂停"
            } else {
                switch prefs.settings.keepAliveMode {
                case .pluggedOnly: keepTile.toolTip = "仅插电时息屏保活（拔电允许深睡），点击关闭"
                case .always: keepTile.toolTip = "始终息屏保活（插电与电池均不深睡），点击关闭"
                case .off: keepTile.toolTip = "点击开启息屏保活（锁屏息屏后保持运行不断网）"
                }
            }
            sleepMenuTile.toolTip = prefs.timerLabel.map { "已预约 \($0) 休眠，点击调整或熄屏" } ?? "立即熄屏或设置定时休眠"
        }
        sleepMenuTile.isToggled = prefs.timerLabel != nil
        // Keep clickable when report == nil so tapping triggers the guided recovery dialog instead of dead-greying out.
        keepTile.isEnabled = (report?.saving != true)
        sleepMenuTile.isEnabled = true
        caffeinateTile.isEnabled = report?.saving != true
        displaySleepNavRow.detailText = prefs.timerLabel.map { "\($0) 休眠" } ?? prefs.status
        displaySleepNavRow.detailColor = (report == nil) ? .systemOrange
            : (prefs.timerLabel != nil ? .controlAccentColor : .secondaryLabelColor)
    }

    func prepareToShow(from button: NSStatusBarButton) {
        anchorButton = button
        applyPopoverLayout(EldenPopoverLayout.load())
        showPage(.home, animated: false)
        update(with: EldenSnapshot.collect())
        stack.scroll(.zero)
    }

    private func resizePanel() {
        let content = stack.fittingSize
        let fixedWidth = popoverLayout.resolvedWidth
        let targetStackSize = NSSize(width: fixedWidth, height: content.height)
        if stack.frame.size != targetStackSize { stack.setFrameSize(targetStackSize) }
        var size = targetStackSize
        if let screen = anchorButton?.window?.screen ?? view.window?.screen ?? NSScreen.main {
            // Leave room for the popover arrow and margins below the menu bar.
            size.height = min(content.height, max(1, screen.visibleFrame.height - 32))
        }
        let needsScroll = content.height > size.height + 1
        scroll.hasVerticalScroller = needsScroll
        scroll.verticalScrollElasticity = needsScroll ? .automatic : .none
        if preferredContentSize != size {
            preferredContentSize = size
            if view.window == nil { view.setFrameSize(size) }
        }
    }

    // MARK: - Refresh Config Persistence (non-atomic write for sticky /Users/Shared)

    private func loadRefreshConfigDict() -> [String: Any] {
        if let data = try? Data(contentsOf: URL(fileURLWithPath: refreshConfigPath)),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return dict
        }
        return [
            "mode": "auto",
            "daily_hz": 120,
            "idle_drop": true,
            "idle_sec": 4.0,
            "battery_idle_sec": 2.5,
            "game_hz": 165,
            "low_power_hz": 60,
            "thermal_cap": true,
            "battery_smart": true,
            "wifi_low_latency": false,
            "wifi_low_latency_mode": "auto",
            "game_apps": [
                "steam", "moonlight", "dolphin", "ppsspp", "retroarch", "pcsx2",
                "crossover", "whisky", "minecraft", "genshin", "starrail", "wuthering",
                "ryujinx", "citra", "openemu", "geforcenow", "parsec", "chiaki", "rpcs3",
                "xcode", "blender", "unity"
            ]
        ]
    }

    @discardableResult
    private func saveRefreshConfigDict(_ dict: [String: Any]) -> Bool {
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) {
            // Non-atomic direct write avoids sticky /Users/Shared rename EPERM (Pitfall #29)
            do { try data.write(to: URL(fileURLWithPath: refreshConfigPath)); return true }
            catch { return false }
        }
        return false
    }

    @objc private func changePowerProfile(_ sender: NSSegmentedControl) {
        let idx = sender.selectedSegment
        guard profileCodes.indices.contains(idx) else { return }
        var dict = loadRefreshConfigDict()
        dict["power_profile"] = profileCodes[idx]
        guard saveRefreshConfigDict(dict) else {
            syncRefreshControlsFromDisk()
            profileNote.stringValue = "保存失败，请检查配置文件权限"
            return
        }
        profileNote.stringValue = "正在切换…"
        DispatchQueue.main.asyncAfter(deadline:.now()+1.1) { [weak self] in
            self?.update(with:EldenSnapshot.collect())
        }
    }

    private func syncRefreshControlsFromDisk() {
        let dict = loadRefreshConfigDict()
        profileSeg.selectedSegment = profileCodes.firstIndex(of:dict["power_profile"] as? String ?? "balanced") ?? 1
        let mode = (dict["mode"] as? String) ?? "auto"
        refreshSelector.selectedSegment = RefreshSelector.modes.firstIndex(of: mode) ?? 0
        refreshDetailBtn.isHidden = (refreshSelector.selectedSegment != 0)
        let daily = (dict["daily_hz"] as? Int) ?? 120
        dailySeg.selectedSegment = (daily == 90) ? 0 : 1
        idleDrop.state = ((dict["idle_drop"] as? Bool) ?? true) ? .on : .off
        thermalCap.state = ((dict["thermal_cap"] as? Bool) ?? true) ? .on : .off
        batterySmart.state = ((dict["battery_smart"] as? Bool) ?? true) ? .on : .off

        let rawWifiMode = (dict["wifi_low_latency_mode"] as? String)
            ?? (((dict["wifi_low_latency"] as? Bool) == true) ? "on" : "auto")
        let wifiMode = wifiModeCodes.contains(rawWifiMode) ? rawWifiMode : "auto"
        savedWifiLowLatencyMode = wifiMode
        wifiLowLatencySeg.selectedSegment = wifiModeCodes.firstIndex(of: wifiMode) ?? 0
    }

    @objc private func changeRefreshMode(_ sender: RefreshSelector) {
        guard RefreshSelector.modes.indices.contains(sender.selectedSegment) else { return }
        let mode = RefreshSelector.modes[sender.selectedSegment]
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        var dict = loadRefreshConfigDict()
        dict["mode"] = mode
        guard saveRefreshConfigDict(dict) else {
            syncRefreshControlsFromDisk()
            resizePanel()
            return
        }
        let daily = (dict["daily_hz"] as? Int) ?? 120
        DisplayRefreshSync.syncIfNeeded(configMode: mode, dailyHz: daily, userInitiated: true, persist: true)
        refreshDetailBtn.isHidden = (mode != "auto")
        resizePanel()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
    }

    @objc private func refreshAutoOptionChanged(_ sender: Any?) {
        var dict = loadRefreshConfigDict()
        let daily = (dailySeg.selectedSegment == 0) ? 90 : 120
        dict["daily_hz"] = daily
        dict["idle_drop"] = (idleDrop.state == .on)
        dict["thermal_cap"] = (thermalCap.state == .on)
        dict["battery_smart"] = (batterySmart.state == .on)
        guard saveRefreshConfigDict(dict) else {
            syncRefreshControlsFromDisk()
            resizePanel()
            return
        }
        let mode = (dict["mode"] as? String) ?? "auto"
        DisplayRefreshSync.syncIfNeeded(configMode: mode, dailyHz: daily, userInitiated: true, persist: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
    }

    @objc private func wifiLowLatencyChanged(_ sender: NSSegmentedControl) {
        guard wifiModeCodes.indices.contains(sender.selectedSegment) else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        let mode = wifiModeCodes[sender.selectedSegment]
        var dict = loadRefreshConfigDict()
        dict["wifi_low_latency_mode"] = mode
        dict["wifi_low_latency"] = (mode == "on")
        guard saveRefreshConfigDict(dict) else {
            syncRefreshControlsFromDisk()
            return
        }
        savedWifiLowLatencyMode = mode
        updateWifiLowLatencyStatus(with: EldenSnapshot.collect())
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
    }

    @objc private func experimentalToggleChanged(_ sender: NSSwitch) {
        let key: String
        switch sender.tag {
        case 1: key = "dpu_ext_vig"
        case 2: key = "dpu_yuv"
        case 3: key = "wifi_tso"
        case 4: key = "wifi_lro"
        default: return
        }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        var dict = loadRefreshConfigDict()
        dict[key] = (sender.state == .on)
        guard saveRefreshConfigDict(dict) else {
            update(with: EldenSnapshot.collect())
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
    }

    @objc private func hdmi120Changed(_ sender: NSSwitch) {
        sender.isEnabled = false
        if !IOKitReader.setProperty(ofClass: "Sm8750Dp", key: hdmi120Key, value: sender.state == .on) {
            NSSound.beep()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
    }

    @objc private func kbAutoShowChanged(_ sender: NSSwitch) {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        KeyboardAutoShowBridge.setEnabled(sender.state == .on)
    }

    private func updateWifiLowLatencyStatus(with s: EldenSnapshot) {
        let modeText: String
        switch savedWifiLowLatencyMode {
        case "on": modeText = "始终低延迟"
        case "off": modeText = "省电优先"
        default: modeText = "自动"
        }
        if s.wifiLowLatencyOk == false {
            wifiLowLatencyNote.stringValue = "内核同步失败，后台服务正在重试。"
            wifiLowLatencyNote.textColor = .systemOrange
            wifiLowLatencyNote.toolTip = "machdep.sm8750_wifi_ps 下发失败或驱动不支持"
        } else if !s.wifiLowLatencyReason.isEmpty {
            let stateHint = (s.wifiLowLatencyDispatched == true) ? "低延迟已生效" : "当前节电中"
            wifiLowLatencyNote.stringValue = "当前：\(s.wifiLowLatencyReason)（\(stateHint)）"
            wifiLowLatencyNote.textColor = .secondaryLabelColor
            wifiLowLatencyNote.toolTip = (s.wifiLowLatencyDispatched == true)
                ? "已向内核下发 machdep.sm8750_wifi_ps=0（已下发），减少远程桌面与联机抖动并保留隔空投送"
                : "当前允许 WCN7851 节电休眠以延长续航"
        } else {
            wifiLowLatencyNote.stringValue = "模式：\(modeText)，等待后台服务同步。"
            wifiLowLatencyNote.textColor = .secondaryLabelColor
            wifiLowLatencyNote.toolTip = "自动模式在插电、性能模式或活跃流量时防卡顿，安静后自动恢复省电"
        }
    }

    private func updateAdvancedControls(with s: EldenSnapshot) {
        updateWifiLowLatencyStatus(with: s)
        let dict = loadRefreshConfigDict()

        func syncExp(_ id: String, sw: NSSwitch, note: NSTextField,
                     onDesc: String, offDesc: String, unavailableDesc: String, busyDesc: String? = nil) {
            if let st = s.experimental[id] {
                sw.isEnabled = st.available
                if !st.available {
                    sw.state = .off
                    note.stringValue = unavailableDesc
                    note.textColor = .tertiaryLabelColor
                } else {
                    sw.state = st.enabled ? .on : .off
                    if st.busy, let busyDesc {
                        note.stringValue = busyDesc
                        note.textColor = .systemOrange
                    } else if !st.ok {
                        note.stringValue = "内核切换未生效，请稍后重试。"
                        note.textColor = .systemOrange
                    } else {
                        note.stringValue = st.enabled ? onDesc : offDesc
                        note.textColor = .secondaryLabelColor
                    }
                }
            } else {
                let fallbackOn = (dict[id] as? Bool) ?? (id == "dpu_ext_vig")
                sw.isEnabled = false
                sw.state = fallbackOn ? .on : .off
                note.stringValue = unavailableDesc
                note.textColor = .tertiaryLabelColor
            }
        }

        syncExp("wifi_tso", sw: wifiTsoSwitch, note: wifiTsoNote,
                onDesc: "已开启（即时生效）：提升局域网大文件上传速率，如遇断流可关闭。",
                offDesc: "默认关闭（即时生效）：开启后可加速大文件上传。",
                unavailableDesc: "当前 Wi-Fi 驱动版本不支持此加速项。")
        syncExp("wifi_lro", sw: wifiLroSwitch, note: wifiLroNote,
                onDesc: "已开启（即时生效）：合并接收数据包提升下载速率，如遇异常可关闭。",
                offDesc: "默认关闭（即时生效）：开启后可加速大文件下载。",
                unavailableDesc: "当前 Wi-Fi 驱动版本不支持此加速项。")
        syncExp("dpu_ext_vig", sw: dpuExtVigSwitch, note: dpuExtVigNote,
                onDesc: "默认开启（重插外屏生效）：用空闲硬件通道加速外接高分屏缩放。",
                offDesc: "已回退兼容模式（重插外屏生效）：如外屏显示正常建议保持开启。",
                unavailableDesc: "当前显示驱动版本不支持此项。")
        syncExp("dpu_yuv", sw: dpuYuvSwitch, note: dpuYuvNote,
                onDesc: "已开启（即时生效）：支持高清视频色彩硬件直出，更省电。",
                offDesc: "默认关闭（即时生效）：实验性视频直出，开启后播放高清视频更省电。",
                unavailableDesc: "当前显示驱动版本不支持此项。",
                busyDesc: "正在播放硬件视频，请先暂停视频播放后再关闭。")

        let hdmiEnabled = IOKitReader.bool(IOKitReader.properties(ofClass: "Sm8750Dp"), hdmi120Key)
        hdmi120Block.isHidden = (hdmiEnabled == nil)
        if let hdmiEnabled {
            hdmi120Switch.state = hdmiEnabled ? .on : .off
            hdmi120Switch.isEnabled = true
        }

        usbMuxBlock.isHidden = !s.usbMuxAvailable
        if s.usbMuxAvailable {
            usbMuxSeg.selectedSegment = max(0, min(2, s.usbMuxPolicyCode))
            if s.usbMuxPort == 2 {
                usbMuxNote.stringValue = s.usbHostRole == "host"
                    ? "当前由短边口连接 U 盘/扩展坞，长边口可专供充电。"
                    : "当前由短边口连接电脑，长边口可独立 PD 快充。"
            } else {
                usbMuxNote.stringValue = "当前由长边口连接 U 盘/扩展坞（默认长边优先）。"
            }
        }

        kbAutoShowSwitch.state = KeyboardAutoShowBridge.isEnabled() ? .on : .off

        // Concise summary on Home navigation row
        let wifiSummary: String
        switch savedWifiLowLatencyMode {
        case "on": wifiSummary = "Wi-Fi 始终低延迟"
        case "off": wifiSummary = "Wi-Fi 省电"
        default: wifiSummary = (s.wifiLowLatencyDispatched == true) ? "Wi-Fi 自动·低延迟" : "Wi-Fi 自动"
        }
        let expOnCount = ["dpu_yuv", "wifi_tso", "wifi_lro"].filter { s.experimental[$0]?.available == true && s.experimental[$0]?.enabled == true }.count
        advancedNavRow.detailText = expOnCount > 0 ? "\(wifiSummary) · \(expOnCount) 项实验" : wifiSummary
    }

    // MARK: - Snapshot UI Update

    func update(with s: EldenSnapshot) {
        loadViewIfNeeded()
        lastSnapshot = s

        if currentPage == .advanced { npu.update() }
        uptime.stringValue = s.uptimeStr
        percent.stringValue = "\(s.percent)%"
        powerState.stringValue = s.powerState
        if s.fwChargeHeld && s.externalConnected {
            powerState.toolTip = s.fwChargeLimitPct > 0
                ? "固件/Android 充电保护（上限 \(s.fwChargeLimitPct)%）正在限制充电"
                : "固件/Android 充电保护正在暂停充电"
        } else if s.fwChargeActive && s.fwChargeLimitPct > 0 {
            powerState.toolTip = "固件/Android 充电保护已启用（上限 \(s.fwChargeLimitPct)%）"
        } else {
            powerState.toolTip = nil
        }
        power.stringValue = String(format: "%@%.1f W", s.isCharging ? "+" : "", s.activeDisplayPowerW)
        if s.lenovoIbusTotalMa > 0 && s.externalConnected {
            if s.lenovoCp1IbusMa > 0 || s.lenovoCp2IbusMa > 0 {
                power.toolTip = String(
                    format: "双电荷泵总输入 %.2f A (CP1 %.2f A + CP2 %.2f A)",
                    Double(s.lenovoIbusTotalMa) / 1000.0,
                    Double(s.lenovoCp1IbusMa) / 1000.0,
                    Double(s.lenovoCp2IbusMa) / 1000.0
                )
            } else {
                power.toolTip = String(format: "USB 总输入电流 %.2f A", Double(s.lenovoIbusTotalMa) / 1000.0)
            }
        } else {
            power.toolTip = nil
        }
        let tint: NSColor = s.isCharging
            ? NSColor(srgbRed: 0, green: 0.72, blue: 0.5, alpha: 1)
            : (s.percent <= 20 ? .systemOrange : .systemTeal)
        batteryLevel.tint = tint
        batteryLevel.percent = s.percent
        source.stringValue = s.portStatus
        source.toolTip = s.usbDevices.isEmpty ? nil : s.usbDevices.joined(separator: "\n")
        batteryTemp.stringValue = s.batteryTempC > 1 ? String(format: "电池 %.0f°C", s.batteryTempC) : ""
        health.stringValue = s.batteryHealthPct > 0 ? "健康度 \(s.batteryHealthPct)%" : ""

        let cpuWarning: NSColor? = s.cpuTempC >= 80 ? .systemRed : (s.cpuTempC >= 65 ? .systemOrange : nil)
        let bodyWarning: NSColor? = s.skinTempC >= 44 ? .systemRed : (s.skinTempC >= 39 ? .systemOrange : nil)
        cpu.update(s.cpuTempC > 0 ? String(format: "%.0f°C", s.cpuTempC) : "—", warning: cpuWarning)
        body.update(s.skinTempC > 0 ? String(format: "%.1f°C", s.skinTempC) : "—", warning: bodyWarning)
        brightness.update(String(format: "%.0f nit", s.brightnessNits))

        refreshRate.stringValue = "\(s.refreshHz) Hz"
        var refreshParts: [String] = []
        if !s.refreshReason.isEmpty { refreshParts.append(s.refreshReason) }
        if s.wsRefreshHz > 0 {
            if s.wsRefreshHz != s.refreshHz && (s.wsRefreshHz > s.refreshHz || s.wsRefreshHz % max(1, s.refreshHz) != 0) {
                refreshParts.append("系统显示 \(s.wsRefreshHz) Hz / DPU \(s.refreshHz) Hz")
            } else {
                refreshParts.append("系统显示 \(s.wsRefreshHz) Hz")
            }
        }
        if s.dpuFlips > 0 {
            let pct = Int(round(Double(s.dpuCompressedFlips) * 100.0 / Double(s.dpuFlips)))
            refreshParts.append("UBWC 5.0 压缩直出 \(pct)% (\(s.dpuCompressedFlips)/\(s.dpuFlips))")
        }
        refreshRate.toolTip = refreshParts.isEmpty ? nil : refreshParts.joined(separator: "\n")
        syncRefreshControlsFromDisk()

        profileNote.stringValue = s.powerProfile.isEmpty ? "等待功耗服务" :
            (s.powerProfile == profileCodes[profileSeg.selectedSegment] ? s.powerNote : "正在切换…")
        updateAdvancedControls(with: s)

        let desktop = DesktopController.shared
        pointerSeg.isEnabled = !desktop.ownsPointer
        pointerSeg.selectedSegment = desktop.ownsPointer ? (desktop.mode == .pad ? 1 : -1) : (HelperSupervisor.shared.isPadRunning ? 1 : 0)
        let hiddenCtrls = popoverLayout.resolvedHiddenControls
        pointerRow.isHidden = hiddenCtrls.contains("pointer")
        refreshBlock.isHidden = hiddenCtrls.contains("refresh")
        chargeRow.isHidden = hiddenCtrls.contains("charge") || !s.chargeCtrlEnabled
        if s.chargeCtrlEnabled {
            // Segment order: 0=Stock(0), 1=Limit80(2), 2=Window4060(3), 3=Bypass(1)
            let segIdx: Int = (s.chargeModeCode == 2) ? 1 : (s.chargeModeCode == 3 ? 2 : (s.chargeModeCode == 1 ? 3 : 0))
            chargeSeg.selectedSegment = segIdx
        }
        let showFwUnlock = !hiddenCtrls.contains("charge") && s.chargeCtrlEnabled && s.fwChargeActive &&
                           s.fwChargeSource == "battmgr-ctrl" && s.chargeModeCode == 0
        fwUnlockRow.isHidden = !showFwUnlock
        if showFwUnlock {
            fwUnlockLabel.stringValue = s.fwChargeLimitPct > 0
                ? "检测到固件 \(s.fwChargeLimitPct)% 充电保护"
                : "检测到固件充电保护"
        }
        torchRow.isHidden = hiddenCtrls.contains("torch") || !s.torchAvailable
        controlsCard.isHidden = pointerRow.isHidden && refreshBlock.isHidden && chargeRow.isHidden && fwUnlockRow.isHidden && torchRow.isHidden
        if s.torchAvailable {
            let tIdx: Int = (!s.torchLit || s.torchMa <= 0) ? 0 : (s.torchMa <= 140 ? 1 : (s.torchMa <= 320 ? 2 : 3))
            torchSeg.selectedSegment = tIdx
        }
        rotLockTile.isToggled = isRotationLocked()
        caffeinateTile.isToggled = (caffeinateProc?.isRunning == true)
        updatePermissionBanner()
        updateSleepShortcuts()
        updateBootSwitchSection()
        if currentPage == .displaySleep { refreshEmbeddedSleepPage() }
        if currentPage == .appearance { refreshAppearancePage(with: s) }
        resizePanel()
    }

    // MARK: - Actions

    @objc private func chargeModeChanged(_ sender: NSSegmentedControl) {
        // Segment order: 0=Stock(0), 1=Limit80(2), 2=Window4060(3), 3=Bypass(1)
        let modeMap = [0, 2, 3, 1]
        let idx = max(0, min(modeMap.count - 1, sender.selectedSegment))
        let modeCode = modeMap[idx]
        IOKitReader.setProperty(ofClass: "ErhaiPower", key: "elden-charge-mode", value: NSNumber(value: modeCode))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
        if modeCode == 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.update(with: EldenSnapshot.collect())
            }
        }
    }

    @objc private func clearFwChargeCtrl() {
        IOKitReader.setProperty(ofClass: "ErhaiPower", key: "elden-clear-fw-charge-ctrl", value: NSNumber(value: 1))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
    }

    @objc private func usbMuxChanged(_ sender: NSSegmentedControl) {
        // Segment order: 0=auto (long priority), 1=long-only, 2=short-prefer
        let idx = max(0, min(2, sender.selectedSegment))
        IOKitReader.setProperty(ofClass: "Sm8750UsbHost", key: "sm8750-usbhost-mux-set", value: NSNumber(value: idx))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
    }

    @objc private func torchLevelChanged(_ sender: NSSegmentedControl) {
        // TB322FC 2-channel 0x09 safe cap is 500 mA total: Off(0), Low(80 mA), Med(220 mA), High(450 mA)
        let maMap = [0, 80, 220, 450]
        let idx = max(0, min(maMap.count - 1, sender.selectedSegment))
        IOKitReader.setProperty(ofClass: "Sm8750Torch", key: "sm8750-torch-set", value: NSNumber(value: maMap[idx]))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
    }

    @objc private func lockScreenNow() {
        dismiss?()
        EldenLockManager.shared.lockScreenNow()
    }

    @objc private func toggleKeyboard() {
        dismiss?()
        HelperSupervisor.shared.toggleKeyboard()
    }

    private func isRotationLocked() -> Bool {
        CFPreferencesAppSynchronize("org.erhai.sm8750-rotated" as CFString)
        return CFPreferencesGetAppBooleanValue("Locked" as CFString, "org.erhai.sm8750-rotated" as CFString, nil)
    }

    @objc private func toggleRotationLock() {
        let next = !isRotationLocked()
        CFPreferencesSetAppValue("Locked" as CFString, next as CFBoolean, "org.erhai.sm8750-rotated" as CFString)
        CFPreferencesAppSynchronize("org.erhai.sm8750-rotated" as CFString)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/notifyutil")
        p.arguments = ["-p", "org.erhai.sm8750-rotated.prefs"]
        try? p.run()
        update(with: EldenSnapshot.collect())
    }

    func stopAlwaysOn() {
        if caffeinateProc?.isRunning == true { caffeinateProc?.terminate() }
        caffeinateProc = nil
    }

    func checkAlwaysOn() {
        guard caffeinateProc != nil, let report = SleepPreferences.shared.report else { return }
        if report.saving { stopAlwaysOn() }
    }

    @objc private func toggleCaffeinate() {
        if let proc = caffeinateProc, proc.isRunning {
            proc.terminate()
            caffeinateProc = nil
        } else {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
            p.arguments = ["-dimsu", "-w", String(getpid())]
            try? p.run()
            caffeinateProc = p
        }
        update(with: EldenSnapshot.collect())
    }

    @objc private func openSettings() {
        dismiss?()
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }

    @objc private func quitApp() {
        caffeinateProc?.terminate()
        NSApp.terminate(nil)
    }
}

// MARK: - EldenUnlock Safe Lock Manager (Plan A: Lock-First -> Smooth Sleep + Bug-Fixed Fallback)
//
// Invariants (TB322FC / macOS 27.3):
// 1. NEVER invoke SACSwitchToLoginWindow() while WindowServer is mid display-sleep fade
//    (screensDidSleep / willSleep / macOS T+6.15 s LWScreenLock preheat). Doing so either
//    traps WindowServer's layer=2147483646 black sleep shield on the desktop or freezes
//    FUSServer mid-switch into s2idle (waking to desktop for ~9 s before jumping to lockscreen).
// 2. Power-key prelock holds a cancellable kernel request while Aqua submits FUS.
//    OFFCONSOLE confirms the session resigned. The bridge also waits for the current
//    EldenUnlock UI to be visible before blanking or acknowledging the request.
// 3. A cancelled sleep can still finish its already-submitted switch.
// 4. Fallback (non-power-key idle sleep): tracks display sleep vs system sleep separately so
//    dark wake (didWake while display is still asleep) never consumes pendingLockAfterSleep,
//    checks CGSSessionScreenIsLocked on wake/startup to rescue native LWDefaultScreenLockUI,
//    recovers a stuck switchedForCurrentLock flag if FUS fails to resign console, and NEVER lets
//    macOS's com.apple.screenIsUnlocked preheat teardown wipe pendingLockAfterSleep.

// MARK: - EldenLockManager
private final class EldenHudCurtainWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class EldenLockManager: NSObject {
    static let shared = EldenLockManager()

    private static let reqPath = "/Users/Shared/elden-powerkey-req"
    private static let ackPath = "/Users/Shared/elden-powerkey-ack"
    private nonisolated static let sockPath = "/var/run/org.elden.unlock.sock"
    private static let notifyPrelock = "org.elden.powerkey.prelock"
    private static let notifyCancel = "org.elden.powerkey.cancel"
    private static let notifyAuthDbChanged = "org.elden.unlock.authdb.changed"

    private typealias SACVoidFn = @convention(c) () -> Void
    private static let loginHandle: UnsafeMutableRawPointer? =
        dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/A/login", RTLD_LAZY)
    private static let sacSwitchToLoginWindowFn: SACVoidFn? = {
        guard let h = loginHandle, let ptr = dlsym(h, "SACSwitchToLoginWindow") else { return nil }
        return unsafeBitCast(ptr, to: SACVoidFn.self)
    }()
    private static let sacLockScreenImmediateFn: SACVoidFn? = {
        guard let h = loginHandle, let ptr = dlsym(h, "SACLockScreenImmediate") else { return nil }
        return unsafeBitCast(ptr, to: SACVoidFn.self)
    }()

    private var cachedAuthDBEnabled: Bool?
    var quickWakeLockAvailable: Bool { cachedAuthDBEnabled == true }
    private var state = EldenLockWakeState() {
        didSet {
            // Both paths must agree on when a new request is safe. In particular,
            // a timeout with another session present is not permission for ctl to retry.
            if !state.switchInFlight && !state.waitingForUnlock, let gate = switchGate {
                if state.switchedForCurrentLock {
                    eldenFinishSwitch(gate.fileDescriptor)
                } else {
                    eldenClearSwitch(gate.fileDescriptor)
                }
                switchGate = nil
            }
        }
    }
    private var switchedForCurrentLock: Bool { state.switchedForCurrentLock }
    private var switchGate: FileHandle?
    private var prelockInFlight: Bool { state.prelockInFlight }
    private var activePrelockSeq: UInt64 = 0
    private var wakeCheckWorks: [DispatchWorkItem] = []
    private var switchVerifyWork: DispatchWorkItem?

    // Per-screen translucent Liquid Glass HUD curtains ("🔒 正在锁屏…") for instant tactile feedback.
    // Separate windows per NSScreen avoid macOS separate-Spaces clipping & AppKit frame clamping on multi-display setups.
    private var hudWindows: [NSWindow] = []

    // This window belongs solely to the returning Aqua session. It contains
    // the shared wallpaper, never a screenshot, and accepts no input.
    private var returnCover: NSWindow?
    private var coverWatchdog: Timer?

    private func prepareReturnCover() {
        finishReturnCover(animated: false)
        guard switchedForCurrentLock, !Self.isSessionOnConsole(),
              let display = NSScreen.screens.first, display.frame.width > 1 else { return }
        let cover = NSWindow(contentRect: display.frame, styleMask: [.borderless],
                             backing: .buffered, defer: false)
        cover.hasShadow = false
        cover.isReleasedWhenClosed = false
        cover.ignoresMouseEvents = true
        cover.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 50)
        cover.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        cover.contentView = NSHostingView(rootView: EldenLockBackdrop())
        cover.setFrame(display.frame, display: false)
        returnCover = cover
        cover.orderFrontRegardless()
        NSLog("[EldenStatus] return cover prepared")
        // Fail open on a missed workspace notification. This is a visual
        // transition only, never a screen lock or a replacement for one.
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.returnCover != nil, Self.isSessionOnConsole() else { return }
                self.finishReturnCover(animated: true)
            }
        }
        timer.tolerance = 0.5
        coverWatchdog = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func finishReturnCover(animated: Bool) {
        coverWatchdog?.invalidate()
        coverWatchdog = nil
        guard let cover = returnCover else { return }
        returnCover = nil
        guard animated else {
            cover.orderOut(nil)
            cover.close()
            return
        }
        if let frame = NSScreen.screens.first?.frame, frame != cover.frame {
            cover.setFrame(frame, display: true)
        }
        NSLog("[EldenStatus] return cover fading")
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.12 : 0.27
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            cover.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in
                cover.orderOut(nil)
                cover.close()
            }
        })
    }
    private var hudTimeoutWork: DispatchWorkItem?

    private var prelockNotifyToken: Int32 = NOTIFY_TOKEN_INVALID
    private var cancelNotifyToken: Int32 = NOTIFY_TOKEN_INVALID
    private var authDbNotifyToken: Int32 = NOTIFY_TOKEN_INVALID
    private var lockKeyMonitor: Any?
    private var workspaceObservers: [NSObjectProtocol] = []

    func start() {
        primeCacheAsync(rescueIfNativeLocked: true)

        let wsnc = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wsnc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.handleDisplaySleepBegan() }
            }
        )
        workspaceObservers.append(
            wsnc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.handleSystemSleepBegan() }
            }
        )
        workspaceObservers.append(
            wsnc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.handleDisplayWakeCompleted() }
            }
        )
        workspaceObservers.append(
            wsnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.handleSystemWakeCompleted() }
            }
        )
        workspaceObservers.append(
            wsnc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    // Desktop has cleanly moved off-console to UID 0 lockscreen (FUSServer sessionWentOffConsole):
                    // let the bridge start the optional quick-wake window before system sleep, and dismiss the
                    // full-screen blur overlay 250 ms later in the background so UID 501 never flickers sharp
                    // on the final compositing frame yet is 100% crisp upon next unlock.
                    if self.activePrelockSeq != 0 {
                        let option = StatusPreferences.quickWake ? " QUICK" : ""
                        Self.writeSharedState(Self.ackPath, "OFFCONSOLE \(self.activePrelockSeq)\(option)\n")
                        self.activePrelockSeq = 0
                    }
                    self.cancelPendingSwitchTimers()
                    // A ctl that stopped polling before this notification left
                    // its submission pending. Retire it only after losing console.
                    if self.switchGate == nil, Self.sessionOnConsole() == false {
                        let fd = eldenTryLockSwitch()
                        if fd >= 0 {
                            eldenFinishSwitch(fd)
                            close(fd)
                        }
                    }
                    self.state.onSessionResignedConsole()
                    self.prepareReturnCover()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                        self?.dismissLockingHud(animated: false)
                    }
                }
            }
        )
        workspaceObservers.append(
            wsnc.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    if Self.isSessionOnConsole() {
                        let fd = eldenTryLockSwitch()
                        if fd >= 0 {
                            eldenClearSwitch(fd)
                            close(fd)
                        }
                    }
                    self?.dismissLockingHud(animated: false)
                    self?.finishReturnCover(animated: true)
                    self?.resetAllStateOnSessionReturn()
                    self?.primeCacheAsync()
                    self?.schedulePostUnlockShieldAudit()
                }
            }
        )

        var tok1: Int32 = NOTIFY_TOKEN_INVALID
        if notify_register_dispatch(Self.notifyPrelock, &tok1, DispatchQueue.main, { [weak self] _ in
            Task { @MainActor in self?.handlePowerKeyPrelock() }
        }) == NOTIFY_STATUS_OK {
            prelockNotifyToken = tok1
        }

        var tok2: Int32 = NOTIFY_TOKEN_INVALID
        if notify_register_dispatch(Self.notifyCancel, &tok2, DispatchQueue.main, { [weak self] _ in
            Task { @MainActor in self?.handlePowerKeyCancel() }
        }) == NOTIFY_STATUS_OK {
            cancelNotifyToken = tok2
        }

        var tok3: Int32 = NOTIFY_TOKEN_INVALID
        if notify_register_dispatch(Self.notifyAuthDbChanged, &tok3, DispatchQueue.main, { [weak self] _ in
            Task { @MainActor in
                self?.cachedAuthDBEnabled = nil
                self?.primeCacheAsync(rescueIfNativeLocked: true)
            }
        }) == NOTIFY_STATUS_OK {
            authDbNotifyToken = tok3
        }

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(
            self,
            selector: #selector(handleScreenIsLocked(_:)),
            name: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        dnc.addObserver(
            self,
            selector: #selector(handleScreenIsUnlocked(_:)),
            name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )

        lockKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] ev in
            let flags = ev.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if ev.keyCode == 12 && flags == [.control, .command] {
                Task { @MainActor in
                    _ = self?.switchToLockScreen(allowNativeFallback: false)
                }
            }
        }
    }

    func stop() {
        cancelPendingSwitchTimers()
        switchGate = nil
        finishReturnCover(animated: false)
        dismissLockingHud(animated: false)
        if prelockNotifyToken != NOTIFY_TOKEN_INVALID {
            notify_cancel(prelockNotifyToken)
            prelockNotifyToken = NOTIFY_TOKEN_INVALID
        }
        if cancelNotifyToken != NOTIFY_TOKEN_INVALID {
            notify_cancel(cancelNotifyToken)
            cancelNotifyToken = NOTIFY_TOKEN_INVALID
        }
        if authDbNotifyToken != NOTIFY_TOKEN_INVALID {
            notify_cancel(authDbNotifyToken)
            authDbNotifyToken = NOTIFY_TOKEN_INVALID
        }
        DistributedNotificationCenter.default().removeObserver(self)
        let wsnc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { wsnc.removeObserver(obs) }
        workspaceObservers.removeAll()
        if let mon = lockKeyMonitor {
            NSEvent.removeMonitor(mon)
            lockKeyMonitor = nil
        }
    }

    func primeCacheAsync(rescueIfNativeLocked: Bool = false) {
        _ = Self.sacSwitchToLoginWindowFn
        DispatchQueue.global(qos: .utility).async {
            let enabled = Self.queryAuthDBEnabledSync()
            Task { @MainActor in
                if let enabled {
                    self.cachedAuthDBEnabled = enabled
                }
                if rescueIfNativeLocked && enabled == true {
                    self.rescueNativeLockIfNeeded()
                }
            }
        }
    }

    func lockScreenNow() {
        _ = switchToLockScreen(allowNativeFallback: true)
    }

    private static func sessionOnConsole() -> Bool? {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?[kCGSessionOnConsoleKey as String] as? Bool
    }

    private static func isSessionOnConsole() -> Bool {
        sessionOnConsole() == true
    }

    // A slow loginwindow can exist while the old desktop still reports locked and
    // on-console. Only retry a timed-out request if the desktop is the sole session.
    private static func isSoleDesktop() -> Bool {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(root) }
        guard let users = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString,
                                                         kCFAllocatorDefault, 0)?.takeRetainedValue()
                as? [[String: Any]], users.count == 1 else { return false }
        return users[0][kCGSessionUserIDKey as String] as? UInt32 == geteuid() &&
               users[0][kCGSessionOnConsoleKey as String] as? Bool == true
    }

    private static func isSessionScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
              let locked = dict["CGSSessionScreenIsLocked"] as? Bool else {
            return false
        }
        return locked
    }

    private static func isMainDisplayAsleep() -> Bool {
        CGDisplayIsAsleep(CGMainDisplayID()) != 0
    }

    private nonisolated static func queryAuthDBEnabledSync() -> Bool? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 { return nil }
        defer { Darwin.close(fd) }

        var one: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = sockPath.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for i in 0..<pathBytes.count { dst[i] = pathBytes[i] }
            }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc != 0 { return nil }

        let req = Array("{\"cmd\":\"status\"}\n".utf8)
        let written = req.withUnsafeBytes { raw in
            Darwin.write(fd, raw.baseAddress!, req.count)
        }
        if written != req.count { return nil }

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 2048)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
            if buf[0..<n].contains(UInt8(ascii: "\n")) || data.count > 8192 { break }
        }
        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let enabled = obj["authdbEnabled"] as? Bool else {
            return nil
        }
        return enabled
    }

    private func cancelWakeChecks() {
        for work in wakeCheckWorks { work.cancel() }
        wakeCheckWorks.removeAll()
    }

    private func cancelPendingSwitchTimers() {
        cancelWakeChecks()
        switchVerifyWork?.cancel()
        switchVerifyWork = nil
    }

    private func resetAllStateOnSessionReturn() {
        cancelPendingSwitchTimers()
        state.onSessionReturnedToConsole()
        activePrelockSeq = 0
    }

    private func resolveAuthDBEnabled() -> Bool {
        if let cached = cachedAuthDBEnabled { return cached }
        let probed = Self.queryAuthDBEnabledSync() ?? false
        cachedAuthDBEnabled = probed
        return probed
    }

    private func armSwitchVerifyTimeout(delay: TimeInterval = 3.0) {
        switchVerifyWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.switchVerifyWork = nil
            // Defer to the wake/cancel handlers if the timer expired in a sleep fade.
            guard !self.state.isSleeping, !self.prelockInFlight, !Self.isMainDisplayAsleep() else {
                if self.state.switchInFlight { self.state.switchVerifyDeferred = true }
                return
            }
            guard let onConsole = Self.sessionOnConsole() else {
                self.armSwitchVerifyTimeout()
                return
            }
            let locked = Self.isSessionScreenLocked()
            let shouldRetry = self.state.onSwitchVerifyTimeout(onConsole: onConsole, screenLocked: locked,
                soleDesktop: onConsole && Self.isSoleDesktop())
            if shouldRetry, self.switchGate != nil {
                let request = Self.sacSwitchToLoginWindowFn
                DispatchQueue.global(qos: .userInitiated).async {
                    request?()
                }
                self.armSwitchVerifyTimeout()
            } else {
                // Never leak the shared login-switch gate after retries exhaust; otherwise
                // wake rescue (`elden-unlock-ctl rescue-native-lock`) stays blocked with BUSY forever.
                if let gate = self.switchGate {
                    // Preserve a submitted switch while another session is still starting.
                    if !self.state.waitingForUnlock { eldenFinishSwitch(gate.fileDescriptor) }
                    self.switchGate = nil
                }
                if onConsole && !locked && !self.switchedForCurrentLock {
                    DesktopController.shared.resume()
                    HelperSupervisor.shared.resumePadIfNeeded()
                }
            }
        }
        switchVerifyWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func resumeDeferredSwitchVerifyIfNeeded() {
        guard switchVerifyWork == nil, state.consumeDeferredSwitchVerify() else { return }
        armSwitchVerifyTimeout(delay: 0.15)
    }

    @discardableResult
    private func switchToLockScreen(allowNativeFallback: Bool) -> Bool {
        guard !state.isSleeping, !Self.isMainDisplayAsleep(), Self.isSessionOnConsole() else { return false }
        if state.waitingForUnlock && !Self.isSessionScreenLocked() && Self.isSoleDesktop() {
            state.onNativeUnlock()
        }
        guard !switchedForCurrentLock else { return false }
        if resolveAuthDBEnabled(), let request = Self.sacSwitchToLoginWindowFn {
            let fd = eldenTryLockSwitch()
            if fd >= 0 {
                let gate = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                let recovery = eldenSwitchPending(fd) && Self.isSessionScreenLocked() && Self.isSoleDesktop()
                guard Self.isSessionOnConsole(), !Self.isMainDisplayAsleep() else { return false }
                if eldenBeginSwitch(fd, recovery), state.beginSwitchAttempt(onConsole: true) {
                    switchGate = gate
                    cancelWakeChecks()
                    DesktopController.shared.restore()
                    HelperSupervisor.shared.suspendPad()
                    // Dispatch off MainActor: SACSwitchToLoginWindow() can block up to 30s if logind stalls,
                    // which would freeze EldenStatus and delay writing PRELOCK ack to elden-powerkey-sleep.
                    DispatchQueue.global(qos: .userInitiated).async {
                        request()
                    }
                    armSwitchVerifyTimeout()
                    return true
                }
            }
            NSLog("[EldenStatus] login switch gate unavailable (errno=%d)", errno)
        }
        if allowNativeFallback && Self.isSessionOnConsole() {
            DesktopController.shared.restore()
            HelperSupervisor.shared.suspendPad()
            Self.sacLockScreenImmediateFn?()
            armSwitchVerifyTimeout()
            return true
        }
        return false
    }

    private static func writeSharedState(_ path: String, _ text: String) {
        // Non-atomic POSIX write avoids sticky /Users/Shared rename EPERM (Pitfall #29).
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o666)
        if fd >= 0 {
            _ = text.withCString { ptr in write(fd, ptr, strlen(ptr)) }
            close(fd)
            chmod(path, 0o666)
        }
    }

    private func makeLockingHudWindow(for frame: NSRect) -> (NSWindow, NSView) {
        let panel = EldenHudCurtainWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.setFrame(frame, display: false)

        let contentBounds = NSRect(origin: .zero, size: frame.size)

        // Full-screen progressive frosted-glass blur (blends seamlessly into Liquid Glass lockscreen)
        let blur = NSVisualEffectView(frame: contentBounds)
        blur.material = .fullScreenUI
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.autoresizingMask = [.width, .height]

        // Soft progressive dim veil that deepens smoothly toward lockscreen & sleep black
        let dimView = NSView(frame: contentBounds)
        dimView.wantsLayer = true
        dimView.layer?.backgroundColor = NSColor.black.cgColor
        dimView.alphaValue = 0.0
        dimView.autoresizingMask = [.width, .height]
        blur.addSubview(dimView)

        // Centered floating Liquid Glass capsule ("🔒 正在锁屏…")
        let pillW: CGFloat = 176
        let pillH: CGFloat = 46
        let pill = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: pillW, height: pillH))
        pill.material = .hudWindow
        pill.blendingMode = .withinWindow
        pill.state = .active
        pill.wantsLayer = true
        pill.layer?.cornerRadius = pillH / 2
        pill.layer?.cornerCurve = .continuous
        pill.layer?.masksToBounds = true
        pill.layer?.borderWidth = 0.75
        pill.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        pill.translatesAutoresizingMaskIntoConstraints = false

        let iv = NSImageView()
        iv.image = Theme.symbol("lock.fill", size: 14, weight: .semibold)
        iv.contentTintColor = .white
        iv.translatesAutoresizingMaskIntoConstraints = false

        let lbl = NSTextField(labelWithString: "正在锁屏…")
        lbl.font = .systemFont(ofSize: 13.5, weight: .semibold)
        lbl.textColor = .white
        lbl.translatesAutoresizingMaskIntoConstraints = false

        let row = NSStackView(views: [iv, lbl])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(row)
        blur.addSubview(pill)

        NSLayoutConstraint.activate([
            pill.centerXAnchor.constraint(equalTo: blur.centerXAnchor),
            pill.centerYAnchor.constraint(equalTo: blur.centerYAnchor),
            pill.widthAnchor.constraint(equalToConstant: pillW),
            pill.heightAnchor.constraint(equalToConstant: pillH),
            row.centerXAnchor.constraint(equalTo: pill.centerXAnchor),
            row.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
        ])

        panel.contentView = blur
        panel.setFrame(frame, display: true)
        return (panel, dimView)
    }

    private func showLockingHud() {
        finishReturnCover(animated: false)
        hudTimeoutWork?.cancel()
        hudTimeoutWork = nil
        dismissLockingHud(animated: false)

        var frames: [NSRect] = []
        for scr in NSScreen.screens {
            let r = scr.frame
            guard r.width > 1, r.height > 1 else { continue }
            if !frames.contains(where: { $0.equalTo(r) }) {
                frames.append(r)
            }
        }
        if frames.isEmpty {
            frames = [NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1520, height: 952)]
        }

        let created: [(NSWindow, NSView)] = frames.map { makeLockingHudWindow(for: $0) }
        hudWindows = created.map(\.0)

        // Stage 1 (0 -> 0.42 s): smooth ease-out full-screen frosted blur bloom on every display
        for (panel, _) in created {
            panel.alphaValue = 0.0
            panel.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.42
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            for (panel, _) in created {
                panel.animator().alphaValue = 1.0
            }
        }
        // Stage 2 (0.25 -> 1.85 s): gradual velvet dim deepening smoothly toward lockscreen & sleep black
        let weakTargets: [() -> (NSWindow, NSView)?] = created.map { pair in
            let p = pair.0
            let d = pair.1
            return { [weak p, weak d] in
                guard let p, let d else { return nil }
                return (p, d)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, !self.hudWindows.isEmpty else { return }
            let active = Set(self.hudWindows.map(ObjectIdentifier.init))
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 1.6
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                for getTarget in weakTargets {
                    guard let (panel, dimView) = getTarget(), active.contains(ObjectIdentifier(panel)) else { continue }
                    dimView.animator().alphaValue = 0.55
                }
            }
        }
        CATransaction.flush()

        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.dismissLockingHud(animated: true)
                self.state.onPowerKeyCancelOrTimeout()
                self.activePrelockSeq = 0
                self.resumeDeferredSwitchVerifyIfNeeded()
                self.resumeDesktopIfUnlocked()
            }
        }
        hudTimeoutWork = timeout
        // Match kDeferWatchdogMs (10 s) so activePrelockSeq survives slow FUS handoffs (#110).
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.2, execute: timeout)
    }

    private func schedulePostUnlockShieldAudit() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            guard Self.isSessionOnConsole(), !Self.isMainDisplayAsleep() else { return }
            guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return }
            for w in list {
                let owner = w[kCGWindowOwnerName as String] as? String ?? ""
                let layer = (w[kCGWindowLayer as String] as? NSNumber)?.int64Value ?? 0
                if owner == "Window Server" && layer == 2_147_483_646 {
                    let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0
                    let num = (w[kCGWindowNumber as String] as? NSNumber)?.int64Value ?? 0
                    NSLog("[EldenStatus] WARNING: residual WindowServer sleep shield detected after unlock (wid=%lld layer=%lld alpha=%.2f)",
                          num, layer, alpha)
                    break
                }
            }
        }
    }

    private func dismissLockingHud(animated: Bool = false) {
        hudTimeoutWork?.cancel()
        hudTimeoutWork = nil
        let windows = hudWindows
        guard !windows.isEmpty else { return }
        hudWindows.removeAll()
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for w in windows {
                    w.animator().alphaValue = 0.0
                }
            }, completionHandler: {
                Task { @MainActor in
                    for w in windows {
                        w.orderOut(nil)
                        w.close()
                    }
                }
            })
        } else {
            for w in windows {
                w.orderOut(nil)
                w.close()
            }
        }
    }

    private static func pendingPowerKeySeq() -> UInt64 {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("Sm8750Policy"))
        guard service != 0 else { return 0 }
        defer { IOObjectRelease(service) }
        let key = "sm8750-policy-power-sleep-pending" as CFString
        let value = IORegistryEntryCreateCFProperty(service, key, nil, 0)?.takeRetainedValue()
        return (value as? NSNumber)?.uint64Value ?? 0
    }

    private func handlePowerKeyPrelock() {
        let seqStr = (try? String(contentsOfFile: Self.reqPath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
        let seq = UInt64(seqStr) ?? 0

        guard seq != 0, Self.isSessionOnConsole(), !state.isSleeping, !Self.isMainDisplayAsleep(),
              resolveAuthDBEnabled(), Self.pendingPowerKeySeq() == seq else { return }

        // PRELOCK promises that this process submitted the handoff and owns verification.
        // On contention leave the sequence unacknowledged for the bridge fallback.
        if !state.switchInFlight {
            showLockingHud()
            guard switchToLockScreen(allowNativeFallback: false) else {
                dismissLockingHud(animated: false)
                return
            }
        }
        guard state.switchInFlight, switchGate != nil else { return }
        state.onPowerKeyPrelockStarted()
        activePrelockSeq = seq
        let option = StatusPreferences.quickWake ? " QUICK" : ""
        Self.writeSharedState(Self.ackPath, "PRELOCK \(seq)\(option)\n")
    }

    private func handlePowerKeyCancel() {
        if activePrelockSeq != 0 && Self.pendingPowerKeySeq() == activePrelockSeq { return }
        dismissLockingHud(animated: true)
        cancelWakeChecks()
        state.onPowerKeyCancelOrTimeout()
        // The next press may have to wait for this OFFCONSOLE.
        if !state.switchInFlight { activePrelockSeq = 0 }
        resumeDeferredSwitchVerifyIfNeeded()
        resumeDesktopIfUnlocked()
    }

    private func resumeDesktopIfUnlocked() {
        if !state.isSleeping && !state.switchInFlight && !prelockInFlight &&
           Self.isSessionOnConsole() && !Self.isSessionScreenLocked() {
            if state.waitingForUnlock && !Self.isSoleDesktop() { return }
            state.onNativeUnlock()
            DesktopController.shared.resume()
            HelperSupervisor.shared.resumePadIfNeeded()
        }
    }

    private func handleDisplaySleepBegan() {
        cancelWakeChecks()
        state.onDisplaySleepBegan(onConsole: Self.isSessionOnConsole())
        if state.pendingLockAfterSleep {
            primeCacheAsync()
        }
    }

    private func handleSystemSleepBegan() {
        cancelWakeChecks()
        state.onSystemSleepBegan(onConsole: Self.isSessionOnConsole())
        if state.pendingLockAfterSleep {
            primeCacheAsync()
        }
    }

    private func schedulePostWakeLockChecks() {
        // Both wake notifications describe one handoff. Keep its original deadlines.
        guard wakeCheckWorks.isEmpty, !switchedForCurrentLock else { return }
        // Run directly on main so cancellation cannot leave a nested Task queued.
        let primary = DispatchWorkItem { [weak self] in self?.checkWakeLock(at: .primary) }
        let rescue = DispatchWorkItem { [weak self] in self?.checkWakeLock(at: .rescue) }
        wakeCheckWorks = [primary, rescue]
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: primary)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85, execute: rescue)
    }

    private func checkWakeLock(at check: EldenLockWakeState.WakeCheck) {
        if check == .rescue { wakeCheckWorks.removeAll() }
        guard !Self.isMainDisplayAsleep(), Self.isSessionOnConsole(),
              state.consumeWakeLockRequest(screenLocked: Self.isSessionScreenLocked(), at: check) else { return }
        _ = switchToLockScreen(allowNativeFallback: false)
    }

    private func rescueNativeLockIfNeeded() {
        guard !Self.isMainDisplayAsleep(),
              state.shouldRescueAwakeNativeLock(onConsole: Self.isSessionOnConsole(),
                                               screenLocked: Self.isSessionScreenLocked(),
                                               wakeCheckPending: !wakeCheckWorks.isEmpty) else { return }
        _ = switchToLockScreen(allowNativeFallback: false)
    }

    private func handleDisplayWakeCompleted() {
        dismissLockingHud(animated: false)
        let shouldSwitch = state.onDisplayWakeCompleted(onConsole: Self.isSessionOnConsole(),
                                                        screenLocked: Self.isSessionScreenLocked())
        resumeDeferredSwitchVerifyIfNeeded()
        guard shouldSwitch else { return }
        schedulePostWakeLockChecks()
    }

    private func handleSystemWakeCompleted() {
        let asleep = Self.isMainDisplayAsleep()
        let shouldSwitch = state.onSystemWakeCompleted(displayAsleep: asleep,
                                                       onConsole: Self.isSessionOnConsole(),
                                                       screenLocked: Self.isSessionScreenLocked())
        if asleep {
            cancelWakeChecks()
        } else {
            dismissLockingHud(animated: false)
            resumeDeferredSwitchVerifyIfNeeded()
        }
        guard shouldSwitch else { return }
        schedulePostWakeLockChecks()
    }

    @objc private func handleScreenIsLocked(_ note: Notification) {
        DesktopController.shared.restore()
        HelperSupervisor.shared.suspendPad()
        // CRITICAL (macOS 27.3 ARM): loginwindow always broadcasts com.apple.screenIsLocked ~6.15 s
        // into display-sleep even when sysadminctl -screenLock is off. NEVER invoke SACSwitchToLoginWindow()
        // during sleep transition (causes mid-s2idle frozen FUS switch or stuck black shield).
        rescueNativeLockIfNeeded()
    }

    @objc private func handleScreenIsUnlocked(_ note: Notification) {
        // NEVER clear pendingLockAfterSleep here! On wake from s2idle, macOS tears down its preheated
        // screen-lock shield and emits com.apple.screenIsUnlocked right before/during screensDidWake.
        // Shield teardown can precede the console handoff. Only the session
        // callbacks or verification timer may release an in-flight request.
        resumeDesktopIfUnlocked()
    }
}

// MARK: - Menu bar preferences
fileprivate enum BarField: String, CaseIterable {
    case icon, charge, power, hz, cpu, battery, skin
    var label: String {
        switch self {
        case .icon: return "电源图标"
        case .charge: return "电池百分比"
        case .power: return "实时功率"
        case .hz: return "屏幕刷新率"
        case .cpu: return "CPU 温度"
        case .battery: return "电池温度"
        case .skin: return "机身温度"
        }
    }
    func value(_ s: EldenSnapshot) -> String {
        func degrees(_ name: String, _ v: Double) -> String {
            name + (v > 0 ? String(format: " %.0f°C", v) : " —")
        }
        switch self {
        case .icon: return s.powerState
        case .charge: return "\(s.percent)%"
        case .power: return String(format: "%@%.1fW", s.isCharging ? "+" : "", s.activeDisplayPowerW)
        case .hz: return "\(s.refreshHz)Hz"
        case .cpu: return degrees("CPU",s.cpuTempC)
        case .battery: return degrees("电池",s.batteryTempC)
        case .skin: return degrees("机身",s.skinTempC)
        }
    }
}

fileprivate struct MenuLayout {
    var order = BarField.allCases
    var enabled: Set<BarField> = [.icon, .charge, .power]
    var visible: [BarField] { order.filter(enabled.contains) }
    static let key = "StatusBarLayout"
    static func load(_ defaults: UserDefaults = .standard) -> Self {
        guard let dict = defaults.dictionary(forKey:key),
              let order = dict["order"] as? [String], let active = dict["enabled"] as? [String] else { return Self() }
        var result = Self()
        var seen = Set<BarField>()
        result.order = (order.compactMap(BarField.init(rawValue:)) + BarField.allCases).filter { seen.insert($0).inserted }
        result.enabled = Set(active.compactMap(BarField.init(rawValue:)))
        if result.enabled.isEmpty { result.enabled.insert(.icon) }
        return result
    }
    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(["order":order.map(\.rawValue), "enabled":visible.map(\.rawValue)], forKey:Self.key)
    }
    mutating func move(_ i: Int, _ delta: Int) {
        guard order.indices.contains(i), order.indices.contains(i+delta) else { return }
        order.swapAt(i, i+delta)
    }
    @MainActor func title(_ s: EldenSnapshot) -> NSAttributedString {
        let font = NSFont.monospacedDigitSystemFont(ofSize:12,weight:.medium)
        let result = NSMutableAttributedString()
        let parts = visible
        for (i,part) in parts.enumerated() {
            if i != 0 {
                let sep = part == .icon || parts[i-1] == .icon ? " " : " · "
                result.append(NSAttributedString(string:sep,attributes:[.font:font]))
            }
            if part == .icon {
                let level = min(4,max(0,Int((Double(s.percent)/25).rounded()))) * 25
                let name = s.isCharging ? "bolt.fill" : "battery.\(level)percent"
                if let image = Theme.symbol(name,size:12) ?? Theme.symbol("bolt.fill") {
                    let attachment = NSTextAttachment()
                    attachment.image = image
                    attachment.bounds = NSRect(x:0,y:round((font.capHeight-image.size.height)/2),
                                               width:image.size.width,height:image.size.height)
                    result.append(NSAttributedString(attachment:attachment))
                    continue
                }
            }
            result.append(NSAttributedString(string:part.value(s),attributes:[.font:font]))
        }
        return result
    }

    /// Computes a worst-case stable width for the currently enabled menu bar fields so live digit
    /// changes (e.g. 4.2W -> +24.8W) never resize statusItem.length and shift the anchored popover.
    @MainActor func stableTitleWidth() -> CGFloat {
        var sample = EldenSnapshot()
        sample.percent = 100
        sample.isCharging = true
        sample.externalConnected = true
        sample.packPowerW = 65.0
        sample.systemInW = 65.0
        sample.refreshHz = 165
        sample.cpuTempC = 99
        sample.batteryTempC = 99
        sample.skinTempC = 99
        return ceil(title(sample).size().width)
    }
}

@MainActor
fileprivate final class StatusPreferences: NSObject {
    fileprivate(set) var layout = MenuLayout.load()
    var changed: (() -> Void)?
    private var window: NSWindow?
    private let preview = Theme.label("")
    private var labels = [NSTextField]()
    private var values = [NSTextField]()
    private var toggles = [NSSwitch]()
    private var snapshot = EldenSnapshot()
    private let quick = NSSwitch()
    private let quickNote = Theme.label("", size: 12, color: .secondaryLabelColor)
    static var quickWake: Bool { UserDefaults.standard.object(forKey:"QuickWake") as? Bool ?? true }

    static func refreshQuickWake(_ toggle: NSSwitch, note: NSTextField) {
        func readPolicy(_ key: String) -> Int32? {
            var value: Int32 = 0
            var size = MemoryLayout.size(ofValue: value)
            return sysctlbyname(key, &value, &size, nil, 0) == 0 ? value : nil
        }

        let reason: String?
        if readPolicy("machdep.sm8750_policy_sleep_protocol") != 2 {
            reason = "请先更新系统并重启，启用电源键快速回亮。"
        } else if (readPolicy("machdep.sm8750_policy_sleep_defer") ?? 0) <= 0 {
            reason = "请在「组件与自启」中启用电源键服务。"
        } else if !EldenLockManager.shared.quickWakeLockAvailable {
            reason = "请先在解锁设置中启用触控锁屏。"
        } else {
            reason = nil
        }
        toggle.isEnabled = reason == nil
        toggle.state = toggle.isEnabled && quickWake ? .on : .off
        note.stringValue = reason ?? "锁屏后短暂延迟深睡，方便再次按电源键亮屏。"
        toggle.toolTip = note.stringValue
    }

    var isVisible: Bool { window?.isVisible == true }
    func show() {
        if window == nil { build() }
        update(EldenSnapshot.collect())
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func update(_ s: EldenSnapshot) {
        guard window != nil else { return }
        snapshot = s
        Self.refreshQuickWake(quick, note: quickNote)
        preview.attributedStringValue = layout.title(s)
        for (i,kind) in layout.order.enumerated() {
            labels[i].stringValue = kind.label
            values[i].stringValue = kind.value(s)
            toggles[i].state = layout.enabled.contains(kind) ? .on : .off
            toggles[i].isEnabled = layout.enabled.count > 1 || !layout.enabled.contains(kind)
            toggles[i].setAccessibilityLabel(kind.label)
        }
    }

    private func build() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top:15,left:20,bottom:20,right:20)
        let width: CGFloat = 394
        func add(_ row: NSView) {
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalToConstant:width).isActive = true
        }
        let reset = NSButton(title:"恢复默认排列",target:self,action:#selector(restore))
        reset.controlSize = .regular
        add(Theme.row([Theme.label("菜单栏",size:16,weight:.semibold),Theme.spacer(),reset]))
        preview.alignment = .center
        preview.lineBreakMode = .byTruncatingMiddle
        preview.setContentCompressionResistancePriority(.defaultLow, for:.horizontal)
        preview.heightAnchor.constraint(equalToConstant:21).isActive = true
        add(PanelSection(rows:[preview]))
        var rows = [NSView]()
        for i in layout.order.indices {
            let name = Theme.label("")
            let value = Theme.label("",size:12,color:.secondaryLabelColor)
            let toggle = NSSwitch()
            toggle.tag = i
            toggle.target = self
            toggle.action = #selector(toggleBarField(_:))
            labels.append(name); values.append(value); toggles.append(toggle)
            func arrow(_ up: Bool) -> NSButton {
                let b = NSButton(title:"",target:self,action: up ? #selector(moveUp(_:)) : #selector(moveDown(_:)))
                b.image = Theme.symbol(up ? "chevron.up" : "chevron.down")
                b.isBordered = false
                b.tag = i
                b.isEnabled = up ? i > 0 : i+1 < layout.order.count
                b.widthAnchor.constraint(equalToConstant:34).isActive = true
                b.heightAnchor.constraint(equalToConstant:34).isActive = true
                b.setAccessibilityLabel(up ? "向左移动" : "向右移动")
                return b
            }
            rows.append(Theme.row([name,Theme.spacer(),value,arrow(true),arrow(false),toggle],spacing:8))
        }
        add(PanelSection(rows:rows,spacing:5))
        add(Theme.label("用上下箭头调整顺序，列表顶部的项目显示在最左侧。",size:12,color:.secondaryLabelColor))
        Self.refreshQuickWake(quick, note: quickNote)
        quick.target = self
        quick.action = #selector(changeWake(_:))
        quick.setAccessibilityLabel("快速回亮")
        add(PanelSection(rows:[Theme.row([Theme.icon("moon.zzz.fill"),Theme.label("快速回亮"),Theme.spacer(),quick]),
            quickNote],spacing:6))
        let w = NSWindow(contentRect:NSRect(origin:.zero,size:stack.fittingSize),
                         styleMask:[.titled,.closable],backing:.buffered,defer:false)
        w.title = "EldenStatus 设置"
        w.isReleasedWhenClosed = false
        w.contentView = stack
        w.center()
        window = w
    }
    fileprivate func resetLayout() { layout = MenuLayout(); commit() }
    fileprivate func setFieldEnabled(at index: Int, enabled: Bool) {
        guard layout.order.indices.contains(index) else { return }
        let item = layout.order[index]
        if enabled { layout.enabled.insert(item) }
        else if layout.enabled.count > 1 { layout.enabled.remove(item) }
        commit()
    }
    fileprivate func moveField(at index: Int, delta: Int) {
        layout.move(index, delta)
        commit()
    }
    private func commit() { layout.save(); update(snapshot); changed?() }
    @objc private func restore() { layout = MenuLayout(); commit() }
    @objc private func toggleBarField(_ b: NSSwitch) {
        let item = layout.order[b.tag]
        if b.state == .on { layout.enabled.insert(item) }
        else if layout.enabled.count > 1 { layout.enabled.remove(item) }
        commit()
    }
    @objc private func moveUp(_ b: NSButton) { layout.move(b.tag,-1); commit() }
    @objc private func moveDown(_ b: NSButton) { layout.move(b.tag,1); commit() }
    @objc private func changeWake(_ b: NSSwitch) {
        UserDefaults.standard.set(b.state == .on,forKey:"QuickWake")
    }
}

// MARK: - Desktop display routing
@MainActor
private final class DesktopController: NSObject {
    static let shared = DesktopController()
    enum Mode: Int {
        case extended, external, pad
    }

    private(set) var mode = Mode(rawValue: UserDefaults.standard.integer(forKey: "ExternalDisplayMode")) ?? .extended
    private var helperActive = false
    private var launching = false
    private var requested: Mode?
    private var transition = false
    private var failed = false
    private var retried = false
    private var suspended = false
    private var running: Bool { launching || (helperActive && HelperSupervisor.shared.isPadRunning) }
    var ownsPointer: Bool { running || (!failed && !suspended && mode != .extended && connected && supported) }
    private var blanked: Bool {
        helperActive && HelperSupervisor.shared.isPadRunning && requested == mode &&
            IOKitReader.property(ofClass: "ErhaiBacklight", key: "elden-panel-blanked") as? Bool == true
    }
    var supported: Bool {
        IOKitReader.property(ofClass: "ErhaiBacklight", key: "elden-panel-blank-supported") as? Bool == true
    }
    private var connected: Bool {
        guard IOKitReader.property(ofClass: "Sm8750Dp", key: "HPD") as? Bool == true else { return false }
        var online: UInt32 = 0
        return CGGetOnlineDisplayList(0, nil, &online) == .success && online > 1
    }
    var status: String {
        if !supported { return "独立关闭内屏需要更新显示驱动" }
        if !connected { return "等待连接显示器" }
        if failed { return "切换失败，检查镜像和触控权限后重试" }
        switch mode {
        case .extended: return "使用系统显示布局"
        case .external: return blanked ? "内屏与触控已关闭" : "等待切换"
        case .pad: return blanked ? "内屏已转为触控板" : "等待切换"
        }
    }

    func choose(_ next: Mode) {
        mode = next
        UserDefaults.standard.set(next.rawValue, forKey: "ExternalDisplayMode")
        failed = false
        retried = false
        reconcile()
    }

    func padAccessDenied() {
        guard requested == .pad else { return }
        // A permission denial needs a user action, not a hotplug retry.
        requested = nil
        failed = true
    }

    func restore() {
        suspended = true
        failed = false
        retried = false
        if running {
            IOKitReader.setProperty(ofClass: "ErhaiBacklight", key: "elden-panel-blank", value: false)
            helperActive = false
            HelperSupervisor.shared.stopPad()
        }
        requested = nil
    }

    func resume() {
        suspended = false
        reconcile()
    }

    func reconcile() {
        if mode == .extended && !helperActive && !launching { return }
        let online = connected
        if !online || blanked { failed = false; retried = false }
        if helperActive && !HelperSupervisor.shared.isPadRunning {
            if requested != nil && online {
                failed = retried
                retried = true
                displayChanged()
            }
            helperActive = false
            requested = nil
        }
        let desired = !suspended && mode != .extended && online && supported ? mode : nil
        if launching || transition { return }
        if requested != desired, helperActive {
            requested = nil
            helperActive = false
            HelperSupervisor.shared.stopPad()
            return
        }
        guard let desired, !failed, !helperActive, !suspended,
              let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey as String] as? Bool == true,
              session["CGSSessionScreenIsLocked"] as? Bool != true else { return }
        if HelperSupervisor.shared.isPadRunning {
            HelperSupervisor.shared.stopPad()
            return
        }
        launching = true
        requested = desired
        let args = [desired == .pad ? "--external-pad" : "--external-only"]
        let ok = HelperSupervisor.shared.startPad(arguments: args) { [weak self] in
            self?.displayChanged()
        }
        launching = false
        helperActive = ok
        if !ok {
            failed = requested == mode && !suspended && connected
            requested = nil
        }
        if suspended || requested != mode || !connected {
            requested = nil
            helperActive = false
            HelperSupervisor.shared.stopPad()
        }
        displayChanged()
    }

    @objc func displayChanged() {
        guard !transition else { return }
        transition = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            self.transition = false
            self.reconcile()
        }
    }
}

// MARK: - Display and sleep
@MainActor
private final class SleepPreferences: NSObject {
    static let shared = SleepPreferences()
    private(set) var settings = SleepSettings()
    private var window: NSWindow?
    private let state = Theme.label("", size: 12, color: .secondaryLabelColor)
    private let keepAliveSeg = NSSegmentedControl(labels: ["关闭", "仅插电", "始终开启"], trackingMode: .selectOne, target: nil, action: nil)
    private let desktop = NSSegmentedControl(labels: ["双屏", "仅外屏", "黑屏触控板"],
        trackingMode: .selectOne, target: nil, action: nil)
    private let desktopState = Theme.label("", size: 12, color: .secondaryLabelColor)
    private let hdmi120Key = "elden-dp-1080p120"
    private let hdmi120 = NSSwitch()
    private lazy var hdmi120Row = Theme.row([
        Theme.icon("display"), Theme.label("补充 HDMI 1080p 120 Hz 选项"), Theme.spacer(), hdmi120
    ], spacing: 9)
    private var options = [(button: NSPopUpButton, path: WritableKeyPath<SleepSettings, SleepProfile>, row: Int)]()
    private var switches = [(button: NSSwitch, path: WritableKeyPath<SleepSettings, Bool>)]()
    private var optSwitches = [(button: NSSwitch, path: WritableKeyPath<SleepSettings, Bool?>, live: (SleepReport?) -> Bool?)]()
    private var loadError: Error?

    override init() {
        super.init()
        do { settings = try SleepSettings.load() }
        catch { loadError = error }
    }

    var report: SleepReport? {
        guard let current = SleepReport.read(), current.pid > 0,
              kill(current.pid, 0) == 0 || errno == EPERM else { return nil }
        return current
    }

    var timerLabel: String? {
        guard let deadline = settings.sleepAt, deadline > Date().timeIntervalSince1970 else { return nil }
        return Date(timeIntervalSince1970: deadline).formatted(date: .omitted, time: .shortened)
    }

    var status: String {
        if let error = loadError { return error.localizedDescription }
        guard let report else { return "请安装并启动新版 Elden 电源服务" }
        if let error = report.error { return error }
        if let date = settings.sleepAt, report.lastTimer == date,
           Date().timeIntervalSince1970 - date < 60 {
            switch report.timerState {
            case .blanking, .dark: return "准备休眠"
            case .docked: return "已连接扩展坞，定时休眠已取消"
            case .interrupted: return "屏幕已唤亮，定时休眠已取消"
            case .failed: return "定时休眠失败"
            case .expired: return "错过定时休眠时间"
            case .requested, nil: break
            }
        }
        if report.saving { return "低电量省电中" }
        if let timerLabel { return "\(timerLabel) 休眠" }
        if report.transfer && report.hold { return "正在传输，保持运行中" }
        if report.audio && report.hold { return "正在播放，保持运行中" }
        if report.peripheral && report.hold { return "键鼠已连接，保持运行中" }
        if settings.keepRunning && settings.keepRunningPluggedOnly {
            return report.hold ? "仅插电保持运行中" : "仅插电保活（电池允许深睡）"
        }
        if settings.keepRunning && report.hold { return "保持运行中" }
        return report.keyMode == nil ? "电源键自定义需要更新系统驱动" : "电源策略已启用"
    }

    var isVisible: Bool { window?.isVisible == true }

    func change(_ edit: (inout SleepSettings) -> Void) {
        do {
            var next: SleepSettings
            do { next = try SleepSettings.load() }
            catch is DecodingError { next = settings }
            catch CocoaError.fileReadCorruptFile { next = settings }
            edit(&next)
            try next.save()
            settings = next
            loadError = nil
        } catch {
            loadError = error
            PermissionGuide.showSleepSaveError(error)
        }
        refresh()
    }

    func show() {
        if window == nil { build() }
        refresh()
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func refresh() {
        guard window != nil else { return }
        let current = report
        let saving = current?.saving == true
        let mode = settings.keepAliveMode
        keepAliveSeg.selectedSegment = saving ? 0 : mode.rawValue
        keepAliveSeg.isEnabled = current != nil && !saving
        let battHeld = !saving && mode == .always
        let plugHeld = !saving && (mode == .pluggedOnly || mode == .always)
        for (button, path, row) in options {
            let profile = settings[keyPath: path]
            let sleepTag = profile.sleepSeconds == 0 ? -1 : profile.sleepSeconds
            let tags = [Int(profile.key.rawValue), profile.idleSeconds, sleepTag]
            if !button.selectItem(withTag: tags[row]) { button.selectItem(at: 0) }
            let colHeld = (path == \SleepSettings.battery) ? battHeld : plugHeld
            let overridden = colHeld && (row == 0 || row == 2)
            let baseEnabled = (row == 0) ? (current?.keyMode != nil) : (current != nil)
            button.isEnabled = baseEnabled && !overridden
            if overridden {
                button.toolTip = "当前由上方「息屏保活」接管（短按仅息屏、不自动休眠）"
            } else if row == 0 {
                button.toolTip = current?.keyMode == nil ? "电源键自定义需要更新系统驱动" : nil
            } else {
                button.toolTip = nil
            }
        }
        for (button, path) in switches {
            button.state = settings[keyPath: path] ? .on : .off
            button.isEnabled = current != nil
        }
        for (button, path, live) in optSwitches {
            let effective = settings[keyPath: path] ?? live(current) ?? false
            button.state = effective ? .on : .off
            button.isEnabled = current != nil
        }
        state.stringValue = status
        state.toolTip = state.stringValue
        desktop.selectedSegment = DesktopController.shared.mode.rawValue
        desktop.isEnabled = DesktopController.shared.supported
        desktopState.stringValue = DesktopController.shared.status
        let enabled = IOKitReader.bool(IOKitReader.properties(ofClass: "Sm8750Dp"), hdmi120Key)
        hdmi120.state = enabled == true ? .on : .off
        hdmi120.isEnabled = enabled != nil
        if hdmi120Row.isHidden != (enabled == nil), let window, let content = window.contentView {
            hdmi120Row.isHidden = enabled == nil
            window.setContentSize(content.fittingSize)
        }
    }

    private func build() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        func add(_ row: NSView) {
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalToConstant: 438).isActive = true
        }
        func column(_ text: String) -> NSTextField {
            let field = Theme.label(text, size: 12, color: .secondaryLabelColor)
            field.alignment = .center
            field.widthAnchor.constraint(equalToConstant: 131).isActive = true
            return field
        }
        add(Theme.row([Theme.icon("power", size: 15), Theme.label("电源策略", size: 16, weight: .semibold),
                       Theme.spacer(), state]))
        keepAliveSeg.target = self
        keepAliveSeg.action = #selector(selectKeepAlive(_:))
        keepAliveSeg.controlSize = .large
        keepAliveSeg.segmentDistribution = .fillEqually
        keepAliveSeg.setAccessibilityLabel("息屏保活模式")
        add(PanelSection(rows: [
            Theme.row([Theme.icon("bolt.horizontal"), Theme.label("息屏保活"), Theme.spacer()]),
            keepAliveSeg
        ]))
        let times = [(30, "30 秒"), (60, "1 分钟"), (120, "2 分钟"), (300, "5 分钟"),
                     (600, "10 分钟"), (900, "15 分钟"), (1800, "30 分钟")]
        let fields = [
            ("短按电源键", [(0, "锁屏并休眠"), (1, "锁屏并息屏"), (2, "仅锁屏")]),
            ("自动息屏", [(0, "跟随系统")] + times),
            ("息屏后休眠", [(-1, "跟随系统")] + times)
        ]
        var rows = [Theme.row([Theme.spacer(), column("使用电池"), column("接入电源")])]
        let sources = [\SleepSettings.battery, \SleepSettings.plugged]
        for (index, field) in fields.enumerated() {
            var controls: [NSView] = [Theme.label(field.0), Theme.spacer()]
            for (source, path) in sources.enumerated() {
                let button = NSPopUpButton()
                button.controlSize = .large
                button.widthAnchor.constraint(equalToConstant: 131).isActive = true
                button.setAccessibilityLabel((source == 0 ? "使用电池" : "接入电源") + field.0)
                for (value, title) in field.1 {
                    button.addItem(withTitle: title)
                    button.lastItem?.tag = value
                }
                button.target = self
                button.action = #selector(select(_:))
                options.append((button, path, index))
                controls.append(button)
            }
            rows.append(Theme.row(controls))
        }
        add(PanelSection(rows: rows))
        func toggle(_ name: String, _ symbol: String, _ key: WritableKeyPath<SleepSettings, Bool>,
                    _ tip: String) -> NSStackView {
            let button = NSSwitch()
            button.target = self
            button.action = #selector(toggleOption(_:))
            button.setAccessibilityLabel(name)
            switches.append((button, key))
            let row = Theme.row([Theme.icon(symbol), Theme.label(name), Theme.spacer(), button], spacing: 9)
            row.toolTip = tip
            return row
        }
        func optToggle(_ name: String, _ symbol: String, _ key: WritableKeyPath<SleepSettings, Bool?>,
                       live: @escaping (SleepReport?) -> Bool?, _ tip: String) -> NSStackView {
            let button = NSSwitch()
            button.target = self
            button.action = #selector(toggleOptOption(_:))
            button.setAccessibilityLabel(name)
            optSwitches.append((button, key, live))
            let row = Theme.row([Theme.icon(symbol), Theme.label(name), Theme.spacer(), button], spacing: 9)
            row.toolTip = tip
            return row
        }
        add(PanelSection(rows: [
            toggle("传输文件时自动防休眠", "arrow.up.arrow.down", \.protectTransfers, "按网络和磁盘读写速度判断，传输结束 30 秒后恢复"),
            toggle("播放音频时允许息屏", "speaker.wave.2", \.protectAudio, "音频输出活跃时阻止休眠，屏幕仍可按时关闭"),
            toggle("电量 ≤10% 强制允许深睡", "battery.25percent", \.saveAtLowCharge, "电池不超过 10% 时暂停保持运行，最长 2 分钟息屏，息屏 1 分钟后休眠")
        ]))
        add(PanelSection(rows: [
            toggle("息屏保活自动开启低电量模式", "leaf", \.darkLowPowerMode, "息屏保活期间自动打开 macOS 低电量模式压制后台同步与索引，亮屏立即恢复"),
            optToggle("关闭 Power Nap 后台唤醒", "moon.zzz", \.disablePowerNap, live: { $0?.powerNapDisabled },
                      "关闭系统息屏后的 Power Nap 定期后台同步与唤醒"),
            optToggle("暂停 Spotlight 后台索引", "magnifyingglass", \.disableSpotlightIndexing, live: { $0?.spotlightDisabled },
                      "暂停磁盘后台索引减少息屏读写耗电，随时可重新开启")
        ]))
        desktop.target = self
        desktop.action = #selector(selectDesktop(_:))
        desktop.controlSize = .large
        desktop.segmentDistribution = .fillEqually
        desktop.setAccessibilityLabel("连接外接显示器时")
        hdmi120.target = self
        hdmi120.action = #selector(toggleHDMI120(_:))
        hdmi120.setAccessibilityLabel("补充 HDMI 1080p 120 Hz 选项")
        hdmi120Row.toolTip = "仅本次连接有效。开启后可在「系统设置 → 显示器」选择 120 Hz。若外屏黑屏，重新插拔扩展坞即可恢复。"
        hdmi120Row.isHidden = true
        add(PanelSection(rows: [
            Theme.row([Theme.icon("display.2"), Theme.label("外接显示器"), Theme.spacer(), desktopState]),
            desktop,
            hdmi120Row,
            toggle("外接键鼠唤亮", "keyboard", \.wakeWithKeyboard, "连接 USB 或蓝牙键鼠时保持运行，按键或移动鼠标唤亮屏幕")
        ]))
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: stack.fittingSize),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "显示与休眠"
        w.isReleasedWhenClosed = false
        w.contentView = stack
        w.center()
        window = w
    }

    @objc private func toggleHDMI120(_ sender: NSSwitch) {
        sender.isEnabled = false
        if !IOKitReader.setProperty(ofClass: "Sm8750Dp", key: hdmi120Key, value: sender.state == .on) {
            refresh()
            NSSound.beep()
        }
    }

    @objc private func selectKeepAlive(_ sender: NSSegmentedControl) {
        guard let mode = SleepSettings.KeepAliveMode(rawValue: sender.selectedSegment) else { return }
        change { settings in
            settings.keepAliveMode = mode
            if settings.battery.sleepSeconds == 0 { settings.battery.sleepSeconds = -1 }
            if settings.plugged.sleepSeconds == 0 { settings.plugged.sleepSeconds = -1 }
        }
    }

    @objc private func selectDesktop(_ sender: NSSegmentedControl) {
        guard let mode = DesktopController.Mode(rawValue: sender.selectedSegment) else { return }
        DesktopController.shared.choose(mode)
        refresh()
    }

    @objc private func select(_ sender: NSPopUpButton) {
        guard let choice = options.first(where: { $0.button === sender }) else { return }
        change { settings in
            let value = sender.selectedTag()
            switch choice.row {
            case 0: settings[keyPath: choice.path].key = ShortPress(rawValue: Int32(value))!
            case 1: settings[keyPath: choice.path].idleSeconds = value
            default: settings[keyPath: choice.path].sleepSeconds = value
            }
        }
    }

    @objc private func toggleOption(_ sender: NSSwitch) {
        guard let entry = switches.first(where: { $0.button === sender }) else { return }
        change { $0[keyPath: entry.path] = sender.state == .on }
    }

    @objc private func toggleOptOption(_ sender: NSSwitch) {
        guard let entry = optSwitches.first(where: { $0.button === sender }) else { return }
        change { $0[keyPath: entry.path] = sender.state == .on }
    }
}

// MARK: - Erhai power key
// Sm8750Policy handles short taps itself. HID Power goes down after 1500 ms.
// Keep the two actions mutually exclusive, even if the main queue is busy.
private struct PowerGesture {
    static let menuDelay = 1.25
    enum Action: Equatable { case none, cue, siri, menu }
    private(set) var start: TimeInterval?
    private var assistant = false
    private var shown = false

    mutating func down(at time: TimeInterval, siri: Bool) -> Action {
        guard start == nil else { return .none }
        start = time
        assistant = siri
        return siri ? .cue : .none
    }

    mutating func deadline() -> Action {
        guard start != nil, !shown else { return .none }
        shown = true
        return .menu
    }

    mutating func up(at time: TimeInterval, siri: Bool) -> Action {
        defer { self = Self() }
        guard let start, time >= start, !shown else { return .none }
        if time - start >= Self.menuDelay { return .menu }
        // Ignore the instantaneous down/up fallback when the policy declines a tap.
        return assistant && siri && time - start >= 0.025 ? .siri : .none
    }
}

// hidutil operates on the event service, after the raw input callback. Suppress
// loginwindow's default sleep action only on this consumer-control device.
private enum PowerMapping {
    private static let match = #"{"VendorID":6900,"ProductID":20546,"Transport":"SPMI","PrimaryUsagePage":12,"PrimaryUsage":1}"#
    private static let rules = #"{"UserKeyMapping":[{"HIDKeyboardModifierMappingSrc":0xC00000030,"HIDKeyboardModifierMappingDst":0x700000000}]}"#
    enum State { case empty, ours, other }
    static func state(_ output: String?) -> State {
        guard let compact = output?.filter({ !$0.isWhitespace }),
              compact.hasPrefix("RegistryIDKeyValue"),
              let index = compact.range(of:"UserKeyMapping"),
              UInt64(compact["RegistryIDKeyValue".endIndex..<index.lowerBound], radix:16) != nil else { return .other }
        switch compact[index.upperBound...] {
        case "(null)", "()": return .empty
        case "({HIDKeyboardModifierMappingDst=30064771072;HIDKeyboardModifierMappingSrc=51539607600;})",
             "({HIDKeyboardModifierMappingSrc=51539607600;HIDKeyboardModifierMappingDst=30064771072;})": return .ours
        default: return .other
        }
    }

    private static func property(_ operation: String, _ value: String) -> String? {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath:"/usr/bin/hidutil")
        p.arguments = ["property","--matching",match,operation,value]
        p.standardOutput = pipe
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? String(data:data, encoding:.utf8) : nil
    }

    static func install() -> Bool {
        switch state(property("--get","UserKeyMapping")) {
        case .ours: return true
        case .empty: return state(property("--set",rules)) == .ours
        case .other: return false // Never replace another mapping.
        }
    }

    static func restore() {
        if state(property("--get","UserKeyMapping")) == .ours {
            _ = property("--set",#"{"UserKeyMapping":[]}"#)
        }
    }
}

@MainActor
private final class PowerButton: NSButton {
    private let glyph = NSImageView()
    private let caption = Theme.label("", size:18, weight:.medium, color:.white)

    init(_ name: String, symbol: String, tag: Int, target: AnyObject, action: Selector) {
        super.init(frame:.zero)
        self.tag = tag
        self.target = target
        self.action = action
        title = ""
        isBordered = false
        focusRingType = .none
        setAccessibilityLabel(name)
        glyph.image = Theme.symbol(symbol,size:tag == 0 ? 22 : 43,weight:.medium)
        glyph.imageScaling = .scaleProportionallyUpOrDown
        glyph.contentTintColor = tag == 2 ? .systemRed : .white
        caption.stringValue = name
        caption.alignment = .center
        addSubview(glyph)
        addSubview(caption)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    private var disk: NSRect {
        let size = bounds.height - (tag == 0 ? 30 : 42)
        return NSRect(x:(bounds.width-size)/2,y:bounds.height-size,width:size,height:size)
    }
    override func layout() {
        super.layout()
        let pad = disk.width * 0.28
        glyph.frame = disk.insetBy(dx:pad,dy:pad)
        caption.font = .systemFont(ofSize:tag == 0 ? 15 : 18, weight:.medium)
        caption.frame = NSRect(x:0,y:0,width:bounds.width,height:tag == 0 ? 22 : 26)
    }
    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn:disk.insetBy(dx:1,dy:1))
        NSColor.white.withAlphaComponent(isHighlighted ? 0.32 : 0.13).setFill()
        circle.fill()
        NSColor.white.withAlphaComponent(0.22).setStroke()
        circle.lineWidth = 1
        circle.stroke()
    }
}

@MainActor
private final class PowerSurface: NSVisualEffectView {
    private let shade = NSView()
    private var choices: [PowerButton] = []
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.orderOut(nil) }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit === shade ? self : hit
    }
    func configure(_ buttons: [PowerButton]) {
        material = .fullScreenUI
        blendingMode = .behindWindow
        state = .active
        appearance = NSAppearance(named:.darkAqua)
        shade.wantsLayer = true
        shade.layer?.backgroundColor = NSColor(white:0.025,alpha:0.52).cgColor
        addSubview(shade)
        choices = buttons
        buttons.forEach { addSubview($0) }
        needsLayout = true
    }
    override func layout() {
        super.layout()
        shade.frame = bounds
        guard choices.count == 3 else { return }
        let d = min(124, bounds.width * 0.26, bounds.height * 0.23)
        let w = max(102, d+8)
        let gap = min(112, max(16, bounds.width * 0.12))
        let middle = bounds.midY + min(30, bounds.height * 0.06)
        let cancel = min(64, bounds.height * 0.13)
        for (i,b) in choices.enumerated() {
            let frame: NSRect
            if i == 2 {
                frame = NSRect(x:bounds.midX-54,y:min(86, bounds.height * 0.095),width:108,height:cancel+30)
            } else {
                let x = bounds.midX + (i == 0 ? -gap/2-w : gap/2)
                frame = NSRect(x:x,y:middle-(d+42)/2,width:w,height:d+42)
            }
            if b.frame != frame.integral { b.frame = frame.integral }
        }
    }
}

@MainActor
private final class PowerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { orderOut(nil) }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor
private final class PowerHold: NSObject {
    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
    private var monitoring = false
    private var mapped = false
    private var gesture = PowerGesture()
    private var timer: Timer?
    private var menu: PowerPanel?
    var desktop: () -> Bool = { false }
    var closePopover: () -> Void = {}
    private let assistant = UserDefaults(suiteName:"com.apple.assistant.support")
    private var siriEnabled: Bool {
        assistant?.bool(forKey:"Assistant Enabled") == true &&
        FileManager.default.fileExists(atPath:"/System/Applications/Siri.app")
    }
    private var available: Bool {
        guard desktop(), let d = CGSessionCopyCurrentDictionary() as? [String:Any] else { return false }
        return d[kCGSessionOnConsoleKey as String] as? Bool == true &&
               d[kCGSessionLoginDoneKey as String] as? Bool == true &&
               d["CGSSessionScreenIsLocked"] as? Bool != true
    }

    func start() {
        let policy = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("Sm8750Policy"))
        guard policy != IO_OBJECT_NULL else { return }
        IOObjectRelease(policy)
        let match: [String:Any] = [kIOHIDVendorIDKey:0x1af4, kIOHIDProductIDKey:0x5042,
            kIOHIDTransportKey:"SPMI", kIOHIDPrimaryUsagePageKey:12, kIOHIDPrimaryUsageKey:1]
        IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)
        IOHIDManagerSetInputValueMatching(manager,
            [kIOHIDElementUsagePageKey:12,kIOHIDElementUsageKey:48] as CFDictionary)
        IOHIDManagerRegisterInputValueCallback(manager, { context,result,_,value in
            guard result == kIOReturnSuccess, let context else { return }
            let el = IOHIDValueGetElement(value)
            guard IOHIDElementGetUsagePage(el) == 12, IOHIDElementGetUsage(el) == 48 else { return }
            let pressed = IOHIDValueGetIntegerValue(value) != 0
            MainActor.assumeIsolated {
                Unmanaged<PowerHold>.fromOpaque(context).takeUnretainedValue().receive(pressed)
            }
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerScheduleWithRunLoop(manager,CFRunLoopGetMain(),CFRunLoopMode.commonModes.rawValue)
        monitoring = true
        guard IOHIDManagerOpen(manager,0) == kIOReturnSuccess,
              let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, devices.count == 1 else {
            stop()
            return
        }
        NotificationCenter.default.addObserver(self,selector:#selector(displayChanged(_:)),
            name:NSApplication.didChangeScreenParametersNotification,object:nil)
        mapped = PowerMapping.install()
        if !mapped { NSLog("EldenStatus: Erhai power key mapping unavailable, leaving macOS in control") }
    }

    func stop() {
        reset()
        guard monitoring else { return }
        IOHIDManagerRegisterInputValueCallback(manager,nil,nil)
        IOHIDManagerUnscheduleFromRunLoop(manager,CFRunLoopGetMain(),CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(manager,0)
        NotificationCenter.default.removeObserver(self)
        monitoring = false
        if mapped { PowerMapping.restore(); mapped = false }
    }

    func reset() {
        timer?.invalidate()
        timer = nil
        gesture = PowerGesture()
        menu?.orderOut(nil)
    }

    private func receive(_ pressed: Bool) {
        guard mapped, available else { reset(); return }
        let now = ProcessInfo.processInfo.systemUptime
        if pressed {
            guard gesture.start == nil else { return }
            let action = gesture.down(at:now, siri:siriEnabled)
            let t = Timer(fire:Date(timeIntervalSinceNow:PowerGesture.menuDelay),interval:0,repeats:false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.gesture.start == now else { return }
                    guard self.available else { self.reset(); return }
                    self.performGesture(self.gesture.deadline())
                }
            }
            timer = t
            RunLoop.main.add(t,forMode:.common)
            performGesture(action)
        } else {
            timer?.invalidate()
            timer = nil
            performGesture(gesture.up(at:now, siri:siriEnabled))
        }
    }

    private func performGesture(_ action: PowerGesture.Action) {
        switch action {
        case .none: break
        case .cue: pulse(2)
        case .siri:
            menu?.orderOut(nil)
            closePopover()
            NSWorkspace.shared.open(URL(fileURLWithPath:"/System/Applications/Siri.app"))
        case .menu:
            closePopover()
            pulse(3)
            let panel = menu ?? makeMenu()
            menu = panel
            guard let screen = NSScreen.main else { return }
            panel.setFrame(screen.frame,display:true)
            panel.orderFrontRegardless()
            panel.makeKey()
            DispatchQueue.main.asyncAfter(deadline:.now()+0.35) { [weak panel] in
                guard let panel, panel.isVisible else { return }
                NSLog("EldenStatus power menu visible %d x %d, on screen %d",
                      Int(panel.frame.width),Int(panel.frame.height),panel.occlusionState.contains(.visible) ? 1 : 0)
            }
        }
    }

    private func pulse(_ preset: Int) {
        DispatchQueue.global(qos:.userInitiated).async {
            let service = IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching("ErhaiButtons"))
            guard service != IO_OBJECT_NULL else { return }
            defer { IOObjectRelease(service) }
            _ = IORegistryEntrySetCFProperties(service,["elden-haptic-pulse":NSNumber(value:preset)] as NSDictionary)
        }
    }

    func makeMenu() -> PowerPanel {
        let bounds = NSScreen.main?.frame ?? NSRect(x:0,y:0,width:800,height:600)
        let panel = PowerPanel(contentRect:bounds, styleMask:[.borderless,.nonactivatingPanel], backing:.buffered, defer:false)
        panel.title = "电源"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isReleasedWhenClosed = false
        panel.hasShadow = false
        // Keep the overlay visible when Siri or a foreground app reclaims focus.
        // Only explicit dismissal or a session/display transition should close it.
        panel.hidesOnDeactivate = false
        panel.canBecomeVisibleWithoutLogin = false
        panel.level = NSWindow.Level(rawValue:Int(CGWindowLevelForKey(.assistiveTechHighWindow))+3)
        panel.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle]
        let surface = PowerSurface(frame:NSRect(origin:.zero,size:bounds.size))
        let restart = PowerButton("重新启动",symbol:"arrow.clockwise",tag:1,target:self,action:#selector(requestDialog(_:)))
        let shutdown = PowerButton("关机",symbol:"power",tag:2,target:self,action:#selector(requestDialog(_:)))
        let cancel = PowerButton("取消",symbol:"xmark",tag:0,target:panel,action:#selector(NSResponder.cancelOperation(_:)))
        cancel.keyEquivalent = "\u{1b}"
        surface.configure([restart,shutdown,cancel])
        panel.contentView = surface
        return panel
    }

    @objc private func displayChanged(_ notification: Notification) {
        guard let menu, menu.isVisible else { return }
        guard available, let screen = NSScreen.main else { reset(); return }
        menu.setFrame(screen.frame,display:true)
    }

    @objc private func requestDialog(_ sender: NSButton) {
        guard let menu, sender.window === menu, menu.isVisible, available, gesture.start == nil,
              sender.tag == 1 || sender.tag == 2 else { return }
        menu.orderOut(nil)
        let eventID = sender.tag == 1 ? kAEShowRestartDialog : kAEShowShutdownDialog
        do {
            try Self.dialog(eventID).sendEvent(options:[.noReply],timeout:2)
        } catch {
            let alert = NSAlert(error:error)
            alert.messageText = "无法打开系统确认窗口"
            alert.informativeText = "请通过苹果菜单选择“重新启动”或“关机”。"
            alert.runModal()
        }
    }

    // Request only the normal loginwindow confirmation. Never send an immediate
    // shutdown/restart or a timed power-off, even if the button is held forever.
    static func dialog(_ eventID: OSType) -> NSAppleEventDescriptor {
        var psn = ProcessSerialNumber(highLongOfPSN:0,lowLongOfPSN:UInt32(kSystemProcess))
        let target = NSAppleEventDescriptor(descriptorType:DescType(typeProcessSerialNumber),
            bytes:&psn,length:MemoryLayout<ProcessSerialNumber>.size)
        return NSAppleEventDescriptor(eventClass:AEEventClass(kCoreEventClass),eventID:AEEventID(eventID),
            targetDescriptor:target,returnID:AEReturnID(kAutoGenerateReturnID),transactionID:AETransactionID(kAnyTransactionID))
    }
}

// MARK: - Application Delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private let panelVC = StatusPopoverController()
    private var timer: Timer?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var resignKeyObserver: NSObjectProtocol?
    private var closing = false
    private var closingEventTime: TimeInterval = -1
    private var displaySleeping = false
    private var sessionActive = true
    private let powerHold = PowerHold()
    private let preferences = StatusPreferences()
    private var barWidth: CGFloat = 0
    private var pendingBarWidth: CGFloat?
    private var lastPluginBarKey: String = ""
    private let automationEvaluator = AutomationEvaluator(cooldownSeconds: 2.0)
    private var pluginMenubarItems: [String: NSStatusItem] = [:]
    private var pluginMenubarActions: [String: (pluginId: String, actionId: String)] = [:]
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var daemonSyncTasks: [DispatchWorkItem] = []

    private var showingPadAlert = false

    @objc private func padAccessDenied(_ notification: Notification) {
        DesktopController.shared.padAccessDenied()
        HelperSupervisor.shared.stopPad()
        guard !showingPadAlert, sessionActive, !displaySleeping else { return }
        showingPadAlert = true
        defer { showingPadAlert = false }
        closePanel()
        let alert = NSAlert()
        let ownerApp = HelperSupervisor.shared.padWorkerURL != nil ? PermissionGuide.hostAppName : "EldenPad"
        alert.messageText = "触控板模式需要授权"
        alert.informativeText = """
        已回到直接触控。请前往“系统设置 → 隐私与安全性 → 系统与App保护覆盖”，允许「\(ownerApp)」控制指针。

        开启权限后，请回到状态中心重新选择“触控板”，或在“显示与休眠”里重新选择“黑屏触控板”。
        """
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        EldenLockManager.shared.start()
        NotificationCenter.default.addObserver(DesktopController.shared,
            selector: #selector(DesktopController.displayChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(DesktopController.shared,
            selector: #selector(DesktopController.displayChanged),
            name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        powerHold.desktop = { [weak self] in
            guard let self else { return false }
            return self.sessionActive && !self.displaySleeping
        }
        powerHold.closePopover = { [weak self] in self?.closePanel() }
        powerHold.start()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            btn.imagePosition = .imageLeading
            btn.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            btn.lineBreakMode = .byTruncatingTail
            (btn.cell as? NSButtonCell)?.usesSingleLineMode = true
            preferences.changed = { [weak self] in
                self?.barWidth = 0
                self?.refresh()
            }
            panelVC.preferencesProvider = { [weak self] in self?.preferences }
            panelVC.openPreferences = { [weak self] in
                self?.closePanel()
                DispatchQueue.main.async { self?.preferences.show() }
            }
            btn.target = self
            btn.sendAction(on: [.leftMouseDown, .rightMouseDown])
            btn.action = #selector(togglePopover(_:))
        }

        popover.contentViewController = panelVC
        panelVC.dismiss = { [weak self] in self?.closePanel() }
        panelVC.onAppearanceChange = { [weak self] appearance in
            self?.popover.appearance = appearance
        }
        popover.delegate = self
        popover.behavior = .transient
        popover.animates = true

        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(togglePopover(_:)),
            name: NSNotification.Name("org.elden.EldenStatus.toggle"), object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(padAccessDenied(_:)),
            name: .init("org.elden.EldenPad.postAccessDenied"), object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            HelperSupervisor.shared, selector: #selector(HelperSupervisor.handleKeyboardRestartRequest(_:)),
            name: .init("org.elden.EldenKeyboard.requestRestart"), object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            HelperSupervisor.shared, selector: #selector(HelperSupervisor.handleOpenCenterUINotification(_:)),
            name: .init("org.elden.EldenCenter.openCenterUI"), object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            HelperSupervisor.shared, selector: #selector(HelperSupervisor.handleOpenUnlockUINotification(_:)),
            name: .init("org.elden.EldenCenter.openUnlockUI"), object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(handleReloadLayout(_:)),
            name: EldenPluginPaths.reloadLayoutNotificationName, object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(handleReloadLayout(_:)),
            name: EldenPluginPaths.reloadSlotsNotificationName, object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(handleReloadLayout(_:)),
            name: EldenPluginPaths.safeModeNotificationName, object: nil
        )
        HelperSupervisor.shared.startManagedKeyboardIfEligible(show: false)
        // If user interactively double-clicked EldenCenter.app (not LaunchAgent --background), open main UI window.
        if HelperSupervisor.shared.centerUIURL != nil && !CommandLine.arguments.contains("--background") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                HelperSupervisor.shared.openCenterUI(section: EldenStatusMain.initialSection)
            }
        }
        panelVC.onRequestShowBootSwitch = { [weak self] in
            guard let self, let btn = self.statusItem.button else { return }
            if !self.popover.isShown {
                self.togglePopover(btn)
            }
            self.panelVC.openBootSwitchPageFromBroker()
        }
        SlotManager.shared.onFallbackTriggered = { notice in
            PluginOverlayHUD.shared.show(EldenPluginOverlaySpec(
                title: "已回退官方默认",
                subtitle: "\(notice.failedPluginName)：\(notice.reason)",
                symbol: "exclamationmark.shield",
                durationMs: 3200
            ))
            if notice.slot == EldenPluginSlot.slotKeyboard.rawValue {
                HelperSupervisor.shared.startManagedKeyboardIfEligible(show: true, bypassSlotOverride: true)
            } else if notice.slot == EldenPluginSlot.slotTrackpad.rawValue {
                HelperSupervisor.shared.stopPad()
            }
            PluginSupervisor.shared.onUIUpdated?()
        }
        SlotManager.shared.onSecureFieldFallbackChanged = { fallbackActive in
            if fallbackActive {
                _ = PluginSupervisor.shared.dispatchSlotEvent(slot: .slotKeyboard, event: "slot.keyboard.hide")
                HelperSupervisor.shared.startManagedKeyboardIfEligible(show: true, bypassSlotOverride: true)
            } else {
                let activeId = PluginSupervisor.shared.activeSlotProviderId(for: .slotKeyboard)
                if activeId != EldenPluginSlot.slotKeyboard.defaultBuiltinId {
                    DistributedNotificationCenter.default().postNotificationName(
                        NSNotification.Name("org.elden.EldenKeyboard.hide"), object: nil, userInfo: nil, deliverImmediately: true
                    )
                }
            }
        }
        lifecycleObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    PluginSupervisor.shared.broadcastDisplay(PluginSupervisor.collectCurrentDisplayObservation())
                    self?.evaluateAutomationIfNeeded()
                }
            }
        )
        PluginSupervisor.shared.telemetryProvider = { [weak self] in
            self?.lastTelemetrySnapshot.toPluginDictionary() ?? EldenSnapshot.collect().toPluginDictionary()
        }
        PluginSupervisor.shared.systemControlHandler = { [weak self] req in
            guard let self else { return .failure(.init(code: "host_unavailable")) }
            return self.panelVC.applyPluginSystemControl(req)
        }
        PluginSupervisor.shared.onUIUpdated = { [weak self] in
            guard let self else { return }
            // NEVER call self.refresh() / broadcastTelemetry() or reset barWidth unconditionally here
            // (prevents feedback loops and horizontal popover shifting while open).
            self.panelVC.refreshPluginUI()
            self.updateStatusBarTitleOnly()
        }
        PluginSupervisor.shared.start()
        let wsnc = NSWorkspace.shared.notificationCenter
        lifecycleObservers.append(wsnc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.closePanel() }
        })
        wsnc.addObserver(
            self, selector: #selector(frontAppChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil
        )
        lifecycleObservers.append(
            wsnc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.setPollingSuspended(displaySleep: true) }
            }
        )
        lifecycleObservers.append(
            wsnc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.setPollingSuspended(displaySleep: true) }
            }
        )
        lifecycleObservers.append(
            wsnc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.setPollingSuspended(displaySleep: false) }
            }
        )
        lifecycleObservers.append(
            wsnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.setPollingSuspended(displaySleep: false) }
            }
        )
        lifecycleObservers.append(
            wsnc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.setSessionActive(false) }
            }
        )
        lifecycleObservers.append(
            wsnc.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.setSessionActive(true) }
            }
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(powerStateChanged(_:)),
            name: NSNotification.Name.NSProcessInfoPowerStateDidChange, object: nil
        )
        writeRefreshHint()
        let refreshCfg = (try? Data(contentsOf: URL(fileURLWithPath: "/Users/Shared/elden-refresh.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let bootRefreshMode = (refreshCfg?["mode"] as? String) ?? "auto"
        let bootDailyHz = (refreshCfg?["daily_hz"] as? Int) ?? 120
        DisplayRefreshSync.syncIfNeeded(configMode: bootRefreshMode, dailyHz: bootDailyHz)

        refresh()
        rescheduleTimer()
    }

    func applicationDidResignActive(_ notification: Notification) { closePanel() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if HelperSupervisor.shared.centerUIURL != nil {
            HelperSupervisor.shared.openCenterUI()
            return false
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        cancelDaemonRefreshSync()
        let wsnc = NSWorkspace.shared.notificationCenter
        for obs in lifecycleObservers { wsnc.removeObserver(obs) }
        lifecycleObservers.removeAll()
        removePanelMonitors()
        for (_, item) in pluginMenubarItems {
            NSStatusBar.system.removeStatusItem(item)
        }
        pluginMenubarItems.removeAll()
        pluginMenubarActions.removeAll()
        DesktopController.shared.restore()
        PluginSupervisor.shared.stopAll()
        HelperSupervisor.shared.stopAll()
        powerHold.stop()
        EldenLockManager.shared.stop()
    }

    private func setPollingSuspended(displaySleep: Bool) {
        if displaySleep {
            powerHold.reset()
            panelVC.stopAlwaysOn()
            closePanel()
            cancelDaemonRefreshSync()
        }
        let wasSleeping = displaySleeping
        displaySleeping = displaySleep
        if displaySleep {
            DesktopController.shared.restore()
            HelperSupervisor.shared.suspendPad()
        } else if sessionActive {
            DesktopController.shared.resume()
            HelperSupervisor.shared.resumePadIfNeeded()
        }
        rescheduleTimer()
        if !displaySleeping && sessionActive {
            refresh()
            if wasSleeping { ShaderCacheWakePreloader.triggerIfEligible() }
        }
    }

    private func setSessionActive(_ active: Bool) {
        let wasActive = sessionActive
        if !active { powerHold.reset(); closePanel(); cancelDaemonRefreshSync() }
        sessionActive = active
        if !active {
            DesktopController.shared.restore()
            HelperSupervisor.shared.suspendPad()
        } else if !displaySleeping {
            DesktopController.shared.resume()
            HelperSupervisor.shared.resumePadIfNeeded()
        }
        rescheduleTimer()
        if !displaySleeping && sessionActive {
            refresh()
            if !wasActive { ShaderCacheWakePreloader.triggerIfEligible() }
        }
    }

    private func cancelDaemonRefreshSync() {
        for task in daemonSyncTasks { task.cancel() }
        daemonSyncTasks.removeAll()
    }

    private func syncDisplayRefreshFromDaemon() {
        guard !displaySleeping && sessionActive else { return }
        let st = EldenSnapshot.readRefreshDaemonStateCached()
        DisplayRefreshSync.syncFromDaemon(
            daemonHz: st.activeHz,
            daemonConfigMode: st.configMode,
            daemonReason: st.reason,
            idleDropped: st.idleDropped,
            displayOn: st.displayOn
        )
    }

    private func scheduleDaemonRefreshSync() {
        cancelDaemonRefreshSync()
        guard !displaySleeping && sessionActive else { return }
        // Probe at +0.6s (after elden-refreshd 0.5s hint pickup) to arm dwell, and +1.8s to commit
        // once the target Hz stays stable across the 1.0s debounce window.
        for delay in [0.6, 1.8] {
            let item = DispatchWorkItem { [weak self] in
                Task { @MainActor in self?.syncDisplayRefreshFromDaemon() }
            }
            daemonSyncTasks.append(item)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func rescheduleTimer() {
        timer?.invalidate()
        timer = nil
        guard !displaySleeping && sessionActive else { return }
        let interval: TimeInterval = popover.isShown ? 1.5 : 5.0
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        t.tolerance = popover.isShown ? 0.2 : 1.0
        timer = t
    }

    private var lastTelemetrySnapshot = EldenSnapshot()
    private var lastKnownAxTrusted: Bool = AXIsProcessTrusted()

    private func updateStatusBarTitleOnly() {
        let s = lastTelemetrySnapshot
        let fields = preferences.layout.visible
        guard let btn = statusItem.button else { return }
        let baseTitle = preferences.layout.title(s)
        let pluginSegs = PluginSupervisor.shared.statusBarSegments
        let title: NSAttributedString
        if pluginSegs.isEmpty {
            title = baseTitle
        } else {
            let combined = NSMutableAttributedString(attributedString: baseTitle)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            ]
            for (_, seg) in pluginSegs {
                let text = seg.sanitizedText
                if !text.isEmpty {
                    combined.append(NSAttributedString(string: " · " + text, attributes: attrs))
                }
            }
            title = combined
        }
        if !btn.attributedTitle.isEqual(to: title) { btn.attributedTitle = title }
        let pluginKey = pluginSegs.map(\.pluginId).joined(separator: "|")
        let pluginLayoutChanged = (pluginKey != lastPluginBarKey)
        if pluginLayoutChanged { lastPluginBarKey = pluginKey }

        // Pre-allocate worst-case width for built-in fields (+65.0W / 100% / 165Hz) plus actual plugin
        // segment width so normal power fluctuations NEVER resize statusItem.length or shift the popover,
        // while toggling a plugin status bar segment immediately expands/shrinks cleanly on a single line.
        let baseStable = preferences.layout.stableTitleWidth()
        let baseActual = ceil(baseTitle.size().width)
        let extraPluginWidth = max(0, ceil(title.size().width) - baseActual)
        let rawTarget = max(26, max(baseStable + extraPluginWidth, ceil(title.size().width)) + 16)
        let quantizedTarget = ceil(rawTarget / 8.0) * 8.0

        if barWidth == 0 || pluginLayoutChanged || quantizedTarget > barWidth {
            barWidth = quantizedTarget
            statusItem.length = quantizedTarget
            pendingBarWidth = nil
        } else if quantizedTarget < barWidth - 16 {
            if popover.isShown {
                pendingBarWidth = quantizedTarget
            } else {
                barWidth = quantizedTarget
                statusItem.length = quantizedTarget
                pendingBarWidth = nil
            }
        }
        let description = fields.map { $0.value(s) }.joined(separator: "，")
        btn.setAccessibilityLabel("Y700 状态中心，" + description)
        btn.toolTip = description
        updatePluginMenubarItems()
    }

    private func updatePluginMenubarItems() {
        let safeMode = SlotManager.shared.isSafeModeActive
        if safeMode {
            if !pluginMenubarItems.isEmpty {
                for (_, item) in pluginMenubarItems {
                    NSStatusBar.system.removeStatusItem(item)
                }
                pluginMenubarItems.removeAll()
                pluginMenubarActions.removeAll()
            }
            return
        }
        var allowedIds: [String] = []
        var seen = Set<String>()
        for rawId in SlotManager.shared.store.enabledMenubarWidgets {
            if seen.insert(rawId).inserted {
                allowedIds.append(rawId)
                if allowedIds.count >= 4 { break }
            }
        }
        let allowedSet = Set(allowedIds)
        let activeEntries = PluginSupervisor.shared.menubarItems.filter { allowedSet.contains($0.pluginId) }
        let activeIds = Set(activeEntries.map(\.pluginId))

        // Remove stale or disabled items.
        for key in Array(pluginMenubarItems.keys) where !activeIds.contains(key) {
            if let old = pluginMenubarItems.removeValue(forKey: key) {
                NSStatusBar.system.removeStatusItem(old)
            }
            pluginMenubarActions.removeValue(forKey: key)
        }

        for entry in activeEntries {
            let statusItem: NSStatusItem
            if let existing = pluginMenubarItems[entry.pluginId] {
                statusItem = existing
            } else {
                let created = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                pluginMenubarItems[entry.pluginId] = created
                statusItem = created
            }
            guard let btn = statusItem.button else { continue }
            btn.identifier = NSUserInterfaceItemIdentifier(entry.pluginId)
            btn.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            btn.lineBreakMode = .byTruncatingTail
            (btn.cell as? NSButtonCell)?.usesSingleLineMode = true
            btn.title = entry.item.sanitizedText
            if let sym = entry.item.sanitizedSymbol,
               let img = NSImage(systemSymbolName: sym, accessibilityDescription: entry.item.tooltip ?? entry.item.sanitizedText) {
                img.isTemplate = true
                btn.image = img
                btn.imagePosition = entry.item.sanitizedText.isEmpty ? .imageOnly : .imageLeading
            } else {
                btn.image = nil
                btn.imagePosition = .noImage
            }
            btn.toolTip = entry.item.tooltip ?? entry.item.sanitizedText
            if let aid = entry.item.actionId, !aid.isEmpty {
                pluginMenubarActions[entry.pluginId] = (pluginId: entry.pluginId, actionId: aid)
                btn.target = self
                btn.action = #selector(pluginMenubarItemClicked(_:))
            } else {
                pluginMenubarActions.removeValue(forKey: entry.pluginId)
                btn.target = nil
                btn.action = nil
            }
        }
    }

    @objc private func pluginMenubarItemClicked(_ sender: NSStatusBarButton) {
        guard let key = sender.identifier?.rawValue,
              let meta = pluginMenubarActions[key] else { return }
        PluginSupervisor.shared.dispatchUIAction(pluginId: meta.pluginId, actionId: meta.actionId, value: true)
    }

    private func evaluateAutomationIfNeeded() {
        let safeMode = SlotManager.shared.isSafeModeActive
        if safeMode {
            automationEvaluator.reset()
            return
        }
        let profile = AutomationPackRegistry.activeProfile().spec
        guard !profile.rules.isEmpty else {
            automationEvaluator.reset()
            return
        }
        let ctx = AutomationContext(
            frontBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
            externalDisplayConnected: NSScreen.screens.count > 1,
            onACPower: lastTelemetrySnapshot.externalConnected,
            hourOfDay: Calendar.current.component(.hour, from: Date())
        )
        let actions = automationEvaluator.evaluate(profile: profile, context: ctx, safeMode: false)
        guard !actions.isEmpty else { return }
        for action in actions {
            switch action.op {
            case "refresh.set":
                if EldenPluginSystemControlGate.allowedRefreshModes.contains(action.value.lowercased()) {
                    _ = panelVC.applyPluginSystemControl(.refreshSet(mode: action.value.lowercased()))
                }
            case "performance.set":
                if EldenPluginSystemControlGate.allowedProfiles.contains(action.value.lowercased()) {
                    _ = panelVC.applyPluginSystemControl(.performanceSet(profile: action.value.lowercased()))
                }
            case "wifi_low_latency.set":
                if EldenPluginSystemControlGate.allowedWifiModes.contains(action.value.lowercased()) {
                    _ = panelVC.applyPluginSystemControl(.wifiLowLatencySet(mode: action.value.lowercased()))
                }
            case "sleep_save.set":
                let enabled = (action.value == "1" || action.value.lowercased() == "true" || action.value.lowercased() == "on")
                _ = panelVC.applyPluginSystemControl(.sleepSaveSet(enabled: enabled))
            case "brightness.set":
                if let val = Double(action.value), val.isFinite {
                    _ = panelVC.applyPluginSystemControl(.brightnessSet(level: min(1.0, max(0.0, val))))
                }
            case "volume.set":
                if let val = Double(action.value), val.isFinite {
                    _ = panelVC.applyPluginSystemControl(.volumeSet(level: min(1.0, max(0.0, val))))
                }
            case "center.theme.set":
                SlotManager.shared.select(action.value, for: .centerTheme)
            case "keyboard.theme.set":
                SlotManager.shared.select(action.value, for: .keyboardTheme)
            case "charge_limit.set":
                if let pct = Int(action.value), (50...100).contains(pct) {
                    _ = IOKitReader.setProperty(ofClass: "ErhaiPower", key: "EldenChargeLimitPercent", value: NSNumber(value: pct))
                }
            default:
                break
            }
        }
    }

    private func refresh() {
        // If user just granted Accessibility in System Settings, immediately respawn hosted keyboard worker
        // so its CGPreflightPostEventAccess() cache picks up the new grant on the first try.
        let nowAxTrusted = AXIsProcessTrusted()
        if !lastKnownAxTrusted && nowAxTrusted {
            lastKnownAxTrusted = true
            if HelperSupervisor.shared.kbdWorkerURL != nil {
                HelperSupervisor.shared.handleKeyboardRestartRequest(
                    Notification(name: NSNotification.Name("org.elden.EldenKeyboard.requestRestart"))
                )
            }
        } else {
            lastKnownAxTrusted = nowAxTrusted
        }

        syncDisplayRefreshFromDaemon()
        let fields = preferences.layout.visible
        panelVC.checkAlwaysOn()
        DesktopController.shared.reconcile()
        let s = popover.isShown ? EldenSnapshot.collect() : EldenSnapshot.collectMenuBar(
            thermal: fields.contains(.cpu) || fields.contains(.skin))
        lastTelemetrySnapshot = s
        updateStatusBarTitleOnly()
        if preferences.isVisible { preferences.update(popover.isShown ? s : EldenSnapshot.collect()) }
        if SleepPreferences.shared.isVisible { SleepPreferences.shared.refresh() }
        if popover.isShown {
            panelVC.update(with: s)
        }
        PluginSupervisor.shared.broadcastTelemetry(s.toPluginDictionary())
        evaluateAutomationIfNeeded()
    }

    @objc private func handleReloadLayout(_ note: Notification) {
        automationEvaluator.reset()
        panelVC.reloadPopoverLayout()
        updatePluginMenubarItems()
    }

    @objc private func frontAppChanged(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app.processIdentifier != ProcessInfo.processInfo.processIdentifier { closePanel() }
        writeRefreshHint()
        scheduleDaemonRefreshSync()
        evaluateAutomationIfNeeded()
    }

    @objc private func powerStateChanged(_ note: Notification) {
        writeRefreshHint()
        scheduleDaemonRefreshSync()
        evaluateAutomationIfNeeded()
    }

    private func writeRefreshHint() {
        let front = NSWorkspace.shared.frontmostApplication
        let hint: [String: Any] = [
            "front_bundle": front?.bundleIdentifier ?? "",
            "front_name": front?.localizedName ?? "",
            "fullscreen": false,
            "low_power": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "updated_at": Date().timeIntervalSince1970,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: hint) {
            let path = "/Users/Shared/elden-refresh-hint.json"
            // Non-atomic direct write avoids sticky /Users/Shared rename EPERM (Pitfall #29)
            try? data.write(to: URL(fileURLWithPath: path))
            chmod(path, 0o666)
        }
    }

    private func closePanel() {
        guard popover.isShown, !closing else { return }
        popover.close()
    }

    private func removePanelMonitors() {
        if let m = globalMonitor { NSEvent.removeMonitor(m); globalMonitor = nil }
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
        if let obs = resignKeyObserver { NotificationCenter.default.removeObserver(obs); resignKeyObserver = nil }
    }

    func popoverWillClose(_ notification: Notification) {
        closing = true
        if let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .rightMouseDown {
            closingEventTime = event.timestamp
        }
        removePanelMonitors()
        statusItem.button?.highlight(false)
    }

    func popoverDidClose(_ notification: Notification) {
        closing = false
        if let pending = pendingBarWidth {
            pendingBarWidth = nil
            barWidth = pending
            statusItem.length = pending
        }
        rescheduleTimer()
    }

    func popoverDidShow(_ notification: Notification) {
        statusItem.button?.highlight(true)
    }

    private func isPointInsidePopoverOrAnchor(_ screenPoint: NSPoint) -> Bool {
        if let popFrame = panelVC.view.window?.frame, popFrame.contains(screenPoint) { return true }
        if let btnWin = statusItem.button?.window, btnWin.frame.contains(screenPoint) { return true }
        return false
    }

    private func monitorPanel() {
        removePanelMonitors()
        // Use standard click mask for global monitor (mixing .directTouch can suppress delivery on macOS 27.3).
        let mouseClicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseClicks) { [weak self] _ in
            guard let self, self.popover.isShown else { return }
            if !self.isPointInsidePopoverOrAnchor(NSEvent.mouseLocation) {
                self.closePanel()
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseClicks.union(.keyDown)) { [weak self] event in
            guard let self, self.popover.isShown else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    if !self.panelVC.handleEscapeKey() { self.closePanel() }
                    return nil
                }
                return event
            }
            if let window = event.window {
                if window === self.statusItem.button?.window ||
                   window === self.panelVC.view.window ||
                   window.parent === self.panelVC.view.window ||
                   window.level.rawValue >= NSWindow.Level.popUpMenu.rawValue {
                    return event
                }
                self.closePanel()
                return event
            }
            // Click landed outside all EldenStatus windows (e.g. desktop wallpaper).
            if !self.isPointInsidePopoverOrAnchor(NSEvent.mouseLocation) {
                self.closePanel()
            }
            return event
        }
        if let popWin = panelVC.view.window {
            resignKeyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: popWin,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.popover.isShown else { return }
                    // Keep open if an internal popup menu / NSPopUpButton dropdown is currently tracking.
                    let hasPopup = NSApp.windows.contains {
                        $0.isVisible && $0 !== popWin && $0.level.rawValue >= NSWindow.Level.popUpMenu.rawValue
                    }
                    if !hasPopup {
                        self.closePanel()
                    }
                }
            }
        }
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let btn = statusItem.button, !closing, sessionActive, !displaySleeping else { return }
        // A transient popover may have closed already while routing this same press.
        if sender is NSStatusBarButton, NSApp.currentEvent?.timestamp == closingEventTime { return }
        // Option-click is always an emergency bypass to open the official control center popover.
        let optionBypass = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        if !popover.isShown && !optionBypass && !SlotManager.shared.isSafeModeActive {
            let activeCC = PluginSupervisor.shared.activeSlotProviderId(for: .slotControlCenter)
            if activeCC != EldenPluginSlot.slotControlCenter.defaultBuiltinId,
               PluginSupervisor.shared.dispatchSlotEvent(slot: .slotControlCenter, event: "slot.control_center.toggle") {
                return
            }
        }
        if popover.isShown { closePanel(); return }
        panelVC.prepareToShow(from: btn)
        // Explicit ignoringOtherApps activation ensures LSUIElement popover becomes key window so
        // transient dismiss & didResignKey fire reliably when tapping outside on macOS 27.3.
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
        guard popover.isShown else { return }
        panelVC.view.window?.makeKeyAndOrderFront(nil)
        monitorPanel()
        rescheduleTimer()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.pathExtension.lowercased() == "eldenpack" {
            switch EldenPackInstaller.install(packURL: url) {
            case .success(let res):
                PluginSupervisor.shared.reloadPlugins()
                PluginOverlayHUD.shared.show(EldenPluginOverlaySpec(
                    title: "已安装插件包",
                    subtitle: "\(res.pluginId)（\(res.kind.displayName)）",
                    symbol: "shippingbox.fill",
                    durationMs: 2600
                ))
            case .failure(let err):
                PluginOverlayHUD.shared.show(EldenPluginOverlaySpec(
                    title: "安装 .eldenpack 失败",
                    subtitle: String(describing: err),
                    symbol: "exclamationmark.triangle.fill",
                    durationMs: 3200
                ))
            }
        }
        HelperSupervisor.shared.openCenterUI(section: "plugins")
    }
}

@main
struct EldenStatusMain {
    static var initialSection: String? {
        guard let index = CommandLine.arguments.firstIndex(of: "--section"),
              index + 1 < CommandLine.arguments.count else { return nil }
        return CommandLine.arguments[index + 1]
    }

    private static func ensureSystemEventsRunning(timeoutSec: TimeInterval = 1.5) {
        let bid = "com.apple.systemevents"
        if !NSRunningApplication.runningApplications(withBundleIdentifier: bid).isEmpty {
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-g", "-j", "-b", bid]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if !NSRunningApplication.runningApplications(withBundleIdentifier: bid).isEmpty {
                usleep(80_000)
                return
            }
            usleep(50_000)
        }
    }

    private static func probeAutomationStatus(bundleId: String, askUserIfNeeded: Bool = false) -> String {
        if askUserIfNeeded && bundleId == "com.apple.systemevents" {
            ensureSystemEventsRunning()
        }
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleId)
        guard let desc = target.aeDesc else { return "unknown" }
        var status = AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, askUserIfNeeded)
        // Only cold-launch System Events when explicitly requesting user consent; passive probes must stay <100ms
        // so EldenToolbox's permission check never times out and misreports Accessibility as "unknown".
        if askUserIfNeeded && status == OSStatus(procNotFound) && bundleId == "com.apple.systemevents" {
            ensureSystemEventsRunning()
            status = AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, askUserIfNeeded)
        }
        switch status {
        case noErr: return "granted"
        case OSStatus(errAEEventNotPermitted): return "denied"
        case OSStatus(errAEEventWouldRequireUserConsent): return "notDetermined"
        case OSStatus(procNotFound): return "notRunning"
        default: return "unknown"
        }
    }

    private static var singleInstanceLockFd: Int32 = -1

    @MainActor private static func enforceSingleInstancePerBundle() {
        let myPid = getpid()
        let myBundleURL = Bundle.main.bundleURL.standardizedFileURL
        let myBundlePath = myBundleURL.path
        let isBackground = CommandLine.arguments.contains("--background")
        let hasCenterUI = FileManager.default.isExecutableFile(
            atPath: myBundleURL.appendingPathComponent("Contents/Helpers/EldenCenter").path
        )

        // 1. Atomic kernel-level per-bundle-path flock prevents the ~5ms LaunchServices race
        //    when `launchctl bootstrap ... --background` and `open -a` execute back-to-back.
        var pathHash: UInt64 = 14695981039346656037
        for byte in myBundlePath.utf8 {
            pathHash ^= UInt64(byte)
            pathHash &*= 1099511628211
        }
        let lockPath = String(format: "/tmp/elden-host-%u-%016llx.lock", getuid(), pathHash)
        let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        let acquiredLock = (fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0)

        func findPeerSameBundle() -> NSRunningApplication? {
            guard let bid = Bundle.main.bundleIdentifier else { return nil }
            return NSRunningApplication.runningApplications(withBundleIdentifier: bid).first { other in
                other.processIdentifier != myPid &&
                    !other.isTerminated &&
                    other.bundleURL?.standardizedFileURL == myBundleURL
            }
        }

        var peer = findPeerSameBundle()
        if !acquiredLock || peer != nil {
            if fd >= 0 { close(fd) }
            if !isBackground {
                // If peer just started via launchd and hasn't finished registering observers yet, wait briefly.
                if peer == nil {
                    for _ in 0..<8 {
                        usleep(50_000)
                        if let found = findPeerSameBundle() {
                            peer = found
                            break
                        }
                    }
                }
                let noteName = hasCenterUI ? "org.elden.EldenCenter.openCenterUI" : "org.elden.EldenStatus.toggle"
                DistributedNotificationCenter.default().postNotificationName(
                    NSNotification.Name(noteName),
                    object: hasCenterUI ? initialSection : nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
                peer?.activate(options: [.activateAllWindows])
                usleep(50_000)
            }
            exit(0)
        }
        singleInstanceLockFd = fd
    }

    @MainActor static func main() {
        if CommandLine.arguments.contains("--probe-permissions") ||
           CommandLine.arguments.contains("--probe-permissions-file") {
            let ax = AXIsProcessTrusted()
            let post = CGPreflightPostEventAccess()
            let listen = CGPreflightListenEventAccess()
            let auto = probeAutomationStatus(bundleId: "com.apple.systemevents", askUserIfNeeded: false)
            let bid = Bundle.main.bundleIdentifier ?? "org.elden.EldenStatus"
            let payload = "{\"bundleId\":\"\(bid)\",\"axTrusted\":\(ax),\"postEvent\":\(post),\"listenEvent\":\(listen),\"automation\":\"\(auto)\"}\n"
            if let idx = CommandLine.arguments.firstIndex(of: "--probe-permissions-file"),
               idx + 1 < CommandLine.arguments.count {
                try? payload.write(toFile: CommandLine.arguments[idx + 1], atomically: true, encoding: .utf8)
            } else {
                print(payload, terminator: "")
            }
            exit(0)
        }
        if CommandLine.arguments.contains("--request-automation-only") ||
           CommandLine.arguments.contains("--request-automation-file") {
            let outFile: String? = {
                if let idx = CommandLine.arguments.firstIndex(of: "--request-automation-file"),
                   idx + 1 < CommandLine.arguments.count {
                    return CommandLine.arguments[idx + 1]
                }
                return nil
            }()
            if let outFile {
                try? "asking\n".write(toFile: outFile, atomically: true, encoding: .utf8)
            }
            let result = probeAutomationStatus(bundleId: "com.apple.systemevents", askUserIfNeeded: true)
            if let outFile {
                try? (result + "\n").write(toFile: outFile, atomically: true, encoding: .utf8)
            } else {
                print(result)
            }
            exit(result == "granted" ? 0 : 1)
        }
        if CommandLine.arguments.contains("--request-accessibility-only") {
            let key = "AXTrustedCheckOptionPrompt" as CFString
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
            if !CGPreflightPostEventAccess() {
                _ = CGRequestPostEventAccess()
            }
            usleep(250_000)
            exit(0)
        }
        if CommandLine.arguments.contains("--request-input-monitoring-only") {
            if !CGPreflightListenEventAccess() {
                _ = CGRequestListenEventAccess()
                usleep(250_000)
            }
            exit(0)
        }
        // The hardware regression uses exactly the same authenticated client as the switch.
        if CommandLine.arguments.count == 2,
           let op = ["--npu-status": "?", "--npu-on": "1", "--npu-off": "0"][CommandLine.arguments[1]] {
            let state = NPUState.request(op)
            print("NPU=\(state.code) panels=\(state.panels) \(state.detail)")
            exit(state.available && (op == "?" || op == state.code) ? 0 : 1)
        }
        enforceSingleInstancePerBundle()
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
