// SPDX-License-Identifier: BSD-2-Clause-Patent
// Protocol v2 Keyboard Pack Engine: declarative themes (`keyboard.theme`),
// declarative/mapped layouts (`keyboard.layout`), safe click-sound resolution,
// and SlotManager (`slot_state.json`) integration.
import AppKit
import Darwin
import Foundation

enum KeyboardSurfaceMaterial: String, Codable, CaseIterable, Sendable {
    case glass
    case frosted
    case transparent
    case solid
}

struct KeyboardColorRGBA: Codable, Equatable, Sendable {
    let r: Double
    let g: Double
    let b: Double
    let a: Double

    var nsColor: NSColor {
        NSColor(
            srgbRed: CGFloat(min(1.0, max(0.0, r))),
            green: CGFloat(min(1.0, max(0.0, g))),
            blue: CGFloat(min(1.0, max(0.0, b))),
            alpha: CGFloat(min(1.0, max(0.0, a)))
        )
    }

    static func gray(_ w: Double, _ a: Double) -> KeyboardColorRGBA {
        KeyboardColorRGBA(r: w, g: w, b: w, a: a)
    }

    static let accentBlue = KeyboardColorRGBA(r: 0.04, g: 0.48, b: 1.0, a: 0.92)
    static let accentBlueLocked = KeyboardColorRGBA(r: 0.04, g: 0.48, b: 1.0, a: 0.84)
    static let accentBlueOneShot = KeyboardColorRGBA(r: 0.04, g: 0.48, b: 1.0, a: 0.42)
}

struct KeyboardThemePalette: Codable, Equatable, Sendable {
    let panelBackground: KeyboardColorRGBA?
    let panelBorder: KeyboardColorRGBA?
    let keyFill: KeyboardColorRGBA
    let functionKeyFill: KeyboardColorRGBA
    let accentKeyFill: KeyboardColorRGBA
    let pressedFill: KeyboardColorRGBA
    let stickyLockedFill: KeyboardColorRGBA
    let stickyOneShotFill: KeyboardColorRGBA
    let borderColor: KeyboardColorRGBA
    let pressedBorderColor: KeyboardColorRGBA
    let labelColor: KeyboardColorRGBA
    let secondaryLabelColor: KeyboardColorRGBA
    let activeLabelColor: KeyboardColorRGBA
}

