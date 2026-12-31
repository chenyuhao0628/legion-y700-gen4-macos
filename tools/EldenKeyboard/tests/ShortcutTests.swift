// SPDX-License-Identifier: BSD-2-Clause-Patent
import AVFoundation
import Foundation

@MainActor
private final class MockDictationTarget: DictationTarget {
    var focused = true
    var inserted = [String]()
    func valid() -> Bool { focused }
    func insert(_ text: String) { inserted.append(text) }
}

private final class MockSpeechCapture: SpeechCapture {
    var failStart = false
    var listening = false
    func start() throws {
        if failStart { throw SpeechFailure.capture }
        listening = true
    }
    func stop() -> SpeechAudio {
        listening = false
        return SpeechAudio(samples: [0], rate: 16000)
    }
}

private func checkToolbarVisibility() throws {
    let nine = Board.nine.rawValue, voice = Shortcut.voice.id
    // Legacy toolbars have no entries for the fixed tabs, even after customization.
    var old = Preferences()
    old.order.swapAt(0, 1)
    old.hidden.insert("表情")
    old.auto = false
    old.saveShortcut(Shortcut(name: "九宫格", key: "9"))
    let saved = try JSONEncoder().encode(old)
    var prefs = try JSONDecoder().decode(Preferences.self, from: saved)
    precondition(prefs[showsTool: nine] && prefs[showsTool: voice])
    precondition(prefs.toolbarLayouts(compact: false) == [.full, .nine])
    precondition(prefs.toolbarLayouts(compact: true) == [.nine])
    precondition(prefs.voiceButtonTitle == "按住说")

    prefs[showsTool: voice] = false
    precondition(prefs[showsTool: nine] && !prefs[showsTool: voice])
    var tap = prefs.voiceShortcut
    tap.key = "Space"
    tap.hold = false
    prefs.saveShortcut(tap)
    precondition(prefs.voiceButtonTitle == "语音" && !prefs[showsTool: voice])
    prefs[showsTool: nine] = false
    let restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs))
    precondition(restored.hidden == old.hidden.union([nine, voice]))
    precondition(restored.order == old.order && restored.shortcuts == old.shortcuts && !restored.auto)
    precondition(restored.voiceShortcut == tap && restored.toolbarLayouts(compact: false).isEmpty)

    prefs.localVoice = true
    prefs.speechLanguage = "zh-Hant"
    let local = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs))
    precondition(local.voiceShortcut.isHold && local.voice == tap && local.speechLanguage == "zh-Hant")
    prefs = restored
    prefs[showsTool: voice] = true
    precondition(!prefs[showsTool: nine] && prefs[showsTool: voice])
    for origin in [Board.full, .touch] {
        prefs.board = origin
        precondition(prefs.toolbarLayouts(compact: false).isEmpty && prefs.toolbarLayouts(compact: true).isEmpty)
        prefs.board = .nine
        for page in [Board.nine, .digits, .symbols] {
            prefs.board = page
            precondition(prefs.usesNineSize && prefs.toolbarLayouts(compact: false) == [origin])
            precondition(prefs.toolbarLayouts(compact: true) == [origin])
        }
        prefs.board = .nine
        prefs[showsTool: nine] = true
        precondition(prefs.toolbarLayouts(compact: false) == [origin, .nine])
        precondition(prefs.toolbarLayouts(compact: true) == [origin])
        precondition(prefs.hidden == old.hidden && prefs.order == old.order && prefs.voiceShortcut == tap)
        prefs[showsTool: nine] = false
    }
    print("PASS toolbar defaults, independent toggles, persistence, previous layout and custom shortcuts")
}

@MainActor
private func waitUntil(timeoutMs: Int = 3000, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
    while !condition() && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
}

