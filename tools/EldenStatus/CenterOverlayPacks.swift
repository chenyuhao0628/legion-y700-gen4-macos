// SPDX-License-Identifier: BSD-2-Clause-Patent
// Protocol v2 Control Center (`center.theme`), Overlay HUD (`overlay.theme`),
// and built-in Widget Catalog (`center.widget`) registry with safe-mode fallback.
import AppKit
import Foundation

struct CenterColorRGBA: Codable, Equatable, Sendable {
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

    static func gray(_ w: Double, _ a: Double) -> CenterColorRGBA {
        CenterColorRGBA(r: w, g: w, b: w, a: a)
    }
}

struct CenterThemePalette: Codable, Equatable, Sendable {
    let panelTint: CenterColorRGBA?
    let cardFill: CenterColorRGBA
    let cardBorder: CenterColorRGBA
    let accentColor: CenterColorRGBA
    let primaryText: CenterColorRGBA
    let secondaryText: CenterColorRGBA

    enum CodingKeys: String, CodingKey {
        case panelTint = "panel_tint"
        case cardFill = "card_fill"
        case cardBorder = "card_border"
        case accentColor = "accent_color"
        case primaryText = "primary_text"
        case secondaryText = "secondary_text"
    }
}

struct CenterThemeSpec: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String?
    let material: String // "glass" | "frosted" | "solid"
    let cardCornerRadius: Double
    let cardOpacity: Double
    let cardBorderWidth: Double
    let defaultDensity: String // "auto" | "compact" | "comfortable"
    let light: CenterThemePalette
    let dark: CenterThemePalette

    enum CodingKeys: String, CodingKey {
        case id, name, description, material, light, dark
        case cardCornerRadius = "card_corner_radius"
        case cardOpacity = "card_opacity"
        case cardBorderWidth = "card_border_width"
        case defaultDensity = "default_density"
    }

    var clampedCornerRadius: CGFloat {
        CGFloat(min(22.0, max(6.0, cardCornerRadius.isFinite ? cardCornerRadius : 13.0)))
    }

    var clampedOpacity: CGFloat {
        CGFloat(min(0.96, max(0.25, cardOpacity.isFinite ? cardOpacity : 0.62)))
    }

    var clampedBorderWidth: CGFloat {
        CGFloat(min(2.0, max(0.0, cardBorderWidth.isFinite ? cardBorderWidth : 0.5)))
    }

    func palette(isDark: Bool) -> CenterThemePalette {
        isDark ? dark : light
    }

    var wantsDarkAppearance: Bool {
        let lum = 0.2126 * light.cardFill.r + 0.7152 * light.cardFill.g + 0.0722 * light.cardFill.b
        return (material == "frosted" || id.contains("dark")) && lum < 0.35
    }

    static let defaultGlassId = "org.elden.builtin.center.theme.glass"

    static let builtinThemes: [CenterThemeSpec] = [
        CenterThemeSpec(
            id: "org.elden.builtin.center.theme.glass",
            name: "液态玻璃",
            description: "默认原生毛玻璃控制中心，自然融入系统桌面。",
            material: "glass",
            cardCornerRadius: 13,
            cardOpacity: 0.62,
            cardBorderWidth: 0.5,
            defaultDensity: "auto",
            light: CenterThemePalette(
                panelTint: nil,
                cardFill: .gray(1.0, 0.62),
                cardBorder: .gray(0.0, 0.16),
                accentColor: CenterColorRGBA(r: 0.04, g: 0.48, b: 1.0, a: 1.0),
                primaryText: .gray(0.08, 1.0),
                secondaryText: .gray(0.32, 0.90)
            ),
            dark: CenterThemePalette(
                panelTint: nil,
                cardFill: .gray(0.16, 0.42),
                cardBorder: .gray(1.0, 0.16),
                accentColor: CenterColorRGBA(r: 0.18, g: 0.60, b: 1.0, a: 1.0),
                primaryText: .gray(0.96, 1.0),
                secondaryText: .gray(0.75, 0.85)
            )
        ),
        CenterThemeSpec(
            id: "org.elden.builtin.center.theme.minimal_mono",
            name: "极简黑白",
            description: "高对比度纯色黑白卡片与利落细边框，信息一目了然。",
            material: "solid",
            cardCornerRadius: 10,
            cardOpacity: 0.94,
            cardBorderWidth: 0.8,
            defaultDensity: "compact",
            light: CenterThemePalette(
                panelTint: .gray(0.95, 0.96),
                cardFill: .gray(1.0, 0.96),
                cardBorder: .gray(0.0, 0.18),
                accentColor: .gray(0.10, 1.0),
                primaryText: .gray(0.05, 1.0),
                secondaryText: .gray(0.35, 1.0)
            ),
            dark: CenterThemePalette(
                panelTint: .gray(0.06, 0.96),
                cardFill: .gray(0.12, 0.96),
                cardBorder: .gray(1.0, 0.22),
                accentColor: .gray(0.95, 1.0),
                primaryText: .gray(0.98, 1.0),
                secondaryText: .gray(0.68, 1.0)
            )
        ),
        CenterThemeSpec(
            id: "org.elden.builtin.center.theme.frosted_dark",
            name: "深色磨砂",
            description: "深石墨灰磨砂质感与柔和轮廓，夜间查看不刺眼。",
            material: "frosted",
            cardCornerRadius: 14,
            cardOpacity: 0.82,
            cardBorderWidth: 0.65,
            defaultDensity: "comfortable",
            light: CenterThemePalette(
                panelTint: CenterColorRGBA(r: 0.09, g: 0.10, b: 0.12, a: 0.42),
                cardFill: CenterColorRGBA(r: 0.18, g: 0.19, b: 0.22, a: 0.62),
                cardBorder: .gray(1.0, 0.14),
                accentColor: CenterColorRGBA(r: 0.26, g: 0.62, b: 1.0, a: 1.0),
                primaryText: .gray(0.95, 1.0),
                secondaryText: .gray(0.75, 0.88)
            ),
            dark: CenterThemePalette(
                panelTint: CenterColorRGBA(r: 0.06, g: 0.07, b: 0.09, a: 0.46),
                cardFill: CenterColorRGBA(r: 0.15, g: 0.16, b: 0.19, a: 0.66),
                cardBorder: .gray(1.0, 0.12),
                accentColor: CenterColorRGBA(r: 0.26, g: 0.62, b: 1.0, a: 1.0),
                primaryText: .gray(0.96, 1.0),
                secondaryText: .gray(0.74, 0.86)
            )
        ),
    ]
}

