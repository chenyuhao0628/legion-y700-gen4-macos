// SPDX-License-Identifier: BSD-2-Clause-Patent
import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

// MARK: - Preference Snapshot & Status

enum SystemDictationPreferenceStatus: Equatable, Sendable {
    case enabled
    case disabled
    case unknown
}

struct SystemDictationPreferencesSnapshot: Equatable, Sendable {
    static let assistantDomain = "com.apple.assistant.support"
    static let assistantKey = "Dictation Enabled"
    static let hiToolboxDomain = "com.apple.HIToolbox"
    static let hiToolboxKey = "AppleDictationAutoEnable"
    static let speechPrefsDomain = "com.apple.speech.recognition.AppleSpeechRecognition.prefs"
    static let speechPrefsKey = "DictationIMMasterDictationEnabled"

    var assistantDictationEnabled: Bool?
    // AppleDictationAutoEnable <= 0 (0 or -1) only disables the automatic prompt / hotkey auto-enable;
    // it must never be treated as a master disable signal. Only > 0 is kept as a positive hint.
    var hiToolboxAutoEnable: Bool?
    var speechMasterDictationEnabled: Bool?

    static func parseFlag(_ raw: Any?) -> Bool? {
        guard let raw else { return nil }
        if let flag = raw as? Bool { return flag }
        if let intValue = raw as? Int { return intValue > 0 }
        if let number = raw as? NSNumber { return number.intValue > 0 }
        if let text = raw as? String {
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true", "yes", "on": return true
            case "0", "-1", "false", "no", "off": return false
            default: return nil
            }
        }
        return nil
    }

    static func parsePositiveOnlyFlag(_ raw: Any?) -> Bool? {
        parseFlag(raw) == true ? true : nil
    }

    static func from(
        assistant: [String: Any]?,
        hiToolbox: [String: Any]?,
        speechPrefs: [String: Any]?
    ) -> Self {
        Self(
            assistantDictationEnabled: parseFlag(assistant?[assistantKey]),
            hiToolboxAutoEnable: parsePositiveOnlyFlag(hiToolbox?[hiToolboxKey]),
            speechMasterDictationEnabled: parseFlag(speechPrefs?[speechPrefsKey])
        )
    }

    static func loadCurrent() -> Self {
        func readRaw(_ domain: String, _ key: String) -> CFPropertyList? {
            _ = CFPreferencesAppSynchronize(domain as CFString)
            return CFPreferencesCopyAppValue(key as CFString, domain as CFString)
        }
        return Self(
            assistantDictationEnabled: parseFlag(readRaw(assistantDomain, assistantKey)),
            hiToolboxAutoEnable: parsePositiveOnlyFlag(readRaw(hiToolboxDomain, hiToolboxKey)),
            speechMasterDictationEnabled: parseFlag(readRaw(speechPrefsDomain, speechPrefsKey))
        )
    }

    // Either primary domain (assistant.support or AppleSpeechRecognition.prefs) being true means enabled.
    // Disabled only when neither primary domain is true and at least one explicitly reports false.
    // Missing primary domains fall back to a positive AppleDictationAutoEnable hint, otherwise unknown.
    var status: SystemDictationPreferenceStatus {
        if assistantDictationEnabled == true || speechMasterDictationEnabled == true {
            return .enabled
        }
        if assistantDictationEnabled == false || speechMasterDictationEnabled == false {
            return .disabled
        }
        if hiToolboxAutoEnable == true {
            return .enabled
        }
        return .unknown
    }
}

// MARK: - System Dictation Hotkey Parser (Fallback Path)

enum DictationModifierKey: Equatable, Sendable {
    case function
    case control
    case rightControl
    case command
    case rightCommand
    case option
    case rightOption

    // Device-dependent modifier masks from IOKit/hidsystem/IOLLEvent.h (NX_DEVICE*KEYMASK).
    static let deviceLeftControlMask: UInt64 = 0x0000_0001
    static let deviceRightControlMask: UInt64 = 0x0000_2000
    static let deviceLeftCommandMask: UInt64 = 0x0000_0008
    static let deviceRightCommandMask: UInt64 = 0x0000_0010
    static let deviceLeftOptionMask: UInt64 = 0x0000_0020
    static let deviceRightOptionMask: UInt64 = 0x0000_0040

    var keyCode: CGKeyCode {
        switch self {
        case .function: return CGKeyCode(kVK_Function)
        case .control: return CGKeyCode(kVK_Control)
        case .rightControl: return CGKeyCode(kVK_RightControl)
        case .command: return CGKeyCode(kVK_Command)
        case .rightCommand: return CGKeyCode(kVK_RightCommand)
        case .option: return CGKeyCode(kVK_Option)
        case .rightOption: return CGKeyCode(kVK_RightOption)
        }
    }

    var deviceFlagRawValue: UInt64 {
        switch self {
        case .function: return 0
        case .control: return Self.deviceLeftControlMask
        case .rightControl: return Self.deviceRightControlMask
        case .command: return Self.deviceLeftCommandMask
        case .rightCommand: return Self.deviceRightCommandMask
        case .option: return Self.deviceLeftOptionMask
        case .rightOption: return Self.deviceRightOptionMask
        }
    }