@MainActor
func checkShortcuts() async throws {
    try checkToolbarVisibility()
    var old = Preferences()
    let existing = Shortcut(name: "保留", key: "C")
    old.saveShortcut(existing)
    var prefs = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(old))
    precondition(!prefs.shortcuts[0].isHold && prefs.voiceShortcut.description == "⌃Z" && prefs.voiceShortcut.isHold)
    prefs.addStarterKeys()
    precondition(prefs.shortcuts.count == 12 && prefs.shortcuts.first == existing)
    precondition(prefs.order == old.order)
    prefs.removeShortcut(existing.id)
    prefs.addStarterKeys()
    precondition(prefs.shortcuts.count == 11 && !prefs.order.contains(existing.id))
    var voice = prefs.voiceShortcut
    voice.key = "Space"
    voice.hold = false
    prefs.saveShortcut(voice)
    let custom = Shortcut(name: "自定义", key: "F4", command: false, shift: true, option: true, hold: true)
    prefs.saveShortcut(custom)
    let restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs))
    precondition(restored.voiceShortcut == voice && restored.shortcuts.first == custom && restored.order.first == custom.id)
    precondition(!restored.order.contains(voice.id) && custom.description == "⌥⇧F4")

    // In-memory events only. Never select a real IME or post to the desktop.
    let model = KeyboardState()
    let runner = model.shortcutPress
    var source = "ABC", valid = true, events: [String] = []
    func start(_ key: Shortcut, owner: ShortcutPress.Owner? = nil) {
        runner.begin(key, owner: owner, valid: { valid }, current: { source }, select: {
            events.append("select")
            source = DoubaoVoice.sourceID
        }, press: {
            events.append("down")
            return .init(refresh: { events.append("refresh"); return true }, release: { events.append("up") })
        }, message: { events.append($0) })
    }
    start(existing)
    try await waitUntil { events == ["down", "up"] && runner.id == nil }
    precondition(events == ["down", "up"] && runner.id == nil && source == "ABC")
    events = []
    start(.voice)
    runner.stop()
    try await Task.sleep(for: .milliseconds(220))
    precondition(events.isEmpty)
    start(voice)
    try await waitUntil { events == ["select", "down", "up"] }
    precondition(events == ["select", "down", "up"])
    events = []
    start(.voice)
    try await waitUntil { events == ["down", "refresh"] }
    runner.stop()
    runner.stop()
    precondition(events == ["down", "refresh", "up"])
    events = []
    start(custom)
    try await waitUntil { events == ["down"] }
    valid = false
    try await waitUntil { events == ["down", "up"] && runner.id == nil }
    precondition(events == ["down", "up"] && runner.id == nil)
    valid = true
    events = []
    source = "ABC"
    start(voice)
    try await waitUntil { events == ["select"] }
    source = "other"
    try await waitUntil { events == ["select", DoubaoVoice.Failure.cancelled.rawValue] }
    precondition(events == ["select", DoubaoVoice.Failure.cancelled.rawValue])
    do {
        try await DoubaoVoice.prepare(current: { "ABC" }, select: { throw DoubaoVoice.Failure.missing }, valid: { true })
        preconditionFailure("missing input source")
    } catch DoubaoVoice.Failure.missing {}
    print("PASS shortcut migration, configuration, tap, hold, release, focus loss and simulated Doubao switching")

    model.shortcutDown = { start($0, owner: $1) }
    let mic = UUID(), grid = UUID(), pinned = UUID()
    source = DoubaoVoice.sourceID
    events = []
    model.handleHold(.voice, button: mic, event: .activate)
    try await waitUntil { events == ["down"] }
    precondition(runner.owner == .accessibility(mic) && events == ["down"])
    model.handleHold(.voice, button: mic, event: .gesture(true))
    model.handleHold(.voice, button: mic, event: .gesture(false))
    model.handleHold(custom, button: pinned, event: .gesture(true))
    model.handleHold(custom, button: pinned, event: .gesture(false))
    precondition(runner.owner == .accessibility(mic) && events == ["down"])
    model.handleHold(.voice, button: mic, event: .activate)
    precondition(runner.owner == nil && events == ["down", "up"])

    events = []
    model.handleHold(custom, button: grid, event: .gesture(true))
    model.handleHold(custom, button: pinned, event: .gesture(true))
    model.handleHold(custom, button: pinned, event: .gesture(false))
    model.handleHold(custom, button: grid, event: .activate)
    model.handleHold(custom, button: pinned, event: .disappear)
    try await waitUntil { events == ["down"] }
    precondition(runner.owner == .gesture(grid) && events == ["down"])
    model.handleHold(custom, button: grid, event: .gesture(false))
    precondition(runner.owner == nil && events == ["down", "up"])

    events = []
    model.handleHold(custom, button: pinned, event: .activate)
    try await waitUntil { events == ["down"] }
    model.handleHold(custom, button: grid, event: .disappear)
    precondition(runner.owner == .accessibility(pinned) && events == ["down"])
    model.handleHold(custom, button: pinned, event: .disappear)
    model.handleHold(custom, button: pinned, event: .disappear)
    precondition(runner.owner == nil && events == ["down", "up"])

    events = []
    model.handleHold(.voice, button: mic, event: .activate)
    model.handleHold(.voice, button: mic, event: .activate)
    try await Task.sleep(for: .milliseconds(220))
    precondition(events.isEmpty && runner.owner == nil)
    model.handleHold(.voice, button: mic, event: .activate)
    try await waitUntil { events == ["down"] }
    valid = false
    try await waitUntil { runner.owner == nil && events == ["down", "up"] }
    precondition(runner.owner == nil && events == ["down", "up"])
    print("PASS accessibility hold toggle, gesture isolation, early release, duplicate views, disappearance and focus loss")
    try await checkSpeechPress()
}

