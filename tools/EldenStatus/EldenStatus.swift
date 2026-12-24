// SPDX-License-Identifier: BSD-2-Clause-Patent
// EldenStatus.app v3.0 — Compact native macOS Control-Center popover for Legion Y700 Gen 4.
// - Zero subprocess forks on hot path: reads IOKit & sysctl directly.
// - Tactile precision rotary jog-dial for adaptive/fixed display refresh rate (60–165 Hz).
// - Safe Aqua-session EldenUnlock integration (never calls SACSwitchToLoginWindow mid-sleep fade).

import AppKit
import Darwin
import Foundation
import IOKit
import QuartzCore
import SystemConfiguration
import notify

// MARK: - Direct IOKit Reader (zero fork overhead)

enum IOKitReader {
    static func properties(ofClass className: String) -> [String: Any]? {
        if let matching = IOServiceMatching(className) {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
            if service != IO_OBJECT_NULL {
                defer { IOObjectRelease(service) }
                var propsRef: Unmanaged<CFMutableDictionary>?
                if IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                   let dict = propsRef?.takeRetainedValue() as? [String: Any] {
                    return dict
                }
            }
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
    var torchAvailable: Bool = false
    var torchLit: Bool = false
    var torchMa: Int = 0

    // USB-C Ports
    var longOnline: Bool = false
    var longPowerW: Double = 0
    var shortOnline: Bool = false
    var shortPowerW: Double = 0
    var usbHostRole: String = "device"
    var usbDevices: [String] = []

    // Core Hardware (condensed)
    var cpuTempC: Double = 0
    var skinTempC: Double = 0
    var brightnessNits: Double = 0

    // Refresh Rate
    var refreshHz: Int = 165
    var refreshReason: String = ""
    var refreshConfigMode: String = "auto"

    var activeDisplayPowerW: Double {
        if isCharging {
            let inW = max(systemInW, max(shortPowerW, longPowerW))
            return inW >= 0.5 ? inW : max(0, packPowerW)
        } else if externalConnected && systemInW >= 0.5 {
            return systemInW
        } else {
            return systemLoadW >= 0.3 ? systemLoadW : abs(packPowerW)
        }
    }

    var batteryHealthPct: Int {
        guard designCapacityMah > 0, fullCapacityMah > 0 else { return 0 }
        return min(100, Int(round(Double(fullCapacityMah) * 100.0 / Double(designCapacityMah))))
    }

    var powerHeadline: String {
        if chargeHeld && externalConnected {
            if chargeModeCode == 1 {
                return String(format: "旁路供电 · %.1f W", activeDisplayPowerW)
            }
            if chargeLimitPct > 0 {
                return String(format: "已限充 %d%% · %.1f W", chargeLimitPct, activeDisplayPowerW)
            }
            return String(format: "暂缓充电 · %.1f W", activeDisplayPowerW)
        } else if isCharging {
            return String(format: "+%.1f W 充电中", activeDisplayPowerW)
        } else if externalConnected {
            if percent >= 99 {
                return String(format: "已充满 · %.1f W", activeDisplayPowerW)
            }
            return String(format: "外接供电 · %.1f W", activeDisplayPowerW)
        } else {
            return String(format: "%.1f W 使用中", activeDisplayPowerW)
        }
    }

    var powerSubtitle: String {
        var parts: [String] = []
        if shortOnline {
            parts.append("短边口供电")
        } else if usbHostRole == "host" {
            if let dev = usbDevices.first {
                let clipped = dev.count > 14 ? String(dev.prefix(13)) + "…" : dev
                parts.append("外设 · \(clipped)")
            } else {
                parts.append("长边口外设")
            }
        } else if longOnline {
            parts.append("长边口供电")
        }
        if batteryHealthPct > 0 {
            parts.append("健康度 \(batteryHealthPct)%")
        }
        if batteryTempC > 1.0 {
            parts.append(String(format: "电池 %.0f°C", batteryTempC))
        }
        return parts.isEmpty ? "电池供电" : parts.joined(separator: " · ")
    }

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
            s.chargeCtrlEnabled = IOKitReader.bool(ep, "EldenChargeCtrlEnabled") ?? false
            s.chargeModeCode = Int(IOKitReader.int64(ep, "EldenChargeModeCode") ?? 0)
            s.chargeHeld = IOKitReader.bool(ep, "EldenChargeHeld") ?? false
            s.chargeLimitPct = Int(IOKitReader.int64(ep, "EldenChargeLimitPercent") ?? 0)
        }

        if let uh = IOKitReader.properties(ofClass: "Sm8750UsbHost") {
            s.usbHostRole = IOKitReader.string(uh, "sm8750-usbhost-role") ?? "device"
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

        if let dpu = IOKitReader.properties(ofClass: "Sm8750Dpu"),
           let hz = IOKitReader.int64(dpu, "sm8750-dpu-mode-hz"), hz > 0 {
            s.refreshHz = Int(hz)
        }
        if let stData = try? Data(contentsOf: URL(fileURLWithPath: "/Users/Shared/elden-refresh-state.json")),
           let obj = try? JSONSerialization.jsonObject(with: stData) as? [String: Any] {
            if let r = obj["reason"] as? String { s.refreshReason = r }
            if let cm = obj["config_mode"] as? String { s.refreshConfigMode = cm }
            if let ah = obj["active_hz"] as? Int, ah > 0 { s.refreshHz = ah }
        }
        return s
    }
}

// MARK: - Design Tokens

@MainActor
private enum Theme {
    static func isDark(_ view: NSView) -> Bool {
        view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
    static func cardFill(_ view: NSView) -> NSColor {
        isDark(view) ? NSColor.white.withAlphaComponent(0.068) : NSColor.black.withAlphaComponent(0.036)
    }
    static func cardBorder(_ view: NSView) -> NSColor {
        isDark(view) ? NSColor.white.withAlphaComponent(0.11) : NSColor.black.withAlphaComponent(0.08)
    }
    static func trackColor(_ view: NSView) -> NSColor {
        isDark(view) ? NSColor.white.withAlphaComponent(0.13) : NSColor.black.withAlphaComponent(0.09)
    }
    static func wellFill(_ view: NSView) -> NSColor {
        isDark(view) ? NSColor.black.withAlphaComponent(0.22) : NSColor.black.withAlphaComponent(0.045)
    }
    static func symbol(_ name: String, size: CGFloat = 12, weight: NSFont.Weight = .medium) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        return img
    }
}

@MainActor
final class GlassCardView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 13
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.75
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        layer?.backgroundColor = Theme.cardFill(self).cgColor
        layer?.borderColor = Theme.cardBorder(self).cgColor
    }
}

