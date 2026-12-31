// SPDX-License-Identifier: BSD-2-Clause-Patent
// For the Y700's own 49-byte, 8-slot direct digitizer reports only.
import AppKit
import Darwin
import IOKit.hid
import ApplicationServices
import ColorSync

struct PadGesture {
    enum Output: Equatable {
        case move(CGPoint), scroll(CGPoint), button(Bool, Int), secondary, swipe(UInt16)
    }
    var start = 0.0, lastTap = -10.0
    var peak = 0, prior = 0
    var origin = CGPoint.zero, last = CGPoint.zero
    var travel: CGFloat = 0
    var dragging = false
    var swiped = false
    var canceled = false
    var ids = 0
    var lastFrame = 0.0

    static func contact(_ x:CGFloat, _ y:CGFloat, _ rotation:Int) -> CGPoint {
        switch rotation {
        case 90: return CGPoint(x:1-y,y:x)
        case 180:return CGPoint(x:1-x,y:1-y)
        case 270:return CGPoint(x:y,y:1-x)
        default:return CGPoint(x:x,y:y)
        }
    }

    static func clampPointer(_ point: CGPoint, displays: [CGRect]) -> CGPoint {
        guard !displays.isEmpty else { return point }
        for rect in displays where rect.width > 0 && rect.height > 0 {
            if point.x >= rect.minX && point.x <= rect.maxX - 1 &&
               point.y >= rect.minY && point.y <= rect.maxY - 1 {
                return point
            }
        }
        var best = point
        var bestDistSq = CGFloat.greatestFiniteMagnitude
        for rect in displays where rect.width > 0 && rect.height > 0 {
            let cx = min(rect.maxX - 1, max(rect.minX, point.x))
            let cy = min(rect.maxY - 1, max(rect.minY, point.y))
            let dx = point.x - cx, dy = point.y - cy
            let d2 = dx * dx + dy * dy
            if d2 < bestDistSq {
                bestDistSq = d2
                best = CGPoint(x: cx, y: cy)
            }
        }
        return best
    }

    mutating func cancelActive() {
        let hadContact = canceled || prior > 0 || ids != 0
        self = Self()
        if hadContact { canceled = true }
    }

    mutating func frame(_ p: CGPoint, ids mask:Int, now:Double, cancel:Bool=false,
                        pointerScale: CGFloat = 1.0, scrollScale: CGFloat = 1.0) -> [Output] {
        let count = mask.nonzeroBitCount
        var out:[Output] = []
        if cancel { canceled = true }
        if canceled {
            if dragging {out.append(.button(false,2))}
            dragging = false
            if count == 0 {self = Self()}
            return out
        }
        if count == 0 {
            if dragging {out.append(.button(false,2))}
            else if now-start < 0.32 && travel < 7 {
                if peak == 1 {
                    out = [.button(true,1),.button(false,1)]
                    lastTap = now
                } else if peak == 2 {out = [.secondary]; lastTap = -10}
            }
            let tap = lastTap
            self = Self()
            lastTap = tap
            return out
        }
        defer { prior=count; ids=mask; last=p; lastFrame=now }
        if prior == 0 { start=now; travel=0 }
        if count != prior || mask != ids {
            origin=p
            if count > 1 {
                if dragging {out.append(.button(false,2)); dragging=false}
                lastTap = -10
            } else if prior == 0 && now-lastTap < 0.32 {
                dragging=true
                lastTap = -10
                out.append(.button(true,2))
            }
            peak=max(peak,count)
            return out
        }
        guard count == peak else {return []}
        let dx=p.x-last.x, dy=p.y-last.y
        let ax=p.x-origin.x, ay=p.y-origin.y
        let oldTravel=travel
        travel=max(travel,hypot(ax,ay))
        guard travel >= 3, dx != 0 || dy != 0 else {return []}
        let pScale = max(0.25, min(3.0, pointerScale))
        let sScale = max(0.25, min(3.0, scrollScale))
        if count == 1 {
            let v=hypot(dx,dy)/max(0.004,now-lastFrame)
            let gain=(0.85+min(1.85,v/470))*pScale
            out.append(.move(CGPoint(x:dx*gain,y:dy*gain)))
        } else if count == 2 && travel >= 7 {
            let k = 1.6 * sScale
            out.append(.scroll(CGPoint(x:(oldTravel < 7 ? ax : dx)*k,y:(oldTravel < 7 ? ay : dy)*k)))
        } else if count == 3 && !swiped && travel > 95 {
            swiped=true
            out.append(.swipe(abs(ax)>abs(ay) ? (ax<0 ? 124:123) : (ay<0 ? 126:125)))
        }
        return out
    }
}