    var flagRawValue: UInt64 {
        switch self {
        case .function: return CGEventFlags.maskSecondaryFn.rawValue
        case .control, .rightControl: return CGEventFlags.maskControl.rawValue | deviceFlagRawValue
        case .command, .rightCommand: return CGEventFlags.maskCommand.rawValue | deviceFlagRawValue
        case .option, .rightOption: return CGEventFlags.maskAlternate.rawValue | deviceFlagRawValue
        }
    }

    static func from(keyCode: Int) -> Self? {
        switch keyCode {
        case kVK_Function: return .function
        case kVK_Control: return .control
        case kVK_RightControl: return .rightControl
        case kVK_Command: return .command
        case kVK_RightCommand: return .rightCommand
        case kVK_Option: return .option
        case kVK_RightOption: return .rightOption
        default: return nil
        }
    }
}

enum DictationHotkeyAction: Equatable, Sendable {
    case keyCombo(keyCode: CGKeyCode, flagsRawValue: UInt64)
    case doubleTapModifier(DictationModifierKey)

    var eventFlags: CGEventFlags {
        switch self {
        case .keyCombo(_, let raw): return CGEventFlags(rawValue: raw)
        case .doubleTapModifier(let modifier): return CGEventFlags(rawValue: modifier.flagRawValue)
        }
    }
}

enum SystemDictationHotkeyParser {
    static let symbolicDomain = "com.apple.symbolichotkeys"
    static let symbolicRootKey = "AppleSymbolicHotKeys"
    static let dictationSymbolicID = "164"
    static let customizedHotKeyName = "CustomizedDictationHotKey"
    static let fnUsageTypeKey = "AppleFnUsageType"
    static let fnUsageStartDictation = 3

    private static let supportedModifierMask: UInt64 =
        CGEventFlags.maskShift.rawValue
        | CGEventFlags.maskControl.rawValue
        | CGEventFlags.maskAlternate.rawValue
        | CGEventFlags.maskCommand.rawValue
        | CGEventFlags.maskSecondaryFn.rawValue

    private static let deviceSideModifierMask: UInt64 =
        DictationModifierKey.deviceLeftControlMask
        | DictationModifierKey.deviceRightControlMask
        | DictationModifierKey.deviceLeftCommandMask
        | DictationModifierKey.deviceRightCommandMask
        | DictationModifierKey.deviceLeftOptionMask
        | DictationModifierKey.deviceRightOptionMask

