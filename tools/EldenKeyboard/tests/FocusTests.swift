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

    static func checkEventDrivenPolicies() {
        // FocusSchedulePolicy: 0 Hz when sleeping, locked, disabled+hidden, or external+hidden.
        precondition(FocusSchedulePolicy.sweepInterval(
            sleeping: true, screenLocked: false, autoEnabled: true, panelVisible: true,
            axTrusted: true, externalConnected: false, observerAttached: true, webPending: false) == nil)
        precondition(FocusSchedulePolicy.sweepInterval(
            sleeping: false, screenLocked: true, autoEnabled: true, panelVisible: false,
            axTrusted: true, externalConnected: false, observerAttached: true, webPending: false) == nil)
        precondition(FocusSchedulePolicy.sweepInterval(
            sleeping: false, screenLocked: false, autoEnabled: false, panelVisible: false,
            axTrusted: true, externalConnected: false, observerAttached: false, webPending: false) == nil)
        precondition(FocusSchedulePolicy.sweepInterval(
            sleeping: false, screenLocked: false, autoEnabled: true, panelVisible: false,
            axTrusted: true, externalConnected: true, observerAttached: true, webPending: false) == nil)
        // External keyboard suppression stays 0 Hz even when AX trust is denied.
        precondition(FocusSchedulePolicy.sweepInterval(
            sleeping: false, screenLocked: false, autoEnabled: true, panelVisible: false,
            axTrusted: false, externalConnected: true, observerAttached: false, webPending: false) == nil)
        // Untrusted AX backs off to 1.5 s instead of 150 ms polling.
        precondition(FocusSchedulePolicy.sweepInterval(
            sleeping: false, screenLocked: false, autoEnabled: true, panelVisible: false,
            axTrusted: false, externalConnected: false, observerAttached: false, webPending: false)
            == FocusSchedulePolicy.untrustedBackoff)
        // Attached AXObserver lowers idle sweep to 1.2 s hidden / 0.45 s visible / 0.30 s web-pending.
        precondition(FocusSchedulePolicy.sweepInterval(
            sleeping: false, screenLocked: false, autoEnabled: true, panelVisible: false,
            axTrusted: true, externalConnected: false, observerAttached: true, webPending: false)
            == FocusSchedulePolicy.observerActiveHidden)
        precondition(FocusSchedulePolicy.sweepInterval(
            sleeping: false, screenLocked: false, autoEnabled: true, panelVisible: true,
            axTrusted: true, externalConnected: false, observerAttached: true, webPending: false)
            == FocusSchedulePolicy.observerActiveVisible)
        precondition(FocusSchedulePolicy.sweepInterval(
            sleeping: false, screenLocked: false, autoEnabled: true, panelVisible: false,
            axTrusted: true, externalConnected: false, observerAttached: true, webPending: true)
            == FocusSchedulePolicy.observerWebPending)
        // Manual show with external keyboard still samples secure input while visible.
        precondition(FocusSchedulePolicy.sweepInterval(
            sleeping: false, screenLocked: false, autoEnabled: true, panelVisible: true,
            axTrusted: true, externalConnected: true, observerAttached: true, webPending: false)
            == FocusSchedulePolicy.observerActiveVisible)
        // Missing observer falls back to 250 ms polling.
        precondition(FocusSchedulePolicy.sweepInterval(
            sleeping: false, screenLocked: false, autoEnabled: true, panelVisible: false,
            axTrusted: true, externalConnected: false, observerAttached: false, webPending: false)
            == FocusSchedulePolicy.fallbackNoObserver)

        // SingleInstancePolicy + SingleInstanceLock: atomic serialization eliminates concurrent
        // double-exit races, isolates --preview-t9, and supports --replace-pid takeover.
        let lockPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("elden-kbd-lock-\(UUID().uuidString).lock").path
        defer {
            try? FileManager.default.removeItem(atPath: lockPath)
            try? FileManager.default.removeItem(atPath: SingleInstanceLock.showRequestPath(for: lockPath))
        }

        // 1. Concurrent overlapping launches: exactly 1 wins, all others forward and exit.
        final class LaunchResults: @unchecked Sendable {
            private let lock = NSLock()
            var winners = [SingleInstanceLock]()
            var forwardedShows = 0
            func record(_ res: (action: SingleInstancePolicy.LaunchAction, lock: SingleInstanceLock?)) {
                lock.lock()
                switch res.action {
                case .run:
                    if let lk = res.lock { winners.append(lk) }
                case .forwardAndExit(let show):
                    if show { forwardedShows += 1 }
                }
                lock.unlock()
            }
        }
        let results = LaunchResults()
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            results.record(SingleInstancePolicy.acquireOrForward(arguments: ["--show"], lockPath: lockPath))
        }
        precondition(results.winners.count == 1 && results.forwardedShows == 7)

        // 2. Background duplicate forwards without show; explicit --show with --background shows.
        let bgDup = SingleInstancePolicy.acquireOrForward(arguments: ["--background"], lockPath: lockPath)
        precondition(bgDup.action == .forwardAndExit(show: false) && bgDup.lock == nil)
        let bgShowDup = SingleInstancePolicy.acquireOrForward(arguments: ["--background", "--show"], lockPath: lockPath)
        precondition(bgShowDup.action == .forwardAndExit(show: true) && bgShowDup.lock == nil)

        // 3. --preview-t9 never contends with the normal instance lock.
        let previewLaunch = SingleInstancePolicy.acquireOrForward(arguments: ["--preview-t9"], lockPath: lockPath)
        precondition(previewLaunch.action == .run && previewLaunch.lock == nil)

        // 4. --replace-pid times out cleanly when an unrelated instance keeps holding the lock.
        let replaceTimeout = SingleInstancePolicy.acquireOrForward(
            arguments: ["--replace-pid", "100"], lockPath: lockPath, replaceTimeout: 0.06
        )
        precondition(replaceTimeout.action == .forwardAndExit(show: true) && replaceTimeout.lock == nil)

        // 5. --replace-pid waits for the departing instance to release and takes over cleanly.
        let holder = results.winners[0]
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.05) {
            holder.release()
        }
        let takeover = SingleInstancePolicy.acquireOrForward(
            arguments: ["--replace-pid", "100"], lockPath: lockPath, replaceTimeout: 2.0
        )
        precondition(takeover.action == .run && takeover.lock != nil)
        takeover.lock?.release()

        // 6. A stale show marker left behind by an earlier exited owner must be rejected by
        // a later --background launch, whereas an overlapping --show for the active owner
        // is preserved and consumed once.
        SingleInstanceLock.recordShowRequest(lockPath: lockPath, ownerToken: "99999:stale-owner")
        let fresh = SingleInstancePolicy.acquireOrForward(arguments: ["--background"], lockPath: lockPath)
        precondition(fresh.action == .run && fresh.lock != nil)
        precondition(fresh.lock?.consumeShowRequest() == false)
        let overlappingShow = SingleInstancePolicy.acquireOrForward(arguments: ["--show"], lockPath: lockPath)
        precondition(overlappingShow.action == .forwardAndExit(show: true) && overlappingShow.lock == nil)
        precondition(fresh.lock?.consumeShowRequest() == true)
        precondition(fresh.lock?.consumeShowRequest() == false)
        fresh.lock?.release()

        // ObserverRetryGate throttles repeated blocking AXObserver attachment on the same PID.
        var retryGate = ObserverRetryGate()
        precondition(retryGate.shouldAttempt(pid: 42, now: 10.0))
        retryGate.recordFailure(pid: 42, now: 10.0, backoff: 5.0)
        precondition(!retryGate.shouldAttempt(pid: 42, now: 10.25))
        precondition(!retryGate.shouldAttempt(pid: 42, now: 14.99))
        precondition(retryGate.shouldAttempt(pid: 42, now: 15.0))
        precondition(retryGate.shouldAttempt(pid: 99, now: 10.25))
        retryGate.reset()
        precondition(retryGate.shouldAttempt(pid: 42, now: 10.25))

        // FocusSampleGuard: switching app A (pid 10) -> app B (pid 20) rejects A's in-flight completion
        // both via epoch mismatch and via captured sampledPid != targetPid/frontmostPid.
        precondition(FocusSampleGuard.accepts(
            ticket: 5, currentEpoch: 5, sampledPid: 10, targetPid: 10, frontmostPid: 10,
            sleeping: false, screenLocked: false))
        precondition(!FocusSampleGuard.accepts(
            ticket: 5, currentEpoch: 6, sampledPid: 10, targetPid: 20, frontmostPid: 20,
            sleeping: false, screenLocked: false))
        precondition(!FocusSampleGuard.accepts(
            ticket: 5, currentEpoch: 5, sampledPid: 10, targetPid: 20, frontmostPid: 20,
            sleeping: false, screenLocked: false))
        precondition(!FocusSampleGuard.accepts(
            ticket: 5, currentEpoch: 5, sampledPid: 10, targetPid: 10, frontmostPid: 20,
            sleeping: false, screenLocked: false))
        precondition(!FocusSampleGuard.accepts(
            ticket: 5, currentEpoch: 5, sampledPid: 10, targetPid: 10, frontmostPid: 10,
            sleeping: true, screenLocked: false))
        precondition(!FocusSampleGuard.accepts(
            ticket: 5, currentEpoch: 5, sampledPid: 10, targetPid: 10, frontmostPid: 10,
            sleeping: false, screenLocked: true))

        // External AutoShowOnFocus override (e.g. written by EldenStatus while stopped)
        // must take precedence over stale Typing.v2 payload on load.
        let suite = "org.elden.EldenKeyboard.test.\(UUID().uuidString)"
        if let testDefaults = UserDefaults(suiteName: suite) {
            defer { testDefaults.removePersistentDomain(forName: suite) }
            var stored = Preferences()
            stored.auto = true
            testDefaults.set(try? JSONEncoder().encode(stored), forKey: "Typing.v2")
            testDefaults.set(false, forKey: "AutoShowOnFocus")
            let loadedOff = KeyboardState.loadPreferences(from: testDefaults)
            precondition(loadedOff.auto == false)
            testDefaults.set(true, forKey: "AutoShowOnFocus")
            let loadedOn = KeyboardState.loadPreferences(from: testDefaults)
            precondition(loadedOn.auto == true)
        }
        print("PASS event-driven focus schedule and atomic single-instance policies")
    }
}
