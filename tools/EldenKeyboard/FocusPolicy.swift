// SPDX-License-Identifier: BSD-2-Clause-Patent
// Called only for devices advertising a keyboard HID collection.
func isExternalKeyboard(transport: String, product: String, vendor: Int, device: Int) -> Bool {
    // The touch injector itself advertises a USB keyboard.
    if (vendor == 0x1af4 && device == 0x4b42) || product == "Elden Virtual Keyboard" { return false }
    if vendor == 0x22d9 && device == 0x3869 { return true } // detachable cover
    let bus = transport.lowercased()
    return bus.hasPrefix("bluetooth") || bus == "usb" || bus == "ble"
}

// Auto-opened windows follow focus. A manually opened keyboard stays pinned,
// and a dismissed one stays down until focus moves to a different control.
struct FocusPolicy<Element: Equatable> {
    enum Action { case show, hide, none }
    private var current: Element?
    private var dismissed: Element?
    private var automatic = false
    private var missed = 0
    private var timeouts = 0

    // A fallback shown before permission is granted must never become pinned.
    // Manual mode (!auto) and explicit --show still open even with an external keyboard.
    mutating func launch(auto: Bool, trusted: Bool, arguments: [String], external: Bool = false) -> Action {
        if arguments.contains("--background") { return .none }
        if !auto || arguments.contains("--show") { return .show }
        if trusted || external { return .none }
        automatic = true
        return .show
    }

    mutating func manualHide() {
        dismissed = current
        automatic = false
    }
    mutating func suspendAutomatic() -> Action {
        let close = automatic
        automatic = false
        missed = 0
        timeouts = 0
        return close ? .hide : .none
    }
    mutating func reset() -> Action {
        let close = automatic
        self = Self()
        return close ? .hide : .none
    }
    // A slow app is not evidence that the user left a dismissed editor.
    mutating func unavailable() -> Action {
        timeouts += 1
        guard timeouts >= 4, automatic else { return .none }
        automatic = false
        return .hide
    }
    mutating func update(_ field: Element?, visible: Bool) -> Action {
        timeouts = 0
        guard let field else {
            // Debounce closing a visible panel, not re-entering a dismissed field.
            dismissed = nil
            current = nil
            missed += 1
            return missed >= 2 ? reset() : .none
        }
        missed = 0
        if current != field { dismissed = nil }
        current = field
        guard !visible, dismissed != field else { return .none }
        automatic = true
        return .show
    }
}

// Track lock-screen auto-open separately from manual lock-pill opens so
// connecting an external keyboard while locked hides only the automatic panel.
struct LockPanelPolicy {
    private(set) var openedForLock = false
    private(set) var autoOpened = false

    mutating func lock(external: Bool, visible: Bool) -> Bool {
        guard !external && !visible else { return false }
        openedForLock = true
        autoOpened = true
        return true
    }

    mutating func manualTap() {
        openedForLock = true
        autoOpened = false
    }

    mutating func hide() {
        autoOpened = false
    }

    mutating func externalConnected(locked: Bool) -> Bool {
        guard locked && autoOpened else { return false }
        autoOpened = false
        return true
    }

    mutating func unlock() -> Bool {
        let close = openedForLock
        openedForLock = false
        autoOpened = false
        return close
    }
}

/// Tracks virtual and system Caps Lock transitions cleanly (adapted from iDroid #5458):
/// drops repeated downs while Caps Lock is held, synchronizes external/system Caps Lock LED state,
/// and avoids double-inserting Shift when OS Caps Lock is already active.
struct CapsLockTracker: Equatable {
    private(set) var virtualOn = false
    private(set) var systemOn = false
    private(set) var keyHeld = false

    var effectiveOn: Bool { virtualOn || systemOn }

    /// Handle a Caps Lock key press. Drops repeats while held; returns true if state changed.
    @discardableResult
    mutating func pressDown(isRepeat: Bool = false) -> Bool {
        guard !isRepeat && !keyHeld else { return false }
        keyHeld = true
        virtualOn.toggle()
        return true
    }

    mutating func release() {
        keyHeld = false
    }

    mutating func resetVirtual() {
        virtualOn = false
        keyHeld = false
    }

    /// Synchronize observed OS alphaShift state (e.g. from a physical keyboard).
    /// Returns true if effective display state changed.
    @discardableResult
    mutating func syncSystemCapsLock(_ active: Bool) -> Bool {
        let before = effectiveOn
        if systemOn && !active {
            // Physical keyboard turned OS Caps Lock off: clear virtual latch too so LED turns off cleanly.
            virtualOn = false
        }
        systemOn = active
        return effectiveOn != before
    }

    /// Whether the virtual keyboard should add `.maskShift` to an alphabetic key tap.
    /// Never double-shift when OS Caps Lock is already active or when a shortcut modifier is held.
    func shouldInsertShiftForLetter(explicitShift: Bool, hasShortcutModifier: Bool) -> Bool {
        virtualOn && !systemOn && !explicitShift && !hasShortcutModifier
    }
}

/// Splits committed Unicode text into safe CGEvent UTF-16 chunks (<= 16 code units, strictly
/// under macOS's 20-UniChar CGEventKeyboardSetUnicodeString buffer cap), normalizing CRLF
/// so Return is never emitted twice and never splitting UTF-16 surrogate pairs (iDroid #2850/#5291).
enum UnicodeTextChunker {
    static let defaultMaxUTF16Units = 16

