// SPDX-License-Identifier: BSD-2-Clause-Patent
// EldenStatus.app v2.2.0 — Native macOS Control-Center style visual hardware monitor
// tailored for Lenovo Legion Y700 Gen 4 (TB322FC / elden, SM8750P).
// - Zero subprocess forks on hot path: reads IOKit & sysctl directly.
// - Pure CoreGraphics vector gauges, live power sparkline, dual USB-C tablet topology,
//   thermal/clock bars, subsystem matrix, and monochrome SF Symbols (zero emoji).

import AppKit
import Foundation
import IOKit
import SystemConfiguration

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
        // Fallback for active but !registered entries (e.g. Sm8750Bluetooth)
        var iter: io_iterator_t = 0
        guard IORegistryCreateIterator(kIOMainPortDefault, kIOServicePlane,
                                       IOOptionBits(kIORegistryIterateRecursively), &iter) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iter) }
        var nameBuf = [CChar](repeating: 0, count: 128)
        while true {
            let entry = IOIteratorNext(iter)
            if entry == IO_OBJECT_NULL { break }
            defer { IOObjectRelease(entry) }
            if IORegistryEntryGetName(entry, &nameBuf) == KERN_SUCCESS,
               String(cString: nameBuf) == className {
                var propsRef: Unmanaged<CFMutableDictionary>?
                if IORegistryEntryCreateCFProperties(entry, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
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

    static func sysctlUInt32(_ name: String) -> UInt32? {
        var val: UInt32 = 0
        var size = MemoryLayout<UInt32>.size
        guard sysctlbyname(name, &val, &size, nil, 0) == 0 else { return nil }
        return val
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
                let vend = (dict["USB Vendor Name"] as? String) ?? (dict["kUSBVendorString"] as? String)
                if let p = prod, !p.isEmpty {
                    let cleanP = p.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanV = (vend ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanV.isEmpty && !cleanP.lowercased().contains(cleanV.lowercased()) && cleanV != "Generic" {
                        names.append("\(cleanV) \(cleanP)")
                    } else {
                        names.append(cleanP)
                    }
                }
            }
        }
        return names
    }

    static func interfaceIPv4(_ ifName: String) -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let name = String(cString: cur.pointee.ifa_name)
            if name == ifName, let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                               &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    return String(cString: host)
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return nil
    }
}

// MARK: - Telemetry Snapshot Model

struct EldenSnapshot {
    var uptimeStr: String = "--"
    var memGB: Double = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0

    // Battery & Pack
    var percent: Int = 0
    var isCharging: Bool = false
    var externalConnected: Bool = false
    var packVoltageV: Double = 0
    var packCurrentA: Double = 0
    var packPowerW: Double = 0
    var systemInW: Double = 0
    var systemLoadW: Double = 0
    var batteryTempC: Double = 0
    var cycleCount: Int = 0
    var fullCapacityMah: Int = 0
    var designCapacityMah: Int = 7600
    var batteryErrors: Int64 = 0

    // Long-edge Port 1 (USB 3.x / DP / OTG / ERHAIDBG)
    var longOnline: Bool = false
    var longVoltageV: Double = 0
    var longCurrentA: Double = 0
    var longPowerW: Double = 0
    var usbHostRole: String = "device"
    var usbHostVbus: String = "-"
    var usbDevices: [String] = []

    // Short-edge Port 2 (USB 2.0 / PD Charging via WLS 0x34)
    var hasShortTelemetry: Bool = false
    var shortOnline: Bool = false
    var shortVoltageV: Double = 0
    var shortCurrentA: Double = 0
    var shortPowerW: Double = 0

    // Thermal & Clocks (8.8" elden 85°C policy)
    var cpuTempC: Double = 0
    var gpuTempC: Double = 0
    var skinTempC: Double = 0
    var xoTempC: Double = 0
    var cpu0Mhz: Int = 0
    var cpu1Mhz: Int = 0
    var cpuSpeedLimit: Int = 100
    var gpuCoolingState: Int = 0
    var gpuMaxMhz: Int = 0

    // Display / Backlight / VPU / Refresh Rate
    var brightnessNits: Double = 0
    var backlightCode: Int = 0
    var backlightErr: Int = 0
    var vpuActive: Bool = false
    var refreshHz: Int = 165
    var refreshModeIdx: Int = 1
    var refreshReason: String = ""
    var refreshConfigMode: String = "auto"

    // Connectivity & Peripherals
    var wifiIP: String? = nil
    var btState: String = "--"
    var touchAlive: Bool = false
    var ucsiConnectors: Int = 0
    var ucsiOk: Bool = false

    var activeDisplayPowerW: Double {
        if isCharging {
            let inW = max(systemInW, max(shortPowerW, longPowerW))
            return inW >= 0.5 ? inW : max(0, packPowerW)
        } else if externalConnected && systemInW >= 0.5 {
            return systemInW
        } else {
            return abs(packPowerW)
        }
    }

    var batteryHealthPct: Int {
        guard designCapacityMah > 0, fullCapacityMah > 0 else { return 0 }
        return min(100, Int(round(Double(fullCapacityMah) * 100.0 / Double(designCapacityMah))))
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
            if let bd = sb["BatteryData"] as? [String: Any] {
                s.cycleCount = Int(IOKitReader.int64(bd, "CycleCount") ?? 0)
            }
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
            s.batteryErrors = IOKitReader.int64(ep, "BatteryErrors") ?? 0
            s.longOnline = (IOKitReader.int64(ep, "ExternalOnline") ?? 0) != 0
            s.longVoltageV = Double(IOKitReader.int64(ep, "VBUSMicrovolts") ?? 0) / 1_000_000.0
            s.longCurrentA = Double(max(0, IOKitReader.int64(ep, "IBUSMicroamps") ?? 0)) / 1_000_000.0
            s.longPowerW = s.longVoltageV * s.longCurrentA

            if let shortOn = IOKitReader.int64(ep, "ShortPortOnline") {
                s.hasShortTelemetry = true
                s.shortOnline = shortOn != 0
                s.shortVoltageV = Double(IOKitReader.int64(ep, "ShortPortVoltageUV") ?? 0) / 1_000_000.0
                s.shortCurrentA = Double(max(0, IOKitReader.int64(ep, "ShortPortCurrentUA") ?? 0)) / 1_000_000.0
                s.shortPowerW = s.shortVoltageV * s.shortCurrentA
            }
            s.ucsiConnectors = Int(IOKitReader.int64(ep, "UCSIConnectors") ?? 0)
            s.ucsiOk = IOKitReader.bool(ep, "ConnectorStatusKnown") ?? false
        }

        if let uh = IOKitReader.properties(ofClass: "Sm8750UsbHost") {
            s.usbHostRole = IOKitReader.string(uh, "sm8750-usbhost-role") ?? "device"
            s.usbHostVbus = IOKitReader.string(uh, "sm8750-usbhost-vbus") ?? "-"
        }
        s.usbDevices = IOKitReader.usbHostDeviceNames()

