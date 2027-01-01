// SPDX-License-Identifier: BSD-2-Clause-Patent
// Shared manifest, capability, trust-state, and declarative UI protocol for Elden out-of-process plugins.
// Compiled into both EldenStatus.app (PluginSupervisor / Host Broker) and EldenToolbox.app (Plugin Manager UI).
import CryptoKit
import Darwin
import Foundation

enum EldenPluginPaths {
    static var userAppSupportDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Elden", isDirectory: true)
    }

    static var userPluginsDir: URL {
        userAppSupportDir.appendingPathComponent("Plugins", isDirectory: true)
    }

    static let adminPluginsDir = URL(fileURLWithPath: "/Library/Application Support/Elden/Plugins", isDirectory: true)

    static var builtinPluginsDir: URL {
        // Prefer unified EldenCenter.app, then current bundle, then legacy EldenStatus.app.
        let centerBuiltin = URL(fileURLWithPath: "/Applications/EldenCenter.app/Contents/Resources/BuiltinPlugins", isDirectory: true)
        if FileManager.default.fileExists(atPath: centerBuiltin.path) {
            return centerBuiltin
        }
        let bundleBuiltin = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/BuiltinPlugins", isDirectory: true)
        if FileManager.default.fileExists(atPath: bundleBuiltin.path) {
            return bundleBuiltin
        }
        let statusBuiltin = URL(fileURLWithPath: "/Applications/EldenStatus.app/Contents/Resources/BuiltinPlugins", isDirectory: true)
        if FileManager.default.fileExists(atPath: statusBuiltin.path) {
            return statusBuiltin
        }
        return centerBuiltin
    }

    static var trustStateFile: URL {
        userAppSupportDir.appendingPathComponent("plugin_state.json")
    }

    static var runtimeSnapshotFile: URL {
        userAppSupportDir.appendingPathComponent("plugin_runtime.json")
    }

    static var slotStateFile: URL {
        userAppSupportDir.appendingPathComponent("slot_state.json")
    }

    static var safeModeFlagFile: URL {
        userAppSupportDir.appendingPathComponent("safe_mode.flag")
    }

    static var packsStagingDir: URL {
        userAppSupportDir.appendingPathComponent("PacksStaging", isDirectory: true)
    }

    static var pluginFeedsFile: URL {
        userAppSupportDir.appendingPathComponent("plugin_feeds.json")
    }

    static let sharedLockscreenThemeFile = URL(fileURLWithPath: "/Users/Shared/elden-lockscreen-theme.json")
    static let sharedLockscreenSafeModeFile = URL(fileURLWithPath: "/Users/Shared/elden-lockscreen-safe-mode")

    static var brokerSocketFile: URL {
        let preferred = userAppSupportDir.appendingPathComponent("broker.sock")
        if preferred.path.utf8.count <= 96 {
            return preferred
        }
        return URL(fileURLWithPath: "/tmp/elden-broker-\(getuid()).sock")
    }

    static var layoutConfigFile: URL {
        userAppSupportDir.appendingPathComponent("layout.json")
    }

    static let runtimeChangedNotificationName = NSNotification.Name("org.elden.PluginSupervisor.runtimeChanged")
    static let reloadNotificationName = NSNotification.Name("org.elden.PluginSupervisor.reload")
    static let reloadLayoutNotificationName = NSNotification.Name("org.elden.EldenStatus.reloadLayout")
    static let reloadSlotsNotificationName = NSNotification.Name("org.elden.SlotManager.reload")
    static let safeModeNotificationName = NSNotification.Name("org.elden.SlotManager.safeModeChanged")
    static let openPanelNotificationName = NSNotification.Name("org.elden.PluginSupervisor.openPanel")
    static let voiceEventNotificationName = NSNotification.Name("org.elden.SlotManager.voiceEvent")
    static let inlineActionNotificationName = NSNotification.Name("org.elden.PluginSupervisor.inlineAction")
    // Plugin API compatibility is independent of the OS image and toolkit release tags.
    static let hostVersion = "3.1.0"
    static let desktopPrefix = "io.github.chenyuhao0628.elden-desktop-"
    static let builtinNamespacePrefix = "org.elden.builtin."
}

// MARK: - Protocol v2 Plugin Kind & Slot Definitions

enum EldenPluginKind: String, Codable, CaseIterable, Sendable {
    case themePack = "theme_pack"
    case layoutPack = "layout_pack"
    case widget = "widget"
    case slotProvider = "slot_provider"
    case extensionPlugin = "extension"

    var executesCode: Bool {
        switch self {
        case .themePack, .layoutPack:
            return false
        case .widget, .slotProvider, .extensionPlugin:
            return true
        }
    }

    var displayName: String {
        switch self {
        case .themePack: return "主题皮肤包"
        case .layoutPack: return "布局/手势包"
        case .widget: return "控制中心小组件"
        case .slotProvider: return "插槽替换插件"
        case .extensionPlugin: return "扩展插件"
        }
    }
}

enum EldenPluginSlot: String, Codable, CaseIterable, Hashable, Sendable {
    // Layer 1: declarative packs
    case keyboardTheme = "keyboard.theme"
    case keyboardLayout = "keyboard.layout"
    case keyboardLexicon = "keyboard.lexicon"
    case keyboardSymbols = "keyboard.symbols"
    case keyboardShortcuts = "keyboard.shortcuts"
    case trackpadTheme = "trackpad.theme"
    case trackpadGestures = "trackpad.gestures"
    case centerTheme = "center.theme"
    case overlayTheme = "overlay.theme"
    case lockscreenTheme = "lockscreen.theme"
    case automationProfile = "automation.profile"
    // Layer 2: declarative UI v2 widget & inline panels
    case centerWidget = "center.widget"
    case menubarWidget = "menubar.widget"
    case centerPage = "center.page"
    // Layer 3: executable slot replacement providers
    case slotKeyboard = "slot.keyboard"
    case slotKeyboardIme = "slot.keyboard.ime"
    case slotTrackpad = "slot.trackpad"
    case slotControlCenter = "slot.control_center"
    case slotOverlayRotation = "slot.overlay.rotation"
    case slotOverlayHud = "slot.overlay.hud"
    case slotVoice = "slot.voice"

    var defaultBuiltinId: String {
        switch self {
        case .keyboardTheme: return "org.elden.builtin.keyboard.theme.glass"
        case .keyboardLayout: return "org.elden.builtin.keyboard.layout.full"
        case .keyboardLexicon: return "org.elden.builtin.keyboard.lexicon.default"
        case .keyboardSymbols: return "org.elden.builtin.keyboard.symbols.default"
        case .keyboardShortcuts: return "org.elden.builtin.keyboard.shortcuts.default"
        case .trackpadTheme: return "org.elden.builtin.trackpad.theme.default"
        case .trackpadGestures: return "org.elden.builtin.trackpad.gestures.default"
        case .centerTheme: return "org.elden.builtin.center.theme.glass"
        case .overlayTheme: return "org.elden.builtin.overlay.theme.capsule"
        case .lockscreenTheme: return "org.elden.builtin.lockscreen.theme.glass"
        case .automationProfile: return "org.elden.builtin.automation.default"
        case .centerWidget: return "org.elden.builtin.center.widgets"
        case .menubarWidget: return "org.elden.builtin.menubar.widgets"
        case .centerPage: return "org.elden.builtin.center.pages"
        case .slotKeyboard: return "org.elden.builtin.keyboard"
        case .slotKeyboardIme: return "org.elden.builtin.keyboard.ime"
        case .slotTrackpad: return "org.elden.builtin.trackpad"
        case .slotControlCenter: return "org.elden.builtin.control-center"
        case .slotOverlayRotation: return "org.elden.builtin.rotation-hud"
        case .slotOverlayHud: return "org.elden.builtin.overlay-hud"
        case .slotVoice: return "org.elden.builtin.voice-input"
        }
    }

    var expectedKinds: Set<EldenPluginKind> {
        switch self {
        case .keyboardTheme, .trackpadTheme, .centerTheme, .overlayTheme, .lockscreenTheme:
            return [.themePack]
        case .keyboardLayout, .keyboardLexicon, .keyboardSymbols, .keyboardShortcuts, .trackpadGestures, .automationProfile:
            return [.layoutPack]
        case .centerWidget, .menubarWidget, .centerPage:
            return [.widget, .extensionPlugin]
        case .slotKeyboard, .slotKeyboardIme, .slotTrackpad, .slotControlCenter, .slotOverlayRotation, .slotOverlayHud, .slotVoice:
            return [.slotProvider]
        }
    }

    var isExecutableProviderSlot: Bool {
        expectedKinds.contains(.slotProvider)
    }

    var isMultiSelect: Bool {
        self == .keyboardLayout || self == .centerWidget || self == .menubarWidget || self == .centerPage
    }

    var displayName: String {
        switch self {
        case .keyboardTheme: return "键盘皮肤"
        case .keyboardLayout: return "键盘布局"
        case .keyboardLexicon: return "键盘词库/码表"
        case .keyboardSymbols: return "符号与表情库"
        case .keyboardShortcuts: return "快捷键方案"
        case .trackpadTheme: return "触控板外观"
        case .trackpadGestures: return "触控板手势"
        case .centerTheme: return "控制中心主题"
        case .overlayTheme: return "悬浮窗样式"
        case .lockscreenTheme: return "锁屏主题"
        case .automationProfile: return "场景自动化规则"
        case .centerWidget: return "控制中心小组件"
        case .menubarWidget: return "菜单栏小组件"
        case .centerPage: return "管理中心内联页"
        case .slotKeyboard: return "软键盘引擎"
        case .slotKeyboardIme: return "输入法候选引擎"
        case .slotTrackpad: return "触控板引擎"
        case .slotControlCenter: return "控制中心面板"
        case .slotOverlayRotation: return "旋转提示浮层"
        case .slotOverlayHud: return "系统悬浮 HUD"
        case .slotVoice: return "语音输入引擎"
        }
    }
}

// MARK: - User & Community Customizable Popover Layout (`layout.json`)

enum EldenPopoverDensity: String, Codable, CaseIterable, Sendable {
    case auto
    case compact
    case comfortable

    var displayName: String {
        switch self {
        case .auto: return "自动"
        case .compact: return "紧凑"
        case .comfortable: return "舒展"
        }
    }
}

struct EldenPopoverLayout: Codable, Equatable, Sendable {
    static let defaultHomeSections = ["overview", "shortcuts", "controls", "plugins", "nav"]
    static let validHomeSections: Set<String> = ["overview", "shortcuts", "controls", "plugins", "nav"]

    var density: String?             // "auto" | "compact" | "comfortable"
    var panelWidth: Double?          // 360...520 (default 392)
    var navColumns: Int?             // 1 | 2 (default 2)
    var homeSections: [String]?      // ordered subset of ["overview","shortcuts","controls","plugins","nav"]
    var hiddenControls: [String]?    // optional: ["pointer","refresh","charge","torch"]
    var cardCornerRadius: Double?    // 6...20 (default 13)
    var cardOpacity: Double?         // 0.25...0.85

    enum CodingKeys: String, CodingKey {
        case density
        case panelWidth = "panel_width"
        case navColumns = "nav_columns"
        case homeSections = "home_sections"
        case hiddenControls = "hidden_controls"
        case cardCornerRadius = "card_corner_radius"
        case cardOpacity = "card_opacity"
    }