// MARK: - Compact Circular Battery Ring (58x58)

@MainActor
final class BatteryRingView: NSView {
    var percent: Int = 0 { didSet { needsDisplay = true } }
    var isCharging: Bool = false { didSet { needsDisplay = true } }

    override var intrinsicContentSize: NSSize { NSSize(width: 58, height: 58) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let lineW: CGFloat = 6.0
        let radius = min(bounds.width, bounds.height) / 2 - lineW / 2 - 1.5

        ctx.saveGState()
        ctx.setLineWidth(lineW)
        ctx.setStrokeColor(Theme.trackColor(self).cgColor)
        ctx.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
        ctx.strokePath()

        let frac = CGFloat(max(0, min(100, percent))) / 100.0
        let arcColor: NSColor = isCharging ? .systemGreen : (percent <= 20 ? .systemOrange : .controlAccentColor)
        if frac > 0.005 {
            let start = CGFloat.pi / 2
            let end = start - (.pi * 2 * frac)
            ctx.setLineCap(.round)
            ctx.setLineWidth(lineW)
            ctx.setStrokeColor(arcColor.cgColor)
            ctx.addArc(center: center, radius: radius, startAngle: start, endAngle: end, clockwise: true)
            ctx.strokePath()
        }
        ctx.restoreGState()

        let pctStr = "\(percent)%" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13.5, weight: .bold),
            .foregroundColor: NSColor.labelColor,
        ]
        let sz = pctStr.size(withAttributes: attrs)
        pctStr.draw(at: NSPoint(x: center.x - sz.width / 2, y: center.y - sz.height / 2), withAttributes: attrs)
    }
}

// MARK: - Compact Inline Metric Chip (CPU / Body Temp / Brightness)

@MainActor
final class MetricChipView: NSView {
    private let dot = NSView()
    private let titleLbl = NSTextField(labelWithString: "")
    private let valueLbl = NSTextField(labelWithString: "--")

    init(title: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 2.5
        dot.translatesAutoresizingMaskIntoConstraints = false

        titleLbl.stringValue = title
        titleLbl.font = .systemFont(ofSize: 10, weight: .medium)
        titleLbl.textColor = .secondaryLabelColor
        titleLbl.translatesAutoresizingMaskIntoConstraints = false

        valueLbl.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        valueLbl.textColor = .labelColor
        valueLbl.translatesAutoresizingMaskIntoConstraints = false

        addSubview(dot)
        addSubview(titleLbl)
        addSubview(valueLbl)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 42),
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            dot.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            dot.widthAnchor.constraint(equalToConstant: 5),
            dot.heightAnchor.constraint(equalToConstant: 5),

            titleLbl.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 5),
            titleLbl.centerYAnchor.constraint(equalTo: dot.centerYAnchor),

            valueLbl.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            valueLbl.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
        updateAppearance()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        layer?.backgroundColor = Theme.wellFill(self).cgColor
    }

    func update(value: String, dotColor: NSColor) {
        valueLbl.stringValue = value
        dot.layer?.backgroundColor = dotColor.cgColor
    }
}

// MARK: - Precision Tactile Refresh-Rate Jog Dial ("波动盘")

@MainActor
final class RefreshDialView: NSControl {
    struct Detent {
        let mode: String
        let shortLabel: String
        let unit: String
    }

    let detents: [Detent] = [
        Detent(mode: "auto", shortLabel: "自动", unit: ""),
        Detent(mode: "60", shortLabel: "60", unit: "Hz"),
        Detent(mode: "90", shortLabel: "90", unit: "Hz"),
        Detent(mode: "120", shortLabel: "120", unit: "Hz"),
        Detent(mode: "144", shortLabel: "144", unit: "Hz"),
        Detent(mode: "165", shortLabel: "165", unit: "Hz"),
    ]

    var onSelectMode: ((String) -> Void)?

    private(set) var selectedIndex: Int = 0
    /// Continuous fractional detent position for smooth wheel rotation & spring snapping
    private var dialPos: CGFloat = 0
    private var targetPos: CGFloat = 0
    private var animTimer: Timer?
    private var isDragging = false
    private var dragStartX: CGFloat = 0
    private var dragStartPos: CGFloat = 0
    private var dragMoved = false
    private var lastTickIndex: Int = 0
    private var scrollAccum: CGFloat = 0

