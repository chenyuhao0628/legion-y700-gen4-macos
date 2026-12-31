// SPDX-License-Identifier: BSD-2-Clause-Patent
// Run from tools/EldenKeyboard with bash tests/run.sh.
import Foundation

@main
struct TypingTests {
    static func checkFocus() {
        for args in [[], ["--background"], ["--input-status"], ["--background", "--input-status"]] {
            var f = FocusPolicy<String>()
            precondition(f.launch(auto: true, trusted: true, arguments: args) == .none)
            precondition(f.update("A", visible: false) == .show)
            precondition(f.update(nil, visible: true) == .none)
            precondition(f.update("B", visible: true) == .none)
            f.manualHide()
            precondition(f.update("B", visible: false) == .none)
            precondition(f.update(nil, visible: false) == .none)
            precondition(f.update("B", visible: false) == .show)
            precondition(f.update(nil, visible: true) == .none)
            precondition(f.update(nil, visible: true) == .hide)
        }
        for bus in ["Bluetooth", "Bluetooth Low Energy", "USB"] {
            precondition(isExternalKeyboard(transport: bus, product: "Keyboard", vendor: 1, device: 2))
        }
        precondition(!isExternalKeyboard(transport: "USB", product: "", vendor: 0x1af4, device: 0x4b42))
        precondition(!isExternalKeyboard(transport: "USB", product: "Elden Virtual Keyboard", vendor: 1, device: 2))
        precondition(!isExternalKeyboard(transport: "SPMI", product: "Buttons", vendor: 0, device: 0))
        precondition(isExternalKeyboard(transport: "Virtual", product: "", vendor: 0x22d9, device: 0x3869))

        // Connecting an external keyboard hides an auto-opened panel, then restores auto-show on disconnect.
        var external = FocusPolicy<Int>()
        precondition(external.update(1, visible: false) == .show)
        precondition(external.suspendAutomatic() == .hide)
        precondition(external.update(1, visible: false) == .show)

        // Connecting and disconnecting an external keyboard preserves a manual dismissal for the same editor.
        var dismissed = FocusPolicy<Int>()
        precondition(dismissed.update(1, visible: false) == .show)
        dismissed.manualHide()
        precondition(dismissed.suspendAutomatic() == .none)
        precondition(dismissed.update(1, visible: false) == .none)
        precondition(dismissed.update(2, visible: false) == .show)

        var pinned = FocusPolicy<Int>()
        precondition(pinned.launch(auto: true, trusted: true, arguments: ["--show"], external: true) == .show)
        precondition(pinned.update(1, visible: true) == .none)
        precondition(pinned.update(nil, visible: true) == .none)
        precondition(pinned.update(nil, visible: true) == .none)
        precondition(pinned.suspendAutomatic() == .none)
        precondition(pinned.reset() == .none)

        // Manual mode (!auto) still opens on launch even when an external keyboard is connected.
        var manualLaunch = FocusPolicy<Int>()
        precondition(manualLaunch.launch(auto: false, trusted: true, arguments: [], external: true) == .show)
        precondition(manualLaunch.launch(auto: false, trusted: true, arguments: ["--background"], external: false) == .none)

        // Automatic fallback before Accessibility trust is suppressed when an external keyboard is connected.
        var suppressedFallback = FocusPolicy<Int>()
        precondition(suppressedFallback.launch(auto: true, trusted: false, arguments: [], external: true) == .none)

        var fallback = FocusPolicy<Int>()
        precondition(fallback.launch(auto: true, trusted: false, arguments: [], external: false) == .show)
        precondition(fallback.suspendAutomatic() == .hide)
        precondition(fallback.launch(auto: true, trusted: false, arguments: [], external: false) == .show)
        precondition(fallback.update(nil, visible: true) == .none)
        precondition(fallback.update(nil, visible: true) == .hide)

        // Lock-screen auto-open is hidden if an external keyboard connects while locked,
        // while a panel opened manually via the lock pill stays visible.
        var lockAuto = LockPanelPolicy()
        precondition(!lockAuto.lock(external: true, visible: false))
        precondition(lockAuto.lock(external: false, visible: false))
        precondition(lockAuto.externalConnected(locked: true))
        precondition(!lockAuto.externalConnected(locked: true))
        precondition(lockAuto.unlock())

        var lockManual = LockPanelPolicy()
        precondition(!lockManual.lock(external: true, visible: false))
        lockManual.manualTap()
        precondition(!lockManual.externalConnected(locked: true))
        precondition(lockManual.unlock())

        var lockAutoThenDismiss = LockPanelPolicy()
        precondition(lockAutoThenDismiss.lock(external: false, visible: false))
        lockAutoThenDismiss.hide()
        precondition(!lockAutoThenDismiss.externalConnected(locked: true))
        precondition(lockAutoThenDismiss.unlock())
        print("PASS focus policy")
    }