struct KeyboardThemeSpec: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String?
    let material: KeyboardSurfaceMaterial
    let panelOpacity: Double
    let blurRadius: Double
    let panelCornerRadius: Double
    let keyCornerRadius: Double
    let keyBorderWidth: Double
    let fontWeight: String
    let keyGapX: Double?
    let keyGapY: Double?
    let clickSoundAsset: String?
    let light: KeyboardThemePalette
    let dark: KeyboardThemePalette

    enum CodingKeys: String, CodingKey {
        case id, name, description, material, light, dark
        case panelOpacity = "panel_opacity"
        case blurRadius = "blur_radius"
        case panelCornerRadius = "panel_corner_radius"
        case keyCornerRadius = "key_corner_radius"
        case keyBorderWidth = "key_border_width"
        case fontWeight = "font_weight"
        case keyGapX = "key_gap_x"
        case keyGapY = "key_gap_y"
        case clickSoundAsset = "click_sound_asset"
    }

    var clampedPanelOpacity: CGFloat {
        CGFloat(min(1.0, max(0.15, panelOpacity.isFinite ? panelOpacity : 1.0)))
    }

    var clampedBlurRadius: CGFloat {
        CGFloat(min(40.0, max(0.0, blurRadius.isFinite ? blurRadius : 18.0)))
    }

    var clampedPanelCornerRadius: CGFloat {
        CGFloat(min(28.0, max(0.0, panelCornerRadius.isFinite ? panelCornerRadius : 18.0)))
    }

    var clampedKeyCornerRadius: CGFloat {
        CGFloat(min(18.0, max(2.0, keyCornerRadius.isFinite ? keyCornerRadius : 8.0)))
    }

    var clampedBorderWidth: CGFloat {
        CGFloat(min(2.5, max(0.0, keyBorderWidth.isFinite ? keyBorderWidth : 0.65)))
    }

    var resolvedGapX: CGFloat {
        let raw = keyGapX ?? 5.0
        return CGFloat(min(12.0, max(2.0, raw.isFinite ? raw : 5.0)))
    }

    var resolvedGapY: CGFloat {
        let raw = keyGapY ?? 5.0
        return CGFloat(min(12.0, max(2.0, raw.isFinite ? raw : 5.0)))
    }

    func palette(isDark: Bool) -> KeyboardThemePalette {
        isDark ? dark : light
    }

    var forcedAppearanceName: NSAppearance.Name? {
        if material == .frosted, let bg = light.panelBackground {
            let lum = 0.2126 * bg.r + 0.7152 * bg.g + 0.0722 * bg.b
            if lum < 0.35 { return .darkAqua }
        }
        if material == .solid, let bg = dark.panelBackground {
            let lum = 0.2126 * bg.r + 0.7152 * bg.g + 0.0722 * bg.b
            if lum > 0.70 { return .aqua }
        }
        return nil
    }

    func resolvedFontWeight(active: Bool) -> NSFont.Weight {
        if active { return .semibold }
        switch fontWeight.lowercased() {
        case "light": return .light
        case "medium": return .medium
        case "semibold": return .semibold
        case "bold": return .bold
        default: return .regular
        }
    }

    static let defaultGlassId = "org.elden.builtin.keyboard.theme.glass"

    static let builtinThemes: [KeyboardThemeSpec] = [
        KeyboardThemeSpec(
            id: "org.elden.builtin.keyboard.theme.glass",
            name: "液态玻璃",
            description: "默认原生液态玻璃质感，兼顾通透与清晰度。",
            material: .glass,
            panelOpacity: 1.0,
            blurRadius: 20,
            panelCornerRadius: 18,
            keyCornerRadius: 8,
            keyBorderWidth: 0.65,
            fontWeight: "regular",
            keyGapX: 5,
            keyGapY: 5,
            clickSoundAsset: nil,
            light: KeyboardThemePalette(
                panelBackground: nil,
                panelBorder: nil,
                keyFill: .gray(0.99, 0.86),
                functionKeyFill: .gray(0.85, 0.72),
                accentKeyFill: .gray(0.90, 0.88),
                pressedFill: .accentBlue,
                stickyLockedFill: .accentBlueLocked,
                stickyOneShotFill: .accentBlueOneShot,
                borderColor: .gray(0.0, 0.12),
                pressedBorderColor: .gray(1.0, 0.55),
                labelColor: .gray(0.10, 1.0),
                secondaryLabelColor: .gray(0.10, 0.61),
                activeLabelColor: .gray(1.0, 1.0)
            ),
            dark: KeyboardThemePalette(
                panelBackground: nil,
                panelBorder: nil,
                keyFill: .gray(0.28, 0.74),
                functionKeyFill: .gray(0.19, 0.68),
                accentKeyFill: .gray(0.34, 0.80),
                pressedFill: .accentBlue,
                stickyLockedFill: .accentBlueLocked,
                stickyOneShotFill: .accentBlueOneShot,
                borderColor: .gray(1.0, 0.14),
                pressedBorderColor: .gray(1.0, 0.55),
                labelColor: .gray(0.95, 1.0),
                secondaryLabelColor: .gray(0.95, 0.61),
                activeLabelColor: .gray(1.0, 1.0)
            )
        ),
        KeyboardThemeSpec(
            id: "org.elden.builtin.keyboard.theme.transparent",
            name: "全透明极简",
            description: "超低遮挡全透明面板与细线键帽边框，不挡底层内容。",
            material: .transparent,
            panelOpacity: 0.92,
            blurRadius: 0,
            panelCornerRadius: 16,
            keyCornerRadius: 10,
            keyBorderWidth: 0.9,
            fontWeight: "medium",
            keyGapX: 5,
            keyGapY: 5,
            clickSoundAsset: nil,
            light: KeyboardThemePalette(
                panelBackground: .gray(1.0, 0.08),
                panelBorder: .gray(0.0, 0.16),
                keyFill: .gray(1.0, 0.18),
                functionKeyFill: .gray(0.92, 0.12),
                accentKeyFill: KeyboardColorRGBA(r: 0.04, g: 0.48, b: 1.0, a: 0.22),
                pressedFill: KeyboardColorRGBA(r: 0.04, g: 0.48, b: 1.0, a: 0.78),
                stickyLockedFill: KeyboardColorRGBA(r: 0.04, g: 0.48, b: 1.0, a: 0.68),
                stickyOneShotFill: KeyboardColorRGBA(r: 0.04, g: 0.48, b: 1.0, a: 0.34),
                borderColor: .gray(0.0, 0.24),
                pressedBorderColor: .gray(1.0, 0.75),
                labelColor: .gray(0.08, 0.96),
                secondaryLabelColor: .gray(0.08, 0.64),
                activeLabelColor: .gray(1.0, 1.0)
            ),
            dark: KeyboardThemePalette(
                panelBackground: .gray(0.0, 0.12),
                panelBorder: .gray(1.0, 0.20),
                keyFill: .gray(1.0, 0.09),
                functionKeyFill: .gray(1.0, 0.05),
                accentKeyFill: KeyboardColorRGBA(r: 0.18, g: 0.60, b: 1.0, a: 0.26),
                pressedFill: KeyboardColorRGBA(r: 0.18, g: 0.60, b: 1.0, a: 0.78),
                stickyLockedFill: KeyboardColorRGBA(r: 0.18, g: 0.60, b: 1.0, a: 0.68),
                stickyOneShotFill: KeyboardColorRGBA(r: 0.18, g: 0.60, b: 1.0, a: 0.34),
                borderColor: .gray(1.0, 0.28),
                pressedBorderColor: .gray(1.0, 0.80),
                labelColor: .gray(0.98, 0.98),
                secondaryLabelColor: .gray(0.92, 0.68),
                activeLabelColor: .gray(1.0, 1.0)
            )
        ),
        KeyboardThemeSpec(
            id: "org.elden.builtin.keyboard.theme.frosted_dark",
            name: "深色磨砂实体",
            description: "沉稳石墨灰实体键帽与柔和磨砂背板，适合弱光环境盲打。",
            material: .frosted,
            panelOpacity: 0.98,
            blurRadius: 24,
            panelCornerRadius: 16,
            keyCornerRadius: 7,
            keyBorderWidth: 0.75,
            fontWeight: "medium",
            keyGapX: 5,
            keyGapY: 5,
            clickSoundAsset: nil,
            light: KeyboardThemePalette(
                panelBackground: KeyboardColorRGBA(r: 0.12, g: 0.13, b: 0.15, a: 0.56),
                panelBorder: .gray(1.0, 0.12),
                keyFill: KeyboardColorRGBA(r: 0.24, g: 0.25, b: 0.28, a: 0.94),
                functionKeyFill: KeyboardColorRGBA(r: 0.17, g: 0.18, b: 0.20, a: 0.94),
                accentKeyFill: KeyboardColorRGBA(r: 0.32, g: 0.34, b: 0.39, a: 0.96),
                pressedFill: KeyboardColorRGBA(r: 0.22, g: 0.56, b: 0.98, a: 0.96),
                stickyLockedFill: KeyboardColorRGBA(r: 0.22, g: 0.56, b: 0.98, a: 0.86),
                stickyOneShotFill: KeyboardColorRGBA(r: 0.22, g: 0.56, b: 0.98, a: 0.45),
                borderColor: .gray(1.0, 0.10),
                pressedBorderColor: .gray(1.0, 0.45),
                labelColor: KeyboardColorRGBA(r: 0.94, g: 0.94, b: 0.95, a: 1.0),
                secondaryLabelColor: KeyboardColorRGBA(r: 0.78, g: 0.79, b: 0.82, a: 0.82),
                activeLabelColor: .gray(1.0, 1.0)
            ),
            dark: KeyboardThemePalette(
                panelBackground: KeyboardColorRGBA(r: 0.10, g: 0.11, b: 0.13, a: 0.62),
                panelBorder: .gray(1.0, 0.10),
                keyFill: KeyboardColorRGBA(r: 0.22, g: 0.23, b: 0.26, a: 0.96),
                functionKeyFill: KeyboardColorRGBA(r: 0.15, g: 0.16, b: 0.18, a: 0.96),
                accentKeyFill: KeyboardColorRGBA(r: 0.30, g: 0.32, b: 0.37, a: 0.98),
                pressedFill: KeyboardColorRGBA(r: 0.22, g: 0.56, b: 0.98, a: 0.96),
                stickyLockedFill: KeyboardColorRGBA(r: 0.22, g: 0.56, b: 0.98, a: 0.86),
                stickyOneShotFill: KeyboardColorRGBA(r: 0.22, g: 0.56, b: 0.98, a: 0.45),
                borderColor: .gray(1.0, 0.08),
                pressedBorderColor: .gray(1.0, 0.45),
                labelColor: KeyboardColorRGBA(r: 0.95, g: 0.95, b: 0.96, a: 1.0),
                secondaryLabelColor: KeyboardColorRGBA(r: 0.76, g: 0.78, b: 0.81, a: 0.78),
                activeLabelColor: .gray(1.0, 1.0)
            )
        ),
        KeyboardThemeSpec(
            id: "org.elden.builtin.keyboard.theme.minimal_light",
            name: "浅色极简",
            description: "清爽素白实体底板与冷灰功能键，对比度高。",
            material: .solid,
            panelOpacity: 0.98,
            blurRadius: 0,
            panelCornerRadius: 16,
            keyCornerRadius: 8,
            keyBorderWidth: 0.6,
            fontWeight: "regular",
            keyGapX: 5,
            keyGapY: 5,
            clickSoundAsset: nil,
            light: KeyboardThemePalette(
                panelBackground: KeyboardColorRGBA(r: 0.93, g: 0.94, b: 0.96, a: 0.96),
                panelBorder: .gray(0.0, 0.10),
                keyFill: .gray(1.0, 0.98),
                functionKeyFill: KeyboardColorRGBA(r: 0.85, g: 0.87, b: 0.90, a: 0.96),
                accentKeyFill: KeyboardColorRGBA(r: 0.89, g: 0.91, b: 0.94, a: 0.98),
                pressedFill: .accentBlue,
                stickyLockedFill: .accentBlueLocked,
                stickyOneShotFill: .accentBlueOneShot,
                borderColor: .gray(0.0, 0.10),
                pressedBorderColor: .gray(1.0, 0.50),
                labelColor: .gray(0.10, 1.0),
                secondaryLabelColor: .gray(0.32, 0.80),
                activeLabelColor: .gray(1.0, 1.0)
            ),
            dark: KeyboardThemePalette(
                panelBackground: KeyboardColorRGBA(r: 0.88, g: 0.90, b: 0.92, a: 0.94),
                panelBorder: .gray(0.0, 0.12),
                keyFill: .gray(0.99, 0.96),
                functionKeyFill: KeyboardColorRGBA(r: 0.80, g: 0.82, b: 0.86, a: 0.95),
                accentKeyFill: KeyboardColorRGBA(r: 0.84, g: 0.86, b: 0.90, a: 0.96),
                pressedFill: .accentBlue,
                stickyLockedFill: .accentBlueLocked,
                stickyOneShotFill: .accentBlueOneShot,
                borderColor: .gray(0.0, 0.12),
                pressedBorderColor: .gray(1.0, 0.50),
                labelColor: .gray(0.10, 1.0),
                secondaryLabelColor: .gray(0.30, 0.80),
                activeLabelColor: .gray(1.0, 1.0)
            )
        ),
    ]
}