    private static func intValue(_ raw: Any?) -> Int? {
        if let int = raw as? Int { return int }
        if let number = raw as? NSNumber { return number.intValue }
        if let text = raw as? String { return Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    static func modifierFromFlags(_ rawFlags: UInt64) -> DictationModifierKey? {
        let flags = CGEventFlags(rawValue: rawFlags)
        if flags.contains(.maskSecondaryFn) { return .function }

        let hasRightControl = (rawFlags & DictationModifierKey.deviceRightControlMask) != 0
        let hasLeftControl = (rawFlags & DictationModifierKey.deviceLeftControlMask) != 0
        if flags.contains(.maskControl) || hasRightControl || hasLeftControl {
            return (hasRightControl && !hasLeftControl) ? .rightControl : .control
        }

        let hasRightCommand = (rawFlags & DictationModifierKey.deviceRightCommandMask) != 0
        let hasLeftCommand = (rawFlags & DictationModifierKey.deviceLeftCommandMask) != 0
        if flags.contains(.maskCommand) || hasRightCommand || hasLeftCommand {
            return (hasRightCommand && !hasLeftCommand) ? .rightCommand : .command
        }

        let hasRightOption = (rawFlags & DictationModifierKey.deviceRightOptionMask) != 0
        let hasLeftOption = (rawFlags & DictationModifierKey.deviceLeftOptionMask) != 0
        if flags.contains(.maskAlternate) || hasRightOption || hasLeftOption {
            return (hasRightOption && !hasLeftOption) ? .rightOption : .option
        }
        return nil
    }

    private static func modifierFromName(_ name: String) -> DictationModifierKey? {
        switch name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "fn", "function", "globe", "doublefn", "pressfnkeytwice":
            return .function
        case "control", "ctrl", "leftcontrol", "doublecontrol", "presscontrolkeytwice":
            return .control
        case "rightcontrol", "rctrl", "pressrightcontrolkeytwice":
            return .rightControl
        case "command", "cmd", "leftcommand", "eithercommand", "doublecommand", "presscommandkeytwice":
            return .command
        case "rightcommand", "rcmd", "pressrightcommandkeytwice":
            return .rightCommand
        case "option", "opt", "alt", "leftoption":
            return .option
        case "rightoption", "ropt", "ralt":
            return .rightOption
        default:
            return nil
        }
    }

    static func parseSymbolicHotKey(_ entry: [String: Any]?) -> DictationHotkeyAction? {
        guard let entry, SystemDictationPreferencesSnapshot.parseFlag(entry["enabled"]) == true,
              let value = entry["value"] as? [String: Any],
              let rawParams = value["parameters"] as? [Any] else { return nil }

        let entryType = (value["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if entryType == "modifier" {
            guard rawParams.count >= 2 else { return nil }
            if let flagsInt = intValue(rawParams[0]) {
                let rawFlags = UInt64(bitPattern: Int64(flagsInt)) & (supportedModifierMask | deviceSideModifierMask)
                if let modifier = modifierFromFlags(rawFlags) {
                    return .doubleTapModifier(modifier)
                }
            }
            if let keyCode = intValue(rawParams[1]), let modifier = DictationModifierKey.from(keyCode: keyCode) {
                return .doubleTapModifier(modifier)
            }
            return nil
        }

        guard rawParams.count >= 3,
              let keyCode = intValue(rawParams[1]),
              let flagsInt = intValue(rawParams[2]) else { return nil }

        let fullRawFlags = UInt64(bitPattern: Int64(flagsInt))
        let standardFlags = fullRawFlags & supportedModifierMask
        if let modifier = DictationModifierKey.from(keyCode: keyCode) {
            return .doubleTapModifier(modifier)
        }
        if keyCode == 65535 {
            let modifierFlags = fullRawFlags & (supportedModifierMask | deviceSideModifierMask)
            guard let modifier = modifierFromFlags(modifierFlags) else { return nil }
            return .doubleTapModifier(modifier)
        }
        guard (0...127).contains(keyCode) else { return nil }
        return .keyCombo(keyCode: CGKeyCode(keyCode), flagsRawValue: standardFlags)
    }

    private static func parseCustomEntry(_ raw: Any) -> DictationHotkeyAction? {
        if let dict = raw as? [String: Any] {
            if let enabled = dict["enabled"], SystemDictationPreferencesSnapshot.parseFlag(enabled) == false {
                return nil
            }
            if let name = (dict["doubleTap"] ?? dict["modifier"] ?? dict["key"]) as? String,
               let modifier = modifierFromName(name) {
                return .doubleTapModifier(modifier)
            }
            if let keyCode = intValue(dict["keyCode"] ?? dict["virtualKey"]) {
                let rawFlagsInt = intValue(dict["modifiers"] ?? dict["flags"]) ?? 0
                let fullRawFlags = UInt64(bitPattern: Int64(rawFlagsInt))
                let standardFlags = fullRawFlags & supportedModifierMask
                if let modifier = DictationModifierKey.from(keyCode: keyCode) {
                    return .doubleTapModifier(modifier)
                }
                if keyCode == 65535 {
                    let modifierFlags = fullRawFlags & (supportedModifierMask | deviceSideModifierMask)
                    if let modifier = modifierFromFlags(modifierFlags) {
                        return .doubleTapModifier(modifier)
                    }
                    return nil
                }
                if (0...127).contains(keyCode) {
                    return .keyCombo(keyCode: CGKeyCode(keyCode), flagsRawValue: standardFlags)
                }
            }
            if let rawFlagsInt = intValue(dict["modifiers"] ?? dict["flags"]) {
                let modifierFlags = UInt64(bitPattern: Int64(rawFlagsInt)) & (supportedModifierMask | deviceSideModifierMask)
                if let modifier = modifierFromFlags(modifierFlags) {
                    return .doubleTapModifier(modifier)
                }
            }
            return nil
        }
        if let name = raw as? String, let modifier = modifierFromName(name) {
            return .doubleTapModifier(modifier)
        }
        if let keyCode = intValue(raw), let modifier = DictationModifierKey.from(keyCode: keyCode) {
            return .doubleTapModifier(modifier)
        }
        return nil
    }

    static func parseSpeechPrefs(_ speechPrefs: [String: Any]?) -> DictationHotkeyAction? {
        guard let raw = speechPrefs?[customizedHotKeyName] else { return nil }
        return parseCustomEntry(raw)
    }

    static func parseHIToolbox(_ hiToolbox: [String: Any]?) -> DictationHotkeyAction? {
        guard let hiToolbox else { return nil }
        let candidateKeys = [
            "AppleDictationHotKey",
            "AppleDictationHotkey",
            "AppleDictationShortcut",
            customizedHotKeyName,
        ]
        for key in candidateKeys {
            if let raw = hiToolbox[key], let parsed = parseCustomEntry(raw) {
                return parsed
            }
        }
        if intValue(hiToolbox[fnUsageTypeKey]) == fnUsageStartDictation {
            return .doubleTapModifier(.function)
        }
        return nil
    }

    static func parse(
        symbolicHotKeys: [String: Any]?,
        hiToolbox: [String: Any]?,
        speechPrefs: [String: Any]? = nil
    ) -> DictationHotkeyAction? {
        let entry164 = (symbolicHotKeys?[dictationSymbolicID] as? [String: Any])
            ?? ((symbolicHotKeys?[symbolicRootKey] as? [String: Any])?[dictationSymbolicID] as? [String: Any])
        if let action = parseSymbolicHotKey(entry164) {
            return action
        }
        if let action = parseSpeechPrefs(speechPrefs) {
            return action
        }
        return parseHIToolbox(hiToolbox)
    }

    static func loadCurrent() -> DictationHotkeyAction? {
        _ = CFPreferencesAppSynchronize(symbolicDomain as CFString)
        let symbolic = CFPreferencesCopyAppValue(symbolicRootKey as CFString, symbolicDomain as CFString) as? [String: Any]

        _ = CFPreferencesAppSynchronize(SystemDictationPreferencesSnapshot.speechPrefsDomain as CFString)
        var speechPrefs: [String: Any] = [:]
        if let custom = CFPreferencesCopyAppValue(
            customizedHotKeyName as CFString,
            SystemDictationPreferencesSnapshot.speechPrefsDomain as CFString
        ) {
            speechPrefs[customizedHotKeyName] = custom
        }

        _ = CFPreferencesAppSynchronize(SystemDictationPreferencesSnapshot.hiToolboxDomain as CFString)
        var hiToolbox: [String: Any] = [:]
        for key in ["AppleDictationHotKey", "AppleDictationHotkey", "AppleDictationShortcut", fnUsageTypeKey] {
            if let value = CFPreferencesCopyAppValue(key as CFString, SystemDictationPreferencesSnapshot.hiToolboxDomain as CFString) {
                hiToolbox[key] = value
            }
        }
        return parse(
            symbolicHotKeys: symbolic,
            hiToolbox: hiToolbox.isEmpty ? nil : hiToolbox,
            speechPrefs: speechPrefs.isEmpty ? nil : speechPrefs
        )
    }
}

// MARK: - AX Menu Title Matching & Pure Menu Tree Scanner

enum DictationMenuAction: Equatable, Sendable {
    case start
    case stop
}

enum SystemDictationMenuMatcher {
    private static func normalize(_ title: String) -> String {
        var text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("…") || text.hasSuffix(".") {
            text.removeLast()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.lowercased()
    }

    static func isEditMenuTitle(_ title: String) -> Bool {
        switch normalize(title) {
        case "编辑", "編輯", "edit":
            return true
        default:
            return false
        }
    }

    static func classify(title: String) -> DictationMenuAction? {
        let normalized = normalize(title)
        guard !normalized.isEmpty else { return nil }
        let ignoredTerms = ["设置", "設定", "settings", "preferences", "偏好"]
        if ignoredTerms.contains(where: { normalized.contains($0) }) {
            return nil
        }
        let stopPrefixes = ["停止听写", "停止聽寫", "stop dictation"]
        if stopPrefixes.contains(where: { normalized.hasPrefix($0) }) {
            return .stop
        }
        let startPrefixes = ["开始听写", "開始聽寫", "start dictation"]
        if startPrefixes.contains(where: { normalized.hasPrefix($0) }) {
            return .start
        }
        if ["听写", "聽寫", "dictation"].contains(normalized) {
            return .start
        }
        return nil
    }
}

// Pure protocol so both AXUIElement traversal and unit tests execute the exact same selection rules:
// 1. Inspect only the Edit menu (falling back at most to barItems[3], or barItems[2] when only 3 items exist).
// 2. Scan leaf items in reverse order first (macOS places Start/Stop Dictation at the bottom of Edit).
// 3. Never treat a menu item containing an AXMenu submenu as a clickable leaf; descend into its submenu instead.
protocol DictationMenuNode {
    var menuTitle: String? { get }
    var menuRole: String? { get }
    var isMenuEnabled: Bool { get }
    func menuChildren() -> [Self]
}

struct DictationMenuMatch<Node> {
    let node: Node
    let action: DictationMenuAction
    let enabled: Bool
}

enum SystemDictationMenuScanner {
    static func targetEditBarItem<Node: DictationMenuNode>(in barItems: [Node]) -> Node? {
        for item in barItems {
            if let title = item.menuTitle, SystemDictationMenuMatcher.isEditMenuTitle(title) {
                return item
            }
        }
        // Standard macOS AXMenuBar layout: [0] Apple, [1] App, [2] File, [3] Edit.
        if barItems.count > 3 { return barItems[3] }
        if barItems.count == 3 { return barItems[2] }
        return nil
    }

    static func findDictationItem<Node: DictationMenuNode>(in barItems: [Node]) -> DictationMenuMatch<Node>? {
        guard let editBarItem = targetEditBarItem(in: barItems) else { return nil }
        for submenu in editBarItem.menuChildren() {
            if let match = searchMenu(submenu, depth: 0) {
                return match
            }
        }
        return nil
    }

    private static func searchMenu<Node: DictationMenuNode>(_ menu: Node, depth: Int) -> DictationMenuMatch<Node>? {
        guard depth <= 2 else { return nil }
        let items = Array(menu.menuChildren().prefix(80))
        var prioritizedSubmenus: [Node] = []
        var remainingItems: [Node] = []

        // Pass 1 (reverse): inspect titles before children so bottom Edit leaves avoid
        // querying AXChildren on unrelated items. Never press a parent owning an AXMenu.
        for item in items.reversed() {
            if let title = item.menuTitle, let action = SystemDictationMenuMatcher.classify(title: title) {
                let submenus = item.menuChildren().filter { $0.menuRole == "AXMenu" }
                if !submenus.isEmpty {
                    prioritizedSubmenus.append(contentsOf: submenus)
                    continue
                }
                return DictationMenuMatch(node: item, action: action, enabled: item.isMenuEnabled)
            }
            remainingItems.append(item)
        }

        guard depth < 2 else { return nil }
        for submenu in prioritizedSubmenus {
            if let nested = searchMenu(submenu, depth: depth + 1) {
                return nested
            }
        }
        for item in remainingItems {
            let submenus = item.menuChildren().filter { $0.menuRole == "AXMenu" }
            for submenu in submenus {
                if let nested = searchMenu(submenu, depth: depth + 1) {
                    return nested
                }
            }
        }
        return nil
    }
}

// MARK: - Live AX Menu Probe (Background-Safe, Explicit Per-Node Timeouts, Single-Pass Press)

enum SystemDictationMenuToggleOutcome: Equatable, Sendable {
    case started
    case stopped
    case alreadyIdle
    case unavailable
}

enum SystemDictationMenuProbe {
    private static let axTimeout: Float = 0.10

    private struct LiveNode: DictationMenuNode {
        let element: AXUIElement

        init(_ element: AXUIElement) {
            AXUIElementSetMessagingTimeout(element, SystemDictationMenuProbe.axTimeout)
            self.element = element
        }

        private func attribute(_ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
            return value
        }

        var menuTitle: String? {
            attribute(kAXTitleAttribute) as? String
        }

        var menuRole: String? {
            attribute(kAXRoleAttribute) as? String
        }

        var isMenuEnabled: Bool {
            (attribute(kAXEnabledAttribute) as? Bool) == true
        }

        func menuChildren() -> [LiveNode] {
            guard let raw = attribute(kAXChildrenAttribute) as? [AnyObject] else { return [] }
            return raw.compactMap { item -> LiveNode? in
                guard CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
                return LiveNode(item as! AXUIElement)
            }
        }
    }

    private static func findMatch(pid: pid_t) -> DictationMenuMatch<LiveNode>? {
        guard AXIsProcessTrusted(), pid != getpid() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeout)
        var rawMenuBar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &rawMenuBar) == .success,
              let menuBarRef = rawMenuBar,
              CFGetTypeID(menuBarRef) == AXUIElementGetTypeID() else { return nil }
        let menuBar = LiveNode(menuBarRef as! AXUIElement)
        return SystemDictationMenuScanner.findDictationItem(in: menuBar.menuChildren())
    }

    static func probeState(pid: pid_t) -> SystemDictationMenuState {
        guard let match = findMatch(pid: pid) else { return .unknown }
        switch match.action {
        case .stop: return match.enabled ? .active : .unknown
        case .start: return match.enabled ? .idle : .unknown
        }
    }

    static func performMenuAction(
        pid: pid_t,
        allowStart: Bool,
        allowStop: Bool
    ) -> SystemDictationMenuToggleOutcome {
        guard let match = findMatch(pid: pid) else { return .unavailable }
        switch match.action {
        case .stop:
            guard allowStop, match.enabled else { return .unavailable }
            AXUIElementSetMessagingTimeout(match.node.element, 0.25)
            return AXUIElementPerformAction(match.node.element, kAXPressAction as CFString) == .success
                ? .stopped
                : .unavailable
        case .start:
            guard match.enabled else { return .unavailable }
            if !allowStart {
                return .alreadyIdle
            }
            AXUIElementSetMessagingTimeout(match.node.element, 0.25)
            return AXUIElementPerformAction(match.node.element, kAXPressAction as CFString) == .success
                ? .started
                : .unavailable
        }
    }
}

// MARK: - Session, Security Gate & Error Messages

enum SystemDictationFocusState: Equatable, Sendable {
    case editable
    case secureField
    case nonEditable
    case unavailable
}

enum SystemDictationRejection: Equatable, Sendable {
    case lockedOrInactiveSession
    case secureInputEnabled
    case secureTextField
    case missingAccessibility
    case missingPostEventAccess
    case dictationDisabled
    case noEditableFocus
    case frontmostAppInvalid
    case triggerFailed
}

struct SystemDictationSecurityContext: Equatable, Sendable {
    var onConsole: Bool
    var loginDone: Bool
    var screenLocked: Bool
    var secureEventInput: Bool
    var modelSecure: Bool
    var focus: SystemDictationFocusState

