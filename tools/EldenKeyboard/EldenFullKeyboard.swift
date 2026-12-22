// SPDX-License-Identifier: BSD-2-Clause-Patent
// EldenKeyboard.app v2.1 — Standalone Full 6-Row Mac Liquid Glass Floating Virtual Keyboard
// for Lenovo Legion Y700 Gen 4 (TB322FC / elden) bare-metal macOS 27.3.
//
// Features:
//   - Non-activating draggable floating NSPanel (never steals text focus; never auto-blocks on launch)
//   - Big unmistakable top-right X close button, size presets, shortcut strip, mute toggle
//   - Tactile visual feedback: guaranteed >=130 ms press highlight + floating enlarged keycap callout
//     bubble above the tapped key + optional crisp click sound
//   - Full 6-row ANSI Mac layout: Esc/F1..F12/Del, ` 1..0 - = Backspace, Tab Q..P [ ] \,
//     Caps A..L ; ' Enter, Shift Z../ Shift, Globe(中/英) Ctrl Opt Cmd Space Cmd Opt Left Up Down Right
//   - macOS SCIM Pinyin-safe CGEventPost (12 ms realistic key press pulse + ANSI keyboardType=40)
//   - Carbon TIS direct input-source cycling for 🌐 中/英

import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import CoreGraphics
import Foundation

// MARK: - Key Specification

private enum KeyAction {
    case vk(CGKeyCode)
    case modifier(ModKind)
    case capsLock
    case globe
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

private struct KeyDef {
    let id: String
    let label: String
    let shiftLabel: String?
    let secondaryTop: String?
    let weight: CGFloat
    let action: KeyAction
    let style: KeyStyle
    let repeatable: Bool

    init(
        _ id: String,
        _ label: String,
        shift: String? = nil,
        top: String? = nil,
        w: CGFloat = 1.0,
        action: KeyAction,
        style: KeyStyle = .normal,
        repeat rep: Bool = false
    ) {
        self.id = id
        self.label = label
        self.shiftLabel = shift
        self.secondaryTop = top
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

// MARK: - Lightweight Synthesized Key Click Sound (Zero External Audio Files)

private final class KeyClickPlayer {
    var enabled: Bool = true
    private let queue = DispatchQueue(label: "org.elden.keyboard.sound", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var clickBuf: AVAudioPCMBuffer?

    init() {
        queue.async { [weak self] in self?.setup() }
    }

    private func setup() {
        let eng = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let sr: Double = 44100
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1) else { return }
        let frames = AVAudioFrameCount(sr * 0.008) // 8 ms crisp damped mechanical click
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return }
        buf.frameLength = frames
        if let ch = buf.floatChannelData?[0] {
            for i in 0..<Int(frames) {
                let t = Double(i) / sr
                let env = exp(-t * 520.0)
                let wave = sin(2.0 * .pi * 1650.0 * t) * 0.65 + sin(2.0 * .pi * 3400.0 * t) * 0.35
                ch[i] = Float(wave * env * 0.22)
            }
        }
        eng.attach(node)
        eng.connect(node, to: eng.mainMixerNode, format: fmt)
        eng.prepare()
        try? eng.start()
        self.engine = eng
        self.player = node
        self.clickBuf = buf
    }

    func playClick() {
        guard enabled else { return }
        queue.async { [weak self] in
            guard let self, let eng = self.engine, let node = self.player, let buf = self.clickBuf else { return }
            if !eng.isRunning { try? eng.start() }
            if !node.isPlaying { node.play() }
            node.scheduleBuffer(buf, at: nil, options: .interrupts, completionHandler: nil)
        }
    }
}

// MARK: - Carbon Input Source Helper (🌐 中/英)

private final class InputSourceHelper {
    static func currentShortBadge() -> String {
        guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else {
            return "🌐"
        }
        let sid = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
        let lower = sid.lowercased()
        if lower.contains("pinyin") || lower.contains("chinese") || lower.contains("zh") ||
           lower.contains("scim") || lower.contains("rime") || lower.contains("squirrel") || lower.contains("wubi") {
            return "中"
        }
        return "EN"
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

// MARK: - SCIM-Safe Key Event Injector (CGEventPost)

private final class KeyInjector {
    private let queue = DispatchQueue(label: "org.elden.keyboard.post", qos: .userInteractive)

    func tapKey(_ vk: CGKeyCode, flags: CGEventFlags = []) {
        queue.async {
            let src = CGEventSource(stateID: .hidSystemState)
            // ANSI physical keyboard type (40) ensures HIToolbox & SCIM Pinyin resolve US ANSI layout cleanly.
            src?.keyboardType = 40

            let modVks: [(CGEventFlags, CGKeyCode)] = [
                (.maskCommand, CGKeyCode(kVK_Command)),
                (.maskShift, CGKeyCode(kVK_Shift)),
                (.maskAlternate, CGKeyCode(kVK_Option)),
                (.maskControl, CGKeyCode(kVK_Control)),
            ]
            for (f, mvk) in modVks where flags.contains(f) {
                if let e = CGEvent(keyboardEventSource: src, virtualKey: mvk, keyDown: true) {
                    e.type = .flagsChanged
                    e.flags = flags
                    e.post(tap: .cghidEventTap)
                }
            }
            if let down = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: true) {
                if !flags.isEmpty { down.flags = flags }
                down.post(tap: .cghidEventTap)
            }
            // 12 ms realistic key-down hold so HIToolbox / SCIM Pinyin never drops a 0-us pulse.
            usleep(12_000)
            if let up = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: false) {
                if !flags.isEmpty { up.flags = flags }
                up.post(tap: .cghidEventTap)
            }
            for (f, mvk) in modVks.reversed() where flags.contains(f) {
                if let e = CGEvent(keyboardEventSource: src, virtualKey: mvk, keyDown: false) {
                    e.type = .flagsChanged
                    e.flags = []
                    e.post(tap: .cghidEventTap)
                }
            }
        }
    }

