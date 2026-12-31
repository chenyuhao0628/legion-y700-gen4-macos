// SPDX-License-Identifier: BSD-2-Clause-Patent
// EldenKeyboard.app v3.4 — Pure Native macOS Liquid Glass Multi-Touch 6-Row Keyboard
// for Lenovo Legion Y700 Gen 4 (TB322FC / elden) bare-metal macOS 27.3.
//
// Design rules:
//   - Every toolbar icon is a monochrome vector macOS SF Symbol tinted dynamically.
//   - Primary transport: Kernel Virtual Hardware HID (EldenVirtualKbdHID / EldenKbdCtrlHID, zero TCC, Secure Input ready).
//   - Fallback transport: Isolated CGEventSource(stateID: .privateState): zero stuck modifiers, clean SCIM Pinyin.
//   - True Multi-Touch (NSTouch .direct) + Hold-to-Chord + Fire-on-Release (slide-off cancels).
//   - Full 6-row macOS layout with native Brightness / Mission Control / Spotlight / Media / Volume row.

private let kEldenKeyboardVersion = "3.4"

import AppKit
import SwiftUI
import ApplicationServices
import AVFoundation
import Carbon
import CoreGraphics
import Foundation
import IOKit
import IOKit.hid

// MARK: - Key Specification

private enum MediaKeyType: Int32 {
    case soundUp        = 0
    case soundDown      = 1
    case brightnessUp   = 2
    case brightnessDown = 3
    case mute           = 7
    case play           = 16
    case next           = 17
    case previous       = 18
}

private enum KeyAction {
    case vk(CGKeyCode)
    case combo(CGKeyCode, CGEventFlags)
    case media(MediaKeyType)
    case modifier(ModKind)
    case capsLock
    case globe
    case tool(String), text(String), nineKey(Int)
}

private enum ModKind: CaseIterable {
    case shift, ctrl, opt, cmd

    var flag: CGEventFlags {
        switch self {
        case .shift: return .maskShift
        case .ctrl:  return .maskControl
        case .opt:   return .maskAlternate
        case .cmd:   return .maskCommand
        }
    }
}

private enum KeyStyle {
    case normal
    case function
    case accent
    case space
}

// The legend and its physical key chord travel together. Let the current
// input source handle punctuation just as it does for the number row.
private struct HoldKey {
    let legend: String
    let code: CGKeyCode
    let flags: CGEventFlags
    init(_ legend: String, _ code: Int, _ flags: CGEventFlags = []) {
        self.legend = legend
        self.code = CGKeyCode(code)
        self.flags = flags
    }
}

private struct KeyDef {
    let id: String
    let label: String
    let shiftLabel: String?
    let hold: HoldKey?
    let subLabel: String?
    let fnVk: CGKeyCode?
    let sfSymbol: String?
    let activeSfSymbol: String?
    let weight: CGFloat
    let action: KeyAction
    let style: KeyStyle
    let repeatable: Bool

    init(
        _ id: String,
        _ label: String = "",
        shift: String? = nil,
        hold: HoldKey? = nil,
        sub: String? = nil,
        fnVk: CGKeyCode? = nil,
        symbol: String? = nil,
        activeSymbol: String? = nil,
        w: CGFloat = 1.0,
        action: KeyAction,
        style: KeyStyle = .normal,
        repeat rep: Bool = false
    ) {
        self.id = id
        self.label = label
        self.shiftLabel = shift
        if let hold {
            self.hold = hold
        } else if let shift, case .vk(let code) = action, label.first?.isLetter == false {
            self.hold = HoldKey(shift, Int(code), .maskShift)
        } else {
            self.hold = nil
        }
        self.subLabel = sub
        self.fnVk = fnVk
        self.sfSymbol = symbol
        self.activeSfSymbol = activeSymbol
        self.weight = w
        self.action = action
        self.style = style
        self.repeatable = rep
    }
}

private enum StickyState {
    case off
    case oneShot
    case locked
}

private extension NumberPadLayout.Key {
    // Reuse the physical number keys without their Shift or long-press legends.
    private static let codes = [kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4,
                                kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]

    var definition: KeyDef {
        switch self {
        case .digit(let n):
            return KeyDef("n\(n)", String(n), action: .vk(CGKeyCode(Self.codes[n])))
        case .operation(let symbol):
            // Center the math glyphs on the caps, but type ASCII.
            let label = ["-": "−", "*": "∗"][symbol] ?? symbol
            return KeyDef(symbol, label, action: .text(symbol), style: .function)
        case .decimal:
            // Numeric punctuation must stay ASCII even with Chinese punctuation on.
            return KeyDef("dot", ".", action: .text("."))
        case .symbols:
            return KeyDef("符号", "符号", action: .tool(Board.symbols.rawValue), style: .function)
        case .back:
            return KeyDef("九宫格", "返回", action: .tool(Board.nine.rawValue))
        case .erase:
            return KeyDef("bs", symbol: "delete.left", action: .vk(CGKeyCode(kVK_Delete)), style: .function, repeat: true)
        case .space:
            return KeyDef("space", "空格", action: .vk(CGKeyCode(kVK_Space)), style: .function, repeat: true)
        case .enter:
            return KeyDef("ret", "发送", action: .vk(CGKeyCode(kVK_Return)), style: .accent)
        }
    }
}

// MARK: - Keyboard feedback

private final class KeyClickAudio: KeyClickOutput {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var click: AVAudioPCMBuffer?

    private func start() -> Bool {
        if engine?.isRunning == true { return true }
        let eng = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let rate = 48000.0
        let frames = AVAudioFrameCount(rate * 0.039)
        guard let format = AVAudioFormat(standardFormatWithSampleRate:rate,channels:2),
              let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:frames),
              let channels = buffer.floatChannelData else { return false }
        buffer.frameLength = frames
        for i in 0..<Int(frames) {
            let t = Double(i) / rate
            // Short impact followed by the more muted return of the key.
            let strike = sin(2 * .pi * 1430 * t) + 0.38 * sin(2 * .pi * 2370 * t)
            let u = max(0, t - 0.011)
            let tap = strike * exp(-166 * t) + 0.54 * sin(2 * .pi * 920 * u) * exp(-138 * u)
            let x = Float(0.62 * tap * min(1, t * 3600) * min(1, (0.039 - t) * 1000))
            channels[0][i] = x
            channels[1][i] = x
        }
        eng.attach(node)
        eng.connect(node,to:eng.mainMixerNode,format:format)
        eng.prepare()
        do { try eng.start() } catch {
            NSLog("[EldenKeyboard] Audio start failed (%ld)",(error as NSError).code)
            return false
        }
        engine = eng
        player = node
        click = buffer
        return true
    }

    func stop() {
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        click = nil
    }

    func playClick() {
        guard start(), let player, let click else { return }
        player.scheduleBuffer(click, at: nil, options: .interrupts, completionHandler: nil)
        if !player.isPlaying { player.play() }
    }
}

private final class KeyHaptics {
    var enabled = true
    private let queue = DispatchQueue(label:"org.elden.keyboard.feedback",qos:.userInteractive)
    // Bound the queue during a stalled driver without dropping ordinary two-finger taps.
    private let slots = DispatchSemaphore(value: 10)
    private var nextPulse: TimeInterval = 0  // feedback queue only

    private func sendPulse() -> kern_return_t {
        guard let match = IOServiceMatching("ErhaiButtons") else { return kIOReturnNotReady }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, match)
        guard service != IO_OBJECT_NULL else { return kIOReturnNotReady }
        defer { IOObjectRelease(service) }
        let request: NSDictionary = ["elden-haptic-pulse": NSNumber(value:2)]
        return IORegistryEntrySetCFProperties(service, request)
    }

    func pulse() {
        guard enabled, slots.wait(timeout: .now()) == .success else { return }
        let expires = Date().addingTimeInterval(0.40)
        queue.async { [self] in
            defer { slots.signal() }
            let wait = nextPulse - CACurrentMediaTime()
            if wait > 0 {
                // Ordinary thread sleeps coalesce by tens of ms on battery.
                let gate = DispatchSemaphore(value: 0)
                let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .global(qos: .userInteractive))
                timer.setEventHandler { gate.signal() }
                timer.schedule(deadline: .now() + wait, leeway: .nanoseconds(0))
                timer.activate()
                gate.wait()
                timer.cancel()
            }
            guard Date() < expires else { return }
            var result = sendPulse()
            // NotReady means neither motor started. Never replay a partial I/O failure.
            if result == kIOReturnNotReady {
                Thread.sleep(forTimeInterval: 0.035)
                guard Date() < expires else { return }
                result = sendPulse()
            }
            // Preset 2 lasts 12 ms. The next GO stops the previous waveform.
            nextPulse = CACurrentMediaTime() + 0.012
            if result != KERN_SUCCESS {
                NSLog("[EldenKeyboard] haptic request failed 0x%08x", result)
            }
        }
    }
}

// MARK: - Carbon Input Source Helper

private final class InputSourceHelper {
    static func current() -> (id: String, name: String, mode: TypingMode) {
        guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return ("", "系统", .system)
        }
        func property(_ key: CFString) -> String? {
            guard let raw = TISGetInputSourceProperty(src, key) else { return nil }
            return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
        }
        let id = property(kTISPropertyInputSourceID) ?? ""
        let name = property(kTISPropertyLocalizedName) ?? "系统"
        var language = ""
        if let languages = TISGetInputSourceProperty(src, kTISPropertyInputSourceLanguages) {
            let list = Unmanaged<CFArray>.fromOpaque(languages).takeUnretainedValue() as NSArray
            language = list.firstObject as? String ?? ""
        }
        return (id, name, TypingMode.resolve(id: id, language: language))
    }

    static func cycleInputSource() {
        let filter = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as Any,
                      kTISPropertyInputSourceIsSelectCapable as String: true] as CFDictionary
        guard let listRef = TISCreateInputSourceList(filter, false)?.takeRetainedValue() else { return }
        let list = listRef as NSArray
        let sources: [TISInputSource] = list.compactMap { item in
            let s = item as! TISInputSource
            guard let tRaw = TISGetInputSourceProperty(s, kTISPropertyInputSourceType) else { return nil }
            let t = Unmanaged<CFString>.fromOpaque(tRaw).takeUnretainedValue() as String
            if t == (kTISTypeKeyboardLayout as String) || t == (kTISTypeKeyboardInputMode as String) {
                return s
            }
            return nil
        }
        guard sources.count > 1,
              let cur = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let curIdRaw = TISGetInputSourceProperty(cur, kTISPropertyInputSourceID) else { return }
        let curId = Unmanaged<CFString>.fromOpaque(curIdRaw).takeUnretainedValue() as String
        var curIdx = 0
        for (i, s) in sources.enumerated() {
            if let r = TISGetInputSourceProperty(s, kTISPropertyInputSourceID) {
                let sid = Unmanaged<CFString>.fromOpaque(r).takeUnretainedValue() as String
                if sid == curId { curIdx = i; break }
            }
        }
        let next = sources[(curIdx + 1) % sources.count]
        TISSelectInputSource(next)
    }
}

// MARK: - Zero-TCC Kernel Virtual HID Bridge (EldenKbdCtrlHID 0x1af4:0x4b43)

private final class KernelHidBridge: @unchecked Sendable {
    static let shared = KernelHidBridge()

    private let lock = NSLock()
    private var mgr: IOHIDManager?
    private var dev: IOHIDDevice?

    private static let vendorId: Int = 0x1af4
    private static let ctrlProductId: Int = 0x4b43
    private static let reportId: UInt8 = 0x07
    private static let reportLen: Int = 12
    private static let version: UInt8 = 1
    private static let checksumSeed: UInt8 = 0x5A

    private static let opSetKeyState: UInt8 = 1
    private static let opConsumerTap: UInt8 = 2
    private static let opClearAll: UInt8 = 3
    private static let opKeyTap: UInt8 = 4

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        if dev != nil { return true }
        return connectLocked()
    }

    private func closeLocked() {
        if let d = dev {
            IOHIDDeviceClose(d, IOOptionBits(kIOHIDOptionsTypeNone))
            dev = nil
        }
        if let m = mgr {
            IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
            mgr = nil
        }
    }

    private func connectLocked() -> Bool {
        closeLocked()
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [String: Any] = [
            kIOHIDVendorIDKey as String: Self.vendorId,
            kIOHIDProductIDKey as String: Self.ctrlProductId,
            kIOHIDPrimaryUsagePageKey as String: 0xff00,
            kIOHIDPrimaryUsageKey as String: 0x01,
        ]
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
        let rc = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard rc == kIOReturnSuccess else {
            return false
        }
        guard let devs = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>,
              let found = devs.first else {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            return false
        }
        let orc = IOHIDDeviceOpen(found, IOOptionBits(kIOHIDOptionsTypeNone))
        if orc != kIOReturnSuccess && orc != kIOReturnExclusiveAccess {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            return false
        }
        mgr = manager
        dev = found
        return true
    }

    private func sendPacketLocked(_ packet: [UInt8]) -> Bool {
        if dev == nil && !connectLocked() { return false }
        guard let d = dev else { return false }
        var buf = packet
        var rc = IOHIDDeviceSetReport(d, kIOHIDReportTypeFeature, CFIndex(Self.reportId), &buf, buf.count)
        if rc != kIOReturnSuccess {
            rc = buf.withUnsafeMutableBufferPointer { ptr in
                IOHIDDeviceSetReport(d, kIOHIDReportTypeFeature, CFIndex(Self.reportId), ptr.baseAddress! + 1, ptr.count - 1)
            }
        }
        if rc == kIOReturnSuccess { return true }
        // One reconnect retry if driver reloaded
        if connectLocked(), let d2 = dev {
            rc = IOHIDDeviceSetReport(d2, kIOHIDReportTypeFeature, CFIndex(Self.reportId), &buf, buf.count)
            if rc != kIOReturnSuccess {
                rc = buf.withUnsafeMutableBufferPointer { ptr in
                    IOHIDDeviceSetReport(d2, kIOHIDReportTypeFeature, CFIndex(Self.reportId), ptr.baseAddress! + 1, ptr.count - 1)
                }
            }
            return rc == kIOReturnSuccess
        }
        return false
    }

    private static func finalize(_ pkt: inout [UInt8]) {
        var cs: UInt8 = checksumSeed
        for i in 0..<(reportLen - 1) { cs ^= pkt[i] }
        pkt[reportLen - 1] = cs
    }

    func sendKeyTap(mods: UInt8, usage: UInt8, hold: Bool = false) -> Bool {
        guard usage >= 0x04 && usage <= 0xDF else { return false }
        var pkt = [UInt8](repeating: 0, count: Self.reportLen)
        pkt[0] = Self.reportId
        pkt[1] = (Self.version << 4) | (hold ? Self.opSetKeyState : Self.opKeyTap)
        pkt[2] = mods
        pkt[3] = usage
        Self.finalize(&pkt)
        lock.lock()
        defer { lock.unlock() }
        return sendPacketLocked(pkt)
    }

    func sendConsumerTap(usage: UInt16) -> Bool {
        guard usage > 0 && usage <= 0x03FF else { return false }
        var pkt = [UInt8](repeating: 0, count: Self.reportLen)
        pkt[0] = Self.reportId
        pkt[1] = (Self.version << 4) | Self.opConsumerTap
        pkt[9] = UInt8(usage & 0xff)
        pkt[10] = UInt8((usage >> 8) & 0xff)
        Self.finalize(&pkt)
        lock.lock()
        defer { lock.unlock() }
        return sendPacketLocked(pkt)
    }

    func sendClearAll() -> Bool {
        var pkt = [UInt8](repeating: 0, count: Self.reportLen)
        pkt[0] = Self.reportId
        pkt[1] = (Self.version << 4) | Self.opClearAll
        Self.finalize(&pkt)
        lock.lock()
        defer { lock.unlock() }
        return sendPacketLocked(pkt)
    }

    static func hidModifiers(from flags: CGEventFlags) -> UInt8 {
        var m: UInt8 = 0
        if flags.contains(.maskControl)   { m |= 0x01 }
        if flags.contains(.maskShift)     { m |= 0x02 }
        if flags.contains(.maskAlternate) { m |= 0x04 }
        if flags.contains(.maskCommand)   { m |= 0x08 }
        return m
    }

    static func hidUsage(from vk: CGKeyCode) -> UInt8? {
        vkToHidTable[Int(vk)]
    }

    static func consumerUsage(from key: MediaKeyType) -> UInt16 {
        switch key {
        case .soundUp:        return 0x00E9
        case .soundDown:      return 0x00EA
        case .mute:           return 0x00E2
        case .brightnessUp:   return 0x006F
        case .brightnessDown: return 0x0070
        case .play:           return 0x00CD
        case .next:           return 0x00B5
        case .previous:       return 0x00B6
        }
    }

    private static let vkToHidTable: [Int: UInt8] = [
        kVK_ANSI_A: 0x04, kVK_ANSI_B: 0x05, kVK_ANSI_C: 0x06, kVK_ANSI_D: 0x07,
        kVK_ANSI_E: 0x08, kVK_ANSI_F: 0x09, kVK_ANSI_G: 0x0A, kVK_ANSI_H: 0x0B,
        kVK_ANSI_I: 0x0C, kVK_ANSI_J: 0x0D, kVK_ANSI_K: 0x0E, kVK_ANSI_L: 0x0F,
        kVK_ANSI_M: 0x10, kVK_ANSI_N: 0x11, kVK_ANSI_O: 0x12, kVK_ANSI_P: 0x13,
        kVK_ANSI_Q: 0x14, kVK_ANSI_R: 0x15, kVK_ANSI_S: 0x16, kVK_ANSI_T: 0x17,
        kVK_ANSI_U: 0x18, kVK_ANSI_V: 0x19, kVK_ANSI_W: 0x1A, kVK_ANSI_X: 0x1B,
        kVK_ANSI_Y: 0x1C, kVK_ANSI_Z: 0x1D,
        kVK_ANSI_1: 0x1E, kVK_ANSI_2: 0x1F, kVK_ANSI_3: 0x20, kVK_ANSI_4: 0x21,
        kVK_ANSI_5: 0x22, kVK_ANSI_6: 0x23, kVK_ANSI_7: 0x24, kVK_ANSI_8: 0x25,
        kVK_ANSI_9: 0x26, kVK_ANSI_0: 0x27,
        kVK_Return: 0x28, kVK_Escape: 0x29, kVK_Delete: 0x2A, kVK_Tab: 0x2B, kVK_Space: 0x2C,
        kVK_ANSI_Minus: 0x2D, kVK_ANSI_Equal: 0x2E,
        kVK_ANSI_LeftBracket: 0x2F, kVK_ANSI_RightBracket: 0x30, kVK_ANSI_Backslash: 0x31,
        kVK_ANSI_Semicolon: 0x33, kVK_ANSI_Quote: 0x34, kVK_ANSI_Grave: 0x35,
        kVK_ANSI_Comma: 0x36, kVK_ANSI_Period: 0x37, kVK_ANSI_Slash: 0x38,
        kVK_CapsLock: 0x39,
        kVK_F1: 0x3A, kVK_F2: 0x3B, kVK_F3: 0x3C, kVK_F4: 0x3D,
        kVK_F5: 0x3E, kVK_F6: 0x3F, kVK_F7: 0x40, kVK_F8: 0x41,
        kVK_F9: 0x42, kVK_F10: 0x43, kVK_F11: 0x44, kVK_F12: 0x45,
        kVK_ForwardDelete: 0x4C,
        kVK_RightArrow: 0x4F, kVK_LeftArrow: 0x50, kVK_DownArrow: 0x51, kVK_UpArrow: 0x52,
    ]
}