    private let stepSpacing: CGFloat = 62.0

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 60) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func setMode(_ mode: String, animated: Bool = false) {
        guard let idx = detents.firstIndex(where: { $0.mode == mode }) else { return }
        if idx == selectedIndex && !isDragging { return }
        selectedIndex = idx
        lastTickIndex = idx
        targetPos = CGFloat(idx)
        if animated {
            startSnapAnimation()
        } else {
            animTimer?.invalidate()
            animTimer = nil
            dialPos = targetPos
            needsDisplay = true
        }
    }

    private func clampPos(_ p: CGFloat) -> CGFloat {
        max(0, min(CGFloat(detents.count - 1), p))
    }

    private func triggerHaptic() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    private func startSnapAnimation() {
        animTimer?.invalidate()
        animTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
            Task { @MainActor in
                guard let self else { t.invalidate(); return }
                let diff = self.targetPos - self.dialPos
                if abs(diff) < 0.008 {
                    self.dialPos = self.targetPos
                    self.needsDisplay = true
                    t.invalidate()
                    self.animTimer = nil
                } else {
                    self.dialPos += diff * 0.28
                    self.needsDisplay = true
                }
            }
        }
    }

    private func commitIndex(_ idx: Int) {
        let clamped = max(0, min(detents.count - 1, idx))
        let changed = (clamped != selectedIndex)
        selectedIndex = clamped
        lastTickIndex = clamped
        targetPos = CGFloat(clamped)
        startSnapAnimation()
        if changed {
            triggerHaptic()
            onSelectMode?(detents[clamped].mode)
        }
    }

    override func mouseDown(with event: NSEvent) {
        animTimer?.invalidate()
        animTimer = nil
        isDragging = true
        dragMoved = false
        let pt = convert(event.locationInWindow, from: nil)
        dragStartX = pt.x
        dragStartPos = dialPos
        scrollAccum = 0
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let dx = pt.x - dragStartX
        if abs(dx) > 4 { dragMoved = true }
        // Dragging wheel left advances toward higher Hz on the right (natural physical dial feel)
        let raw = dragStartPos - dx / stepSpacing
        // Gentle rubber-band past ends
        let maxIdx = CGFloat(detents.count - 1)
        if raw < 0 {
            dialPos = raw * 0.25
        } else if raw > maxIdx {
            dialPos = maxIdx + (raw - maxIdx) * 0.25
        } else {
            dialPos = raw
        }
        let nearest = max(0, min(detents.count - 1, Int(round(dialPos))))
        if nearest != lastTickIndex {
            lastTickIndex = nearest
            triggerHaptic()
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        if !dragMoved {
            // Direct tap on any visible detent shifts the dial smoothly to that detent
            let pt = convert(event.locationInWindow, from: nil)
            let offsetDetents = (pt.x - bounds.midX) / stepSpacing
            let tapped = Int(round(dialPos + offsetDetents))
            commitIndex(tapped)
        } else {
            commitIndex(Int(round(dialPos)))
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
            ? event.scrollingDeltaX
            : event.scrollingDeltaY
        guard abs(delta) > 0.1 else { return }
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? stepSpacing : 2.0
        scrollAccum -= delta / scale
        if abs(scrollAccum) >= 0.45 {
            let step = scrollAccum > 0 ? 1 : -1
            scrollAccum = 0
            commitIndex(selectedIndex + step)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let dark = Theme.isDark(self)

        // Recessed dial housing
        let bgPath = NSBezierPath(roundedRect: r, xRadius: 11, yRadius: 11)
        Theme.wellFill(self).setFill()
        bgPath.fill()
        Theme.cardBorder(self).setStroke()
        bgPath.lineWidth = 0.75
        bgPath.stroke()

        ctx.saveGState()
        bgPath.addClip()

        let midX = r.midX
        let halfW = r.width / 2
        let subTicks = 5 // 5 minor intervals between each major detent

        // Center highlighted pill behind active value
        let pillW: CGFloat = 58
        let pillRect = CGRect(x: midX - pillW / 2, y: r.minY + 4, width: pillW, height: r.height - 8)
        NSColor.controlAccentColor.withAlphaComponent(dark ? 0.18 : 0.12).setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: 8, yRadius: 8).fill()

        // Draw precision graduated ticks along bottom half of the wheel
        let totalMinor = (detents.count - 1) * subTicks
        for m in -3...(totalMinor + 3) {
            let pos = CGFloat(m) / CGFloat(subTicks)
            let x = midX + (pos - dialPos) * stepSpacing
            if x < r.minX - 6 || x > r.maxX + 6 { continue }

            let normDist = min(1.0, abs(x - midX) / max(1, halfW))
            let fade = max(0.0, 1.0 - pow(normDist, 1.45))
            let isMajor = (m >= 0 && m <= totalMinor && m % subTicks == 0)

            let tickH: CGFloat = isMajor ? 14.0 : 7.5
            let tickW: CGFloat = isMajor ? 1.6 : 1.0
            let nearCenter = max(0, 1.0 - abs(pos - dialPos) * 1.4)

            let tickColor: NSColor
            if isMajor && nearCenter > 0.35 {
                tickColor = NSColor.controlAccentColor.withAlphaComponent(fade)
            } else {
                tickColor = NSColor.labelColor.withAlphaComponent(fade * (isMajor ? 0.55 : 0.24))
            }

            ctx.setStrokeColor(tickColor.cgColor)
            ctx.setLineWidth(tickW)
            ctx.setLineCap(.round)
            let yBottom = r.minY + 8
            ctx.move(to: CGPoint(x: x, y: yBottom))
            ctx.addLine(to: CGPoint(x: x, y: yBottom + tickH))
            ctx.strokePath()
        }

        // Draw detent labels above ticks (curved scale & opacity falloff like a physical wheel)
        for (i, d) in detents.enumerated() {
            let x = midX + (CGFloat(i) - dialPos) * stepSpacing
            if x < r.minX - 36 || x > r.maxX + 36 { continue }

            let dist = abs(CGFloat(i) - dialPos)
            let normDist = min(1.0, abs(x - midX) / max(1, halfW))
            let fade = max(0.0, 1.0 - pow(normDist, 1.35))
            let focus = max(0.0, 1.0 - dist * 1.15)

            let fontSize: CGFloat = 11.5 + 3.0 * focus
            let weight: NSFont.Weight = focus > 0.5 ? .bold : .medium
            let color: NSColor = focus > 0.55
                ? NSColor.controlAccentColor.withAlphaComponent(fade)
                : NSColor.labelColor.withAlphaComponent(fade * (0.45 + 0.45 * focus))

            let text = d.shortLabel as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: weight),
                .foregroundColor: color,
            ]
            let sz = text.size(withAttributes: attrs)
            let yLabel = r.maxY - 25 - (1.0 - focus) * 1.5
            text.draw(at: NSPoint(x: x - sz.width / 2, y: yLabel), withAttributes: attrs)
        }

        // Fixed top-center precision index needle (triangle)
        let needle = NSBezierPath()
        needle.move(to: NSPoint(x: midX, y: r.maxY - 6.5))
        needle.line(to: NSPoint(x: midX - 4.0, y: r.maxY - 1.5))
        needle.line(to: NSPoint(x: midX + 4.0, y: r.maxY - 1.5))
        needle.close()
        NSColor.controlAccentColor.setFill()
        needle.fill()

        ctx.restoreGState()
    }
}