/// Maps macOS System Settings -> Trackpad tracking/scroll preferences & IOHIDSystem HIDParameters
/// onto EldenPad pointer and two-finger scroll gains (adapted from iDroid #4665).
struct PadSpeedCurve {
    static let defaultPointerScaling: Double = 0.875   // macOS default com.apple.trackpad.scaling
    static let defaultScrollScaling: Double = 0.3125   // macOS default HIDScrollAcceleration (20480 / 65536)

    static func pointerMultiplier(for scaling: Double?) -> CGFloat {
        guard let raw = scaling, raw.isFinite else { return 1.0 }
        let clamped = max(0.0, min(3.0, raw))
        if clamped <= defaultPointerScaling {
            let t = clamped / defaultPointerScaling
            return CGFloat(0.55 + 0.45 * t)
        } else {
            let t = (clamped - defaultPointerScaling) / (3.0 - defaultPointerScaling)
            return CGFloat(1.0 + 1.0 * t)
        }
    }

    static func scrollMultiplier(for scaling: Double?) -> CGFloat {
        guard let raw = scaling, raw.isFinite else { return 1.0 }
        let clamped = max(0.0, min(1.0, raw))
        if clamped <= defaultScrollScaling {
            let t = clamped / defaultScrollScaling
            return CGFloat(0.55 + 0.45 * t)
        } else {
            let t = (clamped - defaultScrollScaling) / (1.0 - defaultScrollScaling)
            return CGFloat(1.0 + 0.85 * t)
        }
    }

    private static func readHIDParameterFixed16(_ key: String) -> Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let params = IORegistryEntryCreateCFProperty(service, "HIDParameters" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any],
              let num = params[key] as? NSNumber else { return nil }
        return num.doubleValue / 65536.0
    }

    static func currentMultipliers() -> (pointer: CGFloat, scroll: CGFloat) {
        let global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        let pointerPref = (global?["com.apple.trackpad.scaling"] as? NSNumber)?.doubleValue
            ?? readHIDParameterFixed16("HIDTrackpadAcceleration")
            ?? (global?["com.apple.mouse.scaling"] as? NSNumber)?.doubleValue
            ?? readHIDParameterFixed16("HIDPointerAcceleration")
        let scrollPref = (global?["com.apple.scrollwheel.scaling"] as? NSNumber)?.doubleValue
            ?? readHIDParameterFixed16("HIDTrackpadScrollAcceleration")
            ?? readHIDParameterFixed16("HIDScrollAcceleration")
        return (pointerMultiplier(for: pointerPref), scrollMultiplier(for: scrollPref))
    }
}

// Check in EldenPad, the process that actually posts pointer events.
func padCanPostEvents(requestIfNeeded: Bool,
                      check: () -> Bool = CGPreflightPostEventAccess,
                      request: () -> Bool = CGRequestPostEventAccess) -> Bool {
    if check() { return true }
    return requestIfNeeded && (request() || check())
}

struct PadExternalEDID: Equatable {
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
}

// Parse EDID vendor/model/serial encoded in the NativeGopDisplay external IOMFBUUID
// (e.g. "10ACA1D0-3055-4842-0707-E60002580154" -> vendor 0x10AC, model 0xA1D0, serial 0x30554842).
func padExternalUUIDIdentity(_ uuidString: String) -> PadExternalEDID? {
    let parts = uuidString.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 5,
          parts[0].count == 8, parts[1].count == 4, parts[2].count == 4,
          parts[3].count == 4, parts[4].count == 12,
          parts.allSatisfy({ $0.allSatisfy({ $0.isASCII && $0.isHexDigit }) }),
          let vendorModel = UInt32(parts[0], radix: 16),
          let serialHi = UInt32(parts[1], radix: 16),
          let serialLo = UInt32(parts[2], radix: 16) else {
        return nil
    }
    let vendor = (vendorModel >> 16) & 0xffff
    let model = vendorModel & 0xffff
    let serial = (serialHi << 16) | serialLo
    guard vendor != 0 && model != 0 else { return nil }
    return PadExternalEDID(vendor: vendor, model: model, serial: serial)
}

enum PadDirectDisplayLookup: Equatable {
    case miss
    case awake(CGDirectDisplayID)
    case asleep
}

