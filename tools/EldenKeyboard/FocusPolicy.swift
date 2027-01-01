// SPDX-License-Identifier: BSD-2-Clause-Patent
import CoreGraphics
import Foundation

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
    private(set) var automatic = false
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
    func isDismissed(_ element: Element) -> Bool {
        dismissed == element
    }
    mutating func clearDismissedForRetap() {
        dismissed = nil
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

// Only a short press followed by release can dismiss a retained chat editor.
struct EditorTap {
    private var down: CGPoint?
    mutating func start(_ point: CGPoint) { down = point }
    mutating func cancel() { down = nil }
    mutating func moved(_ point: CGPoint) {
        if let down, hypot(point.x-down.x, point.y-down.y) > 12 { cancel() }
    }
    mutating func finish(_ point: CGPoint) -> Bool {
        moved(point)
        defer { cancel() }
        return down != nil
    }
}

/// Evaluates whether a screen click point belongs to the focused editor.
/// Uses the element's AX frame (expanded by `margin`) when available, and otherwise falls back
/// to an explicit AX hit-test callback. Never treats an unresolvable frame as a hit.
func matchesRetapPoint(_ pt: CGPoint, frame: CGRect?, margin: CGFloat = 10, fallbackHit: () -> Bool) -> Bool {
    if let rect = frame {
        return rect.insetBy(dx: -margin, dy: -margin).contains(pt)
    }
    return fallbackHit()
}

/// Tracks pending clicks on a manually dismissed editor using monotonic sequence numbers
/// and completion-time expiry validation so stale async AX probes never consume a newer click
/// or reopen the keyboard after expiry.
struct RetapTracker<Element: Equatable> {
    struct Candidate: Equatable, Sendable {
        let seq: UInt64
        let point: CGPoint
        let expiresAt: TimeInterval
    }

    private(set) var nextSeq: UInt64 = 0
    private(set) var pending: Candidate?

    @discardableResult
    mutating func recordClick(at point: CGPoint, now: TimeInterval, ttl: TimeInterval = 0.35) -> Candidate {
        nextSeq &+= 1
        let candidate = Candidate(seq: nextSeq, point: point, expiresAt: now + ttl)
        pending = candidate
        return candidate
    }

    mutating func clear() {
        pending = nil
    }

    /// Returns the active unexpired candidate to feed into an async AX probe, clearing if expired.
    mutating func activeCandidate(now: TimeInterval) -> Candidate? {
        guard let candidate = pending else { return nil }
        if now > candidate.expiresAt {
            pending = nil
            return nil
        }
        return candidate
    }

    // A missing frame and a failed hit test do not prove an outside tap.
    mutating func consumeOutside(_ candidate: Candidate, now: TimeInterval) -> Bool {
        guard activeCandidate(now: now)?.seq == candidate.seq else { return false }
        clear()
        return true
    }

    /// Validates an async probe result on the main actor before clearing dismissed state.
    /// Re-verifies sequence match, expiry, hit confirmation, and dismissed element identity.
    /// Never clears a newer pending click when an older probe completes late.
    mutating func consumeIfValid(candidate: Candidate, hitEditor: Bool, sampled: Element,
                                 policy: FocusPolicy<Element>, now: TimeInterval) -> Bool {
        guard let current = pending, current.seq == candidate.seq else { return false }
        if now > current.expiresAt {
            pending = nil
            return false
        }
        guard hitEditor else { return false }
        // Once an automatic editor was hit, a later frame change cannot turn it into an outside tap.
        let reopen = policy.isDismissed(sampled)
        if policy.automatic || reopen { pending = nil }
        return reopen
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
