// SPDX-License-Identifier: BSD-2-Clause-Patent
// EldenStatus.app v2.2.0 — Compact native macOS Control-Center popover for Legion Y700 Gen 4.
// - Zero subprocess forks on hot path: reads IOKit & sysctl directly.
// - Direct selection of adaptive or fixed display refresh rates.
// - Safe Aqua-session EldenUnlock integration (never calls SACSwitchToLoginWindow mid-sleep fade).

import AppKit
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

    // Refresh Rate
    var refreshHz: Int = 165
    var refreshReason: String = ""
    var powerProfile = ""
    var powerNote = ""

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

    var powerState: String {
        if chargeHeld && externalConnected {
            if chargeModeCode == 1 { return "旁路供电" }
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

    @MainActor
    private static var cachedRefreshStateMtime: Double = -1
    @MainActor
    private static var cachedRefreshHz: Int = 0
    @MainActor
    private static var cachedRefreshReason: String = ""
    @MainActor private static var cachedPowerProfile = ""
    @MainActor private static var cachedPowerNote = ""

    @MainActor
    private static func readRefreshStateCached(into s: inout EldenSnapshot) {
        let path = "/Users/Shared/elden-refresh-state.json"
        var st = stat()
        let mtime: Double = (stat(path, &st) == 0)
            ? (Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) * 1e-9)
            : -1
        if mtime != cachedRefreshStateMtime {
            cachedRefreshStateMtime = mtime
            cachedRefreshHz = 0
            cachedRefreshReason = ""
            cachedPowerProfile = ""
            cachedPowerNote = ""
            if mtime >= 0,
               let stData = try? Data(contentsOf: URL(fileURLWithPath: path)),
               let obj = try? JSONSerialization.jsonObject(with: stData) as? [String: Any] {
                cachedPowerProfile = obj["power_profile"] as? String ?? ""
                cachedPowerNote = obj["power_note"] as? String ?? ""
                if let r = obj["reason"] as? String { cachedRefreshReason = r }
                if let ah = obj["active_hz"] as? Int, ah > 0 { cachedRefreshHz = ah }
            }
        }
        s.powerProfile = cachedPowerProfile
        s.powerNote = cachedPowerNote
        if !cachedRefreshReason.isEmpty { s.refreshReason = cachedRefreshReason }
        if cachedRefreshHz > 0 { s.refreshHz = cachedRefreshHz }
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

        if let hzNum = IOKitReader.property(ofClass: "Sm8750Dpu", key: "sm8750-dpu-mode-hz") as? NSNumber,
           hzNum.int64Value > 0 {
            s.refreshHz = Int(hzNum.int64Value)
        }
        readRefreshStateCached(into: &s)
        return s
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

    init(rows: [NSView], spacing: CGFloat = 10) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        self.spacing = spacing
        edgeInsets = NSEdgeInsets(top: 11, left: 15, bottom: 11, right: 15)
        for item in rows {
            addArrangedSubview(item)
            item.widthAnchor.constraint(equalTo: widthAnchor, constant: -30).isActive = true
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 13, yRadius: 13)
        NSColor.controlBackgroundColor.withAlphaComponent(Theme.isDark(self) ? 0.42 : 0.62).setFill()
        path.fill()
        NSColor.separatorColor.withAlphaComponent(0.16).setStroke()
        path.lineWidth = 0.5
        path.stroke()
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
    private let value = Theme.number(19, weight: .medium)
    private let icon: NSImageView

    init(_ title: String, symbol: String) {
        icon = Theme.icon(symbol, size: 12)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .centerX
        spacing = 3
        addArrangedSubview(Theme.row([icon, Theme.label(title, size: 12, color: .secondaryLabelColor)], spacing: 4))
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
        controlSize = .large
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
    var isToggled: Bool {
        get { state == .on }
        set {
            state = newValue ? .on : .off
            updateStyle()
        }
    }

    init(_ title: String, symbol: String, toggle: Bool = false) {
        caption = Theme.label(title, size: 11.5)
        super.init(frame: .zero)
        setButtonType(toggle ? .toggle : .momentaryChange)
        isBordered = false
        self.title = ""
        icon.image = Theme.symbol(symbol, size: 17)
        let content = NSStackView(views: [icon, caption])
        content.orientation = .vertical
        content.alignment = .centerX
        content.spacing = 4
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 57),
            icon.heightAnchor.constraint(equalToConstant: 21),
            content.centerXAnchor.constraint(equalTo: centerXAnchor),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        setAccessibilityLabel(title)
        updateStyle()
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

    private func updateStyle() {
        let fill = NSColor.controlBackgroundColor.withAlphaComponent(0.56)
        layer?.backgroundColor = isToggled ? NSColor.controlAccentColor.cgColor : fill.cgColor
        icon.contentTintColor = isToggled ? .white : .labelColor
        caption.textColor = isToggled ? .white : .labelColor
    }
}

// MARK: - Status popover

@MainActor
final class StatusPopoverController: NSViewController {
    var dismiss: (() -> Void)?
    var openPreferences: (() -> Void)?
    private final class PanelStack: NSStackView {
        override var isFlipped: Bool { true }
    }
    private let stack = PanelStack()
    private let scroll = NSScrollView()
    private weak var anchorButton: NSStatusBarButton?
    private let uptime = Theme.label("", size: 12, color: .secondaryLabelColor)
    private let percent = Theme.number(30, weight: .semibold)
    private let powerState = Theme.label("", weight: .semibold)
    private let power = Theme.number(20)
    private let batteryLevel = BatteryLevel()
    private let source = Theme.label("", size: 12, color: .secondaryLabelColor)
    private let batteryTemp = Theme.label("", size: 12, color: .secondaryLabelColor)
    private let health = Theme.label("", size: 12, color: .secondaryLabelColor)
    private let cpu = Reading("处理器", symbol: "cpu")
    private let body = Reading("机身", symbol: "thermometer.medium")
    private let brightness = Reading("亮度", symbol: "sun.max")
    private lazy var overview = makeOverview()

    private let refreshRate = Theme.number(17)
    private let refreshSelector = RefreshSelector()
    private let dailySeg = NSSegmentedControl(labels: ["90 Hz", "120 Hz"], trackingMode: .selectOne, target: nil, action: nil)
    private let idleDrop = NSSwitch()
    private let thermalCap = NSSwitch()
    private let batterySmart = NSSwitch()
    private lazy var autoSubRow = makeAutoOptions()
    private lazy var autoSmartRow = makeAutoSmartOptions()
    private let refreshConfigPath = "/Users/Shared/elden-refresh.json"

    private let profileCodes = ["eco","balanced","performance"]
    private let profileSeg = NSSegmentedControl(labels:["省电","平衡","性能"],trackingMode:.selectOne,target:nil,action:nil)
    private let profileNote = Theme.label("",size:11.5,color:.secondaryLabelColor)
    private let chargeSeg = NSSegmentedControl(labels: ["标准", "80%", "40–60%", "旁路"], trackingMode: .selectOne, target: nil, action: nil)
    private let usbMuxSeg = NSSegmentedControl(labels: ["自动", "长边", "短边"], trackingMode: .selectOne, target: nil, action: nil)
    private let torchSeg = NSSegmentedControl(labels: ["关", "低", "中", "高"], trackingMode: .selectOne, target: nil, action: nil)
    private let fwUnlockLabel = Theme.label("", size: 12, color: .secondaryLabelColor)
    private lazy var fwUnlockRow = makeFwUnlockRow()
    private lazy var chargeRow = controlRow("充电保护", symbol: "battery.75percent", control: chargeSeg,
                                            action: #selector(chargeModeChanged(_:)))
    private lazy var usbMuxRow = controlRow("USB 口", symbol: "cable.connector.horizontal", control: usbMuxSeg,
                                            action: #selector(usbMuxChanged(_:)))
    private lazy var torchRow = controlRow("手电筒", symbol: "flashlight.on.fill", control: torchSeg,
                                           action: #selector(torchLevelChanged(_:)))
    private let pointerSeg = NSSegmentedControl(labels:["直接触控","触控板"],trackingMode:.selectOne,target:nil,action:nil)
    private lazy var pointerRow = controlRow("指针模式",symbol:"cursorarrow",control:pointerSeg,action:#selector(pointerChanged(_:)))
    private lazy var controls = PanelSection(rows: [pointerRow, chargeRow, fwUnlockRow, usbMuxRow, torchRow])
    private var padApp: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier:"org.elden.EldenPad").first
    }
    @objc private func pointerChanged(_ sender:NSSegmentedControl) {
        if sender.selectedSegment == 0 {
            padApp?.terminate()
        } else if padApp == nil, let root=Bundle.main.builtInPlugInsURL {
            let url=root.appendingPathComponent("EldenPad.app")
            let config=NSWorkspace.OpenConfiguration()
            config.activates=false
            dismiss?()
            DispatchQueue.main.asyncAfter(deadline:.now()+0.25) {
                NSWorkspace.shared.openApplication(at:url,configuration:config) { _,error in
                    if error != nil { NSLog("EldenPad did not launch") }
                }
            }
        }
    }

    private let rotLockTile = ShortcutButton("方向锁定", symbol: "lock.rotation", toggle: true)
    private let caffeinateTile = ShortcutButton("保持常亮", symbol: "sun.max", toggle: true)
    private var caffeinateProc: Process?

    override func loadView() {
        let root = NSVisualEffectView()
        root.material = .popover
        root.blendingMode = .behindWindow
        root.state = .active
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 14, right: 14)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.autoresizingMask = [.width, .height]
        root.addSubview(scroll)
        stack.widthAnchor.constraint(equalToConstant: 390).isActive = true
        scroll.documentView = stack
        for section in [makeHeader(), overview, makeRefreshSection(), controls, makeShortcuts()] {
            stack.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28).isActive = true
        }
        view = root
        resizePanel()
    }

    private func makeHeader() -> NSStackView {
        let title = Theme.label("Legion Y700", size: 16, weight: .semibold)
        let time = Theme.row([Theme.label("已运行", size: 12, color: .secondaryLabelColor), uptime], spacing: 4)
        let gear = NSButton(title:"",target:self,action:#selector(preferences))
        gear.image = Theme.symbol("gearshape",size:17)
        gear.isBordered = false
        gear.setAccessibilityLabel("EldenStatus 设置")
        gear.toolTip = "菜单栏显示与快速回亮"
        gear.widthAnchor.constraint(equalToConstant:32).isActive = true
        gear.heightAnchor.constraint(equalToConstant:32).isActive = true
        let more = NSButton(title: "", target: self, action: #selector(showMenu(_:)))
        more.image = Theme.symbol("ellipsis.circle", size: 18)
        more.isBordered = false
        more.setAccessibilityLabel("更多")
        more.toolTip = "EldenStatus 设置、系统设置与退出"
        more.widthAnchor.constraint(equalToConstant: 32).isActive = true
        more.heightAnchor.constraint(equalToConstant: 32).isActive = true
        let row = Theme.row([Theme.icon("ipad.landscape", size: 18), title, Theme.spacer(), time, gear, more], spacing: 9)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 5, bottom: 0, right: 0)
        return row
    }

    @objc private func preferences() { openPreferences?() }

    @objc private func showMenu(_ sender: NSButton) {
        let menu = NSMenu()
        menu.addItem(withTitle: "EldenStatus 设置…", action: #selector(preferences), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "系统设置…", action: #selector(openSettings), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 EldenStatus", action: #selector(quitApp), keyEquivalent: "").target = self
        menu.popUp(positioning: nil, at: NSPoint(x: sender.bounds.maxX - menu.size.width, y: sender.bounds.maxY), in: sender)
    }

    private func makeOverview() -> PanelSection {
        let headline = Theme.row([percent, powerState, Theme.spacer(), power], spacing: 10)
        source.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let detail = Theme.row([source, Theme.spacer(), batteryTemp, health], spacing: 10)
        let readings = Theme.row([cpu, body, brightness])
        readings.distribution = .fillEqually
        let divider = NSBox()
        divider.boxType = .separator
        let profile = controlRow("功耗模式",symbol:"speedometer",control:profileSeg,action:#selector(changePowerProfile(_:)))
        profileSeg.setToolTip("提前降低频率，减少耗电",forSegment:0)
        profileSeg.setToolTip("按机身和芯片温度平衡速度与续航",forSegment:1)
        profileSeg.setToolTip("常温下开放原厂最高频率，仍保留温控",forSegment:2)
        profileNote.alignment = .center
        profileNote.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        let group = NSStackView(views:[profile,profileNote])
        group.orientation = .vertical
        group.alignment = .centerX
        group.spacing = 4
        profile.widthAnchor.constraint(equalTo:group.widthAnchor).isActive = true
        profileNote.widthAnchor.constraint(equalTo:group.widthAnchor).isActive = true
        return PanelSection(rows: [headline, batteryLevel, detail, divider, readings, group])
    }

    private func makeRefreshSection() -> PanelSection {
        let title = Theme.label("刷新率", size: 14, weight: .semibold)
        refreshRate.alignment = .right
        refreshRate.stringValue = "165 Hz"
        let rateWidth = refreshRate.intrinsicContentSize.width
        refreshRate.widthAnchor.constraint(equalToConstant: rateWidth).isActive = true
        let header = Theme.row([Theme.icon("display"), title, Theme.spacer(), refreshRate])
        refreshSelector.target = self
        refreshSelector.action = #selector(changeRefreshMode(_:))
        return PanelSection(rows: [header, refreshSelector, autoSubRow, autoSmartRow])
    }

    private func makeAutoOptions() -> NSStackView {
        dailySeg.segmentStyle = .rounded
        dailySeg.controlSize = .regular
        dailySeg.target = self
        dailySeg.action = #selector(refreshAutoOptionChanged(_:))
        dailySeg.setAccessibilityLabel("日常刷新率")
        idleDrop.target = self
        idleDrop.action = #selector(refreshAutoOptionChanged(_:))
        idleDrop.setAccessibilityLabel("静置时降至 60 Hz")
        let daily = Theme.label("日常", size: 12, color: .secondaryLabelColor)
        let idle = Theme.label("静置降至 60 Hz", size: 12, color: .secondaryLabelColor)
        return Theme.row([daily, dailySeg, Theme.spacer(), idle, idleDrop], spacing: 7)
    }

    private func makeAutoSmartOptions() -> NSStackView {
        thermalCap.target = self
        thermalCap.action = #selector(refreshAutoOptionChanged(_:))
        thermalCap.setAccessibilityLabel("高负载温控降刷")
        batterySmart.target = self
        batterySmart.action = #selector(refreshAutoOptionChanged(_:))
        batterySmart.setAccessibilityLabel("离电智能省电")
        let thermLbl = Theme.label("温控降刷", size: 12, color: .secondaryLabelColor)
        let battLbl = Theme.label("离电省电", size: 12, color: .secondaryLabelColor)
        return Theme.row([thermLbl, thermalCap, Theme.spacer(), battLbl, batterySmart], spacing: 7)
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
        icon.widthAnchor.constraint(equalToConstant: 21).isActive = true
        control.controlSize = .large
        control.font = .systemFont(ofSize: 12, weight: .medium)
        control.segmentStyle = .rounded
        control.segmentDistribution = .fillEqually
        control.widthAnchor.constraint(equalToConstant: 238).isActive = true
        control.setAccessibilityLabel(title)
        control.target = self
        control.action = action
        return Theme.row([icon, Theme.label(title), Theme.spacer(), control])
    }

    private func makeShortcuts() -> NSStackView {
        let keyboard = ShortcutButton("触控键盘", symbol: "keyboard")
        let lock = ShortcutButton("立即锁屏", symbol: "lock.fill")
        keyboard.action = #selector(toggleKeyboard)
        rotLockTile.action = #selector(toggleRotationLock)
        caffeinateTile.action = #selector(toggleCaffeinate)
        lock.action = #selector(lockScreenNow)
        let buttons = [keyboard, rotLockTile, caffeinateTile, lock]
        for button in buttons { button.target = self }
        let row = Theme.row(buttons, spacing: 7)
        row.alignment = .top
        row.distribution = .fillEqually
        return row
    }

    func prepareToShow(from button: NSStatusBarButton) {
        anchorButton = button
        update(with: EldenSnapshot.collect())
        stack.scroll(.zero)
    }

    private func resizePanel() {
        let content = stack.fittingSize
        if stack.frame.size != content { stack.setFrameSize(content) }
        var size = content
        if let screen = anchorButton?.window?.screen ?? view.window?.screen ?? NSScreen.main {
            // Leave room for the popover arrow and margins below the menu bar.
            size.height = min(content.height, max(1, screen.visibleFrame.height - 40))
        }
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
        let daily = (dict["daily_hz"] as? Int) ?? 120
        dailySeg.selectedSegment = (daily == 90) ? 0 : 1
        let dropWhenIdle = (dict["idle_drop"] as? Bool) ?? true
        idleDrop.state = dropWhenIdle ? .on : .off
        let thermOn = (dict["thermal_cap"] as? Bool) ?? true
        thermalCap.state = thermOn ? .on : .off
        let battOn = (dict["battery_smart"] as? Bool) ?? true
        batterySmart.state = battOn ? .on : .off
        let hideAuto = refreshSelector.selectedSegment != 0
        autoSubRow.isHidden = hideAuto
        autoSmartRow.isHidden = hideAuto
    }

    @objc private func changeRefreshMode(_ sender: RefreshSelector) {
        guard RefreshSelector.modes.indices.contains(sender.selectedSegment) else { return }
        let mode = RefreshSelector.modes[sender.selectedSegment]
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        var dict = loadRefreshConfigDict()
        dict["mode"] = mode
        saveRefreshConfigDict(dict)
        let hideAuto = (mode != "auto")
        autoSubRow.isHidden = hideAuto
        autoSmartRow.isHidden = hideAuto
        resizePanel()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
    }

    @objc private func refreshAutoOptionChanged(_ sender: Any?) {
        var dict = loadRefreshConfigDict()
        dict["daily_hz"] = (dailySeg.selectedSegment == 0) ? 90 : 120
        dict["idle_drop"] = (idleDrop.state == .on)
        dict["thermal_cap"] = (thermalCap.state == .on)
        dict["battery_smart"] = (batterySmart.state == .on)
        saveRefreshConfigDict(dict)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
    }

    // MARK: - Snapshot UI Update

    func update(with s: EldenSnapshot) {
        loadViewIfNeeded()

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
        power.stringValue = String(format: "%.1f W", s.activeDisplayPowerW)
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
        refreshRate.toolTip = s.refreshReason.isEmpty ? nil : s.refreshReason
        syncRefreshControlsFromDisk()

        profileNote.stringValue = s.powerProfile.isEmpty ? "等待功耗服务" :
            (s.powerProfile == profileCodes[profileSeg.selectedSegment] ? s.powerNote : "正在切换…")
        pointerSeg.selectedSegment = padApp == nil ? 0 : 1
        chargeRow.isHidden = !s.chargeCtrlEnabled
        if s.chargeCtrlEnabled {
            // Segment order: 0=Stock(0), 1=Limit80(2), 2=Window4060(3), 3=Bypass(1)
            let segIdx: Int = (s.chargeModeCode == 2) ? 1 : (s.chargeModeCode == 3 ? 2 : (s.chargeModeCode == 1 ? 3 : 0))
            chargeSeg.selectedSegment = segIdx
        }
        let showFwUnlock = s.chargeCtrlEnabled && s.fwChargeActive &&
                           s.fwChargeSource == "battmgr-ctrl" && s.chargeModeCode == 0
        fwUnlockRow.isHidden = !showFwUnlock
        if showFwUnlock {
            fwUnlockLabel.stringValue = s.fwChargeLimitPct > 0
                ? "检测到固件 \(s.fwChargeLimitPct)% 充电保护"
                : "检测到固件充电保护"
        }
        usbMuxRow.isHidden = !s.usbMuxAvailable
        if s.usbMuxAvailable {
            usbMuxSeg.selectedSegment = max(0, min(2, s.usbMuxPolicyCode))
            usbMuxRow.toolTip = s.usbMuxPort == 2
                ? "当前活动口：短边 USB 2.0 Host (GPIO29=\(s.usbMuxGpio29))"
                : "当前活动口：长边 USB-C (GPIO29=\(s.usbMuxGpio29))"
        }
        torchRow.isHidden = !s.torchAvailable
        if s.torchAvailable {
            let tIdx: Int = (!s.torchLit || s.torchMa <= 0) ? 0 : (s.torchMa <= 140 ? 1 : (s.torchMa <= 320 ? 2 : 3))
            torchSeg.selectedSegment = tIdx
        }
        rotLockTile.isToggled = isRotationLocked()
        caffeinateTile.isToggled = (caffeinateProc?.isRunning == true)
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
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "org.elden.EldenKeyboard")
        if running.isEmpty {
            let url = URL(fileURLWithPath: "/Applications/EldenKeyboard.app")
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.arguments = ["--show"]
            NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        } else {
            DistributedNotificationCenter.default().postNotificationName(
                NSNotification.Name("org.elden.EldenKeyboard.toggle"), object: nil)
        }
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

    @objc private func toggleCaffeinate() {
        if let proc = caffeinateProc, proc.isRunning {
            proc.terminate()
            caffeinateProc = nil
        } else {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
            p.arguments = ["-dimsu"]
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
// 2. Power-key press (Plan A): elden-powerkey-sleep holds Sm8750Policy kIOPMSleepNow via a
//    5 s kernel watchdog and posts Darwin "org.elden.powerkey.prelock". We immediately invoke
//    SACSwitchToLoginWindow() while awake so macOS smoothly transitions to the Liquid Glass
//    EldenUnlock lockscreen, then write "OFFCONSOLE <seq>" inside sessionDidResignActiveNotification
//    (exact FUSServer sessionWentOffConsole completion) so kernel proceeds cleanly into s2idle state=3.
// 3. Lock on sleep is permanent. The legacy shared flag is ignored.
// 4. Fallback (non-power-key idle sleep): tracks both screensDidSleep & willSleep and NEVER lets
//    macOS's com.apple.screenIsUnlocked preheat teardown wipe pendingLockAfterSleep.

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
    private var switchedForCurrentLock = false
    private var pendingLockAfterSleep = false
    private var isDisplaySleeping = false
    private var prelockInFlight = false
    private var activePrelockSeq: UInt64 = 0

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
    private var lockKeyMonitor: Any?
    private var workspaceObservers: [NSObjectProtocol] = []

    func start() {
        primeCacheAsync()

        let wsnc = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wsnc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.handleSleepBegan() }
            }
        )
        workspaceObservers.append(
            wsnc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.handleSleepBegan() }
            }
        )
        workspaceObservers.append(
            wsnc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.handleWakeCompleted() }
            }
        )
        workspaceObservers.append(
            wsnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.handleWakeCompleted() }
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
                    self.prelockInFlight = false
                    self.pendingLockAfterSleep = false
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
                    self?.dismissLockingHud(animated: false)
                    self?.finishReturnCover(animated: true)
                    self?.resetAllStateOnSessionReturn()
                    self?.primeCacheAsync()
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
        DistributedNotificationCenter.default().removeObserver(self)
        let wsnc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { wsnc.removeObserver(obs) }
        workspaceObservers.removeAll()
        if let mon = lockKeyMonitor {
            NSEvent.removeMonitor(mon)
            lockKeyMonitor = nil
        }
    }

    func primeCacheAsync() {
        _ = Self.sacSwitchToLoginWindowFn
        DispatchQueue.global(qos: .utility).async {
            let enabled = Self.queryAuthDBEnabledSync()
            Task { @MainActor in
                if let enabled {
                    self.cachedAuthDBEnabled = enabled
                }
            }
        }
    }

    func lockScreenNow() {
        _ = switchToLockScreen(allowNativeFallback: true)
    }

    private static func isSessionOnConsole() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
              let onConsole = dict[kCGSessionOnConsoleKey as String] as? Bool else {
            return true
        }
        return onConsole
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

    private func resetAllStateOnSessionReturn() {
        switchedForCurrentLock = false
        pendingLockAfterSleep = false
        isDisplaySleeping = false
        prelockInFlight = false
        activePrelockSeq = 0
    }

    private func resolveAuthDBEnabled() -> Bool {
        if cachedAuthDBEnabled == true { return true }
        let probed = Self.queryAuthDBEnabledSync() ?? false
        cachedAuthDBEnabled = probed
        return probed
    }

    @discardableResult
    private func switchToLockScreen(allowNativeFallback: Bool) -> Bool {
        guard Self.isSessionOnConsole() else { return false }
        let authdbEnabled = resolveAuthDBEnabled()
        if authdbEnabled {
            guard !switchedForCurrentLock else { return false }
            switchedForCurrentLock = true
            pendingLockAfterSleep = false
            Self.sacSwitchToLoginWindowFn?()
            return true
        }
        if allowNativeFallback {
            Self.sacLockScreenImmediateFn?()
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
                self?.dismissLockingHud(animated: true)
                self?.prelockInFlight = false
                self?.activePrelockSeq = 0
            }
        }
        hudTimeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.2, execute: timeout)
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

    private func handlePowerKeyPrelock() {
        let seqStr = (try? String(contentsOfFile: Self.reqPath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
        let seq = UInt64(seqStr) ?? 0

        guard Self.isSessionOnConsole(), !switchedForCurrentLock else { return }
        guard resolveAuthDBEnabled() else { return }

        // Acknowledge immediately so elden-powerkey-sleep does NOT spawn a duplicate elden-unlock-ctl.
        if seq != 0 {
            activePrelockSeq = seq
            let option = StatusPreferences.quickWake ? " QUICK" : ""
            Self.writeSharedState(Self.ackPath, "PRELOCK \(seq)\(option)\n")
        }

        prelockInFlight = true
        pendingLockAfterSleep = false
        showLockingHud()
        _ = switchToLockScreen(allowNativeFallback: false)
    }

    private func handlePowerKeyCancel() {
        dismissLockingHud(animated: true)
        prelockInFlight = false
        activePrelockSeq = 0
    }

    private func handleSleepBegan() {
        isDisplaySleeping = true
        // Only arm wake-fallback for non-power-key sleeps (e.g. idle display sleep) when still on desktop.
        guard Self.isSessionOnConsole(), !switchedForCurrentLock, !prelockInFlight else { return }
        pendingLockAfterSleep = true
        primeCacheAsync()
    }

    private func handleWakeCompleted() {
        dismissLockingHud(animated: false)
        isDisplaySleeping = false
        prelockInFlight = false
        guard pendingLockAfterSleep else { return }
        pendingLockAfterSleep = false
        guard Self.isSessionOnConsole(), !switchedForCurrentLock else { return }
        // Brief 150 ms settle guarantees WindowServer has removed its layer=2147483646 sleep shield.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, !self.isDisplaySleeping else { return }
            _ = self.switchToLockScreen(allowNativeFallback: false)
        }
    }

    @objc private func handleScreenIsLocked(_ note: Notification) {
        // CRITICAL (macOS 27.3 ARM): loginwindow always broadcasts com.apple.screenIsLocked ~6.15 s
        // into display-sleep even when sysadminctl -screenLock is off. NEVER invoke SACSwitchToLoginWindow()
        // during sleep transition (causes mid-s2idle frozen FUS switch or stuck black shield).
        guard !isDisplaySleeping, !prelockInFlight, Self.isSessionOnConsole() else { return }
        _ = switchToLockScreen(allowNativeFallback: false)
    }

    @objc private func handleScreenIsUnlocked(_ note: Notification) {
        // NEVER clear pendingLockAfterSleep here! On wake from s2idle, macOS tears down its preheated
        // screen-lock shield and emits com.apple.screenIsUnlocked right before/during screensDidWake.
        if !isDisplaySleeping && !prelockInFlight && Self.isSessionOnConsole() {
            switchedForCurrentLock = false
        }
    }
}