// MARK: - Key & Media Injector (Kernel Virtual HID first, CGEvent .privateState fallback)

private final class KeyInjector {
    private let queue = DispatchQueue(label: "org.elden.keyboard.post", qos: .userInteractive)

    @MainActor static func shortcut(_ code: CGKeyCode, flags: CGEventFlags, hold: Bool) -> ShortcutPress.Output? {
        let bridge = KernelHidBridge.shared
        let mods = KernelHidBridge.hidModifiers(from: flags)
        if let usage = KernelHidBridge.hidUsage(from: code),
           bridge.sendKeyTap(mods: mods, usage: usage, hold: hold) {
            if !hold { return .init(release: {}) } // Driver releases a tap automatically.
            return .init(refresh: { bridge.sendKeyTap(mods: mods, usage: usage, hold: true) },
                         release: { _ = bridge.sendClearAll() })
        }
        guard CGPreflightPostEventAccess(), let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return nil }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        return .init(release: { up.post(tap: .cghidEventTap) })
    }

    func releaseAllStuckModifiers() {
        queue.async {
            if KernelHidBridge.shared.sendClearAll() {
                return
            }
            let src = CGEventSource(stateID: .privateState)
            let vks: [CGKeyCode] = [
                CGKeyCode(kVK_Command), CGKeyCode(kVK_RightCommand),
                CGKeyCode(kVK_Control), CGKeyCode(kVK_RightControl),
                CGKeyCode(kVK_Option),  CGKeyCode(kVK_RightOption),
                CGKeyCode(kVK_Shift),   CGKeyCode(kVK_RightShift),
            ]
            for vk in vks {
                if let e = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: false) {
                    e.flags = []
                    e.post(tap: .cghidEventTap)
                }
            }
        }
    }

    func tapKey(_ vk: CGKeyCode, flags: CGEventFlags = []) {
        queue.async {
            if let usage = KernelHidBridge.hidUsage(from: vk) {
                let mods = KernelHidBridge.hidModifiers(from: flags)
                if KernelHidBridge.shared.sendKeyTap(mods: mods, usage: usage) {
                    return
                }
            }
            let src = CGEventSource(stateID: .privateState)
            src?.keyboardType = 40
            if let down = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: true) {
                down.flags = flags
                down.post(tap: .cghidEventTap)
            }
            usleep(10_000)
            if let up = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: false) {
                up.flags = flags
                up.post(tap: .cghidEventTap)
            }
        }
    }

    func text(_ value: String) -> Bool {
        let chunks = UnicodeTextChunker.chunks(of: value)
        guard !chunks.isEmpty, let source = CGEventSource(stateID: .privateState) else { return false }
        var events = [CGEvent]()
        for units in chunks {
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { return false }
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                events.append(event)
            }
        }
        // Submit complete Unicode events at the session level, in key order.
        queue.sync {
            for event in events { event.post(tap: .cgSessionEventTap) }
        }
        return true
    }

    func tapMediaKey(_ key: MediaKeyType) {
        queue.async {
            let cu = KernelHidBridge.consumerUsage(from: key)
            if KernelHidBridge.shared.sendConsumerTap(usage: cu) {
                return
            }
            let postAux: (Int32) -> Void = { state in
                let data1 = Int((key.rawValue << 16) | (state << 8))
                if let ev = NSEvent.otherEvent(
                    with: .systemDefined,
                    location: .zero,
                    modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    subtype: 8,
                    data1: data1,
                    data2: -1
                ), let cg = ev.cgEvent {
                    cg.post(tap: .cghidEventTap)
                }
            }
            postAux(0x0A)
            usleep(10_000)
            postAux(0x0B)
        }
    }
}

// MARK: - SF Symbol Vector Drawing Helper (Monochrome, Zero Emoji)

@MainActor
private func renderSymbol(
    _ name: String,
    in rect: CGRect,
    pointSize: CGFloat,
    weight: NSFont.Weight = .medium,
    color: NSColor
) {
    let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
    guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else {
        return
    }
    let tinted = NSImage(size: base.size, flipped: false) { dst in
        base.draw(in: dst)
        color.set()
        dst.fill(using: .sourceAtop)
        return true
    }
    let sz = base.size
    let drawRect = CGRect(
        x: round(rect.midX - sz.width / 2),
        y: round(rect.midY - sz.height / 2),
        width: sz.width,
        height: sz.height
    )
    tinted.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
}

// MARK: - Full 6-Row Native macOS ANSI Layout (100% SF Symbols, Zero Emoji)

private enum FullMacLayout {
    static let rows: [[KeyDef]] = [
        // Row 1: Authentic MacBook Function Row (SF Symbol + F1..F12 sub-label; fn toggle sends raw F1..F12)
        [
            KeyDef("esc",  "esc", w: 1.25, action: .vk(CGKeyCode(kVK_Escape)), style: .function),
            KeyDef("brdn", sub: "F1",  fnVk: CGKeyCode(kVK_F1),  symbol: "sun.min",             w: 1.0, action: .media(.brightnessDown), style: .function, repeat: true),
            KeyDef("brup", sub: "F2",  fnVk: CGKeyCode(kVK_F2),  symbol: "sun.max",             w: 1.0, action: .media(.brightnessUp),   style: .function, repeat: true),
            KeyDef("mc",   sub: "F3",  fnVk: CGKeyCode(kVK_F3),  symbol: "rectangle.3.group",   w: 1.0, action: .combo(CGKeyCode(kVK_UpArrow), .maskControl), style: .function),
            KeyDef("spot", sub: "F4",  fnVk: CGKeyCode(kVK_F4),  symbol: "magnifyingglass",     w: 1.0, action: .combo(CGKeyCode(kVK_Space), .maskCommand),   style: .function),
            KeyDef("f5",   sub: "F5",  fnVk: CGKeyCode(kVK_F5),  symbol: "mic",                 w: 1.0, action: .vk(CGKeyCode(kVK_F5)),  style: .function),
            KeyDef("f6",   sub: "F6",  fnVk: CGKeyCode(kVK_F6),  symbol: "moon",                w: 1.0, action: .vk(CGKeyCode(kVK_F6)),  style: .function),
            KeyDef("prev", sub: "F7",  fnVk: CGKeyCode(kVK_F7),  symbol: "backward.fill",       w: 1.0, action: .media(.previous),       style: .function),
            KeyDef("play", sub: "F8",  fnVk: CGKeyCode(kVK_F8),  symbol: "playpause.fill",      w: 1.0, action: .media(.play),           style: .function),
            KeyDef("next", sub: "F9",  fnVk: CGKeyCode(kVK_F9),  symbol: "forward.fill",        w: 1.0, action: .media(.next),           style: .function),
            KeyDef("mute", sub: "F10", fnVk: CGKeyCode(kVK_F10), symbol: "speaker.slash.fill",  w: 1.0, action: .media(.mute),           style: .function),
            KeyDef("vold", sub: "F11", fnVk: CGKeyCode(kVK_F11), symbol: "speaker.wave.1.fill", w: 1.0, action: .media(.soundDown),      style: .function, repeat: true),
            KeyDef("volu", sub: "F12", fnVk: CGKeyCode(kVK_F12), symbol: "speaker.wave.3.fill", w: 1.0, action: .media(.soundUp),        style: .function, repeat: true),
            KeyDef("del",  symbol: "delete.right",               w: 1.45, action: .vk(CGKeyCode(kVK_ForwardDelete)), style: .function, repeat: true),
        ],
        // Row 2: Number Row
        [
            KeyDef("grave", "`", shift: "~", action: .vk(CGKeyCode(kVK_ANSI_Grave))),
            KeyDef("n1",    "1", shift: "!", action: .vk(CGKeyCode(kVK_ANSI_1))),
            KeyDef("n2",    "2", shift: "@", action: .vk(CGKeyCode(kVK_ANSI_2))),
            KeyDef("n3",    "3", shift: "#", action: .vk(CGKeyCode(kVK_ANSI_3))),
            KeyDef("n4",    "4", shift: "$", action: .vk(CGKeyCode(kVK_ANSI_4))),
            KeyDef("n5",    "5", shift: "%", action: .vk(CGKeyCode(kVK_ANSI_5))),
            KeyDef("n6",    "6", shift: "^", action: .vk(CGKeyCode(kVK_ANSI_6))),
            KeyDef("n7",    "7", shift: "&", action: .vk(CGKeyCode(kVK_ANSI_7))),
            KeyDef("n8",    "8", shift: "*", action: .vk(CGKeyCode(kVK_ANSI_8))),
            KeyDef("n9",    "9", shift: "(", action: .vk(CGKeyCode(kVK_ANSI_9))),
            KeyDef("n0",    "0", shift: ")", action: .vk(CGKeyCode(kVK_ANSI_0))),
            KeyDef("minus", "-", shift: "_", action: .vk(CGKeyCode(kVK_ANSI_Minus))),
            KeyDef("equal", "=", shift: "+", action: .vk(CGKeyCode(kVK_ANSI_Equal))),
            KeyDef("bs",    symbol: "delete.left", w: 1.7, action: .vk(CGKeyCode(kVK_Delete)), style: .function, repeat: true),
        ],
        // Row 3: Tab + QWERTY + Brackets
        [
            KeyDef("tab", symbol: "arrow.right.to.line", w: 1.5, action: .vk(CGKeyCode(kVK_Tab)), style: .function),
            KeyDef("q", "q", shift: "Q", hold: HoldKey("1", kVK_ANSI_1), action: .vk(CGKeyCode(kVK_ANSI_Q))),
            KeyDef("w", "w", shift: "W", hold: HoldKey("2", kVK_ANSI_2), action: .vk(CGKeyCode(kVK_ANSI_W))),
            KeyDef("e", "e", shift: "E", hold: HoldKey("3", kVK_ANSI_3), action: .vk(CGKeyCode(kVK_ANSI_E))),
            KeyDef("r", "r", shift: "R", hold: HoldKey("4", kVK_ANSI_4), action: .vk(CGKeyCode(kVK_ANSI_R))),
            KeyDef("t", "t", shift: "T", hold: HoldKey("5", kVK_ANSI_5), action: .vk(CGKeyCode(kVK_ANSI_T))),
            KeyDef("y", "y", shift: "Y", hold: HoldKey("6", kVK_ANSI_6), action: .vk(CGKeyCode(kVK_ANSI_Y))),
            KeyDef("u", "u", shift: "U", hold: HoldKey("7", kVK_ANSI_7), action: .vk(CGKeyCode(kVK_ANSI_U))),
            KeyDef("i", "i", shift: "I", hold: HoldKey("8", kVK_ANSI_8), action: .vk(CGKeyCode(kVK_ANSI_I))),
            KeyDef("o", "o", shift: "O", hold: HoldKey("9", kVK_ANSI_9), action: .vk(CGKeyCode(kVK_ANSI_O))),
            KeyDef("p", "p", shift: "P", hold: HoldKey("0", kVK_ANSI_0), action: .vk(CGKeyCode(kVK_ANSI_P))),
            KeyDef("lb", "[", shift: "{", action: .vk(CGKeyCode(kVK_ANSI_LeftBracket))),
            KeyDef("rb", "]", shift: "}", action: .vk(CGKeyCode(kVK_ANSI_RightBracket))),
            KeyDef("bsl", "\\", shift: "|", w: 1.2, action: .vk(CGKeyCode(kVK_ANSI_Backslash))),
        ],
        // Row 4: Caps + ASDF + Punctuation + Return
        [
            KeyDef("caps", symbol: "capslock", activeSymbol: "capslock.fill", w: 1.75, action: .capsLock, style: .function),
            KeyDef("a", "a", shift: "A", hold: HoldKey("~", kVK_ANSI_Grave, .maskShift), action: .vk(CGKeyCode(kVK_ANSI_A))),
            KeyDef("s", "s", shift: "S", hold: HoldKey("!", kVK_ANSI_1, .maskShift), action: .vk(CGKeyCode(kVK_ANSI_S))),
            KeyDef("d", "d", shift: "D", hold: HoldKey("@", kVK_ANSI_2, .maskShift), action: .vk(CGKeyCode(kVK_ANSI_D))),
            KeyDef("f", "f", shift: "F", hold: HoldKey("#", kVK_ANSI_3, .maskShift), action: .vk(CGKeyCode(kVK_ANSI_F))),
            KeyDef("g", "g", shift: "G", hold: HoldKey("%", kVK_ANSI_5, .maskShift), action: .vk(CGKeyCode(kVK_ANSI_G))),
            KeyDef("h", "h", shift: "H", hold: HoldKey("“", kVK_ANSI_LeftBracket, .maskAlternate), action: .vk(CGKeyCode(kVK_ANSI_H))),
            KeyDef("j", "j", shift: "J", hold: HoldKey("”", kVK_ANSI_LeftBracket, [.maskAlternate, .maskShift]), action: .vk(CGKeyCode(kVK_ANSI_J))),
            KeyDef("k", "k", shift: "K", hold: HoldKey("*", kVK_ANSI_8, .maskShift), action: .vk(CGKeyCode(kVK_ANSI_K))),
            KeyDef("l", "l", shift: "L", hold: HoldKey("?", kVK_ANSI_Slash, .maskShift), action: .vk(CGKeyCode(kVK_ANSI_L))),
            KeyDef("semi", ";", shift: ":", action: .vk(CGKeyCode(kVK_ANSI_Semicolon))),
            KeyDef("quot", "'", shift: "\"", action: .vk(CGKeyCode(kVK_ANSI_Quote))),
            KeyDef("ret", symbol: "return", w: 1.95, action: .vk(CGKeyCode(kVK_Return)), style: .accent),
        ],
        // Row 5: Shift + ZXCV + Shift
        [
            KeyDef("lshift", symbol: "shift", activeSymbol: "shift.fill", w: 2.25, action: .modifier(.shift), style: .function),
            KeyDef("z", "z", shift: "Z", hold: HoldKey("(", kVK_ANSI_9, .maskShift), action: .vk(CGKeyCode(kVK_ANSI_Z))),
            KeyDef("x", "x", shift: "X", hold: HoldKey(")", kVK_ANSI_0, .maskShift), action: .vk(CGKeyCode(kVK_ANSI_X))),
            KeyDef("c", "c", shift: "C", hold: HoldKey("-", kVK_ANSI_Minus), action: .vk(CGKeyCode(kVK_ANSI_C))),
            KeyDef("v", "v", shift: "V", hold: HoldKey("_", kVK_ANSI_Minus, .maskShift), action: .vk(CGKeyCode(kVK_ANSI_V))),
            KeyDef("b", "b", shift: "B", hold: HoldKey(":", kVK_ANSI_Semicolon, .maskShift), action: .vk(CGKeyCode(kVK_ANSI_B))),
            KeyDef("n", "n", shift: "N", hold: HoldKey(";", kVK_ANSI_Semicolon), action: .vk(CGKeyCode(kVK_ANSI_N))),
            KeyDef("m", "m", shift: "M", hold: HoldKey("\\", kVK_ANSI_Backslash), action: .vk(CGKeyCode(kVK_ANSI_M))),
            KeyDef("comma", ",", shift: "<", action: .vk(CGKeyCode(kVK_ANSI_Comma))),
            KeyDef("dot",   ".", shift: ">", action: .vk(CGKeyCode(kVK_ANSI_Period))),
            KeyDef("slash", "/", shift: "?", action: .vk(CGKeyCode(kVK_ANSI_Slash))),
            KeyDef("rshift", symbol: "shift", activeSymbol: "shift.fill", w: 2.45, action: .modifier(.shift), style: .function),
        ],
        // Row 6: Globe + Modifiers + Space + Arrow Cluster
        [
            KeyDef("globe", symbol: "globe",   w: 1.25, action: .globe, style: .function),
            KeyDef("lctrl", symbol: "control", w: 1.05, action: .modifier(.ctrl), style: .function),
            KeyDef("lopt",  symbol: "option",  w: 1.05, action: .modifier(.opt),  style: .function),
            KeyDef("lcmd",  symbol: "command", w: 1.25, action: .modifier(.cmd),  style: .function),
            KeyDef("space", "",                w: 4.55, action: .vk(CGKeyCode(kVK_Space)), style: .space, repeat: true),
            KeyDef("rcmd",  symbol: "command", w: 1.15, action: .modifier(.cmd),  style: .function),
            KeyDef("ropt",  symbol: "option",  w: 1.00, action: .modifier(.opt),  style: .function),
            KeyDef("left",  symbol: "arrow.left",  w: 0.85, action: .vk(CGKeyCode(kVK_LeftArrow)),  style: .function, repeat: true),
            KeyDef("up",    symbol: "arrow.up",    w: 0.85, action: .vk(CGKeyCode(kVK_UpArrow)),    style: .function, repeat: true),
            KeyDef("down",  symbol: "arrow.down",  w: 0.85, action: .vk(CGKeyCode(kVK_DownArrow)),  style: .function, repeat: true),
            KeyDef("right", symbol: "arrow.right", w: 0.85, action: .vk(CGKeyCode(kVK_RightArrow)), style: .function, repeat: true),
        ],
    ]
}