// MARK: - Header Icon Button (compact 22x22 ghost button)

@MainActor
final class HeaderIconButton: NSControl {
    private let iv = NSImageView()
    private var hovered = false
    var onClick: (() -> Void)?

    init(symbol: String, tooltip: String) {
        super.init(frame: .zero)
        toolTip = tooltip
        wantsLayer = true
        layer?.cornerRadius = 11
        iv.image = Theme.symbol(symbol, size: 11.5, weight: .medium)
        iv.contentTintColor = .secondaryLabelColor
        iv.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iv)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 22),
            iv.centerXAnchor.constraint(equalTo: centerXAnchor),
            iv.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseEntered(with event: NSEvent) { hovered = true; update() }
    override func mouseExited(with event: NSEvent)  { hovered = false; update() }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    private func update() {
        let dark = Theme.isDark(self)
        layer?.backgroundColor = hovered
            ? (dark ? NSColor.white : NSColor.black).withAlphaComponent(dark ? 0.12 : 0.08).cgColor
            : NSColor.clear.cgColor
        iv.contentTintColor = hovered ? .labelColor : .secondaryLabelColor
    }
}

// MARK: - Control Center Style Tile Button

@MainActor
final class ControlTileButton: NSControl {
    private let iconView = NSImageView()
    private let titleLbl = NSTextField(labelWithString: "")
    private var isHovered = false
    var isToggled: Bool = false { didSet { updateStyle() } }
    var onClick: (() -> Void)?

    init(symbol: String, title: String, horizontal: Bool = false) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.75

        iconView.image = Theme.symbol(symbol, size: horizontal ? 13 : 13.5, weight: .medium)
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLbl.stringValue = title
        titleLbl.font = .systemFont(ofSize: horizontal ? 11.5 : 10.5, weight: .medium)
        titleLbl.alignment = .center
        titleLbl.translatesAutoresizingMaskIntoConstraints = false

        let st = NSStackView(views: [iconView, titleLbl])
        st.orientation = horizontal ? .horizontal : .vertical
        st.alignment = horizontal ? .centerY : .centerX
        st.spacing = horizontal ? 6 : 3
        st.translatesAutoresizingMaskIntoConstraints = false
        addSubview(st)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: horizontal ? 38 : 44),
            st.centerXAnchor.constraint(equalTo: centerXAnchor),
            st.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        updateStyle()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStyle()
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true; updateStyle() }
    override func mouseExited(with event: NSEvent)  { isHovered = false; updateStyle() }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    func setTitle(_ t: String) { titleLbl.stringValue = t }

    private func updateStyle() {
        if isToggled {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(isHovered ? 0.95 : 0.88).cgColor
            layer?.borderColor = NSColor.controlAccentColor.cgColor
            iconView.contentTintColor = .white
            titleLbl.textColor = .white
        } else {
            let dark = Theme.isDark(self)
            let alpha: CGFloat = isHovered ? (dark ? 0.13 : 0.085) : (dark ? 0.07 : 0.042)
            layer?.backgroundColor = (dark ? NSColor.white : NSColor.black).withAlphaComponent(alpha).cgColor
            layer?.borderColor = Theme.cardBorder(self).cgColor
            iconView.contentTintColor = .labelColor
            titleLbl.textColor = .labelColor
        }
    }
}

// MARK: - Main Compact Dashboard Popover (~420 pt tall)

@MainActor
final class StatusPopoverController: NSViewController {
    private let stack = NSStackView()
    private let panelWidth: CGFloat = 340

    // Header
    private let uptimeLbl = NSTextField(labelWithString: "--")

    // Card 1: Power & Core Hardware
    private let ringView = BatteryRingView()
    private let powerMainLbl = NSTextField(labelWithString: "--")
    private let powerSubLbl = NSTextField(labelWithString: "--")
    private let chipCpu = MetricChipView(title: "处理器")
    private let chipBody = MetricChipView(title: "机身")
    private let chipBright = MetricChipView(title: "亮度")
    private let chargeRow = NSStackView()
    private let chargeSeg = NSSegmentedControl(labels: ["原厂", "80%", "40-60%", "旁路"], trackingMode: .selectOne, target: nil, action: nil)
    private let torchRow = NSStackView()
    private let torchSeg = NSSegmentedControl(labels: ["关", "低", "中", "高"], trackingMode: .selectOne, target: nil, action: nil)

    // Card 2: Refresh Rate Dial
    private let refreshBadgeLbl = NSTextField(labelWithString: "165 Hz")
    private let refreshDial = RefreshDialView()
    private let autoSubRow = NSStackView()
    private let dailySeg = NSSegmentedControl(labels: ["90 Hz", "120 Hz"], trackingMode: .selectOne, target: nil, action: nil)
    private let idleDropChk = NSButton(checkboxWithTitle: "静置降 60Hz", target: nil, action: nil)
    private let refreshConfigPath = "/Users/Shared/elden-refresh.json"

    // Actions
    private var lockOnSleepTile: ControlTileButton?
    private var rotLockTile: ControlTileButton?
    private var caffeinateTile: ControlTileButton?
    private var caffeinateProc: Process?