    func toggleCapsLock() {
        tapKey(CGKeyCode(kVK_CapsLock), flags: [])
    }
}

// MARK: - Full 6-Row ANSI Mac Layout Builder

private enum FullMacLayout {
    static let rows: [[KeyDef]] = [
        [
            KeyDef("esc", "esc", w: 1.25, action: .vk(CGKeyCode(kVK_Escape)), style: .function),
            KeyDef("f1",  "F1",  w: 1.0, action: .vk(CGKeyCode(kVK_F1)),  style: .function),
            KeyDef("f2",  "F2",  w: 1.0, action: .vk(CGKeyCode(kVK_F2)),  style: .function),
            KeyDef("f3",  "F3",  w: 1.0, action: .vk(CGKeyCode(kVK_F3)),  style: .function),
            KeyDef("f4",  "F4",  w: 1.0, action: .vk(CGKeyCode(kVK_F4)),  style: .function),
            KeyDef("f5",  "F5",  w: 1.0, action: .vk(CGKeyCode(kVK_F5)),  style: .function),
            KeyDef("f6",  "F6",  w: 1.0, action: .vk(CGKeyCode(kVK_F6)),  style: .function),
            KeyDef("f7",  "F7",  w: 1.0, action: .vk(CGKeyCode(kVK_F7)),  style: .function),
            KeyDef("f8",  "F8",  w: 1.0, action: .vk(CGKeyCode(kVK_F8)),  style: .function),
            KeyDef("f9",  "F9",  w: 1.0, action: .vk(CGKeyCode(kVK_F9)),  style: .function),
            KeyDef("f10", "F10", w: 1.0, action: .vk(CGKeyCode(kVK_F10)), style: .function),
            KeyDef("f11", "F11", w: 1.0, action: .vk(CGKeyCode(kVK_F11)), style: .function),
            KeyDef("f12", "F12", w: 1.0, action: .vk(CGKeyCode(kVK_F12)), style: .function),
            KeyDef("del", "⌦",   w: 1.45, action: .vk(CGKeyCode(kVK_ForwardDelete)), style: .function, repeat: true),
        ],
        [
            KeyDef("grave", "`", shift: "~", top: "~", action: .vk(CGKeyCode(kVK_ANSI_Grave))),
            KeyDef("n1",    "1", shift: "!", top: "!", action: .vk(CGKeyCode(kVK_ANSI_1))),
            KeyDef("n2",    "2", shift: "@", top: "@", action: .vk(CGKeyCode(kVK_ANSI_2))),
            KeyDef("n3",    "3", shift: "#", top: "#", action: .vk(CGKeyCode(kVK_ANSI_3))),
            KeyDef("n4",    "4", shift: "$", top: "$", action: .vk(CGKeyCode(kVK_ANSI_4))),
            KeyDef("n5",    "5", shift: "%", top: "%", action: .vk(CGKeyCode(kVK_ANSI_5))),
            KeyDef("n6",    "6", shift: "^", top: "^", action: .vk(CGKeyCode(kVK_ANSI_6))),
            KeyDef("n7",    "7", shift: "&", top: "&", action: .vk(CGKeyCode(kVK_ANSI_7))),
            KeyDef("n8",    "8", shift: "*", top: "*", action: .vk(CGKeyCode(kVK_ANSI_8))),
            KeyDef("n9",    "9", shift: "(", top: "(", action: .vk(CGKeyCode(kVK_ANSI_9))),
            KeyDef("n0",    "0", shift: ")", top: ")", action: .vk(CGKeyCode(kVK_ANSI_0))),
            KeyDef("minus", "-", shift: "_", top: "_", action: .vk(CGKeyCode(kVK_ANSI_Minus))),
            KeyDef("equal", "=", shift: "+", top: "+", action: .vk(CGKeyCode(kVK_ANSI_Equal))),
            KeyDef("bs",    "⌫", w: 1.7, action: .vk(CGKeyCode(kVK_Delete)), style: .function, repeat: true),
        ],
        [
            KeyDef("tab", "⇥", w: 1.5, action: .vk(CGKeyCode(kVK_Tab)), style: .function),
            KeyDef("q", "q", shift: "Q", action: .vk(CGKeyCode(kVK_ANSI_Q))),
            KeyDef("w", "w", shift: "W", action: .vk(CGKeyCode(kVK_ANSI_W))),
            KeyDef("e", "e", shift: "E", action: .vk(CGKeyCode(kVK_ANSI_E))),
            KeyDef("r", "r", shift: "R", action: .vk(CGKeyCode(kVK_ANSI_R))),
            KeyDef("t", "t", shift: "T", action: .vk(CGKeyCode(kVK_ANSI_T))),
            KeyDef("y", "y", shift: "Y", action: .vk(CGKeyCode(kVK_ANSI_Y))),
            KeyDef("u", "u", shift: "U", action: .vk(CGKeyCode(kVK_ANSI_U))),
            KeyDef("i", "i", shift: "I", action: .vk(CGKeyCode(kVK_ANSI_I))),
            KeyDef("o", "o", shift: "O", action: .vk(CGKeyCode(kVK_ANSI_O))),
            KeyDef("p", "p", shift: "P", action: .vk(CGKeyCode(kVK_ANSI_P))),
            KeyDef("lb", "[", shift: "{", top: "{", action: .vk(CGKeyCode(kVK_ANSI_LeftBracket))),
            KeyDef("rb", "]", shift: "}", top: "}", action: .vk(CGKeyCode(kVK_ANSI_RightBracket))),
            KeyDef("bsl", "\\", shift: "|", top: "|", w: 1.2, action: .vk(CGKeyCode(kVK_ANSI_Backslash))),
        ],
        [
            KeyDef("caps", "⇪", w: 1.75, action: .capsLock, style: .function),
            KeyDef("a", "a", shift: "A", action: .vk(CGKeyCode(kVK_ANSI_A))),
            KeyDef("s", "s", shift: "S", action: .vk(CGKeyCode(kVK_ANSI_S))),
            KeyDef("d", "d", shift: "D", action: .vk(CGKeyCode(kVK_ANSI_D))),
            KeyDef("f", "f", shift: "F", action: .vk(CGKeyCode(kVK_ANSI_F))),
            KeyDef("g", "g", shift: "G", action: .vk(CGKeyCode(kVK_ANSI_G))),
            KeyDef("h", "h", shift: "H", action: .vk(CGKeyCode(kVK_ANSI_H))),
            KeyDef("j", "j", shift: "J", action: .vk(CGKeyCode(kVK_ANSI_J))),
            KeyDef("k", "k", shift: "K", action: .vk(CGKeyCode(kVK_ANSI_K))),
            KeyDef("l", "l", shift: "L", action: .vk(CGKeyCode(kVK_ANSI_L))),
            KeyDef("semi", ";", shift: ":", top: ":", action: .vk(CGKeyCode(kVK_ANSI_Semicolon))),
            KeyDef("quot", "'", shift: "\"", top: "\"", action: .vk(CGKeyCode(kVK_ANSI_Quote))),
            KeyDef("ret", "⏎", w: 1.95, action: .vk(CGKeyCode(kVK_Return)), style: .accent),
        ],
        [
            KeyDef("lshift", "⇧", w: 2.25, action: .modifier(.shift), style: .function),
            KeyDef("z", "z", shift: "Z", action: .vk(CGKeyCode(kVK_ANSI_Z))),
            KeyDef("x", "x", shift: "X", action: .vk(CGKeyCode(kVK_ANSI_X))),
            KeyDef("c", "c", shift: "C", action: .vk(CGKeyCode(kVK_ANSI_C))),
            KeyDef("v", "v", shift: "V", action: .vk(CGKeyCode(kVK_ANSI_V))),
            KeyDef("b", "b", shift: "B", action: .vk(CGKeyCode(kVK_ANSI_B))),
            KeyDef("n", "n", shift: "N", action: .vk(CGKeyCode(kVK_ANSI_N))),
            KeyDef("m", "m", shift: "M", action: .vk(CGKeyCode(kVK_ANSI_M))),
            KeyDef("comma", ",", shift: "<", top: "<", action: .vk(CGKeyCode(kVK_ANSI_Comma))),
            KeyDef("dot",   ".", shift: ">", top: ">", action: .vk(CGKeyCode(kVK_ANSI_Period))),
            KeyDef("slash", "/", shift: "?", top: "?", action: .vk(CGKeyCode(kVK_ANSI_Slash))),
            KeyDef("rshift", "⇧", w: 2.45, action: .modifier(.shift), style: .function),
        ],
        [
            KeyDef("globe", "🌐", w: 1.25, action: .globe, style: .function),
            KeyDef("lctrl", "⌃",  w: 1.05, action: .modifier(.ctrl), style: .function),
            KeyDef("lopt",  "⌥",  w: 1.05, action: .modifier(.opt),  style: .function),
            KeyDef("lcmd",  "⌘",  w: 1.25, action: .modifier(.cmd),  style: .function),
            KeyDef("space", "空格", w: 4.55, action: .vk(CGKeyCode(kVK_Space)), style: .space, repeat: true),
            KeyDef("rcmd",  "⌘",  w: 1.15, action: .modifier(.cmd),  style: .function),
            KeyDef("ropt",  "⌥",  w: 1.00, action: .modifier(.opt),  style: .function),
            KeyDef("left",  "←",  w: 0.85, action: .vk(CGKeyCode(kVK_LeftArrow)),  style: .function, repeat: true),
            KeyDef("up",    "↑",  w: 0.85, action: .vk(CGKeyCode(kVK_UpArrow)),    style: .function, repeat: true),
            KeyDef("down",  "↓",  w: 0.85, action: .vk(CGKeyCode(kVK_DownArrow)),  style: .function, repeat: true),
            KeyDef("right", "→",  w: 0.85, action: .vk(CGKeyCode(kVK_RightArrow)), style: .function, repeat: true),
        ],
    ]
}

// MARK: - Non-Activating Floating Panel & Key Pop-Up Callout Overlay

private final class FloatingKeyboardPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class KeyCalloutPopup {
    private let panel: FloatingKeyboardPanel
    private let label = NSTextField(labelWithString: "")
    private var hideTimer: Timer?

