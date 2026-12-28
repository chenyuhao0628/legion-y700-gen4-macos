// SPDX-License-Identifier: BSD-2-Clause-Patent
// For the Y700's own 49-byte, 8-slot direct digitizer reports only.
import AppKit
import IOKit.hid
import ApplicationServices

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

    mutating func frame(_ p: CGPoint, ids mask:Int, now:Double, cancel:Bool=false) -> [Output] {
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
        if count == 1 {
            let v=hypot(dx,dy)/max(0.004,now-lastFrame)
            let gain=0.85+min(1.85,v/470)
            out.append(.move(CGPoint(x:dx*gain,y:dy*gain)))
        } else if count == 2 && travel >= 7 {
            out.append(.scroll(CGPoint(x:(oldTravel < 7 ? ax : dx)*1.6,y:(oldTravel < 7 ? ay : dy)*1.6)))
        } else if count == 3 && !swiped && travel > 95 {
            swiped=true
            out.append(.swipe(abs(ax)>abs(ay) ? (ax<0 ? 124:123) : (ay<0 ? 126:125)))
        }
        return out
    }
}

// Check in EldenPad, the process that actually posts pointer events.
func padCanPostEvents(requestIfNeeded: Bool,
                      check: () -> Bool = CGPreflightPostEventAccess,
                      request: () -> Bool = CGRequestPostEventAccess) -> Bool {
    if check() { return true }
    return requestIfNeeded && (request() || check())
}

final class PadDriver: NSObject, NSApplicationDelegate {
    private var device: IOHIDDevice?
    private var manager: IOHIDManager?
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity:64)
    var gesture=PadGesture()
    private var timer:Timer?
    private var hasContact=false
    private var down=false
    private var rotation=0
    private var bounds=CGRect.zero
    private let source=CGEventSource(stateID:.hidSystemState)
    private var pos:CGPoint { CGEvent(source:nil)?.location ?? CGPoint(x:bounds.midX,y:bounds.midY) }

    private func allowed() -> Bool {
        guard let s=CGSessionCopyCurrentDictionary() as? [String:Any] else {return false}
        return s[kCGSessionOnConsoleKey as String] as? Bool == true &&
            s[kCGSessionLoginDoneKey as String] as? Bool == true && s["CGSSessionScreenIsLocked"] as? Bool != true
    }

    func applicationDidFinishLaunching(_ n:Notification) {
        guard allowed() else { stop(); return }
        guard padCanPostEvents(requestIfNeeded: true) else {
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
        rotate()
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
            guard self.allowed(),
                  !NSRunningApplication.runningApplications(withBundleIdentifier:"org.elden.EldenStatus").isEmpty else {
                self.stop()
                return
            }
            if !padCanPostEvents(requestIfNeeded: false) { self.permissionLost() }
        }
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
        guard let d=device else {return}
        device=nil
        timer?.invalidate()
        if down {click(.leftMouseUp,.left,1)}
        IOHIDDeviceUnscheduleFromRunLoop(d,CFRunLoopGetMain(),CFRunLoopMode.commonModes.rawValue)
        IOHIDDeviceClose(d,IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        if allowed() && NSScreen.screens.count == 1 {
            CGWarpMouseCursorPosition(CGPoint(x:bounds.maxX-1,y:bounds.maxY-1))
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }
    @objc func stop() { releaseDevice(); NSApp.terminate(nil) }
    @objc func rotate() {
        if down {click(.leftMouseUp,.left,1); down=false}
        gesture.cancelActive()
        let d=CGMainDisplayID()
        bounds=CGDisplayBounds(d)
        rotation=(Int(CGDisplayRotation(d).rounded())+360)%360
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
        guard device != nil else {return}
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
        for action in gesture.frame(point,ids:mask,now:ProcessInfo.processInfo.systemUptime,cancel:cancel) {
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

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let driver = PadDriver()
app.delegate=driver
app.run()
