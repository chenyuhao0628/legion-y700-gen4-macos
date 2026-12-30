// SPDX-License-Identifier: BSD-2-Clause-Patent
import Foundation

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
}