// MARK: - Non-Activating Floating Panel & Vector Callout Overlay

private final class FloatingKeyboardPanel: NSPanel {
    var onSendEvent: (@MainActor (NSEvent) -> Bool)?
    private var forwardingSynthetic = false

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func sendSyntheticEvent(_ event: NSEvent) {
        forwardingSynthetic = true
        defer { forwardingSynthetic = false }
        super.sendEvent(event)
    }

    override func sendEvent(_ event: NSEvent) {
        if !forwardingSynthetic, onSendEvent?(event) == true {
            return
        }
        super.sendEvent(event)
    }
}

@MainActor
private final class CalloutBubbleView: NSView {
    var text: String = ""
    var symbolName: String? = nil

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 13, yRadius: 13)
        let bg = isDark
            ? NSColor(white: 0.22, alpha: 0.96)
            : NSColor(white: 0.99, alpha: 0.97)
        bg.setFill()
        path.fill()

        let stroke = isDark
            ? NSColor.white.withAlphaComponent(0.24)
            : NSColor.black.withAlphaComponent(0.14)
        stroke.setStroke()
        path.lineWidth = 1.0
        path.stroke()

        let fg = isDark ? NSColor.white : NSColor(white: 0.08, alpha: 1.0)
        if let sym = symbolName {
            renderSymbol(sym, in: bounds, pointSize: 22, weight: .medium, color: fg)
        } else {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 24, weight: .medium),
                .foregroundColor: fg,
            ]
            let sz = (text as NSString).size(withAttributes: attrs)
            (text as NSString).draw(
                at: NSPoint(x: bounds.midX - sz.width / 2, y: bounds.midY - sz.height / 2),
                withAttributes: attrs
            )
        }
    }
}

@MainActor
private final class KeyCalloutPopup {
    private let panel: FloatingKeyboardPanel
    private let bubble = CalloutBubbleView(frame: NSRect(x: 0, y: 0, width: 54, height: 54))

    init() {
        let p = FloatingKeyboardPanel(
            contentRect: NSRect(x: 0, y: 0, width: 54, height: 54),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.canBecomeVisibleWithoutLogin = true
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow)) + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.contentView = bubble
        self.panel = p
    }

    func show(text: String, symbol: String?, aboveScreenRect keyScreenRect: NSRect) {
        bubble.text = text
        bubble.symbolName = symbol
        let w: CGFloat = symbol != nil ? 54 : max(52, min(96, CGFloat(text.count) * 16 + 26))
        let h: CGFloat = 54
        panel.setFrame(NSRect(x: keyScreenRect.midX - w / 2, y: keyScreenRect.maxY + 6, width: w, height: h), display: true)
        bubble.frame = NSRect(x: 0, y: 0, width: w, height: h)
        bubble.needsDisplay = true
        panel.orderFrontRegardless()
    }

    func hideNow() {
        panel.orderOut(nil)
    }
}

// MARK: - Direct Multi-Touch Gesture Recognizer

@MainActor
private final class DirectMultiTouchGR: NSGestureRecognizer {
    var onTouchesBegan: ((Set<NSTouch>, NSView) -> Void)?
    var onTouchesMoved: ((Set<NSTouch>, NSView) -> Void)?
    var onTouchesEnded: ((Set<NSTouch>, NSView, Bool) -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        allowedTouchTypes = [.direct]
        delaysPrimaryMouseButtonEvents = false
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    override func canPrevent(_ preventedGestureRecognizer: NSGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: NSGestureRecognizer) -> Bool { false }

    override func touchesBegan(with event: NSEvent) {
        guard let v = view else { return }
        let ts = event.touches(matching: .began, in: v)
        if !ts.isEmpty {
            onTouchesBegan?(ts, v)
            if state == .possible { state = .began }
        }
    }

    override func touchesMoved(with event: NSEvent) {
        guard let v = view else { return }
        let ts = event.touches(matching: .moved, in: v)
        if !ts.isEmpty {
            onTouchesMoved?(ts, v)
            if state == .began || state == .changed { state = .changed }
        }
    }

    override func touchesEnded(with event: NSEvent) {
        guard let v = view else { return }
        let ts = event.touches(matching: .ended, in: v)
        if !ts.isEmpty { onTouchesEnded?(ts, v, false) }
        if event.touches(matching: .touching, in: v).isEmpty { state = .ended }
    }

    override func touchesCancelled(with event: NSEvent) {
        guard let v = view else { return }
        let ts = event.touches(matching: .cancelled, in: v)
        if !ts.isEmpty { onTouchesEnded?(ts, v, true) }
        if event.touches(matching: .touching, in: v).isEmpty { state = .cancelled }
    }
}

// MARK: - Multi-Touch Interactive Keyboard Canvas

@MainActor
private final class ActiveTouchSlot {
    let token: Int
    var key: KeyDef?
    var rect: CGRect = .zero
    var origin = ""
    var path = [CGPoint]()
    var startSize: CGSize = .zero
    var gliding = false, scrubbing = false
    var steps = 0
    var chordUsed: Bool = false
    var didAutoRepeat: Bool = false
    var holdTimer: Timer?
    var holdReady = false
    var repeatTickTimer: Timer?

    init(token: Int, key: KeyDef?, rect: CGRect) {
        self.token = token
        self.key = key
        self.rect = rect
    }

    func cancelHold() {
        holdTimer?.invalidate()
        holdTimer = nil
        holdReady = false
    }

    func stopRepeat() {
        cancelHold()
        repeatTickTimer?.invalidate(); repeatTickTimer = nil
    }
}

@MainActor
private final class FullKeyboardCanvasView: NSView {
    var model: KeyboardState! {
        didSet {
            model.action = { [weak self] in self?.performTool($0) }
            model.pick = { [weak self] in self?.choose($0) }
            model.filterSpelling = { [weak self] in self?.refreshChoices(spelling: $0) }
        }
    }
    var lexicon:Lexicon?
    var external:((String)->Void)?
    private var group = 0, selecting = false
    private let trail = CAShapeLayer()
    private let injector: KeyInjector?
    let sound = KeyClickPlayer(output: KeyClickAudio())
    private let haptics = KeyHaptics()

    func previewHaptics() { haptics.pulse() }
    var hapticEnabled: Bool {
        get { haptics.enabled }
        set { haptics.enabled = newValue }
    }
    private let callout = KeyCalloutPopup()

    private var stickyMods: [ModKind: StickyState] = [
        .shift: .off, .ctrl: .off, .opt: .off, .cmd: .off
    ]
    private var lastModTapTime: [ModKind: TimeInterval] = [:]
    private var capsTracker = CapsLockTracker()
    private var flagsMonitor: Any?
    private var localFlagsMonitor: Any?
    var fnMode: Bool = false {
        didSet { needsDisplay = true }
    }