        if let th = IOKitReader.properties(ofClass: "Sm8750Thermal") {
            s.cpuTempC = Double(IOKitReader.int64(th, "hottest-cpu-deci-c") ?? 0) / 10.0
            s.gpuTempC = Double(IOKitReader.int64(th, "gpu-temp-deci-c") ?? 0) / 10.0
            s.skinTempC = Double(IOKitReader.int64(th, "skin-mC") ?? 0) / 1000.0
            s.xoTempC = Double(IOKitReader.int64(th, "xo-mC") ?? 0) / 1000.0
            let c0 = IOKitReader.int64(th, "cpu0-current-khz") ?? IOKitReader.int64(th, "cpu0-target-khz") ?? 0
            let c1 = IOKitReader.int64(th, "cpu1-current-khz") ?? IOKitReader.int64(th, "cpu1-target-khz") ?? 0
            s.cpu0Mhz = Int(c0 / 1000)
            s.cpu1Mhz = Int(c1 / 1000)
            s.cpuSpeedLimit = Int(IOKitReader.int64(th, "cpu-speed-limit") ?? 100)
            s.gpuCoolingState = Int(IOKitReader.int64(th, "gpu-cooling-state") ?? 0)
        }
        if let gmax = IOKitReader.sysctlUInt32("machdep.sm8750_gpu_max_mhz") {
            s.gpuMaxMhz = Int(gmax)
        }

        if let bl = IOKitReader.properties(ofClass: "ErhaiBacklight") {
            s.backlightCode = Int(IOKitReader.int64(bl, "elden-aw99706-code") ?? 0)
            s.backlightErr = Int(IOKitReader.int64(bl, "elden-aw99706-error") ?? 0)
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
        if let vt = IOKitReader.sysctlUInt32("kern.sm8750_video_vt") {
            s.vpuActive = vt > 0
        }
        if let dpu = IOKitReader.properties(ofClass: "Sm8750Dpu") {
            if let hz = IOKitReader.int64(dpu, "sm8750-dpu-mode-hz"), hz > 0 {
                s.refreshHz = Int(hz)
            }
            if let idx = IOKitReader.int64(dpu, "sm8750-dpu-mode") {
                s.refreshModeIdx = Int(idx)
            }
        }
        if let stData = try? Data(contentsOf: URL(fileURLWithPath: "/Users/Shared/elden-refresh-state.json")),
           let obj = try? JSONSerialization.jsonObject(with: stData) as? [String: Any] {
            if let r = obj["reason"] as? String { s.refreshReason = r }
            if let cm = obj["config_mode"] as? String { s.refreshConfigMode = cm }
            if let ah = obj["active_hz"] as? Int, ah > 0 { s.refreshHz = ah }
        }

        s.wifiIP = IOKitReader.interfaceIPv4("en0")
        if let bt = IOKitReader.properties(ofClass: "Sm8750Bluetooth") {
            s.btState = IOKitReader.string(bt, "sm8750-bt-state") ?? "--"
        }
        s.touchAlive = (IOKitReader.properties(ofClass: "ErhaiTouchScreenHID") != nil)
                    || (IOKitReader.properties(ofClass: "ErhaiTouchHID") != nil)
        return s
    }
}

// MARK: - Design Tokens & Shared Helpers

@MainActor
private enum Theme {
    static func isDark(_ view: NSView) -> Bool {
        view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
    static func cardFill(_ view: NSView) -> NSColor {
        isDark(view) ? NSColor.white.withAlphaComponent(0.065) : NSColor.black.withAlphaComponent(0.038)
    }
    static func cardBorder(_ view: NSView) -> NSColor {
        isDark(view) ? NSColor.white.withAlphaComponent(0.11) : NSColor.black.withAlphaComponent(0.08)
    }
    static func trackColor(_ view: NSView) -> NSColor {
        isDark(view) ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.09)
    }
    static func tileFill(_ view: NSView) -> NSColor {
        isDark(view) ? NSColor.white.withAlphaComponent(0.055) : NSColor.black.withAlphaComponent(0.032)
    }
    static func thermalColor(ratio: CGFloat) -> NSColor {
        if ratio >= 0.80 { return .systemRed }
        if ratio >= 0.60 { return .systemOrange }
        return .systemGreen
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

// MARK: - Custom Vector Visual Components

/// Circular battery percentage ring gauge (80x80)
@MainActor
final class BatteryRingView: NSView {
    var percent: Int = 0 { didSet { needsDisplay = true } }
    var isCharging: Bool = false { didSet { needsDisplay = true } }
    var externalConnected: Bool = false { didSet { needsDisplay = true } }

    override var intrinsicContentSize: NSSize { NSSize(width: 82, height: 82) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let lineW: CGFloat = 7.5
        let radius = min(bounds.width, bounds.height) / 2 - lineW / 2 - 2

        // Background track
        ctx.saveGState()
        ctx.setLineWidth(lineW)
        ctx.setStrokeColor(Theme.trackColor(self).cgColor)
        ctx.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
        ctx.strokePath()

        // Progress arc (starts from 12 o'clock clockwise)
        let frac = CGFloat(max(0, min(100, percent))) / 100.0
        let arcColor: NSColor
        if isCharging {
            arcColor = .systemGreen
        } else if percent <= 20 {
            arcColor = .systemOrange
        } else {
            arcColor = .controlAccentColor
        }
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

        // Center percentage number
        let pctStr = "\(percent)%" as NSString
        let pctAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 18, weight: .bold),
            .foregroundColor: NSColor.labelColor,
        ]
        let pctSize = pctStr.size(withAttributes: pctAttrs)
        pctStr.draw(at: NSPoint(x: center.x - pctSize.width / 2, y: center.y - pctSize.height / 2 + 5), withAttributes: pctAttrs)

        // Sub-caption below percentage
        let subText = isCharging ? "充电" : (externalConnected ? "供电" : "电池")
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
            .foregroundColor: isCharging ? NSColor.systemGreen : NSColor.secondaryLabelColor,
        ]
        let subNS = subText as NSString
        let subSize = subNS.size(withAttributes: subAttrs)
        subNS.draw(at: NSPoint(x: center.x - subSize.width / 2, y: center.y - 16), withAttributes: subAttrs)
    }
}