// MARK: - Declarative Keyboard Layout Spec (`keyboard.layout`)

struct KeyboardDeclarativeKey: Codable, Equatable, Sendable {
    let id: String
    let label: String
    let shiftLabel: String?
    let subLabel: String?
    let symbol: String?
    let weight: Double?
    let style: String?
    let actionType: String
    let keyCode: Int?
    let text: String?
    let modifier: String?
    let repeatable: Bool?
    var inheritBuiltin: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case id, label, symbol, weight, style, text, modifier, repeatable
        case shiftLabel = "shift_label"
        case subLabel = "sub_label"
        case actionType = "action_type"
        case inheritBuiltin = "inherit_builtin"
        case keyCode = "key_code"
    }

    var clampedWeight: CGFloat {
        let raw = weight ?? 1.0
        return CGFloat(min(6.0, max(0.4, raw.isFinite ? raw : 1.0)))
    }

    static let validActionTypes: Set<String> = ["vk", "text", "tool", "modifier", "globe", "caps"]
    static let validModifiers: Set<String> = ["shift", "ctrl", "opt", "cmd"]

    var isValid: Bool {
        guard !id.isEmpty, Self.validActionTypes.contains(actionType.lowercased()) else { return false }
        if actionType.lowercased() == "vk" {
            guard let code = keyCode, (0...127).contains(code) else { return false }
        }
        if actionType.lowercased() == "modifier" {
            guard let mod = modifier?.lowercased(), Self.validModifiers.contains(mod) else { return false }
        }
        return true
    }
}