    static var `default`: EldenPopoverLayout {
        EldenPopoverLayout(
            density: EldenPopoverDensity.auto.rawValue,
            panelWidth: 392,
            navColumns: 2,
            homeSections: defaultHomeSections,
            hiddenControls: [],
            cardCornerRadius: 13,
            cardOpacity: nil
        )
    }

    var parsedDensity: EldenPopoverDensity {
        EldenPopoverDensity(rawValue: density ?? "auto") ?? .auto
    }

    func isCompact(screenVisibleHeight: CGFloat?) -> Bool {
        switch parsedDensity {
        case .compact: return true
        case .comfortable: return false
        case .auto:
            guard let h = screenVisibleHeight else { return true }
            return h < 860
        }
    }

    var resolvedWidth: CGFloat {
        let raw = panelWidth ?? 392
        return CGFloat(min(520, max(360, raw)))
    }

    var resolvedNavColumns: Int {
        (navColumns ?? 2) == 1 ? 1 : 2
    }

    var resolvedHomeSections: [String] {
        guard let raw = homeSections, !raw.isEmpty else { return Self.defaultHomeSections }
        var seen = Set<String>()
        let filtered = raw.filter { Self.validHomeSections.contains($0) && seen.insert($0).inserted }
        return filtered.isEmpty ? Self.defaultHomeSections : filtered
    }

    var resolvedHiddenControls: Set<String> {
        Set(hiddenControls ?? [])
    }

    var resolvedCornerRadius: CGFloat {
        let raw = cardCornerRadius ?? 13
        return CGFloat(min(20, max(6, raw)))
    }

    func resolvedCardAlpha(isDark: Bool) -> CGFloat {
        if let custom = cardOpacity {
            return CGFloat(min(0.85, max(0.25, custom)))
        }
        return isDark ? 0.42 : 0.62
    }

    static func load(from url: URL = EldenPluginPaths.layoutConfigFile) -> EldenPopoverLayout {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(EldenPopoverLayout.self, from: data) else {
            return .default
        }
        return decoded
    }

    func save(to url: URL = EldenPluginPaths.layoutConfigFile) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(self)
        try data.write(to: url, options: .atomic)
    }

    @discardableResult
    static func ensureTemplateFile(at url: URL = EldenPluginPaths.layoutConfigFile) -> URL {
        if !FileManager.default.fileExists(atPath: url.path) {
            try? Self.default.save(to: url)
        }
        return url
    }
}

enum EldenPluginCapability: String, Codable, CaseIterable, Hashable, Sendable {
    case telemetryRead = "telemetry.read"
    case uiStatusbar = "ui.statusbar"
    case uiCard = "ui.card"
    case uiOverlay = "ui.overlay"
    case uiPanel = "ui.panel"
    case inputInsertText = "input.insert_text"
    case hardwareHaptic = "hardware.haptic"
    case systemControl = "system.control"
    // Protocol v2 capabilities
    case inputKeyEvent = "input.key_event"
    case inputSecureField = "input.secure_field"
    case inputPointerEvent = "input.pointer_event"
    case focusObserve = "focus.observe"
    case displayObserve = "display.observe"
    // Protocol v2.1 capabilities
    case imeCompose = "ime.compose"
    case diagnosticsRead = "diagnostics.read"

    var displayName: String {
        switch self {
        case .telemetryRead: return "读取遥测"
        case .uiStatusbar: return "状态栏项"
        case .uiCard: return "控制中心卡片"
        case .uiOverlay: return "视觉浮层"
        case .uiPanel: return "独立面板"
        case .inputInsertText: return "文本输入"
        case .hardwareHaptic: return "震动反馈"
        case .systemControl: return "系统控制"
        case .inputKeyEvent: return "虚拟按键注入"
        case .inputSecureField: return "密码框输入（高风险）"
        case .inputPointerEvent: return "指针与手势注入"
        case .focusObserve: return "只读焦点状态"
        case .displayObserve: return "显示布局与方向"
        case .imeCompose: return "输入法候选词引擎"
        case .diagnosticsRead: return "只读诊断扩展"
        }
    }

    var riskLevel: String {
        switch self {
        case .inputInsertText, .systemControl, .inputKeyEvent, .inputSecureField, .inputPointerEvent:
            return "high"
        case .focusObserve, .imeCompose:
            return "medium"
        case .telemetryRead, .uiStatusbar, .uiCard, .uiOverlay, .uiPanel, .hardwareHaptic, .displayObserve, .diagnosticsRead:
            return "low"
        }
    }

    var isHighRisk: Bool {
        riskLevel == "high"
    }

    var summary: String {
        switch self {
        case .telemetryRead: return "只读获取电量、功耗、温度、刷新率等宿主遥测"
        case .uiStatusbar: return "在顶部菜单栏显示自定义短文本或图标"
        case .uiCard: return "向控制中心注册声明式指标、开关或按钮卡片"
        case .uiOverlay: return "显示无焦点 HUD 提示或过渡视觉浮层"
        case .uiPanel: return "在控制中心与 EldenCenter 侧栏注册专属二级页或独立窗口入口"
        case .inputInsertText: return "向非密码输入框插入纯文本（锁屏与密码框强制拦截）"
        case .hardwareHaptic: return "触发双线性马达轻/中/重触觉反馈（受频控保护）"
        case .systemControl: return "按白名单联动手电筒、亮度、音量、刷新率、性能档位、Wi-Fi 低延迟、息屏省电、键盘/触控板、旋转锁与切系统确认页（锁屏拦截）"
        case .inputKeyEvent: return "向系统发送受频控的虚拟按键按下/抬起与修饰键（锁屏拦截；密码框默认拦截并切回官方键盘）"
        case .inputSecureField: return "仅在用户为当前软键盘插槽显式单独勾选后，允许在密码框与提权弹窗输入"
        case .inputPointerEvent: return "向系统发送受频控的相对/绝对指针移动、点击、滚动与多指手势（锁屏拦截）"
        case .focusObserve: return "只读订阅是否处于输入框、是否为密码框与输入框矩形区域（绝不回传输入内容）"
        case .displayObserve: return "只读订阅屏幕方向、多显示器布局与分辨率变化"
        case .imeCompose: return "为软键盘提供候选词与组词结果（密码框物理隔离，绝不透传按键串）"
        case .diagnosticsRead: return "向系统与排障页提交只读健康诊断检查项"
        }
    }
}

enum EldenPluginSource: String, Codable, Sendable {
    case builtin
    case admin
    case user

    var displayName: String {
        switch self {
        case .builtin: return "官方内置"
        case .admin: return "管理员插件"
        case .user: return "用户插件"
        }
    }
}

enum EldenPluginTrustStatus: String, Codable, Sendable {
    case pending
    case approved
    case disabled
}

enum EldenPluginRuntimeState: String, Codable, Sendable {
    case pendingApproval = "pending"
    case disabled = "disabled"
    case stopped = "stopped"
    case running = "running"
    case faulted = "faulted"

    var displayName: String {
        switch self {
        case .pendingApproval: return "待信任"
        case .disabled: return "已停用"
        case .stopped: return "未运行"
        case .running: return "运行中"
        case .faulted: return "已熔断"
        }
    }
}

enum EldenPluginPlacement: String, Codable, Sendable {
    case home
    case pluginsPage = "plugins_page"
}

struct EldenPluginManifest: Codable, Equatable, Sendable {
    let apiVersion: Int?
    let id: String
    let name: String
    let version: String
    let author: String?
    let description: String?
    let kind: String?
    let slot: String?
    let preview: String?
    let payload: String?
    let assets: [String]?
    let entrypoint: String?
    let args: [String]?
    let capabilities: [String]
    let minHostVersion: String?
    let uiPlacement: String?

    enum CodingKeys: String, CodingKey {
        case apiVersion = "api_version"
        case id, name, version, author, description, kind, slot, preview, payload, assets, entrypoint, args, capabilities
        case minHostVersion = "min_host_version"
        case uiPlacement = "ui_placement"
    }