/// Real-time power trend sparkline (CoreGraphics filled curve)
@MainActor
final class PowerSparklineView: NSView {
    private var samples: [Double] = []
    private var isChargingColor: Bool = false

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 42) }

    func push(_ watts: Double, charging: Bool) {
        samples.append(max(0, watts))
        if samples.count > 36 { samples.removeFirst(samples.count - 36) }
        isChargingColor = charging
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let r = bounds.insetBy(dx: 1, dy: 1)

        // Soft recessed well
        let bgPath = NSBezierPath(roundedRect: r, xRadius: 7, yRadius: 7)
        Theme.tileFill(self).setFill()
        bgPath.fill()

        let plot = r.insetBy(dx: 7, dy: 6)
        let strokeColor: NSColor = isChargingColor ? .systemGreen : .controlAccentColor

        // Mid dashed reference line
        ctx.saveGState()
        ctx.setStrokeColor(Theme.trackColor(self).cgColor)
        ctx.setLineWidth(0.75)
        ctx.setLineDash(phase: 0, lengths: [2.5, 2.5])
        ctx.move(to: CGPoint(x: plot.minX, y: plot.midY))
        ctx.addLine(to: CGPoint(x: plot.maxX, y: plot.midY))
        ctx.strokePath()
        ctx.restoreGState()

        // Header micro-labels
        let maxVal = max(5.0, (samples.max() ?? 5.0) * 1.18)
        let leftLbl = "功耗趋势" as NSString
        let rightLbl = String(format: "峰值 %.1fW", samples.max() ?? 0) as NSString
        let microAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        leftLbl.draw(at: NSPoint(x: r.minX + 6, y: r.maxY - 12), withAttributes: microAttrs)
        let rSz = rightLbl.size(withAttributes: microAttrs)
        rightLbl.draw(at: NSPoint(x: r.maxX - rSz.width - 6, y: r.maxY - 12), withAttributes: microAttrs)

        guard samples.count >= 2 else {
            let cur = samples.last ?? 0
            let y = plot.minY + CGFloat(cur / maxVal) * (plot.height - 8)
            ctx.setFillColor(strokeColor.cgColor)
            ctx.fillEllipse(in: CGRect(x: plot.maxX - 3, y: y - 2.5, width: 5, height: 5))
            return
        }

        let drawH = max(8, plot.height - 9)
        let stepX = plot.width / CGFloat(max(1, samples.count - 1))
        var pts: [CGPoint] = []
        pts.reserveCapacity(samples.count)
        for (i, v) in samples.enumerated() {
            let x = plot.minX + CGFloat(i) * stepX
            let y = plot.minY + CGFloat(min(1.0, max(0.0, v / maxVal))) * drawH
            pts.append(CGPoint(x: x, y: y))
        }

        let linePath = CGMutablePath()
        linePath.move(to: pts[0])
        for i in 1..<pts.count {
            let prev = pts[i - 1]
            let cur = pts[i]
            let midX = (prev.x + cur.x) / 2
            linePath.addCurve(to: cur,
                              control1: CGPoint(x: midX, y: prev.y),
                              control2: CGPoint(x: midX, y: cur.y))
        }

        // Gradient fill under curve
        if let fillPath = linePath.mutableCopy() {
            fillPath.addLine(to: CGPoint(x: pts.last!.x, y: plot.minY))
            fillPath.addLine(to: CGPoint(x: pts[0].x, y: plot.minY))
            fillPath.closeSubpath()

            ctx.saveGState()
            ctx.addPath(fillPath)
            ctx.clip()
            let colors = [strokeColor.withAlphaComponent(0.26).cgColor,
                          strokeColor.withAlphaComponent(0.01).cgColor] as CFArray
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                ctx.drawLinearGradient(grad,
                                       start: CGPoint(x: 0, y: plot.minY + drawH),
                                       end: CGPoint(x: 0, y: plot.minY),
                                       options: [])
            }
            ctx.restoreGState()
        }

        // Stroke curve
        ctx.saveGState()
        ctx.addPath(linePath)
        ctx.setStrokeColor(strokeColor.cgColor)
        ctx.setLineWidth(1.6)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.strokePath()

        // Active tail dot
        if let last = pts.last {
            ctx.setFillColor(strokeColor.cgColor)
            ctx.fillEllipse(in: CGRect(x: last.x - 2.6, y: last.y - 2.6, width: 5.2, height: 5.2))
        }
        ctx.restoreGState()
    }
}