    private var activeSlots: [Int: ActiveTouchSlot] = [:]
    private var releaseFlashKeyIds: Set<String> = []
    private var keyRects: [(KeyDef, CGRect)] = []
    private var layoutRows = [[KeyDef]]()
    private var sourceID: String?
    // AppKit can vend different wrappers for the same contact. Identity is
    // defined by isEqual:, not by the object's address.
    private var contacts: [Int: NSObjectProtocol] = [:]
    private var nextContact = 0
    private func contactID(_ touch: NSTouch) -> Int? {
        contacts.first { $0.value.isEqual(touch.identity) }?.key
    }
    private var lastDirectTouchTime: TimeInterval = 0

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(frame frameRect: NSRect, preview: Bool = false) {
        // No event transport in preview, including shortcuts, media and modifier cleanup.
        injector = preview ? nil : KeyInjector()
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        allowedTouchTypes = [.direct]
        if preview {
            sound.enabled = false
            haptics.enabled = false
            return
        }
        _ = capsTracker.syncSystemCapsLock(
            CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift)
        )
        flagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let sysCaps = event.modifierFlags.contains(.capsLock)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.capsTracker.syncSystemCapsLock(sysCaps) {
                    self.needsDisplay = true
                }
            }
        }
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let sysCaps = event.modifierFlags.contains(.capsLock)
            if let self, self.capsTracker.syncSystemCapsLock(sysCaps) {
                self.needsDisplay = true
            }
            return event
        }

        trail.frame = bounds
        trail.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        trail.zPosition = 1
        trail.lineWidth = 5
        trail.lineCap = .round
        trail.lineJoin = .round
        trail.strokeColor = NSColor.controlAccentColor.withAlphaComponent(0.68).cgColor
        trail.fillColor = nil
        layer?.addSublayer(trail)
        let gr = DirectMultiTouchGR()
        gr.onTouchesBegan = { [weak self] ts, v in
            guard let self else { return }
            self.lastDirectTouchTime = CACurrentMediaTime()
            if self.activeSlots[-1] != nil { self.pointerUp(token: -1,point: .zero,cancelled: true) }
            for t in ts {
                self.nextContact &+= 1
                let tok = self.nextContact
                self.contacts[tok] = t.identity
                self.pointerDown(token: tok, point: t.location(in: v))
            }
        }
        gr.onTouchesMoved = { [weak self] ts, v in
            guard let self else { return }
            self.lastDirectTouchTime = CACurrentMediaTime()
            for t in ts {
                guard let tok = self.contactID(t) else { continue }
                self.pointerMoved(token: tok, point: t.location(in: v))
            }
        }
        gr.onTouchesEnded = { [weak self] ts, v, cancelled in
            guard let self else { return }
            self.lastDirectTouchTime = CACurrentMediaTime()
            for t in ts {
                guard let tok = self.contactID(t) else { continue }
                self.contacts.removeValue(forKey: tok)
                self.pointerUp(token: tok, point: t.location(in: v), cancelled: cancelled)
            }
        }
        addGestureRecognizer(gr)

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(inputSourceChanged),
            name: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil
        )
        injector?.releaseAllStuckModifiers()
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    deinit {
        if let m = flagsMonitor { NSEvent.removeMonitor(m) }
        if let lm = localFlagsMonitor { NSEvent.removeMonitor(lm) }
    }

    @objc func inputSourceChanged() {
        guard let model else { return }
        let source = InputSourceHelper.current()
        guard sourceID != source.id else { return }
        sourceID = source.id
        model.sourceName = source.name
        model.sourceMode = source.mode
        // Nine-key Pinyin is independent of the system input source.
        if model.board == .nine && model.panel.isEmpty && !model.raw.isEmpty { return }
        switchPage()
    }

    private func cycleSource() {
        guard model.previewText == nil else { return }
        InputSourceHelper.cycleInputSource()
        inputSourceChanged()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.inputSourceChanged()
        }
    }

    override func layout() {
        super.layout()
        recomputeRects()
    }

    private func recomputeRects() {
        keyRects.removeAll(keepingCapacity: true)
        guard model != nil else { return }
        if model.showsNumberPad {
            keyRects = NumberPadLayout(in: bounds).cells.map { ($0.key.definition, $0.rect) }
            return
        }
        if layoutRows.isEmpty { layoutRows = rows() }
        let rows = layoutRows
        let padX: CGFloat = 10
        let padY: CGFloat = 8
        let gapX: CGFloat = 5
        let gapY: CGFloat = 5
        let availW = max(100, bounds.width - padX * 2)
        let availH = max(80, bounds.height - padY * 2)

        let rowWeights: [CGFloat] = rows.count == 6 ? [0.76, 1.0, 1.0, 1.0, 1.0, 1.05] : Array(repeating:1,count:rows.count)
        let totalRowW = rowWeights.reduce(0, +)
        let usableH = availH - gapY * CGFloat(rows.count - 1)

        var y = padY
        for (rIdx, row) in rows.enumerated() {
            let rh = floor(usableH * (rowWeights[rIdx] / totalRowW))
            let totalKeyW = row.reduce(0) { $0 + $1.weight }
            let usableW = availW - gapX * CGFloat(row.count - 1)
            var x = padX
            for (kIdx, key) in row.enumerated() {
                let kw = (kIdx == row.count - 1)
                    ? max(12, padX + availW - x)
                    : floor(usableW * (key.weight / totalKeyW))
                keyRects.append((key, CGRect(x: x, y: y, width: kw, height: rh)))
                x += kw + gapX
            }
            y += rh + gapY
        }
    }

    private func heldModifiers() -> Set<ModKind> {
        var out: Set<ModKind> = []
        for slot in activeSlots.values {
            if let k = slot.key, case .modifier(let m) = k.action { out.insert(m) }
        }
        return out
    }

    private func effectiveFlags() -> CGEventFlags {
        let held = heldModifiers()
        var f: CGEventFlags = []
        for m in ModKind.allCases {
            if held.contains(m) || (stickyMods[m] ?? .off) != .off { f.insert(m.flag) }
        }
        return f
    }

    private func isShiftEffective() -> Bool {
        heldModifiers().contains(.shift) || (stickyMods[.shift] ?? .off) != .off
    }

    private func markHeldModifiersAsChordUsed() {
        for slot in activeSlots.values {
            if let k = slot.key, case .modifier = k.action { slot.chordUsed = true }
        }
    }

    private func clearOneShotStickyModifiers() {
        var changed = false
        for m in ModKind.allCases {
            if stickyMods[m] == .oneShot {
                stickyMods[m] = .off
                changed = true
            }
        }
        if changed { needsDisplay = true }
    }

    private func hitKeyAndRect(at pt: CGPoint) -> (KeyDef, CGRect)? {
        // Resolve a visible key first, even when the operator gaps are narrow.
        if model.showsNumberPad, let exact = keyRects.first(where: { $0.1.contains(pt) }) { return exact }
        for (k, rect) in keyRects {
            if rect.insetBy(dx: -2, dy: -2).contains(pt) { return (k, rect) }
        }
        return nil
    }

    private func displayText(for key: KeyDef) -> String {
        if let sl = key.shiftLabel {
            let isLetter = key.label.count == 1 && key.label.first!.isLetter
            let useShift = isLetter ? (isShiftEffective() || capsTracker.effectiveOn) : isShiftEffective()
            return useShift ? sl : key.label
        }
        return key.label
    }

    private func showCallout(for key: KeyDef, rect: CGRect, alternate: Bool = false) {
        guard key.style != .space, let w = window else { return }
        let winRect = convert(rect, to: nil)
        let screenRect = w.convertToScreen(winRect)
        let text = alternate ? holdLegend(key) : nil
        callout.show(text: text ?? displayText(for: key), symbol: key.sfSymbol, aboveScreenRect: screenRect)
    }

    private func invalidateKey(_ key: KeyDef?, _ rect: CGRect) {
        if let key, case .modifier = key.action {
            needsDisplay = true
        } else {
            setNeedsDisplay(rect.insetBy(dx: -1, dy: -1))
        }
    }

    private func flashKeyBriefly(_ key: KeyDef, _ rect: CGRect) {
        guard releaseFlashKeyIds.insert(key.id).inserted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.065) { [weak self] in
            self?.releaseFlashKeyIds.remove(key.id)
            self?.invalidateKey(key, rect)
        }
    }

    private func emitKeyAction(_ key: KeyDef) {
        let flags = effectiveFlags()
        markHeldModifiersAsChordUsed()

        if fnMode, let fvk = key.fnVk {
            injector?.tapKey(fvk, flags: flags)
            clearOneShotStickyModifiers()
            return
        }

        switch key.action {
        case .nineKey(let digit):
            let pid = model.previewText == nil ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil
            model.appendDigit(digit, owner: pid, lexicon: lexicon)
        case .tool(let id):performTool(id)
        case .text(let text):_ = commit(text)
        case .vk(let vk):
            if intercept(key,flags:flags) { clearOneShotStickyModifiers(); return }
            if model.previewText != nil {
                switch key.id {
                case "bs": _ = model.previewText?.popLast()
                case "space": model.previewText?.append(" ")
                case "ret": model.previewText?.append("\n")
                case "tab": model.previewText?.append("\t")
                default:
                    if key.label.count == 1 && !key.repeatable {
                        model.previewText?.append(contentsOf: displayText(for: key))
                    }
                }
                return
            }
            var finalFlags = flags
            let hasShortcutMod = finalFlags.contains(.maskCommand) || finalFlags.contains(.maskControl)
            if capsTracker.shouldInsertShiftForLetter(
                explicitShift: finalFlags.contains(.maskShift),
                hasShortcutModifier: hasShortcutMod
            ) {
                if key.label.count == 1 && key.label.first!.isLetter {
                    finalFlags.insert(.maskShift)
                }
            }
            injector?.tapKey(vk, flags: finalFlags)
            clearOneShotStickyModifiers()

        case .combo(let vk, let presetFlags):
            injector?.tapKey(vk, flags: presetFlags.union(flags))
            clearOneShotStickyModifiers()

        case .media(let m):
            injector?.tapMediaKey(m)

        case .capsLock:
            if capsTracker.pressDown(isRepeat: false) {
                needsDisplay = true
            }
            capsTracker.release()

        case .globe:
            cycleSource()

        case .modifier:
            break
        }
    }

    private func holdLegend(_ key: KeyDef) -> String? {
        guard model.prefs.alternate else { return nil }
        if key.id == "m", model.mode == .pinyin, model.prefs.punctuation { return "、" }
        return key.hold?.legend
    }

    // Preview at the threshold. Commit on release so sliding away always cancels.
    private func armHold(_ slot: ActiveTouchSlot, key: KeyDef) {
        guard model.prefs.alternate,key.hold != nil, effectiveFlags().isEmpty else { return }
        let timer = Timer(timeInterval: model.prefs.delay, repeats: false) { [weak self, weak slot] timer in
            MainActor.assumeIsolated {
                guard let self, let slot, self.activeSlots[slot.token] === slot,
                      slot.holdTimer === timer, slot.key?.id == key.id,
                      self.effectiveFlags().isEmpty else { return }
                slot.holdReady = true
                self.showCallout(for: key, rect: slot.rect, alternate: true)
                self.invalidateKey(key, slot.rect)
            }
        }
        slot.holdTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func startPress(token: Int) {
        guard let slot = activeSlots[token] else { return }
        slot.stopRepeat()
        guard let key = slot.key else { return }
        if case .modifier = key.action {
            for other in activeSlots.values {
                if other.holdReady { callout.hideNow() }
                other.cancelHold()
            }
        }
        if !key.repeatable || (key.id == "space" && !model.raw.isEmpty) {
            armHold(slot, key: key)
            return
        }
        // A default-mode timer stalls for the entire touch tracking loop.
        // One common-mode timer covers both the delay and the repeat cadence.
        let deleting = key.id == "bs" || key.id == "del"
        let timer = Timer(fire: Date(timeIntervalSinceNow: deleting ? 0.32 : 0.42),
                          interval: deleting ? 0.072 : 0.065, repeats: true) { [weak self, weak slot] timer in
            MainActor.assumeIsolated {
                guard let self, let slot, self.activeSlots[token] === slot,
                      slot.repeatTickTimer === timer, slot.key?.id == key.id else {
                    timer.invalidate()
                    return
                }
                self.emitKeyAction(key)
                self.haptics.pulse()
                slot.didAutoRepeat = true
                self.sound.playClick()
            }
        }
        slot.repeatTickTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func pointerDown(token: Int, point: CGPoint) {
        model.shortcutPress.stop()
        if model.strip != .normal { model.strip = .normal }
        if let prev = activeSlots.removeValue(forKey: token) {
            prev.stopRepeat()
            invalidateKey(prev.key,prev.rect)
        }
        guard let (key, rect) = hitKeyAndRect(at: point) else { return }
        let slot = ActiveTouchSlot(token: token, key: key, rect: rect)
        slot.origin = key.id
        slot.startSize = rect.size
        slot.path = [point]
        activeSlots[token] = slot
        invalidateKey(key,rect)
        startPress(token: token)
    }

    private func pointerMoved(token: Int, point: CGPoint) {
        guard let slot = activeSlots[token] else { return }
        if track(slot,point) || slot.gliding || slot.scrubbing { return }
        if let cur = slot.key {
            if case .modifier = cur.action { return }
            let margin: CGFloat = model.showsNumberPad ? 0 : 2
            if slot.rect.insetBy(dx: -margin, dy: -margin).contains(point) { return }
        }
        let hit = hitKeyAndRect(at: point)
        guard hit?.0.id != slot.key?.id else { return }
        if slot.holdReady { callout.hideNow() }
        invalidateKey(slot.key,slot.rect)
        slot.stopRepeat()
        slot.key = hit?.0
        if let (newKey,newRect) = hit {
            slot.rect = newRect
            slot.didAutoRepeat = false
            invalidateKey(newKey,newRect)
            startPress(token: token)
        }
    }

    private func pointerUp(token: Int, point: CGPoint, cancelled: Bool) {
        guard let slot = activeSlots.removeValue(forKey: token) else { return }
        let held = slot.holdReady && effectiveFlags().isEmpty
        if slot.holdReady { callout.hideNow() }
        slot.stopRepeat()
        invalidateKey(slot.key, slot.rect)

        if slot.gliding {
            clearTrail()
            if !cancelled && effectiveFlags().isEmpty { finishGlide(slot,point:point) }
            return
        }
        if slot.scrubbing { clearOneShotStickyModifiers(); return }
        guard !cancelled, let key = slot.key,
              !held || slot.rect.insetBy(dx: -2, dy: -2).contains(point) else {
            return
        }
        // Sliding off a digit onto the tall Return key must not send a message.
        if model.showsNumberPad && key.id == "ret" {
            guard slot.origin == "ret", slot.rect.contains(point) else { return }
        }

        switch key.action {
        case .modifier(let m):
            if slot.chordUsed {
                if stickyMods[m] == .oneShot { stickyMods[m] = .off }
            } else {
                let now = CACurrentMediaTime()
                let last = lastModTapTime[m] ?? 0
                let cur = stickyMods[m] ?? .off
                switch cur {
                case .off:     stickyMods[m] = .oneShot
                case .oneShot: stickyMods[m] = ((now - last) < 0.40) ? .locked : .off
                case .locked:  stickyMods[m] = .off
                }
                lastModTapTime[m] = now
                haptics.pulse()
                sound.playClick()
            }
            needsDisplay = true

        default:
            if !slot.didAutoRepeat {
                if held, let alternate = key.hold {
                    if model.mode != .pinyin || !CGPreflightPostEventAccess() { injector?.tapKey(alternate.code, flags: alternate.flags) }
                    else if !model.raw.isEmpty, let n = Int(alternate.legend), (1...model.pageSize).contains(n),
                            model.choices.indices.contains(model.page*model.pageSize+n-1) {
                        choose(model.page*model.pageSize+n-1)
                    } else if resolveComposition() {
                        _ = commit(holdLegend(key) ?? alternate.legend)
                    }
                } else {
                    emitKeyAction(key)
                }
                flashKeyBriefly(key,slot.rect)
                haptics.pulse()
                sound.playClick()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        if activeSlots.keys.contains(where: { $0 != -1 }) || (CACurrentMediaTime() - lastDirectTouchTime) < 0.15 { return }
        pointerDown(token: -1, point: convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        if activeSlots.keys.contains(where: { $0 != -1 }) || (CACurrentMediaTime() - lastDirectTouchTime) < 0.15 { return }
        pointerMoved(token: -1, point: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        if activeSlots.keys.contains(where: { $0 != -1 }) || (CACurrentMediaTime() - lastDirectTouchTime) < 0.15 { return }
        pointerUp(token: -1, point: convert(event.locationInWindow, from: nil), cancelled: false)
    }

    // MARK: - Native macOS Monochrome Liquid Glass Drawing

    override func draw(_ dirtyRect: NSRect) {
        if keyRects.isEmpty { recomputeRects() }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let shiftActive = isShiftEffective()
        let heldMods = heldModifiers()
        let heldIds = Set(activeSlots.values.compactMap { $0.holdReady ? $0.key?.id : nil })
        var pressedIds: Set<String> = releaseFlashKeyIds
        for slot in activeSlots.values {
            if let id = slot.key?.id { pressedIds.insert(id) }
        }

        for (key, rect) in keyRects where rect.intersects(dirtyRect) {
            let pressed = pressedIds.contains(key.id)
            var modHeld = false
            var sticky: StickyState = .off
            if case .modifier(let m) = key.action {
                modHeld = heldMods.contains(m)
                sticky = stickyMods[m] ?? .off
            }
            if case .capsLock = key.action { sticky = capsTracker.effectiveOn ? .locked : .off }

            if case .tool = key.action,key.style == .accent { sticky = .locked }
            let drawRect = pressed ? rect.insetBy(dx: 1.0, dy: 1.0) : rect
            let radius: CGFloat = min(8.0, drawRect.height * 0.22)
            let path = NSBezierPath(roundedRect: drawRect, xRadius: radius, yRadius: radius)

            // Restrained native macOS keycap fills
            let bg: NSColor
            if pressed || modHeld {
                bg = NSColor.controlAccentColor.withAlphaComponent(0.92)
            } else if sticky == .locked {
                bg = NSColor.controlAccentColor.withAlphaComponent(0.84)
            } else if sticky == .oneShot {
                bg = NSColor.controlAccentColor.withAlphaComponent(0.42)
            } else {
                switch key.style {
                case .accent:
                    bg = isDark
                        ? NSColor(white: 0.34, alpha: 0.80)
                        : NSColor(white: 0.90, alpha: 0.88)
                case .function:
                    bg = isDark
                        ? NSColor(white: 0.19, alpha: 0.68)
                        : NSColor(white: 0.85, alpha: 0.72)
                case .normal, .space:
                    bg = isDark
                        ? NSColor(white: 0.28, alpha: 0.74)
                        : NSColor(white: 0.99, alpha: 0.86)
                }
            }
            bg.setFill()
            path.fill()

            let border = (pressed || modHeld)
                ? NSColor.white.withAlphaComponent(0.55)
                : (isDark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.12))
            border.setStroke()
            path.lineWidth = (pressed || modHeld) ? 1.0 : 0.65
            path.stroke()

            let active = pressed || modHeld || sticky != .off
            let fg: NSColor = active
                ? .white
                : (isDark ? NSColor(white: 0.95, alpha: 1.0) : NSColor(white: 0.10, alpha: 1.0))

            if case .globe = key.action {
                // Monochrome SF Symbol globe + compact EN/中 indicator
                let iconRect = CGRect(x: drawRect.minX + 6, y: drawRect.minY, width: drawRect.width * 0.45, height: drawRect.height)
                renderSymbol("globe", in: iconRect, pointSize: min(14.5, drawRect.height * 0.36), weight: .regular, color: fg)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: min(11.5, drawRect.height * 0.28), weight: .medium),
                    .foregroundColor: fg.withAlphaComponent(0.85),
                ]
                let globeBadge = model.badge
                let bsz = (globeBadge as NSString).size(withAttributes: attrs)
                (globeBadge as NSString).draw(
                    at: NSPoint(x: drawRect.midX + 2, y: drawRect.midY - bsz.height / 2),
                    withAttributes: attrs
                )
            } else if let sym = (sticky == .locked ? (key.activeSfSymbol ?? key.sfSymbol) : key.sfSymbol) {
                if let sub = key.subLabel, fnMode || drawRect.height >= 28 {
                    if fnMode {
                        // In fn mode, emphasize F1..F12 in center
                        let attrs: [NSAttributedString.Key: Any] = [
                            .font: NSFont.systemFont(ofSize: min(13.5, drawRect.height * 0.36), weight: .medium),
                            .foregroundColor: fg,
                        ]
                        let sz = (sub as NSString).size(withAttributes: attrs)
                        (sub as NSString).draw(
                            at: NSPoint(x: drawRect.midX - sz.width / 2, y: drawRect.midY - sz.height / 2),
                            withAttributes: attrs
                        )
                    } else {
                        // Authentic MacBook dual legend: SF Symbol on upper 62%, tiny F1..F12 on lower 38%
                        let iconRect = CGRect(x: drawRect.minX, y: drawRect.minY + 1, width: drawRect.width, height: drawRect.height * 0.62)
                        let pt = min(13.5, max(10.0, drawRect.height * 0.31))
                        renderSymbol(sym, in: iconRect, pointSize: pt, weight: active ? .semibold : .regular, color: fg)
                        let subAttrs: [NSAttributedString.Key: Any] = [
                            .font: NSFont.systemFont(ofSize: max(8.0, drawRect.height * 0.21), weight: .regular),
                            .foregroundColor: fg.withAlphaComponent(0.55),
                        ]
                        let ssz = (sub as NSString).size(withAttributes: subAttrs)
                        (sub as NSString).draw(
                            at: NSPoint(x: drawRect.midX - ssz.width / 2, y: drawRect.maxY - ssz.height - 2.5),
                            withAttributes: subAttrs
                        )
                    }
                } else {
                    let pt = min(15.5, max(11.0, drawRect.height * 0.36))
                    renderSymbol(sym, in: drawRect, pointSize: pt, weight: active ? .semibold : .regular, color: fg)
                }
            } else {
                let alternate = heldIds.contains(key.id)
                let legend = shiftActive ? nil : holdLegend(key)
                // On the phone pad only the small digit belongs above a legend.
                // Comma and period still support their long-press alternatives.
                let top = alternate ? nil : (key.subLabel ?? (model.board == .nine ? nil : legend))
                let mainText = alternate ? (legend ?? displayText(for: key)) : displayText(for: key)
                if !mainText.isEmpty {
                    let scale: CGFloat = alternate ? 0.55 : (key.style == .function ? 0.33 : 0.41)
                    let fontSize: CGFloat = model.panel == "表情" && key.style == .normal ? min(26,drawRect.height*0.65) : min(alternate ? 22 : 17, max(10, drawRect.height * scale))
                    let font = NSFont.systemFont(ofSize: fontSize, weight: active ? .medium : .regular)
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: fg,
                    ]
                    let sz = (mainText as NSString).size(withAttributes: attrs)
                    let yOffset: CGFloat = top != nil ? drawRect.height * 0.135 : 0
                    (mainText as NSString).draw(
                        at: NSPoint(x: drawRect.midX - sz.width / 2, y: drawRect.midY - sz.height / 2 + yOffset),
                        withAttributes: attrs
                    )
                }
                if let top {
                    let topAttrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: min(12, max(8, drawRect.height * 0.255)), weight: .medium),
                        .foregroundColor: fg.withAlphaComponent(active ? 0.86 : 0.61),
                    ]
                    let size = (top as NSString).size(withAttributes: topAttrs)
                    (top as NSString).draw(
                        at: NSPoint(x: drawRect.midX - size.width / 2, y: drawRect.minY + drawRect.height * 0.20 - size.height / 2),
                        withAttributes: topAttrs
                    )
                }
            }

            if sticky == .locked {
                let dotRect = CGRect(x: drawRect.maxX - 8.5, y: drawRect.minY + 5, width: 4, height: 4)
                NSColor.white.setFill()
                NSBezierPath(ovalIn: dotRect).fill()
            }
        }
    }

    func cleanup() {
        model.panel = ""
        switchPage()
        sound.stop()
        releaseFlashKeyIds.removeAll()
        injector?.releaseAllStuckModifiers()
    }
}

@MainActor
private extension FullKeyboardCanvasView {
    static let groups = [
        ("笑脸", "😀😃😄😁😆😅😂🤣🥲🙂🙃😉😊😇🥰😍🤩😘😋😜🤪🤗🤔🫡🤫😴🥹😭😤😡😱🤯😎🥳🙄😬🤭😏😢😮"),
        ("手势", "👍👎👏🙌🫶🤝🙏✌️🤞👌🤌🤏🤟🤘🤙👋✋🖐️🫰💪👊🤛🤜👆👇👈👉☝️✍️🫵🙋🤷🤦🙇💃🕺👶👧👦🧑"),
        ("自然", "🐶🐱🐭🐹🐰🦊🐻🐼🐨🐯🦁🐮🐷🐸🐵🐔🐧🐦🦆🦉🐝🦋🐢🐬🐳🌸🌹🌻🌲🌵🍀🍁☀️🌙⭐️🌈☁️❄️🔥💧"),
        ("饮食", "🍎🍊🍋🍉🍇🍓🍒🍑🥭🍍🥝🍅🥑🌽🥕🍞🥐🥯🥚🍳🥓🍔🍟🍕🌭🥗🍜🍣🍙🥟🍦🍰🎂🍫🍭🧋☕️🍵🍺🥂"),
        ("活动", "⚽️🏀🏈⚾️🎾🏐🏉🎱🏓🏸🥅⛳️🪁🏹🎣🥊⛸️🛹🎿🏂🏄🚴🏅🏆🎯🎮🎲🧩🎭🎨🎬🎤🎧🎼🎹🥁🎷🎸🎻🎺"),
        ("出行", "🚗🚕🚙🚌🚎🏎️🚓🚑🚒🚚🚲🛴🏍️🚆🚄🚇✈️🚀🛸🚁⛵️🚢⚓️⛽️🚦🗺️🏔️🏕️🏝️🏠🏢🏫🏥🏰🗼🗽🌅🌃🌍🌌"),
        ("物品", "⌚️📱💻⌨️🖥️🖨️🖱️📷🎥☎️💡🔦🔋💰💎🔧🔨🧲🔑🔒🎁🎈🎉🎊📦📚📖📝✏️📌📎✂️📅📈🔍💌📢🔔⏰🧸"),
        ("符号", "❤️🧡💛💚💙💜🖤🤍🤎💔💕💞💖💘💝💯💢💥💫💦💨💬💭✨✅❌⭕️❗️❓⚠️🚫🔴🟡🟢🔵⬆️⬇️⬅️➡️♻️"),
    ]
    static let edits: [String: (Int, CGEventFlags)] = [
        "复制": (kVK_ANSI_C, .maskCommand), "剪切": (kVK_ANSI_X, .maskCommand), "粘贴": (kVK_ANSI_V, .maskCommand),
        "全选": (kVK_ANSI_A, .maskCommand), "撤销": (kVK_ANSI_Z, .maskCommand),
        "重做": (kVK_ANSI_Z, [.maskShift, .maskCommand]),
        "关闭标签": (kVK_ANSI_W, .maskCommand), "删除": (kVK_Delete, []),
        "上词": (kVK_LeftArrow, .maskAlternate), "下词": (kVK_RightArrow, .maskAlternate),
        "行首": (kVK_LeftArrow, .maskCommand), "行尾": (kVK_RightArrow, .maskCommand),
        "开头": (kVK_UpArrow, .maskCommand), "末尾": (kVK_DownArrow, .maskCommand),
        "←": (kVK_LeftArrow, []), "→": (kVK_RightArrow, []), "↑": (kVK_UpArrow, []), "↓": (kVK_DownArrow, []),
    ]

