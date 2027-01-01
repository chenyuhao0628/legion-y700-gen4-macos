// SPDX-License-Identifier: BSD-2-Clause-Patent
import Foundation

enum PackTests {
    static func run() throws {
        // 1. All 4 builtin themes & 4 builtin layouts exist and clamp cleanly
        precondition(KeyboardThemeSpec.builtinThemes.count == 4, "expected 4 builtin keyboard themes")
        precondition(KeyboardLayoutSpec.builtinLayouts.count == 4, "expected 4 builtin keyboard layouts")
        for theme in KeyboardThemeSpec.builtinThemes {
            let encoded = try JSONEncoder().encode(theme)
            let decoded = try JSONDecoder().decode(KeyboardThemeSpec.self, from: encoded)
            precondition(decoded == theme)
            precondition(decoded.clampedPanelOpacity >= 0.15 && decoded.clampedPanelOpacity <= 1.0)
            precondition(decoded.clampedKeyCornerRadius >= 2 && decoded.clampedKeyCornerRadius <= 18)
        }

        // 2. Bundled plugins/builtin/keyboard-packs/ pass Protocol v2 discovery (8 packs)
        let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let bundledDir = repoRoot.appendingPathComponent("plugins/builtin/keyboard-packs", isDirectory: true)
        let emptyDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("elden-kbpack-empty-\(UUID().uuidString)", isDirectory: true)
        let userDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("elden-kbpack-user-\(UUID().uuidString)", isDirectory: true)
        let slotURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("elden-kbpack-slot-\(UUID().uuidString).json")
        let safeFlagURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("elden-kbpack-safe-\(UUID().uuidString).flag")
        defer {
            try? FileManager.default.removeItem(at: emptyDir)
            try? FileManager.default.removeItem(at: userDir)
            try? FileManager.default.removeItem(at: slotURL)
            try? FileManager.default.removeItem(at: safeFlagURL)
        }
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)

        let discoveredBundled = EldenPluginDiscovery.discoverAll(builtinDir: bundledDir, adminDir: emptyDir, userDir: emptyDir)
        precondition(discoveredBundled.count == 13, "expected 13 bundled keyboard packs (8 core + 5 v2.1 content), got \(discoveredBundled.count)")
        precondition(discoveredBundled.allSatisfy { !$0.manifest.parsedKind.executesCode })

        // 3. Community theme with valid sound asset & path-traversal sound asset (traversal must be dropped)
        let goodThemeDir = userDir.appendingPathComponent("good-theme", isDirectory: true)
        try FileManager.default.createDirectory(at: goodThemeDir.appendingPathComponent("sounds"), withIntermediateDirectories: true)
        try Data("RIFF".utf8).write(to: goodThemeDir.appendingPathComponent("sounds/click.wav"))
        let goodManifest = #"{"api_version":2,"id":"com.community.kb.neon","name":"Neon","version":"1.0.0","kind":"theme_pack","slot":"keyboard.theme","payload":"theme.json","assets":["sounds/click.wav"],"capabilities":[]}"#
        try Data(goodManifest.utf8).write(to: goodThemeDir.appendingPathComponent("manifest.json"))
        var goodSpec = KeyboardThemeSpec.builtinThemes[1]
        goodSpec = KeyboardThemeSpec(
            id: "com.community.kb.neon", name: "Neon", description: "test", material: .transparent,
            panelOpacity: 0.9, blurRadius: 0, panelCornerRadius: 16, keyCornerRadius: 10, keyBorderWidth: 1.0,
            fontWeight: "medium", keyGapX: 6, keyGapY: 6, clickSoundAsset: "sounds/click.wav",
            light: goodSpec.light, dark: goodSpec.dark
        )
        try JSONEncoder().encode(goodSpec).write(to: goodThemeDir.appendingPathComponent("theme.json"))