    var isLockedOrInactiveSession: Bool {
        !onConsole || !loginDone || screenLocked
    }

    // Fail-closed: both onConsole and loginDone must explicitly be true.
    static func from(
        sessionDict: [String: Any]?,
        secureEventInput: Bool,
        modelSecure: Bool,
        focus: SystemDictationFocusState
    ) -> Self {
        guard let dict = sessionDict else {
            return Self(
                onConsole: false,
                loginDone: false,
                screenLocked: true,
                secureEventInput: secureEventInput,
                modelSecure: modelSecure,
                focus: focus
            )
        }
        let onConsole = (dict[kCGSessionOnConsoleKey as String] as? Bool) == true
        let loginDone = (dict[kCGSessionLoginDoneKey as String] as? Bool) == true
        let screenLocked = (dict["CGSSessionScreenIsLocked"] as? Bool) == true
        return Self(
            onConsole: onConsole,
            loginDone: loginDone,
            screenLocked: screenLocked,
            secureEventInput: secureEventInput,
            modelSecure: modelSecure,
            focus: focus
        )
    }

    static func isCurrentSessionLockedOrInactive() -> Bool {
        let dict = CGSessionCopyCurrentDictionary() as? [String: Any]
        return from(sessionDict: dict, secureEventInput: false, modelSecure: false, focus: .unavailable)
            .isLockedOrInactiveSession
    }
}

enum SystemDictationGate {
    static func checkSecurity(_ context: SystemDictationSecurityContext) -> SystemDictationRejection? {
        if context.isLockedOrInactiveSession { return .lockedOrInactiveSession }
        if context.secureEventInput { return .secureInputEnabled }
        if context.modelSecure || context.focus == .secureField { return .secureTextField }
        return nil
    }