// MARK: - Overlay HUD Theme Spec (`overlay.theme`)

struct OverlayThemeSpec: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String?
    let style: String // "capsule" | "card" | "bottom_bar"
    let material: String // "glass" | "frosted" | "solid"
    let cornerRadius: Double
    let defaultDurationMs: Int
    let background: CenterColorRGBA?
    let borderColor: CenterColorRGBA?
    let accentColor: CenterColorRGBA
    let titleColor: CenterColorRGBA
    let subtitleColor: CenterColorRGBA

    enum CodingKeys: String, CodingKey {
        case id, name, description, style, material, background
        case cornerRadius = "corner_radius"
        case defaultDurationMs = "default_duration_ms"
        case borderColor = "border_color"
        case accentColor = "accent_color"
        case titleColor = "title_color"
        case subtitleColor = "subtitle_color"
    }

    var clampedCornerRadius: CGFloat {
        CGFloat(min(28.0, max(6.0, cornerRadius.isFinite ? cornerRadius : 18.0)))
    }

    var clampedDurationMs: Int {
        min(5000, max(500, defaultDurationMs))
    }

    static let defaultCapsuleId = "org.elden.builtin.overlay.theme.capsule"

    static let builtinThemes: [OverlayThemeSpec] = [
        OverlayThemeSpec(
            id: "org.elden.builtin.overlay.theme.capsule",
            name: "灵动胶囊",
            description: "屏幕顶部居中轻盈胶囊提示，默认不遮挡内容。",
            style: "capsule",
            material: "glass",
            cornerRadius: 18,
            defaultDurationMs: 1800,
            background: nil,
            borderColor: .gray(1.0, 0.14),
            accentColor: CenterColorRGBA(r: 0.18, g: 0.60, b: 1.0, a: 1.0),
            titleColor: .gray(0.96, 1.0),
            subtitleColor: .gray(0.80, 0.85)
        ),
        OverlayThemeSpec(
            id: "org.elden.builtin.overlay.theme.card",
            name: "居中卡片",
            description: "屏幕中央醒目磨砂卡片，适合旋转与模式切换提示。",
            style: "card",
            material: "frosted",
            cornerRadius: 20,
            defaultDurationMs: 2000,
            background: CenterColorRGBA(r: 0.12, g: 0.13, b: 0.16, a: 0.82),
            borderColor: .gray(1.0, 0.16),
            accentColor: CenterColorRGBA(r: 0.25, g: 0.72, b: 1.0, a: 1.0),
            titleColor: .gray(0.98, 1.0),
            subtitleColor: .gray(0.82, 0.90)
        ),
        OverlayThemeSpec(
            id: "org.elden.builtin.overlay.theme.bottom_bar",
            name: "极简底条",
            description: "停靠在屏幕底部的紧凑提示条，观影和游戏零干扰。",
            style: "bottom_bar",
            material: "solid",
            cornerRadius: 12,
            defaultDurationMs: 1600,
            background: CenterColorRGBA(r: 0.08, g: 0.09, b: 0.10, a: 0.92),
            borderColor: .gray(1.0, 0.14),
            accentColor: CenterColorRGBA(r: 0.30, g: 0.85, b: 0.55, a: 1.0),
            titleColor: .gray(0.98, 1.0),
            subtitleColor: .gray(0.75, 0.90)
        ),
    ]
}