struct PadDisplayCandidate {
    let id: CGDirectDisplayID
    let isBuiltin: Bool
    let isOnline: Bool
    let isAsleep: Bool
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
}

// Resolve the physical DP external display ID.
// WindowServer may remap external monitors via DisplayUUIDMappings_v3 instead of
// adopting IOMFBUUID directly, making CGDisplayGetDisplayIDFromUUID return 0.
// Match EDID vendor/model (and serial to disambiguate identical models) across all
// online non-builtin displays—including asleep ones—before checking sleep state,
// and never fall back blindly to an unrelated sole external (e.g. a virtual display).
func padResolveExternalDisplay(iomfbUUID: String,
                               edid: PadExternalEDID? = nil,
                               directLookup: (String) -> PadDirectDisplayLookup,
                               candidates: () -> [PadDisplayCandidate]) -> CGDirectDisplayID? {
    guard iomfbUUID != "00000000-0000-0000-0000-000000000000" else { return nil }
    switch directLookup(iomfbUUID) {
    case .awake(let display):
        if display != 0 { return display }
    case .asleep:
        return nil
    case .miss:
        break
    }
    guard let expected = edid ?? padExternalUUIDIdentity(iomfbUUID),
          expected.vendor != 0 && expected.model != 0 else {
        return nil
    }
    let externals = candidates().filter { !$0.isBuiltin && $0.isOnline }
    let modelMatches = externals.filter { $0.vendor == expected.vendor && $0.model == expected.model }
    guard !modelMatches.isEmpty else { return nil }
    if modelMatches.count == 1 {
        let matched = modelMatches[0]
        if expected.serial != 0 && matched.serial != 0 && matched.serial != expected.serial {
            return nil
        }
        return matched.isAsleep ? nil : matched.id
    }
    guard expected.serial != 0 else { return nil }
    let serialMatches = modelMatches.filter { $0.serial == expected.serial }
    guard serialMatches.count == 1 else { return nil }
    return serialMatches[0].isAsleep ? nil : serialMatches[0].id
}

final class PadDriver: NSObject, NSApplicationDelegate {
    private let externalOnly = CommandLine.arguments.contains("--external-only")
    private let externalPad = CommandLine.arguments.contains("--external-pad")
    private var desktop: Bool { externalOnly || externalPad }
    private var panel: CGDirectDisplayID = 0
    private var monitor: CGDirectDisplayID = 0
    private var backlight: io_service_t = 0
    private var missedBlanks = 0
    private var desktopActivity: NSObjectProtocol?

