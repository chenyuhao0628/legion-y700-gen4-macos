// SPDX-License-Identifier: BSD-2-Clause-Patent
// Read-only declarative visual theme support for EldenUnlock (`lockscreen.theme`).
// Security invariant: executes ZERO third-party code, rejects symlinks/oversized files
// via lstat, clamps every visual parameter, and falls back instantly to `.glass` on any error.
import Darwin
import Foundation
import SwiftUI

struct LockscreenRGBA: Codable, Equatable, Sendable {
    let r: Double
    let g: Double
    let b: Double
    let a: Double

    var swiftUIColor: Color {
        Color(
            red: min(1.0, max(0.0, r.isFinite ? r : 1.0)),
            green: min(1.0, max(0.0, g.isFinite ? g : 1.0)),
            blue: min(1.0, max(0.0, b.isFinite ? b : 1.0)),
            opacity: min(1.0, max(0.0, a.isFinite ? a : 1.0))
        )
    }

    static func gray(_ w: Double, _ a: Double) -> LockscreenRGBA {
        LockscreenRGBA(r: w, g: w, b: w, a: a)
    }
}

struct LockscreenThemeSpec: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String?
    let clockFontDesign: String
    let clockScale: Double
    let clockColor: LockscreenRGBA
    let dateColor: LockscreenRGBA
    let backdropDimOpacity: Double
    let backdropTint: LockscreenRGBA
    let keyShape: String
    let keyMaterial: String
    let keyFill: LockscreenRGBA
    let keyBorder: LockscreenRGBA
    let keyTextColor: LockscreenRGBA
    let patternNodeColor: LockscreenRGBA
    let patternActiveColor: LockscreenRGBA
    let patternLineColor: LockscreenRGBA
    let patternErrorColor: LockscreenRGBA
    let faceTileBackground: LockscreenRGBA
    let faceAccentColor: LockscreenRGBA

    enum CodingKeys: String, CodingKey {
        case id, name, description
        case clockFontDesign = "clock_font_design"
        case clockScale = "clock_scale"
        case clockColor = "clock_color"
        case dateColor = "date_color"
        case backdropDimOpacity = "backdrop_dim_opacity"
        case backdropTint = "backdrop_tint"
        case keyShape = "key_shape"
        case keyMaterial = "key_material"
        case keyFill = "key_fill"
        case keyBorder = "key_border"
        case keyTextColor = "key_text_color"
        case patternNodeColor = "pattern_node_color"
        case patternActiveColor = "pattern_active_color"
        case patternLineColor = "pattern_line_color"
        case patternErrorColor = "pattern_error_color"
        case faceTileBackground = "face_tile_background"
        case faceAccentColor = "face_accent_color"
    }

    var resolvedFontDesign: Font.Design {
        switch clockFontDesign.lowercased() {
        case "serif": return .serif
        case "monospaced": return .monospaced
        case "default": return .default
        default: return .rounded
        }
    }

    var clampedClockScale: CGFloat {
        let raw = clockScale.isFinite ? clockScale : 1.0
        return CGFloat(min(1.45, max(0.75, raw)))
    }

    var clampedBackdropDim: Double {
        let raw = backdropDimOpacity.isFinite ? backdropDimOpacity : 0.0
        return min(0.85, max(0.0, raw))
    }

    var isRoundedSquareKeys: Bool {
        keyShape.lowercased() == "rounded_square"
    }

    static let glass = LockscreenThemeSpec(
        id: "org.elden.builtin.lockscreen.theme.glass",
        name: "液态玻璃",
        description: "默认通透暗色液态玻璃锁屏，自然融入系统壁纸。",
        clockFontDesign: "rounded",
        clockScale: 1.0,
        clockColor: .gray(1.0, 1.0),
        dateColor: .gray(1.0, 0.92),
        backdropDimOpacity: 0.0,
        backdropTint: .gray(0.0, 1.0),
        keyShape: "circle",
        keyMaterial: "glass",
        keyFill: .gray(0.0, 0.18),
        keyBorder: .gray(1.0, 0.22),
        keyTextColor: .gray(1.0, 1.0),
        patternNodeColor: .gray(1.0, 0.72),
        patternActiveColor: .gray(1.0, 0.95),
        patternLineColor: .gray(1.0, 0.88),
        patternErrorColor: LockscreenRGBA(r: 1.0, g: 0.27, b: 0.23, a: 0.92),
        faceTileBackground: LockscreenRGBA(r: 0.075, g: 0.067, b: 0.094, a: 0.94),
        faceAccentColor: .gray(1.0, 1.0)
    )

    static let minimalClock = LockscreenThemeSpec(
        id: "org.elden.builtin.lockscreen.theme.minimal_clock",
        name: "极简大时钟",
        description: "优雅衬线大号时钟与通透极简按键，突出壁纸氛围。",
        clockFontDesign: "serif",
        clockScale: 1.24,
        clockColor: LockscreenRGBA(r: 0.99, g: 0.98, b: 0.95, a: 1.0),
        dateColor: LockscreenRGBA(r: 0.96, g: 0.94, b: 0.90, a: 0.86),
        backdropDimOpacity: 0.18,
        backdropTint: LockscreenRGBA(r: 0.04, g: 0.05, b: 0.08, a: 1.0),
        keyShape: "circle",
        keyMaterial: "glass",
        keyFill: .gray(1.0, 0.06),
        keyBorder: .gray(1.0, 0.30),
        keyTextColor: LockscreenRGBA(r: 0.99, g: 0.98, b: 0.95, a: 1.0),
        patternNodeColor: .gray(1.0, 0.60),
        patternActiveColor: LockscreenRGBA(r: 0.99, g: 0.92, b: 0.72, a: 0.95),
        patternLineColor: LockscreenRGBA(r: 0.99, g: 0.92, b: 0.72, a: 0.88),
        patternErrorColor: LockscreenRGBA(r: 1.0, g: 0.36, b: 0.30, a: 0.92),
        faceTileBackground: LockscreenRGBA(r: 0.06, g: 0.07, b: 0.10, a: 0.88),
        faceAccentColor: LockscreenRGBA(r: 0.99, g: 0.92, b: 0.72, a: 1.0)
    )

    static let deepDark = LockscreenThemeSpec(
        id: "org.elden.builtin.lockscreen.theme.deep_dark",
        name: "深邃暗黑",
        description: "低眩光深色遮罩与圆角方块实体按键，适合夜间解锁。",
        clockFontDesign: "monospaced",
        clockScale: 0.96,
        clockColor: LockscreenRGBA(r: 0.92, g: 0.95, b: 1.0, a: 0.96),
        dateColor: LockscreenRGBA(r: 0.66, g: 0.74, b: 0.86, a: 0.90),
        backdropDimOpacity: 0.58,
        backdropTint: LockscreenRGBA(r: 0.02, g: 0.03, b: 0.05, a: 1.0),
        keyShape: "rounded_square",
        keyMaterial: "solid",
        keyFill: LockscreenRGBA(r: 0.12, g: 0.14, b: 0.18, a: 0.92),
        keyBorder: LockscreenRGBA(r: 0.36, g: 0.44, b: 0.58, a: 0.36),
        keyTextColor: LockscreenRGBA(r: 0.92, g: 0.95, b: 1.0, a: 0.98),
        patternNodeColor: LockscreenRGBA(r: 0.52, g: 0.64, b: 0.82, a: 0.78),
        patternActiveColor: LockscreenRGBA(r: 0.25, g: 0.68, b: 1.0, a: 0.96),
        patternLineColor: LockscreenRGBA(r: 0.25, g: 0.68, b: 1.0, a: 0.90),
        patternErrorColor: LockscreenRGBA(r: 1.0, g: 0.30, b: 0.26, a: 0.96),
        faceTileBackground: LockscreenRGBA(r: 0.05, g: 0.06, b: 0.09, a: 0.96),
        faceAccentColor: LockscreenRGBA(r: 0.25, g: 0.68, b: 1.0, a: 1.0)
    )

    static let builtinThemes: [LockscreenThemeSpec] = [glass, minimalClock, deepDark]
}