struct KeyboardLayoutSpec: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String?
    let presentation: String
    let mappedBoards: [String]?
    let rows: [[KeyboardDeclarativeKey]]?
    let rowWeights: [Double]?

    enum CodingKeys: String, CodingKey {
        case id, name, description, presentation, rows
        case mappedBoards = "mapped_boards"
        case rowWeights = "row_weights"
    }

    var isCustomGrid: Bool {
        guard let rows else { return false }
        return !rows.isEmpty
    }

    var isValidCustomGrid: Bool {
        guard let rows else { return true }
        guard !rows.isEmpty, rows.count <= 8 else { return false }
        for row in rows {
            guard !row.isEmpty, row.count <= 20 else { return false }
            guard row.allSatisfy(\.isValid) else { return false }
        }
        if let rw = rowWeights, rw.count != rows.count { return false }
        return true
    }

    static let defaultFullId = "org.elden.builtin.keyboard.layout.full"

    static let builtinLayouts: [KeyboardLayoutSpec] = [
        KeyboardLayoutSpec(
            id: "org.elden.builtin.keyboard.layout.full",
            name: "全尺寸 6 行 Mac",
            description: "包含功能键、数字键、方向键与修饰键的完整 Mac 键盘。",
            presentation: "full",
            mappedBoards: [Board.full.rawValue],
            rows: nil,
            rowWeights: nil
        ),
        KeyboardLayoutSpec(
            id: "org.elden.builtin.keyboard.layout.split",
            name: "分体双手拇指",
            description: "左右独立分体键盘，适合双手握持平板拇指输入。",
            presentation: "split",
            mappedBoards: [Board.split.rawValue],
            rows: nil,
            rowWeights: nil
        ),
        KeyboardLayoutSpec(
            id: "org.elden.builtin.keyboard.layout.compact5",
            name: "精简 5 行",
            description: "触屏全拼与九宫格紧凑布局，占用更少纵向空间。",
            presentation: "compact",
            mappedBoards: [Board.touch.rawValue, Board.nine.rawValue],
            rows: nil,
            rowWeights: nil
        ),
        KeyboardLayoutSpec(
            id: "org.elden.builtin.keyboard.layout.numpad_macros",
            name: "数字与快捷键",
            description: "独立数字键盘与符号分页。",
            presentation: "numpad",
            mappedBoards: [Board.digits.rawValue, Board.symbols.rawValue],
            rows: nil,
            rowWeights: nil
        ),
    ]

    static let defaultEnabledLayoutIds: [String] = builtinLayouts.map(\.id)
}

// MARK: - Protocol v2.1 Content Packs (`keyboard.lexicon`, `keyboard.symbols`, `keyboard.shortcuts`)

struct KeyboardLexiconEntryDef: Codable, Equatable, Sendable {
    let code: String
    let word: String
    let freq: Int?
}

struct KeyboardLexiconPackSpec: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String?
    let tableFile: String?
    let entries: [KeyboardLexiconEntryDef]?

    enum CodingKeys: String, CodingKey {
        case id, name, description, entries
        case tableFile = "table_file"
    }

    static let defaultId = "org.elden.builtin.keyboard.lexicon.default"
    static let defaultSpec = KeyboardLexiconPackSpec(
        id: defaultId,
        name: "官方内置拼音词库",
        description: "内置 8.1 万条常用汉语拼音词条，用于九宫格与离线拼音模式。",
        tableFile: nil,
        entries: nil
    )
}

