// SPDX-License-Identifier: BSD-2-Clause-Patent
import ApplicationServices
import Carbon
import AppKit
import Foundation

// Chromium delays accessibility activation. Repeating the request on every
// focus check can restart that delay indefinitely.
struct WebAccessibility {
    private(set) var chromium = false
    private var prepared = false
    private var retryAfter: TimeInterval = 0

    static func hasChromiumFramework(_ bundle: URL?) -> Bool {
        guard let root = bundle?.appendingPathComponent("Contents/Frameworks"),
              let entries = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return false }
        // Also covers branded Electron frameworks and Chromium forks.
        return entries.contains { name in
            guard name.hasSuffix(".framework") else { return false }
            let resources = root.appendingPathComponent(name).appendingPathComponent("Resources")
            return ["icudtl.dat", "resources.pak"].allSatisfy {
                FileManager.default.fileExists(atPath: resources.appendingPathComponent($0).path)
            }
        }
    }

    mutating func prepare(bundle: URL?, now: TimeInterval,
                          read: (String) throws -> Any?, enable: (String) -> AXError) {
        guard !prepared, now >= retryAfter else { return }
        retryAfter = now + 3
        do {
            let manual = "AXManualAccessibility"
            let enhanced = "AXEnhancedUserInterface"
            // Electron advertises this attribute even under a custom app name.
            let electron = try read(manual) as? Bool
            chromium = electron != nil || Self.hasChromiumFramework(bundle)
            if chromium {
                // Reading the application role also activates basic Chromium AX.
                _ = try read(kAXRoleAttribute)
                let key = electron != nil ? manual : enhanced
                let active = try electron ?? (read(enhanced) as? Bool)
                if active != true && enable(key) == .cannotComplete { return }
            }
            prepared = true
        } catch {
            // App still starting or temporarily unresponsive. Retry off the hot path.
        }
    }
}

enum InputFocus<Element> {
    case unavailable, outside, editor(Element, Bool)
}

// Only query focus and capabilities. Never read text, selection or clipboard.
protocol FocusElement: Equatable {
    func metadata(_ key: String) throws -> Any?
    func isSettable(_ key: String) throws -> Bool?
}

extension FocusElement {
    func resolveFocus(chromium: Bool) throws -> InputFocus<Self> {
        var item = self
        // Some web views return a wrapper or a leaf inside a rich text editor.
        // Follow explicit focus links only, never search unrelated descendants.
        for _ in 0..<6 {
            guard let role = try item.metadata(kAXRoleAttribute) as? String else { return .unavailable }
            let editable = try item.metadata("AXEditable") as? Bool
            let text = ["AXTextField", "AXTextArea", "AXSearchField", "AXSecureTextField", "AXComboBox"].contains(role)
            if !text && editable != true {
                guard ["AXGroup", "AXWebArea", "AXScrollArea", "AXStaticText", "AXWindow", "AXUnknown"].contains(role)
                    else { return .outside }
                let nested = try item.metadata(kAXFocusedUIElementAttribute) as? Self
                if let nested, nested != item { item = nested; continue }
                if let ancestor = try item.metadata("AXEditableAncestor") as? Self, ancestor != item {
                    item = ancestor
                    continue
                }
                if try item.metadata("AXContentEditable") as? Bool != true {
                    // Some Chromium versions represent contenteditable as a group.
                    // Check the capability only. Page-wide selection is not an editor.
                    guard chromium, role == "AXGroup",
                          try item.isSettable(kAXSelectedTextRangeAttribute) == true else { return .outside }
                }
            }
            guard editable != false, try item.metadata(kAXEnabledAttribute) as? Bool != false,
                  try item.metadata("AXReadOnly") as? Bool != true else { return .outside }
            let subrole = try item.metadata(kAXSubroleAttribute) as? String
            let secure = role == "AXSecureTextField" || subrole == "AXSecureTextField"
            // Readonly inputs also allow changing the selection. Never use that
            // capability to override a non-writable AXValue on a text control.
            // Password fields can prohibit AXValue writes even when typable.
            if chromium, text, !secure, editable == nil,
               try item.isSettable(kAXValueAttribute) == false { return .outside }
            return .editor(item, secure)
        }
        return .outside
    }
}

private struct FocusUnavailable: Error {}

// AXSelectedText inserts at the caret or replaces the selection. Never read
// the selection, replace the editor's whole AXValue or use the clipboard.
enum CandidateInsertion {
    case inserted, useKeyboard, retry

    static func insert(_ text: String, into focus: InputFocus<AXUIElement>, chromium: Bool = false,
                       replace: (AXUIElement, String) -> AXError) -> Self {
        guard case .editor(let field, let secure) = focus else {
            return chromium ? .retry : .useKeyboard
        }
        guard !secure else { return .retry }
        // Electron may acknowledge AXSelectedText without updating the editor
        // model. Send one Unicode key sequence instead of attempting both.
        if chromium { return .useKeyboard }
        switch replace(field, text) {
        case .success: return .inserted
        case .cannotComplete, .invalidUIElement:
            // A timed-out write may have landed. Replaying it can duplicate text.
            return .retry
        default: return .useKeyboard
        }
    }

    @MainActor private static var lastTarget: (app: NSRunningApplication, chromium: Bool)?