    // The DP framebuffer also exists while disconnected, with an all-zero UUID.
    // Match the physical output even when a virtual display is already online or
    // WindowServer remapped the external display UUID in DisplayUUIDMappings_v3.
    private func externalDisplay() -> CGDirectDisplayID? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("NativeGopDisplay"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            func property(_ key: String) -> String? {
                IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String
            }
            func edidAttributes() -> PadExternalEDID? {
                guard let attrs = IORegistryEntryCreateCFProperty(service, "DisplayAttributes" as CFString,
                                                                  kCFAllocatorDefault, 0)?
                        .takeRetainedValue() as? [String: Any],
                      let product = attrs["ProductAttributes"] as? [String: Any],
                      let vendor = (product["LegacyManufacturerID"] as? NSNumber)?.uint32Value,
                      let model = (product["ProductID"] as? NSNumber)?.uint32Value,
                      vendor != 0 && model != 0 else { return nil }
                let serial = (product["SerialNumber"] as? NSNumber)?.uint32Value ?? 0
                return PadExternalEDID(vendor: vendor, model: model, serial: serial)
            }
            guard property("NativeGopDisplayRole") == "external",
                  let id = property("IOMFBUUID") else { continue }
            let resolved = padResolveExternalDisplay(
                iomfbUUID: id,
                edid: edidAttributes(),
                directLookup: { raw in
                    guard let uuid = CFUUIDCreateFromString(nil, raw as CFString) else { return .miss }
                    let display = CGDisplayGetDisplayIDFromUUID(uuid)
                    guard display != 0 && CGDisplayIsOnline(display) != 0 else { return .miss }
                    return CGDisplayIsAsleep(display) == 0 ? .awake(display) : .asleep
                },
                candidates: {
                    var displays = [CGDirectDisplayID](repeating: 0, count: 16)
                    var count: UInt32 = 0
                    guard CGGetOnlineDisplayList(16, &displays, &count) == .success else { return [] }
                    return displays.prefix(Int(count)).map { d in
                        let isBuiltin = CGDisplayIsBuiltin(d) != 0 ||
                            (CGDisplayVendorNumber(d) == 0x0610 && CGDisplayModelNumber(d) == 0x8750)
                        return PadDisplayCandidate(
                            id: d,
                            isBuiltin: isBuiltin,
                            isOnline: CGDisplayIsOnline(d) != 0,
                            isAsleep: CGDisplayIsAsleep(d) != 0,
                            vendor: CGDisplayVendorNumber(d),
                            model: CGDisplayModelNumber(d),
                            serial: CGDisplaySerialNumber(d)
                        )
                    }
                }
            )
            if let resolved { return resolved }
        }
        return nil
    }

    private func startDesktop() -> Bool {
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &displays, &count) == .success else { return false }
        let online = displays.prefix(Int(count))
        guard let internalID = online.first(where: { CGDisplayIsBuiltin($0) != 0 ||
            (CGDisplayVendorNumber($0) == 0x0610 && CGDisplayModelNumber($0) == 0x8750) }),
              let externalID = externalDisplay(), externalID != internalID, online.contains(externalID)
        else { return false }
        panel = internalID
        monitor = externalID
        backlight = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("ErhaiBacklight"))
        guard backlight != 0 else { return false }
        // Keep all windows and the pointer on one desktop. WindowServer restores the
        // previous layout when this helper releases the digitizer and exits.
        if !mirrored {
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success else { return false }
            guard CGConfigureDisplayMirrorOfDisplay(config, panel, monitor) == .success else {
                CGCancelDisplayConfiguration(config)
                return false
            }
            guard CGCompleteDisplayConfiguration(config, .forAppOnly) == .success else { return false }
        }
        // App Nap may otherwise coalesce the lease timer while a physical mouse is in use.
        desktopActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                               reason: "外接显示器正在使用")
        return refreshDesktop()
    }

    private var mirrored: Bool {
        CGDisplayMirrorsDisplay(panel) == monitor || CGDisplayMirrorsDisplay(monitor) == panel
    }

    private func refreshDesktop() -> Bool {
        guard externalDisplay() == monitor, mirrored, allowed() else { return false }
        guard IORegistryEntrySetCFProperties(backlight,
            ["elden-panel-blank": true] as NSDictionary) == KERN_SUCCESS else { return false }
        let applied = IORegistryEntryCreateCFProperty(backlight, "elden-panel-blanked" as CFString,
                                                       kCFAllocatorDefault, 0)?.takeRetainedValue()
        missedBlanks = applied as? Bool == true ? 0 : missedBlanks + 1
        return missedBlanks < 3
    }

    private var device: IOHIDDevice?
    private var manager: IOHIDManager?
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity:64)
    var gesture=PadGesture()
    private var timer:Timer?
    private var hasContact=false
    private var down=false
    private var rotation=0
    private var bounds=CGRect.zero
    private var pointerScale: CGFloat = 1.0
    private var scrollScale: CGFloat = 1.0
    private var lastSpeedRefreshAt: TimeInterval = -.infinity
    private static let speedRefreshIntervalSec: TimeInterval = 15.0
    private let source=CGEventSource(stateID:.hidSystemState)
    private var pos:CGPoint { CGEvent(source:nil)?.location ?? CGPoint(x:bounds.midX,y:bounds.midY) }

    private func allowed() -> Bool {
        guard let s=CGSessionCopyCurrentDictionary() as? [String:Any] else {return false}
        return s[kCGSessionOnConsoleKey as String] as? Bool == true &&
            s[kCGSessionLoginDoneKey as String] as? Bool == true && s["CGSSessionScreenIsLocked"] as? Bool != true
    }

    func applicationDidFinishLaunching(_ n:Notification) {
        // XNU AMP 2P+6E placement: elevate HID forwarding thread QoS without hard-pinning onto 2 Prime cores.
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
        guard allowed() else { stop(); return }
        guard externalOnly || padCanPostEvents(requestIfNeeded: true) else {
            permissionLost()
            return
        }
        let m=IOHIDManagerCreate(nil,0)
        manager=m
        let match:[String:Any]=[kIOHIDVendorIDKey:0x1af4,kIOHIDProductIDKey:0x5453,kIOHIDTransportKey:"SPI",kIOHIDPrimaryUsagePageKey:13,kIOHIDPrimaryUsageKey:4]
        IOHIDManagerSetDeviceMatching(m,match as CFDictionary)
        guard let devices=IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice>,devices.count==1, let d=devices.first,
              (IOHIDDeviceGetProperty(d,kIOHIDMaxInputReportSizeKey as CFString) as? NSNumber)?.intValue==49,
              IOHIDDeviceOpen(d,IOOptionBits(kIOHIDOptionsTypeSeizeDevice))==0 else { stop();return }
        device=d
        if desktop && !startDesktop() { stop(); return }
        refreshSpeedScales(force: true)
        rotate()
        IOHIDDeviceRegisterRemovalCallback(d, { context, _, _ in
            guard let context else { return }
            Unmanaged<PadDriver>.fromOpaque(context).takeUnretainedValue().stop()
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceRegisterInputReportCallback(d,buffer,64,{ctx,rc,_,_,id,p,n in
            guard let ctx else {return}
            let selfRef=Unmanaged<PadDriver>.fromOpaque(ctx).takeUnretainedValue()
            guard rc==0, id==1, n==49 || n==48 else {selfRef.stop(); return}
            selfRef.report(p,n:n)
        },Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(d,CFRunLoopGetMain(),CFRunLoopMode.commonModes.rawValue)
        let w=NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification,NSWorkspace.willSleepNotification,NSWorkspace.sessionDidResignActiveNotification] {
            w.addObserver(self,selector:#selector(stop),name:name,object:nil)
        }
        DistributedNotificationCenter.default().addObserver(self,selector:#selector(stop),name:.init("com.apple.screenIsLocked"),object:nil)
        NotificationCenter.default.addObserver(self,selector:#selector(rotate),name:NSApplication.didChangeScreenParametersNotification,object:nil)
        timer=Timer.scheduledTimer(withTimeInterval:1,repeats:true) { [weak self] _ in
            guard let self else {return}
            self.refreshSpeedScales(force: false)
            guard self.allowed(),
                  !NSRunningApplication.runningApplications(withBundleIdentifier:"org.elden.EldenStatus").isEmpty,
                  !self.desktop || self.refreshDesktop() else {
                self.stop()
                return
            }
            if !self.externalOnly && !padCanPostEvents(requestIfNeeded: false) { self.permissionLost() }
        }
        // An external mouse may be used for the entire desktop session.
        if desktop { return }
        // Never keep a panel that isn't delivering contact reports.
        DispatchQueue.main.asyncAfter(deadline:.now()+12) { [weak self] in
            if self?.hasContact == false {self?.stop()}
        }
        NSCursor.setHiddenUntilMouseMoves(false)
        move(CGPoint(x:bounds.midX,y:bounds.midY))
    }

    private func permissionLost() {
        // Restore direct touch before Status presents the alert.
        releaseDevice()
        DistributedNotificationCenter.default().postNotificationName(
            .init("org.elden.EldenPad.postAccessDenied"), object: nil, userInfo: nil, deliverImmediately: true)
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ n:Notification) { releaseDevice() }
    func releaseDevice() {
        if let desktopActivity {
            ProcessInfo.processInfo.endActivity(desktopActivity)
            self.desktopActivity = nil
        }
        if backlight != 0 {
            IORegistryEntrySetCFProperties(backlight, ["elden-panel-blank": false] as NSDictionary)
            IOObjectRelease(backlight)
            backlight = 0
        }
        guard let d=device else {return}
        device=nil
        timer?.invalidate()
        if down {click(.leftMouseUp,.left,1)}
        IOHIDDeviceUnscheduleFromRunLoop(d,CFRunLoopGetMain(),CFRunLoopMode.commonModes.rawValue)
        IOHIDDeviceClose(d,IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        if !desktop && allowed() && NSScreen.screens.count == 1 {
            CGWarpMouseCursorPosition(CGPoint(x:bounds.maxX-1,y:bounds.maxY-1))
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }
    @objc func stop() { releaseDevice(); NSApp.terminate(nil) }
    private func refreshSpeedScales(force: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard force || (now - lastSpeedRefreshAt >= Self.speedRefreshIntervalSec) else { return }
        lastSpeedRefreshAt = now
        let m = PadSpeedCurve.currentMultipliers()
        pointerScale = m.pointer
        scrollScale = m.scroll
    }
    @objc func rotate() {
        if down {click(.leftMouseUp,.left,1); down=false}
        gesture.cancelActive()
        let d=CGMainDisplayID()
        bounds=CGDisplayBounds(d)
        rotation=(Int(CGDisplayRotation(desktop ? panel : d).rounded())+360)%360
    }
    private func activeDisplayBounds() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [bounds] }
        var list = Array(repeating: CGDirectDisplayID(0), count: Int(count))
        guard CGGetActiveDisplayList(count, &list, &count) == .success, count > 0 else { return [bounds] }
        let rects = list.prefix(Int(count)).map { CGDisplayBounds($0) }.filter { $0.width > 0 && $0.height > 0 }
        return rects.isEmpty ? [bounds] : rects
    }
    private func click(_ type:CGEventType,_ button:CGMouseButton,_ count:Int) {
        let e=CGEvent(mouseEventSource:source,mouseType:type,mouseCursorPosition:pos,mouseButton:button)
        e?.setIntegerValueField(.mouseEventClickState,value:Int64(count))
        e?.post(tap:.cghidEventTap)
    }
    private func move(_ point:CGPoint) {
        let location=PadGesture.clampPointer(point, displays: activeDisplayBounds())
        let old=pos
        let e=CGEvent(mouseEventSource:source,mouseType:down ? .leftMouseDragged : .mouseMoved,mouseCursorPosition:location,mouseButton:.left)
        e?.setDoubleValueField(.mouseEventDeltaX,value:location.x-old.x)
        e?.setDoubleValueField(.mouseEventDeltaY,value:location.y-old.y)
        e?.post(tap:.cghidEventTap)
    }
    func report(_ p:UnsafePointer<UInt8>,n:Int) {
        guard device != nil && !externalOnly else {return}
        var x=0,y=0,mask=0,cancel=false
        for i in 0..<8 {
            let j=n-48+6*i
            if p[j]&8 != 0 {cancel=true}
            if p[j]&5 != 5 {continue}
            mask |= 1<<i
            x += Int(p[j+2])+Int(p[j+3])*256
            y += Int(p[j+4])+Int(p[j+5])*256
        }
        if mask != 0 {hasContact=true}
        let div=CGFloat(max(1,mask.nonzeroBitCount)*32767)
        let a=PadGesture.contact(CGFloat(x)/div,CGFloat(y)/div,rotation)
        let point=CGPoint(x:a.x*bounds.width,y:a.y*bounds.height)
        for action in gesture.frame(point,ids:mask,now:ProcessInfo.processInfo.systemUptime,cancel:cancel,
                                    pointerScale:pointerScale,scrollScale:scrollScale) {
            switch action {
            case .button(let held,let count): down=held; click(held ? .leftMouseDown : .leftMouseUp,.left,count)
            case .secondary: click(.rightMouseDown,.right,1);click(.rightMouseUp,.right,1)
            case .move(let delta):
                let old=pos
                move(CGPoint(x:old.x+delta.x,y:old.y+delta.y))
            case .scroll(let d):
                let natural=(UserDefaults.standard.object(forKey:"com.apple.swipescrolldirection") as? Bool ?? true)
                let k:CGFloat=natural ? 1 : -1
                CGEvent(scrollWheelEvent2Source:source,units:.pixel,wheelCount:2,wheel1:Int32((k*d.y).rounded()),wheel2:Int32((k*d.x).rounded()),wheel3:0)?.post(tap:.cghidEventTap)
            case .swipe(let key):
                for pressed in [true,false] {
                    let e=CGEvent(keyboardEventSource:source,virtualKey:key,keyDown:pressed)
                    e?.flags = .maskControl
                    e?.post(tap:.cghidEventTap)
                }
            }
        }
    }
}

if CommandLine.arguments.contains("--probe-permissions") ||
   CommandLine.arguments.contains("--probe-permissions-file") {
    let ax = AXIsProcessTrusted()
    let post = CGPreflightPostEventAccess()
    let payload = "{\"bundleId\":\"org.elden.EldenPad\",\"axTrusted\":\(ax),\"postEvent\":\(post)}\n"
    if let idx = CommandLine.arguments.firstIndex(of: "--probe-permissions-file"),
       idx + 1 < CommandLine.arguments.count {
        try? payload.write(toFile: CommandLine.arguments[idx + 1], atomically: true, encoding: .utf8)
    } else {
        print(payload, terminator: "")
    }
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let driver = PadDriver()
app.delegate=driver
app.run()
