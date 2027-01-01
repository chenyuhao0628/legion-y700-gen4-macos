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
    case chin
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
    private var clickFormat: AVAudioFormat?
    private var customSoundURL: URL?

    func setCustomSoundURL(_ url: URL?) {
        guard url != customSoundURL else { return }
        customSoundURL = url
        stop()
    }

    private func loadCustomBuffer(from url: URL) -> (AVAudioPCMBuffer, AVAudioFormat)? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let maxFrames = AVAudioFrameCount(max(1, format.sampleRate * 0.5))
        let count = AVAudioFrameCount(min(Int64(maxFrames), max(0, file.length)))
        guard count > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else { return nil }
        do {
            try file.read(into: buf, frameCount: count)
            return buf.frameLength > 0 ? (buf, format) : nil
        } catch {
            return nil
        }
    }

    private func start() -> Bool {
        if engine?.isRunning == true { return true }
        let eng = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let loadedCustom = customSoundURL.flatMap { loadCustomBuffer(from: $0) }
        let buffer: AVAudioPCMBuffer
        let format: AVAudioFormat
        if let loadedCustom {
            buffer = loadedCustom.0
            format = loadedCustom.1
        } else {
            let rate = 48000.0
            let frames = AVAudioFrameCount(rate * 0.039)
            guard let synthFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2),
                  let synthBuf = AVAudioPCMBuffer(pcmFormat: synthFormat, frameCapacity: frames),
                  let channels = synthBuf.floatChannelData else { return false }
            synthBuf.frameLength = frames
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
            buffer = synthBuf
            format = synthFormat
        }
        eng.attach(node)
        eng.connect(node, to: eng.mainMixerNode, format: format)
        eng.prepare()
        do { try eng.start() } catch {
            NSLog("[EldenKeyboard] Audio start failed (%ld)", (error as NSError).code)
            return false
        }
        engine = eng
        player = node
        click = buffer
        clickFormat = format
        return true
    }

    func stop() {
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        click = nil
        clickFormat = nil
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

    // Only use a physical key when the active layout can produce this mark.
    func typeMark(_ value: String) -> Bool {
        let source = InputSourceHelper.current()
        let mode = source.mode
        guard mode == .pinyin || (mode == .english && TypingMode.usesUSKeys(source.id)) else { return false }
        let plain = [",":kVK_ANSI_Comma, ".":kVK_ANSI_Period, "/":kVK_ANSI_Slash,
                     ";":kVK_ANSI_Semicolon, "'":kVK_ANSI_Quote, "[":kVK_ANSI_LeftBracket,
                     "]":kVK_ANSI_RightBracket, "\\":kVK_ANSI_Backslash, "-":kVK_ANSI_Minus,
                     "=":kVK_ANSI_Equal, "\u{60}":kVK_ANSI_Grave]
        let shifted = ["!":kVK_ANSI_1, "@":kVK_ANSI_2, "#":kVK_ANSI_3, "$":kVK_ANSI_4,
                       "%":kVK_ANSI_5, "^":kVK_ANSI_6, "&":kVK_ANSI_7, "*":kVK_ANSI_8,
                       "(":kVK_ANSI_9, ")":kVK_ANSI_0, "_":kVK_ANSI_Minus, "+":kVK_ANSI_Equal,
                       "{":kVK_ANSI_LeftBracket, "}":kVK_ANSI_RightBracket, "|":kVK_ANSI_Backslash,
                       ":":kVK_ANSI_Semicolon, "\"":kVK_ANSI_Quote, "<":kVK_ANSI_Comma,
                       ">":kVK_ANSI_Period, "?":kVK_ANSI_Slash, "~":kVK_ANSI_Grave]
        let chinese = ["，":",","。":".","？":"?","！":"!","、":"\\","：":":","；":";",
                       "（":"(","）":")","《":"<","》":">","【":"[","】":"]","……":"^","——":"_"]
        let mark = mode == .pinyin ? chinese[value] : (mode == .english ? value : nil)
        guard let mark, let code = plain[mark] ?? shifted[mark],
              let usage = KernelHidBridge.hidUsage(from: CGKeyCode(code)) else { return false }
        let mods = KernelHidBridge.hidModifiers(from: shifted[mark] == nil ? [] : .maskShift)
        return queue.sync { KernelHidBridge.shared.sendKeyTap(mods: mods, usage: usage) }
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

    /// Tablet-centered 6-row layout (opt-in via FullKeyboardStyle.centered).
    static let centeredRows: [[KeyDef]] = {
        func adjust(_ row: [KeyDef], widths: [String: CGFloat]) -> [KeyDef] {
            row.map { k in
                guard let w = widths[k.id] else { return k }
                return KeyDef(
                    k.id, k.label, shift: k.shiftLabel, hold: k.hold, sub: k.subLabel,
                    fnVk: k.fnVk, symbol: k.sfSymbol, activeSymbol: k.activeSfSymbol,
                    w: w, action: k.action, style: k.style, repeat: k.repeatable
                )
            }
        }
        return [
            rows[0],
            adjust(rows[1], widths: ["grave": 1.35, "minus": 0.90, "equal": 0.90, "bs": 1.55]),
            adjust(rows[2], widths: ["tab": 1.85, "lb": 0.92, "rb": 0.92, "bsl": 1.01]),
            adjust(rows[3], widths: ["caps": 2.15, "semi": 0.92, "quot": 0.92, "ret": 1.71]),
            adjust(rows[4], widths: ["lshift": 2.50, "comma": 0.95, "dot": 0.95, "slash": 0.95, "rshift": 2.35]),
            adjust(rows[5], widths: [
                "globe": 1.25, "lctrl": 1.10, "lopt": 1.10, "lcmd": 1.30,
                "space": 5.00, "rcmd": 1.10, "ropt": 1.00,
                "left": 0.95, "up": 0.95, "down": 0.0, "right": 0.95,
            ]),
        ]
    }()
}

// MARK: - Non-Activating Floating Panel & Vector Callout Overlay

private final class FloatingKeyboardPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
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
    let origin: String
    let canPageSymbols: Bool
    var path = [CGPoint]()
    var startSize: CGSize = .zero
    var gliding = false, scrubbing = false, symbolPaging = false
    var steps = 0
    var chordUsed: Bool = false
    var didAutoRepeat: Bool = false
    var holdTimer: Timer?
    var holdReady = false
    var holdShortcutOwner: UUID?
    var repeatTickTimer: Timer?

    init(token: Int, key: KeyDef?, rect: CGRect) {
        self.token = token
        origin = key?.id ?? "symbol-area"
        if let key, case .text = key.action {
            canPageSymbols = true
        } else {
            canPageSymbols = ["symbol-area", "标点页码", "标点滑动"].contains(origin)
        }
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
private final class RightKeyboardView: NSView {
    weak var owner: FullKeyboardCanvasView?
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard let owner else { return }
        let offset = owner.rightOffset
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.cgContext.translateBy(x: -offset.x, y: -offset.y)
        owner.drawKeys(dirtyRect.offsetBy(dx: offset.x, dy: offset.y))
        NSGraphicsContext.restoreGraphicsState()
    }
    override func mouseDown(with event: NSEvent) { owner?.mouseDown(with: event) }
    override func mouseDragged(with event: NSEvent) { owner?.mouseDragged(with: event) }
    override func mouseUp(with event: NSEvent) { owner?.mouseUp(with: event) }
}

@MainActor
private final class FullKeyboardCanvasView: NSView {
    // Only input state and key coordinates are shared. Each view is one wing wide.
    weak var rightView: RightKeyboardView?
    private(set) var rightOffset = CGPoint.zero
    private let rightTrail = CAShapeLayer()
    func attachRight(_ view: RightKeyboardView) {
        rightView = view
        view.owner = self
        view.wantsLayer = true
        view.allowedTouchTypes = [.direct]
        installInput(view, trail: rightTrail)
    }
    func updateWings(left: CGRect, right: CGRect) {
        // Both canvases are flipped and have the same header height. Use the left top as origin.
        rightOffset = CGPoint(x: right.minX - left.minX, y: left.maxY - right.maxY)
        recomputeRects()
        redraw()
    }
    func redraw() {
        needsDisplay = true
        rightView?.needsDisplay = true
    }
    private func sharedPoint(_ point: CGPoint, in view: NSView) -> CGPoint {
        guard view === rightView else { return point }
        return CGPoint(x: point.x + rightOffset.x, y: point.y + rightOffset.y)
    }
    private func mousePoint(_ event:NSEvent) -> CGPoint {
        let view: NSView = event.window === rightView?.window ? (rightView as NSView? ?? self) : self
        return sharedPoint(view.convert(event.locationInWindow, from:nil), in:view)
    }
    var model: KeyboardState! {
        didSet {
            activeTheme = model.activeTheme.spec
            sound.setCustomSoundURL(model.activeTheme.soundURL)
            model.action = { [weak self] in self?.performTool($0) }
            model.pick = { [weak self] in self?.choose($0) }
            model.filterSpelling = { [weak self] in self?.refreshChoices(spelling: $0) }
        }
    }
    var activeTheme: KeyboardThemeSpec = KeyboardThemeSpec.builtinThemes[0]
    var lexicon:Lexicon?
    var external:((String)->Void)?
    private var group = 0, selecting = false
    private var symbolPage = 0
    private var imeRequestGen: UInt64 = 0
    private var symbolExtra: Int? = nil
    private var showingSymbols: Bool { model.board == .symbols && model.panel.isEmpty }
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
        didSet { redraw() }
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
                    self.redraw()
                }
            }
        }
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let sysCaps = event.modifierFlags.contains(.capsLock)
            if let self, self.capsTracker.syncSystemCapsLock(sysCaps) {
                self.redraw()
            }
            return event
        }

        installInput(self, trail: trail)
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
        // Preserve an in-flight bottom-bar voice hold while switching input source to Doubao.
        if activeSlots.values.contains(where: { slot in
            guard let ownerID = slot.holdShortcutOwner else { return false }
            return model.shortcutPress.owner == .gesture(ownerID) && model.shortcutPress.id == Shortcut.voice.id
        }) {
            redraw()
            return
        }
        switchPage()
    }

    private func cycleSource() {
        guard model.previewText == nil else { return }
        InputSourceHelper.cycleInputSource()
        inputSourceChanged()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            self.inputSourceChanged()
            self.external?("输入源提示")
        }
    }

    override func layout() {
        super.layout()
        recomputeRects()
    }

    private func installInput(_ view: NSView, trail: CAShapeLayer) {
        trail.frame = view.bounds
        trail.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        trail.zPosition = 1
        trail.lineWidth = 5
        trail.lineCap = .round
        trail.lineJoin = .round
        trail.strokeColor = NSColor.controlAccentColor.withAlphaComponent(0.68).cgColor
        trail.fillColor = nil
        view.layer?.addSublayer(trail)
        let gr = DirectMultiTouchGR()
        gr.onTouchesBegan = { [weak self] ts, v in
            guard let self else { return }
            self.lastDirectTouchTime = CACurrentMediaTime()
            if self.activeSlots[-1] != nil { self.pointerUp(token: -1,point: .zero,cancelled: true) }
            for t in ts {
                self.nextContact &+= 1
                let tok = self.nextContact
                self.contacts[tok] = t.identity
                self.pointerDown(token: tok, point: self.sharedPoint(t.location(in: v), in: v))
            }
        }
        gr.onTouchesMoved = { [weak self] ts, v in
            guard let self else { return }
            self.lastDirectTouchTime = CACurrentMediaTime()
            for t in ts {
                guard let tok = self.contactID(t) else { continue }
                self.pointerMoved(token: tok, point: self.sharedPoint(t.location(in: v), in: v))
            }
        }
        gr.onTouchesEnded = { [weak self] ts, v, cancelled in
            guard let self else { return }
            self.lastDirectTouchTime = CACurrentMediaTime()
            for t in ts {
                guard let tok = self.contactID(t) else { continue }
                self.contacts.removeValue(forKey: tok)
                self.pointerUp(token: tok, point: self.sharedPoint(t.location(in: v), in: v), cancelled: cancelled)
            }
        }
        view.addGestureRecognizer(gr)

    }

    func recomputeRects() {
        keyRects.removeAll(keepingCapacity: true)
        guard model != nil else { return }
        guard let other = rightView?.bounds else {
            layoutSinglePanel()
            return
        }
        if model.showsNumberPad {
            // Fit two operator/digit columns on the left and three on the right.
            let cells = NumberPadLayout(in: CGRect(x:0,y:0,width:bounds.width*2,height:bounds.height)).cells
            let middle = cells.first { $0.key == .digit(2) }!.rect.minX - 2.5
            keyRects = cells.map { cell in
                let r = cell.rect
                let right = r.midX > middle
                let scale = (right ? other.width : bounds.width) / (right ? 2*bounds.width-middle : middle)
                let sy = right ? other.height / max(1,bounds.height) : 1
                let x = (r.minX - (right ? middle : 0))*scale + (right ? rightOffset.x : 0)
                return (cell.key.definition, CGRect(x:x,y:r.minY*sy + (right ? rightOffset.y : 0),width:r.width*scale,height:r.height*sy))
            }
            return
        }
        if layoutRows.isEmpty { layoutRows = rows() }
        let rows = layoutRows
        let gap: CGFloat = 6
        for (r,row) in rows.enumerated() {
            let split = (row.count+1)/2
            for right in [false,true] {
                let keys = right ? row[split...] : row[..<split]
                guard !keys.isEmpty else {continue}
                let total = keys.reduce(CGFloat.zero){$0+$1.weight}
                let area = right ? other : bounds
                let rh = floor((area.height - gap * CGFloat(rows.count+1))/CGFloat(rows.count))
                let width = area.width - gap * CGFloat(keys.count+1)
                let y = gap + CGFloat(r)*(rh+gap) + (right ? rightOffset.y : 0)
                var x = (right ? rightOffset.x : 0)+gap
                for key in keys {
                    let w = width * key.weight/total
                    keyRects.append((key,CGRect(x:x.rounded(), y:y, width:(x+w).rounded()-x.rounded(), height:rh)))
                    x += w+gap
                }
            }
        }
    }

    private func layoutSinglePanel() {
        if model.showsNumberPad {
            keyRects = NumberPadLayout(in: bounds).cells.map { ($0.key.definition, $0.rect) }
            return
        }
        if showingSymbols && model.prefs.effectiveSymbolStyle == .sidebar {
            let compact = bounds.width < 500
            let padX: CGFloat = compact ? 6 : 10
            let padY: CGFloat = compact ? 6 : 8
            let gapX: CGFloat = compact ? 3 : 5
            let gapY: CGFloat = compact ? 4 : 5
            let tabGap: CGFloat = compact ? 2.5 : 3.5
            let sidebarW: CGFloat = compact ? 48 : 66
            let availW = max(120, bounds.width - padX * 2)
            let availH = max(80, bounds.height - padY * 2)

            let tabs = Self.symbolSidebarTabs
            let tabStep = (availH + tabGap) / CGFloat(tabs.count)
            for (i, tab) in tabs.enumerated() {
                let y0 = floor(CGFloat(i) * tabStep)
                let y1 = (i == tabs.count - 1) ? availH : floor(CGFloat(i + 1) * tabStep) - tabGap
                let isSelected = tab.extra != nil ? (symbolExtra == tab.extra) : (symbolExtra == nil && symbolPage == tab.page)
                let def = KeyDef("symtab-\(tab.title)", tab.title, action: .tool("symtab-\(tab.title)"),
                                 style: isSelected ? .accent : .function)
                keyRects.append((def, CGRect(x: padX, y: padY + y0, width: sidebarW, height: max(14, y1 - y0))))
            }

            let gridX = padX + sidebarW + gapX
            let gridW = max(60, availW - sidebarW - gapX)
            if let extraIdx = symbolExtra, Self.symbolExtraChips.indices.contains(extraIdx) {
                let chips = Self.symbolExtraChips[extraIdx]
                let rows = 4
                let footerH = max(34, min(44, floor(availH * 0.21)))
                let gridH = max(60, availH - footerH - gapY)
                let cols = 3
                let colStep = (gridW + gapX) / CGFloat(cols)
                let rowStep = (gridH + gapY) / CGFloat(rows)
                for (idx, item) in chips.enumerated() {
                    let r = idx / cols, c = idx % cols
                    let x0 = floor(CGFloat(c) * colStep)
                    let x1 = (c == cols - 1) ? gridW : floor(CGFloat(c + 1) * colStep) - gapX
                    let y0 = floor(CGFloat(r) * rowStep)
                    let y1 = (r == rows - 1) ? gridH : floor(CGFloat(r + 1) * rowStep) - gapY
                    keyRects.append((KeyDef("chip-\(idx)-\(item)", item, action: .text(item)),
                                     CGRect(x: gridX + x0, y: padY + y0, width: max(16, x1 - x0), height: max(16, y1 - y0))))
                }
                let backToSource = KeyDef("返回", "返回", action: .tool(model.symbolsFromDigits ? "123" : "ABC"), style: .function)
                var footer: [KeyDef] = [backToSource]
                if !model.symbolsFromDigits { footer.append(KeyDef("123", "123", action: .tool("123"), style: .function)) }
                footer.append(KeyDef("space", "空格", w: 2.4, action: .vk(CGKeyCode(kVK_Space)), style: .space, repeat: true))
                footer.append(KeyDef("bs", symbol: "delete.left", w: 1.2, action: .vk(CGKeyCode(kVK_Delete)), style: .function, repeat: true))
                footer.append(KeyDef("ret", symbol: "return", w: 1.3, action: .vk(CGKeyCode(kVK_Return)), style: .accent))
                let botY = padY + gridH + gapY
                let botH = max(24, padY + availH - botY)
                let totalW = footer.reduce(CGFloat(0)) { $0 + $1.weight }
                let usableW = gridW - gapX * CGFloat(footer.count - 1)
                var x = gridX
                for (kIdx, key) in footer.enumerated() {
                    let kw = (kIdx == footer.count - 1) ? max(16, gridX + gridW - x) : floor(usableW * (key.weight / totalW))
                    keyRects.append((key, CGRect(x: x, y: botY, width: kw, height: botH)))
                    x += kw + gapX
                }
                return
            }

            if layoutRows.isEmpty { layoutRows = rows() }
            let rows = layoutRows
            let usableH = availH - gapY * CGFloat(max(0, rows.count - 1))
            var y = padY
            for (rIdx, row) in rows.enumerated() {
                let rh = (rIdx == rows.count - 1)
                    ? max(16, padY + availH - y)
                    : floor(usableH / CGFloat(rows.count))
                let totalKeyW = row.reduce(CGFloat(0)) { $0 + $1.weight }
                let usableW = gridW - gapX * CGFloat(max(0, row.count - 1))
                var x = gridX
                for (kIdx, key) in row.enumerated() {
                    let kw = (kIdx == row.count - 1)
                        ? max(12, gridX + gridW - x)
                        : floor(usableW * (key.weight / totalKeyW))
                    keyRects.append((key, CGRect(x: x, y: y, width: kw, height: rh)))
                    x += kw + gapX
                }
                y += rh + gapY
            }
            return
        }
        if layoutRows.isEmpty { layoutRows = rows() }
        let rows = layoutRows
        if model.board == .touch && !model.prefs.split && model.panel.isEmpty
            && model.activeCustomLayout == nil && model.prefs.effectiveTouchStyle == .phone
        {
            let leftTools = model.prefs.enabledLeftChinIDs
            let rightTools = model.prefs.enabledRightChinIDs
            let frames = TouchKeyboardLayout.rowFrames(
                in: bounds, hasNumberRow: model.prefs.numberRow,
                leftChinHasGlobe: leftTools.first == "中/英",
                leftChinCount: leftTools.count,
                rightChinCount: rightTools.count
            )
            if frames.count == rows.count {
                for (row, rects) in zip(rows, frames) where row.count == rects.count {
                    for (key, rect) in zip(row, rects) {
                        keyRects.append((key, rect))
                    }
                }
                if !keyRects.isEmpty { return }
            }
        }
        let padX: CGFloat = 10
        let padY: CGFloat = 8
        let gapX: CGFloat = activeTheme.resolvedGapX
        let gapY: CGFloat = activeTheme.resolvedGapY
        let availW = max(100, bounds.width - padX * 2)
        let availH = max(80, bounds.height - padY * 2)

        let rowWeights: [CGFloat]
        if let customRW = model.activeCustomLayout?.rowWeights,
           customRW.count == rows.count,
           customRW.allSatisfy({ $0.isFinite && $0 > 0 }) {
            rowWeights = customRW.map { CGFloat($0) }
        } else if rows.count == 6 {
            rowWeights = [0.76, 1.0, 1.0, 1.0, 1.0, 1.05]
        } else if model.panel == "选择" && model.prefs.effectiveSelectionStyle == .icons && rows.count == 4 {
            rowWeights = [0.88, 1.0, 1.0, 1.0]
        } else {
            rowWeights = Array(repeating: 1, count: rows.count)
        }
        let totalRowW = rowWeights.reduce(0, +)
        let usableH = availH - gapY * CGFloat(rows.count - 1)

        let isTouchGrid = model.board == .touch && !model.prefs.split && model.panel.isEmpty && model.activeCustomLayout == nil
        let touchUnitW = floor((availW - gapX * 9) / 10)

        var y = padY
        for (rIdx, row) in rows.enumerated() {
            let rh = floor(usableH * (rowWeights[rIdx] / totalRowW))
            if isTouchGrid && row.count == 9 && row.allSatisfy({ $0.weight == 1.0 }) {
                let rowTotalW = touchUnitW * 9 + gapX * 8
                var x = padX + floor((availW - rowTotalW) / 2)
                for key in row {
                    keyRects.append((key, CGRect(x: x, y: y, width: touchUnitW, height: rh)))
                    x += touchUnitW + gapX
                }
            } else if isTouchGrid && row.count == 9 && row.first?.id == "lshift" && row.last?.id == "bs" {
                let lettersW = touchUnitW * 7 + gapX * 6
                let sideW = floor((availW - lettersW - gapX * 2) / 2)
                var x = padX
                for (kIdx, key) in row.enumerated() {
                    let kw: CGFloat
                    if kIdx == 0 {
                        kw = sideW
                    } else if kIdx == row.count - 1 {
                        kw = max(12, padX + availW - x)
                    } else {
                        kw = touchUnitW
                    }
                    keyRects.append((key, CGRect(x: x, y: y, width: kw, height: rh)))
                    x += kw + gapX
                }
            } else {
                let totalKeyW = row.reduce(0) { $0 + $1.weight }
                var x = padX
                let stackedArrows = model.board == .full && model.panel.isEmpty && model.activeCustomLayout == nil
                    && model.prefs.effectiveFullStyle == .centered && rIdx == 5
                    && row.contains(where: { $0.id == "up" }) && row.contains(where: { $0.id == "down" })
                let visibleCount = stackedArrows ? max(1, row.count - 1) : row.count
                let usableW = availW - gapX * CGFloat(visibleCount - 1)
                var upRect: CGRect?
                for (kIdx, key) in row.enumerated() {
                    if stackedArrows && key.id == "down", let ur = upRect {
                        let halfGap: CGFloat = 2
                        let halfH = floor((rh - halfGap) / 2)
                        let downRect = CGRect(x: ur.minX, y: y + halfH + halfGap, width: ur.width, height: rh - halfH - halfGap)
                        keyRects.append((key, downRect))
                        continue
                    }
                    let kw = (kIdx == row.count - 1)
                        ? max(12, padX + availW - x)
                        : floor(usableW * (key.weight / totalKeyW))
                    if stackedArrows && key.id == "up" {
                        let halfGap: CGFloat = 2
                        let halfH = floor((rh - halfGap) / 2)
                        let r = CGRect(x: x, y: y, width: kw, height: halfH)
                        upRect = r
                        keyRects.append((key, r))
                    } else {
                        keyRects.append((key, CGRect(x: x, y: y, width: kw, height: rh)))
                    }
                    x += kw + gapX
                }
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
        if changed { redraw() }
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
        let right = rightView != nil && rect.minX >= rightOffset.x
        let view: NSView = right ? (rightView as NSView? ?? self) : self
        guard key.style != .space, let w = view.window else { return }
        let winRect = view.convert(rect.offsetBy(dx: right ? -rightOffset.x : 0, dy: right ? -rightOffset.y : 0), to:nil)
        let screenRect = w.convertToScreen(winRect)
        let text = alternate ? holdLegend(key) : nil
        callout.show(text: text ?? displayText(for: key), symbol: key.sfSymbol, aboveScreenRect: screenRect)
    }

    private func invalidateKey(_ key: KeyDef?, _ rect: CGRect) {
        if let key, case .modifier = key.action {
            redraw()
        } else {
            let area = rect.insetBy(dx: -1, dy: -1)
            setNeedsDisplay(area)
            rightView?.setNeedsDisplay(area.offsetBy(dx: -rightOffset.x, dy: -rightOffset.y))
        }
    }

    private func flashKeyBriefly(_ key: KeyDef, _ rect: CGRect) {
        guard releaseFlashKeyIds.insert(key.id).inserted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.065) { [weak self] in
            guard let self else { return }
            self.releaseFlashKeyIds.remove(key.id)
            if let current = self.keyRects.first(where: { $0.0.id == key.id })?.1, current == rect {
                self.invalidateKey(key, rect)
            } else {
                self.redraw()
            }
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
                redraw()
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

    private func shortcut(forToolID id: String) -> Shortcut? {
        if id == Shortcut.voice.id { return model.prefs.voiceShortcut }
        return model.prefs.shortcuts.first(where: { $0.id == id })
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
        guard let (key, rect) = hitKeyAndRect(at: point) else {
            if showingSymbols {
                let slot = ActiveTouchSlot(token: token, key: nil, rect: .zero)
                slot.path = [point]
                activeSlots[token] = slot
            }
            return
        }
        let slot = ActiveTouchSlot(token: token, key: key, rect: rect)
        slot.startSize = rect.size
        slot.path = [point]
        activeSlots[token] = slot
        invalidateKey(key,rect)
        if case .tool(let tid) = key.action, let sc = shortcut(forToolID: tid), sc.isHold {
            let ownerID = UUID()
            slot.holdShortcutOwner = ownerID
            model.shortcutDown?(sc, .gesture(ownerID))
            haptics.pulse()
            sound.playClick()
            return
        }
        startPress(token: token)
    }

    private func pointerMoved(token: Int, point: CGPoint) {
        guard let slot = activeSlots[token] else { return }
        if let ownerID = slot.holdShortcutOwner {
            if !slot.rect.insetBy(dx: -24, dy: -24).contains(point) {
                slot.holdShortcutOwner = nil
                if model.shortcutPress.owner == .gesture(ownerID) {
                    model.shortcutPress.stop()
                }
                invalidateKey(slot.key, slot.rect)
            }
            return
        }
        if track(slot,point) || slot.gliding || slot.scrubbing { return }
        if let cur = slot.key {
            if case .modifier = cur.action { return }
            let margin: CGFloat = model.showsNumberPad ? 0 : 2
            if slot.rect.insetBy(dx: -margin, dy: -margin).contains(point) { return }
        }
        var hit = hitKeyAndRect(at: point)
        // Never arm delete or its repeat timer while crossing it on a symbol swipe.
        if showingSymbols, slot.origin != "bs", hit?.0.id == "bs" { hit = nil }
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

        if let ownerID = slot.holdShortcutOwner {
            slot.holdShortcutOwner = nil
            if model.shortcutPress.owner == .gesture(ownerID) {
                if cancelled { model.shortcutPress.stop() } else { model.shortcutPress.finish() }
            }
            redraw()
            return
        }
        if slot.symbolPaging {
            if !cancelled, let first = slot.path.first {
                let destination = SymbolPager.destination(current: symbolPage, from: first, to: point)
                if destination != symbolPage {
                    let direction = destination > symbolPage ? 1 : -1
                    symbolPage = destination
                    switchPage(symbolSlide: direction)
                    haptics.pulse()
                    sound.playClick()
                }
            }
            clearOneShotStickyModifiers()
            return
        }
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
            redraw()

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
        pointerDown(token: -1, point: mousePoint(event))
    }

    override func mouseDragged(with event: NSEvent) {
        if activeSlots.keys.contains(where: { $0 != -1 }) || (CACurrentMediaTime() - lastDirectTouchTime) < 0.15 { return }
        pointerMoved(token: -1, point: mousePoint(event))
    }

    override func mouseUp(with event: NSEvent) {
        if activeSlots.keys.contains(where: { $0 != -1 }) || (CACurrentMediaTime() - lastDirectTouchTime) < 0.15 { return }
        pointerUp(token: -1, point: mousePoint(event), cancelled: false)
    }

    // MARK: - Native macOS Monochrome Liquid Glass Drawing

    override func draw(_ dirtyRect: NSRect) {
        drawKeys(dirtyRect)
    }

    func drawKeys(_ dirtyRect: NSRect) {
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
            let palette = activeTheme.palette(isDark: isDark)
            let drawRect = pressed ? rect.insetBy(dx: 1.0, dy: 1.0) : rect
            let baseRadius = model.prefs.split
                ? max(activeTheme.clampedKeyCornerRadius, 12.0)
                : (model.usesTouchSize ? max(activeTheme.clampedKeyCornerRadius, 9.5) : activeTheme.clampedKeyCornerRadius)
            let radius: CGFloat = min(baseRadius, drawRect.height * 0.24)
            let path = NSBezierPath(roundedRect: drawRect, xRadius: radius, yRadius: radius)

            let isChin = key.style == .chin
            let chinToolID: String? = {
                if case .tool(let tid) = key.action { return tid }
                return nil
            }()
            let isChinActive = isChin && chinToolID != nil && (
                (chinToolID == WindowAvoidanceTool.id && model.windowFitted)
                || (chinToolID == model.panel && !model.panel.isEmpty)
                || (chinToolID == model.shortcutPress.id && model.shortcutPress.id != nil)
            )
            let bg: NSColor
            if isChin {
                bg = (pressed || modHeld || isChinActive) ? NSColor.controlAccentColor.withAlphaComponent(0.14) : .clear
            } else if pressed || modHeld {
                bg = palette.pressedFill.nsColor
            } else if sticky == .locked {
                bg = palette.stickyLockedFill.nsColor
            } else if sticky == .oneShot {
                bg = palette.stickyOneShotFill.nsColor
            } else {
                switch key.style {
                case .accent:
                    bg = palette.accentKeyFill.nsColor
                case .function:
                    bg = palette.functionKeyFill.nsColor
                case .normal, .space:
                    bg = palette.keyFill.nsColor
                case .chin:
                    bg = .clear
                }
            }
            if bg != .clear {
                let base = (model.prefs.split && activeTheme.material == .glass) ? bg.withAlphaComponent(1) : bg
                (pressed || modHeld || sticky != .off ? bg : base).setFill()
                path.fill()
            }

            if !isChin {
                let border = (pressed || modHeld)
                    ? palette.pressedBorderColor.nsColor
                    : palette.borderColor.nsColor
                let borderW = (pressed || modHeld) ? max(1.0, activeTheme.clampedBorderWidth) : activeTheme.clampedBorderWidth
                if borderW > 0 {
                    border.setStroke()
                    path.lineWidth = borderW
                    path.stroke()
                }
            }

            let active = pressed || modHeld || sticky != .off || isChinActive
            let fg: NSColor = isChin
                ? (active ? NSColor.controlAccentColor : palette.labelColor.nsColor)
                : (active ? palette.activeLabelColor.nsColor : palette.labelColor.nsColor)
            let secondaryFg: NSColor = active ? palette.activeLabelColor.nsColor.withAlphaComponent(0.86) : palette.secondaryLabelColor.nsColor

            if case .globe = key.action {
                if isChin {
                    renderSymbol("globe", in: drawRect, pointSize: 16.0, weight: .medium, color: fg)
                } else {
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
                }
            } else if let sym = (sticky == .locked ? (key.activeSfSymbol ?? key.sfSymbol) : key.sfSymbol) {
                let isIconSelectPad = model.panel == "选择" && model.prefs.effectiveSelectionStyle == .icons
                if let sub = key.subLabel, (isIconSelectPad || fnMode || drawRect.height >= 28) {
                    if isIconSelectPad {
                        let iconRect = CGRect(x: drawRect.minX, y: drawRect.minY + max(2.0, drawRect.height * 0.06),
                                              width: drawRect.width, height: drawRect.height * 0.50)
                        let pt = min(15.5, max(11.5, drawRect.height * 0.30))
                        renderSymbol(sym, in: iconRect, pointSize: pt, weight: active ? .semibold : .medium, color: fg)
                        var subPt = min(11.5, max(9.0, drawRect.height * 0.22))
                        var subAttrs: [NSAttributedString.Key: Any] = [
                            .font: NSFont.systemFont(ofSize: subPt, weight: .medium),
                            .foregroundColor: fg.withAlphaComponent(active ? 0.96 : 0.85),
                        ]
                        var ssz = (sub as NSString).size(withAttributes: subAttrs)
                        let maxW = max(12, drawRect.width - 6)
                        if ssz.width > maxW {
                            subPt = max(8.0, floor(subPt * (maxW / ssz.width)))
                            subAttrs[.font] = NSFont.systemFont(ofSize: subPt, weight: .medium)
                            ssz = (sub as NSString).size(withAttributes: subAttrs)
                        }
                        (sub as NSString).draw(
                            at: NSPoint(x: drawRect.midX - ssz.width / 2, y: drawRect.maxY - ssz.height - max(3.0, drawRect.height * 0.09)),
                            withAttributes: subAttrs
                        )
                    } else if fnMode {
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
                    let isIconSelectPad = model.panel == "选择" && model.prefs.effectiveSelectionStyle == .icons
                    let pt: CGFloat = isChin ? 16.0
                        : isIconSelectPad ? min(18.0, max(13.0, drawRect.height * 0.40))
                        : min(model.prefs.split ? 23 : 15.5, max(11.0, drawRect.height * 0.36))
                    let w: NSFont.Weight = isChin ? .medium : (isIconSelectPad && key.style == .normal ? .semibold : (active ? .semibold : .regular))
                    renderSymbol(sym, in: drawRect, pointSize: pt, weight: w, color: fg)
                }
            } else {
                let alternate = heldIds.contains(key.id)
                let legend = shiftActive ? nil : holdLegend(key)
                // On the phone pad only the small digit belongs above a legend.
                // Comma and period still support their long-press alternatives.
                let top = alternate ? nil : (key.subLabel ?? (model.board == .nine ? nil : legend))
                let originalText = alternate ? (legend ?? displayText(for: key)) : displayText(for: key)
                let mainText = model.prefs.split && model.board == .touch && !alternate ? originalText.uppercased() : originalText
                if !mainText.isEmpty {
                    let scale: CGFloat = alternate ? 0.55 : (key.style == .function ? 0.33 : 0.41)
                    let fontSize: CGFloat
                    if model.panel == "表情" && key.style == .normal {
                        fontSize = min(26, drawRect.height * 0.65)
                    } else if model.prefs.split || showingSymbols || key.id == "符号" {
                        let large = (model.board == .touch || model.board == .symbols) && mainText.count == 1
                        fontSize = min(large ? 26 : 17, max(10, drawRect.height * scale),
                                       drawRect.width / CGFloat(mainText.count) * 0.89)
                    } else {
                        fontSize = min(alternate ? 22 : 17, max(10, drawRect.height * scale))
                    }
                    let font = NSFont.systemFont(ofSize: fontSize, weight: activeTheme.resolvedFontWeight(active: active))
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
                        .foregroundColor: secondaryFg,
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
    static let symbolSidebarTabs: [(title: String, page: Int, extra: Int?)] = [
        ("常用", 0, nil), ("标点", 1, nil), ("货币", 2, nil), ("数学", 3, nil),
        ("箭头", 4, nil), ("特殊", 5, nil), ("邮箱", 0, 0), ("网址", 0, 1),
    ]
    static let symbolExtraChips: [[String]] = [
        [
            "@gmail.com", "@qq.com", "@163.com",
            "@icloud.com", "@outlook.com", "@hotmail.com",
            "@foxmail.com", "@sina.com", "@126.com",
            "@", ".com", ".cn",
        ],
        [
            "https://", "http://", "www.",
            ".com", ".cn", ".org",
            ".net", ".io", ".dev",
            ".com.cn", ".edu.cn", "github.com/",
        ],
    ]
    static let edits: [String: (Int, CGEventFlags)] = [
        "复制": (kVK_ANSI_C, .maskCommand), "剪切": (kVK_ANSI_X, .maskCommand), "粘贴": (kVK_ANSI_V, .maskCommand),
        "全选": (kVK_ANSI_A, .maskCommand), "撤销": (kVK_ANSI_Z, .maskCommand),
        "重做": (kVK_ANSI_Z, [.maskShift, .maskCommand]),
        "关闭标签": (kVK_ANSI_W, .maskCommand), "删除": (kVK_Delete, []), "前删": (kVK_ForwardDelete, []),
        "换行": (kVK_Return, []),
        "上词": (kVK_LeftArrow, .maskAlternate), "下词": (kVK_RightArrow, .maskAlternate),
        "行首": (kVK_LeftArrow, .maskCommand), "行尾": (kVK_RightArrow, .maskCommand),
        "开头": (kVK_UpArrow, .maskCommand), "末尾": (kVK_DownArrow, .maskCommand),
        "←": (kVK_LeftArrow, []), "→": (kVK_RightArrow, []), "↑": (kVK_UpArrow, []), "↓": (kVK_DownArrow, []),
    ]

    private static func convertDeclarativeRows(_ customRows: [[KeyboardDeclarativeKey]]) -> [[KeyDef]] {
        customRows.compactMap { row in
            let converted: [KeyDef] = row.compactMap { item in
                let style: KeyStyle
                switch (item.style ?? "normal").lowercased() {
                case "function": style = .function
                case "accent": style = .accent
                case "space": style = .space
                default: style = .normal
                }
                let action: KeyAction
                switch item.actionType.lowercased() {
                case "vk":
                    guard let code = item.keyCode, (0...127).contains(code) else { return nil }
                    action = .vk(CGKeyCode(code))
                case "text":
                    guard let t = item.text, !t.isEmpty else { return nil }
                    action = .text(t)
                case "tool":
                    let name = item.text ?? item.label
                    guard !name.isEmpty else { return nil }
                    action = .tool(name)
                case "modifier":
                    switch (item.modifier ?? "").lowercased() {
                    case "shift": action = .modifier(.shift)
                    case "ctrl": action = .modifier(.ctrl)
                    case "opt": action = .modifier(.opt)
                    case "cmd": action = .modifier(.cmd)
                    default: return nil
                    }
                case "globe":
                    action = .globe
                case "caps":
                    action = .capsLock
                default:
                    return nil
                }
                return KeyDef(
                    item.id,
                    item.label,
                    shift: item.shiftLabel,
                    sub: item.subLabel,
                    symbol: item.symbol,
                    w: item.clampedWeight,
                    action: action,
                    style: style,
                    repeat: item.repeatable ?? false
                )
            }
            return converted.isEmpty ? nil : converted
        }
    }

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
            let activeGroups: [(String, String)] = {
                if !model.packSnapshot.safeMode,
                   let custom = model.packSnapshot.activeSymbolsPack?.spec.emojiGroups,
                   !custom.isEmpty {
                    return custom.map { ($0.name, $0.chars) }
                }
                return Self.groups
            }()
            if group >= activeGroups.count { group = 0 }
            let symbols = text(activeGroups[group].1)
            return [activeGroups.enumerated().map { button($1.0, active: $0 == group) } + [button("返回")]]
                + stride(from: 0, to: symbols.count, by: 10).map { Array(symbols.dropFirst($0).prefix(10)) }
                + [[button("上类"), key("space"), key("bs"), button("下类")]]
        case "选择":
            if model.prefs.effectiveSelectionStyle == .icons {
                func symBtn(_ id: String, _ symbol: String, caption: String? = nil, w: CGFloat = 1.0,
                            style: KeyStyle = .function, repeat rep: Bool = false) -> KeyDef {
                    KeyDef(id, sub: caption, symbol: symbol, w: w, action: .tool(id), style: style, repeat: rep)
                }
                let selectToggle = KeyDef(
                    selecting ? "扩选中" : "扩选",
                    sub: selecting ? "扩选中" : "扩选",
                    symbol: "selection.pin.in.out",
                    w: 1.15,
                    action: .tool(selecting ? "扩选中" : "扩选"),
                    style: selecting ? .accent : .function
                )
                return [
                    [
                        symBtn("撤销", "arrow.uturn.backward", caption: "撤销"),
                        symBtn("重做", "arrow.uturn.forward", caption: "重做"),
                        symBtn("剪切", "scissors", caption: "剪切"),
                        symBtn("复制", "doc.on.doc", caption: "复制"),
                        symBtn("粘贴", "doc.on.clipboard", caption: "粘贴"),
                        symBtn("全选", "text.badge.checkmark", caption: "全选"),
                        symBtn("返回", "xmark", caption: "返回"),
                    ],
                    [
                        symBtn("开头", "arrow.up.to.line", caption: "开头"),
                        symBtn("行首", "arrow.left.to.line", caption: "行首"),
                        symBtn("↑", "chevron.up", w: 1.15, style: .normal, repeat: true),
                        symBtn("行尾", "arrow.right.to.line", caption: "行尾"),
                        symBtn("删除", "delete.left", repeat: true),
                    ],
                    [
                        symBtn("上词", "chevron.backward.2", caption: "上词", repeat: true),
                        symBtn("←", "chevron.left", style: .normal, repeat: true),
                        selectToggle,
                        symBtn("→", "chevron.right", style: .normal, repeat: true),
                        symBtn("下词", "chevron.forward.2", caption: "下词", repeat: true),
                    ],
                    [
                        symBtn("末尾", "arrow.down.to.line", caption: "末尾"),
                        symBtn("选整行", "text.alignleft", caption: "整行"),
                        symBtn("↓", "chevron.down", w: 1.15, style: .normal, repeat: true),
                        symBtn("前删", "delete.right", caption: "前删", repeat: true),
                        symBtn("换行", "return", style: .function),
                    ],
                ]
            }
            return [
                ["撤销", "重做", "剪切", "复制", "粘贴", "全选", "返回"],
                ["开头", "上词", "↑", "下词", "末尾"],
                ["行首", "←", selecting ? "扩选中" : "扩选", "→", "行尾"],
                ["选左词", "选整行", "↓", "选右词", "删除"],
            ].map { row in row.map { button($0, active: $0 == "扩选中") } }
        default: break
        }
        if !model.secure, let customSpec = model.activeCustomLayout, let customRows = customSpec.rows, !customRows.isEmpty {
            let converted = Self.convertDeclarativeRows(customRows)
            if !converted.isEmpty { return converted }
        }
        let back = model.prefs.activeLetters == .nine ? button(Board.nine.rawValue) : button("ABC")
        switch model.board {
        case .full:
            var full = model.prefs.effectiveFullStyle == .centered ? FullMacLayout.centeredRows : base
            guard !model.secure else { return full }
            if let index = full[5].firstIndex(where: { $0.id == "space" }) {
                let spaceW = model.prefs.effectiveFullStyle == .centered ? max(2.5, full[5][index].weight - 1.0) : 3.55
                full[5].replaceSubrange(index...index, with: [
                    button("符号"),
                    KeyDef("space", "", w: spaceW, action: .vk(CGKeyCode(kVK_Space)), style: .space, repeat: true)
                ])
            }
            return full
        case .touch, .split:
            if !model.prefs.split && model.prefs.effectiveTouchStyle == .phone {
                let touchComma = KeyDef("comma", ",", shift: "<", hold: HoldKey("?", kVK_ANSI_Slash, .maskShift),
                                        action: .vk(CGKeyCode(kVK_ANSI_Comma)))
                let touchDot = KeyDef("dot", ".", shift: ">", hold: HoldKey("!", kVK_ANSI_1, .maskShift),
                                      action: .vk(CGKeyCode(kVK_ANSI_Period)))
                let touchSpace = KeyDef("space", "空格", action: .vk(CGKeyCode(kVK_Space)), style: .space, repeat: true)
                let isCompact = model.touchCompact
                let badgeText = model.badge
                let sizeText = model.size
                let isTrad = model.prefs.traditional
                let customShortcuts = model.prefs.shortcuts
                let chinSymbols: [String: String] = [
                    "表情": "face.smiling", "选择": "selection.pin.in.out", "复制": "doc.on.doc",
                    "粘贴": "doc.on.clipboard", "全选": "text.badge.checkmark", "撤销": "arrow.uturn.backward",
                    "重做": "arrow.uturn.forward", "关闭标签": "xmark.rectangle", "剪切": "scissors",
                    "滑行": "scribble", "设置": "gearshape", "声音": "speaker.wave.2", "振动": "waveform",
                    "键盘": "keyboard", "快捷键": "command", "收起": "keyboard.chevron.compact.down",
                    Shortcut.voice.id: "mic.fill",
                    WindowAvoidanceTool.id: WindowAvoidanceTool.symbol,
                ]
                let chinKey: (String, String) -> KeyDef? = { prefix, id in
                    let keyID = "\(prefix)-\(id)"
                    if id == "中/英" {
                        return KeyDef(keyID, symbol: "globe", action: .globe, style: .chin)
                    }
                    if id == "切换全拼尺寸" {
                        let sym = isCompact
                            ? "arrow.up.left.and.arrow.down.right"
                            : "arrow.down.right.and.arrow.up.left"
                        return KeyDef(keyID, symbol: sym, action: .tool(id), style: .chin)
                    }
                    if let sym = chinSymbols[id] {
                        return KeyDef(keyID, symbol: sym, action: .tool(id), style: .chin)
                    }
                    if let sc = customShortcuts.first(where: { $0.id == id }) {
                        return KeyDef(keyID, sc.name, action: .tool(sc.id), style: .chin)
                    }
                    let label: String
                    switch id {
                    case "模式": label = badgeText
                    case "尺寸": label = sizeText.isEmpty ? "尺寸" : sizeText
                    case "简繁": label = isTrad ? "繁" : "简"
                    default: label = id
                    }
                    return KeyDef(keyID, label, action: .tool(id), style: .chin)
                }
                let chinLeft = model.prefs.enabledLeftChinIDs.compactMap { chinKey("chin-l", $0) }
                let chinRight = model.prefs.enabledRightChinIDs.compactMap { chinKey("chin-r", $0) }
                let chinRow = chinLeft + chinRight
                return (model.prefs.numberRow ? [Array(base[1][1...10])] : []) + [
                    Array(base[2][1...10]), Array(base[3][1...9]),
                    [key("lshift")] + Array(base[4][1...7]) + [key("bs")],
                    [button("123"), button("符号"), touchComma, touchSpace, touchDot, key("ret")],
                ] + (chinRow.isEmpty ? [] : [chinRow])
            }
            if !model.prefs.split {
                let shiftKey = KeyDef("lshift", symbol: "shift", activeSymbol: "shift.fill", w: 1.5, action: .modifier(.shift), style: .function)
                let bsKey = KeyDef("bs", symbol: "delete.left", w: 1.5, action: .vk(CGKeyCode(kVK_Delete)), style: .function, repeat: true)
                let bottomRow: [KeyDef] = [
                    KeyDef("123", "123", w: 1.2, action: .tool("123"), style: .function),
                    KeyDef("符号", "符号", w: 1.1, action: .tool("符号"), style: .function),
                    KeyDef("comma", ",", w: 0.9, action: .vk(CGKeyCode(kVK_ANSI_Comma))),
                    KeyDef("space", "空格", w: 3.5, action: .vk(CGKeyCode(kVK_Space)), style: .space, repeat: true),
                    KeyDef("dot", ".", w: 0.9, action: .vk(CGKeyCode(kVK_ANSI_Period))),
                    KeyDef("表情", "表情", w: 0.9, action: .tool("表情"), style: .function),
                    KeyDef("ret", symbol: "return", w: 1.5, action: .vk(CGKeyCode(kVK_Return)), style: .accent),
                ]
                return (model.prefs.numberRow ? [Array(base[1][1...10])] : []) + [
                    Array(base[2][1...10]),
                    Array(base[3][1...9]),
                    [shiftKey] + Array(base[4][1...7]) + [bsKey],
                    bottomRow,
                ]
            }
            let space = KeyDef("space", "空格", w: 2.0, action: .vk(CGKeyCode(kVK_Space)), style: .space, repeat: true)
            let shift = KeyDef("lshift", symbol: "shift", activeSymbol: "shift.fill", w: 1.0, action: .modifier(.shift), style: .function)
            let backspace = KeyDef("bs", symbol: "delete.left", w: 1.0, action: .vk(CGKeyCode(kVK_Delete)), style: .function, repeat: true)
            let enter = KeyDef("ret", symbol: "return", w: 1.0, action: .vk(CGKeyCode(kVK_Return)), style: .accent)
            let cleanDot = KeyDef("dot", ".", action: .vk(CGKeyCode(kVK_ANSI_Period)))
            let cleanComma = KeyDef("comma", ",", action: .vk(CGKeyCode(kVK_ANSI_Comma)))
            let middle = Array(base[3][1...9]) + [cleanDot]
            let bottom = [shift] + Array(base[4][1...7]) + [cleanComma, backspace]
            let letters = [
                Array(base[2][1...10]),
                middle,
                bottom,
                [button("符号"), button("123"), space, space, key("globe"), enter],
            ]
            return (model.prefs.numberRow ? [Array(base[1][1...10])] : []) + letters
        case .nine:
            func pad(_ digit: Int) -> KeyDef {
                KeyDef("t9-\(digit)", NineKey.groups[digit], sub: String(digit), action: .nineKey(digit))
            }
            let erase = KeyDef("bs", symbol: "delete.left", w: 0.85, action: .vk(CGKeyCode(kVK_Delete)),
                               style: .function, repeat: true)
            func side(_ title: String) -> KeyDef {
                KeyDef(title, title, w: 0.85, action: .tool(title), style: .function)
            }
            let cleanComma = KeyDef("comma", ",", action: .vk(CGKeyCode(kVK_ANSI_Comma)))
            let cleanDot = KeyDef("dot", ".", action: .vk(CGKeyCode(kVK_ANSI_Period)))
            return [
                [KeyDef("符号", "符号", sub: "1", action: .tool("符号")), pad(2), pad(3), erase],
                [pad(4), pad(5), pad(6), side("取消")],
                [pad(7), pad(8), pad(9), side("123")],
                [cleanComma, KeyDef("space", "空格", action: .vk(CGKeyCode(kVK_Space)), style: .space, repeat: true),
                 cleanDot, KeyDef("ret", symbol: "return", w: 0.85, action: .vk(CGKeyCode(kVK_Return)), style: .accent)],
            ]
        case .digits:
            if model.showsNumberPad { return [] } // Independent columns are laid out in recomputeRects().
            let numKey: (String, String, Int) -> KeyDef = { id, label, vk in
                KeyDef(id, label, w: 1.0, action: .vk(CGKeyCode(vk)))
            }
            return [
                [numKey("n7", "7", kVK_ANSI_7), numKey("n8", "8", kVK_ANSI_8), numKey("n9", "9", kVK_ANSI_9),
                 KeyDef("bs", symbol: "delete.left", w: 1.0, action: .vk(CGKeyCode(kVK_Delete)), style: .function, repeat: true)],
                [numKey("n4", "4", kVK_ANSI_4), numKey("n5", "5", kVK_ANSI_5), numKey("n6", "6", kVK_ANSI_6),
                 KeyDef("minus", "−", w: 1.0, action: .text("-"), style: .function)],
                [numKey("n1", "1", kVK_ANSI_1), numKey("n2", "2", kVK_ANSI_2), numKey("n3", "3", kVK_ANSI_3),
                 KeyDef("ret", symbol: "return", w: 1.0, action: .vk(CGKeyCode(kVK_Return)), style: .accent)],
                [KeyDef("back", back.label, w: 1.0, action: back.action, style: .function),
                 numKey("n0", "0", kVK_ANSI_0),
                 KeyDef("dot", ".", w: 1.0, action: .text(".")),
                 KeyDef("符号", "符号", w: 1.0, action: .tool("符号"), style: .function)],
            ]
        case .symbols:
            let customMarks: [String]? = (!model.packSnapshot.safeMode)
                ? model.packSnapshot.activeSymbolsPack?.spec.marks.flatMap { $0.count >= 10 ? $0 : nil }
                : nil
            let totalPages = customMarks.map { max(1, ($0.count + 29) / 30) } ?? SymbolPager.pageCount
            if symbolPage >= totalPages { symbolPage = 0 }
            let marks: [String]
            if let cm = customMarks {
                let start = symbolPage * 30
                marks = Array(cm[start..<min(start + 30, cm.count)])
            } else {
                marks = SymbolPager.page(symbolPage)
            }
            var result = stride(from: 0, to: marks.count, by: 10).map { start in
                marks[start..<min(start + 10, marks.count)].map { KeyDef($0, $0, action: .text($0)) }
            }
            let page = KeyDef("标点页码", "\(symbolPage + 1) / \(totalPages)",
                              w: 0.9, action: .tool("标点页码"), style: .function)
            let hint = KeyDef("标点滑动", "← 左右滑动 →", w: 1.6, action: .tool("标点滑动"), style: .function)
            let backToSource = KeyDef("返回", "返回", w: 1.0, action: .tool(model.symbolsFromDigits ? "123" : "ABC"), style: .function)
            let blank = KeyDef("space", "空格", w: 2.0, action: .vk(CGKeyCode(kVK_Space)), style: .space, repeat: true)
            let bs = KeyDef("bs", symbol: "delete.left", w: 1.2,
                            action: .vk(CGKeyCode(kVK_Delete)), style: .function, repeat: true)
            let enter = KeyDef("ret", symbol: "return", w: 1.2, action: .vk(CGKeyCode(kVK_Return)), style: .accent)
            var footer = [page, hint, backToSource, blank, bs, enter]
            if !model.prefs.split && !model.symbolsFromDigits {
                footer.insert(KeyDef("123", "123", w: 0.9, action: .tool("123"), style: .function), at: 2)
            }
            result.append(footer)
            return result
        }
    }

    func switchPage(symbolSlide direction: Int = 0) {
        if activeSlots.values.contains(where: { $0.holdShortcutOwner != nil }) {
            model.shortcutPress.stop()
        }
        if model.board != .symbols {
            symbolPage = 0
            symbolExtra = nil
        }
        if model.strip != .normal { model.strip = .normal }
        for slot in activeSlots.values { slot.stopRepeat() }
        activeSlots.removeAll()
        contacts.removeAll()
        releaseFlashKeyIds.removeAll()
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
        redraw()
        if window?.isVisible == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && !model.secure {
            let transition = CATransition()
            if direction != 0 && model.board == .symbols {
                transition.type = .push
                transition.subtype = direction > 0 ? .fromRight : .fromLeft
                transition.duration = 0.18
            } else {
                transition.type = .fade
                transition.duration = 0.14
            }
            layer?.add(transition, forKey: "layout")
            rightView?.layer?.add(transition, forKey: "layout")
        } else {
            layer?.removeAnimation(forKey: "layout")
            rightView?.layer?.removeAnimation(forKey: "layout")
        }
    }

    func performTool(_ id: String) {
        if let (code, flags) = Self.edits[id] {
            let move = [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow].contains(code)
            injector?.tapKey(CGKeyCode(code), flags: selecting && move ? flags.union(.maskShift) : flags)
            if !move && selecting { selecting = false; layoutRows = rows(); recomputeRects(); redraw() }
        } else if let item = shortcut(forToolID: id) {
            if !item.isHold { model.shortcutDown?(item, nil) }
        } else if showingSymbols && model.prefs.effectiveSymbolStyle == .sidebar && id.hasPrefix("symtab-"),
                  let tab = Self.symbolSidebarTabs.first(where: { "symtab-\($0.title)" == id }) {
            symbolExtra = tab.extra
            if tab.extra == nil { symbolPage = tab.page }
            switchPage()
        } else if model.panel != "表情", let layout = Board(rawValue: id) {
            model.panel = ""
            model.activeCustomLayoutId = nil
            if layout == .symbols {
                guard resolveComposition() else { return }
                symbolPage = 0
                symbolExtra = nil
            }
            if layout == model.board { switchPage() } else { model.prefs.selectPage(layout) }
        } else if let i = Self.groups.firstIndex(where: { $0.0 == id }) {
            group = i
            switchPage()
        } else {
            switch id {
            case "标点页码", "标点滑动":
                break  // Status and gesture hint, not clickable actions.
            case "ABC": model.prefs.selectPage(model.prefs.activeLetters)
            case "123": model.prefs.selectPage(.digits)
            case "上类", "下类":
                group = (group + (id == "上类" ? -1 : 1) + Self.groups.count) % Self.groups.count
                switchPage()
            case "扩选", "扩选中":
                selecting.toggle()
                layoutRows = rows()
                recomputeRects()
                redraw()
            case "选左词", "选右词":
                injector?.tapKey(
                    CGKeyCode(id == "选左词" ? kVK_LeftArrow : kVK_RightArrow), flags: [.maskShift, .maskAlternate])
            case "选整行":
                injector?.tapKey(CGKeyCode(kVK_LeftArrow), flags: .maskCommand)
                injector?.tapKey(CGKeyCode(kVK_RightArrow), flags: [.maskCommand, .maskShift])
            case "返回", "选择", "表情", "快捷键":
                model.panel = id == "返回" || model.panel == id ? "" : id
                switchPage()
            case "模式":
                if model.board == .nine {
                    model.prefs.selectPage(.touch)
                    if model.sourceMode != .pinyin { return }
                }
                cycleSource()
            case "声音": model.prefs.sounds.toggle()
            case "振动": model.prefs.haptics.toggle()
            case "自动弹": model.prefs.auto.toggle()
            case "切换避让":
                let modes = WindowAvoidanceMode.allCases
                let cur = modes.firstIndex(of: model.prefs.effectiveWindowAvoidance) ?? 0
                model.prefs.effectiveWindowAvoidance = modes[(cur + 1) % modes.count]
            case "原生中文": model.prefs.builtinPinyin = !model.prefs.usesBuiltinPinyin
            case "数字行": model.prefs.numberRow.toggle()
            case "切换全键盘风格":
                model.prefs.effectiveFullStyle = model.prefs.effectiveFullStyle == .centered ? .standard : .centered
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
        let symbol = showingSymbols
        if symbol || model.mode == .pinyin {
            switch CandidateInsertion.insertAtCaret(value, target: app) {
            case .inserted: return true
            case .retry:
                model.commitHint = "请检查输入框"
                return false
            case .useKeyboard: break
            }
        }
        guard NSWorkspace.shared.frontmostApplication == app, !IsSecureEventInputEnabled() else {
            model.commitHint = "请点输入框"
            return false
        }
        if symbol, injector?.typeMark(value) == true {
            return true
        }
        guard CGPreflightPostEventAccess() else {
            if model.prefs.split { model.commitHint = "请点右侧授权" }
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
        guard !model.raw.isEmpty else {
            imeRequestGen &+= 1
            model.choices = []
            return
        }
        // Always populate local Lexicon immediately if available as zero-latency fallback.
        let localChoices = lexicon?.lookup(model.raw, rules: model.prefs.fuzzy, traditional: model.prefs.traditional) ?? []
        model.choices = localChoices
        // Route non-secure composition to active external `slot.keyboard.ime` plugin via Broker v2.1.
        guard !model.secure, !IsSecureEventInputEnabled(), model.packSnapshot.hasCustomImeProvider else {
            return
        }
        imeRequestGen &+= 1
        let gen = imeRequestGen
        let rawSnap = model.raw
        let tradSnap = model.prefs.traditional
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let remote = EldenIMEBrokerClient.compose(
                raw: rawSnap,
                nineKey: false,
                traditional: tradSnap,
                secure: false
            )
            guard let remote, !remote.isEmpty else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.imeRequestGen == gen, self.model.raw == rawSnap, !self.model.secure else { return }
                self.model.choices = remote.map { Suggestion(text: $0.text, consumed: $0.consumed) }
            }
        }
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
        rightTrail.path = nil
        rightTrail.removeAllAnimations()
        trail.path = nil
        trail.removeAllAnimations()
    }

    func track(_ slot: ActiveTouchSlot, _ point: CGPoint) -> Bool {
        guard let first = slot.path.first, !slot.holdReady, !slot.didAutoRepeat else { return false }
        if slot.symbolPaging { return true }
        if showingSymbols, symbolExtra == nil, activeSlots.count == 1,
           slot.canPageSymbols, SymbolPager.direction(from: first, to: point) != 0 {
            invalidateKey(slot.key, slot.rect)
            slot.stopRepeat()
            slot.key = nil  // A page gesture must never commit the key where it began.
            slot.symbolPaging = true
            callout.hideNow()
            return true
        }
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
        var transform = CGAffineTransform(translationX: -rightOffset.x, y: -rightOffset.y)
        rightTrail.path = line.copy(using:&transform)
        trail.path = line
        CATransaction.commit()
        return true
    }

    func finishGlide(_ slot: ActiveTouchSlot, point: CGPoint) {
        guard let lexicon, !model.secure, bounds.contains(point) || (rightView?.bounds ?? bounds).offsetBy(dx: rightOffset.x, dy: rightOffset.y).contains(point) else { return }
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
    var split = false
    var nine = false {
        didSet { if oldValue != nine { needsDisplay = true } }
    }
    var themeSpec: KeyboardThemeSpec = KeyboardThemeSpec.builtinThemes[0] {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let radius = themeSpec.clampedPanelCornerRadius
        if split {
            guard themeSpec.material != .glass else { return }
            let palette = themeSpec.palette(isDark: isDark)
            let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            let bg = (palette.panelBackground ?? .gray(0.10, themeSpec.material == .transparent ? 0.10 : 0.90)).nsColor
            bg.setFill()
            path.fill()
            if let br = palette.panelBorder {
                br.nsColor.setStroke()
                path.lineWidth = themeSpec.material == .transparent ? 0.9 : 0.75
                path.stroke()
            }
            return
        }
        guard nine, themeSpec.material == .glass else { return }
        NSColor.controlBackgroundColor.withAlphaComponent(0.96).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 18, yRadius: 18).fill()
    }
}

@MainActor
private final class HeaderBarView: NSView {
    let model: KeyboardState
    init(frame: NSRect, model: KeyboardState, right: Bool = false) {
        self.model = model
        super.init(frame: frame)
        let root = model.prefs.split
            ? AnyView(SplitStrip(model: model, right: right))
            : AnyView(TopStrip(model: model))
        let strip = NSHostingView(rootView: root)
        strip.frame = bounds.insetBy(dx: 20, dy: 1)
        strip.autoresizingMask = [.width, .height]
        strip.sizingOptions = []
        addSubview(strip)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    func refreshTrustState() {
        model.needsAccess = !CGPreflightPostEventAccess() || (model.prefs.auto && !AXIsProcessTrusted())
    }
    func setSizeTitle(_ title: String) { model.size = title }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if !model.prefs.split { model.updatePageSize(for: newSize.width) }
        needsDisplay = true
    }
}

// The center grip moves the parent panel. Corner grips resize their own panel.
@MainActor
private final class KeyboardGrip: NSView {
    private var drag: (point: CGPoint, frame: CGRect, limit: CGRect, portrait: Bool)?
    private var touchID: NSObjectProtocol?
    private var lastTouch: CFTimeInterval = 0
    var corner: KeyboardGeometry.Corner?
    var nine = false
    var touch = false
    var previewHeight: CGFloat = 0
    var rightWing: Bool?
    var onChange: (() -> Void)?
    var onCommit: ((CGRect, CGRect, Bool, Bool?) -> Void)?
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
        drag = (window.convertPoint(toScreen: convert(location, to: nil)), keyboard.frame,
                rightWing == nil ? screen.visibleFrame.insetBy(dx: 8, dy: 8) : screen.visibleFrame,
                screen.frame.height > screen.frame.width)
        needsDisplay = true
    }

    private func move(_ location: CGPoint) {
        guard let drag, let window, let keyboard = keyboardWindow else { return }
        let point = window.convertPoint(toScreen: convert(location, to: nil))
        if let rightWing {
            let delta = CGPoint(x: point.x - drag.point.x, y: point.y - drag.point.y)
            let geometry = WingGeometry(screen: drag.limit, right: rightWing, portraitOverride: drag.portrait)
            let frame = corner.map { geometry.drag(drag.frame, $0, by: delta) }
                ?? geometry.moved(drag.frame, by: delta)
            if keyboard.frame != frame {
                keyboard.setFrame(frame, display: false)
                onChange?()
            }
            return
        }
        if let corner {
            let delta = CGPoint(x: point.x - drag.point.x, y: point.y - drag.point.y)
            let frame = KeyboardGeometry.resized(drag.frame, corner: corner, delta: delta, in: drag.limit,
                                                 nine: nine, touch: touch, previewHeight: previewHeight)
            if keyboard.frame != frame {
                keyboard.setFrame(frame, display: false)
                onChange?()
            }
            return
        }
        let oldFrame = keyboard.frame
        let x = drag.frame.minX + point.x - drag.point.x
        let y = drag.frame.minY + point.y - drag.point.y
        keyboard.setFrameOrigin(CGPoint(
            x: max(drag.limit.minX, min(x, drag.limit.maxX - drag.frame.width)),
            y: max(drag.limit.minY, min(y, drag.limit.maxY - drag.frame.height))))
        if keyboard.frame != oldFrame { onChange?() }
    }

    func end() {
        if let drag, let frame = keyboardWindow?.frame, frame != drag.frame {
            onCommit?(frame, drag.limit, frame.size != drag.frame.size, rightWing)
        }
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
private func resolveLexiconURL() -> URL? {
    let args = CommandLine.arguments
    if let idx = args.firstIndex(of: "--resource-dir"), idx + 1 < args.count {
        let candidate = URL(fileURLWithPath: args[idx + 1]).appendingPathComponent("Pinyin.txt")
        if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
    }
    if let url = Bundle.main.url(forResource: "Pinyin", withExtension: "txt") {
        return url
    }
    let sibling = URL(fileURLWithPath: CommandLine.arguments[0])
        .resolvingSymlinksInPath()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Resources/Pinyin.txt")
    return FileManager.default.fileExists(atPath: sibling.path) ? sibling : nil
}

@MainActor
private func loadLexicon(for cv: FullKeyboardCanvasView) {
    let lexiconURL = resolveLexiconURL()
    let extraURLs: [URL]
    if !cv.model.packSnapshot.safeMode,
       let extra = cv.model.packSnapshot.activeLexiconPack?.dataURL {
        extraURLs = [extra]
    } else {
        extraURLs = []
    }
    DispatchQueue.global(qos: .userInitiated).async { [weak cv] in
        let lexicon = lexiconURL.flatMap { try? Lexicon(url: $0, extraPackURLs: extraURLs) }
        DispatchQueue.main.async { [weak cv] in
            cv?.lexicon = lexicon
            if CommandLine.arguments.contains("--input-status"), let cv, cv.model.previewText == nil {
                let status: [String: Any] = ["source": cv.model.sourceMode.rawValue, "lexicon": lexicon != nil,
                    "autoShow": cv.model.prefs.auto, "axTrusted": AXIsProcessTrusted(),
                    "postAccess": CGPreflightPostEventAccess(), "glide": cv.model.prefs.glide,
                    "layout": cv.model.board.rawValue, "secure": cv.model.secure]
                kEldenKeyboardDefaults.set(status, forKey: "LastInputStatus")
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
    private var activeThemeMaterial: KeyboardSurfaceMaterial?
    private var rightPanel: FloatingKeyboardPanel?
    private var handles = [(wing: FloatingKeyboardPanel, bar: FloatingKeyboardPanel)]()
    private var gripPanel: FloatingKeyboardPanel!
    private var corners = [KeyboardGrip]()
    private let grip = KeyboardGrip(frame: CGRect(origin: .zero, size: KeyboardGeometry.gripSize))
    private var headerBar: HeaderBarView!
    private var canvas: FullKeyboardCanvasView!
    private var lockPillPanel: FloatingKeyboardPanel?
    private var statusItem: NSStatusItem?
    private let model = KeyboardState()
    private var settings: NSWindow?
    private var lastEditor: AXUIElement?
    private let windowAvoidance = WindowAvoidanceController()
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
        if item.isVoice && !model.packSnapshot.safeMode
            && model.packSnapshot.activeVoiceProviderId != EldenPluginSlot.slotVoice.defaultBuiltinId {
            DistributedNotificationCenter.default().postNotificationName(
                EldenPluginPaths.voiceEventNotificationName,
                object: "toggle",
                userInfo: nil,
                deliverImmediately: true
            )
            shortcutNotice("已触发语音插件")
            return
        }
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
        if item.isVoice && !AXIsProcessTrusted() { shortcutNotice("请开启系统与App保护覆盖"); return }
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

    private var managedByHost: Bool { CommandLine.arguments.contains("--managed-by-host") }
    private var parentDeathSource: DispatchSourceProcess?
    private var sigtermSource: DispatchSourceSignal?

    private func restartKeyboard() {
        guard !model.restarting, !screenLocked else { return }
        model.restarting = true
        if managedByHost {
            // Hosted bare helper under EldenStatus.app/Contents/Helpers/: ask parent host to respawn
            // via Process() so TCC responsible-process attribution stays intact.
            DistributedNotificationCenter.default().postNotificationName(
                NSNotification.Name("org.elden.EldenKeyboard.requestRestart"),
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                NSApp.terminate(nil)
            }
            return
        }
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
        presentSettings(tab: 0)
    }

    private func presentSettings(tab: Int) {
        guard !screenLocked else { return }
        let display = (panel.isVisible ? panel.screen : nil) ?? NSScreen.main
        if model.editing == nil { model.settingsTab = tab }
        if settings == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 540, height: 510),
                styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "触控键盘设置"
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            window.delegate = self
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: KeyboardSettings(model: model))
            window.contentMinSize = NSSize(width: 480, height: 410)
            window.center()
            window.setFrameAutosaveName("KeyboardPreferences")
            settings = window
        }
        guard let settings else { return }
        // Discard any pending sample from the editor behind the settings window.
        resetFocus()
        if panel.isVisible { hidePanel() }
        if settings.isMiniaturized { settings.deminiaturize(nil) }
        if let display {
            let area = display.visibleFrame
            var frame = settings.frame
            if !area.contains(frame) {
                frame.size.width = min(frame.width, area.width)
                frame.size.height = min(frame.height, area.height)
                frame.origin = CGPoint(x: area.midX - frame.width / 2, y: area.midY - frame.height / 2)
                settings.setFrame(frame.integral, display: false)
            }
        }
        NSApp.unhide(nil)
        NSApp.activate()
        settings.makeKeyAndOrderFront(nil)
        settings.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === settings, model.previewText != nil else { return }
        showPanel()
        canvas.performTool("快捷键")
    }
    private var placement = PanelPlacement(sizing: PanelSizing(nine: false))
    private var placementKey = ""
    private var wingScope = ""
    private var wingPortrait = false
    private var previewPlacements = [String: PanelPlacement]()
    private var sizeTitle: String { placement.sizing.title }
    private var previewHeight: CGFloat { model.previewText == nil ? 0 : 48 }

    private func loadPlacement(on screen: NSScreen) {
        wingScope = model.geometryLayout + "."
        wingPortrait = screen.frame.height > screen.frame.width
        placementKey = PanelPlacement.key(layout: model.geometryLayout, screen: screen.frame)
        // Seed a new number/symbol page from its letter keyboard until adjusted.
        var source = placementKey
        if model.board == .digits || model.board == .symbols,
           previewPlacements[source] == nil, kEldenKeyboardDefaults.data(forKey: source) == nil {
            source = PanelPlacement.key(layout: model.prefs.geometryBase, screen: screen.frame)
        }
        placement = previewPlacements[source] ?? PanelPlacement.load(
            source, nine: model.usesNineSize, from: kEldenKeyboardDefaults)
    }

    private func savePlacement() {
        if model.previewText != nil { previewPlacements[placementKey] = placement }
        else { placement.save(placementKey, to: kEldenKeyboardDefaults) }
        headerBar?.setSizeTitle(sizeTitle)
    }

    // Commit only completed user gestures, never AppKit's intermediate rotation frames.
    private func commitFrame(_ frame: CGRect, limit: CGRect, resized: Bool, right: Bool?) {
        if let right {
            guard model.previewText == nil else { return }
            WingGeometry(screen: limit, right: right, scope: wingScope, portraitOverride: wingPortrait)
                .save(frame, to: kEldenKeyboardDefaults)
        } else {
            placement.record(frame, in: limit.insetBy(dx: -8, dy: -8),
                             resized: resized, previewHeight: previewHeight)
            savePlacement()
            positionGrip()
            if panel.isVisible && model.previewText == nil && !screenLocked && !model.prefs.split {
                windowAvoidance.keyboardFrameDidChange(
                    panel: panel, grip: gripPanel, mode: model.prefs.effectiveWindowAvoidance
                )
            }
        }
    }

    private func restoredWing(in frame: CGRect, right: Bool) -> CGRect {
        WingGeometry(screen: frame, right: right, scope: wingScope, portraitOverride: wingPortrait)
            .restored(kEldenKeyboardDefaults)
    }

    private func preferredSize(for screen: NSScreen) -> NSSize {
        let frame = screen.visibleFrame
        let sizing = placement.sizing
        var size = sizing.preset.size(for: frame.size, nine: model.usesNineSize,
                                      touch: model.usesTouchSize, numberRow: model.prefs.numberRow)
        if sizing.usingCustom, let custom = sizing.custom { size = custom }
        size.height += previewHeight
        return KeyboardGeometry.fit(size, in: frame.insetBy(dx: 8, dy: 8).size,
                                    nine: model.usesNineSize, touch: model.usesTouchSize, previewHeight: previewHeight)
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
        if !connected && autoEnabled && !screenLocked {
            resetFocus()
        }
        if CommandLine.arguments.contains("--input-status") {
            kEldenKeyboardDefaults.set(connected, forKey: "ExternalKeyboardConnected")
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
    private var editorTap = EditorTap()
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
        if let rightPanel, rightPanel.isVisible && rightPanel.frame.contains(appKitPoint) { return true }
        if handles.contains(where: { $0.bar.isVisible && $0.bar.frame.contains(appKitPoint) }) { return true }
        if let pill = lockPillPanel, pill.isVisible && pill.frame.contains(appKitPoint) { return true }
        if let win = settings, win.isVisible && win.frame.contains(appKitPoint) { return true }
        return false
    }

    private func cancelClickFollowUp(clearRetap: Bool = false) {
        pendingClickFollowUp?.cancel()
        pendingClickFollowUp = nil
        if clearRetap {
            editorTap.cancel()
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
        if model.previewText == nil {
            let app = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
                ?? NSWorkspace.shared.frontmostApplication
            windowAvoidance.noteActiveApplication(app)
            if panel.isVisible && !screenLocked && !model.prefs.split {
                windowAvoidance.applyAutomaticIfNeeded(
                    panel: panel, grip: gripPanel, mode: model.prefs.effectiveWindowAvoidance
                )
            }
        }
        if screenLocked && !Self.isLoginWindowOrLockedSession() {
            onScreenUnlocked()
        }
        guard !sleeping, !screenLocked, autoEnabled || panel.isVisible else { return }
        checkFocus()
    }

    private func resetFocus() {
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

    private func installClickMonitor() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .scrollWheel]) { [weak self] event in
            let loc = NSEvent.mouseLocation
            let type = event.type
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.screenLocked && !Self.isLoginWindowOrLockedSession() {
                    self.onScreenUnlocked()
                }
                guard !self.sleeping, !self.screenLocked,
                      self.autoEnabled || self.panel.isVisible else { return }
                switch type {
                case .leftMouseDown:
                    self.cancelClickFollowUp(clearRetap: true)
                    self.editorTap.start(loc)
                    return
                case .leftMouseDragged:
                    self.editorTap.moved(loc)
                    return
                case .leftMouseUp:
                    guard self.editorTap.finish(loc) else { return }
                default:
                    self.cancelClickFollowUp(clearRetap: true)
                    return
                }
                if self.isPointInsideOwnPanels(loc) { return }
                if self.autoEnabled && !self.externalConnected {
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
    }

    private func startFocusChecks() {
        IOHIDManagerSetDeviceMatching(keyboards, ["DeviceUsagePage": 1, "DeviceUsage": 6] as CFDictionary)
        IOHIDManagerScheduleWithRunLoop(keyboards, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        if CommandLine.arguments.contains("--input-status") {
            kEldenKeyboardDefaults.set(false, forKey: "ExternalKeyboardConnected")
        }
        refreshKeyboards()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            center.addObserver(self, selector: #selector(focusActivityChanged(_:)), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(activeApplicationChanged(_:)),
                           name: NSWorkspace.didActivateApplicationNotification, object: nil)
        installClickMonitor()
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
            installClickMonitor()
            resetFocus()
            if CommandLine.arguments.contains("--input-status"),
               var status = kEldenKeyboardDefaults.dictionary(forKey: "LastInputStatus") {
                status["axTrusted"] = allowed
                status["postAccess"] = CGPreflightPostEventAccess()
                kEldenKeyboardDefaults.set(status, forKey: "LastInputStatus")
            }
            NSLog("[EldenKeyboard] AutoShow AX=%d", allowed ? 1 : 0)
        }
        // Keep AX secure-input sampling active even while an external keyboard is connected;
        // automatic display is suppressed below so manual show in password fields stays secure.
        guard allowed, !Self.isLoginWindowOrLockedSession(),
              let app = NSWorkspace.shared.frontmostApplication else { return }
        if target != app {
            cancelClickFollowUp(clearRetap: true)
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
            var outside = false
            if case .editor(let item, _) = result, let candidate = retapCandidate {
                let frame = item.elementFrame()
                hitRetap = matchesRetapPoint(candidate.point, frame: frame) {
                    item.containsHitTestPoint(candidate.point)
                }
                outside = frame != nil && !hitRetap
            }
            DispatchQueue.main.async { [weak self, nextProbe, hitRetap, outside, retapCandidate] in
                guard let self else { return }
                self.checking = false
                guard self.epoch == ticket, !self.sleeping, !self.screenLocked,
                      !Self.isLoginWindowOrLockedSession(),
                      NSWorkspace.shared.frontmostApplication == self.target else { return }
                self.probe = nextProbe
                self.applyFocus(result, pid: pid, retapCandidate: retapCandidate,
                                hitRetap: hitRetap, outside: outside)
            }
        }
    }

    // Only apply a sample after checking the foreground app and probe generation.
    private func applyFocus(_ result: InputFocus<AXUIElement>, pid: pid_t,
                            retapCandidate: RetapTracker<AXUIElement>.Candidate? = nil,
                            hitRetap: Bool = false, outside: Bool = false) {
        // Keep the keyboard out of the way of settings, except when naming a shortcut.
        if let settings, settings.isVisible, !settings.isMiniaturized,
           settings.isKeyWindow || NSApp.isActive, model.editing == nil { return }
        var editor: AXUIElement?
        switch result {
        case .unavailable:
            if focus.unavailable() == .hide { hidePanel() }
            return
        case .outside:
            setSecure(false)
        case .editor(let item,let secure):
            editor = item
            setSecure(secure)
        }
        let retained = editor != nil && editor == lastEditor
        if editor != lastEditor {
            retap.clear()
            model.focusChanged(to: pid, attaching: lastEditor == nil && editor != nil)
            lastEditor = editor
        }
        guard autoEnabled, !externalConnected else { return }
        if focus.automatic, retained, outside, panel.isVisible, let candidate = retapCandidate,
           retap.consumeOutside(candidate, now: ProcessInfo.processInfo.systemUptime) {
            dismissManually()
            return
        }
        if let candidate = retapCandidate, let editor,
           retap.consumeIfValid(candidate: candidate, hitEditor: hitRetap, sampled: editor,
                                     policy: focus, now: ProcessInfo.processInfo.systemUptime) {
            focus.clearDismissedForRetap()
        }
        switch focus.update(editor, visible: panel.isVisible) {
        case .show: showPanel()
        case .hide: hidePanel()
        case .none: break
        }
    }

    private func dismissManually() {
        cancelClickFollowUp(clearRetap: true)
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
        if managedByHost {
            let ppid = getppid()
            if ppid > 1 {
                let src = DispatchSource.makeProcessSource(identifier: ppid, eventMask: .exit, queue: .main)
                src.setEventHandler {
                    NSApp.terminate(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { _exit(0) }
                }
                src.resume()
                parentDeathSource = src
            }
        }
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
        installTerminationSignalHandler()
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
            self, selector: #selector(handleExternalHide),
            name: NSNotification.Name("org.elden.EldenKeyboard.hide"), object: nil
        )
        dnc.addObserver(
            self, selector: #selector(handleReloadPacks),
            name: EldenPluginPaths.reloadSlotsNotificationName, object: nil
        )
        dnc.addObserver(
            self, selector: #selector(handleReloadPacks),
            name: EldenPluginPaths.reloadNotificationName, object: nil
        )
        dnc.addObserver(
            self, selector: #selector(handleReloadPacks),
            name: EldenPluginPaths.safeModeNotificationName, object: nil
        )
        dnc.addObserver(
            self, selector: #selector(handleExternalAutoShow(_:)),
            name: NSNotification.Name("org.elden.EldenKeyboard.setAutoShow"), object: nil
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
        model.secure = value
        model.panel = ""
        canvas.switchPage()
        fitPanel(animate: false)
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

    private func installTerminationSignalHandler() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            self?.handleTerminationSignal()
        }
        source.resume()
        sigtermSource = source
    }

    private func handleTerminationSignal() {
        sigtermSource?.cancel()
        sigtermSource = nil
        shortcutPress.stop()
        if model.previewText == nil {
            windowAvoidance.restoreAllSynchronously(expandOnHide: model.prefs.effectiveExpandWindowOnHide)
        }
        exit(0)
    }

    func applicationWillTerminate(_ notification: Notification) {
        sigtermSource?.cancel()
        sigtermSource = nil
        shortcutPress.stop()
        if model.previewText != nil { return }
        windowAvoidance.restoreAllSynchronously(expandOnHide: model.prefs.effectiveExpandWindowOnHide)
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

    private func changePresentation() {
        let screen = panel.screen
        let visible = panel.isVisible
        hidePanel()
        let center = NotificationCenter.default
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            center.removeObserver(self, name: name, object: panel)
        }
        center.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        gripPanel?.contentView = nil
        gripPanel = nil
        corners.removeAll()
        handles.removeAll()
        rightPanel = nil
        model.refreshOpacity = nil
        buildPanel(on: screen)
        if visible { showPanel() }
    }

    private func makeThemeContainer(for theme: KeyboardThemeSpec, size sz: NSSize, split: Bool) -> NSView {
        if split { return NSView(frame: NSRect(origin: .zero, size: sz)) }
        let forcedApp = theme.forcedAppearanceName.flatMap(NSAppearance.init(named:))
        let effectiveApp = forcedApp ?? panel?.effectiveAppearance ?? NSApp.effectiveAppearance
        let isDark = effectiveApp.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let palette = theme.palette(isDark: isDark)
        let corner = theme.clampedPanelCornerRadius
        switch theme.material {
        case .glass:
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: sz))
                glass.cornerRadius = corner
                glass.autoresizingMask = [.width, .height]
                return glass
            }
            #endif
            let vfx = NSVisualEffectView(frame: NSRect(origin: .zero, size: sz))
            vfx.material = .hudWindow
            vfx.blendingMode = .behindWindow
            vfx.state = .active
            vfx.wantsLayer = true
            vfx.layer?.cornerRadius = corner
            vfx.layer?.masksToBounds = true
            vfx.autoresizingMask = [.width, .height]
            return vfx
        case .frosted:
            let vfx = NSVisualEffectView(frame: NSRect(origin: .zero, size: sz))
            vfx.material = .hudWindow
            vfx.blendingMode = .behindWindow
            vfx.state = .active
            vfx.appearance = forcedApp
            vfx.wantsLayer = true
            vfx.layer?.cornerRadius = corner
            vfx.layer?.masksToBounds = true
            if let br = palette.panelBorder {
                vfx.layer?.borderColor = br.nsColor.cgColor
                vfx.layer?.borderWidth = 0.8
            }
            vfx.autoresizingMask = [.width, .height]
            if let bg = palette.panelBackground {
                let tintView = NSView(frame: NSRect(origin: .zero, size: sz))
                tintView.identifier = NSUserInterfaceItemIdentifier("elden-theme-tint")
                tintView.wantsLayer = true
                tintView.layer?.backgroundColor = bg.nsColor.cgColor
                tintView.autoresizingMask = [.width, .height]
                vfx.addSubview(tintView)
            }
            return vfx
        case .transparent, .solid:
            let view = NSView(frame: NSRect(origin: .zero, size: sz))
            view.appearance = forcedApp
            view.wantsLayer = true
            view.layer?.cornerRadius = corner
            view.layer?.masksToBounds = true
            view.layer?.backgroundColor = (palette.panelBackground ?? .gray(0.0, theme.material == .transparent ? 0.08 : 0.94)).nsColor.cgColor
            if let br = palette.panelBorder {
                view.layer?.borderColor = br.nsColor.cgColor
                view.layer?.borderWidth = theme.material == .transparent ? 0.9 : 0.65
            }
            view.autoresizingMask = [.width, .height]
            return view
        }
    }

    private func applyTheme(_ loaded: LoadedTheme) {
        activeThemeMaterial = loaded.spec.material
        canvas?.activeTheme = loaded.spec
        canvas?.sound.setCustomSoundURL(loaded.soundURL)
        let forcedApp = loaded.spec.forcedAppearanceName.flatMap(NSAppearance.init(named:))
        panel?.appearance = forcedApp
        rightPanel?.appearance = forcedApp
        (canvas?.superview as? KeyboardContentView)?.themeSpec = loaded.spec
        (rightPanel?.contentView as? KeyboardContentView)?.themeSpec = loaded.spec
        model.refreshOpacity?(model.transparency)
        if !model.prefs.split, let p = panel, let content = canvas?.superview {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *), let oldGlass = p.contentView as? NSGlassEffectView {
                oldGlass.contentView = nil
            }
            #endif
            content.removeFromSuperview()
            content.removeConstraints(content.constraints.filter { $0.firstItem === content && $0.secondItem == nil })
            content.translatesAutoresizingMaskIntoConstraints = true
            content.autoresizingMask = [.width, .height]
            let newContainer = makeThemeContainer(for: loaded.spec, size: p.frame.size, split: false)
            content.frame = NSRect(origin: .zero, size: newContainer.bounds.size)
            #if compiler(>=6.2)
            if #available(macOS 26.0, *), let glass = newContainer as? NSGlassEffectView {
                glass.contentView = content
            } else {
                newContainer.addSubview(content)
            }
            #else
            newContainer.addSubview(content)
            #endif
            p.contentView = newContainer
            p.appearance = forcedApp
            newContainer.layoutSubtreeIfNeeded()
            p.invalidateShadow()
        }
        canvas?.recomputeRects()
        canvas?.redraw()
        headerBar?.needsDisplay = true
        rightPanel?.contentView?.needsDisplay = true
    }

    private func buildPanel(on display: NSScreen? = nil) {
        let screen = display ?? NSScreen.main ?? NSScreen.screens.first!
        let split = model.prefs.split
        loadPlacement(on: screen)
        let sz = split ? restoredWing(in: screen.visibleFrame, right: false).size
                       : preferredSize(for: screen)
        let origin = placement.frame(size: sz, in: screen.visibleFrame).origin
        func makePanel() -> FloatingKeyboardPanel {
            let p = FloatingKeyboardPanel(
                contentRect: NSRect(origin: origin, size: sz),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = !split
            p.isFloatingPanel = true
            p.hidesOnDeactivate = false
            p.canBecomeVisibleWithoutLogin = model.previewText == nil
            p.level = model.previewText == nil ? NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow))) : .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

            return p
        }
        let p = makePanel()
        let other = split ? makePanel() : nil
        rightPanel = other
        let loadedTheme = model.activeTheme
        activeThemeMaterial = loadedTheme.spec.material
        let forcedApp = loadedTheme.spec.forcedAppearanceName.flatMap(NSAppearance.init(named:))
        p.appearance = forcedApp
        other?.appearance = forcedApp
        let container = makeThemeContainer(for: loadedTheme.spec, size: sz, split: split)

        let preview = model.previewText != nil
        let resultH = previewHeight
        let headerH: CGFloat = 44
        let keyHeight = sz.height - headerH - resultH
        let hb = HeaderBarView(
            frame: NSRect(x: 0, y: keyHeight, width: sz.width, height: headerH), model: model)
        hb.autoresizingMask = [.width, .minYMargin]
        model.updatePageSize(for: sz.width)
        hb.setSizeTitle(sizeTitle)
        let commit: (CGRect, CGRect, Bool, Bool?) -> Void = { [weak self] frame, limit, resized, right in
            self?.commitFrame(frame, limit: limit, resized: resized, right: right)
        }
        let cv = FullKeyboardCanvasView(frame: NSRect(x: 0, y: 0, width: sz.width, height: keyHeight), preview: preview)
        cv.autoresizingMask = [.width, .height]
        cv.model = model
        if let other {
            let rv = RightKeyboardView(frame: cv.frame)
            rv.autoresizingMask = cv.autoresizingMask
            cv.attachRight(rv)
            let rh = HeaderBarView(frame: hb.frame, model: model, right: true)
            rh.autoresizingMask = hb.autoresizingMask
            let right = KeyboardContentView(frame: NSRect(origin: .zero, size: sz))
            right.split = true
            right.themeSpec = loadedTheme.spec
            right.addSubview(rh)
            right.addSubview(rv)
            other.contentView = right
        }
        // Apply only to the typing surfaces. Drag handles have independent windows.
        model.refreshOpacity = { [weak self, weak p, weak other] percent in
            let active = self?.model.activeTheme.spec
            let themeMul = active?.clampedPanelOpacity ?? 1.0
            let alpha: CGFloat
            if active?.material == .transparent {
                alpha = max(0.92, themeMul)
            } else {
                alpha = max(0.18, KeyboardTransparency.opacity(percent) * themeMul)
            }
            p?.alphaValue = alpha
            other?.alphaValue = alpha
        }
        model.themeChanged = { [weak self] loaded in
            self?.applyTheme(loaded)
        }
        model.geometryChanged = { [weak self] in self?.refit() }
        model.customLayoutChanged = { [weak self] in
            self?.canvas?.switchPage()
            self?.refit()
        }
        model.contentPacksChanged = { [weak self] _ in
            guard let self, let cv = self.canvas else { return }
            loadLexicon(for: cv)
            cv.switchPage()
        }
        model.refreshOpacity?(model.transparency)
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
                self?.presentSettings(tab: 4)
                if id == "添加快捷键" { self?.model.editing = Shortcut() }
            case "输入名称": self?.togglePanel()
            case "结束命名": self?.hidePanel()
            case "退出试打" where preview: NSApp.terminate(nil)
            case "收起": self?.dismissManually()
            case "设置": self?.openSettings()
            case "快捷栏设置": self?.presentSettings(tab: 3)
            case "重启输入法": self?.restartKeyboard()
            case "授权": self?.openAccessibilitySettings()
            case "尺寸": self?.cycleSize()
            case "切换全拼尺寸": self?.toggleTouchCompactSize()
            case "输入源提示":
                if let name = self?.model.sourceName { self?.shortcutNotice("输入源：" + name) }
            case WindowAvoidanceTool.id: self?.fitFrontmostWindowManually()
            default: break
            }
        }
        model.changed = { [weak self, weak cv, weak hb] previous in
            guard let self, let cv else { return }
            let prefs = self.model.prefs
            if prefs.split != previous.split {
                self.changePresentation()
                return
            }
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
            if prefs.activeBoard != previous.activeBoard { self.model.panel = "" }
            if prefs.activeBoard != previous.activeBoard || prefs.numberRow != previous.numberRow
                || prefs.effectiveFullStyle != previous.effectiveFullStyle
                || prefs.effectiveTouchStyle != previous.effectiveTouchStyle
                || prefs.effectiveSymbolStyle != previous.effectiveSymbolStyle
                || prefs.effectiveSelectionStyle != previous.effectiveSelectionStyle
                || prefs.enabledLeftChinIDs != previous.enabledLeftChinIDs
                || prefs.enabledRightChinIDs != previous.enabledRightChinIDs
                || prefs.shortcuts != previous.shortcuts
                || prefs.voice != previous.voice
                || prefs.alternate != previous.alternate || prefs.traditional != previous.traditional
                || prefs.fuzzy != previous.fuzzy || prefs.glide != previous.glide
            {
                cv.switchPage()
            }
            if prefs.effectiveWindowAvoidance != previous.effectiveWindowAvoidance,
               self.model.previewText == nil, !self.screenLocked, self.panel.isVisible, !prefs.split
            {
                if prefs.effectiveWindowAvoidance == .off {
                    self.windowAvoidance.keyboardDidHide(
                        panel: self.panel, mode: .off, expandOnHide: prefs.effectiveExpandWindowOnHide
                    )
                } else {
                    self.windowAvoidance.applyAutomaticIfNeeded(
                        panel: self.panel, grip: self.gripPanel, mode: prefs.effectiveWindowAvoidance
                    )
                }
            }
            if !self.model.secure && (
                prefs.geometryLayout != previous.geometryLayout
                || prefs.effectiveTouchStyle != previous.effectiveTouchStyle
                || (prefs.usesTouchSize && prefs.numberRow != previous.numberRow)
            ) {
                self.fitPanel(animate: true)
            }
        }
        if let lexicon = canvas?.lexicon {
            cv.lexicon = lexicon
        } else {
            loadLexicon(for: cv)
        }

        let content = KeyboardContentView(frame: NSRect(origin: .zero, size: sz))
        content.split = split
        content.nine = model.usesNineSize
        content.themeSpec = loadedTheme.spec
        content.autoresizingMask = [.width, .height]
        content.addSubview(hb)
        content.addSubview(cv)
        let pad = NSHostingView(rootView: ShortcutPad(model: model))
        pad.sizingOptions = []
        pad.frame = cv.frame
        pad.autoresizingMask = [.width, .height]
        pad.isHidden = true
        content.addSubview(pad)
        let rightPad = other.map { wing in
            let pad = NSHostingView(rootView: ShortcutPad(right: true, model: model))
            pad.sizingOptions = []
            pad.frame = cv.frame
            pad.autoresizingMask = [.width, .height]
            pad.isHidden = true
            wing.contentView?.addSubview(pad)
            return pad
        }
        model.showPad = { [weak self, weak pad, weak cv, weak rightPad] visible in
            cv?.rightView?.isHidden = visible
            rightPad?.isHidden = !visible
            self?.shortcutPress.stop()
            self?.model.shortcutNotice = nil
            cv?.isHidden = visible
            pad?.isHidden = !visible
        }
        model.shortcutDown = { [weak self] in self?.runShortcut($0, owner: $1) }
        if preview {
            let result = NSHostingView(rootView: PreviewResult(model: model))
            result.frame = NSRect(x: 0, y: hb.frame.maxY, width: sz.width, height: resultH)
            result.autoresizingMask = [.width, .minYMargin]
            content.addSubview(result)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(refit),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        self.panel = p
        self.headerBar = hb
        self.canvas = cv
        if let other {
            p.contentView = content
            for (wing, right) in [(p, false), (other, true)] {
                let bar = makePanel()
                bar.setFrame(WingGeometry.handleFrame(wing.frame), display: false)
                let handle = KeyboardGrip(frame: CGRect(origin: .zero, size: KeyboardGeometry.gripSize))
                handle.onCommit = commit
                handle.rightWing = right
                handle.onChange = { [weak self] in self?.updateGeometry() }
                bar.contentView = handle
                handles.append((wing, bar))
                corners.append(handle)
                installCorners(in: wing.contentView!, right: right)
            }
            fitPanel(animate: false)
            return
        }
        for corner in KeyboardGeometry.Corner.allCases {
            let view = KeyboardGrip(frame: NSRect(x: corner.left ? 0 : sz.width - 26,
                                                  y: corner.top ? sz.height - 26 : 0, width: 26, height: 26))
            view.corner = corner
            view.nine = model.usesNineSize
            view.touch = model.usesTouchSize
            view.previewHeight = resultH
            view.toolTip = "拖动调整键盘大小"
            view.autoresizingMask = [corner.left ? .maxXMargin : .minXMargin,
                                     corner.top ? .minYMargin : .maxYMargin]
            view.onChange = { [weak self] in
                guard let self else { return }
                self.positionGrip()
                if self.panel.isVisible && self.model.previewText == nil && !self.screenLocked && !self.model.prefs.split {
                    self.windowAvoidance.keyboardFrameDidChange(
                        panel: self.panel, grip: self.gripPanel, mode: self.model.prefs.effectiveWindowAvoidance
                    )
                }
            }
            view.onCommit = commit
            corners.append(view)
            content.addSubview(view)
        }
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), let glass = container as? NSGlassEffectView {
            glass.contentView = content
        } else {
            container.addSubview(content)
        }
        #else
        container.addSubview(content)
        #endif
        p.contentView = container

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
        grip.onCommit = commit
        grip.onChange = { [weak self] in
            guard let self else { return }
            self.positionGrip()
            if self.panel.isVisible && self.model.previewText == nil && !self.screenLocked && !self.model.prefs.split {
                self.windowAvoidance.keyboardFrameDidChange(
                    panel: self.panel, grip: self.gripPanel, mode: self.model.prefs.effectiveWindowAvoidance
                )
            }
        }
        grip.onRelease = { [weak self] in
            guard let self else { return }
            self.positionGrip()
            if self.model.previewText == nil && !self.screenLocked && !self.model.prefs.split {
                self.windowAvoidance.keyboardFrameDidChange(
                    panel: self.panel, grip: self.gripPanel, mode: self.model.prefs.effectiveWindowAvoidance
                )
            }
        }
        windowAvoidance.onActiveWindowFittedChanged = { [weak self] fitted in
            guard let self else { return }
            if self.model.windowFitted != fitted {
                self.model.windowFitted = fitted
                self.canvas?.redraw()
            }
        }
        windowAvoidance.noteActiveApplication(NSWorkspace.shared.frontmostApplication)
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(positionGrip), name: name, object: p)
        }
    }

    private func installCorners(in content: NSView, right: Bool) {
        for corner in KeyboardGeometry.Corner.allCases {
            let grip = KeyboardGrip(frame: CGRect(x:corner.left ? 0 : content.bounds.width-26,
                y:corner.top ? content.bounds.height-26 : 0,width:26,height:26))
            grip.corner = corner
            grip.onCommit = { [weak self] frame, limit, resized, side in
                self?.commitFrame(frame, limit: limit, resized: resized, right: side)
            }
            grip.rightWing = right
            grip.autoresizingMask = [corner.left ? .maxXMargin : .minXMargin,
                                     corner.top ? .minYMargin : .maxYMargin]
            grip.toolTip = "拖动调整这一侧的宽高"
            grip.onChange = { [weak self] in self?.updateGeometry() }
            corners.append(grip)
            content.addSubview(grip)
        }
    }

    private func updateGeometry() {
        guard let rightPanel else { return }
        for (wing,bar) in handles {
            let frame = WingGeometry.handleFrame(wing.frame)
            if bar.frame != frame { bar.setFrame(frame,display:false) }
        }
        model.updatePageSize(for:2*min(panel.frame.width,rightPanel.frame.width))
        canvas.updateWings(left: panel.frame, right: rightPanel.frame)
    }

    @objc private func positionGrip() {
        guard rightPanel == nil, !grip.dragging, let screen = panel.screen ?? NSScreen.main else { return }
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

    @objc private func handleExternalAutoShow(_ notification: Notification) {
        let enabled: Bool
        if let val = notification.userInfo?["enabled"] as? Bool {
            enabled = val
        } else {
            kEldenKeyboardDefaults.synchronize()
            enabled = kEldenKeyboardDefaults.object(forKey: "AutoShowOnFocus") as? Bool ?? true
        }
        if model.prefs.auto != enabled {
            model.prefs.auto = enabled
        }
    }

    private func updateIcon() {
        guard let btn = statusItem?.button else { return }
        let needsTrust = autoEnabled && !trusted && !panel.isVisible
        let ownerLabel = managedByHost
            ? ((CommandLine.arguments.first?.contains("/EldenCenter.app/") == true || Bundle.main.bundlePath.contains("/EldenCenter.app")) ? "EldenCenter" : "EldenStatus")
            : "EldenKeyboard"
        btn.toolTip = needsTrust
            ? "EldenKeyboard（请在“系统与App保护覆盖”中授权 \(ownerLabel)，右键打开授权页）"
            : (panel.isVisible ? "收起键盘" : "显示键盘")
        let name = panel.isVisible
            ? "keyboard.chevron.compact.down"
            : (needsTrust ? "keyboard.badge.exclamationmark" : "keyboard")
        btn.image = NSImage(systemSymbolName: name, accessibilityDescription: "EldenKeyboard")
        btn.image?.isTemplate = true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !screenLocked && !panel.isVisible && settings?.isKeyWindow != true { showPanel() }
        return false
    }

    @objc private func refit() {
        fitPanel(animate: false, notifyWindowAvoidance: false)
        if model.previewText == nil && !screenLocked && !model.prefs.split {
            windowAvoidance.screenParametersDidChange(
                panel: panel, grip: gripPanel, mode: model.prefs.effectiveWindowAvoidance
            )
        }
    }

    private func fitPanel(animate: Bool, notifyWindowAvoidance: Bool = true) {
        guard let panel, let screen = panel.screen ?? NSScreen.main else { return }
        if grip.dragging { grip.end() }
        for view in corners where view.dragging { view.end() }
        loadPlacement(on: screen)
        (canvas.superview as? KeyboardContentView)?.nine = model.usesNineSize
        if let rightPanel {
            let f = screen.visibleFrame
            (rightPanel.contentView as? KeyboardContentView)?.nine = model.usesNineSize
            panel.setFrame(restoredWing(in: f, right: false), display: false)
            rightPanel.setFrame(restoredWing(in: f, right: true), display: false)
            updateGeometry()
            if screenLocked { showLockPill() }
            return
        }
        for corner in corners {
            corner.nine = model.usesNineSize
            corner.touch = model.usesTouchSize
        }
        let compactNow = model.usesTouchSize && !placement.sizing.usingCustom && placement.sizing.preset == .compact
        if model.touchCompact != compactNow {
            model.touchCompact = compactNow
            if model.board == .touch && !model.prefs.split { canvas.switchPage() }
        }
        headerBar.setSizeTitle(sizeTitle)
        let frame = placement.frame(size: preferredSize(for: screen), in: screen.visibleFrame)
        if panel.frame != frame {
            let motion = animate && panel.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            panel.setFrame(frame, display: true, animate: motion)
        }
        positionGrip()
        if notifyWindowAvoidance && panel.isVisible && model.previewText == nil && !screenLocked {
            windowAvoidance.keyboardFrameDidChange(
                panel: panel, grip: gripPanel, mode: model.prefs.effectiveWindowAvoidance
            )
        }
        if screenLocked { showLockPill() }
    }

    private func fitFrontmostWindowManually() {
        guard model.previewText == nil, !screenLocked, panel.isVisible else { return }
        if model.prefs.split {
            shortcutNotice("分体键盘浮于两侧，无需避让窗口")
            return
        }
        windowAvoidance.toggleFitFrontmostWindow(
            panel: panel, grip: gripPanel, expandOnHide: model.prefs.effectiveExpandWindowOnHide
        ) { [weak self] feedback in
            self?.shortcutNotice(feedback.message)
        }
    }

    private func showPanel() {
        model.manuallyShown = !focus.automatic
        cancelClickFollowUp(clearRetap: true)
        refit()
        if model.previewText == nil {
            canvas.inputSourceChanged()
            headerBar.refreshTrustState()
        }
        panel.orderFrontRegardless()
        if let rightPanel {
            rightPanel.orderFrontRegardless()
            for (wing, bar) in handles {
                if bar.parent == nil { wing.addChildWindow(bar, ordered: .above) }
                bar.orderFrontRegardless()
            }
        } else {
            positionGrip()
            if gripPanel.parent == nil { panel.addChildWindow(gripPanel, ordered: .above) }
            gripPanel.orderFrontRegardless()
        }
        updateIcon()
        if model.previewText == nil && !screenLocked && !model.prefs.split {
            windowAvoidance.noteActiveApplication(NSWorkspace.shared.frontmostApplication)
            windowAvoidance.applyAutomaticIfNeeded(
                panel: panel, grip: gripPanel, mode: model.prefs.effectiveWindowAvoidance
            )
        }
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
        shortcutPress.stop()
        lockPanel.hide()
        trustPollTimer?.invalidate()
        trustPollTimer = nil
        canvas.cleanup()
        if grip.dragging { grip.end() }
        for corner in corners where corner.dragging { corner.end() }
        if model.previewText == nil {
            windowAvoidance.keyboardDidHide(
                panel: panel, mode: model.prefs.effectiveWindowAvoidance,
                expandOnHide: model.prefs.effectiveExpandWindowOnHide
            )
        }
        for (wing, bar) in handles {
            if bar.parent != nil { wing.removeChildWindow(bar) }
            bar.orderOut(nil)
        }
        rightPanel?.orderOut(nil)
        if let gripPanel {
            if gripPanel.parent != nil { panel.removeChildWindow(gripPanel) }
            gripPanel.orderOut(nil)
        }
        panel.orderOut(nil)
        updateIcon()
    }

    private func togglePanel() {
        if panel.isVisible { dismissManually() } else { showPanel() }
    }

    private func cycleSize() {
        if model.prefs.split { openSettings(); return }
        placement.sizing.cycle()
        savePlacement()
        fitPanel(animate: true)
    }

    private func toggleTouchCompactSize() {
        guard model.board == .touch, !model.prefs.split, !model.secure, model.usesTouchSize else { return }
        let shrinking = placement.sizing.usingCustom || placement.sizing.preset != .compact
        placement.sizing.usingCustom = false
        placement.sizing.preset = shrinking ? .compact : .standard
        model.touchCompact = shrinking
        savePlacement()
        canvas.switchPage()
        fitPanel(animate: true)
        shortcutNotice(shrinking ? "全拼：手机小尺寸" : "全拼：标准尺寸")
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
            if !model.prefs.split { s.target = self; menu.addItem(s) }

            let preferences = NSMenuItem(title:"键盘设置…",action:#selector(openSettings),keyEquivalent:",")
            preferences.target = self
            menu.addItem(preferences)
            let auto = NSMenuItem(title: "输入时自动显示", action: #selector(menuAuto), keyEquivalent: "")
            auto.target = self
            auto.state = autoEnabled ? .on : .off
            menu.addItem(auto)
            if autoEnabled && externalConnected {
                let paused = NSMenuItem(title: "已连接实体键盘，暂停自动显示", action: nil, keyEquivalent: "")
                paused.isEnabled = false
                menu.addItem(paused)
            }
            if autoEnabled || !KernelHidBridge.shared.isConnected {
                let ax = NSMenuItem(title: AXIsProcessTrusted() ? "系统与App保护覆盖已授权" : "打开系统与App保护覆盖授权页…", action: #selector(menuAX), keyEquivalent: "")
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
    @objc private func handleExternalHide() { hidePanel() }
    @objc private func handleReloadPacks() { model.reloadPacks() }
    @objc private func menuSize()   { cycleSize(); if !panel.isVisible { showPanel() } }
    @objc private func menuAX()     { openAccessibilitySettings() }
    @objc private func menuQuit()   { NSApp.terminate(nil) }
}