@MainActor
private func checkSpeechPress() async throws {
    let target = MockDictationTarget()
    let btn = UUID()

    // 1. Synchronous prepare failure must immediately clear owner and id.
    let missingError = SpeechFailure.missing(["en-ru-uk.tzf"])
    let syncSpeech = Dictation(
        prepare: { _ in throw missingError },
        authorization: { .authorized },
        requestAccess: { _ in },
        capture: { MockSpeechCapture() },
        recognize: { _, _ in "" }
    )
    let syncPress = ShortcutPress(speech: syncSpeech)
    var states = [Dictation.State]()
    syncPress.beginSpeech(owner: .accessibility(btn), language: "auto", target: target, valid: { true }) {
        states.append($0)
    }
    precondition(syncPress.owner == nil && syncPress.id == nil && !syncSpeech.active)
    precondition(states == [.failed(missingError.localizedDescription)])

    // 2. Synchronous microphone denial must immediately clear owner and id without touching capture.
    var captured = 0
    let deniedSpeech = Dictation(
        prepare: { _ in },
        authorization: { .denied },
        requestAccess: { _ in preconditionFailure("unexpected requestAccess on denied") },
        capture: { captured += 1; return MockSpeechCapture() },
        recognize: { _, _ in "" }
    )
    let deniedPress = ShortcutPress(speech: deniedSpeech)
    states = []
    deniedPress.beginSpeech(owner: .gesture(btn), language: "auto", target: target, valid: { true }) {
        states.append($0)
    }
    precondition(deniedPress.owner == nil && deniedPress.id == nil && !deniedSpeech.active && captured == 0)
    precondition(states == [.failed(SpeechFailure.microphone.localizedDescription)])

    // 3. Asynchronous capture failure after waiting must clear owner and id as soon as .failed fires.
    let failingMic = MockSpeechCapture()
    failingMic.failStart = true
    let asyncSpeech = Dictation(
        prepare: { _ in },
        authorization: { .authorized },
        requestAccess: { _ in },
        capture: { failingMic },
        recognize: { _, _ in "" }
    )
    let asyncPress = ShortcutPress(speech: asyncSpeech)
    states = []
    asyncPress.beginSpeech(owner: .accessibility(btn), language: "auto", target: target, valid: { true }) {
        states.append($0)
    }
    precondition(asyncPress.owner == .accessibility(btn) && asyncPress.id == Shortcut.voice.id && asyncSpeech.state == .waiting)
    try await waitUntil { asyncPress.owner == nil && asyncPress.id == nil }
    precondition(asyncPress.owner == nil && asyncPress.id == nil && !asyncSpeech.active)
    precondition(asyncSpeech.state == .failed(SpeechFailure.capture.localizedDescription))

    // 4. External cancel (.idle) clears held owner and id; normal hold -> finish commits text cleanly.
    let mic = MockSpeechCapture()
    let okSpeech = Dictation(
        prepare: { _ in },
        authorization: { .authorized },
        requestAccess: { _ in },
        capture: { mic },
        recognize: { _, _ in "你好" }
    )
    let okPress = ShortcutPress(speech: okSpeech)
    okPress.beginSpeech(owner: .accessibility(btn), language: "auto", target: target, valid: { true })
    precondition(okPress.owner == .accessibility(btn) && okPress.id == Shortcut.voice.id)
    okSpeech.cancel()
    precondition(okPress.owner == nil && okPress.id == nil && okSpeech.state == .idle)

    okPress.beginSpeech(owner: .gesture(btn), language: "auto", target: target, valid: { true })
    try await waitUntil { okSpeech.state == .listening }
    precondition(okPress.owner == .gesture(btn) && okPress.id == Shortcut.voice.id && mic.listening)
    okPress.finish()
    precondition(okPress.owner == nil && okPress.id == nil)
    try await waitUntil { !okSpeech.active && okSpeech.state == .idle }
    precondition(target.inserted == ["你好"] && okPress.owner == nil && okPress.id == nil && !mic.listening)

    // 5. After stop(), stale callbacks from the previous session must not invoke stateChanged or disturb a new session.
    let stopMic = MockSpeechCapture()
    let stopSpeech = Dictation(
        prepare: { _ in },
        authorization: { .authorized },
        requestAccess: { _ in },
        capture: { stopMic },
        recognize: { _, _ in "unused" }
    )
    let stopPress = ShortcutPress(speech: stopSpeech)
    var stopStates = [Dictation.State]()
    stopPress.beginSpeech(owner: .accessibility(btn), language: "auto", target: target, valid: { true }) {
        stopStates.append($0)
    }
    precondition(stopStates == [.waiting])
    let staleCallback = stopSpeech.changed
    stopPress.stop()
    precondition(stopPress.owner == nil && stopPress.id == nil && stopStates == [.waiting, .idle])
    staleCallback(.listening)
    staleCallback(.failed("stale"))
    stopSpeech.changed(.listening)
    stopSpeech.cancel()
    precondition(stopStates == [.waiting, .idle])

    var nextStates = [Dictation.State]()
    let nextBtn = UUID()
    stopPress.beginSpeech(owner: .gesture(nextBtn), language: "auto", target: target, valid: { true }) {
        nextStates.append($0)
    }
    staleCallback(.failed("stale"))
    staleCallback(.idle)
    precondition(stopPress.owner == .gesture(nextBtn) && stopPress.id == Shortcut.voice.id)
    precondition(stopStates == [.waiting, .idle] && nextStates == [.waiting])
    stopPress.stop()
    precondition(stopPress.owner == nil && stopPress.id == nil && nextStates == [.waiting, .idle])

    // 6. Re-entering beginSpeech synchronously inside stateChanged(.idle) during stop() must preserve the new session.
    let reenterMic = MockSpeechCapture()
    let reenterSpeech = Dictation(
        prepare: { _ in },
        authorization: { .authorized },
        requestAccess: { _ in },
        capture: { reenterMic },
        recognize: { _, _ in "unused" }
    )
    let reenterPress = ShortcutPress(speech: reenterSpeech)
    let reenteredBtn = UUID()
    var reenteredStates = [Dictation.State]()
    reenterPress.beginSpeech(owner: .accessibility(btn), language: "auto", target: target, valid: { true }) { state in
        if state == .idle {
            reenterPress.beginSpeech(owner: .gesture(reenteredBtn), language: "auto", target: target, valid: { true }) {
                reenteredStates.append($0)
            }
        }
    }
    reenterPress.stop()
    precondition(reenterPress.owner == .gesture(reenteredBtn) && reenterPress.id == Shortcut.voice.id)
    precondition(reenterSpeech.active && reenterSpeech.state == .waiting && reenteredStates == [.waiting])
    reenterPress.stop()
    precondition(reenterPress.owner == nil && reenterPress.id == nil && !reenterSpeech.active && reenteredStates == [.waiting, .idle])
    print("PASS ShortcutPress speech cleanup on sync/async failure, idle cancel, stop isolation, re-entrancy and normal commit")
}