    static func chunks(of text: String, maxUnits: Int = defaultMaxUTF16Units) -> [[UInt16]] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let units = Array(normalized.utf16)
        guard !units.isEmpty else { return [] }
        let limit = max(2, maxUnits) // need at least 2 units to keep a surrogate pair intact
        var out: [[UInt16]] = []
        var i = 0
        while i < units.count {
            var end = min(i + limit, units.count)
            if end < units.count {
                let last = units[end - 1]
                // High surrogate (0xD800...0xDBFF) must stay paired with its trailing low surrogate.
                if last >= 0xD800 && last <= 0xDBFF {
                    end -= 1
                }
            }
            if end == i {
                // Edge case: degenerate limit; take 2 units if available.
                end = min(i + 2, units.count)
            }
            out.append(Array(units[i..<end]))
            i = end
        }
        return out
    }
}

/// Event-driven focus cadence policy: replaces unconditional 150 ms polling with
/// AXObserver/NSWorkspace/IOHIDManager callbacks plus an adaptive low-frequency
/// safety sweep (or 0 Hz pause when sleeping, locked, disabled, or external-suppressed).
struct FocusSchedulePolicy: Equatable {
    static let eventDebounce: Double = 0.025
    static let returnCheckDelay: Double = 0.060
    static let untrustedBackoff: Double = 1.5
    static let observerActiveVisible: Double = 0.45
    static let observerActiveHidden: Double = 1.2
    static let observerWebPending: Double = 0.30
    static let fallbackNoObserver: Double = 0.25

    static func sweepInterval(
        sleeping: Bool,
        screenLocked: Bool,
        autoEnabled: Bool,
        panelVisible: Bool,
        axTrusted: Bool,
        externalConnected: Bool,
        observerAttached: Bool,
        webPending: Bool
    ) -> Double? {
        if sleeping || screenLocked { return nil }
        if !autoEnabled && !panelVisible { return nil }
        if !axTrusted { return untrustedBackoff }
        if externalConnected && !panelVisible { return nil }
        if !observerAttached { return fallbackNoObserver }
        if webPending { return observerWebPending }
        return panelVisible ? observerActiveVisible : observerActiveHidden
    }
}

/// Single-instance launch guard compatible with intentional in-app restarts (`--replace-pid`)
/// and isolated `--preview-t9` preview processes.
struct SingleInstancePolicy: Equatable {
    enum LaunchAction: Equatable {
        case run
        case forwardAndExit(show: Bool)
    }

    static let replacePidFlag = "--replace-pid"
    static let previewFlag = "--preview-t9"

    static func replacedPid(in arguments: [String]) -> Int32? {
        guard let idx = arguments.firstIndex(of: replacePidFlag),
              arguments.indices.contains(idx + 1),
              let pid = Int32(arguments[idx + 1]), pid > 0 else { return nil }
        return pid
    }

    /// Parses Darwin `KERN_PROCARGS2` buffer (`int32 argc`, exec_path\0, NUL padding, argv[0..argc-1]).
    static func argvFromProcArgs2(_ bytes: [UInt8]) -> [String] {
        guard bytes.count >= 4 else { return [] }
        let argc = Int(Int32(bytes[0])
            | (Int32(bytes[1]) << 8)
            | (Int32(bytes[2]) << 16)
            | (Int32(bytes[3]) << 24))
        guard argc > 0, argc <= 1024 else { return [] }
        var i = 4
        while i < bytes.count && bytes[i] != 0 { i += 1 }
        while i < bytes.count && bytes[i] == 0 { i += 1 }
        var out: [String] = []
        out.reserveCapacity(min(argc, 16))
        while out.count < argc && i < bytes.count {
            let start = i
            while i < bytes.count && bytes[i] != 0 { i += 1 }
            if let s = String(bytes: bytes[start..<i], encoding: .utf8) {
                out.append(s)
            }
            if i < bytes.count { i += 1 }
        }
        return out
    }

    static func isPreviewProcArgs2(_ bytes: [UInt8]) -> Bool {
        argvFromProcArgs2(bytes).dropFirst().contains(previewFlag)
    }

    static func decide(
        myPid: Int32,
        runningPids: [Int32],
        arguments: [String]
    ) -> LaunchAction {
        let replacePid = replacedPid(in: arguments)
        let others = runningPids.filter { $0 != myPid && $0 != replacePid }
        guard !others.isEmpty else { return .run }
        let wantsShow = arguments.contains("--show") || !arguments.contains("--background")
        return .forwardAndExit(show: wantsShow)
    }
}

/// Rate-limits repeated blocking AXObserver attachment attempts for a PID whose
/// accessibility server rejected or failed registration, keeping the main actor responsive.
struct ObserverRetryGate: Equatable {
    static let defaultBackoff: Double = 5.0
    private(set) var failedPid: Int32 = 0
    private(set) var retryAfter: Double = 0

    func shouldAttempt(pid: Int32, now: Double) -> Bool {
        !(failedPid == pid && now < retryAfter)
    }

    mutating func recordFailure(pid: Int32, now: Double, backoff: Double = defaultBackoff) {
        failedPid = pid
        retryAfter = now + backoff
    }

    mutating func recordSuccess() {
        reset()
    }

    mutating func reset() {
        failedPid = 0
        retryAfter = 0
    }
}

/// Validates that an asynchronous AX focus probe completion still belongs to the
/// exact frontmost application and epoch that initiated the sample.
struct FocusSampleGuard: Equatable {
    static func accepts(
        ticket: Int,
        currentEpoch: Int,
        sampledPid: Int32,
        targetPid: Int32?,
        frontmostPid: Int32?,
        sleeping: Bool,
        screenLocked: Bool
    ) -> Bool {
        guard ticket == currentEpoch, !sleeping, !screenLocked else { return false }
        guard let targetPid, let frontmostPid else { return false }
        return sampledPid == targetPid && sampledPid == frontmostPid
    }
}