struct KeyboardEmojiGroupDef: Codable, Equatable, Sendable {
    let name: String
    let chars: String
}

struct KeyboardSymbolsPackSpec: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String?
    let marks: [String]?
    let emojiGroups: [KeyboardEmojiGroupDef]?

    enum CodingKeys: String, CodingKey {
        case id, name, description, marks
        case emojiGroups = "emoji_groups"
    }

    static let defaultId = "org.elden.builtin.keyboard.symbols.default"
    static let defaultSpec = KeyboardSymbolsPackSpec(
        id: defaultId,
        name: "官方标准符号与表情",
        description: "默认 180 个高频中英文标点与常用表情分组。",
        marks: nil,
        emojiGroups: nil
    )
}

struct KeyboardShortcutPackItem: Codable, Equatable, Sendable {
    let name: String
    let key: String
    let command: Bool?
    let shift: Bool?
    let option: Bool?
    let control: Bool?
    let hold: Bool?
}

struct KeyboardShortcutsPackSpec: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String?
    let shortcuts: [KeyboardShortcutPackItem]

    static let defaultId = "org.elden.builtin.keyboard.shortcuts.default"
    static let defaultSpec = KeyboardShortcutsPackSpec(
        id: defaultId,
        name: "官方默认快捷键",
        description: "使用键盘内置的基础编辑快捷键集合。",
        shortcuts: []
    )
}

struct LoadedLexiconPack: Identifiable, Equatable, Sendable {
    let spec: KeyboardLexiconPackSpec
    let source: EldenPluginSource
    let directoryURL: URL?
    let dataURL: URL?
    var id: String { spec.id }
}

struct LoadedSymbolsPack: Identifiable, Equatable, Sendable {
    let spec: KeyboardSymbolsPackSpec
    let source: EldenPluginSource
    var id: String { spec.id }
}

struct LoadedShortcutsPack: Identifiable, Equatable, Sendable {
    let spec: KeyboardShortcutsPackSpec
    let source: EldenPluginSource
    var id: String { spec.id }
}

// MARK: - Broker v2.1 IME Candidate Proxy Client (`slot.keyboard.ime`)

enum EldenIMEBrokerClient {
    static func compose(
        raw: String,
        nineKey: Bool,
        traditional: Bool,
        secure: Bool,
        socketURL: URL = EldenPluginPaths.brokerSocketFile
    ) -> [EldenPluginImeCandidate]? {
        guard !secure, EldenPluginImeGate.validateRequest(raw: raw, isSecureField: secure) else {
            return nil
        }
        let path = socketURL.path
        guard path.utf8.count < 104 else { return nil }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var rcv = timeval(tv_sec: 0, tv_usec: 120_000)
        var snd = timeval(tv_sec: 0, tv_usec: 80_000)
        Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcv, socklen_t(MemoryLayout<timeval>.size))
        Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &snd, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            let bytes = Array(path.utf8)
            for i in 0..<min(bytes.count, buf.count - 1) {
                buf[i] = bytes[i]
            }
        }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }

        let req: [String: Any] = [
            "id": "ime-1",
            "method": "ime.compose",
            "params": [
                "raw": raw,
                "nine_key": nineKey,
                "traditional": traditional,
                "secure": false,
            ],
        ]
        guard var payload = try? JSONSerialization.data(withJSONObject: req) else { return nil }
        payload.append(0x0A)
        let written = payload.withUnsafeBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return -1 }
            return Darwin.write(fd, base, payload.count)
        }
        guard written == payload.count else { return nil }

        var buf = [UInt8](repeating: 0, count: 16_384)
        var data = Data()
        while data.count < 65_536 {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
            if buf[0..<n].contains(0x0A) { break }
        }
        guard let newline = data.firstIndex(of: 0x0A) ?? (data.isEmpty ? nil : data.endIndex) else {
            return nil
        }
        let lineData = data[data.startIndex..<newline]
        guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              (obj["ok"] as? Bool) == true,
              let result = obj["result"] as? [String: Any],
              let listData = try? JSONSerialization.data(withJSONObject: result["candidates"] ?? []),
              let decoded = try? JSONDecoder().decode([EldenPluginImeCandidate].self, from: listData) else {
            return nil
        }
        let sanitized = EldenPluginImeGate.sanitizeCandidates(decoded, rawLength: raw.count)
        return sanitized.isEmpty ? nil : sanitized
    }
}

// MARK: - Pack Registry & Slot Store Sync

struct LoadedTheme: Identifiable, Equatable, Sendable {
    let spec: KeyboardThemeSpec
    let source: EldenPluginSource
    let directoryURL: URL?
    let soundURL: URL?

    var id: String { spec.id }
}

struct LoadedLayout: Identifiable, Equatable, Sendable {
    let spec: KeyboardLayoutSpec
    let source: EldenPluginSource
    let directoryURL: URL?

    var id: String { spec.id }
}