    init(
        apiVersion: Int? = nil,
        id: String,
        name: String,
        version: String,
        author: String? = nil,
        description: String? = nil,
        kind: String? = nil,
        slot: String? = nil,
        preview: String? = nil,
        payload: String? = nil,
        assets: [String]? = nil,
        entrypoint: String? = nil,
        args: [String]? = nil,
        capabilities: [String] = [],
        minHostVersion: String? = nil,
        uiPlacement: String? = nil
    ) {
        self.apiVersion = apiVersion
        self.id = id
        self.name = name
        self.version = version
        self.author = author
        self.description = description
        self.kind = kind
        self.slot = slot
        self.preview = preview
        self.payload = payload
        self.assets = assets
        self.entrypoint = entrypoint
        self.args = args
        self.capabilities = capabilities
        self.minHostVersion = minHostVersion
        self.uiPlacement = uiPlacement
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.apiVersion = try c.decodeIfPresent(Int.self, forKey: .apiVersion)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.version = try c.decode(String.self, forKey: .version)
        self.author = try c.decodeIfPresent(String.self, forKey: .author)
        self.description = try c.decodeIfPresent(String.self, forKey: .description)
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind)
        self.slot = try c.decodeIfPresent(String.self, forKey: .slot)
        self.preview = try c.decodeIfPresent(String.self, forKey: .preview)
        self.payload = try c.decodeIfPresent(String.self, forKey: .payload)
        self.assets = try c.decodeIfPresent([String].self, forKey: .assets)
        self.entrypoint = try c.decodeIfPresent(String.self, forKey: .entrypoint)
        self.args = try c.decodeIfPresent([String].self, forKey: .args)
        self.capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        self.minHostVersion = try c.decodeIfPresent(String.self, forKey: .minHostVersion)
        self.uiPlacement = try c.decodeIfPresent(String.self, forKey: .uiPlacement)
    }

    var resolvedApiVersion: Int {
        apiVersion ?? 1
    }

    var parsedKind: EldenPluginKind {
        guard let raw = kind, !raw.isEmpty else { return .extensionPlugin }
        return EldenPluginKind(rawValue: raw) ?? .extensionPlugin
    }

    var parsedSlot: EldenPluginSlot? {
        guard let raw = slot, !raw.isEmpty else { return nil }
        return EldenPluginSlot(rawValue: raw)
    }

    var parsedCapabilities: [EldenPluginCapability] {
        var seen = Set<EldenPluginCapability>()
        var out: [EldenPluginCapability] = []
        for raw in capabilities {
            if let cap = EldenPluginCapability(rawValue: raw), seen.insert(cap).inserted {
                out.append(cap)
            }
        }
        return out
    }

    var unknownCapabilities: [String] {
        capabilities.filter { EldenPluginCapability(rawValue: $0) == nil }
    }

    var compatibilityIssue: String? {
        if !unknownCapabilities.isEmpty {
            return "宿主不支持权限 " + unknownCapabilities.joined(separator: "、")
        }
        if let version = minHostVersion, !version.isEmpty {
            guard version.range(of: #"^[0-9]+(\.[0-9]+){0,2}$"#, options: .regularExpression) != nil else {
                return "最低宿主版本格式无效"
            }
            if version.compare(EldenPluginPaths.hostVersion, options: .numeric) == .orderedDescending {
                return "需要插件宿主 " + version + " 或更高版本"
            }
        }
        if (capabilities.contains("input.key_event") || capabilities.contains("input.secure_field"))
            && (parsedSlot != .slotKeyboard || parsedKind != .slotProvider) {
            return "按键和密码框权限仅供键盘提供方申请"
        }
        if capabilities.contains("input.pointer_event") && (parsedSlot != .slotTrackpad || parsedKind != .slotProvider) {
            return "指针权限仅供触控板提供方申请"
        }
        if capabilities.contains("ime.compose") && (parsedSlot != .slotKeyboardIme || parsedKind != .slotProvider) {
            return "候选词权限仅供输入法提供方申请"
        }
        return nil
    }

    var placement: EldenPluginPlacement {
        EldenPluginPlacement(rawValue: uiPlacement ?? "home") ?? .home
    }

    struct SchemaError: Error, Equatable, Sendable {
        let code: String
    }

    func validateSchema() -> Result<Void, SchemaError> {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(SchemaError(code: "missing_name_or_version"))
        }
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty, trimmedId.count <= 128, trimmedId == id else {
            return .failure(SchemaError(code: "invalid_plugin_id"))
        }
        guard !trimmedId.hasPrefix("."), !trimmedId.hasSuffix("."), !trimmedId.contains("..") else {
            return .failure(SchemaError(code: "invalid_plugin_id"))
        }
        let validChars = trimmedId.unicodeScalars.allSatisfy { sc in
            (sc.value >= 0x30 && sc.value <= 0x39) // 0-9
                || (sc.value >= 0x41 && sc.value <= 0x5A) // A-Z
                || (sc.value >= 0x61 && sc.value <= 0x7A) // a-z
                || sc.value == 0x2E || sc.value == 0x5F || sc.value == 0x2D // . _ -
        }
        guard validChars else {
            return .failure(SchemaError(code: "invalid_plugin_id"))
        }
        guard resolvedApiVersion == 1 || resolvedApiVersion == 2 else {
            return .failure(SchemaError(code: "unsupported_api_version"))
        }
        if let rawKind = kind, !rawKind.isEmpty, EldenPluginKind(rawValue: rawKind) == nil {
            return .failure(SchemaError(code: "unknown_plugin_kind"))
        }
        if let rawSlot = slot, !rawSlot.isEmpty, EldenPluginSlot(rawValue: rawSlot) == nil {
            return .failure(SchemaError(code: "unknown_plugin_slot"))
        }
        let resolvedKind = parsedKind
        if resolvedKind.executesCode {
            let trimmedEntry = (entrypoint ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedEntry.isEmpty else {
                return .failure(SchemaError(code: "missing_entrypoint"))
            }
            if resolvedKind == .slotProvider {
                guard let resolvedSlot = parsedSlot else {
                    return .failure(SchemaError(code: "missing_slot_for_provider"))
                }
                guard resolvedSlot.expectedKinds.contains(.slotProvider) else {
                    return .failure(SchemaError(code: "executable_plugin_forbidden_for_slot"))
                }
            } else if resolvedApiVersion == 2, resolvedKind == .extensionPlugin, let slot = parsedSlot,
                      !slot.expectedKinds.contains(.extensionPlugin) {
                return .failure(SchemaError(code: "slot_kind_mismatch"))
            } else if resolvedKind == .widget {
                if let resolvedSlot = parsedSlot,
                   resolvedSlot != .centerWidget && resolvedSlot != .menubarWidget && resolvedSlot != .centerPage {
                    return .failure(SchemaError(code: "invalid_slot_for_widget"))
                }
            }
        } else {
            let trimmedEntry = (entrypoint ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmedEntry.isEmpty else {
                return .failure(SchemaError(code: "declarative_pack_cannot_have_entrypoint"))
            }
            guard capabilities.isEmpty else {
                return .failure(SchemaError(code: "declarative_pack_cannot_request_capabilities"))
            }
            guard let resolvedSlot = parsedSlot else {
                return .failure(SchemaError(code: "missing_slot_for_pack"))
            }
            guard resolvedSlot.expectedKinds.contains(resolvedKind) else {
                return .failure(SchemaError(code: "slot_kind_mismatch"))
            }
            let trimmedPayload = (payload ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPayload.isEmpty, trimmedPayload.lowercased().hasSuffix(".json") else {
                return .failure(SchemaError(code: "invalid_pack_payload"))
            }
        }
        return .success(())
    }
}

struct EldenDiscoveredPlugin: Identifiable, Sendable {
    let manifest: EldenPluginManifest
    let source: EldenPluginSource
    let directoryURL: URL
    let entrypointURL: URL?
    let payloadURL: URL?
    let previewURL: URL?
    let assetURLs: [URL]
    let manifestDigest: String

    var isDesktopExtra: Bool {
        id.hasPrefix(EldenPluginPaths.desktopPrefix)
    }

    init(
        manifest: EldenPluginManifest,
        source: EldenPluginSource,
        directoryURL: URL,
        entrypointURL: URL? = nil,
        payloadURL: URL? = nil,
        previewURL: URL? = nil,
        assetURLs: [URL] = [],
        manifestDigest: String
    ) {
        self.manifest = manifest
        self.source = source
        self.directoryURL = directoryURL
        self.entrypointURL = entrypointURL
        self.payloadURL = payloadURL
        self.previewURL = previewURL
        self.assetURLs = assetURLs
        self.manifestDigest = manifestDigest
    }

    var id: String { manifest.id }
}

struct EldenPluginTrustRecord: Codable, Equatable, Sendable {
    var status: EldenPluginTrustStatus
    var enabled: Bool
    var approvedCapabilities: [String]
    var approvedDigest: String
    var updatedAt: TimeInterval
    var resetNonce: TimeInterval?
    var allowSecureField: Bool?

    init(
        status: EldenPluginTrustStatus,
        enabled: Bool,
        approvedCapabilities: [String],
        approvedDigest: String,
        updatedAt: TimeInterval,
        resetNonce: TimeInterval? = nil,
        allowSecureField: Bool? = nil
    ) {
        self.status = status
        self.enabled = enabled
        self.approvedCapabilities = approvedCapabilities
        self.approvedDigest = approvedDigest
        self.updatedAt = updatedAt
        self.resetNonce = resetNonce
        self.allowSecureField = allowSecureField
    }
}

struct EldenPluginTrustStore: Codable, Equatable, Sendable {
    var version: Int = 2
    var records: [String: EldenPluginTrustRecord] = [:]

    static func load(from url: URL = EldenPluginPaths.trustStateFile) -> EldenPluginTrustStore {
        guard let data = try? Data(contentsOf: url),
              var store = try? JSONDecoder().decode(EldenPluginTrustStore.self, from: data) else {
            return EldenPluginTrustStore()
        }
        // Seamlessly migrate v1 trust stores to v2 schema in memory.
        if store.version < 2 {
            store.version = 2
        }
        return store
    }

    func save(to url: URL = EldenPluginPaths.trustStateFile) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(self)
        try data.write(to: url, options: .atomic)
    }

    /// Evaluates whether a discovered plugin is currently trusted and allowed to run.
    /// - Declarative packs (`theme_pack` / `layout_pack`) execute zero code; after schema/path validation
    ///   they are auto-approved (default enabled unless explicitly disabled by user).
    /// - Built-in plugins default to approved+enabled unless explicitly disabled.
    /// - Community executable plugins ALWAYS default to `pending` and automatically revert to `pending`
    ///   if their manifest/file digest changes (e.g. capability escalation or entrypoint swap).
    func effectiveTrust(for plugin: EldenDiscoveredPlugin) -> (trust: EldenPluginTrustStatus, enabled: Bool, reason: String?) {
        if let issue = plugin.manifest.compatibilityIssue {
            return (.pending, false, issue)
        }
        if !plugin.manifest.parsedKind.executesCode {
            if let rec = records[plugin.id] {
                return (.approved, rec.enabled, nil)
            }
            return (.approved, true, nil)
        }
        if plugin.source == .builtin {
            if let rec = records[plugin.id] {
                return (.approved, rec.enabled, nil)
            }
            return (.approved, true, nil)
        }
        guard let rec = records[plugin.id] else {
            return (.pending, false, "新发现的社区插件，需人工确认能力后启用")
        }
        guard rec.status == .approved else {
            return (rec.status, false, rec.status == .pending ? "等待用户信任审批" : nil)
        }
        if rec.approvedDigest != plugin.manifestDigest {
            return (.pending, false, "插件清单或入口文件已变更，需重新确认信任")
        }
        let approvedSet = Set(rec.approvedCapabilities)
        let requestedSet = Set(plugin.manifest.capabilities)
        if !requestedSet.isSubset(of: approvedSet) {
            return (.pending, false, "插件声明了新的能力，需重新确认信任")
        }
        return (.approved, rec.enabled, nil)
    }

    mutating func approveAndEnable(_ plugin: EldenDiscoveredPlugin, now: TimeInterval = Date().timeIntervalSince1970) {
        records[plugin.id] = EldenPluginTrustRecord(
            status: .approved,
            enabled: true,
            approvedCapabilities: plugin.manifest.capabilities.sorted(),
            approvedDigest: plugin.manifestDigest,
            updatedAt: now,
            resetNonce: now,
            allowSecureField: false
        )
    }

    mutating func setSecureFieldAllowed(
        _ plugin: EldenDiscoveredPlugin,
        allowed: Bool,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> Bool {
        guard plugin.manifest.parsedKind == .slotProvider,
              plugin.manifest.parsedSlot == .slotKeyboard,
              plugin.manifest.parsedCapabilities.contains(.inputSecureField) else {
            return false
        }
        if let existing = records[plugin.id] {
            guard existing.enabled, existing.status == .approved, existing.approvedDigest == plugin.manifestDigest else {
                return false
            }
            var updated = existing
            updated.allowSecureField = allowed
            updated.updatedAt = now
            records[plugin.id] = updated
            return true
        }
        if plugin.source == .builtin {
            records[plugin.id] = EldenPluginTrustRecord(
                status: .approved,
                enabled: true,
                approvedCapabilities: plugin.manifest.capabilities.sorted(),
                approvedDigest: plugin.manifestDigest,
                updatedAt: now,
                resetNonce: nil,
                allowSecureField: allowed
            )
            return true
        }
        return false
    }

    func isSecureFieldExplicitlyApproved(for plugin: EldenDiscoveredPlugin) -> Bool {
        let eval = effectiveTrust(for: plugin)
        guard eval.trust == .approved, eval.enabled else { return false }
        guard plugin.manifest.parsedKind == .slotProvider,
              plugin.manifest.parsedSlot == .slotKeyboard,
              plugin.manifest.parsedCapabilities.contains(.inputSecureField) else {
            return false
        }
        guard let rec = records[plugin.id],
              rec.status == .approved,
              rec.approvedDigest == plugin.manifestDigest,
              rec.allowSecureField == true else {
            return false
        }
        return true
    }

    mutating func resetFaultAndEnable(_ plugin: EldenDiscoveredPlugin, now: TimeInterval = Date().timeIntervalSince1970) {
        if var existing = records[plugin.id] {
            existing.enabled = true
            existing.updatedAt = now
            existing.resetNonce = now
            records[plugin.id] = existing
        } else if plugin.source == .builtin {
            records[plugin.id] = EldenPluginTrustRecord(
                status: .approved,
                enabled: true,
                approvedCapabilities: plugin.manifest.capabilities.sorted(),
                approvedDigest: plugin.manifestDigest,
                updatedAt: now,
                resetNonce: now,
                allowSecureField: false
            )
        }
    }

    mutating func setEnabled(_ plugin: EldenDiscoveredPlugin, enabled: Bool, now: TimeInterval = Date().timeIntervalSince1970) {
        if var existing = records[plugin.id] {
            existing.enabled = enabled
            if !enabled { existing.allowSecureField = false }
            if plugin.source == .builtin || !plugin.manifest.parsedKind.executesCode {
                existing.status = .approved
            }
            existing.updatedAt = now
            records[plugin.id] = existing
        } else if plugin.source == .builtin || !plugin.manifest.parsedKind.executesCode {
            records[plugin.id] = EldenPluginTrustRecord(
                status: .approved,
                enabled: enabled,
                approvedCapabilities: plugin.manifest.capabilities.sorted(),
                approvedDigest: plugin.manifestDigest,
                updatedAt: now,
                allowSecureField: false
            )
        }
    }
}

struct EldenPluginRuntimeEntry: Codable, Equatable, Sendable {
    let id: String
    let state: EldenPluginRuntimeState
    let pid: Int32?
    let faultReason: String?
    let statusBarText: String?
    let cardTitle: String?
    let panelTitle: String?
    let panelSubtitle: String?
    let panelSymbol: String?
    let panelMode: String?
    let panelEmbedMode: String?
    let panelSpec: EldenPluginCardSpec?
    let menubarItem: EldenPluginMenubarItem?
    let diagnosticChecks: [EldenPluginDiagnosticCheck]?
    let lastHeartbeatAt: TimeInterval?

    init(
        id: String,
        state: EldenPluginRuntimeState,
        pid: Int32?,
        faultReason: String?,
        statusBarText: String?,
        cardTitle: String?,
        panelTitle: String? = nil,
        panelSubtitle: String? = nil,
        panelSymbol: String? = nil,
        panelMode: String? = nil,
        panelEmbedMode: String? = nil,
        panelSpec: EldenPluginCardSpec? = nil,
        menubarItem: EldenPluginMenubarItem? = nil,
        diagnosticChecks: [EldenPluginDiagnosticCheck]? = nil,
        lastHeartbeatAt: TimeInterval?
    ) {
        self.id = id
        self.state = state
        self.pid = pid
        self.faultReason = faultReason
        self.statusBarText = statusBarText
        self.cardTitle = cardTitle
        self.panelTitle = panelTitle
        self.panelSubtitle = panelSubtitle
        self.panelSymbol = panelSymbol
        self.panelMode = panelMode
        self.panelEmbedMode = panelEmbedMode
        self.panelSpec = panelSpec
        self.menubarItem = menubarItem
        self.diagnosticChecks = diagnosticChecks
        self.lastHeartbeatAt = lastHeartbeatAt
    }
}

struct EldenPluginRuntimeSnapshot: Codable, Equatable, Sendable {
    let updatedAt: TimeInterval
    let socketPath: String
    let plugins: [String: EldenPluginRuntimeEntry]

    static func load(from url: URL = EldenPluginPaths.runtimeSnapshotFile) -> EldenPluginRuntimeSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(EldenPluginRuntimeSnapshot.self, from: data)
    }
}