/// Interactive visual schematic of Lenovo Legion Y700 Gen 4 showing Long-edge (USB 3.x) & Short-edge (USB 2.0 PD) ports
@MainActor
final class DualPortDiagramView: NSView {
    var snapshot = EldenSnapshot() { didSet { needsDisplay = true } }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 102) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let dark = Theme.isDark(self)

        // Left: Y700 landscape tablet outline (136 x 84)
        let tabRect = CGRect(x: 2, y: 12, width: 136, height: 82)
        let screenRect = tabRect.insetBy(dx: 5.5, dy: 5.5)

        // Tablet body
        let bodyPath = NSBezierPath(roundedRect: tabRect, xRadius: 11, yRadius: 11)
        (dark ? NSColor.white.withAlphaComponent(0.09) : NSColor.black.withAlphaComponent(0.06)).setFill()
        bodyPath.fill()
        (dark ? NSColor.white.withAlphaComponent(0.24) : NSColor.black.withAlphaComponent(0.20)).setStroke()
        bodyPath.lineWidth = 1.1
        bodyPath.stroke()

        // Tablet screen glass
        let scrPath = NSBezierPath(roundedRect: screenRect, xRadius: 7, yRadius: 7)
        (dark ? NSColor.black.withAlphaComponent(0.32) : NSColor.white.withAlphaComponent(0.55)).setFill()
        scrPath.fill()

        // Screen interior: resolution + brightness micro-bar
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold),
            .foregroundColor: NSColor.labelColor.withAlphaComponent(0.85),
        ]
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let t1 = "8.8\" \(snapshot.refreshHz)Hz" as NSString
        let t1Sz = t1.size(withAttributes: titleAttrs)
        t1.draw(at: NSPoint(x: screenRect.midX - t1Sz.width / 2, y: screenRect.midY + 8), withAttributes: titleAttrs)

        let nitsStr = String(format: "AW99706 · %.0f nits", snapshot.brightnessNits) as NSString
        let nSz = nitsStr.size(withAttributes: subAttrs)
        nitsStr.draw(at: NSPoint(x: screenRect.midX - nSz.width / 2, y: screenRect.midY - 6), withAttributes: subAttrs)

        // Brightness pill bar inside tablet screen
        let barW: CGFloat = 78
        let barRect = CGRect(x: screenRect.midX - barW / 2, y: screenRect.minY + 11, width: barW, height: 3.5)
        Theme.trackColor(self).setFill()
        NSBezierPath(roundedRect: barRect, xRadius: 1.75, yRadius: 1.75).fill()
        let bFrac = CGFloat(min(1.0, max(0.05, snapshot.brightnessNits / 500.0)))
        NSColor.labelColor.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: CGRect(x: barRect.minX, y: barRect.minY, width: barW * bFrac, height: 3.5),
                     xRadius: 1.75, yRadius: 1.75).fill()

        // Determine port colors
        let longActive = (snapshot.usbHostRole == "host") || snapshot.longOnline
        let longColor: NSColor = (snapshot.usbHostRole == "host")
            ? .systemBlue
            : (snapshot.longOnline ? .systemTeal : .tertiaryLabelColor)

        let shortColor: NSColor
        if snapshot.hasShortTelemetry {
            shortColor = snapshot.shortOnline ? .systemGreen : .tertiaryLabelColor
        } else {
            shortColor = .systemOrange
        }

        // Physical port 1 marker: bottom long-edge center
        let p1Rect = CGRect(x: tabRect.midX - 11, y: tabRect.minY - 2.5, width: 22, height: 5)
        longColor.setFill()
        NSBezierPath(roundedRect: p1Rect, xRadius: 2.5, yRadius: 2.5).fill()

        // Physical port 2 marker: right short-edge center
        let p2Rect = CGRect(x: tabRect.maxX - 2.5, y: tabRect.midY - 9, width: 5, height: 18)
        shortColor.setFill()
        NSBezierPath(roundedRect: p2Rect, xRadius: 2.5, yRadius: 2.5).fill()

        // Right side: two structured port callout cards
        let cardX: CGFloat = 158
        let cardW = max(120, bounds.width - cardX)
        let topCard = CGRect(x: cardX, y: 53, width: cardW, height: 43)
        let botCard = CGRect(x: cardX, y: 4, width: cardW, height: 43)

        // Leader lines connecting physical ports to their callout cards
        ctx.saveGState()
        ctx.setLineWidth(1.1)
        // Port 2 (right short-edge) -> topCard or botCard? Put Short-edge on top/bottom logically:
        // Short-edge is right edge middle (y=53) -> connects cleanly to topCard (y=53..96)!
        // Long-edge is bottom edge (y=12) -> connects cleanly to botCard (y=4..47)!
        ctx.setStrokeColor(shortColor.withAlphaComponent(0.75).cgColor)
        ctx.move(to: CGPoint(x: p2Rect.maxX + 1, y: p2Rect.midY))
        ctx.addLine(to: CGPoint(x: cardX - 6, y: topCard.midY))
        ctx.addLine(to: CGPoint(x: cardX, y: topCard.midY))
        ctx.strokePath()

        ctx.setStrokeColor(longColor.withAlphaComponent(0.75).cgColor)
        ctx.move(to: CGPoint(x: p1Rect.midX, y: p1Rect.minY))
        ctx.addLine(to: CGPoint(x: p1Rect.midX, y: 4))
        ctx.addLine(to: CGPoint(x: cardX - 6, y: 4))
        ctx.addLine(to: CGPoint(x: cardX - 6, y: botCard.midY))
        ctx.addLine(to: CGPoint(x: cardX, y: botCard.midY))
        ctx.strokePath()
        ctx.restoreGState()

        // Draw TOP card: Short-edge Port 2 (USB 2.0 PD)
        let shortBadge: String
        let shortMetric: String
        if snapshot.hasShortTelemetry {
            if snapshot.shortOnline {
                shortBadge = "PD 快充"
                shortMetric = String(format: "%.2fV · %.2fA (%.1fW)", snapshot.shortVoltageV, snapshot.shortCurrentA, snapshot.shortPowerW)
            } else {
                shortBadge = "空闲"
                shortMetric = "未接入充电线"
            }
        } else {
            shortBadge = "待刷 WLS"
            shortMetric = "0x34 遥测待生效"
        }
        drawPortCard(in: topCard, title: "短边 · USB 2.0", badge: shortBadge, metric: shortMetric, accent: shortColor, active: snapshot.shortOnline)

        // Draw BOTTOM card: Long-edge Port 1 (USB 3.x / DP / Host)
        let longBadge: String
        if snapshot.usbHostRole == "host" {
            longBadge = snapshot.usbHostVbus == "source" ? "HOST OTG" : "HOST PD"
        } else if snapshot.longOnline {
            longBadge = "DEVICE"
        } else {
            longBadge = "空闲"
        }
        let longMetric = longActive
            ? String(format: "%.2fV · %.2fA (%.1fW)", snapshot.longVoltageV, snapshot.longCurrentA, snapshot.longPowerW)
            : "未接入外设或主机"
        drawPortCard(in: botCard, title: "长边 · USB 3.x", badge: longBadge, metric: longMetric, accent: longColor, active: longActive)
    }

    private func drawPortCard(in rect: CGRect, title: String, badge: String, metric: String, accent: NSColor, active: Bool) {
        let p = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        Theme.tileFill(self).setFill()
        p.fill()
        (active ? accent.withAlphaComponent(0.35) : Theme.cardBorder(self)).setStroke()
        p.lineWidth = 0.8
        p.stroke()

        // Status dot
        let dot = CGRect(x: rect.minX + 8, y: rect.maxY - 16, width: 6, height: 6)
        accent.setFill()
        NSBezierPath(ovalIn: dot).fill()

        // Port title
        let tAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
        ]
        (title as NSString).draw(at: NSPoint(x: rect.minX + 18, y: rect.maxY - 19), withAttributes: tAttrs)

        // Right-aligned role pill badge
        let bAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 8.5, weight: .semibold),
            .foregroundColor: active ? accent : NSColor.secondaryLabelColor,
        ]
        let bNS = badge as NSString
        let bSz = bNS.size(withAttributes: bAttrs)
        let pillRect = CGRect(x: rect.maxX - bSz.width - 14, y: rect.maxY - 20, width: bSz.width + 8, height: 14)
        accent.withAlphaComponent(active ? 0.16 : 0.08).setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: 4, yRadius: 4).fill()
        bNS.draw(at: NSPoint(x: pillRect.minX + 4, y: pillRect.minY + 1.5), withAttributes: bAttrs)

        // Bottom metric line
        let mAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: active ? .medium : .regular),
            .foregroundColor: active ? NSColor.labelColor : NSColor.secondaryLabelColor,
        ]
        (metric as NSString).draw(at: NSPoint(x: rect.minX + 8, y: rect.minY + 6), withAttributes: mAttrs)
    }
}

/// Compact horizontal gauge bar for CPU/GPU clocks & thermal cells
@MainActor
final class MiniBarView: NSView {
    var ratio: CGFloat = 0 { didSet { needsDisplay = true } }
    var barColor: NSColor = .controlAccentColor { didSet { needsDisplay = true } }
    var markerRatio: CGFloat? = nil { didSet { needsDisplay = true } }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 5) }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds
        let radius = r.height / 2
        Theme.trackColor(self).setFill()
        NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()

        let clamped = max(0.02, min(1.0, ratio))
        barColor.setFill()
        NSBezierPath(roundedRect: CGRect(x: r.minX, y: r.minY, width: r.width * clamped, height: r.height),
                     xRadius: radius, yRadius: radius).fill()

        if let m = markerRatio {
            let x = r.minX + r.width * max(0, min(1, m))
            NSColor.labelColor.withAlphaComponent(0.45).setFill()
            NSRect(x: x - 0.5, y: r.minY - 1, width: 1, height: r.height + 2).fill()
        }
    }
}

/// Single thermal mini-tile (Label + Temperature + Heat bar)
@MainActor
final class ThermalCellView: NSView {
    private let nameLbl = NSTextField(labelWithString: "")
    private let valLbl = NSTextField(labelWithString: "--")
    private let bar = MiniBarView()
    private let maxTemp: Double
    private let limitTemp: Double

    init(title: String, maxTemp: Double, limitTemp: Double? = nil) {
        self.maxTemp = maxTemp
        self.limitTemp = limitTemp ?? (maxTemp * 0.85)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous

        nameLbl.stringValue = title
        nameLbl.font = .systemFont(ofSize: 9.5, weight: .medium)
        nameLbl.textColor = .secondaryLabelColor

        valLbl.font = .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold)
        valLbl.textColor = .labelColor

        if let lim = limitTemp {
            bar.markerRatio = CGFloat(lim / maxTemp)
        }