// MARK: - Menu bar preferences
private enum BarField: String, CaseIterable {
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

private struct MenuLayout {
    var order = BarField.allCases
    var enabled: Set<BarField> = [.icon,.charge,.power,.hz]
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
                let name = s.usbHostRole == "host" ? "cable.connector.horizontal" :
                    (s.isCharging ? "bolt.fill" : "battery.\(level)percent")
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
}

@MainActor
private final class StatusPreferences: NSObject {
    private(set) var layout = MenuLayout.load()
    var changed: (() -> Void)?
    private var window: NSWindow?
    private let preview = Theme.label("")
    private var labels = [NSTextField]()
    private var values = [NSTextField]()
    private var toggles = [NSSwitch]()
    private var snapshot = EldenSnapshot()
    static var quickWake: Bool { UserDefaults.standard.object(forKey:"QuickWake") as? Bool ?? true }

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
        let quick = NSSwitch()
        quick.state = Self.quickWake ? .on : .off
        quick.target = self
        quick.action = #selector(changeWake(_:))
        quick.setAccessibilityLabel("快速回亮")
        add(PanelSection(rows:[Theme.row([Theme.icon("moon.zzz.fill"),Theme.label("快速回亮"),Theme.spacer(),quick]),
            Theme.label("锁定后短暂延迟系统睡眠，方便再次按电源键亮屏。",size:12,color:.secondaryLabelColor)],spacing:6))
        let w = NSWindow(contentRect:NSRect(origin:.zero,size:stack.fittingSize),
                         styleMask:[.titled,.closable],backing:.buffered,defer:false)
        w.title = "EldenStatus 设置"
        w.isReleasedWhenClosed = false
        w.contentView = stack
        w.center()
        window = w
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
    private var closing = false
    private var closingEventTime: TimeInterval = -1
    private var displaySleeping = false
    private var sessionActive = true
    private let powerHold = PowerHold()
    private let preferences = StatusPreferences()
    private var barWidth: CGFloat = 0
    private var lifecycleObservers: [NSObjectProtocol] = []