    func rows() -> [[KeyDef]] {
        let base = FullMacLayout.rows
        let all = base.flatMap { $0 }
        func key(_ id: String) -> KeyDef { all.first { $0.id == id }! }
        func button(_ label: String, active: Bool = false) -> KeyDef {
            KeyDef(
                label, label, action: .tool(label), style: active ? .accent : .function,
                repeat: ["←", "→", "↑", "↓", "上词", "下词", "删除"].contains(label))
        }
        func text(_ chars: String) -> [KeyDef] {
            chars.map { KeyDef(String($0), String($0), action: .text(String($0))) }
        }
        switch model.panel {
        case "表情":
            let symbols = text(Self.groups[group].1)
            return [Self.groups.enumerated().map { button($1.0, active: $0 == group) } + [button("返回")]]
                + stride(from: 0, to: symbols.count, by: 10).map { Array(symbols.dropFirst($0).prefix(10)) }
                + [[button("上类"), key("space"), key("bs"), button("下类")]]
        case "选择":
            return [
                ["撤销", "重做", "剪切", "复制", "粘贴", "全选", "返回"],
                ["开头", "上词", "↑", "下词", "末尾"],
                ["行首", "←", selecting ? "扩选中" : "扩选", "→", "行尾"],
                ["选左词", "选整行", "↓", "选右词", "删除"],
            ].map { row in row.map { button($0, active: $0 == "扩选中") } }
        default: break
        }
        let back = model.prefs.letters == .nine ? button(Board.nine.rawValue) : button("ABC")
        switch model.board {
        case .full: return base
        case .touch:
            return (model.prefs.numberRow ? [Array(base[1][1...10])] : []) + [
                Array(base[2][1...10]), Array(base[3][1...9]),
                [key("lshift")] + Array(base[4][1...7]) + [key("bs")],
                [button("123"), button("表情"), key("comma"), key("space"), key("dot"), key("ret")],
            ]
        case .nine:
            func pad(_ digit: Int) -> KeyDef {
                KeyDef("t9-\(digit)", NineKey.groups[digit], sub: String(digit), action: .nineKey(digit))
            }
            let erase = KeyDef("bs", symbol: "delete.left", w: 0.78, action: .vk(CGKeyCode(kVK_Delete)),
                               style: .function, repeat: true)
            func side(_ title: String) -> KeyDef {
                KeyDef(title, title, w: 0.78, action: .tool(title), style: .function)
            }
            return [
                [KeyDef("符号", "符号", sub: "1", action: .tool("符号")), pad(2), pad(3), erase],
                [pad(4), pad(5), pad(6), side("取消")],
                [pad(7), pad(8), pad(9), side("123")],
                [key("comma"), KeyDef("space", "空格", action: .vk(CGKeyCode(kVK_Space)), style: .space, repeat: true),
                 key("dot"), KeyDef("ret", symbol: "return", w: 0.78, action: .vk(CGKeyCode(kVK_Return)), style: .accent)],
            ]
        case .digits:
            if model.showsNumberPad { return [] } // Independent columns are laid out in recomputeRects().
            return [
                [key("n7"), key("n8"), key("n9"), key("bs")],
                [key("n4"), key("n5"), key("n6"), key("minus")],
                [key("n1"), key("n2"), key("n3"), key("ret")],
                [back, key("n0"), key("dot"), button("符号")],
            ]
        case .symbols:
            return [
                text("，。？！：；、…—～"), text("（）【】《》「」“”"), text("+-×÷=<>%#@"),
                text("~^&*|_$€¥£"), [back, button("123"), key("space"), key("bs"), key("ret")],
            ]
        }
    }

    func switchPage(keepMore: Bool = false) {
        if model.strip != .normal && !(keepMore && model.strip == .more) { model.strip = .normal }
        for slot in activeSlots.values { slot.stopRepeat() }
        activeSlots.removeAll()
        contacts.removeAll()
        stickyMods.removeAll()
        capsTracker.resetVirtual()
        _ = capsTracker.syncSystemCapsLock(
            CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift)
        )
        selecting = false
        callout.hideNow()
        clearTrail()
        model.clear()
        if model.secure || model.board != .full { fnMode = false; model.fn = false }
        layoutRows = rows()
        recomputeRects()
        needsDisplay = true
        if window?.isVisible == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && !model.secure {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = 0.14
            layer?.add(transition, forKey: "layout")
        } else {
            layer?.removeAnimation(forKey: "layout")
        }
    }

    func performTool(_ id: String) {
        if let (code, flags) = Self.edits[id] {
            let move = [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow].contains(code)
            injector?.tapKey(CGKeyCode(code), flags: selecting && move ? flags.union(.maskShift) : flags)
            if !move && selecting { selecting = false; layoutRows = rows(); recomputeRects(); needsDisplay = true }
        } else if let item = model.prefs.shortcuts.first(where: { $0.id == id }) {
            if !item.isHold { model.shortcutDown?(item, nil) }
        } else if model.panel != "表情" || model.strip == .layouts, let layout = Board(rawValue: id) {
            model.panel = ""
            if layout == model.board { switchPage() } else { model.prefs.board = layout }
        } else if let i = Self.groups.firstIndex(where: { $0.0 == id }) {
            group = i
            switchPage()
        } else {
            switch id {
            case "ABC": model.prefs.board = model.prefs.letters
            case "123": model.prefs.board = .digits
            case "上类", "下类":
                group = (group + (id == "上类" ? -1 : 1) + Self.groups.count) % Self.groups.count
                switchPage()
            case "扩选", "扩选中":
                selecting.toggle()
                layoutRows = rows()
                recomputeRects()
                needsDisplay = true
            case "选左词", "选右词":
                injector?.tapKey(
                    CGKeyCode(id == "选左词" ? kVK_LeftArrow : kVK_RightArrow), flags: [.maskShift, .maskAlternate])
            case "选整行":
                injector?.tapKey(CGKeyCode(kVK_LeftArrow), flags: .maskCommand)
                injector?.tapKey(CGKeyCode(kVK_RightArrow), flags: [.maskCommand, .maskShift])
            case "键盘": model.strip = .layouts
            case "返回", "选择", "表情", "快捷键":
                model.panel = id == "返回" || model.panel == id ? "" : id
                switchPage()
            case "模式":
                if model.board == .nine {
                    model.prefs.board = .touch
                    if model.sourceMode != .pinyin { return }
                }
                cycleSource()
            case "声音": model.prefs.sounds.toggle()
            case "振动": model.prefs.haptics.toggle()
            case "简繁": model.prefs.traditional.toggle()
            case "滑行": model.prefs.glide.toggle()
            case "Fn": fnMode.toggle(); model.fn = fnMode
            case "原文": if commit(model.raw) { model.clear() }
            case "取消": model.clear()
            default: external?(id)
            }
        }
    }

    func commit(_ value: String) -> Bool {
        guard !model.secure, !value.isEmpty else { return false }
        if model.previewText != nil {
            model.previewText?.append(contentsOf: value)
            return true
        }
        model.commitHint = nil
        guard !IsSecureEventInputEnabled(), let app = NSWorkspace.shared.frontmostApplication else {
            model.commitHint = "请点输入框"
            return false
        }
        if let owner = model.nineKeyOwner, owner != app.processIdentifier {
            model.clear()
            return false
        }
        if app.processIdentifier == getpid() {
            guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isEditable else {
                model.commitHint = "请点输入框"
                return false
            }
            editor.insertText(value, replacementRange: editor.selectedRange())
            return true
        }
        if model.mode == .pinyin {
            switch CandidateInsertion.insertAtCaret(value, target: app) {
            case .inserted: return true
            case .retry:
                model.commitHint = "请检查输入框"
                return false
            case .useKeyboard: break
            }
        }
        guard CGPreflightPostEventAccess() else {
            model.needsAccess = true
            return false
        }
        guard NSWorkspace.shared.frontmostApplication == app, !IsSecureEventInputEnabled(),
              injector?.text(value) == true else {
            model.commitHint = "请点输入框"
            return false
        }
        return true
    }
    func choose(_ index: Int) {
        guard model.choices.indices.contains(index) else { return }
        let item = model.choices[index]
        let space = model.mode == .english && model.prefs.autoSpace
        guard commit(item.text + (space ? " " : "")) else { return }
        model.raw = String(model.raw.dropFirst(item.consumed))
        refreshChoices()
    }
    func refreshChoices(spelling: String? = nil) {
        if model.board == .nine {
            model.refreshDigits(lexicon: lexicon, spelling: spelling)
            return
        }
        if model.commitHint != nil { model.commitHint = nil }
        model.page = 0
        model.choices =
            model.raw.isEmpty
            ? [] : lexicon?.lookup(model.raw, rules: model.prefs.fuzzy, traditional: model.prefs.traditional) ?? []
    }
    func resolveComposition() -> Bool {
        while !model.raw.isEmpty {
            let count = model.raw.count
            if model.choices.isEmpty { performTool("原文") } else { choose(model.page * model.pageSize) }
            if model.raw.count >= count { return false }
        }
        return true
    }
    func intercept(_ key: KeyDef, flags: CGEventFlags) -> Bool {
        guard model.mode != .system, model.panel.isEmpty else { return false }
        // Leave ordinary layout keystrokes and unsupported input sources to macOS.
        if model.mode == .english && model.raw.isEmpty { return false }
        if model.previewText == nil && model.raw.isEmpty && !CGPreflightPostEventAccess() { return false }
        if !flags.intersection([.maskCommand, .maskAlternate, .maskControl]).isEmpty {
            model.clear()
            return false
        }
        if !model.raw.isEmpty {
            switch key.id {
            case "bs":
                if model.mode == .english { model.clear() } else { model.raw.removeLast(); refreshChoices() }
                return true
            case "esc": model.clear(); return true
            case "ret": performTool("原文"); return true
            case "space":
                if model.choices.isEmpty {
                    if !model.loading { performTool("原文") }
                } else {
                    choose(model.page * model.pageSize)
                }
                return true
            default:
                if let number = Int(key.label), (1...model.pageSize).contains(number), flags.isEmpty {
                    choose(model.page * model.pageSize + number - 1)
                    return true
                }
            }
        }
        let label = displayText(for: key)
        if model.mode == .pinyin && label.count == 1 && label.first!.isLowercase {
            if model.raw.count < 30 { model.raw += label; refreshChoices() }
            return true
        }
        guard resolveComposition() else { return true }
        if model.mode == .english { return false }
        if label.count == 1 {
            let marks = [
                ",": "，", ".": "。", "?": "？", "!": "！", ":": "：", ";": "；", "(": "（", ")": "）", "[": "【", "]": "】",
                "<": "《", ">": "》", "\\": "、",
            ]
            _ = commit(model.mode == .pinyin && model.prefs.punctuation ? marks[label] ?? label : label)
            return true
        }
        return false
    }
    func clearTrail() {
        trail.path = nil
        trail.removeAllAnimations()
    }

    func track(_ slot: ActiveTouchSlot, _ point: CGPoint) -> Bool {
        guard let first = slot.path.first, !slot.holdReady, !slot.didAutoRepeat else { return false }
        if slot.origin == "space" && model.prefs.spaceCursor && model.raw.isEmpty && !model.secure {
            let steps = Int((point.x - first.x) / 15)
            if steps != 0 || slot.scrubbing {
                slot.stopRepeat()
                markHeldModifiersAsChordUsed()
                slot.scrubbing = true
                for _ in 0..<min(12, abs(steps - slot.steps)) {
                    injector?.tapKey(
                        CGKeyCode(steps > slot.steps ? kVK_RightArrow : kVK_LeftArrow), flags: effectiveFlags())
                }
                slot.steps = steps
                return true
            }
        }
        guard slot.origin.count == 1, slot.origin.first!.isLowercase, model.panel.isEmpty,
            model.canGlide, model.prefs.glide, !model.secure, model.raw.isEmpty,
            !capsTracker.effectiveOn, effectiveFlags().isEmpty, activeSlots.count == 1, lexicon != nil
        else { return false }
        let last = slot.path.last!
        if hypot(point.x - last.x, point.y - last.y) > 3 && slot.path.count < 512 { slot.path.append(point) }
        // Recognizing a gesture doesn't inject text. Only check event access at commit.
        if !slot.gliding && GlideGesture.started(from: first, to: point, key: slot.startSize) {
            slot.gliding = true
            slot.stopRepeat()
        }
        guard slot.gliding else { return false }
        let line = CGMutablePath()
        line.addLines(between: Array(slot.path.suffix(48)))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trail.path = line
        CATransaction.commit()
        return true
    }

    func finishGlide(_ slot: ActiveTouchSlot, point: CGPoint) {
        guard let lexicon, !model.secure, bounds.contains(point) else { return }
        var centers = [Character: CGPoint]()
        for (key, rect) in keyRects where key.id.count == 1 && key.id.first!.isLowercase {
            centers[key.id.first!] = CGPoint(x: rect.midX, y: rect.midY)
        }
        guard let end = GlideGesture.endpoint(point, centers: centers, key: slot.startSize) else { return }
        let chinese = model.mode == .pinyin
        let words = lexicon.glide(
            path: slot.path + [point], ends: slot.origin + String(end), centers: centers, chinese: chinese)
        guard let first = words.first else { return }
        model.raw = first
        model.page = 0
        if chinese {
            var list = [Suggestion]()
            var seen = Set<String>()
            for code in words {
                let candidates = lexicon.lookup(code, rules: model.prefs.fuzzy, traditional: model.prefs.traditional)
                for item in candidates.prefix(3) where item.consumed == code.count && seen.insert(item.text).inserted
                {
                    list.append(Suggestion(text: item.text, consumed: first.count))
                }
            }
            model.choices =
                list
                + lexicon.lookup(first, rules: model.prefs.fuzzy, traditional: model.prefs.traditional).filter {
                    !seen.contains($0.text)
                }
        } else {
            model.choices = words.map { Suggestion(text: $0, consumed: first.count) }
        }
        haptics.pulse()
        sound.playClick()
    }
}

// Keep the Pinyin and numeric pages legible over busy windows, including
// when the user changes appearance with the panel already open.
@MainActor
private final class KeyboardContentView: NSView {
    var nine = false {
        didSet { if oldValue != nine { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard nine else { return }
        NSColor.controlBackgroundColor.withAlphaComponent(0.96).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 18, yRadius: 18).fill()
    }
}

@MainActor
private final class HeaderBarView: NSView {
    let model: KeyboardState
    private let strip: NSHostingView<TopStrip>
    private var directTouchID: NSObjectProtocol?
    var onDirectTouchBegan: (@MainActor (NSPoint, CGPoint) -> Bool)?
    var onDirectTouchMoved: (@MainActor (CGPoint) -> Void)?
    var onDirectTouchEnded: (@MainActor (Bool) -> Void)?