    static func checkStart(
        security: SystemDictationSecurityContext,
        accessibilityTrusted: Bool,
        preferenceStatus: SystemDictationPreferenceStatus,
        hasFrontmostTarget: Bool
    ) -> SystemDictationRejection? {
        if let securityFailure = checkSecurity(security) { return securityFailure }
        if !hasFrontmostTarget { return .frontmostAppInvalid }
        if !accessibilityTrusted { return .missingAccessibility }
        if preferenceStatus == .disabled { return .dictationDisabled }
        switch security.focus {
        case .editable:
            return nil
        case .secureField:
            return .secureTextField
        case .nonEditable, .unavailable:
            return .noEditableFocus
        }
    }
}

enum SystemDictationMessages {
    // Concise strings sized for the 384pt nine-key top strip without truncation.
    static func notice(for rejection: SystemDictationRejection) -> String? {
        switch rejection {
        case .lockedOrInactiveSession, .secureInputEnabled, .secureTextField:
            return nil
        case .missingAccessibility:
            return "请开启辅助功能"
        case .missingPostEventAccess:
            return "请开启输入监控"
        case .dictationDisabled:
            return "请先开启系统听写"
        case .noEditableFocus, .frontmostAppInvalid:
            return "请先点输入框"
        case .triggerFailed:
            return "未能启动系统听写"
        }
    }
}

enum SystemDictationSettings {
    static let preferredURLStrings = [
        "x-apple.systempreferences:com.apple.Keyboard-Settings.extension",
        "x-apple.systempreferences:com.apple.preference.keyboard?Dictation",
        "x-apple.systempreferences:com.apple.preference.keyboard",
    ]

