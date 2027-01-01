// SPDX-License-Identifier: BSD-2-Clause-Patent
import ApplicationServices
import CoreGraphics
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
    static func checkCandidateInsertion() {
        let field = AXUIElementCreateApplication(getpid())
        let focus = InputFocus.editor(field, false)
        var calls = 0
        let result = CandidateInsertion.insert("你好", into: focus) { element, text in
            precondition(element == field && text == "你好")
            calls += 1
            return .success
        }
        precondition(result == .inserted && calls == 1)
        // VS Code exposes a writable AXTextArea but ignores a successful AX write.
        func webCommit(_ target: InputFocus<AXUIElement>) -> CandidateInsertion {
            CandidateInsertion.insert("你好", into: target, chromium: true) { _, _ in
                preconditionFailure("never attempt AXSelectedText in a Chromium editor")
            }
        }
        precondition(webCommit(focus) == .useKeyboard)
        precondition(webCommit(.editor(field, true)) == .retry)
        precondition(webCommit(.outside) == .retry)
        precondition(webCommit(.unavailable) == .retry)
        print("PASS Chromium Unicode delivery, secure input and lost focus")
        precondition(CandidateInsertion.insert("你好", into: focus) { _, _ in .attributeUnsupported } == .useKeyboard)
        precondition(CandidateInsertion.insert("你好", into: focus) { _, _ in .cannotComplete } == .retry)
        precondition(CandidateInsertion.insert("你好", into: focus) { _, _ in .invalidUIElement } == .retry)
        precondition(CandidateInsertion.insert("你好", into: .editor(field, true)) { _, _ in
            preconditionFailure("secure input")
        } == .retry)
        print("PASS candidate insertion, unsupported editor fallback, secure input and uncertain write")
    }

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
        // Explicit re-tap inside the dismissed input box must reopen immediately.
        let editorBox = CGRect(x: 100, y: 200, width: 300, height: 40)
        // 1. Inside frame -> hit; outside frame -> miss.
        precondition(matchesRetapPoint(CGPoint(x: 150, y: 220), frame: editorBox, fallbackHit: { false }))
        precondition(matchesRetapPoint(CGPoint(x: 92, y: 220), frame: editorBox, fallbackHit: { false })) // within 10pt margin
        precondition(!matchesRetapPoint(CGPoint(x: 50, y: 50), frame: editorBox, fallbackHit: { true }))
        // 2. Missing frame (AXPosition/AXSize unavailable) must NOT blindly treat arbitrary clicks as hits;
        //    only an explicit AX hit-test match may confirm re-tap.
        precondition(!matchesRetapPoint(CGPoint(x: 50, y: 50), frame: nil, fallbackHit: { false }))
        precondition(matchesRetapPoint(CGPoint(x: 150, y: 220), frame: nil, fallbackHit: { true }))

        // 3. Sequence number & completion-time expiry validation in RetapTracker.
        var tracker = RetapTracker<Node>()
        let otherField = Node("AXTextField")
        // 3a. Click outside dismissed editor -> stays hidden.
        let cOut = tracker.recordClick(at: CGPoint(x: 50, y: 50), now: 10.0)
        precondition(tracker.activeCandidate(now: 10.025) == cOut)
        precondition(!tracker.consumeIfValid(candidate: cOut, hitEditor: false, sampled: same!, policy: policy, now: 10.05))
        precondition(policy.update(same, visible: false) == .none)

        // 3b. Slow AX probe completing after 350ms TTL -> expired click ignored, stays hidden.
        let cSlow = tracker.recordClick(at: CGPoint(x: 150, y: 220), now: 20.0)
        precondition(tracker.activeCandidate(now: 20.025) == cSlow)
        precondition(!tracker.consumeIfValid(candidate: cSlow, hitEditor: true, sampled: same!, policy: policy, now: 20.40))
        precondition(tracker.pending == nil)
        precondition(policy.update(same, visible: false) == .none)

        // 3c. Rapid consecutive clicks: stale click 1 returning after click 2 must be ignored
        //     and must NOT erase click 2's pending state.
        let c1 = tracker.recordClick(at: CGPoint(x: 150, y: 220), now: 30.0)
        let c2 = tracker.recordClick(at: CGPoint(x: 160, y: 220), now: 30.10)
        precondition(c2.seq > c1.seq)
        precondition(!tracker.consumeIfValid(candidate: c1, hitEditor: true, sampled: same!, policy: policy, now: 30.12))
        precondition(tracker.pending == c2)
        // Wrong sampled element (not the dismissed field) must not consume click 2.
        precondition(!tracker.consumeIfValid(candidate: c2, hitEditor: true, sampled: otherField, policy: policy, now: 30.13))
        precondition(tracker.pending == c2)
        // Valid click 2 for the dismissed field consumes cleanly and reopens immediately.
        precondition(tracker.consumeIfValid(candidate: c2, hitEditor: true, sampled: same!, policy: policy, now: 30.14))
        precondition(tracker.pending == nil)
        policy.clearDismissedForRetap()
        precondition(policy.update(same, visible: false) == .show)
        policy.manualHide()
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

private final class ClickRecorder: KeyClickOutput {
    let stopped = DispatchSemaphore(value: 0)
    private(set) var clicks = 0
    func playClick() { clicks += 1 }
    func stop() { stopped.signal() }

    func expectStop(after expectedClicks: Int) {
        // The signal follows all earlier play requests on the serial audio queue.
        precondition(stopped.wait(timeout: .now() + 5) == .success)
        precondition(clicks == expectedClicks)
    }
}

extension TypingTests {
    @MainActor static func checkKeyClicks() {
        for sleepFirst in [true, false] {
            let output = ClickRecorder()
            let sound = KeyClickPlayer(output: output)
            var panel = LockPanelPolicy()
            sound.playClick()
            if sleepFirst { sound.suspended = true }
            sound.stop() // lock
            precondition(panel.lock(external: false, visible: false))
            if !sleepFirst { sound.suspended = true }
            output.expectStop(after: 1)
            output.expectStop(after: 1)

            // A late input or settings preview must not restart audio in the dark.
            sound.playClick()
            sound.suspended = false
            sound.enabled = false
            sound.playClick()
            output.expectStop(after: 1)
            sound.enabled = true
            sound.playClick()
            sound.playClick()
            output.expectStop(after: 3) // idle timeout without hiding the panel
            precondition(panel.unlock())
        }
        print("PASS key clicks stop on lock, display sleep, disable and idle")
    }
}