// MARK: - Built-in Control Center Widget Catalog

enum CenterWidgetCatalog {
    struct Descriptor: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let symbol: String
        let defaultSize: EldenWidgetTileSize
    }

    static let all: [Descriptor] = [
        Descriptor(id: "org.elden.builtin.widget.overview", title: "硬件与电池总览", symbol: "battery.100", defaultSize: .full),
        Descriptor(id: "org.elden.builtin.widget.refresh", title: "刷新率控制", symbol: "display", defaultSize: .full),
        Descriptor(id: "org.elden.builtin.widget.brightness_torch", title: "亮度与手电筒", symbol: "flashlight.on.fill", defaultSize: .wide),
        Descriptor(id: "org.elden.builtin.widget.performance", title: "性能与充电模式", symbol: "bolt.fill", defaultSize: .wide),
        Descriptor(id: "org.elden.builtin.widget.wifi_low_latency", title: "Wi-Fi 低延迟", symbol: "wifi", defaultSize: .small),
        Descriptor(id: "org.elden.builtin.widget.sleep_save", title: "息屏省电", symbol: "moon.zzz", defaultSize: .small),
        Descriptor(id: "org.elden.builtin.widget.input_launchers", title: "键盘与触控板入口", symbol: "keyboard", defaultSize: .wide),
        Descriptor(id: "org.elden.builtin.widget.power_boot", title: "电源与切系统", symbol: "power", defaultSize: .wide),
    ]
}

// MARK: - Registry & Slot Persistence

enum CenterOverlayPackRegistry {
    struct LoadedCenterTheme: Identifiable, Equatable, Sendable {
        let spec: CenterThemeSpec
        let source: EldenPluginSource
        var id: String { spec.id }
    }

    struct LoadedOverlayTheme: Identifiable, Equatable, Sendable {
        let spec: OverlayThemeSpec
        let source: EldenPluginSource
        var id: String { spec.id }
    }