    static func checkPanelSizes() {
        let desktop = CGSize(width: 1600, height: 900)
        let nine = PanelSizePreset.standard.size(for: desktop, nine: true)
        let full = PanelSizePreset.standard.size(for: desktop, nine: false)
        precondition(nine.width.rounded() == 448 && nine.height == 400)
        precondition(full == CGSize(width: 920, height: 350))
        let limit = CGRect(x: -1000, y: 40, width: 960, height: 700)
        for x in [limit.minX, limit.midX, limit.maxX] {
            for y in [limit.minY, limit.maxY] {
                let anchor = CGPoint(x: x, y: y)
                for size in [nine, full] {
                    let panel = KeyboardGeometry.frame(size: size, bottomCenter: anchor, in: limit)
                    precondition(limit.contains(panel))
                    if x == limit.midX { precondition(panel.midX == x) }
                    if y == limit.minY { precondition(panel.minY == y) }
                }
            }
        }
        for screen in [CGSize(width: 760, height: 1160), CGSize(width: 1216, height: 680), desktop] {
            for preset in PanelSizePreset.allCases {
                let size = preset.size(for: screen, nine: true)
                let fitted = KeyboardGeometry.fit(size, in: screen, nine: true)
                precondition(fitted.width >= 384 && fitted.width < 530 && fitted.height >= 300)
                precondition(fitted.width / fitted.height < 1.3)
            }
        }
        let frame = CGRect(x: -800, y: 120, width: 448, height: 448)
        let reduced = KeyboardGeometry.resized(frame, corner: .topRight, delta: CGPoint(x: -200, y: -200),
                                               in: limit, nine: true, previewHeight: 48)
        precondition(reduced.origin == frame.origin && reduced.size == CGSize(width: 384, height: 348))
        let suite = "EldenKeyboard.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(NSStringFromSize(full), forKey: "CustomPanelSize")
        defaults.set(true, forKey: "UsesCustomSize")
        var nineSizing = PanelSizing(nine: true, defaults: defaults)
        precondition(nineSizing.custom == nil && !nineSizing.usingCustom)
        nineSizing.custom = CGSize(width: 405, height: 364)
        nineSizing.usingCustom = true
        nineSizing.save(nine: true, defaults: defaults)
        precondition(PanelSizing(nine: true, defaults: defaults).custom == nineSizing.custom)
        precondition(PanelSizing(nine: false, defaults: defaults).custom == full)
        nineSizing.cycle()
        precondition(nineSizing.preset == .compact && !nineSizing.usingCustom)
        for _ in 0..<3 { nineSizing.cycle() }
        precondition(nineSizing.usingCustom)
        print("PASS adaptive keyboard frames, independent presets and saved sizes")
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        try await checkShortcuts()
        checkCandidateInsertion()
        checkPanelSizes()
        checkNumberPad()
        try await checkTopStripLayout()
        let panel = KeyboardState()
        panel.previewText = ""
        panel.prefs = Preferences()
        precondition(panel.showsLayoutSwitch)
        panel.prefs.board = .nine
        precondition(panel.board == .nine && panel.mode == .pinyin && panel.showsLayoutSwitch)
        precondition(panel.usesNineSize)
        panel.prefs.board = .digits
        precondition(panel.usesNineSize)
        panel.prefs.board = .symbols
        precondition(panel.usesNineSize)
        panel.prefs.board = .nine
        panel.updatePageSize(for: 448)
        panel.page = 2
        panel.updatePageSize(for: 384)
        precondition(panel.pageSize == 2 && panel.page == 3)
        panel.raw = "64"
        precondition(!panel.showsLayoutSwitch)
        panel.clear()
        panel.secure = true
        precondition(!panel.showsLayoutSwitch && !panel.usesNineSize && panel.board == .full && panel.mode == .system)
        panel.secure = false
        precondition(panel.board == .nine && panel.showsLayoutSwitch)
        panel.panel = "表情"
        precondition(!panel.showsLayoutSwitch)
        checkFocus()
        checkKeyClicks()
        checkSpotlight()
        try checkWebFocus()
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try "ni 泥 1\nni 你 100\nhao 好 90\n".write(to: fixture, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let unordered = try Lexicon(url: fixture)
        precondition(unordered.lookup("nihao", rules: [], traditional: false).first?.text == "你好")
        let lexicon = try Lexicon(url: URL(fileURLWithPath: "Pinyin.txt"))
        let t9 = KeyboardState()
        t9.previewText = ""
        t9.prefs = Preferences()
        t9.prefs.board = .nine
        func typeDigits(_ digits: String, owner: pid_t) {
            for digit in digits { t9.appendDigit(digit.wholeNumberValue!, owner: owner, lexicon: lexicon) }
        }
        typeDigits("74", owner: 1)
        typeDigits("6", owner: 2)
        t9.focusChanged(to: 2, attaching: true)  // foreground app first reported after key-up
        typeDigits("4", owner: 2)
        t9.focusChanged(to: 2, attaching: true)  // editor became available later
        typeDigits("426", owner: 2)
        precondition(t9.raw == "64426" && t9.choices.first?.text == "你好")
        t9.focusChanged(to: 2, attaching: false)
        precondition(t9.raw.isEmpty && t9.nineKeyOwner == nil)
        typeDigits("4", owner: 2)
        precondition(t9.choices.isEmpty && !t9.restartDigits)
        typeDigits("4", owner: 2)
        precondition(t9.restartDigits && t9.raw == "44")
        typeDigits("64426", owner: 2)
        precondition(t9.choices.first?.text == "你好" && !t9.restartDigits)
        t9.focusChanged(to: 3, attaching: true)
        precondition(t9.raw.isEmpty)
        typeDigits("744543", owner: 3)
        precondition(t9.choices.first?.text == "世界")
        t9.secure = true
        t9.focusChanged(to: 3, attaching: true)
        precondition(t9.raw.isEmpty)
        print("PASS T9 delayed focus, app and field changes, secure input and invalid prefix recovery")
        func lookup(_ code: String, _ rules: Set<String> = [], traditional: Bool = false) -> [Suggestion] {
            lexicon.lookup(code, rules: rules, traditional: traditional)
        }
        precondition(lookup("").isEmpty)
        precondition(lookup("nihao").first == Suggestion(text: "你好", consumed: 5))
        precondition(lookup("nihao").contains(Suggestion(text: "你", consumed: 2)))
        precondition(lookup("zhongguo", traditional: true).first?.text == "中國")
        precondition(lookup("jintiantianqi").first?.text == "今天天气")
        precondition(lookup("wei").first?.text == "为")
        precondition(lookup("weinihao").first?.text == "为你好")
        precondition(!lookup("zongguo").contains { $0.text == "中国" })
        precondition(lookup("zongguo", ["zh/z"]).contains { $0.text == "中国" })
        precondition(lookup("lin", ["n/l"]).contains { $0.text == "您" })
        precondition(lookup("pin", ["in/ing"]).contains { $0.text == "平" })
        precondition(lookup("shi").count > 5)
        precondition(NineKey.encode("nihao") == "64426")
        precondition(NineKey.encode("lv") == "58" && NineKey.encode("a!") == nil)
        func nine(_ digits: String) -> [Suggestion] { lexicon.lookupDigits(digits, traditional: false) }
        for input in ["", "1", "10", "64x", String(repeating: "9", count: 31)] {
            precondition(nine(input).isEmpty)
        }
        precondition(unordered.lookupDigits("64426", traditional: false).first?.text == "你好")
        precondition(nine("64426").first == Suggestion(text: "你好", consumed: 5))
        precondition(nine("64426").contains(Suggestion(text: "你", consumed: 2)))
        precondition(nine("426").first?.text == "好")
        precondition(nine("94664936").first?.text == "中文")
        precondition(lexicon.lookupDigits("94664486", traditional: true).first?.text == "中國")
        precondition(nine("64426744543").first?.text == "你好世界")
        precondition(nine("64").first?.text == "你")
        precondition(lexicon.spellings(for: "64").prefix(2).elementsEqual(["ni", "mi"]))
        let filtered = lexicon.lookupDigits("64426", spelling: "mi", traditional: false)
        precondition(filtered.first == Suggestion(text: "米", consumed: 2))
        precondition(filtered.allSatisfy { $0.consumed == 2 } && !filtered.contains { $0.text == "你" })
        precondition(lexicon.lookupDigits("64", spelling: "hao", traditional: false).isEmpty)
        precondition(Set(nine("74").map { $0.text }).count == nine("74").count && nine("74").count <= 96)
        print("PASS nine-key mapping, disambiguation, prefixes, phrases, traditional and bounds")
        var keyboard = [Character: CGPoint]()
        for (y, row) in ["qwertyuiop", "asdfghjkl", "zxcvbnm"].enumerated() {
            for (x, key) in row.enumerated() {
                keyboard[key] = CGPoint(x: x * 50 + y * 13, y: y * 44)
            }
        }
        for (word, chinese) in [("hello", false), ("nihao", true)] {
            let points = word.compactMap { keyboard[$0] }
            let results = lexicon.glide(
                path: points, ends: String(word.first!) + String(word.last!),
                centers: keyboard, chinese: chinese)
            precondition(results.first == word)
        }
        let wide = CGSize(width: 89, height: 31)
        precondition(GlideGesture.started(from: .zero, to: CGPoint(x: 4, y: 33), key: wide))
        precondition(!GlideGesture.started(from: .zero, to: CGPoint(x: 6, y: 4), key: wide))
        precondition(GlideGesture.endpoint(CGPoint(x: 46, y: 0), centers: ["n": .zero], key: wide) == "n")
        precondition(GlideGesture.endpoint(CGPoint(x: 46, y: 65), centers: ["n": .zero], key: wide) == nil)
        let screen = CGSize(width: 800, height: 600)
        precondition(
            KeyboardGeometry.fit(CGSize(width: 638, height: 372), in: screen) == CGSize(width: 638, height: 372))
        precondition(
            KeyboardGeometry.fit(CGSize(width: 1050, height: 200), in: screen) == CGSize(width: 800, height: 240))
        let display = CGRect(x: -800, y: 30, width: 800, height: 600)
        for y in [40, 200, 360] {
            let keyboard = CGRect(x: -752, y: y, width: 630, height: 240)
            let grip = KeyboardGeometry.gripFrame(for: keyboard, in: display)
            precondition(display.contains(grip) && grip.midX == keyboard.midX)
            precondition(y <= 200 ? grip.minY == keyboard.maxY : grip.maxY == keyboard.minY)
        }
        let start = CGRect(x: -730, y: 150, width: 600, height: 320)
        for corner in KeyboardGeometry.Corner.allCases {
            for d in [-500, -30, 0, 30, 500] {
                let delta = CGPoint(x: corner.left ? -d : d, y: corner.top ? d : -d)
                let rect = KeyboardGeometry.resized(start, corner: corner, delta: delta, in: display)
                precondition(display.contains(rect))
                precondition(rect.width >= 530 && rect.height >= 240)
                precondition(corner.left ? rect.maxX == start.maxX : rect.minX == start.minX)
                precondition(corner.top ? rect.minY == start.minY : rect.maxY == start.maxY)
                if abs(d) <= 30 {
                    precondition(rect.width == 600 + CGFloat(d) && rect.height == 320 + CGFloat(d))
                }
            }
        }
        var prefs = Preferences()
        precondition(TypingMode.resolve(id: "com.apple.inputmethod.SCIM.ITABC", language: "zh-Hans") == .pinyin)
        precondition(TypingMode.resolve(id: "com.apple.keylayout.ABC", language: "en") == .english)
        precondition(TypingMode.resolve(id: "com.apple.inputmethod.SCIM.Wubi", language: "zh-Hans") == .system)
        prefs.board = .touch
        precondition(prefs.supportsGlide)
        prefs.board = .digits
        precondition(!prefs.supportsGlide && prefs.letters == .touch)
        prefs.board = .nine
        precondition(!prefs.supportsGlide && prefs.letters == .nine)
        prefs.board = .symbols
        precondition(prefs.letters == .nine)
        let savedNine = try JSONEncoder().encode(prefs)
        let restoredNine = try JSONDecoder().decode(Preferences.self, from: savedNine)
        precondition(restoredNine.board == .symbols && restoredNine.letters == .nine)
        precondition(restoredNine.qwerty == .touch)
        prefs.board = .full
        prefs.board = .nine
        precondition(prefs.qwerty == .full)
        prefs.board = .full
        precondition(prefs.supportsGlide)
        let shortcut = Shortcut(name: "另存", key: "S", shift: true)
        prefs.shortcuts.append(shortcut)
        prefs.order.insert(shortcut.id, at: 0)
        let data = try JSONEncoder().encode(prefs)
        let copy = try JSONDecoder().decode(Preferences.self, from: data)
        precondition(copy == prefs && copy.shortcuts.first?.flags == [.maskCommand, .maskShift])

        // CapsLockTracker (iDroid #5458): drop held/repeated downs, sync system Caps Lock, avoid double-Shift.
        var caps = CapsLockTracker()
        precondition(!caps.effectiveOn)
        precondition(caps.pressDown(isRepeat: false) && caps.virtualOn && caps.effectiveOn)
        precondition(!caps.pressDown(isRepeat: true) && caps.virtualOn)   // held repeat dropped
        precondition(!caps.pressDown(isRepeat: false) && caps.virtualOn)  // duplicate down before release dropped
        caps.release()
        precondition(caps.shouldInsertShiftForLetter(explicitShift: false, hasShortcutModifier: false))
        precondition(!caps.shouldInsertShiftForLetter(explicitShift: true, hasShortcutModifier: false))
        precondition(!caps.shouldInsertShiftForLetter(explicitShift: false, hasShortcutModifier: true))
        // Physical keyboard turns system Caps Lock ON: do NOT double-insert Shift.
        _ = caps.syncSystemCapsLock(true)
        precondition(caps.effectiveOn && !caps.shouldInsertShiftForLetter(explicitShift: false, hasShortcutModifier: false))
        // Physical keyboard turns system Caps Lock OFF: clears latch cleanly so LED turns off.
        precondition(caps.syncSystemCapsLock(false) && !caps.effectiveOn && !caps.virtualOn)

        // UnicodeTextChunker (iDroid #2850/#5291): CRLF normalization, 16-unit chunking, surrogate pair safety.
        precondition(UnicodeTextChunker.chunks(of: "").isEmpty)
        let crlf = UnicodeTextChunker.chunks(of: "a\r\nb\r\n")
        precondition(crlf.count == 1 && String(utf16CodeUnits: crlf[0], count: crlf[0].count) == "a\nb\n")
        let emojiRun = String(repeating: "😀", count: 10) // 20 UTF-16 code units (10 surrogate pairs)
        let emojiChunks = UnicodeTextChunker.chunks(of: emojiRun, maxUnits: 5) // odd limit must not split pair!
        precondition(emojiChunks.allSatisfy { $0.count == 4 }) // 2 emojis = 4 units per chunk
        let rebuilt = emojiChunks.map { String(utf16CodeUnits: $0, count: $0.count) }.joined()
        precondition(rebuilt == emojiRun)
        print("PASS: composition, fuzzy input, script, glide, layout, preferences, CapsLockTracker, and UnicodeTextChunker")
    }
}