// MARK: - Declarative UI v2 Schema (ui.statusbar / ui.card / ui.overlay)

enum EldenWidgetTileSize: String, Codable, CaseIterable, Sendable {
    case small = "1x1"
    case wide = "2x1"
    case large = "2x2"
    case full = "full"
}

struct EldenPluginGridButton: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let symbol: String?
    let active: Bool?
    let tone: String?
}

struct EldenPluginStatusBarSegment: Codable, Equatable, Sendable {
    let text: String
    let symbol: String?

    var sanitizedText: String {
        let cleaned = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count <= 24 { return cleaned }
        return String(cleaned.prefix(24))
    }
}

struct EldenPluginUIItem: Codable, Equatable, Sendable {
    /// Supported widget kinds: "metric", "toggle", "segmented", "button", "note", "slider", "ring", "sparkline", "grid"
    let kind: String
    let id: String?
    let title: String?
    let subtitle: String?
    let symbol: String?
    let value: String?
    let boolValue: Bool?
    let intValue: Int?
    let doubleValue: Double?
    let minValue: Double?
    let maxValue: Double?
    let series: [Double]?
    let gridButtons: [EldenPluginGridButton]?
    let options: [String]?
    let buttonTitle: String?
    let tone: String? // "default", "secondary", "green", "orange", "red", "blue"

    enum CodingKeys: String, CodingKey {
        case kind, id, title, subtitle, symbol, value, options, tone, series
        case boolValue = "bool_value"
        case intValue = "int_value"
        case doubleValue = "double_value"
        case minValue = "min_value"
        case maxValue = "max_value"
        case gridButtons = "grid_buttons"
        case buttonTitle = "button_title"
    }

    init(
        kind: String,
        id: String? = nil,
        title: String? = nil,
        subtitle: String? = nil,
        symbol: String? = nil,
        value: String? = nil,
        boolValue: Bool? = nil,
        intValue: Int? = nil,
        doubleValue: Double? = nil,
        minValue: Double? = nil,
        maxValue: Double? = nil,
        series: [Double]? = nil,
        gridButtons: [EldenPluginGridButton]? = nil,
        options: [String]? = nil,
        buttonTitle: String? = nil,
        tone: String? = nil
    ) {
        self.kind = kind
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.value = value
        self.boolValue = boolValue
        self.intValue = intValue
        self.doubleValue = doubleValue
        self.minValue = minValue
        self.maxValue = maxValue
        self.series = series
        self.gridButtons = gridButtons
        self.options = options
        self.buttonTitle = buttonTitle
        self.tone = tone
    }
}

struct EldenPluginCardSpec: Codable, Equatable, Sendable {
    let title: String
    let symbol: String?
    let placement: String? // "home" | "plugins_page"
    let tileSize: String?  // "1x1" | "2x1" | "2x2" | "full"
    let items: [EldenPluginUIItem]

    enum CodingKeys: String, CodingKey {
        case title, symbol, placement, items
        case tileSize = "tile_size"
    }

    init(
        title: String,
        symbol: String? = nil,
        placement: String? = nil,
        tileSize: String? = nil,
        items: [EldenPluginUIItem]
    ) {
        self.title = title
        self.symbol = symbol
        self.placement = placement
        self.tileSize = tileSize
        self.items = items
    }

    var resolvedPlacement: EldenPluginPlacement {
        EldenPluginPlacement(rawValue: placement ?? "home") ?? .home
    }

    var resolvedTileSize: EldenWidgetTileSize {
        EldenWidgetTileSize(rawValue: tileSize ?? "full") ?? .full
    }
}

struct EldenPluginOverlaySpec: Codable, Equatable, Sendable {
    let title: String
    let subtitle: String?
    let symbol: String?
    let durationMs: Int?

    enum CodingKeys: String, CodingKey {
        case title, subtitle, symbol
        case durationMs = "duration_ms"
    }
}

enum EldenPluginPanelMode: String, Codable, Sendable {
    case window
    case subpage
}

struct EldenPluginPanelSpec: Codable, Equatable, Sendable {
    let title: String
    let subtitle: String?
    let symbol: String?
    let mode: String? // "window" | "subpage"
    let embed: String? // "window" | "sidebar_inline"
    let buttonTitle: String?
    let items: [EldenPluginUIItem]?
    let spec: EldenPluginCardSpec?

    enum CodingKeys: String, CodingKey {
        case title, subtitle, symbol, mode, embed, items, spec
        case buttonTitle = "button_title"
    }

    init(
        title: String,
        subtitle: String? = nil,
        symbol: String? = nil,
        mode: String? = nil,
        embed: String? = nil,
        buttonTitle: String? = nil,
        items: [EldenPluginUIItem]? = nil,
        spec: EldenPluginCardSpec? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.mode = mode
        self.embed = embed
        self.buttonTitle = buttonTitle
        self.items = items
        self.spec = spec
    }

    var resolvedMode: EldenPluginPanelMode {
        EldenPluginPanelMode(rawValue: mode ?? "window") ?? .window
    }

    var resolvedEmbedMode: String {
        embed == "sidebar_inline" ? "sidebar_inline" : "window"
    }
}

// MARK: - Slot Selection Store & Safe Mode (`slot_state.json`)

struct EldenSlotFallbackNotice: Codable, Equatable, Sendable {
    let slot: String
    let failedPluginId: String
    let failedPluginName: String
    let fallbackId: String
    let reason: String
    let timestamp: TimeInterval
}

struct EldenSlotSelectionStore: Codable, Equatable, Sendable {
    static let defaultWidgets = [
        "org.elden.builtin.widget.overview",
        "org.elden.builtin.widget.refresh",
        "org.elden.builtin.widget.brightness_torch",
        "org.elden.builtin.widget.performance",
        "org.elden.builtin.widget.wifi_low_latency",
        "org.elden.builtin.widget.sleep_save",
        "org.elden.builtin.widget.input_launchers",
        "org.elden.builtin.widget.power_boot",
    ]

    var version: Int = 2
    var activeSlots: [String: String] = [:]
    var enabledLayouts: [String] = []
    var enabledWidgets: [String] = []
    var enabledMenubarWidgets: [String] = []
    var safeMode: Bool = false
    var lastFallbackNotice: EldenSlotFallbackNotice? = nil

    enum CodingKeys: String, CodingKey {
        case version, activeSlots, enabledLayouts, enabledWidgets, enabledMenubarWidgets, safeMode, lastFallbackNotice
    }

    init(
        version: Int = 2,
        activeSlots: [String: String] = [:],
        enabledLayouts: [String] = [],
        enabledWidgets: [String] = [],
        enabledMenubarWidgets: [String] = [],
        safeMode: Bool = false,
        lastFallbackNotice: EldenSlotFallbackNotice? = nil
    ) {
        self.version = version
        self.activeSlots = activeSlots
        self.enabledLayouts = enabledLayouts
        self.enabledWidgets = enabledWidgets
        self.enabledMenubarWidgets = enabledMenubarWidgets
        self.safeMode = safeMode
        self.lastFallbackNotice = lastFallbackNotice
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 2
        activeSlots = try c.decodeIfPresent([String: String].self, forKey: .activeSlots) ?? [:]
        enabledLayouts = try c.decodeIfPresent([String].self, forKey: .enabledLayouts) ?? []
        enabledWidgets = try c.decodeIfPresent([String].self, forKey: .enabledWidgets) ?? []
        enabledMenubarWidgets = try c.decodeIfPresent([String].self, forKey: .enabledMenubarWidgets) ?? []
        safeMode = try c.decodeIfPresent(Bool.self, forKey: .safeMode) ?? false
        lastFallbackNotice = try c.decodeIfPresent(EldenSlotFallbackNotice.self, forKey: .lastFallbackNotice)
    }

    static func load(from url: URL = EldenPluginPaths.slotStateFile) -> EldenSlotSelectionStore {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(EldenSlotSelectionStore.self, from: data) else {
            return EldenSlotSelectionStore()
        }
        return decoded
    }