        // Malformed theme JSON must be safely ignored
        let brokenThemeDir = userDir.appendingPathComponent("broken-theme", isDirectory: true)
        try FileManager.default.createDirectory(at: brokenThemeDir, withIntermediateDirectories: true)
        try Data(#"{"api_version":2,"id":"com.community.kb.bad","name":"Bad","version":"1.0.0","kind":"theme_pack","slot":"keyboard.theme","payload":"theme.json","capabilities":[]}"#.utf8)
            .write(to: brokenThemeDir.appendingPathComponent("manifest.json"))
        try Data(#"{"not_a_theme":true}"#.utf8).write(to: brokenThemeDir.appendingPathComponent("theme.json"))

        // Custom layout pack with valid rows + another with invalid key_code
        let customLayoutDir = userDir.appendingPathComponent("custom-layout", isDirectory: true)
        try FileManager.default.createDirectory(at: customLayoutDir, withIntermediateDirectories: true)
        try Data(#"{"api_version":2,"id":"com.community.kb.macro","name":"Macro Pad","version":"1.0.0","kind":"layout_pack","slot":"keyboard.layout","payload":"layout.json","capabilities":[]}"#.utf8)
            .write(to: customLayoutDir.appendingPathComponent("manifest.json"))
        let customLayout = KeyboardLayoutSpec(
            id: "com.community.kb.macro", name: "Macro Pad", description: "custom grid",
            presentation: "custom_grid", mappedBoards: nil,
            rows: [[
                KeyboardDeclarativeKey(id: "k_a", label: "A", shiftLabel: "A", subLabel: nil, symbol: nil, weight: 1.0, style: "normal", actionType: "vk", keyCode: 0, text: nil, modifier: nil, repeatable: true),
                KeyboardDeclarativeKey(id: "k_hi", label: "你好", shiftLabel: nil, subLabel: nil, symbol: nil, weight: 2.0, style: "accent", actionType: "text", keyCode: nil, text: "你好", modifier: nil, repeatable: false),
            ]],
            rowWeights: [1.0]
        )
        try JSONEncoder().encode(customLayout).write(to: customLayoutDir.appendingPathComponent("layout.json"))

        let badLayout = KeyboardLayoutSpec(
            id: "com.community.kb.badgrid", name: "Bad", description: nil,
            presentation: "custom_grid", mappedBoards: nil,
            rows: [[KeyboardDeclarativeKey(id: "bad", label: "X", shiftLabel: nil, subLabel: nil, symbol: nil, weight: 1, style: nil, actionType: "vk", keyCode: 999, text: nil, modifier: nil, repeatable: nil)]],
            rowWeights: nil
        )
        precondition(!badLayout.isValidCustomGrid, "out-of-range keyCode must be rejected")

        // Sound asset traversal inside theme.json must be dropped (soundURL == nil)
        let travThemeDir = userDir.appendingPathComponent("trav-theme", isDirectory: true)
        try FileManager.default.createDirectory(at: travThemeDir, withIntermediateDirectories: true)
        try Data(#"{"api_version":2,"id":"com.community.kb.trav","name":"Trav","version":"1.0.0","kind":"theme_pack","slot":"keyboard.theme","payload":"theme.json","capabilities":[]}"#.utf8)
            .write(to: travThemeDir.appendingPathComponent("manifest.json"))
        let travSpec = KeyboardThemeSpec(
            id: "com.community.kb.trav", name: "Trav", description: nil, material: .solid,
            panelOpacity: 1.0, blurRadius: 0, panelCornerRadius: 12, keyCornerRadius: 8, keyBorderWidth: 0.5,
            fontWeight: "regular", keyGapX: nil, keyGapY: nil, clickSoundAsset: "../../etc/passwd",
            light: goodSpec.light, dark: goodSpec.dark
        )
        try JSONEncoder().encode(travSpec).write(to: travThemeDir.appendingPathComponent("theme.json"))

        // 4. Snapshot loading, theme persistence, layout toggle, and safe mode fallback
        let initial = EldenSlotSelectionStore(activeSlots: ["keyboard.layout": customLayout.id])
        try initial.save(to: slotURL)
        let first = KeyboardPackRegistry.loadSnapshot(
            builtinDir: bundledDir, adminDir: emptyDir, userDir: userDir,
            slotStateURL: slotURL, safeModeFlagURL: safeFlagURL)
        precondition(first.enabledLayoutIds == KeyboardLayoutSpec.defaultEnabledLayoutIds + [customLayout.id])
        precondition(first.customGridLayouts().first?.id == first.activeLayoutId)
        KeyboardPackRegistry.saveActiveTheme("com.community.kb.neon", slotStateURL: slotURL, postNotification: false)
        let savedLayouts = KeyboardPackRegistry.saveEnabledLayouts(["org.elden.builtin.keyboard.layout.full", "com.community.kb.macro"], slotStateURL: slotURL, postNotification: false)
        precondition(savedLayouts.count == 2)
        // Attempting to save empty enabled layouts enforces >= 1 layout fallback
        let coerced = KeyboardPackRegistry.saveEnabledLayouts([], slotStateURL: slotURL, postNotification: false)
        precondition(coerced == [KeyboardLayoutSpec.defaultFullId])
        _ = KeyboardPackRegistry.saveEnabledLayouts(["org.elden.builtin.keyboard.layout.full", "com.community.kb.macro"], slotStateURL: slotURL, postNotification: false)

        let snap = KeyboardPackRegistry.loadSnapshot(
            builtinDir: bundledDir, adminDir: emptyDir, userDir: userDir,
            slotStateURL: slotURL, safeModeFlagURL: safeFlagURL
        )
        precondition(snap.activeTheme.id == "com.community.kb.neon")
        precondition(snap.activeTheme.soundURL != nil, "safe click sound asset must resolve")
        precondition(snap.themes.first(where: { $0.id == "com.community.kb.trav" })?.soundURL == nil, "traversal sound must be dropped")
        precondition(!snap.themes.contains(where: { $0.id == "com.community.kb.bad" }), "malformed theme must be ignored")
        precondition(snap.enabledBoards(includeSplit: true) == [.full])
        precondition(snap.customGridLayouts().map(\.id) == ["com.community.kb.macro"])

        // Safe mode forces builtin glass theme + all builtin layouts, hides community packs
        try Data("1".utf8).write(to: safeFlagURL)
        let safeSnap = KeyboardPackRegistry.loadSnapshot(
            builtinDir: bundledDir, adminDir: emptyDir, userDir: userDir,
            slotStateURL: slotURL, safeModeFlagURL: safeFlagURL
        )
        precondition(safeSnap.safeMode)
        precondition(safeSnap.activeTheme.id == KeyboardThemeSpec.defaultGlassId)
        precondition(!safeSnap.themes.contains(where: { $0.id == "com.community.kb.neon" }))
        precondition(safeSnap.enabledLayoutIds == KeyboardLayoutSpec.defaultEnabledLayoutIds)

        // 5. Protocol v2.1 content packs (lexicon, symbols, shortcuts) and IME gate
        precondition(snap.lexiconPacks.count >= 1, "expected at least 1 lexicon pack")
        precondition(snap.symbolPacks.count >= 2, "expected at least 2 symbols packs (default + developer)")
        precondition(snap.shortcutPacks.count >= 2, "expected at least 2 shortcuts packs (default + developer)")
        precondition(snap.symbolPacks.contains(where: { $0.id == "org.elden.builtin.keyboard.symbols.developer" }))
        precondition(snap.shortcutPacks.contains(where: { $0.id == "org.elden.builtin.keyboard.shortcuts.developer" }))

        // Extra lexicon pack loading (JSON format)
        let extraLexURL = userDir.appendingPathComponent("extra_lex.json")
        try Data(#"{"entries":[{"code":"nihk","word":"你好","freq":100000}]}"#.utf8).write(to: extraLexURL)
        let lex = try Lexicon(url: nil, extraPackURLs: [extraLexURL])
        let lexMatches = lex.lookup("nihk", rules: [], traditional: false)
        precondition(lexMatches.contains(where: { $0.text == "你好" }), "extra lexicon pack must contribute entries")

        // IME gate physical secure-field isolation & candidate sanitization
        precondition(!EldenPluginImeGate.validateRequest(raw: "nihk", isSecureField: true))
        precondition(EldenPluginImeGate.validateRequest(raw: "nihk", isSecureField: false))
        precondition(!EldenPluginImeGate.validateRequest(raw: "", isSecureField: false))
        let dirtyCands = [
            EldenPluginImeCandidate(text: "你好\n", consumed: 99, comment: "ok"),
            EldenPluginImeCandidate(text: "", consumed: 1, comment: nil),
        ]
        let cleanCands = EldenPluginImeGate.sanitizeCandidates(dirtyCands, rawLength: 4)
        precondition(cleanCands.count == 1)
        precondition(cleanCands[0].text == "你好")
        precondition(cleanCands[0].consumed == 4)
        print("PASS: keyboard theme/layout/v2.1 content packs, 13 bundled v2 manifests, IME gate, sound traversal guard, and safe mode")
    }
}
