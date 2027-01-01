// SPDX-License-Identifier: BSD-2-Clause-Patent
import Darwin
import Foundation

@main
struct LockscreenThemeTests {
    static func main() throws {
        // 1. Built-in themes & clamping
        precondition(LockscreenThemeSpec.builtinThemes.count == 3)
        for t in LockscreenThemeSpec.builtinThemes {
            let enc = try JSONEncoder().encode(t)
            let dec = try JSONDecoder().decode(LockscreenThemeSpec.self, from: enc)
            precondition(dec == t)
            precondition(dec.clampedClockScale >= 0.75 && dec.clampedClockScale <= 1.45)
            precondition(dec.clampedBackdropDim >= 0.0 && dec.clampedBackdropDim <= 0.85)
        }

        // 2. Real bundled packs under plugins/builtin/lockscreen-packs decode cleanly
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let packCandidates = [
            cwd.appendingPathComponent("plugins/builtin/lockscreen-packs"),
            cwd.appendingPathComponent("legion-y700-gen4-macos/plugins/builtin/lockscreen-packs"),
        ]
        guard let root = packCandidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            fatalError("missing plugins/builtin/lockscreen-packs")
        }
        let dirs = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        precondition(dirs.count == 3, "expected 3 bundled lockscreen theme packs")
        for dir in dirs {
            let data = try Data(contentsOf: dir.appendingPathComponent("theme.json"))
            let spec = try JSONDecoder().decode(LockscreenThemeSpec.self, from: data)
            precondition(spec.id.hasPrefix("org.elden.builtin.lockscreen.theme."))
        }

        // 3. Loader security guards: valid, symlink reject, oversize reject, corrupt reject, safe mode fallback
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("elden-locktheme-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let themeURL = tmp.appendingPathComponent("theme.json")
        let safeURL = tmp.appendingPathComponent("safe.flag")
        let noSafeURL = tmp.appendingPathComponent("nosafe.flag")

        try LockscreenThemeLoader.writeSharedTheme(.deepDark, to: themeURL)
        let loaded = LockscreenThemeLoader.load(sharedThemeURL: themeURL, sharedSafeModeURL: noSafeURL)
        precondition(loaded == .deepDark)

        // Safe mode forces .glass
        try Data("1".utf8).write(to: safeURL)
        precondition(LockscreenThemeLoader.load(sharedThemeURL: themeURL, sharedSafeModeURL: safeURL) == .glass)

        // Symlink must be rejected -> .glass
        let linkURL = tmp.appendingPathComponent("link.json")
        precondition(Darwin.symlink(themeURL.path, linkURL.path) == 0)
        precondition(LockscreenThemeLoader.load(sharedThemeURL: linkURL, sharedSafeModeURL: noSafeURL) == .glass)

        // Oversized (> 16 KiB) must be rejected -> .glass
        let bigURL = tmp.appendingPathComponent("big.json")
        try Data(repeating: 0x20, count: 20_000).write(to: bigURL)
        precondition(LockscreenThemeLoader.load(sharedThemeURL: bigURL, sharedSafeModeURL: noSafeURL) == .glass)

        // Corrupt JSON -> .glass
        let badURL = tmp.appendingPathComponent("bad.json")
        try Data("{corrupt".utf8).write(to: badURL)
        precondition(LockscreenThemeLoader.load(sharedThemeURL: badURL, sharedSafeModeURL: noSafeURL) == .glass)

        // Out-of-range numeric values are clamped safely
        let clampedJSON = """
        {"id":"t","name":"T","clock_font_design":"serif","clock_scale":99.0,"clock_color":{"r":2,"g":-1,"b":0.5,"a":1},"date_color":{"r":1,"g":1,"b":1,"a":1},"backdrop_dim_opacity":-5.0,"backdrop_tint":{"r":0,"g":0,"b":0,"a":1},"key_shape":"rounded_square","key_material":"solid","key_fill":{"r":0,"g":0,"b":0,"a":1},"key_border":{"r":1,"g":1,"b":1,"a":0.5},"key_text_color":{"r":1,"g":1,"b":1,"a":1},"pattern_node_color":{"r":1,"g":1,"b":1,"a":1},"pattern_active_color":{"r":1,"g":1,"b":1,"a":1},"pattern_line_color":{"r":1,"g":1,"b":1,"a":1},"pattern_error_color":{"r":1,"g":0,"b":0,"a":1},"face_tile_background":{"r":0,"g":0,"b":0,"a":1},"face_accent_color":{"r":1,"g":1,"b":1,"a":1}}
        """
        let clamped = try JSONDecoder().decode(LockscreenThemeSpec.self, from: Data(clampedJSON.utf8))
        precondition(clamped.clampedClockScale == 1.45)
        precondition(clamped.clampedBackdropDim == 0.0)
        precondition(clamped.isRoundedSquareKeys)
        print("PASS: lockscreen.theme decoding, 3 bundled packs, symlink/oversize/corrupt/safe-mode fallbacks, and clamping")
    }
}