    func save(to url: URL = EldenPluginPaths.slotStateFile) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(self)
        try data.write(to: url, options: .atomic)
    }

    static func isSafeModeFlagPresent(at url: URL = EldenPluginPaths.safeModeFlagFile) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    mutating func resetAllToDefaults() {
        activeSlots.removeAll()
        enabledLayouts.removeAll()
        enabledWidgets.removeAll()
        enabledMenubarWidgets.removeAll()
        lastFallbackNotice = nil
        safeMode = false
    }

    /// Migrates v1 `layout.json` preferences into an initial v2 `slot_state.json` without modifying `layout.json`.
    static func migrateFromV1IfNeeded(
        slotStateURL: URL = EldenPluginPaths.slotStateFile,
        layoutURL: URL = EldenPluginPaths.layoutConfigFile
    ) -> EldenSlotSelectionStore {
        if FileManager.default.fileExists(atPath: slotStateURL.path),
           let data = try? Data(contentsOf: slotStateURL),
           let decoded = try? JSONDecoder().decode(EldenSlotSelectionStore.self, from: data) {
            return decoded
        }
        var migrated = EldenSlotSelectionStore()
        if FileManager.default.fileExists(atPath: layoutURL.path) {
            let layout = EldenPopoverLayout.load(from: layoutURL)
            let hidden = layout.resolvedHiddenControls
            var widgets: [String] = []
            for w in defaultWidgets {
                if w == "org.elden.builtin.widget.refresh" && hidden.contains("refresh") { continue }
                if w == "org.elden.builtin.widget.brightness_torch" && hidden.contains("torch") { continue }
                widgets.append(w)
            }
            migrated.enabledWidgets = widgets
        }
        try? migrated.save(to: slotStateURL)
        return migrated
    }
}

// MARK: - Discovery & Security Validation

enum EldenPluginDiscovery {
    static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(ofFile fileURL: URL) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? fh.close() }
        var hasher = SHA256()
        while let chunk = try? fh.read(upToCount: 65_536), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func computeDigest(manifestData: Data, entrypointURL: URL) -> String {
        computeDigest(manifestData: manifestData, files: [(entrypointURL.lastPathComponent, entrypointURL)])
    }

    static func computeDigest(manifestData: Data, files: [(relativePath: String, url: URL)]) -> String {
        var hasher = SHA256()
        hasher.update(data: manifestData)
        for item in files.sorted(by: { $0.relativePath < $1.relativePath }) {
            hasher.update(data: Data([0x00]))
            hasher.update(data: Data(item.relativePath.utf8))
            hasher.update(data: Data([0x00]))
            // Stream referenced files in 64 KiB chunks so large compiled plugins never spike memory.
            if let fh = try? FileHandle(forReadingFrom: item.url) {
                defer { try? fh.close() }
                while let chunk = try? fh.read(upToCount: 65_536), !chunk.isEmpty {
                    hasher.update(data: chunk)
                }
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // Include helper scripts and libraries even when the author omitted them from assets.
    static func packageDigest(in directory: URL, manifest: EldenPluginManifest, data: Data,
                              references: [(relativePath: String, url: URL)]) -> String {
        guard manifest.parsedKind.executesCode else { return computeDigest(manifestData: data, files: references) }
        var files = references
        let known = Set(references.map(\.relativePath) + ["manifest.json", ".DS_Store"])
        if let entries = FileManager.default.enumerator(atPath: directory.path) {
            for case let path as String in entries where !known.contains(path) {
                let url = directory.appendingPathComponent(path)
                if isRegularFile(url) { files.append((path, url)) }
            }
        }
        return computeDigest(manifestData: data, files: files)
    }

    /// Validates that a relative path stays strictly inside the plugin directory (blocks `/`, `\`, `..`, and symlink escapes).
    static func resolveSafeRelativePath(in pluginDir: URL, relativePath: String) -> URL? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            return nil
        }
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.contains(".."), !segments.contains("") else { return nil }
        let base = pluginDir.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = base.appendingPathComponent(trimmed).standardizedFileURL.resolvingSymlinksInPath()
        let basePath = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard candidate.path.hasPrefix(basePath) else { return nil }
        return candidate
    }

    /// Validates that a plugin's entrypoint stays strictly inside its own directory (blocks `../` traversal).
    static func resolveSafeEntrypoint(in pluginDir: URL, entrypoint: String) -> URL? {
        resolveSafeRelativePath(in: pluginDir, relativePath: entrypoint)
    }

    static func isRegularFile(_ url: URL) -> Bool {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG
    }

    static func enabledPacks(builtinDir: URL, adminDir: URL, userDir: URL) -> [EldenDiscoveredPlugin] {
        let store = EldenPluginTrustStore.load(from: userDir.deletingLastPathComponent().appendingPathComponent("plugin_state.json"))
        return discoverAll(builtinDir: builtinDir, adminDir: adminDir, userDir: userDir).filter {
            !$0.manifest.parsedKind.executesCode && store.effectiveTrust(for: $0).enabled
        }
    }

    /// Inventory includes disabled and pending items so users can always manage them.
    static func discoverAll(
        builtinDir: URL = EldenPluginPaths.builtinPluginsDir,
        adminDir: URL = EldenPluginPaths.adminPluginsDir,
        userDir: URL = EldenPluginPaths.userPluginsDir
    ) -> [EldenDiscoveredPlugin] {
        var seenIds = Set<String>()
        var result: [EldenDiscoveredPlugin] = []
        let roots: [(URL, EldenPluginSource)] = [
            (builtinDir, .builtin),
            (adminDir, .admin),
            (userDir, .user),
        ]
        let fm = FileManager.default
        for (root, source) in roots {
            guard let entries = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for dir in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
                let manifestURL = dir.appendingPathComponent("manifest.json")
                guard let data = try? Data(contentsOf: manifestURL),
                      let manifest = try? JSONDecoder().decode(EldenPluginManifest.self, from: data) else {
                    continue
                }
                if case .failure = manifest.validateSchema() {
                    continue
                }
                let id = manifest.id
                // Namespace protection: block community plugins from spoofing built-in IDs.
                if source != .builtin && id.lowercased().hasPrefix(EldenPluginPaths.builtinNamespacePrefix) {
                    continue
                }
                // No silent override of higher-precedence or duplicate plugin IDs.
                guard !seenIds.contains(id.lowercased()) else { continue }

                var digestFiles: [(relativePath: String, url: URL)] = []
                var entryURL: URL?
                var payloadURL: URL?
                var previewURL: URL?
                var assetURLs: [URL] = []

                if manifest.parsedKind.executesCode {
                    guard let relEntry = manifest.entrypoint,
                          let resolved = resolveSafeRelativePath(in: dir, relativePath: relEntry),
                          isRegularFile(resolved) else {
                        continue
                    }
                    entryURL = resolved
                    digestFiles.append((relEntry, resolved))
                } else {
                    guard let relPayload = manifest.payload,
                          let resolved = resolveSafeRelativePath(in: dir, relativePath: relPayload),
                          isRegularFile(resolved),
                          let pData = try? Data(contentsOf: resolved),
                          let object = (try? JSONSerialization.jsonObject(with: pData)) as? [String: Any],
                          object["id"] == nil || object["id"] as? String == manifest.id else {
                        continue
                    }
                    payloadURL = resolved
                    digestFiles.append((relPayload, resolved))
                }

                if let relPreview = manifest.preview, !relPreview.isEmpty {
                    guard let resolved = resolveSafeRelativePath(in: dir, relativePath: relPreview),
                          isRegularFile(resolved) else {
                        continue
                    }
                    previewURL = resolved
                    digestFiles.append((relPreview, resolved))
                }

                var assetsOk = true
                for relAsset in manifest.assets ?? [] {
                    guard let resolved = resolveSafeRelativePath(in: dir, relativePath: relAsset),
                          isRegularFile(resolved) else {
                        assetsOk = false
                        break
                    }
                    assetURLs.append(resolved)
                    digestFiles.append((relAsset, resolved))
                }
                guard assetsOk else { continue }

                seenIds.insert(id.lowercased())
                let digest = packageDigest(in: dir, manifest: manifest, data: data, references: digestFiles)
                result.append(EldenDiscoveredPlugin(
                    manifest: manifest,
                    source: source,
                    directoryURL: dir,
                    entrypointURL: entryURL,
                    payloadURL: payloadURL,
                    previewURL: previewURL,
                    assetURLs: assetURLs,
                    manifestDigest: digest
                ))
            }
        }
        return result
    }

    /// Removes `com.apple.quarantine` and ensures executable bit (`+x`) on explicit user trust approval.
    static func prepareApprovedPluginFiles(_ plugin: EldenDiscoveredPlugin) throws {
        let dirPath = plugin.directoryURL.path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        p.arguments = ["-dr", "com.apple.quarantine", dirPath]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw CocoaError(.fileWriteNoPermission) }

        guard let entryURL = plugin.entrypointURL else { return }
        let attrs = (try? FileManager.default.attributesOfItem(atPath: entryURL.path)) ?? [:]
        let curPerm = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o644
        if (curPerm & 0o111) == 0 {
            try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: curPerm | 0o700)],
                                                   ofItemAtPath: entryURL.path)
        }
    }

    /// Safely publishes validated read-only `lockscreen.theme` JSON for SecurityAgent (best-effort).
    static func syncSharedLockscreenTheme(
        plugin: EldenDiscoveredPlugin?,
        safeMode: Bool,
        themeFileURL: URL = EldenPluginPaths.sharedLockscreenThemeFile,
        safeModeFileURL: URL = EldenPluginPaths.sharedLockscreenSafeModeFile
    ) {
        let fm = FileManager.default
        if safeMode {
            try? Data("1".utf8).write(to: safeModeFileURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o644)], ofItemAtPath: safeModeFileURL.path)
            try? fm.removeItem(at: themeFileURL)
            return
        }
        try? fm.removeItem(at: safeModeFileURL)
        guard let plugin,
              !plugin.manifest.parsedKind.executesCode,
              plugin.manifest.parsedSlot == .lockscreenTheme,
              let payloadURL = plugin.payloadURL,
              let data = try? Data(contentsOf: payloadURL),
              !data.isEmpty,
              data.count <= 16_384,
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
            try? fm.removeItem(at: themeFileURL)
            return
        }
        try? data.write(to: themeFileURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o644)], ofItemAtPath: themeFileURL.path)
    }
}

// MARK: - Plugin Store Feeds & Catalog Models (Protocol v2)

struct EldenPluginFeedSource: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let url: String
    let isOfficial: Bool
    var enabled: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, url, enabled
        case isOfficial = "is_official"
    }
}

struct EldenPluginFeedStore: Codable, Equatable, Sendable {
    static let officialFeedURL = "https://raw.githubusercontent.com/chenyuhao0628/legion-y700-gen4-macos/main/registry/plugins-v2.json"
    static let officialFeed = EldenPluginFeedSource(
        id: "org.elden.official",
        name: "官方精选源",
        url: officialFeedURL,
        isOfficial: true,
        enabled: true
    )

    var version: Int = 2
    var feeds: [EldenPluginFeedSource] = [officialFeed]
    var discoverGitHub: Bool?
    var githubEnabled: Bool { discoverGitHub ?? true }

    enum FeedError: Error, Equatable {
        case invalidURL
        case httpsRequired
        case duplicateURL
    }

    static func load(from url: URL = EldenPluginPaths.pluginFeedsFile) -> EldenPluginFeedStore {
        guard let data = try? Data(contentsOf: url),
              var decoded = try? JSONDecoder().decode(EldenPluginFeedStore.self, from: data) else {
            return EldenPluginFeedStore()
        }
        if !decoded.feeds.contains(where: { $0.isOfficial }) {
            decoded.feeds.insert(officialFeed, at: 0)
        }
        return decoded
    }