    private var showingPadAlert = false

    @objc private func padAccessDenied(_ notification: Notification) {
        guard !showingPadAlert, sessionActive, !displaySleeping else { return }
        showingPadAlert = true
        defer { showingPadAlert = false }
        closePanel()
        let alert = NSAlert()
        alert.messageText = "触控板模式需要授权"
        alert.informativeText = """
        已回到直接触控。请前往“系统设置”→“隐私与安全性”→“系统与App保护覆盖”，允许 EldenPad 控制指针。

        更新后可能需要重新授权。开启权限后，请回到状态中心重新选择“触控板”。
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
            preferences.changed = { [weak self] in
                self?.barWidth = 0
                self?.refresh()
            }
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

        refresh()
        rescheduleTimer()
    }

    func applicationDidResignActive(_ notification: Notification) { closePanel() }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        let wsnc = NSWorkspace.shared.notificationCenter
        for obs in lifecycleObservers { wsnc.removeObserver(obs) }
        lifecycleObservers.removeAll()
        removePanelMonitors()
        NSRunningApplication.runningApplications(withBundleIdentifier:"org.elden.EldenPad").first?.terminate()
        powerHold.stop()
        EldenLockManager.shared.stop()
    }

    private func setPollingSuspended(displaySleep: Bool) {
        if displaySleep { powerHold.reset(); closePanel() }
        displaySleeping = displaySleep
        rescheduleTimer()
        if !displaySleeping && sessionActive { refresh() }
    }

    private func setSessionActive(_ active: Bool) {
        if !active { powerHold.reset(); closePanel() }
        sessionActive = active
        rescheduleTimer()
        if !displaySleeping && sessionActive { refresh() }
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

    private func refresh() {
        let fields = preferences.layout.visible
        let s = popover.isShown ? EldenSnapshot.collect() : EldenSnapshot.collectMenuBar(
            thermal: fields.contains(.cpu) || fields.contains(.skin))
        if let btn = statusItem.button {
            let title = preferences.layout.title(s)
            if !btn.attributedTitle.isEqual(to:title) { btn.attributedTitle = title }
            // Grow to fit the widest reading observed until the selection changes.
            let width = max(26,ceil(title.size().width)+16)
            if width > barWidth {
                barWidth = width
                statusItem.length = width
            }
            let description = fields.map { $0.value(s) }.joined(separator:"，")
            btn.setAccessibilityLabel("Y700 状态中心，" + description)
            btn.toolTip = description
        }
        if preferences.isVisible { preferences.update(popover.isShown ? s : EldenSnapshot.collect()) }
        if popover.isShown {
            panelVC.update(with: s)
        }
    }

    @objc private func frontAppChanged(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app.processIdentifier != ProcessInfo.processInfo.processIdentifier { closePanel() }
        writeRefreshHint()
    }

    @objc private func powerStateChanged(_ note: Notification) {
        writeRefreshHint()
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
        rescheduleTimer()
    }

    func popoverDidShow(_ notification: Notification) {
        statusItem.button?.highlight(true)
    }

    private func monitorPanel() {
        removePanelMonitors()
        // Direct touch can arrive without a matching mouse down on the tablet.
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .directTouch]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] event in
            if event.type == .directTouch && !event.phase.contains(.began) && event.touches(matching: .began, in: nil).isEmpty { return }
            self?.closePanel()
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown)) { [weak self] event in
            guard let self, self.popover.isShown else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { self.closePanel(); return nil }
                return event
            }
            guard let window = event.window, window !== self.statusItem.button?.window,
                  window !== self.panelVC.view.window, window.parent !== self.panelVC.view.window,
                  window.level.rawValue < NSWindow.Level.popUpMenu.rawValue else { return event }
            self.closePanel()
            return event
        }
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let btn = statusItem.button, !closing, sessionActive, !displaySleeping else { return }
        // A transient popover may have closed already while routing this same press.
        if sender is NSStatusBarButton, NSApp.currentEvent?.timestamp == closingEventTime { return }
        if popover.isShown { closePanel(); return }
        panelVC.prepareToShow(from: btn)
        NSApp.activate()
        popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
        guard popover.isShown else { return }
        panelVC.view.window?.makeKey()
        monitorPanel()
        rescheduleTimer()
    }
}

@main
struct EldenStatusMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