        let st = NSStackView(views: [nameLbl, valLbl, bar])
        st.orientation = .vertical
        st.alignment = .leading
        st.spacing = 3
        st.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 7, right: 8)
        st.translatesAutoresizingMaskIntoConstraints = false
        addSubview(st)
        NSLayoutConstraint.activate([
            st.topAnchor.constraint(equalTo: topAnchor),
            st.leadingAnchor.constraint(equalTo: leadingAnchor),
            st.trailingAnchor.constraint(equalTo: trailingAnchor),
            st.bottomAnchor.constraint(equalTo: bottomAnchor),
            bar.widthAnchor.constraint(equalTo: st.widthAnchor, constant: -16),
        ])
        updateAppearance()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        layer?.backgroundColor = Theme.tileFill(self).cgColor
    }

    func update(tempC: Double) {
        valLbl.stringValue = String(format: "%.1f°", tempC)
        let ratio = CGFloat(max(0, min(1.0, tempC / maxTemp)))
        let heat = CGFloat(max(0, tempC / max(1.0, limitTemp)))
        bar.ratio = ratio
        if heat >= 0.95 {
            bar.barColor = .systemRed
        } else if heat >= 0.80 {
            bar.barColor = .systemOrange
        } else {
            bar.barColor = .systemGreen
        }
    }
}

/// Clock row with label, proportional bar, and numeric frequency
@MainActor
final class ClockRowView: NSView {
    private let label = NSTextField(labelWithString: "")
    private let bar = MiniBarView()
    private let valueLbl = NSTextField(labelWithString: "")

    init(title: String) {
        super.init(frame: .zero)
        label.stringValue = title
        label.font = .systemFont(ofSize: 10.5, weight: .medium)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false

        bar.translatesAutoresizingMaskIntoConstraints = false

        valueLbl.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        valueLbl.textColor = .labelColor
        valueLbl.alignment = .right
        valueLbl.translatesAutoresizingMaskIntoConstraints = false

        addSubview(label)
        addSubview(bar)
        addSubview(valueLbl)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.widthAnchor.constraint(equalToConstant: 56),

            valueLbl.trailingAnchor.constraint(equalTo: trailingAnchor),
            valueLbl.centerYAnchor.constraint(equalTo: centerYAnchor),
            valueLbl.widthAnchor.constraint(equalToConstant: 86),

            bar.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 6),
            bar.trailingAnchor.constraint(equalTo: valueLbl.leadingAnchor, constant: -8),
            bar.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(ratio: CGFloat, text: String, color: NSColor) {
        bar.ratio = ratio
        bar.barColor = color
        valueLbl.stringValue = text
    }
}

/// Subsystem status tile (icon + status dot + name + short status)
@MainActor
final class SubsystemTileView: NSView {
    private let iconView = NSImageView()
    private let dotView = NSView()
    private let nameLbl = NSTextField(labelWithString: "")
    private let statusLbl = NSTextField(labelWithString: "--")

    init(symbol: String, title: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous

        iconView.image = Theme.symbol(symbol, size: 12.5, weight: .medium)
        iconView.contentTintColor = .labelColor
        iconView.translatesAutoresizingMaskIntoConstraints = false

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3
        dotView.translatesAutoresizingMaskIntoConstraints = false

        nameLbl.stringValue = title
        nameLbl.font = .systemFont(ofSize: 10, weight: .semibold)
        nameLbl.textColor = .labelColor
        nameLbl.translatesAutoresizingMaskIntoConstraints = false

        statusLbl.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
        statusLbl.textColor = .secondaryLabelColor
        statusLbl.lineBreakMode = .byTruncatingTail
        statusLbl.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(dotView)
        addSubview(nameLbl)
        addSubview(statusLbl)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 36),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),

            nameLbl.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            nameLbl.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            nameLbl.trailingAnchor.constraint(lessThanOrEqualTo: dotView.leadingAnchor, constant: -4),

            statusLbl.leadingAnchor.constraint(equalTo: nameLbl.leadingAnchor),
            statusLbl.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            statusLbl.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),

            dotView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            dotView.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            dotView.widthAnchor.constraint(equalToConstant: 6),
            dotView.heightAnchor.constraint(equalToConstant: 6),
        ])
        updateAppearance()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        layer?.backgroundColor = Theme.tileFill(self).cgColor
    }

    func update(status: String, ok: Bool, accent: NSColor = .systemGreen) {
        statusLbl.stringValue = status
        dotView.layer?.backgroundColor = (ok ? accent : NSColor.tertiaryLabelColor).cgColor
        iconView.contentTintColor = ok ? .labelColor : .tertiaryLabelColor
    }
}

/// Control Center style tile button
@MainActor
final class ControlTileButton: NSControl {
    private let iconView = NSImageView()
    private let titleLbl = NSTextField(labelWithString: "")
    private var isHovered = false
    var isToggled: Bool = false { didSet { updateStyle() } }
    var onClick: (() -> Void)?

