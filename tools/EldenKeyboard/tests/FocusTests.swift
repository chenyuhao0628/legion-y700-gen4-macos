// SPDX-License-Identifier: BSD-2-Clause-Patent
import ApplicationServices
import Foundation

private final class Node: FocusElement {
    static func == (lhs: Node, rhs: Node) -> Bool { lhs === rhs }
    var attributes: [String: Any]
    let writable: Bool?
    init(_ role: String, _ extra: [String: Any] = [:], writable: Bool? = nil) {
        attributes = extra
        attributes["AXRole"] = role
        self.writable = writable
    }
    func metadata(_ key: String) -> Any? {
        precondition(!["AXValue", "AXSelectedText", "AXSelectedTextRange"].contains(key))
        return attributes[key]
    }
    func isSettable(_ key: String) -> Bool? {
        key == kAXValueAttribute ? writable : attributes["selectionWritable"] as? Bool
    }
}

extension TypingTests {
    static func checkSpotlight() {
        func owner(_ id: String, layer: Int = 23, width: Double = 640,
                   height: Double = 57, alpha: Double = 1) -> pid_t? {
            let panel: [String: Any] = [
                kCGWindowOwnerPID as String: pid_t(42), kCGWindowLayer as String: layer,
                kCGWindowBounds as String: ["Width": width, "Height": height],
                kCGWindowAlpha as String: alpha
            ]
            return SpotlightPanel.owner(in: [panel]) { _ in id }
        }
        let host = "com.apple.campo"
        let bar = owner(host)
        let results = owner(host, height: 447)
        precondition(bar == 42 && results == bar)
        precondition(owner("com.apple.Spotlight", layer: 25) == 42)
        precondition(owner(host, layer: 0) == nil && owner(host, alpha: 0) == nil)
        precondition(owner(host, width: 1216, height: 650) == nil)
        precondition(owner(host, height: 30) == nil && owner("other.app") == nil)
        precondition(SpotlightPanel.owner(in: []) { _ in host } == nil)
        var policy = FocusPolicy<pid_t>()
        precondition(policy.update(bar, visible: false) == .show)
        policy.manualHide()
        precondition(policy.update(results, visible: false) == .none)
        precondition(policy.update(nil, visible: false) == .none)
        precondition(policy.update(bar, visible: false) == .show)
        precondition(policy.update(nil, visible: true) == .none)
        precondition(policy.update(nil, visible: true) == .hide)
        print("PASS Spotlight overlay detection, dismissal and reopening")
    }

    static func checkWebFocus() throws {
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let resources = bundle.appendingPathComponent("Contents/Frameworks/Branded.framework/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundle) }
        var requests = [String]()
        var engine = WebAccessibility()
        func activate(_ manual: Bool?, _ time: TimeInterval, _ result: AXError = .success) {
            engine.prepare(bundle: bundle, now: time, read: { $0 == "AXManualAccessibility" ? manual : nil },
                           enable: { requests.append($0); return result })
        }
        activate(nil, 0)
        precondition(!engine.chromium && requests.isEmpty)
        engine = WebAccessibility()
        activate(true, 0)
        precondition(engine.chromium && requests.isEmpty)
        engine = WebAccessibility()
        activate(false, 0, .cannotComplete)
        activate(false, 1)
        precondition(requests == ["AXManualAccessibility"])
        activate(false, 3)
        activate(false, 10)
        precondition(requests == ["AXManualAccessibility", "AXManualAccessibility"])
        for name in ["icudtl.dat", "resources.pak"] {
            try Data().write(to: resources.appendingPathComponent(name))
        }
        engine = WebAccessibility()
        requests.removeAll()
        activate(nil, 0)
        activate(nil, 4)
        precondition(engine.chromium && requests == ["AXEnhancedUserInterface"])

        func editor(_ node: Node, chromium: Bool = true) throws -> Node? {
            switch try node.resolveFocus(chromium: chromium) {
            case .editor(let field, let secure):
                precondition(secure == (field.attributes["AXSubrole"] as? String == "AXSecureTextField"
                                        || field.attributes["AXRole"] as? String == "AXSecureTextField"))
                return field
            case .outside: return nil
            case .unavailable: preconditionFailure()
            }
        }
        let rich = Node("AXTextArea", writable: true)
        let leaf = Node("AXStaticText", ["AXEditableAncestor": rich])
        let page = Node("AXWebArea", ["AXFocusedUIElement": leaf])
        let field = try editor(page)
        precondition(field === rich)
        for node in [Node("AXTextField"), Node("AXSearchField"), Node("AXComboBox"),
                     Node("AXSecureTextField"), Node("AXTextField", ["AXSubrole": "AXSecureTextField"], writable: false),
                     Node("AXGroup", ["AXContentEditable": true]), Node("AXGroup", ["AXEditable": true]),
                     Node("AXGroup", ["selectionWritable": true]),
                     Node("AXTextArea", ["selectionWritable": true], writable: true)] {
            let resolved = try editor(node)
            precondition(resolved === node)
        }
        page.attributes.removeValue(forKey: "AXFocusedUIElement")
        let cycle = Node("AXGroup", ["AXFocusedUIElement": page])
        page.attributes["AXFocusedUIElement"] = cycle
        let cyclic = try editor(page)
        precondition(cyclic == nil)
        page.attributes.removeValue(forKey: "AXFocusedUIElement")
        let readonly = Node("AXTextArea", writable: false)
        let native = try editor(readonly, chromium: false)
        precondition(native === readonly)
        for node in [page, readonly, Node("AXWebArea", ["selectionWritable": true]),
                     Node("AXTextField", ["selectionWritable": true], writable: false),
                     Node("AXTextArea", ["selectionWritable": true], writable: false),
                     Node("AXButton"), Node("AXStaticText"), Node("AXGroup"),
                     Node("AXTextField", ["AXEditable": false]), Node("AXTextArea", ["AXReadOnly": true]),
                     Node("AXTextField", ["AXEnabled": false])] {
            let resolved = try editor(node)
            precondition(resolved == nil)
        }
        var policy = FocusPolicy<Node>()
        precondition(policy.update(field, visible: false) == .show)
        policy.manualHide()
        for _ in 0..<6 { precondition(policy.unavailable() == .none) }
        let same = try editor(leaf)
        precondition(policy.update(same, visible: false) == .none)
        precondition(policy.update(Node("AXTextField"), visible: false) == .show)
        for _ in 0..<3 { precondition(policy.unavailable() == .none) }
        precondition(policy.unavailable() == .hide)
        precondition(policy.update(field, visible: false) == .show)
        let outside = try editor(page)
        precondition(policy.update(outside, visible: true) == .none)
        precondition(policy.update(outside, visible: true) == .hide)
        print("PASS browser activation, nested focus, password, read-only and timeout handling")
    }
}