    init(frame: NSRect, model: KeyboardState) {
        self.model = model
        self.strip = NSHostingView(rootView: TopStrip(model: model))
        super.init(frame: frame)
        allowedTouchTypes = [.direct]
        strip.frame = bounds.insetBy(dx: 20, dy: 1)
        strip.autoresizingMask = [.width, .height]
        strip.sizingOptions = []
        addSubview(strip)
        model.updatePageSize(for: frame.width)

        let gr = DirectMultiTouchGR()
        gr.onTouchesBegan = { [weak self] touches, view in
            guard let self, self.directTouchID == nil, let touch = touches.first else { return }
            let local = touch.location(in: view)
            guard self.bounds.contains(local) else { return }
            let winPoint = self.convert(local, to: nil)
            guard let screenPoint = self.window?.convertPoint(toScreen: winPoint) else { return }
            if self.onDirectTouchBegan?(winPoint, screenPoint) == true {
                self.directTouchID = touch.identity
            }
        }
        gr.onTouchesMoved = { [weak self] touches, view in
            guard let self, let touch = touches.first(where: {
                self.directTouchID?.isEqual($0.identity) == true
            }) else { return }
            let winPoint = self.convert(touch.location(in: view), to: nil)
            guard let screenPoint = self.window?.convertPoint(toScreen: winPoint) else { return }
            self.onDirectTouchMoved?(screenPoint)
        }
        gr.onTouchesEnded = { [weak self] touches, _, cancelled in
            guard let self, touches.contains(where: {
                self.directTouchID?.isEqual($0.identity) == true
            }) else { return }
            self.directTouchID = nil
            self.onDirectTouchEnded?(cancelled)
        }
        addGestureRecognizer(gr)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    func resetDirectTouch() { directTouchID = nil }
    func isInMoreButton(_ windowPoint: NSPoint) -> Bool {
        guard model.showsMoreButton else { return false }
        let local = convert(windowPoint, from: nil)
        let left = strip.frame.minX + TopStripLayout.horizontalPadding
        let right = left + TopStripLayout.moreButtonWidth
        return bounds.contains(local) && local.x >= left && local.x <= right
    }
    func moreButtonScreenRect() -> CGRect {
        guard let window else { return .zero }
        let local = NSRect(
            x: strip.frame.minX + TopStripLayout.horizontalPadding,
            y: 0,
            width: TopStripLayout.moreButtonWidth,
            height: bounds.height
        )
        return window.convertToScreen(convert(local, to: nil))
    }
    func refreshTrustState() {
        model.needsAccess = !CGPreflightPostEventAccess() || (model.prefs.auto && !AXIsProcessTrusted())
    }
    func setSizeTitle(_ title: String) { model.size = title }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        model.updatePageSize(for: newSize.width)
        needsDisplay = true
    }
}

// The center grip moves the parent panel. Corner grips resize their own panel.
@MainActor
private final class KeyboardGrip: NSView {
    private var drag: (point: CGPoint, frame: CGRect, limit: CGRect)?
    private var touchID: NSObjectProtocol?
    private var lastTouch: CFTimeInterval = 0
    var corner: KeyboardGeometry.Corner?
    var nine = false
    var previewHeight: CGFloat = 0
    var onBegin: (@MainActor () -> Void)?
    var onResize: ((CGSize) -> Void)?
    var onRelease: (() -> Void)?
    var dragging: Bool { drag != nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = "拖动键盘"
        allowedTouchTypes = [.direct]
        let gr = DirectMultiTouchGR()
        gr.onTouchesBegan = { [weak self] touches, view in
            guard let self, self.touchID == nil, let touch = touches.first else { return }
            self.lastTouch = CACurrentMediaTime()
            self.touchID = touch.identity
            self.begin(touch.location(in: view))
        }
        gr.onTouchesMoved = { [weak self] touches, view in
            guard let self, let touch = touches.first(where: {
                self.touchID?.isEqual($0.identity) == true
            }) else { return }
            self.move(touch.location(in: view))
        }
        gr.onTouchesEnded = { [weak self] touches, _, _ in
            guard let self, touches.contains(where: {
                self.touchID?.isEqual($0.identity) == true
            }) else { return }
            self.lastTouch = CACurrentMediaTime()
            self.end()
        }
        addGestureRecognizer(gr)
    }

    required init?(coder: NSCoder) { fatalError("unused") }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: corner == nil ? .openHand : .crosshair)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let corner else { return super.hitTest(point) }
        let local = convert(point, from: superview)
        let x = corner.left ? local.x : bounds.width - local.x
        // The lower grips border the globe and arrow keys. Keep their faces tappable.
        if !corner.top && x >= 10 && local.y >= 8 { return nil }
        return super.hitTest(point)
    }

    private var keyboardWindow: NSWindow? { corner == nil ? window?.parent : window }


    private func begin(_ location: CGPoint) {
        guard let window, let keyboard = keyboardWindow, let screen = keyboard.screen else { return }
        onBegin?()
        drag = (window.convertPoint(toScreen: convert(location, to: nil)), keyboard.frame,
                screen.visibleFrame.insetBy(dx: 8, dy: 8))
        needsDisplay = true
    }

    private func move(_ location: CGPoint) {
        guard let drag, let window, let keyboard = keyboardWindow else { return }
        let point = window.convertPoint(toScreen: convert(location, to: nil))
        if let corner {
            let delta = CGPoint(x: point.x - drag.point.x, y: point.y - drag.point.y)
            let frame = KeyboardGeometry.resized(drag.frame, corner: corner, delta: delta, in: drag.limit,
                                                 nine: nine, previewHeight: previewHeight)
            if keyboard.frame != frame { keyboard.setFrame(frame, display: false) }
            return
        }
        let delta = CGPoint(x: point.x - drag.point.x, y: point.y - drag.point.y)
        keyboard.setFrameOrigin(KeyboardGeometry.moved(drag.frame, delta: delta, in: drag.limit))
    }

    func end() {
        if let drag, let size = keyboardWindow?.frame.size, size != drag.frame.size { onResize?(size) }
        touchID = nil
        drag = nil
        needsDisplay = true
        onRelease?()
    }

    override func mouseDown(with event: NSEvent) {
        if touchID == nil && CACurrentMediaTime() - lastTouch > 0.3 {
            begin(convert(event.locationInWindow, from: nil))
        }
    }
    override func mouseDragged(with event: NSEvent) {
        if touchID == nil { move(convert(event.locationInWindow, from: nil)) }
    }
    override func mouseUp(with event: NSEvent) {
        if touchID == nil && dragging { end() }
    }

    override func draw(_ dirtyRect: NSRect) {
        if let corner {
            let center = NSPoint(x: corner.left ? 18 : bounds.width - 18,
                                 y: corner.top ? bounds.height - 18 : 18)
            let start: CGFloat = corner.top ? (corner.left ? 90 : 0) : (corner.left ? 180 : 270)
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: 13, startAngle: start, endAngle: start + 90)
            arc.lineCapStyle = .round
            arc.lineWidth = dragging ? 4 : 3
            (dragging ? NSColor.controlAccentColor : NSColor.labelColor.withAlphaComponent(0.52)).setStroke()
            arc.stroke()
            return
        }
        let r = bounds.insetBy(dx: dragging ? 9 : 14, dy: 10)
        let pill = NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5)
        NSColor(white: 0.12, alpha: dragging ? 0.98 : 0.78).setFill()
        pill.fill()
        NSColor.white.withAlphaComponent(0.78).setStroke()
        pill.lineWidth = 1
        pill.stroke()
    }
}

// MARK: - Window Controller & App Delegate

// MARK: - Lock-Screen Floating Trigger Pill (Visible only on Lock Screen / LoginWindow)

@MainActor
private final class LockTriggerPillView: NSView {
    var onTap: (() -> Void)?
    private var hovered = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
    }
    required init?(coder: NSCoder) { fatalError("unused") }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent)  { hovered = false; needsDisplay = true }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
        NSColor(white: hovered ? 0.24 : 0.14, alpha: 0.88).setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.28).setStroke()
        path.lineWidth = 1.0
        path.stroke()

        let symRect = CGRect(x: 12, y: (bounds.height - 18) / 2, width: 22, height: 18)
        renderSymbol("keyboard", in: symRect, pointSize: 14, weight: .medium, color: .white)

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let txt = "键盘" as NSString
        let sz = txt.size(withAttributes: attrs)
        txt.draw(at: NSPoint(x: 38, y: (bounds.height - sz.height) / 2), withAttributes: attrs)
    }
}

// The scratchpad is part of the normal floating panel, only in --preview-t9 mode.
private struct PreviewResult: View {
    @ObservedObject var model: KeyboardState
    var body: some View {
        HStack {
            let value = model.previewText ?? ""
            Text(value.isEmpty ? "试打预览 · 文字只显示在这里" : value)
                .font(.system(size: value.isEmpty ? 15 : 22))
                .foregroundStyle(value.isEmpty ? Color.secondary : Color.primary)
                .lineLimit(1).truncationMode(.head)
            Spacer()
            Button("清空") {
                model.clear()
                model.previewText = ""
            }.disabled(value.isEmpty && model.raw.isEmpty)
        }.padding(.horizontal, 16).frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 10).padding(.top, 8)
    }
}

@MainActor
private func loadLexicon(for cv: FullKeyboardCanvasView) {
    DispatchQueue.global(qos: .userInitiated).async { [weak cv] in
        let lexicon = Bundle.main.url(forResource: "Pinyin", withExtension: "txt").flatMap {
            try? Lexicon(url: $0)
        }
        DispatchQueue.main.async { [weak cv] in
            cv?.lexicon = lexicon
            if CommandLine.arguments.contains("--input-status"), let cv, cv.model.previewText == nil {
                let status: [String: Any] = ["source": cv.model.sourceMode.rawValue, "lexicon": lexicon != nil,
                    "autoShow": cv.model.prefs.auto, "axTrusted": AXIsProcessTrusted(),
                    "postAccess": CGPreflightPostEventAccess(), "glide": cv.model.prefs.glide,
                    "layout": cv.model.board.rawValue, "secure": cv.model.secure]
                UserDefaults.standard.set(status, forKey: "LastInputStatus")
            }
            cv?.model.loading = false
            cv?.refreshChoices()
        }
    }
}