    @MainActor @discardableResult
    static func open(using opener: (URL) -> Bool = { NSWorkspace.shared.open($0) }) -> Bool {
        for raw in preferredURLStrings {
            if let url = URL(string: raw), opener(url) {
                return true
            }
        }
        return false
    }
}

// MARK: - State Machine & Backend Protocol

enum SystemDictationTriggerKind: Equatable, Sendable {
    case menuItem
    case hotkey(DictationHotkeyAction)
}

enum SystemDictationState: Equatable, Sendable {
    case idle
    case active(targetPID: pid_t, trigger: SystemDictationTriggerKind)

    var isActive: Bool {
        if case .active = self { return true }
        return false
    }
}

enum SystemDictationMenuState: Equatable, Sendable {
    case idle
    case active
    case unknown
}

@MainActor
protocol SystemDictationBackend: AnyObject {
    func currentSecurityContext(frontmostPID: pid_t?, frontmostBundleURL: URL?, modelSecure: Bool) -> SystemDictationSecurityContext
    func sessionSecurityContext(modelSecure: Bool, focus: SystemDictationFocusState) -> SystemDictationSecurityContext
    func isAccessibilityTrusted() -> Bool
    func isPostEventTrusted() -> Bool
    func preferenceStatus() -> SystemDictationPreferenceStatus
    func performMenuAction(pid: pid_t, allowStart: Bool, allowStop: Bool) -> SystemDictationMenuToggleOutcome
    func resolveHotkey() -> DictationHotkeyAction?
    func postHotkey(_ action: DictationHotkeyAction) -> Bool
    func postEscape() -> Bool
}

@MainActor
final class SystemDictationController {
    private let backend: SystemDictationBackend
    private let now: () -> TimeInterval
    private let menuProbeInterval: TimeInterval
    private var lastMenuProbeAt: TimeInterval = 0
    private var observedMenuActive = false
    private(set) var sessionToken: UInt64 = 0

    var onStateChanged: (@MainActor (SystemDictationState) -> Void)?
    var onNotice: (@MainActor (String) -> Void)?

    private(set) var state: SystemDictationState = .idle {
        didSet {
            if oldValue != state {
                onStateChanged?(state)
            }
        }
    }

    var isActive: Bool { state.isActive }

    init(
        backend: SystemDictationBackend,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        menuProbeInterval: TimeInterval = 0.75
    ) {
        self.backend = backend
        self.now = now
        self.menuProbeInterval = menuProbeInterval
    }

    /// Throttle gate called on the main thread before dispatching background menu probing in checkFocus().
    /// Returns the current session token when probing should run, or nil when suppressed.
    func shouldProbeExternalMenu(for pid: pid_t) -> UInt64? {
        guard case .active(let activePID, _) = state, activePID == pid else { return nil }
        let current = now()
        guard current - lastMenuProbeAt >= menuProbeInterval else { return nil }
        lastMenuProbeAt = current
        return sessionToken
    }