    override func loadView() {
        let root = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: 420))
        root.material = .popover
        root.blendingMode = .behindWindow
        root.state = .active

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            root.widthAnchor.constraint(equalToConstant: panelWidth),
        ])

        buildHeader()
        buildPowerAndHardwareCard()
        buildRefreshDialCard()
        buildControlTiles()

        self.view = root
    }

    private func makeCard(_ build: (NSStackView) -> Void) -> GlassCardView {
        let card = GlassCardView()
        card.translatesAutoresizingMaskIntoConstraints = false
        let inner = NSStackView()
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 9
        inner.edgeInsets = NSEdgeInsets(top: 10, left: 11, bottom: 10, right: 11)
        inner.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.topAnchor.constraint(equalTo: card.topAnchor),
            inner.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            inner.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        build(inner)
        stack.addArrangedSubview(card)
        card.widthAnchor.constraint(equalToConstant: panelWidth - 24).isActive = true
        return card
    }

    private func buildHeader() {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 7
        row.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.image = Theme.symbol("ipad.landscape", size: 17, weight: .medium)
        icon.contentTintColor = .labelColor

        let title = NSTextField(labelWithString: "Legion Y700")
        title.font = .systemFont(ofSize: 13.5, weight: .semibold)
        title.textColor = .labelColor

        uptimeLbl.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        uptimeLbl.textColor = .secondaryLabelColor

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let settingsBtn = HeaderIconButton(symbol: "gearshape", tooltip: "系统设置")
        settingsBtn.onClick = { [weak self] in self?.openSettings() }

        let quitBtn = HeaderIconButton(symbol: "power", tooltip: "退出状态栏工具")
        quitBtn.onClick = { [weak self] in self?.quitApp() }

        row.addArrangedSubview(icon)
        row.addArrangedSubview(title)
        row.addArrangedSubview(uptimeLbl)
        row.addArrangedSubview(spacer)
        row.addArrangedSubview(settingsBtn)
        row.addArrangedSubview(quitBtn)

        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalToConstant: panelWidth - 24).isActive = true
    }

    private func buildPowerAndHardwareCard() {
        _ = makeCard { box in
            let innerW = panelWidth - 46

            // Top row: battery ring + concise self-explanatory power status
            let top = NSStackView()
            top.orientation = .horizontal
            top.alignment = .centerY
            top.spacing = 12
            top.translatesAutoresizingMaskIntoConstraints = false

            ringView.translatesAutoresizingMaskIntoConstraints = false

            let textCol = NSStackView()
            textCol.orientation = .vertical
            textCol.alignment = .leading
            textCol.spacing = 3
            textCol.translatesAutoresizingMaskIntoConstraints = false

            powerMainLbl.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
            powerMainLbl.textColor = .labelColor

            powerSubLbl.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            powerSubLbl.textColor = .secondaryLabelColor
            powerSubLbl.lineBreakMode = .byTruncatingTail

            textCol.addArrangedSubview(powerMainLbl)
            textCol.addArrangedSubview(powerSubLbl)

            top.addArrangedSubview(ringView)
            top.addArrangedSubview(textCol)
            box.addArrangedSubview(top)
            top.widthAnchor.constraint(equalToConstant: innerW).isActive = true

            // Bottom row: 3 essential hardware metrics (CPU, Body, Brightness)
            let metricsRow = NSStackView(views: [chipCpu, chipBody, chipBright])
            metricsRow.orientation = .horizontal
            metricsRow.distribution = .fillEqually
            metricsRow.spacing = 7
            metricsRow.translatesAutoresizingMaskIntoConstraints = false
            box.addArrangedSubview(metricsRow)
            metricsRow.widthAnchor.constraint(equalToConstant: innerW).isActive = true

            // Charge protection mode selector (shown when elden-charge-ctrl=1 is active)
            let chgLbl = NSTextField(labelWithString: "充电保护")
            chgLbl.font = .systemFont(ofSize: 10.5, weight: .medium)
            chgLbl.textColor = .secondaryLabelColor
            chargeSeg.segmentStyle = .rounded
            chargeSeg.controlSize = .mini
            chargeSeg.target = self
            chargeSeg.action = #selector(chargeModeChanged(_:))
            chargeRow.orientation = .horizontal
            chargeRow.alignment = .centerY
            chargeRow.spacing = 6
            chargeRow.addArrangedSubview(chgLbl)
            let chgSp = NSView()
            chgSp.setContentHuggingPriority(.defaultLow, for: .horizontal)
            chargeRow.addArrangedSubview(chgSp)
            chargeRow.addArrangedSubview(chargeSeg)
            chargeRow.translatesAutoresizingMaskIntoConstraints = false
            chargeRow.isHidden = true
            box.addArrangedSubview(chargeRow)
            chargeRow.widthAnchor.constraint(equalToConstant: innerW).isActive = true

            // Rear flash torch selector (shown when sm8750-torch=2 is active; zero-sudo via kIOClientPrivilegeLocalUser)
            let torchLbl = NSTextField(labelWithString: "手电筒")
            torchLbl.font = .systemFont(ofSize: 10.5, weight: .medium)
            torchLbl.textColor = .secondaryLabelColor
            torchSeg.segmentStyle = .rounded
            torchSeg.controlSize = .mini
            torchSeg.target = self
            torchSeg.action = #selector(torchLevelChanged(_:))
            torchRow.orientation = .horizontal
            torchRow.alignment = .centerY
            torchRow.spacing = 6
            torchRow.addArrangedSubview(torchLbl)
            let torchSp = NSView()
            torchSp.setContentHuggingPriority(.defaultLow, for: .horizontal)
            torchRow.addArrangedSubview(torchSp)
            torchRow.addArrangedSubview(torchSeg)
            torchRow.translatesAutoresizingMaskIntoConstraints = false
            torchRow.isHidden = true
            box.addArrangedSubview(torchRow)
            torchRow.widthAnchor.constraint(equalToConstant: innerW).isActive = true
        }
    }

    private func buildRefreshDialCard() {
        _ = makeCard { box in
            let innerW = panelWidth - 46

            let hdr = NSStackView()
            hdr.orientation = .horizontal
            hdr.alignment = .centerY
            hdr.spacing = 6
            hdr.translatesAutoresizingMaskIntoConstraints = false

            let iv = NSImageView()
            iv.image = Theme.symbol("display", size: 11.5, weight: .semibold)
            iv.contentTintColor = .secondaryLabelColor
            let title = NSTextField(labelWithString: "刷新率")
            title.font = .systemFont(ofSize: 11.5, weight: .semibold)
            title.textColor = .secondaryLabelColor

            let sp = NSView()
            sp.setContentHuggingPriority(.defaultLow, for: .horizontal)

            refreshBadgeLbl.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            refreshBadgeLbl.textColor = .controlAccentColor

            hdr.addArrangedSubview(iv)
            hdr.addArrangedSubview(title)
            hdr.addArrangedSubview(sp)
            hdr.addArrangedSubview(refreshBadgeLbl)
            box.addArrangedSubview(hdr)
            hdr.widthAnchor.constraint(equalToConstant: innerW).isActive = true

            // Tactile rotary jog dial
            refreshDial.translatesAutoresizingMaskIntoConstraints = false
            refreshDial.onSelectMode = { [weak self] mode in
                self?.applyRefreshMode(mode)
            }
            box.addArrangedSubview(refreshDial)
            refreshDial.widthAnchor.constraint(equalToConstant: innerW).isActive = true

            // Auto-mode sub-options (shown only when "自动" is selected)
            let dailyLbl = NSTextField(labelWithString: "日常")
            dailyLbl.font = .systemFont(ofSize: 10.5, weight: .medium)
            dailyLbl.textColor = .secondaryLabelColor

            dailySeg.segmentStyle = .rounded
            dailySeg.controlSize = .mini
            dailySeg.target = self
            dailySeg.action = #selector(refreshAutoOptionChanged(_:))

            idleDropChk.controlSize = .small
            idleDropChk.font = .systemFont(ofSize: 10.5, weight: .medium)
            idleDropChk.target = self
            idleDropChk.action = #selector(refreshAutoOptionChanged(_:))

            autoSubRow.orientation = .horizontal
            autoSubRow.alignment = .centerY
            autoSubRow.spacing = 6
            autoSubRow.addArrangedSubview(dailyLbl)
            autoSubRow.addArrangedSubview(dailySeg)
            let sp2 = NSView()
            sp2.setContentHuggingPriority(.defaultLow, for: .horizontal)
            autoSubRow.addArrangedSubview(sp2)
            autoSubRow.addArrangedSubview(idleDropChk)
            autoSubRow.translatesAutoresizingMaskIntoConstraints = false
            box.addArrangedSubview(autoSubRow)
            autoSubRow.widthAnchor.constraint(equalToConstant: innerW).isActive = true

            syncRefreshControlsFromDisk(animated: false)
        }
    }

    private func buildControlTiles() {
        let contentW = panelWidth - 24

        // Row 1: Lock controls
        let lockNow = ControlTileButton(symbol: "lock.fill", title: "立即锁屏", horizontal: true)
        lockNow.onClick = { [weak self] in self?.lockScreenNow() }

        let lockSleep = ControlTileButton(symbol: "moon.stars.fill", title: "息屏自动锁", horizontal: true)
        lockSleep.onClick = { [weak self] in self?.toggleLockOnSleep() }
        lockOnSleepTile = lockSleep

        let row1 = NSStackView(views: [lockNow, lockSleep])
        row1.orientation = .horizontal
        row1.distribution = .fillEqually
        row1.spacing = 8
        row1.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(row1)
        row1.widthAnchor.constraint(equalToConstant: contentW).isActive = true

        // Row 2: Daily tablet toggles
        let kbd = ControlTileButton(symbol: "keyboard", title: "触控键盘")
        kbd.onClick = { [weak self] in self?.toggleKeyboard() }

        let rotLock = ControlTileButton(symbol: "lock.rotation", title: "锁定方向")
        rotLock.onClick = { [weak self] in self?.toggleRotationLock() }
        rotLockTile = rotLock

        let caff = ControlTileButton(symbol: "sun.max", title: "保持常亮")
        caff.onClick = { [weak self] in self?.toggleCaffeinate() }
        caffeinateTile = caff

        let row2 = NSStackView(views: [kbd, rotLock, caff])
        row2.orientation = .horizontal
        row2.distribution = .fillEqually
        row2.spacing = 8
        row2.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(row2)
        row2.widthAnchor.constraint(equalToConstant: contentW).isActive = true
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
            "game_hz": 165,
            "low_power_hz": 60,
            "game_apps": [
                "steam", "moonlight", "dolphin", "ppsspp", "retroarch", "pcsx2",
                "crossover", "whisky", "minecraft", "genshin", "starrail", "wuthering",
                "ryujinx", "citra", "openemu", "geforcenow", "parsec", "chiaki", "rpcs3",
                "xcode", "blender", "unity"
            ]
        ]
    }

    private func saveRefreshConfigDict(_ dict: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) {
            // Non-atomic direct write avoids sticky /Users/Shared rename EPERM (Pitfall #29)
            try? data.write(to: URL(fileURLWithPath: refreshConfigPath))
            chmod(refreshConfigPath, 0o666)
        }
    }

    private func syncRefreshControlsFromDisk(animated: Bool) {
        let dict = loadRefreshConfigDict()
        let mode = (dict["mode"] as? String) ?? "auto"
        refreshDial.setMode(mode, animated: animated)
        let daily = (dict["daily_hz"] as? Int) ?? 120
        dailySeg.selectedSegment = (daily == 90) ? 0 : 1
        let idleDrop = (dict["idle_drop"] as? Bool) ?? true
        idleDropChk.state = idleDrop ? .on : .off
        autoSubRow.isHidden = (mode != "auto")
    }

    private func applyRefreshMode(_ mode: String) {
        var dict = loadRefreshConfigDict()
        dict["mode"] = mode
        saveRefreshConfigDict(dict)
        autoSubRow.isHidden = (mode != "auto")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
    }

    @objc private func refreshAutoOptionChanged(_ sender: Any?) {
        var dict = loadRefreshConfigDict()
        dict["daily_hz"] = (dailySeg.selectedSegment == 0) ? 90 : 120
        dict["idle_drop"] = (idleDropChk.state == .on)
        saveRefreshConfigDict(dict)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.update(with: EldenSnapshot.collect())
        }
    }

    // MARK: - Snapshot UI Update

    func update(with s: EldenSnapshot) {
        loadViewIfNeeded()

        uptimeLbl.stringValue = "· 已运行 \(s.uptimeStr)"

        ringView.percent = s.percent
        ringView.isCharging = s.isCharging
        powerMainLbl.stringValue = s.powerHeadline
        powerMainLbl.textColor = s.isCharging ? .systemGreen : .labelColor
        powerSubLbl.stringValue = s.powerSubtitle

        // 3 core metrics
        let cpuColor: NSColor = s.cpuTempC >= 80 ? .systemRed : (s.cpuTempC >= 65 ? .systemOrange : .systemGreen)
        chipCpu.update(value: String(format: "%.0f°C", s.cpuTempC), dotColor: cpuColor)
        let bodyColor: NSColor = s.skinTempC >= 44 ? .systemRed : (s.skinTempC >= 39 ? .systemOrange : .systemGreen)
        chipBody.update(value: String(format: "%.1f°C", s.skinTempC), dotColor: bodyColor)
        chipBright.update(value: String(format: "%.0f nit", s.brightnessNits), dotColor: .controlAccentColor)

        // Refresh rate badge & dial sync
        if s.refreshConfigMode == "auto" {
            refreshBadgeLbl.stringValue = "当前 \(s.refreshHz) Hz"
        } else {
            refreshBadgeLbl.stringValue = "固定 \(s.refreshHz) Hz"
        }
        syncRefreshControlsFromDisk(animated: false)

        // Toggle states (self-explanatory lit/unlit)
        chargeRow.isHidden = !s.chargeCtrlEnabled
        if s.chargeCtrlEnabled {
            // Segment order: 0=Stock(0), 1=Limit80(2), 2=Window4060(3), 3=Bypass(1)
            let segIdx: Int = (s.chargeModeCode == 2) ? 1 : (s.chargeModeCode == 3 ? 2 : (s.chargeModeCode == 1 ? 3 : 0))
            chargeSeg.selectedSegment = segIdx
        }
        torchRow.isHidden = !s.torchAvailable
        if s.torchAvailable {
            let tIdx: Int = (!s.torchLit || s.torchMa <= 0) ? 0 : (s.torchMa <= 140 ? 1 : (s.torchMa <= 320 ? 2 : 3))
            torchSeg.selectedSegment = tIdx
        }
        lockOnSleepTile?.isToggled = EldenLockManager.shared.isLockOnSleepEnabled()
        rotLockTile?.isToggled = isRotationLocked()
        caffeinateTile?.isToggled = (caffeinateProc?.isRunning == true)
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

    private func toggleLockOnSleep() {
        let next = !EldenLockManager.shared.isLockOnSleepEnabled()
        EldenLockManager.shared.setLockOnSleepEnabled(next)
        EldenLockManager.shared.primeCacheAsync()
        update(with: EldenSnapshot.collect())
    }

    private func lockScreenNow() {
        view.window?.performClose(nil)
        EldenLockManager.shared.lockScreenNow()
    }

    private func toggleKeyboard() {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "org.elden.EldenKeyboard")
        if running.isEmpty {
            let url = URL(fileURLWithPath: "/Applications/EldenKeyboard.app")
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        } else {
            DistributedNotificationCenter.default().postNotificationName(
                NSNotification.Name("org.elden.EldenKeyboard.toggle"), object: nil)
        }
    }

    private func isRotationLocked() -> Bool {
        CFPreferencesAppSynchronize("org.erhai.sm8750-rotated" as CFString)
        return CFPreferencesGetAppBooleanValue("Locked" as CFString, "org.erhai.sm8750-rotated" as CFString, nil)
    }

    private func toggleRotationLock() {
        let next = !isRotationLocked()
        CFPreferencesSetAppValue("Locked" as CFString, next as CFBoolean, "org.erhai.sm8750-rotated" as CFString)
        CFPreferencesAppSynchronize("org.erhai.sm8750-rotated" as CFString)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/notifyutil")
        p.arguments = ["-p", "org.erhai.sm8750-rotated.prefs"]
        try? p.run()
        update(with: EldenSnapshot.collect())
    }

    private func toggleCaffeinate() {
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

    private func openSettings() {
        view.window?.performClose(nil)
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }

    private func quitApp() {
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
// 3. Fallback (non-power-key idle sleep): tracks both screensDidSleep & willSleep and NEVER lets
//    macOS's com.apple.screenIsUnlocked preheat teardown wipe pendingLockAfterSleep.

@MainActor
final class EldenLockManager: NSObject {
    static let shared = EldenLockManager()

    private static let flagPath = "/Users/Shared/elden-lock-on-sleep"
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

    // Lightweight translucent Liquid Glass HUD pill ("🔒 正在锁屏…") for instant tactile feedback
    private var hudWindow: NSWindow?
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
                    // immediately signal elden-powerkey-sleep to proceed with kIOPMSleepNow, and dismiss the
                    // full-screen blur overlay 250 ms later in the background so UID 501 never flickers sharp
                    // on the final compositing frame yet is 100% crisp upon next unlock.
                    if self.activePrelockSeq != 0 {
                        Self.writeSharedState(Self.ackPath, "OFFCONSOLE \(self.activePrelockSeq)\n")
                        self.activePrelockSeq = 0
                    }
                    self.prelockInFlight = false
                    self.pendingLockAfterSleep = false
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

    func isLockOnSleepEnabled() -> Bool {
        guard let str = try? String(contentsOfFile: Self.flagPath, encoding: .utf8) else {
            return false
        }
        return str.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    func setLockOnSleepEnabled(_ on: Bool) {
        let payload = on ? "1\n" : "0\n"
        // Non-atomic POSIX write avoids root-owned sticky /Users/Shared rename EPERM (Pitfall #29)
        let fd = open(Self.flagPath, O_WRONLY | O_CREAT | O_TRUNC, 0o666)
        if fd >= 0 {
            _ = payload.withCString { ptr in write(fd, ptr, strlen(ptr)) }
            close(fd)
            chmod(Self.flagPath, 0o666)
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
        if let cached = cachedAuthDBEnabled {
            return cached
        }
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

    private func showLockingHud() {
        hudTimeoutWork?.cancel()
        hudTimeoutWork = nil
        dismissLockingHud(animated: false)

        let frame: NSRect
        if let union = NSScreen.screens.map(\.frame).reduce(nil as NSRect?, { acc, r in
            acc.map { $0.union(r) } ?? r
        }), union.width > 1, union.height > 1 {
            frame = union
        } else {
            frame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1520, height: 952)
        }

        let panel = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 50)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        // Full-screen progressive frosted-glass blur (blends seamlessly into Liquid Glass lockscreen)
        let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        blur.material = .fullScreenUI
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.autoresizingMask = [.width, .height]

        // Soft progressive dim veil that deepens smoothly toward lockscreen & sleep black
        let dimView = NSView(frame: NSRect(origin: .zero, size: frame.size))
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
        hudWindow = panel

        // Stage 1 (0 -> 0.42 s): smooth ease-out full-screen frosted blur bloom
        panel.alphaValue = 0.0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.42
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1.0
        }
        // Stage 2 (0.25 -> 1.85 s): gradual velvet dim deepening smoothly toward lockscreen & sleep black
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak panel, weak dimView] in
            guard panel != nil, let dimView else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 1.6
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                dimView.animator().alphaValue = 0.55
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
        guard let w = hudWindow else { return }
        hudWindow = nil
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                w.animator().alphaValue = 0.0
            }, completionHandler: {
                Task { @MainActor in
                    w.orderOut(nil)
                    w.close()
                }
            })
        } else {
            w.orderOut(nil)
            w.close()
        }
    }

    private func handlePowerKeyPrelock() {
        let seqStr = (try? String(contentsOfFile: Self.reqPath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
        let seq = UInt64(seqStr) ?? 0

        guard isLockOnSleepEnabled(), Self.isSessionOnConsole(), !switchedForCurrentLock else { return }
        guard resolveAuthDBEnabled() else { return }

        // Acknowledge immediately so elden-powerkey-sleep does NOT spawn a duplicate elden-unlock-ctl.
        if seq != 0 {
            activePrelockSeq = seq
            Self.writeSharedState(Self.ackPath, "PRELOCK \(seq)\n")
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
        guard isLockOnSleepEnabled(), Self.isSessionOnConsole(), !switchedForCurrentLock, !prelockInFlight else { return }
        pendingLockAfterSleep = true
        primeCacheAsync()
    }

    private func handleWakeCompleted() {
        dismissLockingHud(animated: false)
        isDisplaySleeping = false
        prelockInFlight = false
        guard pendingLockAfterSleep else { return }
        pendingLockAfterSleep = false
        guard isLockOnSleepEnabled(), Self.isSessionOnConsole(), !switchedForCurrentLock else { return }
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

// MARK: - Application Delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private let panelVC = StatusPopoverController()
    private var timer: Timer?
    private var eventMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        EldenLockManager.shared.start()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            btn.imagePosition = .imageLeading
            btn.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            btn.target = self
            btn.action = #selector(togglePopover(_:))
        }

        popover.contentViewController = panelVC
        popover.behavior = .transient
        popover.animates = true

        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(togglePopover(_:)),
            name: NSNotification.Name("org.elden.EldenStatus.toggle"), object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(frontAppChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(powerStateChanged(_:)),
            name: NSNotification.Name.NSProcessInfoPowerStateDidChange, object: nil
        )
        writeRefreshHint()

        refresh()
        scheduleTimer(interval: 3.0)
    }

    func applicationWillTerminate(_ notification: Notification) {
        EldenLockManager.shared.stop()
    }

    private func scheduleTimer(interval: TimeInterval) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    private func refresh() {
        let s = EldenSnapshot.collect()

        if let btn = statusItem.button {
            let symName: String
            if s.usbHostRole == "host" {
                symName = "cable.connector.horizontal"
            } else if s.isCharging {
                symName = "bolt.fill"
            } else {
                symName = "battery.100percent"
            }
            btn.image = Theme.symbol(symName, size: 12, weight: .medium)
            let wStr = String(format: "%@%.1fW", s.isCharging ? "+" : "", s.activeDisplayPowerW)
            btn.title = String(format: " %d%% · %@ · %dHz", s.percent, wStr, s.refreshHz)
            btn.toolTip = "Legion Y700 状态控制"
        }
        if popover.isShown {
            panelVC.update(with: s)
        }
    }

    @objc private func frontAppChanged(_ note: Notification) {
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

    @objc private func togglePopover(_ sender: Any?) {
        guard let btn = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
            scheduleTimer(interval: 3.0)
            if let mon = eventMonitor { NSEvent.removeMonitor(mon); eventMonitor = nil }
        } else {
            let s = EldenSnapshot.collect()
            panelVC.update(with: s)
            popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
            scheduleTimer(interval: 1.5)
            eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                Task { @MainActor in
                    self?.popover.performClose(nil)
                    self?.scheduleTimer(interval: 3.0)
                }
            }
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