    func save(to url: URL = EldenPluginPaths.pluginFeedsFile) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: url, options: .atomic)
    }

    mutating func addCustomFeed(name: String, url: String) -> Result<EldenPluginFeedSource, FeedError> {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmedURL),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host, !host.isEmpty else {
            return .failure(.invalidURL)
        }
        guard scheme == "https" else {
            return .failure(.httpsRequired)
        }
        if feeds.contains(where: { $0.url.caseInsensitiveCompare(trimmedURL) == .orderedSame }) {
            return .failure(.duplicateURL)
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = EldenPluginFeedSource(
            id: "custom.\(UUID().uuidString.prefix(8).lowercased())",
            name: cleanName.isEmpty ? host : String(cleanName.prefix(40)),
            url: trimmedURL,
            isOfficial: false,
            enabled: true
        )
        feeds.append(source)
        return .success(source)
    }

    mutating func removeCustomFeed(id: String) {
        feeds.removeAll { !$0.isOfficial && $0.id == id }
    }
}

struct EldenStoreCatalogItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let version: String
    let author: String?
    let description: String?
    let kind: String
    let slot: String?
    let downloadURL: String
    let mirrorURLs: [String]?
    let sha256: String?
    let previewURL: String?
    let capabilities: [String]?
    let minHostVersion: String?

    enum CodingKeys: String, CodingKey {
        case id, name, version, author, description, kind, slot, sha256, capabilities
        case downloadURL = "download_url"
        case mirrorURLs = "mirror_urls"
        case previewURL = "preview_url"
        case minHostVersion = "min_host_version"
    }

    var parsedKind: EldenPluginKind {
        EldenPluginKind(rawValue: kind) ?? .extensionPlugin
    }

    var parsedSlot: EldenPluginSlot? {
        guard let slot else { return nil }
        return EldenPluginSlot(rawValue: slot)
    }
}

struct EldenStoreCatalog: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let feedName: String
    let updatedAt: String?
    let items: [EldenStoreCatalogItem]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case feedName = "feed_name"
        case updatedAt = "updated_at"
        case items
    }
}

enum EldenPluginFeedURLResolver {
    static func feedURLs(_ feed: EldenPluginFeedSource) -> [URL] {
        let originals = candidateURLs(for: feed.url)
        guard feed.isOfficial, feed.url == EldenPluginFeedStore.officialFeedURL else { return originals }
        return [URL(string: "https://elden.0v0.live/api/v1/plugins/official")!] + originals
    }

    private static let githubMirrorPrefixes = [
        "https://gh-proxy.org/",
        "https://wget.la/",
    ]

    static func candidateURLs(for primary: String, mirrors: [String] = []) -> [URL] {
        var rawList = [primary] + mirrors
        if let comps = URLComponents(string: primary),
           let host = comps.host?.lowercased(),
           (host == "github.com" || host == "raw.githubusercontent.com") {
            for prefix in githubMirrorPrefixes {
                rawList.append(prefix + primary)
            }
        }
        var seen = Set<String>()
        var out: [URL] = []
        for raw in rawList {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let comps = URLComponents(string: trimmed),
                  comps.scheme?.lowercased() == "https",
                  let host = comps.host, !host.isEmpty,
                  let url = comps.url else {
                continue
            }
            if seen.insert(url.absoluteString).inserted {
                out.append(url)
            }
        }
        return out
    }
}

// MARK: - `.eldenpack` Installer & Archive Security Validator

enum EldenPackInstaller {
    struct InstallResult: Equatable, Sendable {
        let pluginId: String
        let kind: EldenPluginKind
        let slot: EldenPluginSlot?
        let installedURL: URL
        let digest: String
        let packSHA256: String
    }

    enum InstallError: Error, Equatable {
        case fileNotFound
        case sha256Mismatch(expected: String, actual: String)
        case invalidArchive(String)
        case zipSlipDetected(String)
        case archiveTooLarge
        case tooManyEntries
        case symlinkForbidden(String)
        case invalidManifest(String)
        case builtinNamespaceForbidden
        case unsafeResourcePath(String)
        case installFailed(String)
    }

    static let maxArchiveBytes = 34 * 1024 * 1024
    static let maxEntryCount = 256
    static let maxUncompressedBytes: UInt64 = 32 * 1024 * 1024