    @discardableResult
    func toggle(frontmostPID: pid_t?, frontmostBundleURL: URL?, modelSecure: Bool) -> SystemDictationState {
        if case .active(let activePID, let trigger) = state {
            let security = backend.currentSecurityContext(
                frontmostPID: frontmostPID,
                frontmostBundleURL: frontmostBundleURL,
                modelSecure: modelSecure
            )
            let sameTarget = frontmostPID == activePID
            let safe = SystemDictationGate.checkSecurity(security) == nil
            if sameTarget && safe {
                stopCurrentSession(pid: activePID, trigger: trigger, security: security)
            } else {
                resetState()
            }
            return state
        }

        let security = backend.currentSecurityContext(
            frontmostPID: frontmostPID,
            frontmostBundleURL: frontmostBundleURL,
            modelSecure: modelSecure
        )
        if let securityFailure = SystemDictationGate.checkSecurity(security) {
            emitNotice(for: securityFailure)
            return state
        }
        guard let pid = frontmostPID else {
            emitNotice(for: .frontmostAppInvalid)
            return state
        }
        let axTrusted = backend.isAccessibilityTrusted()
        guard axTrusted else {
            emitNotice(for: .missingAccessibility)
            return state
        }

        let prefStatus = backend.preferenceStatus()
        let startRejection = SystemDictationGate.checkStart(
            security: security,
            accessibilityTrusted: axTrusted,
            preferenceStatus: prefStatus,
            hasFrontmostTarget: true
        )

        // Single-pass menu check: if the menu is already showing "Stop Dictation", allow stopping
        // immediately without letting preference status block an active external dictation session.
        let menuOutcome = backend.performMenuAction(
            pid: pid,
            allowStart: startRejection == nil,
            allowStop: true
        )
        switch menuOutcome {
        case .stopped:
            resetState()
            return state
        case .started:
            enterActive(pid: pid, trigger: .menuItem)
            return state
        case .alreadyIdle, .unavailable:
            break
        }

        if let rejection = startRejection {
            emitNotice(for: rejection)
            return state
        }

        guard backend.isPostEventTrusted() else {
            emitNotice(for: .missingPostEventAccess)
            return state
        }
        guard let hotkey = backend.resolveHotkey() else {
            emitNotice(for: prefStatus == .unknown ? .dictationDisabled : .triggerFailed)
            return state
        }
        guard backend.postHotkey(hotkey) else {
            emitNotice(for: .triggerFailed)
            return state
        }
        enterActive(pid: pid, trigger: .hotkey(hotkey))
        return state
    }

    /// Consumes focus + optional background-sampled menu state without performing AX menu IPC on the main thread.
    func syncExternalState(
        frontmostPID: pid_t?,
        modelSecure: Bool,
        focus: SystemDictationFocusState,
        sampledMenuState: SystemDictationMenuState?,
        menuSampleToken: UInt64? = nil
    ) {
        guard case .active(let activePID, _) = state else { return }
        let security = backend.sessionSecurityContext(modelSecure: modelSecure, focus: focus)
        if SystemDictationGate.checkSecurity(security) != nil || frontmostPID != activePID {
            resetState()
            return
        }
        let validMenuState: SystemDictationMenuState?
        if let menuState = sampledMenuState,
           menuSampleToken == nil || menuSampleToken == sessionToken {
            validMenuState = menuState
        } else {
            validMenuState = nil
        }
        if let menuState = validMenuState {
            switch menuState {
            case .active:
                observedMenuActive = true
            case .idle:
                // Only auto-reset on .idle if we previously observed .active, avoiding false resets
                // in apps whose Edit menu lazily refreshes AXTitle.
                if observedMenuActive {
                    resetState()
                    return
                }
            case .unknown:
                break
            }
        }
        if focus == .nonEditable && validMenuState != .active {
            resetState()
        }
    }

    // Never post Escape or hotkeys on lock screen, secure input, or after focus moved away.
    func cancelIfActive(stopIfSafe: Bool, frontmostPID: pid_t? = nil, modelSecure: Bool = false) {
        guard case .active(let activePID, _) = state else { return }
        if stopIfSafe, let frontmostPID, frontmostPID == activePID {
            let security = backend.sessionSecurityContext(modelSecure: modelSecure, focus: .editable)
            if SystemDictationGate.checkSecurity(security) == nil,
               backend.isAccessibilityTrusted() {
                _ = backend.performMenuAction(pid: activePID, allowStart: false, allowStop: true)
            }
        }
        resetState()
    }

    private func stopCurrentSession(
        pid: pid_t,
        trigger: SystemDictationTriggerKind,
        security: SystemDictationSecurityContext
    ) {
        let axTrusted = backend.isAccessibilityTrusted()
        if axTrusted {
            switch backend.performMenuAction(pid: pid, allowStart: false, allowStop: true) {
            case .stopped:
                resetState()
                return
            case .alreadyIdle:
                // For hotkey-started sessions where Edit menu never reflected .active, fall through
                // to the gated hotkey toggle-stop path; otherwise dictation already ended externally.
                if case .hotkey = trigger, !observedMenuActive {
                    break
                }
                resetState()
                return
            case .started, .unavailable:
                break
            }
        }

        // Only emit keyboard stop signals when AX is trusted and focus is verified editable.
        guard axTrusted, security.focus == .editable, backend.isPostEventTrusted() else {
            resetState()
            return
        }

        switch trigger {
        case .hotkey(let action):
            if !backend.postHotkey(action) {
                _ = backend.postEscape()
            }
        case .menuItem:
            _ = backend.postEscape()
        }
        resetState()
    }

    private func enterActive(pid: pid_t, trigger: SystemDictationTriggerKind) {
        sessionToken &+= 1
        lastMenuProbeAt = now()
        observedMenuActive = false
        state = .active(targetPID: pid, trigger: trigger)
    }

    private func resetState() {
        sessionToken &+= 1
        lastMenuProbeAt = 0
        observedMenuActive = false
        state = .idle
    }