    static func loadCenterThemes(
        builtinDir: URL = EldenPluginPaths.builtinPluginsDir,
        adminDir: URL = EldenPluginPaths.adminPluginsDir,
        userDir: URL = EldenPluginPaths.userPluginsDir,
        safeMode: Bool = false
    ) -> [LoadedCenterTheme] {
        var byId: [String: LoadedCenterTheme] = [:]
        var order: [String] = []
        for spec in CenterThemeSpec.builtinThemes {
            byId[spec.id] = LoadedCenterTheme(spec: spec, source: .builtin)
            order.append(spec.id)
        }
        let discovered = EldenPluginDiscovery.enabledPacks(
            builtinDir: builtinDir, adminDir: adminDir, userDir: userDir
        )
        let decoder = JSONDecoder()
        for plugin in discovered where !plugin.manifest.parsedKind.executesCode && plugin.manifest.parsedSlot == .centerTheme {
            if safeMode && plugin.source != .builtin { continue }
            guard let url = plugin.payloadURL,
                  let data = try? Data(contentsOf: url),
                  let spec = try? decoder.decode(CenterThemeSpec.self, from: data),
                  !spec.id.isEmpty else { continue }
            if byId[spec.id] == nil { order.append(spec.id) }
            byId[spec.id] = LoadedCenterTheme(spec: spec, source: plugin.source)
        }
        return order.compactMap { byId[$0] }
    }

    static func activeCenterTheme(
        builtinDir: URL = EldenPluginPaths.builtinPluginsDir,
        adminDir: URL = EldenPluginPaths.adminPluginsDir,
        userDir: URL = EldenPluginPaths.userPluginsDir,
        slotStateURL: URL = EldenPluginPaths.slotStateFile,
        safeModeFlagURL: URL = EldenPluginPaths.safeModeFlagFile
    ) -> LoadedCenterTheme {
        let store = EldenSlotSelectionStore.load(from: slotStateURL)
        let safeMode = store.safeMode || EldenSlotSelectionStore.isSafeModeFlagPresent(at: safeModeFlagURL)
        let themes = loadCenterThemes(builtinDir: builtinDir, adminDir: adminDir, userDir: userDir, safeMode: safeMode)
        if !safeMode, let selected = store.activeSlots[EldenPluginSlot.centerTheme.rawValue],
           let found = themes.first(where: { $0.id == selected }) {
            return found
        }
        return themes.first(where: { $0.id == CenterThemeSpec.defaultGlassId })
            ?? LoadedCenterTheme(spec: CenterThemeSpec.builtinThemes[0], source: .builtin)
    }

    static func loadOverlayThemes(
        builtinDir: URL = EldenPluginPaths.builtinPluginsDir,
        adminDir: URL = EldenPluginPaths.adminPluginsDir,
        userDir: URL = EldenPluginPaths.userPluginsDir,
        safeMode: Bool = false
    ) -> [LoadedOverlayTheme] {
        var byId: [String: LoadedOverlayTheme] = [:]
        var order: [String] = []
        for spec in OverlayThemeSpec.builtinThemes {
            byId[spec.id] = LoadedOverlayTheme(spec: spec, source: .builtin)
            order.append(spec.id)
        }
        let discovered = EldenPluginDiscovery.enabledPacks(
            builtinDir: builtinDir, adminDir: adminDir, userDir: userDir
        )
        let decoder = JSONDecoder()
        for plugin in discovered where !plugin.manifest.parsedKind.executesCode && plugin.manifest.parsedSlot == .overlayTheme {
            if safeMode && plugin.source != .builtin { continue }
            guard let url = plugin.payloadURL,
                  let data = try? Data(contentsOf: url),
                  let spec = try? decoder.decode(OverlayThemeSpec.self, from: data),
                  !spec.id.isEmpty else { continue }
            if byId[spec.id] == nil { order.append(spec.id) }
            byId[spec.id] = LoadedOverlayTheme(spec: spec, source: plugin.source)
        }
        return order.compactMap { byId[$0] }
    }