    @MainActor static func insertAtCaret(_ text: String, target: NSRunningApplication) -> Self {
        guard AXIsProcessTrusted() else { return .useKeyboard }
        let pid = target.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        // A manual keyboard can be used before the first background focus sample.
        let chromium: Bool
        if let cached = lastTarget, cached.app == target {
            chromium = cached.chromium
        } else {
            chromium = WebAccessibility.hasChromiumFramework(target.bundleURL)
                || (try? app.metadata("AXManualAccessibility") as? Bool) != nil
            lastTarget = (target, chromium)
        }
        do {
            guard let raw = try app.metadata(kAXFocusedUIElementAttribute) else {
                return chromium ? .retry : .useKeyboard
            }
            let focus = try (raw as! AXUIElement).resolveFocus(chromium: chromium)
            return insert(text, into: focus, chromium: chromium) { field, value in
                guard (try? field.isSettable(kAXSelectedTextAttribute)) == true else {
                    return .attributeUnsupported
                }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                      !IsSecureEventInputEnabled() else { return .invalidUIElement }
                AXUIElementSetMessagingTimeout(field, 0.25)
                return AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, value as CFString)
            }
        } catch { return chromium ? .retry : .useKeyboard }
    }
}

extension AXUIElement: FocusElement {
    func metadata(_ key: String) throws -> Any? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(self, key as CFString, &value)
        if result == .cannotComplete || result == .invalidUIElement { throw FocusUnavailable() }
        guard result == .success, let value else { return nil }
        if key == kAXFocusedUIElementAttribute || key == "AXEditableAncestor" {
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            AXUIElementSetMessagingTimeout(value as! AXUIElement, 0.08)
        }
        return value
    }

    func isSettable(_ key: String) throws -> Bool? {
        var flag = DarwinBoolean(false)
        let result = AXUIElementIsAttributeSettable(self, key as CFString, &flag)
        if result == .cannotComplete || result == .invalidUIElement { throw FocusUnavailable() }
        return result == .success ? flag.boolValue : nil
    }

    /// Reads only AXPosition + AXSize (never text/value/selection) in CG top-left screen coordinates.
    func elementFrame() -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(self, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let p = posRef, CFGetTypeID(p) == AXValueGetTypeID(),
              let s = sizeRef, CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              AXValueGetValue(s as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// Privacy-safe fallback when AXPosition/AXSize is unavailable: checks via
    /// AXUIElementCopyElementAtPosition and a bounded kAXParentAttribute walk (never reading
    /// text/value/selection) whether `pt` belongs to this element or one of its descendants.
    func containsHitTestPoint(_ pt: CGPoint, maxParentHops: Int = 6) -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.08)
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(pt.x), Float(pt.y), &hitRef) == .success,
              var cursor = hitRef else { return false }
        for _ in 0...maxParentHops {
            if cursor == self { return true }
            AXUIElementSetMessagingTimeout(cursor, 0.08)
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(cursor, kAXParentAttribute as CFString, &parentRef) == .success,
                  let p = parentRef, CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
            let parent = p as! AXUIElement
            if parent == cursor { break }
            cursor = parent
        }
        return false
    }
}

// On the tablet, Command-Space leaves the previous app frontmost. The search
// panel belongs to a system process that also runs when the panel is closed.
enum SpotlightPanel {
    static func owner(in windows: [[String: Any]], bundleID: (pid_t) -> String?) -> pid_t? {
        for window in windows {
            guard let layer = window[kCGWindowLayer as String] as? Int, layer >= 23,
                  let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  let bounds = window[kCGWindowBounds as String] as? [String: Double],
                  let width = bounds["Width"], let height = bounds["Height"],
                  width >= 300, height >= 36,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { continue }
            switch bundleID(pid) {
            // macOS 27.3: 640x57 collapsed, 640x447 expanded. Exclude the
            // screen-sized animation surface and ordinary Siri windows.
            case "com.apple.campo" where layer == 23 && width <= 900 && height <= 800:
                return pid
            case "com.apple.Spotlight":
                return pid
            default: continue
            }
        }
        return nil
    }

    static func visibleOwner() -> pid_t? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return nil }
        return owner(in: windows) { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
    }
}

// One instance per foreground app. The delegate allows only one check in flight.
struct FocusProbe {
    private var web = WebAccessibility()
    var isChromium: Bool { web.chromium }

    mutating func sample(_ pid: pid_t, bundle: URL?, auto: Bool) -> InputFocus<AXUIElement> {
        if auto, let search = SpotlightPanel.visibleOwner() {
            // Keep one identity as the results panel expands or contracts.
            return .editor(AXUIElementCreateApplication(search), false)
        }
        guard pid != getpid() else { return .outside }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.10)
        if auto {
            web.prepare(bundle: bundle, now: ProcessInfo.processInfo.systemUptime,
                        read: app.metadata,
                        enable: { AXUIElementSetAttributeValue(app, $0 as CFString, kCFBooleanTrue) })
        }
        do {
            guard let value = try app.metadata(kAXFocusedUIElementAttribute) else { return .outside }
            return try (value as! AXUIElement).resolveFocus(chromium: web.chromium)
        } catch {
            return .unavailable
        }
    }
}