struct KeyboardPackSnapshot: Equatable, Sendable {
    let themes: [LoadedTheme]
    let layouts: [LoadedLayout]
    let activeThemeId: String
    let enabledLayoutIds: [String]
    let safeMode: Bool
    let activeLayoutId: String?
    let lexiconPacks: [LoadedLexiconPack]
    let symbolPacks: [LoadedSymbolsPack]
    let shortcutPacks: [LoadedShortcutsPack]
    let activeLexiconId: String
    let activeSymbolsId: String
    let activeShortcutsId: String
    let activeImeProviderId: String
    let activeVoiceProviderId: String

    init(
        themes: [LoadedTheme],
        layouts: [LoadedLayout],
        activeThemeId: String,
        enabledLayoutIds: [String],
        safeMode: Bool,
        activeLayoutId: String? = nil,
        lexiconPacks: [LoadedLexiconPack] = [LoadedLexiconPack(spec: .defaultSpec, source: .builtin, directoryURL: nil, dataURL: nil)],
        symbolPacks: [LoadedSymbolsPack] = [LoadedSymbolsPack(spec: .defaultSpec, source: .builtin)],
        shortcutPacks: [LoadedShortcutsPack] = [LoadedShortcutsPack(spec: .defaultSpec, source: .builtin)],
        activeLexiconId: String = KeyboardLexiconPackSpec.defaultId,
        activeSymbolsId: String = KeyboardSymbolsPackSpec.defaultId,
        activeShortcutsId: String = KeyboardShortcutsPackSpec.defaultId,
        activeImeProviderId: String = EldenPluginSlot.slotKeyboardIme.defaultBuiltinId,
        activeVoiceProviderId: String = EldenPluginSlot.slotVoice.defaultBuiltinId
    ) {
        self.themes = themes
        self.layouts = layouts
        self.activeThemeId = activeThemeId
        self.enabledLayoutIds = enabledLayoutIds
        self.safeMode = safeMode
        self.activeLayoutId = activeLayoutId
        self.lexiconPacks = lexiconPacks
        self.symbolPacks = symbolPacks
        self.shortcutPacks = shortcutPacks
        self.activeLexiconId = activeLexiconId
        self.activeSymbolsId = activeSymbolsId
        self.activeShortcutsId = activeShortcutsId
        self.activeImeProviderId = activeImeProviderId
        self.activeVoiceProviderId = activeVoiceProviderId
    }

    var activeLexiconPack: LoadedLexiconPack? {
        lexiconPacks.first(where: { $0.id == activeLexiconId })
    }

    var activeSymbolsPack: LoadedSymbolsPack? {
        symbolPacks.first(where: { $0.id == activeSymbolsId })
    }

    var activeShortcutsPack: LoadedShortcutsPack? {
        shortcutPacks.first(where: { $0.id == activeShortcutsId })
    }

    var hasCustomImeProvider: Bool {
        !safeMode && activeImeProviderId != EldenPluginSlot.slotKeyboardIme.defaultBuiltinId
    }

    var activeTheme: LoadedTheme {
        if let found = themes.first(where: { $0.id == activeThemeId }) {
            return found
        }
        if let fallback = themes.first(where: { $0.id == KeyboardThemeSpec.defaultGlassId }) {
            return fallback
        }
        return LoadedTheme(spec: KeyboardThemeSpec.builtinThemes[0], source: .builtin, directoryURL: nil, soundURL: nil)
    }

    var enabledLayouts: [LoadedLayout] {
        let enabledSet = Set(enabledLayoutIds)
        let list = layouts.filter { enabledSet.contains($0.id) }
        if !list.isEmpty { return list }
        let fullFallback = layouts.first(where: { $0.id == KeyboardLayoutSpec.defaultFullId })
            ?? LoadedLayout(spec: KeyboardLayoutSpec.builtinLayouts[0], source: .builtin, directoryURL: nil)
        return [fullFallback]
    }

    func enabledBoards(includeSplit: Bool) -> [Board] {
        var allowed = Set<Board>()
        for layout in enabledLayouts {
            for raw in layout.spec.mappedBoards ?? [] {
                if let b = Board(rawValue: raw) {
                    allowed.insert(b)
                }
            }
        }
        var result = Board.allCases.filter { allowed.contains($0) && (includeSplit || $0 != .split) }
        if result.isEmpty {
            result = [.full]
        }
        return result
    }

    func customGridLayouts() -> [LoadedLayout] {
        enabledLayouts.filter { $0.spec.isCustomGrid }
    }
}