    init(symbol: String, title: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.75

        iconView.image = Theme.symbol(symbol, size: 13.5, weight: .medium)
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLbl.stringValue = title
        titleLbl.font = .systemFont(ofSize: 10.5, weight: .medium)
        titleLbl.alignment = .center
        titleLbl.translatesAutoresizingMaskIntoConstraints = false

        let st = NSStackView(views: [iconView, titleLbl])
        st.orientation = .vertical
        st.alignment = .centerX
        st.spacing = 3
        st.translatesAutoresizingMaskIntoConstraints = false
        addSubview(st)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 44),
            st.centerXAnchor.constraint(equalTo: centerXAnchor),
            st.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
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
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClick?()
        }
    }

    func setTitle(_ t: String) { titleLbl.stringValue = t }

    private func updateStyle() {
        if isToggled {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(isHovered ? 0.95 : 0.86).cgColor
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

// MARK: - Main Visual Dashboard Popover

@MainActor
final class StatusPopoverController: NSViewController {
    private let stack = NSStackView()
    private let panelWidth: CGFloat = 392

    // Header
    private let uptimeLbl = NSTextField(labelWithString: "--")
    private let subSpecLbl = NSTextField(labelWithString: "TB322FC · SM8750P")

    // Card 1: Power
    private let ringView = BatteryRingView()
    private let kpiPackVal = NSTextField(labelWithString: "--")
    private let kpiLoadVal = NSTextField(labelWithString: "--")
    private let kpiHealthVal = NSTextField(labelWithString: "--")
    private let sparkline = PowerSparklineView()
    private let battFooterLbl = NSTextField(labelWithString: "")

    // Card 2: Dual Ports
    private let portDiagram = DualPortDiagramView()
    private let usbChipsRow = NSStackView()

    // Card 2b: Adaptive Refresh Rate
    private let refreshPillLbl = NSTextField(labelWithString: "165 Hz")
    private let refreshSeg = NSSegmentedControl(labels: ["智能", "60", "90", "120", "144", "165"], trackingMode: .selectOne, target: nil, action: nil)
    private let autoSubRow = NSStackView()
    private let dailySeg = NSSegmentedControl(labels: ["日常 90Hz", "日常 120Hz"], trackingMode: .selectOne, target: nil, action: nil)
    private let idleDropChk = NSButton(checkboxWithTitle: "静置自动落 60Hz", target: nil, action: nil)
    private let refreshConfigPath = "/Users/Shared/elden-refresh.json"
    private let refreshHintPath = "/Users/Shared/elden-refresh-hint.json"
    private let modeValues = ["auto", "60", "90", "120", "144", "165"]

    // Card 3: Thermal & Clocks
    private let limitPillLbl = NSTextField(labelWithString: "85°C 限温 · 100%")
    private let thermCpu = ThermalCellView(title: "CPU", maxTemp: 95, limitTemp: 85)
    private let thermGpu = ThermalCellView(title: "GPU", maxTemp: 90, limitTemp: 85)
    private let thermSkin = ThermalCellView(title: "机身", maxTemp: 55, limitTemp: 46)
    private let thermXo = ThermalCellView(title: "XO", maxTemp: 60, limitTemp: 52)
    private let clkBig = ClockRowView(title: "大核 2P")
    private let clkLittle = ClockRowView(title: "小核 6E")
    private let clkGpu = ClockRowView(title: "GPU 830")

    // Card 4: Subsystems
    private let tileWifi = SubsystemTileView(symbol: "wifi", title: "Wi-Fi")
    private let tileBt = SubsystemTileView(symbol: "dot.radiowaves.left.and.right", title: "蓝牙")
    private let tileBl = SubsystemTileView(symbol: "sun.max", title: "背光")
    private let tileTouch = SubsystemTileView(symbol: "hand.tap", title: "触控")
    private let tileVpu = SubsystemTileView(symbol: "film", title: "VPU 3.5")
    private let tileUcsi = SubsystemTileView(symbol: "cable.connector.horizontal", title: "UCSI")

    // Actions
    private var rotLockTile: ControlTileButton?
    private var caffeinateTile: ControlTileButton?
    private var caffeinateProc: Process?

    override func loadView() {
        let root = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: 590))
        root.material = .popover
        root.blendingMode = .behindWindow
        root.state = .active

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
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
        buildPowerCard()
        buildRefreshCard()
        buildDualPortCard()
        buildThermalCard()
        buildSubsystemsGrid()
        buildControlTiles()

        self.view = root
    }

    private func makeCard(_ build: (NSStackView) -> Void) -> GlassCardView {
        let card = GlassCardView()
        card.translatesAutoresizingMaskIntoConstraints = false
        let inner = NSStackView()
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 8
        inner.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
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
        card.widthAnchor.constraint(equalToConstant: panelWidth - 28).isActive = true
        return card
    }

    private func makeHeaderRow(_ symbol: String, _ title: String, trailing: NSView? = nil) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false

        let iv = NSImageView()
        iv.image = Theme.symbol(symbol, size: 11.5, weight: .semibold)
        iv.contentTintColor = .secondaryLabelColor
        let lbl = NSTextField(labelWithString: title)
        lbl.font = .systemFont(ofSize: 11, weight: .semibold)
        lbl.textColor = .secondaryLabelColor

        row.addArrangedSubview(iv)
        row.addArrangedSubview(lbl)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(spacer)
        if let tr = trailing {
            row.addArrangedSubview(tr)
        }
        return row
    }

    private func buildHeader() {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 9
        row.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.image = Theme.symbol("ipad.landscape", size: 22, weight: .regular)
        icon.contentTintColor = .labelColor

        let titleCol = NSStackView()
        titleCol.orientation = .vertical
        titleCol.alignment = .leading
        titleCol.spacing = 1
        let title = NSTextField(labelWithString: "Legion Y700 Gen 4")
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.textColor = .labelColor
        subSpecLbl.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        subSpecLbl.textColor = .secondaryLabelColor
        titleCol.addArrangedSubview(title)
        titleCol.addArrangedSubview(subSpecLbl)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        // Uptime capsule with live green dot
        let pill = NSView()
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 9
        pill.layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.13).cgColor
        pill.translatesAutoresizingMaskIntoConstraints = false
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 2.5
        dot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        uptimeLbl.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        uptimeLbl.textColor = .systemGreen
        uptimeLbl.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(dot)
        pill.addSubview(uptimeLbl)
        NSLayoutConstraint.activate([
            pill.heightAnchor.constraint(equalToConstant: 20),
            dot.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 7),
            dot.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 5),
            dot.heightAnchor.constraint(equalToConstant: 5),
            uptimeLbl.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 5),
            uptimeLbl.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -8),
            uptimeLbl.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
        ])

        row.addArrangedSubview(icon)
        row.addArrangedSubview(titleCol)
        row.addArrangedSubview(spacer)
        row.addArrangedSubview(pill)
        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalToConstant: panelWidth - 28).isActive = true
    }

    private func makeKpiCell(title: String, valueField: NSTextField) -> NSView {
        let col = NSStackView()
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 1
        let t = NSTextField(labelWithString: title)
        t.font = .systemFont(ofSize: 9.5, weight: .medium)
        t.textColor = .secondaryLabelColor
        valueField.font = .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold)
        valueField.textColor = .labelColor
        col.addArrangedSubview(t)
        col.addArrangedSubview(valueField)
        return col
    }

    private func buildPowerCard() {
        _ = makeCard { box in
            let innerW = panelWidth - 52
            let body = NSStackView()
            body.orientation = .horizontal
            body.alignment = .centerY
            body.spacing = 12
            body.translatesAutoresizingMaskIntoConstraints = false

            ringView.translatesAutoresizingMaskIntoConstraints = false

            let rightCol = NSStackView()
            rightCol.orientation = .vertical
            rightCol.alignment = .leading
            rightCol.spacing = 7
            rightCol.translatesAutoresizingMaskIntoConstraints = false

            let kpiRow = NSStackView(views: [
                makeKpiCell(title: "电芯净功", valueField: kpiPackVal),
                makeKpiCell(title: "整机负载", valueField: kpiLoadVal),
                makeKpiCell(title: "电池健康", valueField: kpiHealthVal),
            ])
            kpiRow.orientation = .horizontal
            kpiRow.distribution = .fillEqually
            kpiRow.spacing = 6
            kpiRow.translatesAutoresizingMaskIntoConstraints = false

            sparkline.translatesAutoresizingMaskIntoConstraints = false

            rightCol.addArrangedSubview(kpiRow)
            rightCol.addArrangedSubview(sparkline)

            body.addArrangedSubview(ringView)
            body.addArrangedSubview(rightCol)
            box.addArrangedSubview(body)

            // Thin footer divider + compact telemetry specs
            let sep = NSBox()
            sep.boxType = .separator
            sep.translatesAutoresizingMaskIntoConstraints = false
            box.addArrangedSubview(sep)

            battFooterLbl.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
            battFooterLbl.textColor = .secondaryLabelColor
            box.addArrangedSubview(battFooterLbl)

            NSLayoutConstraint.activate([
                body.widthAnchor.constraint(equalToConstant: innerW),
                kpiRow.widthAnchor.constraint(equalToConstant: innerW - 94),
                sparkline.widthAnchor.constraint(equalToConstant: innerW - 94),
                sep.widthAnchor.constraint(equalToConstant: innerW),
            ])
        }
    }

    private func buildRefreshCard() {
        _ = makeCard { box in
            let innerW = panelWidth - 52
            refreshPillLbl.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
            refreshPillLbl.textColor = .controlAccentColor
            let hdr = makeHeaderRow("display", "屏幕刷新率 · 自适应", trailing: refreshPillLbl)
            box.addArrangedSubview(hdr)
            hdr.widthAnchor.constraint(equalToConstant: innerW).isActive = true

            refreshSeg.segmentStyle = .rounded
            refreshSeg.controlSize = .small
            refreshSeg.target = self
            refreshSeg.action = #selector(refreshModeChanged(_:))
            refreshSeg.translatesAutoresizingMaskIntoConstraints = false
            box.addArrangedSubview(refreshSeg)
            refreshSeg.widthAnchor.constraint(equalToConstant: innerW).isActive = true

            dailySeg.segmentStyle = .rounded
            dailySeg.controlSize = .mini
            dailySeg.target = self
            dailySeg.action = #selector(refreshAutoOptionChanged(_:))

            idleDropChk.controlSize = .small
            idleDropChk.font = .systemFont(ofSize: 10, weight: .medium)
            idleDropChk.target = self
            idleDropChk.action = #selector(refreshAutoOptionChanged(_:))

            autoSubRow.orientation = .horizontal
            autoSubRow.alignment = .centerY
            autoSubRow.spacing = 8
            autoSubRow.addArrangedSubview(dailySeg)
            let sp = NSView()
            sp.setContentHuggingPriority(.defaultLow, for: .horizontal)
            autoSubRow.addArrangedSubview(sp)
            autoSubRow.addArrangedSubview(idleDropChk)
            autoSubRow.translatesAutoresizingMaskIntoConstraints = false
            box.addArrangedSubview(autoSubRow)
            autoSubRow.widthAnchor.constraint(equalToConstant: innerW).isActive = true

            syncRefreshControlsFromDisk()
        }
    }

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
            // Write directly (not .atomic rename) so sticky /Users/Shared never fails with EACCES
            try? data.write(to: URL(fileURLWithPath: refreshConfigPath))
            chmod(refreshConfigPath, 0o666)
        }
    }

    private func syncRefreshControlsFromDisk() {
        let dict = loadRefreshConfigDict()
        let mode = (dict["mode"] as? String) ?? "auto"
        let idx = modeValues.firstIndex(of: mode) ?? 0
        refreshSeg.selectedSegment = idx
        let daily = (dict["daily_hz"] as? Int) ?? 120
        dailySeg.selectedSegment = (daily == 90) ? 0 : 1
        let idleDrop = (dict["idle_drop"] as? Bool) ?? true
        idleDropChk.state = idleDrop ? .on : .off
        autoSubRow.isHidden = (mode != "auto")
    }

    @objc private func refreshModeChanged(_ sender: NSSegmentedControl) {
        let idx = max(0, min(modeValues.count - 1, sender.selectedSegment))
        var dict = loadRefreshConfigDict()
        dict["mode"] = modeValues[idx]
        saveRefreshConfigDict(dict)
        autoSubRow.isHidden = (modeValues[idx] != "auto")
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

    private func buildDualPortCard() {
        _ = makeCard { box in
            let innerW = panelWidth - 52
            let hdr = makeHeaderRow("cable.connector.horizontal", "双 USB-C 端口拓扑")
            box.addArrangedSubview(hdr)
            hdr.widthAnchor.constraint(equalToConstant: innerW).isActive = true

            portDiagram.translatesAutoresizingMaskIntoConstraints = false
            box.addArrangedSubview(portDiagram)
            portDiagram.widthAnchor.constraint(equalToConstant: innerW).isActive = true

            usbChipsRow.orientation = .horizontal
            usbChipsRow.spacing = 5
            usbChipsRow.alignment = .centerY
            usbChipsRow.isHidden = true
            box.addArrangedSubview(usbChipsRow)
        }
    }

    private func buildThermalCard() {
        _ = makeCard { box in
            let innerW = panelWidth - 52
            limitPillLbl.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
            limitPillLbl.textColor = .secondaryLabelColor
            let hdr = makeHeaderRow("thermometer.medium", "温控与 SM8750P 算力", trailing: limitPillLbl)
            box.addArrangedSubview(hdr)
            hdr.widthAnchor.constraint(equalToConstant: innerW).isActive = true

            // 4-column thermal gauge grid
            let tRow = NSStackView(views: [thermCpu, thermGpu, thermSkin, thermXo])
            tRow.orientation = .horizontal
            tRow.distribution = .fillEqually
            tRow.spacing = 6
            tRow.translatesAutoresizingMaskIntoConstraints = false
            box.addArrangedSubview(tRow)
            tRow.widthAnchor.constraint(equalToConstant: innerW).isActive = true

            // 3 clock progress bars
            let clkStack = NSStackView(views: [clkBig, clkLittle, clkGpu])
            clkStack.orientation = .vertical
            clkStack.spacing = 4
            clkStack.translatesAutoresizingMaskIntoConstraints = false
            box.addArrangedSubview(clkStack)
            NSLayoutConstraint.activate([
                clkStack.widthAnchor.constraint(equalToConstant: innerW),
                clkBig.widthAnchor.constraint(equalToConstant: innerW),
                clkLittle.widthAnchor.constraint(equalToConstant: innerW),
                clkGpu.widthAnchor.constraint(equalToConstant: innerW),
            ])
        }
    }

    private func buildSubsystemsGrid() {
        _ = makeCard { box in
            let innerW = panelWidth - 52
            let r1 = NSStackView(views: [tileWifi, tileBt, tileBl])
            r1.orientation = .horizontal
            r1.distribution = .fillEqually
            r1.spacing = 6
            r1.translatesAutoresizingMaskIntoConstraints = false

            let r2 = NSStackView(views: [tileTouch, tileVpu, tileUcsi])
            r2.orientation = .horizontal
            r2.distribution = .fillEqually
            r2.spacing = 6
            r2.translatesAutoresizingMaskIntoConstraints = false

            box.addArrangedSubview(r1)
            box.addArrangedSubview(r2)
            NSLayoutConstraint.activate([
                r1.widthAnchor.constraint(equalToConstant: innerW),
                r2.widthAnchor.constraint(equalToConstant: innerW),
            ])
        }
    }

    private func buildControlTiles() {
        let kbd = ControlTileButton(symbol: "keyboard", title: "软键盘")
        kbd.onClick = { [weak self] in self?.toggleKeyboard() }

        let rotLock = ControlTileButton(symbol: "lock.rotation", title: "自动旋转")
        rotLock.onClick = { [weak self] in self?.toggleRotationLock() }
        rotLockTile = rotLock

        let caff = ControlTileButton(symbol: "cup.and.saucer", title: "防息屏")
        caff.onClick = { [weak self] in self?.toggleCaffeinate() }
        caffeinateTile = caff

        let settings = ControlTileButton(symbol: "gearshape", title: "设置")
        settings.onClick = { [weak self] in self?.openSettings() }

        let quit = ControlTileButton(symbol: "power", title: "退出")
        quit.onClick = { [weak self] in self?.quitApp() }

        let row = NSStackView(views: [kbd, rotLock, caff, settings, quit])
        row.orientation = .horizontal
        row.distribution = .fillEqually
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalToConstant: panelWidth - 28).isActive = true
    }

    func recordSample(_ s: EldenSnapshot) {
        loadViewIfNeeded()
        sparkline.push(s.activeDisplayPowerW, charging: s.isCharging)
    }

    func update(with s: EldenSnapshot) {
        loadViewIfNeeded()

        let nominalGB = Int(ceil(s.memGB))
        subSpecLbl.stringValue = "TB322FC · SM8750P · \(nominalGB) GB"
        uptimeLbl.stringValue = s.uptimeStr

        // Card 1: Power
        ringView.percent = s.percent
        ringView.isCharging = s.isCharging
        ringView.externalConnected = s.externalConnected

        let pSign = s.packPowerW >= 0 ? "+" : ""
        kpiPackVal.stringValue = String(format: "%@%.1fW", pSign, s.packPowerW)
        kpiPackVal.textColor = s.packPowerW >= 0.3 ? .systemGreen : .labelColor
        kpiLoadVal.stringValue = String(format: "%.1fW", s.systemLoadW)
        kpiHealthVal.stringValue = s.batteryHealthPct > 0 ? "\(s.batteryHealthPct)%" : "--"

        battFooterLbl.stringValue = String(
            format: "%.2fV · %+.2fA · %.1f°C · %d 次循环 · %d/%d mAh · 错 %lld",
            s.packVoltageV, s.packCurrentA, s.batteryTempC,
            s.cycleCount, s.fullCapacityMah, s.designCapacityMah, s.batteryErrors
        )

        // Card 2b: Refresh Rate
        if s.refreshReason.isEmpty {
            refreshPillLbl.stringValue = "\(s.refreshHz) Hz"
        } else {
            refreshPillLbl.stringValue = "\(s.refreshHz) Hz · \(s.refreshReason)"
        }
        syncRefreshControlsFromDisk()

        // Card 2: Dual USB-C Diagram + USB device chips
        portDiagram.snapshot = s
        rebuildDeviceChips(s.usbDevices)

        // Card 3: Thermal & Clocks
        limitPillLbl.stringValue = "85°C 限温 · 算力 \(s.cpuSpeedLimit)%"
        limitPillLbl.textColor = s.cpuSpeedLimit < 100 ? .systemOrange : .secondaryLabelColor
        thermCpu.update(tempC: s.cpuTempC)
        thermGpu.update(tempC: s.gpuTempC)
        thermSkin.update(tempC: s.skinTempC)
        thermXo.update(tempC: s.xoTempC)

        let bigG = Double(s.cpu1Mhz) / 1000.0
        let litG = Double(s.cpu0Mhz) / 1000.0
        clkBig.update(ratio: CGFloat(bigG / 4.47), text: String(format: "%.2f GHz", bigG), color: .controlAccentColor)
        clkLittle.update(ratio: CGFloat(litG / 3.53), text: String(format: "%.2f GHz", litG), color: .systemTeal)
        let gpuFrac = s.gpuMaxMhz > 0 ? CGFloat(Double(s.gpuMaxMhz) / 1100.0) : (s.gpuCoolingState == 0 ? 1.0 : 0.6)
        let gpuText = s.gpuMaxMhz > 0 ? "\(s.gpuMaxMhz) MHz · c\(s.gpuCoolingState)" : "满血 · cool \(s.gpuCoolingState)"
        clkGpu.update(ratio: gpuFrac, text: gpuText, color: s.gpuCoolingState > 0 ? .systemOrange : .systemIndigo)

        // Card 4: Subsystems Matrix
        if let ip = s.wifiIP {
            let shortIp = ip.split(separator: ".").suffix(2).joined(separator: ".")
            tileWifi.update(status: "·\(shortIp)", ok: true)
        } else {
            tileWifi.update(status: "未连接", ok: false)
        }
        let btOk = s.btState.contains("412") || s.btState.contains("up")
        tileBt.update(status: btOk ? "WCN H4" : "离线", ok: btOk)
        tileBl.update(status: String(format: "%.0f nits", s.brightnessNits), ok: s.backlightErr == 0)
        tileTouch.update(status: s.touchAlive ? "NT36536" : "离线", ok: s.touchAlive)
        tileVpu.update(status: s.vpuActive ? "就绪" : "待机", ok: s.vpuActive, accent: .systemBlue)
        tileUcsi.update(status: s.ucsiConnectors >= 2 ? "双口就绪" : "单口", ok: s.ucsiOk)

        // Actions
        let rotLocked = isRotationLocked()
        rotLockTile?.isToggled = rotLocked
        rotLockTile?.setTitle(rotLocked ? "旋转已锁" : "自动旋转")
        let caffOn = (caffeinateProc?.isRunning == true)
        caffeinateTile?.isToggled = caffOn
        caffeinateTile?.setTitle(caffOn ? "防息屏 开" : "防息屏")
    }

    private func rebuildDeviceChips(_ devices: [String]) {
        for v in usbChipsRow.arrangedSubviews {
            usbChipsRow.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        guard !devices.isEmpty else {
            usbChipsRow.isHidden = true
            return
        }
        usbChipsRow.isHidden = false
        let shown = Array(devices.prefix(3))
        for name in shown {
            let short = name.count > 16 ? String(name.prefix(15)) + "…" : name
            let chip = NSView()
            chip.wantsLayer = true
            chip.layer?.cornerRadius = 5
            chip.layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.14).cgColor
            chip.translatesAutoresizingMaskIntoConstraints = false
            let lbl = NSTextField(labelWithString: short)
            lbl.font = .systemFont(ofSize: 9.5, weight: .medium)
            lbl.textColor = .systemBlue
            lbl.translatesAutoresizingMaskIntoConstraints = false
            chip.addSubview(lbl)
            NSLayoutConstraint.activate([
                chip.heightAnchor.constraint(equalToConstant: 18),
                lbl.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 6),
                lbl.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -6),
                lbl.centerYAnchor.constraint(equalTo: chip.centerYAnchor),
            ])
            usbChipsRow.addArrangedSubview(chip)
        }
        if devices.count > 3 {
            let more = NSTextField(labelWithString: "+\(devices.count - 3)")
            more.font = .systemFont(ofSize: 9.5, weight: .semibold)
            more.textColor = .secondaryLabelColor
            usbChipsRow.addArrangedSubview(more)
        }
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
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }

    private func quitApp() {
        caffeinateProc?.terminate()
        NSApp.terminate(nil)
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

    private func scheduleTimer(interval: TimeInterval) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    private func refresh() {
        let s = EldenSnapshot.collect()
        panelVC.recordSample(s)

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
            btn.toolTip = "Lenovo Legion Y700 Gen 4 状态监测"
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
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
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
            panelVC.recordSample(s)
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