    static func activeOverlayTheme(
        builtinDir: URL = EldenPluginPaths.builtinPluginsDir,
        adminDir: URL = EldenPluginPaths.adminPluginsDir,
        userDir: URL = EldenPluginPaths.userPluginsDir,
        slotStateURL: URL = EldenPluginPaths.slotStateFile,
        safeModeFlagURL: URL = EldenPluginPaths.safeModeFlagFile
    ) -> LoadedOverlayTheme {
        let store = EldenSlotSelectionStore.load(from: slotStateURL)
        let safeMode = store.safeMode || EldenSlotSelectionStore.isSafeModeFlagPresent(at: safeModeFlagURL)
        let themes = loadOverlayThemes(builtinDir: builtinDir, adminDir: adminDir, userDir: userDir, safeMode: safeMode)
        if !safeMode, let selected = store.activeSlots[EldenPluginSlot.overlayTheme.rawValue],
           let found = themes.first(where: { $0.id == selected }) {
            return found
        }
        return themes.first(where: { $0.id == OverlayThemeSpec.defaultCapsuleId })
            ?? LoadedOverlayTheme(spec: OverlayThemeSpec.builtinThemes[0], source: .builtin)
    }

    static func resolvedEnabledWidgets(
        slotStateURL: URL = EldenPluginPaths.slotStateFile,
        safeModeFlagURL: URL = EldenPluginPaths.safeModeFlagFile
    ) -> [String] {
        let store = EldenSlotSelectionStore.load(from: slotStateURL)
        let safeMode = store.safeMode || EldenSlotSelectionStore.isSafeModeFlagPresent(at: safeModeFlagURL)
        if safeMode {
            return EldenSlotSelectionStore.defaultWidgets
        }
        let validSet = Set(CenterWidgetCatalog.all.map(\.id))
        var seen = Set<String>()
        let filtered = store.enabledWidgets.filter { validSet.contains($0) && seen.insert($0).inserted }
        return filtered.isEmpty ? EldenSlotSelectionStore.defaultWidgets : filtered
    }

    static func saveActiveCenterTheme(
        _ themeId: String,
        slotStateURL: URL = EldenPluginPaths.slotStateFile,
        postNotification: Bool = true
    ) {
        var store = EldenSlotSelectionStore.load(from: slotStateURL)
        store.activeSlots[EldenPluginSlot.centerTheme.rawValue] = themeId
        try? store.save(to: slotStateURL)
        if postNotification {
            DistributedNotificationCenter.default().postNotificationName(
                EldenPluginPaths.reloadSlotsNotificationName, object: nil, userInfo: nil, deliverImmediately: true
            )
        }
    }

    static func saveActiveOverlayTheme(
        _ themeId: String,
        slotStateURL: URL = EldenPluginPaths.slotStateFile,
        postNotification: Bool = true
    ) {
        var store = EldenSlotSelectionStore.load(from: slotStateURL)
        store.activeSlots[EldenPluginSlot.overlayTheme.rawValue] = themeId
        try? store.save(to: slotStateURL)
        if postNotification {
            DistributedNotificationCenter.default().postNotificationName(
                EldenPluginPaths.reloadSlotsNotificationName, object: nil, userInfo: nil, deliverImmediately: true
            )
        }
    }

    @discardableResult
    static func saveEnabledWidgets(
        _ widgetIds: [String],
        slotStateURL: URL = EldenPluginPaths.slotStateFile,
        postNotification: Bool = true
    ) -> [String] {
        let validSet = Set(CenterWidgetCatalog.all.map(\.id))
        var seen = Set<String>()
        let filtered = widgetIds.filter { validSet.contains($0) && seen.insert($0).inserted }
        let finalIds = filtered.isEmpty ? [EldenSlotSelectionStore.defaultWidgets[0]] : filtered
        var store = EldenSlotSelectionStore.load(from: slotStateURL)
        store.enabledWidgets = finalIds
        try? store.save(to: slotStateURL)
        if postNotification {
            DistributedNotificationCenter.default().postNotificationName(
                EldenPluginPaths.reloadSlotsNotificationName, object: nil, userInfo: nil, deliverImmediately: true
            )
        }
        return finalIds
    }
}