enum KeyboardPackRegistry {
    static func loadSnapshot(
        builtinDir: URL = EldenPluginPaths.builtinPluginsDir,
        adminDir: URL = EldenPluginPaths.adminPluginsDir,
        userDir: URL = EldenPluginPaths.userPluginsDir,
        slotStateURL: URL = EldenPluginPaths.slotStateFile,
        safeModeFlagURL: URL = EldenPluginPaths.safeModeFlagFile
    ) -> KeyboardPackSnapshot {
        let slotStore = EldenSlotSelectionStore.load(from: slotStateURL)
        let safeMode = slotStore.safeMode || EldenSlotSelectionStore.isSafeModeFlagPresent(at: safeModeFlagURL)

        var themesById: [String: LoadedTheme] = [:]
        var themeOrder: [String] = []
        for spec in KeyboardThemeSpec.builtinThemes {
            themesById[spec.id] = LoadedTheme(spec: spec, source: .builtin, directoryURL: nil, soundURL: nil)
            themeOrder.append(spec.id)
        }

        var layoutsById: [String: LoadedLayout] = [:]
        var layoutOrder: [String] = []
        for spec in KeyboardLayoutSpec.builtinLayouts {
            layoutsById[spec.id] = LoadedLayout(spec: spec, source: .builtin, directoryURL: nil)
            layoutOrder.append(spec.id)
        }

        var lexiconsById: [String: LoadedLexiconPack] = [KeyboardLexiconPackSpec.defaultId: LoadedLexiconPack(spec: .defaultSpec, source: .builtin, directoryURL: nil, dataURL: nil)]
        var lexiconOrder: [String] = [KeyboardLexiconPackSpec.defaultId]

        var symbolsById: [String: LoadedSymbolsPack] = [KeyboardSymbolsPackSpec.defaultId: LoadedSymbolsPack(spec: .defaultSpec, source: .builtin)]
        var symbolOrder: [String] = [KeyboardSymbolsPackSpec.defaultId]

        var shortcutsById: [String: LoadedShortcutsPack] = [KeyboardShortcutsPackSpec.defaultId: LoadedShortcutsPack(spec: .defaultSpec, source: .builtin)]
        var shortcutOrder: [String] = [KeyboardShortcutsPackSpec.defaultId]

        let discovered = EldenPluginDiscovery.enabledPacks(
            builtinDir: builtinDir,
            adminDir: adminDir,
            userDir: userDir
        )
        let decoder = JSONDecoder()
        for plugin in discovered {
            guard !plugin.manifest.parsedKind.executesCode else { continue }
            if safeMode && plugin.source != .builtin { continue }
            guard let payloadURL = plugin.payloadURL,
                  let data = try? Data(contentsOf: payloadURL) else {
                continue
            }
            if plugin.manifest.parsedSlot == .keyboardTheme,
               let spec = try? decoder.decode(KeyboardThemeSpec.self, from: data),
               !spec.id.isEmpty {
                var soundURL: URL? = nil
                if let asset = spec.clickSoundAsset, !asset.isEmpty,
                   let resolved = EldenPluginDiscovery.resolveSafeRelativePath(in: plugin.directoryURL, relativePath: asset),
                   EldenPluginDiscovery.isRegularFile(resolved) {
                    soundURL = resolved
                }
                let loaded = LoadedTheme(spec: spec, source: plugin.source, directoryURL: plugin.directoryURL, soundURL: soundURL)
                if themesById[spec.id] == nil {
                    themeOrder.append(spec.id)
                }
                themesById[spec.id] = loaded
            } else if plugin.manifest.parsedSlot == .keyboardLayout,
                      let spec = try? decoder.decode(KeyboardLayoutSpec.self, from: data),
                      !spec.id.isEmpty,
                      spec.isValidCustomGrid {
                let loaded = LoadedLayout(spec: spec, source: plugin.source, directoryURL: plugin.directoryURL)
                if layoutsById[spec.id] == nil {
                    layoutOrder.append(spec.id)
                }
                layoutsById[spec.id] = loaded
            } else if plugin.manifest.parsedSlot == .keyboardLexicon,
                      let spec = try? decoder.decode(KeyboardLexiconPackSpec.self, from: data),
                      !spec.id.isEmpty {
                var resolvedTable: URL? = payloadURL
                if let tf = spec.tableFile, !tf.isEmpty,
                   let safeURL = EldenPluginDiscovery.resolveSafeRelativePath(in: plugin.directoryURL, relativePath: tf),
                   EldenPluginDiscovery.isRegularFile(safeURL) {
                    resolvedTable = safeURL
                } else if (spec.entries ?? []).isEmpty {
                    resolvedTable = nil
                }
                let loaded = LoadedLexiconPack(spec: spec, source: plugin.source, directoryURL: plugin.directoryURL, dataURL: resolvedTable)
                if lexiconsById[spec.id] == nil { lexiconOrder.append(spec.id) }
                lexiconsById[spec.id] = loaded
            } else if plugin.manifest.parsedSlot == .keyboardSymbols,
                      let spec = try? decoder.decode(KeyboardSymbolsPackSpec.self, from: data),
                      !spec.id.isEmpty {
                let loaded = LoadedSymbolsPack(spec: spec, source: plugin.source)
                if symbolsById[spec.id] == nil { symbolOrder.append(spec.id) }
                symbolsById[spec.id] = loaded
            } else if plugin.manifest.parsedSlot == .keyboardShortcuts,
                      let spec = try? decoder.decode(KeyboardShortcutsPackSpec.self, from: data),
                      !spec.id.isEmpty {
                let loaded = LoadedShortcutsPack(spec: spec, source: plugin.source)
                if shortcutsById[spec.id] == nil { shortcutOrder.append(spec.id) }
                shortcutsById[spec.id] = loaded
            }
        }

        let themes = themeOrder.compactMap { themesById[$0] }
        let layouts = layoutOrder.compactMap { layoutsById[$0] }
        let lexicons = lexiconOrder.compactMap { lexiconsById[$0] }
        let symbols = symbolOrder.compactMap { symbolsById[$0] }
        let shortcuts = shortcutOrder.compactMap { shortcutsById[$0] }

        let activeThemeId: String
        if safeMode {
            activeThemeId = KeyboardThemeSpec.defaultGlassId
        } else if let selected = slotStore.activeSlots[EldenPluginSlot.keyboardTheme.rawValue],
                  themesById[selected] != nil {
            activeThemeId = selected
        } else {
            activeThemeId = KeyboardThemeSpec.defaultGlassId
        }

        let activeLayoutId: String?
        if safeMode {
            activeLayoutId = nil
        } else if let selected = slotStore.activeSlots[EldenPluginSlot.keyboardLayout.rawValue],
                  layoutsById[selected] != nil {
            activeLayoutId = selected
        } else {
            activeLayoutId = nil
        }

        let enabledLayoutIds: [String]
        if safeMode {
            enabledLayoutIds = KeyboardLayoutSpec.defaultEnabledLayoutIds
        } else {
            var validSaved = slotStore.enabledLayouts.filter { layoutsById[$0] != nil }
            if validSaved.isEmpty { validSaved = KeyboardLayoutSpec.defaultEnabledLayoutIds }
            if let activeLayoutId, !validSaved.contains(activeLayoutId) {
                validSaved.append(activeLayoutId)
            }
            enabledLayoutIds = validSaved
        }

        let activeLexiconId = (!safeMode ? slotStore.activeSlots[EldenPluginSlot.keyboardLexicon.rawValue] : nil)
            .flatMap { lexiconsById[$0] != nil ? $0 : nil } ?? KeyboardLexiconPackSpec.defaultId
        let activeSymbolsId = (!safeMode ? slotStore.activeSlots[EldenPluginSlot.keyboardSymbols.rawValue] : nil)
            .flatMap { symbolsById[$0] != nil ? $0 : nil } ?? KeyboardSymbolsPackSpec.defaultId
        let activeShortcutsId = (!safeMode ? slotStore.activeSlots[EldenPluginSlot.keyboardShortcuts.rawValue] : nil)
            .flatMap { shortcutsById[$0] != nil ? $0 : nil } ?? KeyboardShortcutsPackSpec.defaultId
        let activeImeProviderId = (!safeMode ? slotStore.activeSlots[EldenPluginSlot.slotKeyboardIme.rawValue] : nil)
            ?? EldenPluginSlot.slotKeyboardIme.defaultBuiltinId
        let activeVoiceProviderId = (!safeMode ? slotStore.activeSlots[EldenPluginSlot.slotVoice.rawValue] : nil)
            ?? EldenPluginSlot.slotVoice.defaultBuiltinId

        return KeyboardPackSnapshot(
            themes: themes,
            layouts: layouts,
            activeThemeId: activeThemeId,
            enabledLayoutIds: enabledLayoutIds,
            safeMode: safeMode,
            activeLayoutId: activeLayoutId,
            lexiconPacks: lexicons,
            symbolPacks: symbols,
            shortcutPacks: shortcuts,
            activeLexiconId: activeLexiconId,
            activeSymbolsId: activeSymbolsId,
            activeShortcutsId: activeShortcutsId,
            activeImeProviderId: activeImeProviderId,
            activeVoiceProviderId: activeVoiceProviderId
        )
    }