    init() {
        let p = FloatingKeyboardPanel(
            contentRect: NSRect(x: 0, y: 0, width: 58, height: 58),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let bg = NSView(frame: NSRect(x: 0, y: 0, width: 58, height: 58))
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 14
        bg.layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.92).cgColor
        bg.layer?.borderWidth = 1.0
        bg.layer?.borderColor = NSColor.white.withAlphaComponent(0.45).cgColor

        label.font = NSFont.systemFont(ofSize: 26, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 12, width: 58, height: 34)
        bg.addSubview(label)
        p.contentView = bg
        self.panel = p
    }

    func show(text: String, aboveScreenRect keyScreenRect: NSRect) {
        hideTimer?.invalidate()
        label.stringValue = text
        let w: CGFloat = max(56, min(110, CGFloat(text.count) * 18 + 30))
        let h: CGFloat = 56
        let x = keyScreenRect.midX - w / 2
        let y = keyScreenRect.maxY + 6
        panel.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
        if let bg = panel.contentView {
            bg.frame = NSRect(x: 0, y: 0, width: w, height: h)
            label.frame = NSRect(x: 0, y: (h - 34) / 2, width: w, height: 34)
        }
        panel.orderFrontRegardless()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 0.14, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.panel.orderOut(nil) }
        }
    }