@main
@MainActor
final class EldenKeyboardAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var panel: FloatingKeyboardPanel!
    private var gripPanel: FloatingKeyboardPanel!
    private var morePanel: FloatingKeyboardPanel!
    private var moreGlobalMonitor: Any?
    private var moreLocalMonitor: Any?
    private var headerDrag = HeaderDragCoordinator()
    private var lastMouseEventNumber = 0
    private var corners = [KeyboardGrip]()
    private let grip = KeyboardGrip(frame: CGRect(origin: .zero, size: KeyboardGeometry.gripSize))
    private var headerBar: HeaderBarView!
    private var canvas: FullKeyboardCanvasView!
    private var lockPillPanel: FloatingKeyboardPanel?
    private var statusItem: NSStatusItem?
    private let model = KeyboardState()
    private var settings: NSWindow?
    private var lastEditor: AXUIElement?
    private var shortcutPress: ShortcutPress { model.shortcutPress }
    private var noticeTask: Task<Void, Never>?

    private func shortcutNotice(_ text: String) {
        noticeTask?.cancel()
        model.shortcutNotice = text
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { self?.model.shortcutNotice = nil }
        }
    }

    private func runShortcut(_ item: Shortcut, owner: ShortcutPress.Owner?) {
        guard !model.secure, model.raw.isEmpty, let code = model.keys[item.key] else { return }
        if model.previewText != nil {
            shortcutNotice((item.isVoice ? "仅预览 " : "试打 ") + item.description)
            return
        }
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { return }
        if item.isVoice && model.prefs.localVoice == true, let owner {
            shortcutPress.speech.changed = { [weak self] state in
                guard let self else { return }
                noticeTask?.cancel()
                switch state {
                case .idle: model.shortcutNotice = nil
                case .waiting: model.shortcutNotice = "请按住"
                case .listening: model.shortcutNotice = "正在录音 · 松开识别"
                case .recognizing: model.shortcutNotice = "本机识别中…"
                case .failed(let text): shortcutNotice(text)
                }
            }
            shortcutPress.beginSpeech(owner: owner, language: model.prefs.speechLanguage ?? "auto") { [weak self] in
                guard let self else { return false }
                return panel.isVisible && !sleeping && !screenLocked && !model.secure && model.raw.isEmpty
                    && model.prefs.localVoice == true && NSWorkspace.shared.frontmostApplication == app
            }
            return
        }
        let voiceTarget = item.isVoice ? SpeechTarget() : nil
        if item.isVoice && !AXIsProcessTrusted() { shortcutNotice("请开启辅助功能"); return }
        if voiceTarget?.valid() == false {
            shortcutNotice("请先点输入框")
            return
        }
        shortcutPress.begin(item, owner: owner, valid: { [weak self] in
            guard let self, panel.isVisible, !sleeping, !screenLocked, !model.secure, model.raw.isEmpty,
                  !Self.isLoginWindowOrLockedSession(), !IsSecureEventInputEnabled(),
                  NSWorkspace.shared.frontmostApplication == app else { return false }
            return voiceTarget?.valid() != false
        }, current: { InputSourceHelper.current().id }, select: DoubaoVoice.select,
           press: { KeyInjector.shortcut(code, flags: item.flags, hold: item.isHold) },
           message: { [weak self] in self?.shortcutNotice($0) })
    }

    private func restartKeyboard() {
        guard !model.restarting, !screenLocked else { return }
        model.restarting = true
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.arguments = CommandLine.arguments.filter { ["--input-status", "--background"].contains($0) }
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { [weak self] app, error in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let app, app.processIdentifier != getpid(), !app.isTerminated else {
                    self.model.restarting = false
                    let alert = NSAlert()
                    alert.messageText = "无法重启输入法"
                    alert.informativeText = error?.localizedDescription ?? "当前键盘仍可使用，请稍后重试。"
                    if let window = self.settings { alert.beginSheetModal(for: window) }
                    else { alert.runModal() }
                    return
                }
                NSApp.terminate(nil)
            }
        }
    }

    @objc private func openSettings() {
        guard !screenLocked else { return }
        if settings == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 540, height: 510),
                styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "触控键盘设置"
            window.delegate = self
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: KeyboardSettings(model: model))
            window.contentMinSize = NSSize(width: 480, height: 410)
            window.center()
            window.setFrameAutosaveName("KeyboardPreferences")
            settings = window
        }
        hidePanel()
        NSApp.activate()
        settings?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === settings, model.previewText != nil else { return }
        showPanel()
        canvas.performTool("快捷键")
    }
    private var fullSizing = PanelSizing(nine: false)
    private var nineSizing = PanelSizing(nine: true)
    private var sizing: PanelSizing {
        get { model.usesNineSize ? nineSizing : fullSizing }
        set {
            if model.usesNineSize { nineSizing = newValue } else { fullSizing = newValue }
            if model.previewText == nil { newValue.save(nine: model.usesNineSize) }
            headerBar?.setSizeTitle(newValue.title)
        }
    }
    private var sizeTitle: String { sizing.title }
    private var previewHeight: CGFloat { model.previewText == nil ? 0 : 48 }
    private var layoutAnchor: CGPoint?

    private func preferredSize(for screen: NSScreen) -> NSSize {
        let frame = screen.visibleFrame
        var size = sizing.preset.size(for: frame.size, nine: model.usesNineSize)
        if sizing.usingCustom, let custom = sizing.custom { size = custom }
        size.height += previewHeight
        return KeyboardGeometry.fit(size, in: frame.insetBy(dx: 8, dy: 8).size,
                                    nine: model.usesNineSize, previewHeight: previewHeight)
    }
    private var trustPollTimer: Timer?
    private var sessionUnlockTimer: Timer?
    private var screenLocked: Bool = false
    private var lockPanel = LockPanelPolicy()

    private var autoEnabled: Bool {
        model.prefs.auto
    }
    // Observe device membership only. Never open the keyboard or read keystrokes.
    private let keyboards = IOHIDManagerCreate(kCFAllocatorDefault, 0)
    private var externalConnected = false

    private func refreshKeyboards() {
        let devices = IOHIDManagerCopyDevices(keyboards) as? Set<IOHIDDevice> ?? []
        let connected = devices.contains { device in
            func property(_ key: String) -> Any? { IOHIDDeviceGetProperty(device, key as CFString) }
            return isExternalKeyboard(transport: property("Transport") as? String ?? "",
                                      product: property("Product") as? String ?? "",
                                      vendor: property("VendorID") as? Int ?? 0,
                                      device: property("ProductID") as? Int ?? 0)
        }
        guard connected != externalConnected else { return }
        externalConnected = connected
        if CommandLine.arguments.contains("--input-status") {
            UserDefaults.standard.set(connected, forKey: "ExternalKeyboardConnected")
        }
        if connected {
            let hideAuto = focus.suspendAutomatic() == .hide
            let hideLock = lockPanel.externalConnected(locked: screenLocked)
            if hideAuto || hideLock { hidePanel() }
        }
        NSLog("[EldenKeyboard] External keyboard connected=%d", connected ? 1 : 0)
    }
    private var focus = FocusPolicy<AXUIElement>()
    private var focusTimer: Timer?
    private var clickMonitor: Any?
    private var pendingClickFollowUp: DispatchWorkItem?
    private var retap = RetapTracker<AXUIElement>()
    private var checking = false
    private var epoch = 0
    private var target: NSRunningApplication?
    private var probe = FocusProbe()
    private var trusted = false
    private var displayAsleep = false
    private var sessionInactive = false
    private var sleeping: Bool { displayAsleep || sessionInactive }

    private func cgPoint(fromAppKit pt: NSPoint) -> CGPoint {
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? NSScreen.main?.frame.maxY ?? 0
        return CGPoint(x: pt.x, y: primaryMaxY - pt.y)
    }

    private func isPointInsideOwnPanels(_ appKitPoint: NSPoint) -> Bool {
        if let p = panel, p.isVisible && p.frame.contains(appKitPoint) { return true }
        if let g = gripPanel, g.isVisible && g.frame.contains(appKitPoint) { return true }
        if let pill = lockPillPanel, pill.isVisible && pill.frame.contains(appKitPoint) { return true }
        if let win = settings, win.isVisible && win.frame.contains(appKitPoint) { return true }
        return false
    }

    private func cancelClickFollowUp(clearRetap: Bool = false) {
        pendingClickFollowUp?.cancel()
        pendingClickFollowUp = nil
        if clearRetap {
            retap.clear()
        }
    }

    private func scheduleClickFollowUp() {
        pendingClickFollowUp?.cancel()
        let ticket = epoch
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.epoch == ticket,
                      !self.sleeping, !self.screenLocked,
                      self.autoEnabled, !self.panel.isVisible else { return }
                self.pendingClickFollowUp = nil
                self.checkFocus()
            }
        }
        pendingClickFollowUp = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
    }

    private func updateSessionUnlockTimer() {
        if screenLocked && !sleeping {
            guard sessionUnlockTimer == nil else { return }
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.sleeping || !self.screenLocked {
                        self.sessionUnlockTimer?.invalidate()
                        self.sessionUnlockTimer = nil
                    } else if !Self.isLoginWindowOrLockedSession() {
                        NSLog("[EldenKeyboard] Session unlocked/logged-in; reconciling focus state")
                        self.onScreenUnlocked()
                    }
                }
            }
            timer.tolerance = 0.1
            RunLoop.main.add(timer, forMode: .default)
            sessionUnlockTimer = timer
        } else {
            sessionUnlockTimer?.invalidate()
            sessionUnlockTimer = nil
        }
    }

    @objc private func activeApplicationChanged(_ notification: Notification) {
        if screenLocked && !Self.isLoginWindowOrLockedSession() {
            onScreenUnlocked()
        }
        guard !sleeping, !screenLocked, autoEnabled || panel.isVisible else { return }
        checkFocus()
    }

    private func resetFocus() {
        cancelHeaderDrag()
        if model.strip != .normal { model.strip = .normal }
        shortcutPress.stop()
        epoch &+= 1
        cancelClickFollowUp(clearRetap: true)
        lastEditor = nil
        model.clear()
        target = nil
        if focus.reset() == .hide { hidePanel() }
    }

    @objc private func focusActivityChanged(_ notification: Notification) {
        // A session activation may arrive before the display wakes (or vice versa).
        switch notification.name {
        case NSWorkspace.screensDidSleepNotification: displayAsleep = true
        case NSWorkspace.screensDidWakeNotification: displayAsleep = false
        case NSWorkspace.sessionDidResignActiveNotification: sessionInactive = true
        case NSWorkspace.sessionDidBecomeActiveNotification: sessionInactive = false
        default: return
        }
        canvas.sound.suspended = sleeping
        if sleeping {
            canvas.cleanup()
            resetFocus()
        } else {
            refreshKeyboards()
            if !Self.isLoginWindowOrLockedSession() { onScreenUnlocked() }
        }
        updateSessionUnlockTimer()
    }

    private func startFocusChecks() {
        IOHIDManagerSetDeviceMatching(keyboards, ["DeviceUsagePage": 1, "DeviceUsage": 6] as CFDictionary)
        IOHIDManagerScheduleWithRunLoop(keyboards, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        if CommandLine.arguments.contains("--input-status") {
            UserDefaults.standard.set(false, forKey: "ExternalKeyboardConnected")
        }
        refreshKeyboards()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            center.addObserver(self, selector: #selector(focusActivityChanged(_:)), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(activeApplicationChanged(_:)),
                           name: NSWorkspace.didActivateApplicationNotification, object: nil)
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            let loc = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.screenLocked && !Self.isLoginWindowOrLockedSession() {
                    self.onScreenUnlocked()
                }
                guard !self.sleeping, !self.screenLocked,
                      self.autoEnabled || self.panel.isVisible else { return }
                if self.isPointInsideOwnPanels(loc) { return }
                if self.autoEnabled && !self.panel.isVisible && !self.externalConnected {
                    self.retap.recordClick(at: self.cgPoint(fromAppKit: loc),
                                           now: ProcessInfo.processInfo.systemUptime)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                    self?.checkFocus()
                }
                if self.autoEnabled && !self.panel.isVisible && !self.externalConnected {
                    self.scheduleClickFollowUp()
                }
            }
        }
        trusted = AXIsProcessTrusted()
        headerBar.refreshTrustState()
        updateIcon()
        let timer = Timer(timeInterval: 0.15, target: self, selector: #selector(checkFocus), userInfo: nil, repeats: true)
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .default)
        focusTimer = timer
        if autoEnabled && CommandLine.arguments.contains("--request-accessibility") && !AXIsProcessTrusted() {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        }
    }

    @objc private func checkFocus() {
        guard !sleeping else { return }
        refreshKeyboards()
        guard !checking, !screenLocked, autoEnabled || panel.isVisible else { return }
        let allowed = AXIsProcessTrusted()
        if trusted != allowed {
            trusted = allowed
            headerBar.refreshTrustState()
            updateIcon()
            if !allowed { resetFocus() }
            if CommandLine.arguments.contains("--input-status"),
               var status = UserDefaults.standard.dictionary(forKey: "LastInputStatus") {
                status["axTrusted"] = allowed
                status["postAccess"] = CGPreflightPostEventAccess()
                UserDefaults.standard.set(status, forKey: "LastInputStatus")
            }
            NSLog("[EldenKeyboard] AutoShow AX=%d", allowed ? 1 : 0)
        }
        // Keep AX secure-input sampling active even while an external keyboard is connected;
        // automatic display is suppressed below so manual show in password fields stays secure.
        guard allowed, !Self.isLoginWindowOrLockedSession(),
              let app = NSWorkspace.shared.frontmostApplication else { return }
        if target != app {
            target = app
            probe = FocusProbe()
            lastEditor = nil
            model.focusChanged(to: app.processIdentifier, attaching: true)
        }
        let pid = app.processIdentifier
        let bundle = app.bundleURL
        let auto = autoEnabled
        let currentProbe = probe
        let ticket = epoch
        let retapCandidate = retap.activeCandidate(now: ProcessInfo.processInfo.systemUptime)
        checking = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var nextProbe = currentProbe
            let result = nextProbe.sample(pid, bundle: bundle, auto: auto)
            var hitRetap = false
            if case .editor(let item, _) = result, let candidate = retapCandidate {
                hitRetap = matchesRetapPoint(candidate.point, frame: item.elementFrame()) {
                    item.containsHitTestPoint(candidate.point)
                }
            }
            DispatchQueue.main.async { [weak self, nextProbe, hitRetap, retapCandidate] in
                guard let self else { return }
                self.checking = false
                guard self.epoch == ticket, !self.sleeping, !self.screenLocked,
                      !Self.isLoginWindowOrLockedSession(),
                      NSWorkspace.shared.frontmostApplication == self.target else { return }
                self.probe = nextProbe
                var editor: AXUIElement?
                switch result {
                case .unavailable:
                    if self.focus.unavailable() == .hide { self.hidePanel() }
                    return
                case .outside:
                    self.setSecure(false)
                case .editor(let item,let secure):
                    editor = item
                    self.setSecure(secure)
                }
                if editor != self.lastEditor {
                    self.model.focusChanged(to: pid, attaching: self.lastEditor == nil && editor != nil)
                    self.lastEditor = editor
                }
                guard self.autoEnabled, !self.externalConnected else { return }
                if let candidate = retapCandidate, let editor,
                   self.retap.consumeIfValid(candidate: candidate, hitEditor: hitRetap, sampled: editor,
                                             policy: self.focus, now: ProcessInfo.processInfo.systemUptime) {
                    self.focus.clearDismissedForRetap()
                }
                switch self.focus.update(editor, visible: self.panel.isVisible) {
                case .show: self.showPanel()
                case .hide: self.hidePanel()
                case .none: break
                }
            }
        }
    }

    private func dismissManually() {
        if !screenLocked { focus.manualHide() }
        hidePanel()
    }

    @objc private func menuAuto() {
        let enabled = !autoEnabled
        model.prefs.auto = enabled
        if enabled && !AXIsProcessTrusted() { openAccessibilitySettings() }
    }

    static func main() {
        if CommandLine.arguments.contains("--probe-permissions") ||
           CommandLine.arguments.contains("--probe-permissions-file") {
            let ax = AXIsProcessTrusted()
            let post = CGPreflightPostEventAccess()
            let listen = CGPreflightListenEventAccess()
            let payload = "{\"bundleId\":\"org.elden.EldenKeyboard\",\"axTrusted\":\(ax),\"postEvent\":\(post),\"listenEvent\":\(listen)}\n"
            if let idx = CommandLine.arguments.firstIndex(of: "--probe-permissions-file"),
               idx + 1 < CommandLine.arguments.count {
                try? payload.write(toFile: CommandLine.arguments[idx + 1], atomically: true, encoding: .utf8)
            } else {
                print(payload, terminator: "")
            }
            exit(0)
        }
        if CommandLine.arguments.contains("--request-accessibility-only") {
            if !AXIsProcessTrusted() {
                let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
            }
            exit(0)
        }
        let app = NSApplication.shared
        let delegate = EldenKeyboardAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    private static func isLoginWindowOrLockedSession() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        let onConsole = (dict["kCGSessionOnConsoleKey"] as? Bool) ?? true
        let loginDone = (dict["kCGSessionLoginDoneKey"] as? Bool) ?? true
        let screenLocked = (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
        return (!loginDone) || screenLocked || (!onConsole)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--preview-t9") {
            model.previewText = ""
            model.prefs = Preferences()
            model.prefs.addStarterKeys()
            model.prefs.board = .nine
            model.prefs.alternate = false
            model.prefs.spaceCursor = false
            model.prefs.sounds = false
            model.prefs.haptics = false
            buildPanel()
            showPanel()
            return
        }
        buildPanel()
        buildLockPill()
        buildStatusItem()
        startFocusChecks()
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(
            self, selector: #selector(menuToggle),
            name: NSNotification.Name("org.elden.EldenKeyboard.toggle"), object: nil
        )
        dnc.addObserver(
            self, selector: #selector(onScreenLocked),
            name: NSNotification.Name("com.apple.screenIsLocked"), object: nil
        )
        dnc.addObserver(
            self, selector: #selector(onScreenUnlocked),
            name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil
        )
        if Self.isLoginWindowOrLockedSession() {
            screenLocked = true
            setSecure(true)
            showLockPill()
            updateSessionUnlockTimer()
        } else {
            if focus.launch(auto: autoEnabled, trusted: AXIsProcessTrusted(),
                            arguments: CommandLine.arguments, external: externalConnected) == .show {
                showPanel()
            }
            checkFocus()
        }
        NSLog("[EldenKeyboard] v%@ Kernel Virtual HID + LockScreen (level=1500, KernelHID=%d, locked=%d)",
              kEldenKeyboardVersion,
              KernelHidBridge.shared.isConnected ? 1 : 0, screenLocked ? 1 : 0)
    }

    private func buildLockPill() {
        let screen = NSScreen.main ?? NSScreen.screens.first!
        let w: CGFloat = 82
        let h: CGFloat = 36
        let origin = NSPoint(x: screen.frame.maxX - w - 24, y: screen.frame.minY + 24)
        let p = FloatingKeyboardPanel(
            contentRect: NSRect(origin: origin, size: NSSize(width: w, height: h)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.canBecomeVisibleWithoutLogin = true
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow)) + 1)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let view = LockTriggerPillView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        view.onTap = { [weak self] in
            guard let self else { return }
            self.lockPanel.manualTap()
            self.togglePanel()
        }
        p.contentView = view
        lockPillPanel = p
    }

    private func showLockPill() {
        guard let p = lockPillPanel else { return }
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            p.setFrameOrigin(NSPoint(x: screen.frame.maxX - p.frame.width - 24, y: screen.frame.minY + 24))
        }
        p.orderFrontRegardless()
    }

    private func setSecure(_ value:Bool) {
        guard model.secure != value else { return }
        shortcutPress.stop()
        let wasNine = model.usesNineSize
        model.secure = value
        model.panel = ""
        canvas.switchPage()
        if model.usesNineSize != wasNine { fitPanel(animate: false) }
    }

    @objc private func onScreenLocked() {
        canvas.sound.stop()
        resetFocus()
        screenLocked = true
        settings?.orderOut(nil)
        setSecure(true)
        showLockPill()
        // The lock-screen pill remains available for manual input.
        refreshKeyboards()
        if lockPanel.lock(external: externalConnected, visible: panel.isVisible) {
            showPanel()
        }
        updateSessionUnlockTimer()
    }

    @objc private func onScreenUnlocked() {
        screenLocked = false
        updateSessionUnlockTimer()
        setSecure(false)
        lockPillPanel?.orderOut(nil)
        if lockPanel.unlock() {
            hidePanel()
        }
        let allowed = AXIsProcessTrusted()
        trusted = allowed
        headerBar.refreshTrustState()
        updateIcon()
        checkFocus()
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeMoreMonitors()
        shortcutPress.stop()
        if model.previewText != nil { return }
        cancelClickFollowUp(clearRetap: true)
        if let monitor = clickMonitor {
            NSEvent.removeMonitor(monitor)
            clickMonitor = nil
        }
        sessionUnlockTimer?.invalidate()
        sessionUnlockTimer = nil
        IOHIDManagerUnscheduleFromRunLoop(keyboards, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        focusTimer?.invalidate()
        canvas.cleanup()
    }

    private func buildPanel() {
        let screen = NSScreen.main ?? NSScreen.screens.first!
        let sz = preferredSize(for: screen)
        let origin = NSPoint(
            x: screen.visibleFrame.midX - sz.width / 2,
            y: screen.visibleFrame.minY + 14
        )
        let p = FloatingKeyboardPanel(
            contentRect: NSRect(origin: origin, size: sz),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.canBecomeVisibleWithoutLogin = model.previewText == nil
        p.level = model.previewText == nil ? NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow))) : .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let container: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: sz))
            glass.cornerRadius = 18
            glass.autoresizingMask = [.width, .height]
            container = glass
        } else {
            let vfx = NSVisualEffectView(frame: NSRect(origin: .zero, size: sz))
            vfx.material = .hudWindow
            vfx.blendingMode = .behindWindow
            vfx.state = .active
            vfx.wantsLayer = true
            vfx.layer?.cornerRadius = 18
            vfx.layer?.masksToBounds = true
            vfx.autoresizingMask = [.width, .height]
            container = vfx
        }

        let preview = model.previewText != nil
        let resultH = previewHeight
        let headerH: CGFloat = 44
        let keyHeight = sz.height - headerH - resultH
        let hb = HeaderBarView(
            frame: NSRect(x: 0, y: keyHeight, width: sz.width, height: headerH), model: model)
        hb.autoresizingMask = [.width, .minYMargin]
        model.updatePageSize(for: sz.width)
        hb.setSizeTitle(sizeTitle)
        let saveSize: (CGSize) -> Void = { [weak self] size in
            guard let self else { return }
            self.layoutAnchor = nil
            var sizing = self.sizing
            sizing.custom = CGSize(width: size.width, height: size.height - resultH)
            sizing.usingCustom = true
            self.sizing = sizing
        }
        let cv = FullKeyboardCanvasView(frame: NSRect(x: 0, y: 0, width: sz.width, height: keyHeight), preview: preview)
        cv.autoresizingMask = [.width, .height]
        cv.model = model
        if preview { cv.switchPage() } else { cv.inputSourceChanged() }
        cv.sound.enabled = model.prefs.sounds
        cv.hapticEnabled = model.prefs.haptics
        let names = [
            "bs": "⌫", "del": "⌦", "esc": "Esc", "space": "Space", "ret": "Return", "tab": "Tab", "up": "↑",
            "down": "↓", "left": "←", "right": "→",
        ]
        model.keys = ["Home": CGKeyCode(kVK_Home), "End": CGKeyCode(kVK_End),
                      "Page Up": CGKeyCode(kVK_PageUp), "Page Down": CGKeyCode(kVK_PageDown)]
        for key in FullMacLayout.rows.flatMap({ $0 }) {
            if case .vk(let code) = key.action {
                let name = names[key.id] ?? key.label.uppercased()
                if !name.isEmpty { model.keys[name] = code }
            }
            if let code = key.fnVk, let name = key.subLabel { model.keys[name] = code }
        }
        cv.external = { [weak self] id in
            switch id {
            case "添加快捷键", "配置快捷键":
                self?.model.settingsTab = 4
                self?.openSettings()
                if id == "添加快捷键" { self?.model.editing = Shortcut() }
            case "输入名称": self?.togglePanel()
            case "结束命名": self?.hidePanel()
            case "退出试打" where preview: NSApp.terminate(nil)
            case "收起": self?.dismissManually()
            case "设置": self?.openSettings()
            case "重启输入法": self?.restartKeyboard()
            case "授权": self?.openAccessibilitySettings()
            case "尺寸": self?.cycleSize()
            default: break
            }
        }
        model.changed = { [weak self, weak cv, weak hb] previous in
            guard let self, let cv else { return }
            let prefs = self.model.prefs
            if prefs.sounds != previous.sounds {
                cv.sound.enabled = prefs.sounds
                if prefs.sounds { cv.sound.playClick() }
            }
            if prefs.haptics != previous.haptics {
                cv.hapticEnabled = prefs.haptics
                if prefs.haptics { cv.previewHaptics() }
            }
            if prefs.auto != previous.auto {
                self.resetFocus()
                if prefs.auto && !self.screenLocked { self.hidePanel() }
                hb?.refreshTrustState()
                self.updateIcon()
            }
            if prefs.board != previous.board { self.model.panel = "" }
            let pageChanged = prefs.board != previous.board || prefs.numberRow != previous.numberRow
                || prefs.alternate != previous.alternate || prefs.traditional != previous.traditional
                || prefs.fuzzy != previous.fuzzy || prefs.glide != previous.glide
            if pageChanged {
                let onlyMoreToggle = prefs.board == previous.board && prefs.numberRow == previous.numberRow
                    && prefs.alternate == previous.alternate && prefs.fuzzy == previous.fuzzy
                    && (prefs.traditional != previous.traditional || prefs.glide != previous.glide)
                cv.switchPage(keepMore: onlyMoreToggle)
            }
            if !self.model.secure && prefs.usesNineSize != previous.usesNineSize {
                self.fitPanel(animate: true)
            }
            if self.morePanel?.isVisible == true {
                self.positionMorePanel()
            }
        }
        loadLexicon(for: cv)

        let content = KeyboardContentView(frame: NSRect(origin: .zero, size: sz))
        content.nine = model.usesNineSize
        content.autoresizingMask = [.width, .height]
        content.addSubview(hb)
        content.addSubview(cv)
        let pad = NSHostingView(rootView: ShortcutPad(model: model))
        pad.sizingOptions = []
        pad.frame = cv.frame
        pad.autoresizingMask = [.width, .height]
        pad.isHidden = true
        content.addSubview(pad)
        model.showPad = { [weak self, weak pad, weak cv] visible in
            if visible, self?.model.strip == .more { self?.model.strip = .normal }
            self?.shortcutPress.stop()
            self?.model.shortcutNotice = nil
            cv?.isHidden = visible
            pad?.isHidden = !visible
        }
        model.showMore = { [weak self] visible in
            self?.setMoreMenuVisible(visible)
        }
        model.shortcutDown = { [weak self] in self?.runShortcut($0, owner: $1) }
        if preview {
            let result = NSHostingView(rootView: PreviewResult(model: model))
            result.frame = NSRect(x: 0, y: hb.frame.maxY, width: sz.width, height: resultH)
            result.autoresizingMask = [.width, .minYMargin]
            content.addSubview(result)
        }
        for corner in KeyboardGeometry.Corner.allCases {
            let view = KeyboardGrip(frame: NSRect(x: corner.left ? 0 : sz.width - 26,
                                                  y: corner.top ? sz.height - 26 : 0, width: 26, height: 26))
            view.corner = corner
            view.nine = model.usesNineSize
            view.previewHeight = resultH
            view.toolTip = "拖动调整键盘大小"
            view.autoresizingMask = [corner.left ? .maxXMargin : .minXMargin,
                                     corner.top ? .minYMargin : .maxYMargin]
            view.onBegin = { [weak self] in self?.cancelHeaderDrag() }
            view.onResize = saveSize
            corners.append(view)
            content.addSubview(view)
        }
        if #available(macOS 26.0, *), let glass = container as? NSGlassEffectView {
            glass.contentView = content
        } else {
            container.addSubview(content)
        }
        p.contentView = container

        self.panel = p
        self.headerBar = hb
        self.canvas = cv

        p.onSendEvent = { [weak self] event in
            self?.handlePanelEvent(event) ?? false
        }
        hb.onDirectTouchBegan = { [weak self] winPoint, screenPoint in
            self?.handleHeaderDirectTouchBegan(windowPoint: winPoint, screenPoint: screenPoint) ?? false
        }
        hb.onDirectTouchMoved = { [weak self] screenPoint in
            self?.handleHeaderDirectTouchMoved(screenPoint: screenPoint)
        }
        hb.onDirectTouchEnded = { [weak self] cancelled in
            self?.handleHeaderDirectTouchEnded(cancelled: cancelled)
        }

        let more = FloatingKeyboardPanel(
            contentRect: NSRect(x: 0, y: 0, width: 288, height: 140),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        more.isOpaque = false
        more.backgroundColor = .clear
        more.hasShadow = true
        more.isFloatingPanel = true
        more.hidesOnDeactivate = false
        more.canBecomeVisibleWithoutLogin = !preview
        more.level = NSWindow.Level(rawValue: p.level.rawValue + 1)
        more.collectionBehavior = p.collectionBehavior
        let moreHost = NSHostingView(rootView: MoreToolsPopoverView(model: model) { [weak self] in
            self?.closeMoreMenu()
        })
        moreHost.sizingOptions = []
        moreHost.frame = more.contentRect(forFrameRect: more.frame)
        moreHost.autoresizingMask = [.width, .height]
        more.contentView = moreHost
        morePanel = more

        let handle = FloatingKeyboardPanel(contentRect: grip.bounds, styleMask: [.borderless, .nonactivatingPanel],
                                           backing: .buffered, defer: false)
        handle.isOpaque = false
        handle.backgroundColor = .clear
        handle.hasShadow = false
        handle.isFloatingPanel = true
        handle.hidesOnDeactivate = false
        handle.canBecomeVisibleWithoutLogin = !preview
        handle.level = p.level
        handle.collectionBehavior = p.collectionBehavior
        handle.contentView = grip
        gripPanel = handle
        grip.onBegin = { [weak self] in self?.cancelHeaderDrag() }
        grip.onRelease = { [weak self] in
            self?.layoutAnchor = nil
            self?.positionGrip()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(refit),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(panelGeometryChanged), name: name, object: p)
        }
    }

    private func headerDragLimit() -> CGRect? {
        guard let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first else { return nil }
        return screen.visibleFrame.insetBy(dx: 8, dy: 8)
    }

    private func isPointInHeader(_ windowPoint: NSPoint) -> Bool {
        guard let hit = panel.contentView?.hitTest(windowPoint) else { return false }
        return hit.isDescendant(of: headerBar)
    }

    private func cancelHostedHeaderPointer() {
        let offscreen = NSPoint(x: -10_000, y: -10_000)
        let now = ProcessInfo.processInfo.systemUptime
        let number = panel.windowNumber
        if let drag = NSEvent.mouseEvent(
            with: .leftMouseDragged, location: offscreen, modifierFlags: [],
            timestamp: now, windowNumber: number, context: nil,
            eventNumber: lastMouseEventNumber, clickCount: 1, pressure: 1
        ) {
            panel.sendSyntheticEvent(drag)
        }
        if let up = NSEvent.mouseEvent(
            with: .leftMouseUp, location: offscreen, modifierFlags: [],
            timestamp: now, windowNumber: number, context: nil,
            eventNumber: lastMouseEventNumber, clickCount: 1, pressure: 0
        ) {
            panel.sendSyntheticEvent(up)
        }
    }

    private func beginHeaderDragEffects(cancelHostedPointer: Bool) {
        shortcutPress.stop()
        if model.strip == .more { model.strip = .normal }
        if cancelHostedPointer {
            cancelHostedHeaderPointer()
        }
    }

    private func applyHeaderDragOrigin(_ origin: CGPoint) {
        if panel.frame.origin != origin {
            panel.setFrameOrigin(origin)
        }
    }

    private func finishHeaderDragEffects() {
        layoutAnchor = nil
        positionGrip()
    }

    private func cancelHeaderDrag() {
        headerDrag.reset()
        headerBar?.resetDirectTouch()
    }

    private func handleHeaderDirectTouchBegan(windowPoint: NSPoint, screenPoint: CGPoint) -> Bool {
        guard !grip.dragging, !corners.contains(where: { $0.dragging }),
              isPointInHeader(windowPoint), let limit = headerDragLimit() else { return false }
        return headerDrag.directTouchBegan(
            at: screenPoint,
            frame: panel.frame,
            limit: limit,
            now: CACurrentMediaTime(),
            mouseButtonPressed: (NSEvent.pressedMouseButtons & 1) != 0
        )
    }

    private func handleHeaderDirectTouchMoved(screenPoint: CGPoint) {
        switch headerDrag.directTouchMoved(
            to: screenPoint, now: CACurrentMediaTime(), holdEngaged: shortcutPress.isEngaged
        ) {
        case .none:
            break
        case .beginDrag(let origin, let cancelSyntheticMouse):
            beginHeaderDragEffects(cancelHostedPointer: cancelSyntheticMouse)
            applyHeaderDragOrigin(origin)
        case .moveDrag(let origin):
            applyHeaderDragOrigin(origin)
        }
    }

    private func handleHeaderDirectTouchEnded(cancelled: Bool) {
        if headerDrag.directTouchEnded(cancelled: cancelled, now: CACurrentMediaTime()) == .dragged {
            finishHeaderDragEffects()
        }
    }

    private func handlePanelEvent(_ event: NSEvent) -> Bool {
        guard !grip.dragging, !corners.contains(where: { $0.dragging }) else { return false }
        let now = CACurrentMediaTime()
        switch event.type {
        case .leftMouseDown:
            lastMouseEventNumber = event.eventNumber
            let limit = headerDragLimit()
            let inHeader = limit != nil && isPointInHeader(event.locationInWindow)
            let action = headerDrag.mouseDown(
                inHeader: inHeader,
                at: NSEvent.mouseLocation,
                frame: panel.frame,
                limit: limit ?? .zero,
                now: now
            )
            return action == .consume
        case .leftMouseDragged:
            switch headerDrag.mouseDragged(
                to: NSEvent.mouseLocation, now: now, holdEngaged: shortcutPress.isEngaged
            ) {
            case .forward:
                return false
            case .consume:
                return true
            case .beginDrag(let origin):
                beginHeaderDragEffects(cancelHostedPointer: true)
                applyHeaderDragOrigin(origin)
                return true
            case .moveDrag(let origin):
                applyHeaderDragOrigin(origin)
                return true
            }
        case .leftMouseUp:
            switch headerDrag.mouseUp(now: now) {
            case .forward:
                return false
            case .consume:
                return true
            case .endDrag:
                finishHeaderDragEffects()
                return true
            }
        default:
            return false
        }
    }

    private func closeMoreMenu() {
        if model.strip == .more { model.strip = .normal }
    }

    private func removeMoreMonitors() {
        if let m = moreGlobalMonitor {
            NSEvent.removeMonitor(m)
            moreGlobalMonitor = nil
        }
        if let m = moreLocalMonitor {
            NSEvent.removeMonitor(m)
            moreLocalMonitor = nil
        }
    }

    private func positionMorePanel() {
        guard let morePanel, let screen = panel.screen ?? NSScreen.main else { return }
        let limit = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let sections = model.moreMenuSections()
        let size = MoreMenuSections.panelSize(
            for: sections, keyboardWidth: panel.frame.width, availableSize: limit.size
        )
        let anchor = headerBar.moreButtonScreenRect()
        let frame = KeyboardGeometry.morePanelFrame(
            size: size, anchor: anchor, keyboard: panel.frame, in: limit
        )
        if morePanel.frame != frame {
            morePanel.setFrame(frame, display: true)
        }
    }

    private func setMoreMenuVisible(_ visible: Bool) {
        guard let morePanel else { return }
        if !visible {
            let wasShown = morePanel.isVisible || morePanel.parent != nil
            removeMoreMonitors()
            if morePanel.parent != nil { panel.removeChildWindow(morePanel) }
            morePanel.orderOut(nil)
            if wasShown { shortcutPress.stop() }
            return
        }
        guard panel.isVisible, model.showsMoreButton, !headerDrag.isDragging else {
            if model.strip == .more { model.strip = .normal }
            return
        }
        positionMorePanel()
        if morePanel.parent == nil { panel.addChildWindow(morePanel, ordered: .above) }
        morePanel.orderFrontRegardless()
        removeMoreMonitors()
        moreGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.closeMoreMenu()
            }
        }
        moreLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            if event.window === self.morePanel {
                return event
            }
            if event.window === self.panel,
               self.isPointInHeader(event.locationInWindow),
               self.headerBar.isInMoreButton(event.locationInWindow) {
                return event
            }
            self.closeMoreMenu()
            return event
        }
    }

    @objc private func panelGeometryChanged() {
        positionGrip()
        if morePanel?.isVisible == true { positionMorePanel() }
    }

    @objc private func positionGrip() {
        guard !grip.dragging, let screen = panel.screen ?? NSScreen.main else { return }
        let frame = KeyboardGeometry.gripFrame(for: panel.frame, in: screen.visibleFrame)
        if gripPanel.frame != frame { gripPanel.setFrame(frame, display: false) }
    }

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = item.button {
            btn.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "EldenKeyboard")
            btn.image?.isTemplate = true
            btn.target = self
            btn.action = #selector(statusClicked(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
            btn.toolTip = "EldenKeyboard（左键显隐 / 右键菜单）"
        }
        statusItem = item
    }

    private func updateIcon() {
        guard let btn = statusItem?.button else { return }
        let needsTrust = autoEnabled && !trusted && !panel.isVisible
        btn.toolTip = needsTrust
            ? "EldenKeyboard（辅助功能未授权，右键打开授权页）"
            : (panel.isVisible ? "收起键盘" : "显示键盘")
        let name = panel.isVisible
            ? "keyboard.chevron.compact.down"
            : (needsTrust ? "keyboard.badge.exclamationmark" : "keyboard")
        btn.image = NSImage(systemSymbolName: name, accessibilityDescription: "EldenKeyboard")
        btn.image?.isTemplate = true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !screenLocked && !panel.isVisible { showPanel() }
        return false
    }

    @objc private func refit() {
        cancelHeaderDrag()
        layoutAnchor = nil
        fitPanel(animate: false)
    }

    private func fitPanel(animate: Bool) {
        guard let panel, let screen = panel.screen ?? NSScreen.main else { return }
        (canvas.superview as? KeyboardContentView)?.nine = model.usesNineSize
        for corner in corners { corner.nine = model.usesNineSize }
        headerBar.setSizeTitle(sizeTitle)
        // Keep the unclamped anchor until the user moves or resizes the panel.
        // A wider layout touching the display edge must not shift the next narrow one.
        let anchor = layoutAnchor ?? CGPoint(x: panel.frame.midX, y: panel.frame.minY)
        layoutAnchor = anchor
        let frame = KeyboardGeometry.frame(size: preferredSize(for: screen), bottomCenter: anchor,
                                           in: screen.visibleFrame.insetBy(dx: 8, dy: 8))
        if panel.frame != frame {
            let motion = animate && panel.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            panel.setFrame(frame, display: true, animate: motion)
        }
        positionGrip()
        if morePanel?.isVisible == true { positionMorePanel() }
        if screenLocked { showLockPill() }
    }

    private func showPanel() {
        cancelClickFollowUp(clearRetap: true)
        refit()
        if model.previewText == nil {
            canvas.inputSourceChanged()
            headerBar.refreshTrustState()
        }
        panel.orderFrontRegardless()
        positionGrip()
        if gripPanel.parent == nil { panel.addChildWindow(gripPanel, ordered: .above) }
        gripPanel.orderFrontRegardless()
        updateIcon()
        if model.previewText == nil && !CGPreflightPostEventAccess() && trustPollTimer == nil {
            trustPollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] t in
                Task { @MainActor [weak self] in
                    guard let self else { t.invalidate(); return }
                    self.headerBar.refreshTrustState()
                    if CGPreflightPostEventAccess() {
                        t.invalidate()
                        self.trustPollTimer = nil
                    }
                }
            }
        }
    }

    private func hidePanel() {
        cancelHeaderDrag()
        if model.strip != .normal { model.strip = .normal }
        setMoreMenuVisible(false)
        shortcutPress.stop()
        lockPanel.hide()
        trustPollTimer?.invalidate()
        trustPollTimer = nil
        canvas.cleanup()
        grip.end()
        for corner in corners where corner.dragging { corner.end() }
        if gripPanel.parent != nil { panel.removeChildWindow(gripPanel) }
        gripPanel.orderOut(nil)
        panel.orderOut(nil)
        updateIcon()
    }

    private func togglePanel() {
        if panel.isVisible { dismissManually() } else { showPanel() }
    }

    private func cycleSize() {
        sizing.cycle()
        fitPanel(animate: true)
    }

    private func openAccessibilitySettings() {
        hidePanel()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        let ev = NSApp.currentEvent
        if ev?.type == .rightMouseUp || (ev?.modifierFlags.contains(.control) == true) {
            let menu = NSMenu()
            let t = NSMenuItem(title: panel.isVisible ? "隐藏键盘" : "显示键盘", action: #selector(menuToggle), keyEquivalent: "")
            t.target = self; menu.addItem(t)

            let s = NSMenuItem(title: "切换尺寸（\(sizeTitle)）", action: #selector(menuSize), keyEquivalent: "")
            s.target = self; menu.addItem(s)

            let preferences = NSMenuItem(title:"键盘设置…",action:#selector(openSettings),keyEquivalent:",")
            preferences.target = self
            menu.addItem(preferences)
            let auto = NSMenuItem(title: "输入时自动显示", action: #selector(menuAuto), keyEquivalent: "")
            auto.target = self
            auto.state = autoEnabled ? .on : .off
            menu.addItem(auto)
            if autoEnabled || !KernelHidBridge.shared.isConnected {
                let ax = NSMenuItem(title: AXIsProcessTrusted() ? "辅助功能已授权" : "打开辅助功能授权页…", action: #selector(menuAX), keyEquivalent: "")
                ax.target = self; ax.isEnabled = !AXIsProcessTrusted(); menu.addItem(ax)
            }

            menu.addItem(.separator())
            let q = NSMenuItem(title: "退出触控键盘", action: #selector(menuQuit), keyEquivalent: "q")
            q.target = self; menu.addItem(q)

            statusItem?.menu = menu
            sender.performClick(nil)
            statusItem?.menu = nil
        } else {
            togglePanel()
        }
    }

    @objc private func menuToggle() { togglePanel() }
    @objc private func menuSize()   { cycleSize(); if !panel.isVisible { showPanel() } }
    @objc private func menuAX()     { openAccessibilitySettings() }
    @objc private func menuQuit()   { NSApp.terminate(nil) }
}