enum LockscreenThemeLoader {
    static let sharedThemeURL = URL(fileURLWithPath: "/Users/Shared/elden-lockscreen-theme.json")
    static let sharedSafeModeURL = URL(fileURLWithPath: "/Users/Shared/elden-lockscreen-safe-mode")
    static let maxThemeBytes: Int64 = 16_384

    private static func isSafeUsername(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 64, !name.contains("..") else { return false }
        return name.unicodeScalars.allSatisfy { sc in
            (sc.value >= 0x30 && sc.value <= 0x39)
                || (sc.value >= 0x41 && sc.value <= 0x5A)
                || (sc.value >= 0x61 && sc.value <= 0x7A)
                || sc.value == 0x2E || sc.value == 0x5F || sc.value == 0x2D
        }
    }

    static func load(
        username: String? = nil,
        sharedThemeURL: URL = sharedThemeURL,
        sharedSafeModeURL: URL = sharedSafeModeURL,
        safeModeFlagURL: URL? = nil
    ) -> LockscreenThemeSpec {
        let fm = FileManager.default
        if fm.fileExists(atPath: sharedSafeModeURL.path) {
            return .glass
        }
        if let customSafe = safeModeFlagURL, fm.fileExists(atPath: customSafe.path) {
            return .glass
        }
        if let username, isSafeUsername(username) {
            let userSafe = URL(fileURLWithPath: "/Users/\(username)/Library/Application Support/Elden/safe_mode.flag")
            if fm.fileExists(atPath: userSafe.path) {
                return .glass
            }
        }
        var st = stat()
        guard Darwin.lstat(sharedThemeURL.path, &st) == 0 else {
            return .glass
        }
        // Strictly reject symlinks, FIFOs, sockets, and oversized files inside SecurityAgent.
        guard (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0,
              Int64(st.st_size) <= maxThemeBytes else {
            return .glass
        }
        guard let data = try? Data(contentsOf: sharedThemeURL),
              let decoded = try? JSONDecoder().decode(LockscreenThemeSpec.self, from: data),
              !decoded.id.isEmpty else {
            return .glass
        }
        return decoded
    }

    static func writeSharedTheme(_ spec: LockscreenThemeSpec, to url: URL = sharedThemeURL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(spec)
        guard Int64(data.count) <= maxThemeBytes else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o644)], ofItemAtPath: url.path)
    }
}