    func hideNow() {
        hideTimer?.invalidate()
        panel.orderOut(nil)
    }
}

// MARK: - Interactive Key Grid Canvas (Instant 130ms Highlight + Pop-Up Bubble + Click Sound)

@MainActor
private final class FullKeyboardCanvasView: NSView {
    private let injector = KeyInjector()
    private let sound = KeyClickPlayer()
    private let callout = KeyCalloutPopup()
    private var modStates: [ModKind: StickyState] = [
        .shift: .off, .ctrl: .off, .opt: .off, .cmd: .off
    ]
    private var lastModTapTime: [ModKind: TimeInterval] = [:]
    private var capsOn: Bool = false
    private var pressedKeyId: String? = nil
    private var isMouseDown: Bool = false
    private var pressFlashTimer: Timer?
    private var keyRects: [(KeyDef, CGRect)] = []
    private var repeatStartTimer: Timer?
    private var repeatTickTimer: Timer?
    private var globeBadge: String = InputSourceHelper.currentShortBadge()

    var soundEnabled: Bool {
        get { sound.enabled }
        set { sound.enabled = newValue }
    }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(inputSourceChanged),
            name: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil
        )
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    @objc private func inputSourceChanged() {
        globeBadge = InputSourceHelper.currentShortBadge()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        recomputeRects()
    }

    private func recomputeRects() {
        keyRects.removeAll(keepingCapacity: true)
        let rows = FullMacLayout.rows
        let padX: CGFloat = 10
        let padY: CGFloat = 8
        let gapX: CGFloat = 5
        let gapY: CGFloat = 5
        let availW = max(100, bounds.width - padX * 2)
        let availH = max(80, bounds.height - padY * 2)

        let rowWeights: [CGFloat] = [0.74, 1.0, 1.0, 1.0, 1.0, 1.05]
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

    private func isShiftVisual() -> Bool {
        return (modStates[.shift] != .off) || capsOn
    }

    private func currentFlags() -> CGEventFlags {
        var f: CGEventFlags = []
        for m in ModKind.allCases {
            if modStates[m] != .off { f.insert(m.flag) }
        }
        return f
    }

    private func clearOneShotModifiers() {
        var changed = false
        for m in ModKind.allCases {
            if modStates[m] == .oneShot {
                modStates[m] = .off
                changed = true
            }
        }
        if changed { needsDisplay = true }
    }

    private func hitKeyAndRect(at pt: CGPoint) -> (KeyDef, CGRect)? {
        for (k, rect) in keyRects {
            if rect.insetBy(dx: -2, dy: -2).contains(pt) { return (k, rect) }
        }
        return nil
    }

    private func stopRepeat() {
        repeatStartTimer?.invalidate(); repeatStartTimer = nil
        repeatTickTimer?.invalidate(); repeatTickTimer = nil
    }

    private func displayText(for key: KeyDef) -> String {
        switch key.action {
        case .globe:
            return "🌐 \(globeBadge)"
        default:
            if let sl = key.shiftLabel {
                let isLetter = key.label.count == 1 && key.label.first!.isLetter
                let useShift = isLetter ? isShiftVisual() : (modStates[.shift] != .off)
                return useShift ? sl : key.label
            }
            return key.label
        }
    }

    private func triggerKey(_ key: KeyDef) {
        switch key.action {
        case .vk(let vk):
            let flags = currentFlags()
            injector.tapKey(vk, flags: flags)
            clearOneShotModifiers()

        case .modifier(let m):
            let now = CACurrentMediaTime()
            let last = lastModTapTime[m] ?? 0
            let cur = modStates[m] ?? .off
            switch cur {
            case .off:
                modStates[m] = .oneShot
            case .oneShot:
                modStates[m] = ((now - last) < 0.40) ? .locked : .off
            case .locked:
                modStates[m] = .off
            }
            lastModTapTime[m] = now
            needsDisplay = true

        case .capsLock:
            capsOn.toggle()
            injector.toggleCapsLock()
            needsDisplay = true

        case .globe:
            InputSourceHelper.cycleInputSource()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                self?.globeBadge = InputSourceHelper.currentShortBadge()
                self?.needsDisplay = true
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        stopRepeat()
        pressFlashTimer?.invalidate()
        pressFlashTimer = nil
        isMouseDown = true

        let pt = convert(event.locationInWindow, from: nil)
        guard let (key, rect) = hitKeyAndRect(at: pt) else { return }

        pressedKeyId = key.id
        sound.playClick()
        // Immediate visual draw so the press highlight paints on the very next frame!
        displayIfNeeded()
        needsDisplay = true

        // Pop-up magnified keycap bubble above the tapped key (like iPadOS)
        if key.style != .space, let w = window {
            let winRect = convert(rect, to: nil)
            let screenRect = w.convertToScreen(winRect)
            callout.show(text: displayText(for: key), aboveScreenRect: screenRect)
        }

        triggerKey(key)

        if key.repeatable, case .vk(let vk) = key.action {
            repeatStartTimer = Timer.scheduledTimer(withTimeInterval: 0.38, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isMouseDown, self.pressedKeyId == key.id else { return }
                    self.repeatTickTimer = Timer.scheduledTimer(withTimeInterval: 0.055, repeats: true) { [weak self] _ in
                        Task { @MainActor [weak self] in
                            guard let self, self.isMouseDown, self.pressedKeyId == key.id else { return }
                            self.sound.playClick()
                            self.injector.tapKey(vk, flags: self.currentFlags())
                        }
                    }
                }
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        isMouseDown = false
        stopRepeat()
        // Hold the highlight for >=130 ms even on quick 20 ms finger taps so visual feedback is unmistakable!
        pressFlashTimer?.invalidate()
        let capturedId = pressedKeyId
        pressFlashTimer = Timer.scheduledTimer(withTimeInterval: 0.13, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isMouseDown, self.pressedKeyId == capturedId else { return }
                self.pressedKeyId = nil
                self.needsDisplay = true
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if keyRects.isEmpty { recomputeRects() }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let shiftActive = (modStates[.shift] != .off)

        for (key, rect) in keyRects {
            let pressed = (pressedKeyId == key.id)
            var sticky: StickyState = .off
            if case .modifier(let m) = key.action { sticky = modStates[m] ?? .off }
            if case .capsLock = key.action { sticky = capsOn ? .locked : .off }

            let drawRect = pressed ? rect.insetBy(dx: 1.5, dy: 1.5) : rect
            let radius: CGFloat = min(9.0, drawRect.height * 0.24)
            let path = NSBezierPath(roundedRect: drawRect, xRadius: radius, yRadius: radius)

            let bg: NSColor
            if pressed {
                bg = NSColor.systemBlue.withAlphaComponent(0.95)
            } else if sticky == .locked {
                bg = NSColor.systemBlue.withAlphaComponent(0.88)
            } else if sticky == .oneShot {
                bg = NSColor.systemBlue.withAlphaComponent(0.55)
            } else {
                switch key.style {
                case .accent:
                    bg = NSColor.systemBlue.withAlphaComponent(isDark ? 0.78 : 0.85)
                case .function:
                    bg = isDark
                        ? NSColor(white: 0.20, alpha: 0.72)
                        : NSColor(white: 0.84, alpha: 0.78)
                case .normal, .space:
                    bg = isDark
                        ? NSColor(white: 0.30, alpha: 0.76)
                        : NSColor(white: 0.99, alpha: 0.86)
                }
            }
            bg.setFill()
            path.fill()

            let border = pressed
                ? NSColor.white.withAlphaComponent(0.85)
                : (isDark ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.14))
            border.setStroke()
            path.lineWidth = pressed ? 1.5 : 0.75
            path.stroke()

            let textColor: NSColor
            if pressed || sticky != .off || key.style == .accent {
                textColor = .white
            } else {
                textColor = isDark ? NSColor(white: 0.96, alpha: 1.0) : NSColor(white: 0.08, alpha: 1.0)
            }

            let mainText = displayText(for: key)
            let fontSize: CGFloat = min(17.0, max(11.0, drawRect.height * (key.style == .function ? 0.34 : 0.42)))
            let font = NSFont.systemFont(ofSize: fontSize, weight: (pressed || key.style != .normal) ? .semibold : .regular)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: textColor,
            ]
            let sz = (mainText as NSString).size(withAttributes: attrs)
            let yOffset: CGFloat = (key.secondaryTop != nil && !shiftActive) ? 3.5 : 0.0
            let tx = drawRect.midX - sz.width / 2
            let ty = drawRect.midY - sz.height / 2 + yOffset
            (mainText as NSString).draw(at: NSPoint(x: tx, y: ty), withAttributes: attrs)

            if let top = key.secondaryTop, !shiftActive {
                let topAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: max(9.0, drawRect.height * 0.23), weight: .regular),
                    .foregroundColor: textColor.withAlphaComponent(0.55),
                ]
                (top as NSString).draw(
                    at: NSPoint(x: drawRect.minX + 5, y: drawRect.minY + 3),
                    withAttributes: topAttrs
                )
            }

            if sticky == .locked {
                let dotRect = CGRect(x: drawRect.maxX - 9, y: drawRect.minY + 5, width: 4.5, height: 4.5)
                NSColor.white.setFill()
                NSBezierPath(ovalIn: dotRect).fill()
            }
        }
    }

    func cleanup() {
        stopRepeat()
        pressFlashTimer?.invalidate()
        callout.hideNow()
    }
}