    static func saveActiveTheme(
        _ themeId: String,
        slotStateURL: URL = EldenPluginPaths.slotStateFile,
        postNotification: Bool = true
    ) {
        var store = EldenSlotSelectionStore.load(from: slotStateURL)
        store.activeSlots[EldenPluginSlot.keyboardTheme.rawValue] = themeId
        try? store.save(to: slotStateURL)
        if postNotification {
            DistributedNotificationCenter.default().postNotificationName(
                EldenPluginPaths.reloadSlotsNotificationName,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        }
    }

    @discardableResult
    static func saveEnabledLayouts(
        _ layoutIds: [String],
        slotStateURL: URL = EldenPluginPaths.slotStateFile,
        postNotification: Bool = true
    ) -> [String] {
        var seen = Set<String>()
        let unique = layoutIds.filter { !$0.isEmpty && seen.insert($0).inserted }
        let finalIds = unique.isEmpty ? [KeyboardLayoutSpec.defaultFullId] : unique
        var store = EldenSlotSelectionStore.load(from: slotStateURL)
        store.enabledLayouts = finalIds
        try? store.save(to: slotStateURL)
        if postNotification {
            DistributedNotificationCenter.default().postNotificationName(
                EldenPluginPaths.reloadSlotsNotificationName,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        }
        return finalIds
    }

    static func resetKeyboardPacksToDefault(
        slotStateURL: URL = EldenPluginPaths.slotStateFile,
        postNotification: Bool = true
    ) {
        var store = EldenSlotSelectionStore.load(from: slotStateURL)
        store.activeSlots.removeValue(forKey: EldenPluginSlot.keyboardTheme.rawValue)
        store.enabledLayouts.removeAll()
        try? store.save(to: slotStateURL)
        if postNotification {
            DistributedNotificationCenter.default().postNotificationName(
                EldenPluginPaths.reloadSlotsNotificationName,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        }
    }
}