    private static func runTool(_ path: String, args: [String]) -> (status: Int32, stdout: String, stderr: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        do {
            try p.run()
        } catch {
            return (-1, "", error.localizedDescription)
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (
            p.terminationStatus,
            String(decoding: outData, as: UTF8.self),
            String(decoding: errData, as: UTF8.self)
        )
    }

    static func install(
        packURL: URL,
        destinationDir: URL = EldenPluginPaths.userPluginsDir,
        expectedSHA256: String? = nil,
        listing: EldenStoreCatalogItem? = nil
    ) -> Result<InstallResult, InstallError> {
        let fm = FileManager.default
        guard fm.fileExists(atPath: packURL.path) else {
            return .failure(.fileNotFound)
        }
        if let size = try? packURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maxArchiveBytes {
            return .failure(.archiveTooLarge)
        }
        guard let actualSHA = EldenPluginDiscovery.sha256Hex(ofFile: packURL) else {
            return .failure(.fileNotFound)
        }
        if let listing, listing.sha256?.lowercased() != actualSHA.lowercased() {
            return .failure(.sha256Mismatch(expected: listing.sha256 ?? "", actual: actualSHA))
        }
        if let expected = expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !expected.isEmpty,
           actualSHA.lowercased() != expected {
            return .failure(.sha256Mismatch(expected: expected, actual: actualSHA))
        }

        // 1. Inspect archive entry listing before extracting anything.
        let listRes = runTool("/usr/bin/zipinfo", args: ["-1", packURL.path])
        guard listRes.status == 0 else {
            return .failure(.invalidArchive(listRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        let entries = listRes.stdout
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
        guard entries.count <= maxEntryCount else {
            return .failure(.tooManyEntries)
        }
        for entry in entries {
            if entry.hasPrefix("/") || entry.contains("\\") {
                return .failure(.zipSlipDetected(entry))
            }
            let comps = entry.split(separator: "/", omittingEmptySubsequences: false)
            if comps.contains("..") {
                return .failure(.zipSlipDetected(entry))
            }
        }

        // 2. Check uncompressed total size and reject symlink entries before extraction.
        let totalRes = runTool("/usr/bin/zipinfo", args: ["-l", packURL.path])
        guard totalRes.status == 0 else {
            return .failure(.invalidArchive("zipinfo_list_failed"))
        }
        if let symRegex = try? NSRegularExpression(pattern: "^l[rwxstST-]{9}\\s+.*\\s(\\S+)$", options: [.anchorsMatchLines]) {
            let ns = totalRes.stdout as NSString
            if let m = symRegex.firstMatch(in: totalRes.stdout, range: NSRange(location: 0, length: ns.length)) {
                let name = ns.substring(with: m.range(at: 1))
                return .failure(.symlinkForbidden(name))
            }
        }
        if let regex = try? NSRegularExpression(pattern: "(\\d+)\\s+bytes\\s+uncompressed"),
           let m = regex.firstMatch(in: totalRes.stdout, range: NSRange(totalRes.stdout.startIndex..., in: totalRes.stdout)),
           let r = Range(m.range(at: 1), in: totalRes.stdout),
           let totalBytes = UInt64(totalRes.stdout[r]),
           totalBytes > maxUncompressedBytes {
            return .failure(.archiveTooLarge)
        }

        // 3. Extract into isolated temp directory.
        let staging = fm.temporaryDirectory.appendingPathComponent("eldenpack-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            return .failure(.installFailed(error.localizedDescription))
        }
        let unzipRes = runTool("/usr/bin/unzip", args: ["-qq", "-o", packURL.path, "-d", staging.path])
        guard unzipRes.status == 0 else {
            return .failure(.invalidArchive(unzipRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
        }

        // 4. Reject symlinks and special device/FIFO/socket nodes via lstat.
        if let enumerator = fm.enumerator(at: staging, includingPropertiesForKeys: nil, options: []) {
            for case let itemURL as URL in enumerator {
                var st = stat()
                guard Darwin.lstat(itemURL.path, &st) == 0 else {
                    return .failure(.invalidArchive("lstat_failed"))
                }
                let mode = st.st_mode & S_IFMT
                if mode == S_IFLNK {
                    let rel = itemURL.path.replacingOccurrences(of: staging.path + "/", with: "")
                    return .failure(.symlinkForbidden(rel))
                }
                if mode != S_IFREG && mode != S_IFDIR {
                    return .failure(.invalidArchive("special_file_forbidden"))
                }
            }
        }

        // 5. Resolve package root (`manifest.json` at root, or single non-hidden wrapper folder).
        let pkgRoot: URL
        if fm.fileExists(atPath: staging.appendingPathComponent("manifest.json").path) {
            pkgRoot = staging
        } else {
            let topItems = ((try? fm.contentsOfDirectory(
                at: staging,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []).filter { $0.lastPathComponent != "__MACOSX" }
            if topItems.count == 1 {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: topItems[0].path, isDirectory: &isDir),
                   isDir.boolValue,
                   fm.fileExists(atPath: topItems[0].appendingPathComponent("manifest.json").path) {
                    pkgRoot = topItems[0]
                } else {
                    return .failure(.invalidManifest("missing_manifest"))
                }
            } else {
                return .failure(.invalidManifest("missing_manifest"))
            }
        }

        // 6. Decode and validate manifest schema + namespace guard.
        let manifestURL = pkgRoot.appendingPathComponent("manifest.json")
        guard let manifestData = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(EldenPluginManifest.self, from: manifestData) else {
            return .failure(.invalidManifest("manifest_decode_failed"))
        }
        if case .failure(let err) = manifest.validateSchema() {
            return .failure(.invalidManifest(err.code))
        }
        if manifest.id.lowercased().hasPrefix(EldenPluginPaths.builtinNamespacePrefix) {
            return .failure(.builtinNamespaceForbidden)
        }

        if let issue = manifest.compatibilityIssue {
            return .failure(.invalidManifest(issue))
        }
        if let listing {
            guard listing.id == manifest.id, listing.version == manifest.version,
                  listing.kind == manifest.parsedKind.rawValue, listing.slot == manifest.slot,
                  Set(listing.capabilities ?? []) == Set(manifest.capabilities),
                  listing.minHostVersion == manifest.minHostVersion else {
                return .failure(.invalidManifest("包内身份、版本、插槽或权限与商店信息不符"))
            }
        }

        // 7. Validate all referenced files exist inside package root and are regular files.
        var digestFiles: [(relativePath: String, url: URL)] = []
        if manifest.parsedKind.executesCode {
            guard let relEntry = manifest.entrypoint,
                  let resolved = EldenPluginDiscovery.resolveSafeRelativePath(in: pkgRoot, relativePath: relEntry),
                  EldenPluginDiscovery.isRegularFile(resolved) else {
                return .failure(.unsafeResourcePath(manifest.entrypoint ?? ""))
            }
            digestFiles.append((relEntry, resolved))
        } else {
            guard let relPayload = manifest.payload,
                  let resolved = EldenPluginDiscovery.resolveSafeRelativePath(in: pkgRoot, relativePath: relPayload),
                  EldenPluginDiscovery.isRegularFile(resolved),
                  let pData = try? Data(contentsOf: resolved),
                  let object = (try? JSONSerialization.jsonObject(with: pData)) as? [String: Any],
                  object["id"] == nil || object["id"] as? String == manifest.id else {
                return .failure(.unsafeResourcePath(manifest.payload ?? ""))
            }
            digestFiles.append((relPayload, resolved))
        }
        if let relPreview = manifest.preview, !relPreview.isEmpty {
            guard let resolved = EldenPluginDiscovery.resolveSafeRelativePath(in: pkgRoot, relativePath: relPreview),
                  EldenPluginDiscovery.isRegularFile(resolved) else {
                return .failure(.unsafeResourcePath(relPreview))
            }
            digestFiles.append((relPreview, resolved))
        }
        for relAsset in manifest.assets ?? [] {
            guard let resolved = EldenPluginDiscovery.resolveSafeRelativePath(in: pkgRoot, relativePath: relAsset),
                  EldenPluginDiscovery.isRegularFile(resolved) else {
                return .failure(.unsafeResourcePath(relAsset))
            }
            digestFiles.append((relAsset, resolved))
        }

        let digest = EldenPluginDiscovery.packageDigest(in: pkgRoot, manifest: manifest, data: manifestData,
                                                        references: digestFiles)

        // 8. Atomically install into destinationDir/<manifest.id>.
        do {
            try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)
            let destURL = destinationDir.appendingPathComponent(manifest.id, isDirectory: true)
            let tmpDest = destinationDir.appendingPathComponent(".tmp-\(manifest.id)-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: tmpDest) }
            try fm.copyItem(at: pkgRoot, to: tmpDest)
            try withPluginLock(in: destinationDir) {
                if fm.fileExists(atPath: destURL.path) {
                    guard try destURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                        throw CocoaError(.fileWriteNoPermission)
                    }
                    let oldData = try Data(contentsOf: destURL.appendingPathComponent("manifest.json"))
                    let old = try JSONDecoder().decode(EldenPluginManifest.self, from: oldData)
                    guard old.id == manifest.id else { throw CocoaError(.fileWriteFileExists) }
                    if listing != nil && old.version.compare(manifest.version, options: .numeric) != .orderedAscending {
                        throw InstallError.invalidManifest("已安装相同或更高版本")
                    }
                    // macOS exchanges both names atomically. tmpDest then holds the old version.
                    guard renamex_np(tmpDest.path, destURL.path, UInt32(RENAME_SWAP)) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                } else {
                    try fm.moveItem(at: tmpDest, to: destURL)
                }
            }
            return .success(InstallResult(
                pluginId: manifest.id,
                kind: manifest.parsedKind,
                slot: manifest.parsedSlot,
                installedURL: destURL,
                digest: digest,
                packSHA256: actualSHA
            ))
        } catch let error as InstallError {
            return .failure(error)
        } catch {
            return .failure(.installFailed(error.localizedDescription))
        }
    }

    static func withPluginLock<T>(in directory: URL, _ body: () throws -> T) throws -> T {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return try body()
    }

    static func uninstall(
        _ plugin: EldenDiscoveredPlugin,
        directory: URL = EldenPluginPaths.userPluginsDir,
        trustURL: URL = EldenPluginPaths.trustStateFile,
        slotURL: URL = EldenPluginPaths.slotStateFile
    ) throws {
        let fm = FileManager.default
        let source = plugin.directoryURL.standardizedFileURL
        guard plugin.source == .user,
              source.deletingLastPathComponent().path == directory.standardizedFileURL.path,
              try source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
        else { throw CocoaError(.fileWriteNoPermission) }
        try withPluginLock(in: directory) {
            let manifest = try Data(contentsOf: source.appendingPathComponent("manifest.json"))
            guard try JSONDecoder().decode(EldenPluginManifest.self, from: manifest) == plugin.manifest else {
                throw CocoaError(.fileReadUnknown)
            }
            let decoder = JSONDecoder()
            let priorTrust = fm.fileExists(atPath: trustURL.path) ? try Data(contentsOf: trustURL) : nil
            let priorSlots = fm.fileExists(atPath: slotURL.path) ? try Data(contentsOf: slotURL) : nil
            var trust = try priorTrust.map { try decoder.decode(EldenPluginTrustStore.self, from: $0) } ?? EldenPluginTrustStore()
            var slots = try priorSlots.map { try decoder.decode(EldenSlotSelectionStore.self, from: $0) } ?? EldenSlotSelectionStore()
            let wasLockTheme = slots.activeSlots[EldenPluginSlot.lockscreenTheme.rawValue] == plugin.id
            trust.records.removeValue(forKey: plugin.id)
            slots.activeSlots = slots.activeSlots.filter { $0.value != plugin.id }
            slots.enabledLayouts.removeAll { $0 == plugin.id }
            slots.enabledWidgets.removeAll { $0 == plugin.id }
            slots.enabledMenubarWidgets.removeAll { $0 == plugin.id }
            if slots.lastFallbackNotice?.failedPluginId == plugin.id { slots.lastFallbackNotice = nil }
            let removed = directory.appendingPathComponent(".removed-" + UUID().uuidString)
            try fm.moveItem(at: source, to: removed)
            do {
                if priorTrust != nil { try trust.save(to: trustURL) }
                if priorSlots != nil { try slots.save(to: slotURL) }
                try fm.removeItem(at: removed)
            } catch {
                try fm.moveItem(at: removed, to: source)
                try priorTrust?.write(to: trustURL, options: .atomic)
                try priorSlots?.write(to: slotURL, options: .atomic)
                throw error
            }
            if wasLockTheme {
                let safe = slots.safeMode || EldenSlotSelectionStore.isSafeModeFlagPresent()
                EldenPluginDiscovery.syncSharedLockscreenTheme(plugin: nil, safeMode: safe)
            }
        }
    }
}

/// Pure, testable security gate for `input.insert_text`.
enum EldenPluginInputGate {
    struct GateError: Error, Equatable {
        let code: String
    }

    static let maxTextLength = 256

    static func sanitizeAndValidate(
        text: String,
        sessionOnConsole: Bool,
        screenLocked: Bool,
        secureEventInputEnabled: Bool,
        modifierKeysHeld: Bool = false
    ) -> Result<String, GateError> {
        guard sessionOnConsole && !screenLocked else {
            return .failure(GateError(code: "input_blocked_lockscreen"))
        }
        guard !secureEventInputEnabled else {
            return .failure(GateError(code: "input_blocked_secure_input"))
        }
        guard !modifierKeysHeld else {
            return .failure(GateError(code: "modifier_keys_held"))
        }
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(min(text.unicodeScalars.count, maxTextLength))
        for sc in text.unicodeScalars {
            // Strip ASCII control characters except tab and newline; reject C0/DEL control injection.
            if sc.value < 0x20 && sc.value != 0x09 && sc.value != 0x0A { continue }
            if sc.value == 0x7F { continue }
            scalars.append(sc)
            if scalars.count >= maxTextLength { break }
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
        guard !cleaned.isEmpty else {
            return .failure(GateError(code: "empty_text"))
        }
        return .success(cleaned)
    }
}

/// Pure, testable validation gate for `hardware.haptic`.
struct EldenPluginHapticRequest: Equatable, Sendable {
    let wave: String   // "light" | "medium" | "heavy"
    let motor: String  // "left" | "right" | "both"
    let gain: Int      // 0 = preset default, or 1...96
}

enum EldenPluginHapticGate {
    struct GateError: Error, Equatable {
        let code: String
    }

    static let allowedWaves: Set<String> = ["light", "medium", "heavy"]
    static let allowedMotors: Set<String> = ["left", "right", "both"]

    static func validate(wave: String?, motor: String?, gain: Int?) -> Result<EldenPluginHapticRequest, GateError> {
        let w = (wave ?? "light").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard allowedWaves.contains(w) else {
            return .failure(GateError(code: "invalid_haptic_wave"))
        }
        let m = (motor ?? "both").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard allowedMotors.contains(m) else {
            return .failure(GateError(code: "invalid_haptic_motor"))
        }
        let g = gain ?? 0
        guard g >= 0 && g <= 96 else {
            return .failure(GateError(code: "invalid_haptic_gain"))
        }
        return .success(EldenPluginHapticRequest(wave: w, motor: m, gain: g))
    }
}

// MARK: - Broker v2 Observation Models & Security Gates

struct EldenFocusObservation: Codable, Equatable, Sendable {
    let inTextField: Bool
    let secureInput: Bool
    let appBundleId: String?
    let rectX: Double?
    let rectY: Double?
    let rectW: Double?
    let rectH: Double?

    enum CodingKeys: String, CodingKey {
        case inTextField = "in_text_field"
        case secureInput = "secure_input"
        case appBundleId = "app_bundle_id"
        case rectX = "rect_x"
        case rectY = "rect_y"
        case rectW = "rect_w"
        case rectH = "rect_h"
    }

    func toDictionary() -> [String: Any] {
        var out: [String: Any] = [
            "in_text_field": inTextField,
            "secure_input": secureInput,
        ]
        if let appBundleId { out["app_bundle_id"] = appBundleId }
        if let rectX { out["rect_x"] = rectX }
        if let rectY { out["rect_y"] = rectY }
        if let rectW { out["rect_w"] = rectW }
        if let rectH { out["rect_h"] = rectH }
        return out
    }
}

struct EldenDisplayInfo: Codable, Equatable, Sendable {
    let displayId: UInt32
    let width: Int
    let height: Int
    let scale: Double
    let rotationDeg: Int
    let isBuiltin: Bool
    let isMain: Bool

    enum CodingKeys: String, CodingKey {
        case displayId = "display_id"
        case width, height, scale
        case rotationDeg = "rotation_deg"
        case isBuiltin = "is_builtin"
        case isMain = "is_main"
    }

    func toDictionary() -> [String: Any] {
        [
            "display_id": Int(displayId),
            "width": width,
            "height": height,
            "scale": scale,
            "rotation_deg": rotationDeg,
            "is_builtin": isBuiltin,
            "is_main": isMain,
        ]
    }
}

struct EldenDisplayObservation: Codable, Equatable, Sendable {
    let displays: [EldenDisplayInfo]

    func toDictionary() -> [String: Any] {
        ["displays": displays.map { $0.toDictionary() }]
    }
}

struct EldenPluginKeyEventRequest: Equatable, Sendable {
    let keyCode: UInt16
    let eventType: String   // "down" | "up" | "tap"
    let modifiers: [String] // subset of ["shift","control","option","command","fn","caps"]
    let unicode: String?
}

enum EldenPluginKeyEventGate {
    struct GateError: Error, Equatable {
        let code: String
    }

    static let allowedEventTypes: Set<String> = ["down", "up", "tap"]
    static let allowedModifiers: Set<String> = ["shift", "control", "option", "command", "fn", "caps"]
    static let maxUnicodeScalars = 16

    static func validate(
        keyCode: Int?,
        eventType: String?,
        modifiers: [String]?,
        unicode: String?,
        sessionOnConsole: Bool,
        screenLocked: Bool,
        isActiveKeyboardSlot: Bool,
        secureEventInputEnabled: Bool,
        focusIsSecureField: Bool,
        secureFieldExplicitlyApproved: Bool
    ) -> Result<EldenPluginKeyEventRequest, GateError> {
        guard sessionOnConsole && !screenLocked else {
            return .failure(GateError(code: "input_blocked_lockscreen"))
        }
        guard isActiveKeyboardSlot else {
            return .failure(GateError(code: "slot_not_active:slot.keyboard"))
        }
        if (secureEventInputEnabled || focusIsSecureField) && !secureFieldExplicitlyApproved {
            return .failure(GateError(code: "input_blocked_secure_input_fallback"))
        }
        guard let code = keyCode, (0...127).contains(code) else {
            return .failure(GateError(code: "invalid_key_code"))
        }
        let type = (eventType ?? "tap").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard allowedEventTypes.contains(type) else {
            return .failure(GateError(code: "invalid_key_event_type"))
        }
        var cleanMods: [String] = []
        var seen = Set<String>()
        for raw in modifiers ?? [] {
            let m = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard allowedModifiers.contains(m) else {
                return .failure(GateError(code: "invalid_modifiers"))
            }
            if seen.insert(m).inserted {
                cleanMods.append(m)
            }
        }
        let cleanUnicode: String?
        if let rawUni = unicode {
            var scalars: [UnicodeScalar] = []
            scalars.reserveCapacity(min(rawUni.unicodeScalars.count, maxUnicodeScalars))
            for sc in rawUni.unicodeScalars {
                if sc.value < 0x20 && sc.value != 0x09 && sc.value != 0x0A { continue }
                if sc.value == 0x7F { continue }
                scalars.append(sc)
                if scalars.count >= maxUnicodeScalars { break }
            }
            let s = String(String.UnicodeScalarView(scalars))
            cleanUnicode = s.isEmpty ? nil : s
        } else {
            cleanUnicode = nil
        }
        return .success(EldenPluginKeyEventRequest(
            keyCode: UInt16(code),
            eventType: type,
            modifiers: cleanMods,
            unicode: cleanUnicode
        ))
    }
}

struct EldenPluginPointerEventRequest: Equatable, Sendable {
    let kind: String
    let dx: Double
    let dy: Double
    let x: Double?
    let y: Double?
    let scrollDx: Double
    let scrollDy: Double
    let displayId: UInt32?
    let gesture: String?
}

enum EldenPluginPointerEventGate {
    struct GateError: Error, Equatable {
        let code: String
    }

    static let allowedKinds: Set<String> = [
        "move_rel", "move_abs", "left_down", "left_up",
        "right_down", "right_up", "click", "double_click",
        "scroll", "gesture",
    ]
    static let allowedGestures: Set<String> = [
        "pinch_in", "pinch_out", "swipe_left", "swipe_right",
        "swipe_up", "swipe_down", "mission_control", "app_expose",
    ]

    private static func finiteClamped(_ v: Double, min minV: Double, max maxV: Double) -> Double? {
        guard v.isFinite else { return nil }
        return Swift.min(maxV, Swift.max(minV, v))
    }

    static func validate(
        kind: String?,
        dx: Double?,
        dy: Double?,
        x: Double?,
        y: Double?,
        scrollDx: Double?,
        scrollDy: Double?,
        displayId: UInt32?,
        gesture: String?,
        sessionOnConsole: Bool,
        screenLocked: Bool,
        isActiveTrackpadSlot: Bool
    ) -> Result<EldenPluginPointerEventRequest, GateError> {
        guard sessionOnConsole && !screenLocked else {
            return .failure(GateError(code: "pointer_blocked_lockscreen"))
        }
        guard isActiveTrackpadSlot else {
            return .failure(GateError(code: "slot_not_active:slot.trackpad"))
        }
        let k = (kind ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard allowedKinds.contains(k) else {
            return .failure(GateError(code: "invalid_pointer_kind"))
        }
        guard let cdx = finiteClamped(dx ?? 0, min: -4000, max: 4000),
              let cdy = finiteClamped(dy ?? 0, min: -4000, max: 4000),
              let csdx = finiteClamped(scrollDx ?? 0, min: -500, max: 500),
              let csdy = finiteClamped(scrollDy ?? 0, min: -500, max: 500) else {
            return .failure(GateError(code: "invalid_pointer_coordinate"))
        }
        if let vx = x, !vx.isFinite {
            return .failure(GateError(code: "invalid_pointer_coordinate"))
        }
        if let vy = y, !vy.isFinite {
            return .failure(GateError(code: "invalid_pointer_coordinate"))
        }
        if k == "move_abs" && (x == nil || y == nil) {
            return .failure(GateError(code: "invalid_pointer_coordinate"))
        }
        var cleanGesture: String? = nil
        if k == "gesture" {
            let g = (gesture ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard allowedGestures.contains(g) else {
                return .failure(GateError(code: "invalid_gesture"))
            }
            cleanGesture = g
        }
        return .success(EldenPluginPointerEventRequest(
            kind: k,
            dx: cdx,
            dy: cdy,
            x: x,
            y: y,
            scrollDx: csdx,
            scrollDy: csdy,
            displayId: displayId,
            gesture: cleanGesture
        ))
    }
}

/// Pure, testable strict-allowlist security gate for `system.control`.
enum EldenPluginSystemControlRequest: Equatable, Sendable {
    case torchSet(level: Int)             // 0...3 (off / 80mA / 220mA / 450mA)
    case refreshSet(mode: String)         // "auto" | "60" | "90" | "120" | "144" | "165"
    case performanceSet(profile: String)  // "eco" | "balanced" | "performance" | "savage"
    case keyboardToggle
    case keyboardShow
    case keyboardHide
    case trackpadToggle
    case rotationLock(locked: Bool)
    // Protocol v2 extensions
    case brightnessSet(level: Double)     // 0.0...1.0
    case volumeSet(level: Double)         // 0.0...1.0
    case volumeMute(muted: Bool)
    case wifiLowLatencySet(mode: String)  // "auto" | "on" | "off"
    case sleepSaveSet(enabled: Bool)
    case screenLock
    case systemSleep
    case bootSwitchPrompt
}

enum EldenPluginSystemControlGate {
    struct GateError: Error, Equatable {
        let code: String
    }

    static let allowedRefreshModes: Set<String> = ["auto", "60", "90", "120", "144", "165"]
    static let allowedProfiles: Set<String> = ["eco", "balanced", "performance", "savage"]
    static let allowedWifiModes: Set<String> = ["auto", "on", "off"]

    private static func numericDouble(_ value: Any?) -> Double? {
        guard let v = value else { return nil }
        // Guard against Bool bridging to NSNumber (0/1).
        if v is Bool { return nil }
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let n = v as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            return n.doubleValue
        }
        return nil
    }

    static func validate(
        action: String,
        value: Any?,
        sessionOnConsole: Bool,
        screenLocked: Bool
    ) -> Result<EldenPluginSystemControlRequest, GateError> {
        guard sessionOnConsole && !screenLocked else {
            return .failure(GateError(code: "control_blocked_lockscreen"))
        }
        switch action.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "torch.set":
            guard let level = value as? Int, (0...3).contains(level) else {
                return .failure(GateError(code: "invalid_torch_level"))
            }
            return .success(.torchSet(level: level))
        case "refresh.set":
            guard let mode = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  allowedRefreshModes.contains(mode) else {
                return .failure(GateError(code: "invalid_refresh_mode"))
            }
            return .success(.refreshSet(mode: mode))
        case "performance.set":
            guard let profile = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  allowedProfiles.contains(profile) else {
                return .failure(GateError(code: "invalid_performance_profile"))
            }
            return .success(.performanceSet(profile: profile))
        case "keyboard.toggle":
            return .success(.keyboardToggle)
        case "keyboard.show":
            return .success(.keyboardShow)
        case "keyboard.hide":
            return .success(.keyboardHide)
        case "trackpad.toggle":
            return .success(.trackpadToggle)
        case "rotation.lock":
            guard let locked = value as? Bool else {
                return .failure(GateError(code: "invalid_rotation_lock"))
            }
            return .success(.rotationLock(locked: locked))
        case "brightness.set":
            guard let level = numericDouble(value), level.isFinite, level >= 0.0, level <= 1.0 else {
                return .failure(GateError(code: "invalid_brightness"))
            }
            return .success(.brightnessSet(level: level))
        case "volume.set":
            guard let level = numericDouble(value), level.isFinite, level >= 0.0, level <= 1.0 else {
                return .failure(GateError(code: "invalid_volume"))
            }
            return .success(.volumeSet(level: level))
        case "volume.mute":
            guard let muted = value as? Bool else {
                return .failure(GateError(code: "invalid_volume_mute"))
            }
            return .success(.volumeMute(muted: muted))
        case "wifi_low_latency.set":
            guard let mode = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  allowedWifiModes.contains(mode) else {
                return .failure(GateError(code: "invalid_wifi_low_latency_mode"))
            }
            return .success(.wifiLowLatencySet(mode: mode))
        case "sleep_save.set":
            guard let enabled = value as? Bool else {
                return .failure(GateError(code: "invalid_sleep_save"))
            }
            return .success(.sleepSaveSet(enabled: enabled))
        case "screen.lock":
            return .success(.screenLock)
        case "system.sleep":
            return .success(.systemSleep)
        case "boot.switch_prompt":
            return .success(.bootSwitchPrompt)
        default:
            return .failure(GateError(code: "unsupported_control_action"))
        }
    }
}

// MARK: - Protocol v2.1 Models & Security Gates

struct EldenPluginMenubarItem: Codable, Equatable, Sendable {
    let id: String
    let text: String
    let symbol: String?
    let tooltip: String?
    let actionId: String?

    enum CodingKeys: String, CodingKey {
        case id, text, symbol, tooltip
        case actionId = "action_id"
    }

    var sanitizedText: String {
        let cleaned = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.count <= 24 ? cleaned : String(cleaned.prefix(24))
    }

    var sanitizedSymbol: String? {
        guard let s = symbol?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        guard s.count <= 64,
              s.unicodeScalars.allSatisfy({ ($0.value >= 0x30 && $0.value <= 0x39) || ($0.value >= 0x41 && $0.value <= 0x5A) || ($0.value >= 0x61 && $0.value <= 0x7A) || $0.value == 0x2E || $0.value == 0x5F }) else {
            return nil
        }
        return s
    }
}

struct EldenPluginDiagnosticCheck: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let status: String // "pass" | "warn" | "fail" | "info"
    let detail: String

    var normalizedStatus: String {
        switch status.lowercased() {
        case "pass", "warn", "fail", "info": return status.lowercased()
        default: return "info"
        }
    }
}

struct EldenPluginImeCandidate: Codable, Equatable, Sendable {
    let text: String
    let consumed: Int
    let comment: String?
}

enum EldenPluginHapticsGate {
    static let allowedPresets: Set<String> = ["click", "tick", "confirm", "warn"]

    static func validate(preset: String?) -> String? {
        let norm = (preset ?? "click").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allowedPresets.contains(norm) ? norm : nil
    }
}

enum EldenPluginImeGate {
    static let maxRawLength = 48
    static let maxCandidates = 32
    static let maxCandidateTextLength = 32

    static func validateRequest(raw: String, isSecureField: Bool) -> Bool {
        guard !isSecureField else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxRawLength else { return false }
        return true
    }

    static func sanitizeCandidates(_ rawList: [EldenPluginImeCandidate], rawLength: Int) -> [EldenPluginImeCandidate] {
        var out: [EldenPluginImeCandidate] = []
        out.reserveCapacity(min(rawList.count, maxCandidates))
        let capLen = max(1, min(rawLength, maxRawLength))
        for item in rawList {
            let text = item.text
                .replacingOccurrences(of: "\n", with: "")
                .replacingOccurrences(of: "\r", with: "")
            guard !text.isEmpty, text.count <= maxCandidateTextLength else { continue }
            let consumed = max(1, min(item.consumed, capLen))
            let comment = item.comment.map { String($0.prefix(24)) }
            out.append(EldenPluginImeCandidate(text: text, consumed: consumed, comment: comment))
            if out.count >= maxCandidates { break }
        }
        return out
    }
}