// MARK: - Top Draggable Title + Shortcut + Sound + Big Close Bar

@MainActor
private final class HeaderBarView: NSView {
    var onClose: (() -> Void)?
    var onCycleSize: (() -> Void)?
    var onToggleSound: (() -> Bool)?
    var onShortcut: ((CGKeyCode, CGEventFlags) -> Void)?
    var onOpenAccessibility: (() -> Void)?

    private var dragStartScreen: NSPoint = .zero
    private var windowStartOrigin: NSPoint = .zero
    private let trustBtn = NSButton()
    private let sizeBtn = NSButton()
    private let soundBtn = NSButton()

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        buildControls()
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    private func makePill(_ title: String, action: Selector, width: CGFloat? = nil, tint: NSColor? = nil) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .small
        b.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        b.translatesAutoresizingMaskIntoConstraints = false
        if let tint { b.contentTintColor = tint }
        if let w = width { b.widthAnchor.constraint(equalToConstant: w).isActive = true }
        return b
    }

    private func buildControls() {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        let grip = NSTextField(labelWithString: "⠿ Elden 全键键盘")
        grip.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        grip.textColor = .secondaryLabelColor
        stack.addArrangedSubview(grip)

        stack.addArrangedSubview(makePill("⌘C", action: #selector(doCopy)))
        stack.addArrangedSubview(makePill("⌘V", action: #selector(doPaste)))
        stack.addArrangedSubview(makePill("⌘A", action: #selector(doAll)))
        stack.addArrangedSubview(makePill("⌘Z", action: #selector(doUndo)))
        stack.addArrangedSubview(makePill("⌘W", action: #selector(doCloseTab)))

        trustBtn.title = "⚠ 点此开启辅助功能"
        trustBtn.bezelStyle = .rounded
        trustBtn.controlSize = .small
        trustBtn.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        trustBtn.contentTintColor = .systemOrange
        trustBtn.target = self
        trustBtn.action = #selector(doOpenAX)
        trustBtn.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(trustBtn)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        stack.addArrangedSubview(spacer)

        soundBtn.title = "🔊"
        soundBtn.bezelStyle = .rounded
        soundBtn.controlSize = .small
        soundBtn.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        soundBtn.target = self
        soundBtn.action = #selector(doToggleSound)
        stack.addArrangedSubview(soundBtn)

        sizeBtn.title = "尺寸: 标准"
        sizeBtn.bezelStyle = .rounded
        sizeBtn.controlSize = .small
        sizeBtn.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        sizeBtn.target = self
        sizeBtn.action = #selector(doCycleSize)
        stack.addArrangedSubview(sizeBtn)

        let closeBtn = makePill("✕ 关闭", action: #selector(doClose), width: 64, tint: .systemRed)
        closeBtn.font = NSFont.systemFont(ofSize: 12, weight: .bold)
        stack.addArrangedSubview(closeBtn)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
        refreshTrustState()
    }

    func refreshTrustState() {
        trustBtn.isHidden = AXIsProcessTrusted()
    }

    func setSizeTitle(_ label: String) {
        sizeBtn.title = "尺寸: \(label)"
    }

    @objc private func doCopy()        { onShortcut?(CGKeyCode(kVK_ANSI_C), .maskCommand) }
    @objc private func doPaste()       { onShortcut?(CGKeyCode(kVK_ANSI_V), .maskCommand) }
    @objc private func doAll()         { onShortcut?(CGKeyCode(kVK_ANSI_A), .maskCommand) }
    @objc private func doUndo()        { onShortcut?(CGKeyCode(kVK_ANSI_Z), .maskCommand) }
    @objc private func doCloseTab()    { onShortcut?(CGKeyCode(kVK_ANSI_W), .maskCommand) }
    @objc private func doCycleSize()   { onCycleSize?() }
    @objc private func doClose()       { onClose?() }
    @objc private func doOpenAX()      { onOpenAccessibility?() }
    @objc private func doToggleSound() {
        let on = onToggleSound?() ?? true
        soundBtn.title = on ? "🔊" : "🔇"
    }

    override func mouseDown(with event: NSEvent) {
        guard let w = window else { return }
        dragStartScreen = NSEvent.mouseLocation
        windowStartOrigin = w.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard let w = window else { return }
        let cur = NSEvent.mouseLocation
        w.setFrameOrigin(NSPoint(
            x: windowStartOrigin.x + (cur.x - dragStartScreen.x),
            y: windowStartOrigin.y + (cur.y - dragStartScreen.y)
        ))
    }
}

// MARK: - Window Controller & App Delegate

private enum PanelSizePreset: Int, CaseIterable {
    case compact = 0
    case standard = 1
    case wide = 2

    var title: String {
        switch self {
        case .compact:  return "紧凑"
        case .standard: return "标准"
        case .wide:     return "宽屏"
        }
    }

    func size(for screen: NSScreen) -> NSSize {
        let vf = screen.visibleFrame
        switch self {
        case .compact:
            return NSSize(width: min(vf.width - 32, 740), height: min(vf.height * 0.36, 295))
        case .standard:
            return NSSize(width: min(vf.width - 28, 920), height: min(vf.height * 0.40, 345))
        case .wide:
            return NSSize(width: min(vf.width - 20, 1140), height: min(vf.height * 0.44, 385))
        }
    }
}

@main
@MainActor
final class EldenKeyboardAppDelegate: NSObject, NSApplicationDelegate {
    private var panel: FloatingKeyboardPanel!
    private var headerBar: HeaderBarView!
    private var canvas: FullKeyboardCanvasView!
    private var statusItem: NSStatusItem?
    private let shortcutInjector = KeyInjector()
    private var sizePreset: PanelSizePreset = .standard
    private var trustPollTimer: Timer?

    static func main() {
        let app = NSApplication.shared
        let delegate = EldenKeyboardAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildPanel()
        buildStatusItem()
        NSLog("[EldenKeyboard] v2.1 Full 6-Row Mac Liquid Glass ready (AXTrusted=%d)", AXIsProcessTrusted() ? 1 : 0)
    }

    func applicationWillTerminate(_ notification: Notification) {
        canvas.cleanup()
    }

    private func buildPanel() {
        let screen = NSScreen.main ?? NSScreen.screens.first!
        let sz = sizePreset.size(for: screen)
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
        p.level = .floating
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

        let headerH: CGFloat = 36
        let hb = HeaderBarView(frame: NSRect(x: 0, y: sz.height - headerH, width: sz.width, height: headerH))
        hb.autoresizingMask = [.width, .minYMargin]
        hb.onClose = { [weak self] in self?.hidePanel() }
        hb.onCycleSize = { [weak self] in self?.cycleSize() }
        hb.onShortcut = { [weak self] vk, flags in self?.shortcutInjector.tapKey(vk, flags: flags) }
        hb.onOpenAccessibility = { [weak self] in self?.openAccessibilitySettings() }

        let cv = FullKeyboardCanvasView(frame: NSRect(x: 0, y: 0, width: sz.width, height: sz.height - headerH))
        cv.autoresizingMask = [.width, .height]
        hb.onToggleSound = { [weak cv] in
            guard let cv else { return true }
            cv.soundEnabled.toggle()
            return cv.soundEnabled
        }

        container.addSubview(hb)
        container.addSubview(cv)
        p.contentView = container

        self.panel = p
        self.headerBar = hb
        self.canvas = cv
    }

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = item.button {
            btn.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "EldenKeyboard")
            btn.image?.isTemplate = true
            btn.target = self
            btn.action = #selector(statusClicked(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
            btn.toolTip = "Elden 全键软键盘（左键显隐 / 右键菜单）"
        }
        statusItem = item
    }

    private func updateIcon() {
        guard let btn = statusItem?.button else { return }
        let name = panel.isVisible ? "keyboard.chevron.compact.down" : "keyboard"
        btn.image = NSImage(systemSymbolName: name, accessibilityDescription: "EldenKeyboard")
        btn.image?.isTemplate = true
    }

    private func showPanel() {
        headerBar.refreshTrustState()
        panel.orderFrontRegardless()
        updateIcon()
        if !AXIsProcessTrusted() && trustPollTimer == nil {
            trustPollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] t in
                Task { @MainActor [weak self] in
                    guard let self else { t.invalidate(); return }
                    self.headerBar.refreshTrustState()
                    if AXIsProcessTrusted() {
                        t.invalidate()
                        self.trustPollTimer = nil
                    }
                }
            }
        }
    }

    private func hidePanel() {
        canvas.cleanup()
        panel.orderOut(nil)
        updateIcon()
    }

    private func togglePanel() {
        if panel.isVisible { hidePanel() } else { showPanel() }
    }

    private func cycleSize() {
        let all = PanelSizePreset.allCases
        sizePreset = all[(sizePreset.rawValue + 1) % all.count]
        headerBar.setSizeTitle(sizePreset.title)
        let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first!
        let newSz = sizePreset.size(for: screen)
        let oldF = panel.frame
        let newX = min(max(oldF.midX - newSz.width / 2, screen.visibleFrame.minX + 8),
                       screen.visibleFrame.maxX - newSz.width - 8)
        let newY = min(max(oldF.minY, screen.visibleFrame.minY + 8),
                       screen.visibleFrame.maxY - newSz.height - 8)
        panel.setFrame(NSRect(x: newX, y: newY, width: newSz.width, height: newSz.height), display: true, animate: true)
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
            let t = NSMenuItem(title: panel.isVisible ? "隐藏全键键盘" : "显示全键键盘", action: #selector(menuToggle), keyEquivalent: "")
            t.target = self; menu.addItem(t)

            let s = NSMenuItem(title: "切换尺寸（当前: \(sizePreset.title)）", action: #selector(menuSize), keyEquivalent: "")
            s.target = self; menu.addItem(s)

            let ax = NSMenuItem(title: AXIsProcessTrusted() ? "✓ 辅助功能已授权" : "打开辅助功能授权页…", action: #selector(menuAX), keyEquivalent: "")
            ax.target = self; ax.isEnabled = !AXIsProcessTrusted(); menu.addItem(ax)

            menu.addItem(.separator())
            let q = NSMenuItem(title: "退出 EldenKeyboard", action: #selector(menuQuit), keyEquivalent: "q")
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