    private func emitNotice(for rejection: SystemDictationRejection) {
        if let text = SystemDictationMessages.notice(for: rejection) {
            onNotice?(text)
        }
    }
}

// MARK: - Live macOS Backend (AX Menu Primary, CGEvent Fallback; Never Switches Input Source)

@MainActor
final class LiveSystemDictationBackend: SystemDictationBackend {
    typealias FocusSampler = @MainActor (_ pid: pid_t, _ bundleURL: URL?) -> SystemDictationFocusState

    private let postQueue = DispatchQueue(label: "org.elden.keyboard.dictation.post", qos: .userInteractive)
    private let focusSampler: FocusSampler

    init(focusSampler: FocusSampler? = nil) {
        if let focusSampler {
            self.focusSampler = focusSampler
        } else {
            var fallbackProbe = FocusProbe()
            var fallbackPID: pid_t?
            self.focusSampler = { pid, bundleURL in
                guard AXIsProcessTrusted(), pid != getpid() else { return .unavailable }
                if fallbackPID != pid {
                    fallbackPID = pid
                    fallbackProbe = FocusProbe()
                }
                switch fallbackProbe.sample(pid, bundle: bundleURL, auto: false) {
                case .editor(_, true): return .secureField
                case .editor(_, false): return .editable
                case .outside: return .nonEditable
                case .unavailable: return .unavailable
                }
            }
        }
    }

    func currentSecurityContext(
        frontmostPID: pid_t?,
        frontmostBundleURL: URL?,
        modelSecure: Bool
    ) -> SystemDictationSecurityContext {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let secureEvent = IsSecureEventInputEnabled()
        let base = SystemDictationSecurityContext.from(
            sessionDict: session,
            secureEventInput: secureEvent,
            modelSecure: modelSecure,
            focus: .unavailable
        )
        if base.isLockedOrInactiveSession || base.secureEventInput || base.modelSecure {
            return base
        }
        guard let pid = frontmostPID, pid != getpid(), AXIsProcessTrusted() else {
            return base
        }
        let focus = focusSampler(pid, frontmostBundleURL)
        return SystemDictationSecurityContext.from(
            sessionDict: CGSessionCopyCurrentDictionary() as? [String: Any],
            secureEventInput: IsSecureEventInputEnabled(),
            modelSecure: modelSecure,
            focus: focus
        )
    }

    func sessionSecurityContext(modelSecure: Bool, focus: SystemDictationFocusState) -> SystemDictationSecurityContext {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return SystemDictationSecurityContext.from(
            sessionDict: session,
            secureEventInput: IsSecureEventInputEnabled(),
            modelSecure: modelSecure,
            focus: focus
        )
    }

    func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    func isPostEventTrusted() -> Bool {
        CGPreflightPostEventAccess()
    }

    func preferenceStatus() -> SystemDictationPreferenceStatus {
        SystemDictationPreferencesSnapshot.loadCurrent().status
    }

    func performMenuAction(pid: pid_t, allowStart: Bool, allowStop: Bool) -> SystemDictationMenuToggleOutcome {
        SystemDictationMenuProbe.performMenuAction(pid: pid, allowStart: allowStart, allowStop: allowStop)
    }

    func resolveHotkey() -> DictationHotkeyAction? {
        SystemDictationHotkeyParser.loadCurrent()
    }

    func postHotkey(_ action: DictationHotkeyAction) -> Bool {
        guard CGPreflightPostEventAccess(),
              CGEventSource(stateID: .privateState) != nil else { return false }
        switch action {
        case .keyCombo(let keyCode, let flagsRawValue):
            postQueue.async {
                guard !IsSecureEventInputEnabled(),
                      !SystemDictationSecurityContext.isCurrentSessionLockedOrInactive(),
                      let source = CGEventSource(stateID: .privateState),
                      let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else { return }
                let flags = CGEventFlags(rawValue: flagsRawValue)
                down.flags = flags
                up.flags = flags
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            return true
        case .doubleTapModifier(let modifier):
            let keyCode = modifier.keyCode
            let flagRawValue = modifier.flagRawValue
            postQueue.async {
                guard !IsSecureEventInputEnabled(),
                      !SystemDictationSecurityContext.isCurrentSessionLockedOrInactive(),
                      let source = CGEventSource(stateID: .privateState) else { return }
                func postTap() {
                    if let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true) {
                        down.type = .flagsChanged
                        down.flags = CGEventFlags(rawValue: flagRawValue)
                        down.post(tap: .cghidEventTap)
                    }
                    Thread.sleep(forTimeInterval: 0.03)
                    if let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
                        up.type = .flagsChanged
                        up.flags = []
                        up.post(tap: .cghidEventTap)
                    }
                }
                postTap()
                Thread.sleep(forTimeInterval: 0.08)
                guard !IsSecureEventInputEnabled(),
                      !SystemDictationSecurityContext.isCurrentSessionLockedOrInactive() else { return }
                postTap()
            }
            return true
        }
    }

    func postEscape() -> Bool {
        guard CGPreflightPostEventAccess(),
              !IsSecureEventInputEnabled(),
              !SystemDictationSecurityContext.isCurrentSessionLockedOrInactive(),
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Escape), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Escape), keyDown: false) else {
            return false
        }
        down.flags = []
        up.flags = []
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }
}
