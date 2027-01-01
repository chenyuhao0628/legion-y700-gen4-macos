// SPDX-License-Identifier: BSD-2-Clause-Patent
// Core data models, permission evaluation rules, and System Settings routing for EldenToolbox.app.
import Foundation

enum ToolboxSection: String, CaseIterable, Identifiable {
    case overview
    case permissions
    case plugins
    case tools
    case diagnostics
    case hardware

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "总览与引导"
        case .permissions: return "权限与授权"
        case .plugins: return "插件管理"
        case .tools: return "组件与自启"
        case .diagnostics: return "系统与排障"
        case .hardware: return "我的设备"
        }
    }

    var symbol: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .permissions: return "checkmark.shield"
        case .plugins: return "puzzlepiece.extension"
        case .tools: return "shippingbox"
        case .diagnostics: return "wrench.and.screwdriver"
        case .hardware: return "ipad"
        }
    }
}

enum ToolCode: String, CaseIterable, Identifiable {
    case toolbox
    case status
    case keyboard
    case unlock
    case powerkey
    case ota
    case haptics

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .toolbox: return "Elden 工具箱"
        case .status: return "EldenStatus 状态中心"
        case .keyboard: return "EldenKeyboard 悬浮键盘"
        case .unlock: return "EldenUnlock 触控锁屏"
        case .powerkey: return "电源键息屏锁屏桥接"
        case .ota: return "机内 OTA 更新工具"
        case .haptics: return "线性马达震动 CLI"
        }
    }

    var tierBadge: String {
        switch self {
        case .toolbox, .keyboard: return "应用级"
        case .status: return "应用 + 系统级"
        case .powerkey, .ota, .haptics: return "系统级"
        case .unlock: return "强系统级"
        }
    }

    var summary: String {
        switch self {
        case .toolbox: return "统一管理配套组件、权限检测、未授权一键跳转与系统排障。"
        case .status: return "菜单栏控制中心（60–165 Hz 刷新率、80% 限充、手电筒、旋转锁、触控板与刷新率守护）。"
        case .keyboard: return "8.8 寸屏专用 6 行液态玻璃悬浮软键盘（内核虚拟 HID + 拼音输入 + 聚焦自动弹出）。"
        case .unlock: return "液态玻璃 PIN / 手势 / 离线人脸锁屏插件，并支持 sudo 与管理员弹窗快捷验证。"
        case .powerkey: return "保障电源键短按先切触控锁屏再休眠，以及自动息屏唤醒后的原生锁屏救援。"
        case .ota: return "免 9008 机内原子级更新 BOOT.BIN / UEFI，并在启动失败时自动回滚 BOOT.PREV.BIN。"
        case .haptics: return "双 AW86937 线性马达免 sudo 震动反馈命令行工具。"
        }
    }

    var symbol: String {
        switch self {
        case .toolbox: return "square.grid.2x2.fill"
        case .status: return "menubar.rectangle"
        case .keyboard: return "keyboard"
        case .unlock: return "lock.ipad"
        case .powerkey: return "power"
        case .ota: return "arrow.down.circle"
        case .haptics: return "waveform.path"
        }
    }

    var appPath: String? {
        switch self {
        case .toolbox: return "/Applications/EldenToolbox.app"
        case .status: return "/Applications/EldenStatus.app"
        case .keyboard: return "/Applications/EldenKeyboard.app"
        case .unlock: return "/Applications/EldenUnlock.app"
        default: return nil
        }
    }

    var supportsUserAutostart: Bool {
        self == .status || self == .keyboard
    }

    var userAgentLabel: String? {
        switch self {
        case .status: return "org.elden.EldenStatus"
        case .keyboard: return "org.elden.EldenKeyboard"
        default: return nil
        }
    }
}

enum SystemDaemon: String, CaseIterable, Sendable {
    case refresh = "org.elden.refreshd"
    case npu = "org.elden.npud"
    case powerKey = "org.elden.powerkey-sleep"
    case unlock = "org.elden.unlockd"

    var installerItem: String {
        switch self {
        case .refresh: return "refreshd"
        case .npu: return "npud"
        case .powerKey: return "powerkey"
        case .unlock: return "unlock"
        }
    }

    var displayName: String {
        switch self {
        case .refresh: return "刷新率"
        case .npu: return "NPU"
        case .powerKey: return "电源键"
        case .unlock: return "解锁"
        }
    }

    var program: String {
        switch self {
        case .refresh: return "/usr/local/bin/elden-refreshd"
        case .npu: return "/usr/local/bin/elden-npud"
        case .powerKey: return "/usr/local/libexec/elden-powerkey-sleep"
        case .unlock: return "/Library/Application Support/org.elden.EldenUnlock/elden-unlockd"
        }
    }

    enum Health: String, Sendable {
        case running = "运行中"
        case disabled = "已停用"
        case unregistered = "缺少启动配置"
        case unloaded = "未加载"
        case stopped = "已加载，未运行"
        case wrongProgram = "加载路径过期"
        case noReply = "服务无响应"

        var needsRepair: Bool { self != .running && self != .disabled }
    }

    func health(overrides: String, status: Int32, output: String, plistExists: Bool, optedOut: Bool) -> Health {
        if optedOut && !plistExists || ToolboxScanner.agentDisabled(rawValue, overrides: overrides) {
            return .disabled
        }
        guard plistExists else { return .unregistered }
        guard status == 0 else { return .unloaded }
        let fields = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard fields.first(where: { $0.hasPrefix("program = ") }) == "program = \(program)" else {
            return .wrongProgram
        }
        return fields.first(where: { $0.hasPrefix("state = ") }) == "state = running" ? .running : .stopped
    }
}

struct ToolRecord: Identifiable, Sendable {
    var id: String { code.rawValue }
    let code: ToolCode
    var installed: Bool
    let running: Bool
    let autostartEnabled: Bool
    var detail: String
    let primaryPath: String
    let extras: [String]
    var needsRepair = false
    var catalog: ComponentCatalog?
    var autostartManagedByHost = false
    var services: [SystemDaemon: SystemDaemon.Health] = [:]
    var bootAgentMissing = false
    var bootAgentDisabled = false

    var requiresRepair: Bool {
        needsRepair || bootAgentMissing || services.values.contains(where: \.needsRepair)
    }

    var verificationError: String? {
        if !installed || needsRepair { return "\(code.displayName) 文件仍不完整。" }
        if bootAgentMissing { return "启动健康检查尚未注册。" }
        let failures = SystemDaemon.allCases.compactMap { service -> String? in
            guard let health = services[service], health.needsRepair else { return nil }
            return "\(service.displayName)服务\(health.rawValue)"
        }
        guard !failures.isEmpty else { return nil }
        return "文件已安装，" + failures.joined(separator: "、") + "。请在「登录项与扩展」允许后台运行后重试。"
    }
}

enum PermissionStatus: String, Sendable, Equatable {
    case missing        // Required / active feature blocked -> needs user action
    case needsSetup     // Installed component not yet configured/enabled (e.g. AuthDB off)
    case optional       // Optional enhancement not enabled yet
    case unknown        // Binary too old or could not confirm; provide settings jump
    case granted        // Authorized & active
    case notInstalled   // Owning tool is not installed

    var sortRank: Int {
        switch self {
        case .missing: return 0
        case .needsSetup: return 1
        case .unknown: return 2
        case .optional: return 3
        case .granted: return 4
        case .notInstalled: return 5
        }
    }

    var needsAttention: Bool {
        self == .missing || self == .needsSetup || self == .unknown
    }

    var badgeText: String {
        switch self {
        case .missing: return "未授权"
        case .needsSetup: return "未启用"
        case .optional: return "可选"
        case .unknown: return "待确认"
        case .granted: return "已授权"
        case .notInstalled: return "未安装"
        }
    }
}

enum PermissionCategory: String, CaseIterable, Sendable {
    case privacy = "macOS 系统隐私与后台权限"
    case systemFeature = "系统级接管与功能授权"
}

enum SettingsTarget: Equatable, Sendable {
    case accessibility
    case inputMonitoring
    case automation
    case camera
    case loginItems
    case unlockApp
    case keyboardRequestAccessibility
    case toolsPage
    case enableDaemon(SystemDaemon)

    var systemSettingsURLString: String? {
        switch self {
        case .accessibility, .keyboardRequestAccessibility:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .inputMonitoring:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        case .automation:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
        case .camera:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
        case .loginItems:
            return "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
        case .unlockApp, .toolsPage, .enableDaemon:
            return nil
        }
    }

    var actionLabel: String {
        switch self {
        case .accessibility, .keyboardRequestAccessibility: return "去授权"
        case .inputMonitoring: return "去授权"
        case .automation: return "去授权"
        case .camera: return "去授权"
        case .loginItems: return "去开启"
        case .unlockApp: return "去设置"
        case .toolsPage: return "去修复"
        case .enableDaemon: return "开启服务"
        }
    }
}

struct PermissionItem: Identifiable, Sendable {
    let id: String
    let category: PermissionCategory
    let toolName: String
    let title: String
    let status: PermissionStatus
    let required: Bool
    let impact: String
    let howToFix: String
    let target: SettingsTarget
    let revealPath: String?
    let tccResetService: String?
    let tccResetBundleId: String?

    init(
        id: String,
        category: PermissionCategory,
        toolName: String,
        title: String,
        status: PermissionStatus,
        required: Bool,
        impact: String,
        howToFix: String,
        target: SettingsTarget,
        revealPath: String?,
        tccResetService: String? = nil,
        tccResetBundleId: String? = nil
    ) {
        self.id = id
        self.category = category
        self.toolName = toolName
        self.title = title
        self.status = status
        self.required = required
        self.impact = impact
        self.howToFix = howToFix
        self.target = target
        self.revealPath = revealPath
        self.tccResetService = tccResetService
        self.tccResetBundleId = tccResetBundleId
    }
}

struct AppPermissionProbe: Decodable, Sendable {
    let bundleId: String
    let axTrusted: Bool?
    let postEvent: Bool?
    let listenEvent: Bool?
    let automation: String?
}

struct UnlockDaemonSnapshot: Decodable, Sendable {
    let ok: Bool?
    let authdbEnabled: Bool?
    let autoLoginEnabled: Bool?
    let vaultPresent: Bool?
    let vaultCorrupt: Bool?
    let pinEnabled: Bool?
    let patternEnabled: Bool?
    let faceAvailable: Bool?
    let faceEnrolled: Bool?
    let faceReady: Bool?
    let username: String?
}

enum DeviceIdentityStatus: String, Sendable, Equatable {
    case present
    case missing
    case notApplicable
}

enum DeviceIdentityInspector {
    /// Inspect `ioreg -rd1 -c IOPlatformExpertDevice` output without root privileges.
    /// DarwinLoader only publishes serial-number and mlb-serial-number when EFI/DARWIN/IDENTITY.BIN is valid.
    static func evaluate(espLeaseReady: Bool, platformExpertOutput: String) -> DeviceIdentityStatus {
        guard espLeaseReady else { return .notApplicable }
        let serialPattern = #""IOPlatformSerialNumber"\s*=\s*"([^"]+)""#
        guard let serialRange = platformExpertOutput.range(of: serialPattern, options: .regularExpression) else {
            return .missing
        }
        let matched = String(platformExpertOutput[serialRange])
        guard let eqIdx = matched.firstIndex(of: "="),
              let firstQuote = matched[eqIdx...].firstIndex(of: "\""),
              let lastQuote = matched.lastIndex(of: "\""),
              lastQuote > firstQuote else {
            return .missing
        }
        let serial = String(matched[matched.index(after: firstQuote)..<lastQuote])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if serial.count < 8 || serial.caseInsensitiveCompare("Unavailable") == .orderedSame {
            return .missing
        }

        let mlbPattern = #""mlb-serial-number"\s*=\s*<[^>]+>"#
        guard platformExpertOutput.range(of: mlbPattern, options: .regularExpression) != nil else {
            return .missing
        }
        return .present
    }
}

enum CenterInstallIssue: Equatable, Sendable {
    case runningOutsideApplications(path: String)
    case manuallyDraggedNotRootOwned
    case factoryPreinstalledUninitialized
}

struct SystemHealthSnapshot: Sendable {
    let macOSVersion: String
    let sipSummary: String
    let powerkeyDeferMs: Int
    let rotationDegrees: Int?
    let rotationLocked: Bool?
    let espLeaseReady: Bool
    let toolkitScriptPath: String?
    let blackboxScriptPath: String?
    let restoreAuthDbPath: String?
    var powerkeyProtocol = 0
    var secureTokenStatus: String?
    var deviceIdentity: DeviceIdentityStatus = .notApplicable
    var identityAutoHealedPendingReboot: Bool = false
    var ensureIdentityOtaPath: String? = nil
    var runningBundlePath: String = "/Applications/EldenCenter.app"
    var centerInstallIssue: CenterInstallIssue? = nil
    var initializeCenter = false

    var powerkeyStatus: String {
        if powerkeyProtocol != 2 {
            return espLeaseReady ? "需更新系统并重启" : "未检测到支持的驱动"
        }
        return powerkeyDeferMs > 0 ? "已就绪" : "电源键服务未启用"
    }
}

struct LegacyResidueInfo: Sendable, Equatable {
    var hostedByStatus: Bool = false
    var unifiedCenterInstalled: Bool = false
    var legacyStatusApp: Bool = false
    var legacyStatusAgent: Bool = false
    var legacyToolboxApp: Bool = false
    var legacyUnlockApp: Bool = false
    var legacyKeyboardApp: Bool = false
    var legacyKeyboardAgent: Bool = false
    var legacyKeyboardRunning: Bool = false
    var legacyPadApp: Bool = false
    var legacyErhaiApps: [String] = []

    var hasLegacyResidue: Bool {
        if unifiedCenterInstalled {
            return legacyStatusApp || legacyStatusAgent || legacyToolboxApp || legacyUnlockApp ||
                legacyKeyboardApp || legacyKeyboardAgent || legacyKeyboardRunning ||
                legacyPadApp || !legacyErhaiApps.isEmpty
        }
        return hostedByStatus && (legacyKeyboardApp || legacyKeyboardAgent || legacyKeyboardRunning || legacyPadApp || !legacyErhaiApps.isEmpty)
    }

    var primaryHostName: String {
        unifiedCenterInstalled ? "EldenCenter" : "EldenStatus"
    }

    var residueItems: [String] {
        var items: [String] = []
        if unifiedCenterInstalled {
            if legacyStatusApp { items.append("旧版 EldenStatus.app") }
            if legacyStatusAgent { items.append("旧状态栏自启项") }
            if legacyToolboxApp { items.append("独立版 EldenToolbox.app") }
            if legacyUnlockApp { items.append("独立版 EldenUnlock.app") }
        }
        if legacyKeyboardApp { items.append("独立版 EldenKeyboard.app") }
        if legacyKeyboardAgent { items.append("旧键盘开机自启项") }
        if legacyKeyboardRunning { items.append("后台运行中的旧键盘进程") }
        if legacyPadApp { items.append("独立版/旧嵌套 EldenPad.app") }
        items.append(contentsOf: legacyErhaiApps)
        return items
    }
}

struct LegacyCleanupResult: Sendable, Equatable {
    let ok: Bool
    let cleanedItems: [String]
    let manualTccRemovals: [String]
    let message: String
}

struct ToolboxSnapshot: Sendable {
    let scannedAt: Date
    let tools: [ToolRecord]
    let permissions: [PermissionItem]
    let unlockStatus: UnlockDaemonSnapshot?
    let system: SystemHealthSnapshot
    var legacyResidue: LegacyResidueInfo = LegacyResidueInfo()

    var installedCount: Int { tools.filter(\.installed).count }
    var runningCount: Int { tools.filter(\.running).count }

    func verificationError(for changed: [ToolRecord], uninstall: Bool = false, target: ComponentCatalog? = nil) -> String? {
        var codes = Set(changed.map(\.code))
        if legacyResidue.unifiedCenterInstalled && !uninstall && !codes.isDisjoint(with: [.toolbox, .keyboard]) {
            codes.insert(.status)
        }
        for tool in tools where codes.contains(tool.code) {
            if uninstall {
                if tool.installed { return "\(tool.code.displayName) 仍在系统中。" }
                continue
            }
            if let error = tool.verificationError { return error }
            if let target, target.status(for: tool).action != nil {
                return "\(tool.code.displayName) 的版本仍未对齐，请刷新后重试。"
            }
        }
        return nil
    }

    var actionRequiredPermissions: [PermissionItem] {
        permissions.filter { $0.status.needsAttention }.sorted(by: PermissionEvaluator.sortOrder)
    }

    var unauthorizedOrOptionalPermissions: [PermissionItem] {
        permissions.filter { $0.status != .granted && $0.status != .notInstalled }
            .sorted(by: PermissionEvaluator.sortOrder)
    }

    var allPermissionsSorted: [PermissionItem] {
        permissions.sorted(by: PermissionEvaluator.sortOrder)
    }
}

struct PermissionEvaluationInput: Sendable {
    var centerAppInstalled: Bool = false
    var keyboardInstalled: Bool = false
    var keyboardHostedByStatus: Bool = false
    var keyboardProbe: AppPermissionProbe?
    var statusInstalled: Bool = false
    var statusProbe: AppPermissionProbe?
    var padInstalled: Bool = false
    var padHostedByStatus: Bool = false
    var padProbe: AppPermissionProbe?
    var unlockInstalled: Bool = false
    var unlockPluginInstalled: Bool = false
    var unlockDaemonRunning: Bool = false
    var unlockDaemonPlistExists: Bool = true
    var unlockDaemonDisabled: Bool = false
    var unlockStatus: UnlockDaemonSnapshot?
    var sudoPamEnabled: Bool = false
    var adminBundleInstalled: Bool = false
    var adminAnyActive: Bool = false
    var faceComponentInstalled: Bool = false
    var btmStalledLabels: [String] = []
    var missingDaemonPlistLabels: [String] = []
    var disabledDaemonLabels: [String] = []
}

enum PermissionEvaluator {
    static func parseProbeJSON(_ text: String) -> AppPermissionProbe? {
        for rawLine in text.split(separator: "\n").reversed() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("{"), line.hasSuffix("}"),
                  let data = line.data(using: .utf8),
                  let probe = try? JSONDecoder().decode(AppPermissionProbe.self, from: data) else {
                continue
            }
            return probe
        }
        return nil
    }

    static func sortOrder(_ lhs: PermissionItem, _ rhs: PermissionItem) -> Bool {
        if lhs.status.sortRank != rhs.status.sortRank {
            return lhs.status.sortRank < rhs.status.sortRank
        }
        if lhs.required != rhs.required {
            return lhs.required && !rhs.required
        }
        return lhs.id < rhs.id
    }

    static func evaluate(_ input: PermissionEvaluationInput) -> [PermissionItem] {
        var items: [PermissionItem] = []

        let hostAppName = input.centerAppInstalled ? "EldenCenter" : "EldenStatus"
        let hostAppPath = input.centerAppInstalled ? "/Applications/EldenCenter.app" : "/Applications/EldenStatus.app"
        let hostBundleId = input.centerAppInstalled ? "org.elden.EldenCenter" : "org.elden.EldenStatus"
        let hostToolTitle = input.centerAppInstalled ? "EldenCenter（统一主应用）" : "状态中心（统一宿主）"

        // 0. Unified Microkernel Host Accessibility (when EldenCenter or EldenStatus hosts pad/keyboard workers)
        if input.statusInstalled && (input.padHostedByStatus || input.keyboardHostedByStatus) {
            var hostedNames: [String] = []
            if input.keyboardHostedByStatus { hostedNames.append("悬浮键盘") }
            if input.padHostedByStatus { hostedNames.append("触控板") }
            if input.centerAppInstalled { hostedNames.append("全部插件") }
            let impactText = "一次授权即可驱动状态栏、" + hostedNames.joined(separator: "与")
            if let p = input.statusProbe, let ax = p.axTrusted, let post = p.postEvent {
                items.append(PermissionItem(
                    id: "status_accessibility",
                    category: .privacy,
                    toolName: hostToolTitle,
                    title: "系统与App保护覆盖",
                    status: (ax && post) ? .granted : .missing,
                    required: true,
                    impact: impactText,
                    howToFix: "隐私与安全性 → 系统与App保护覆盖（仅需开启 \(hostAppName)）",
                    target: .accessibility,
                    revealPath: hostAppPath,
                    tccResetService: "Accessibility",
                    tccResetBundleId: hostBundleId
                ))
            } else {
                items.append(PermissionItem(
                    id: "status_accessibility",
                    category: .privacy,
                    toolName: hostToolTitle,
                    title: "系统与App保护覆盖",
                    status: .unknown,
                    required: true,
                    impact: impactText,
                    howToFix: "隐私与安全性 → 系统与App保护覆盖（仅需开启 \(hostAppName)）",
                    target: .accessibility,
                    revealPath: hostAppPath,
                    tccResetService: "Accessibility",
                    tccResetBundleId: hostBundleId
                ))
            }
        }

        // 1. Standalone EldenKeyboard Accessibility & PostEvent (legacy layout only)
        if !input.keyboardHostedByStatus {
        if !input.keyboardInstalled {
            items.append(PermissionItem(
                id: "kb_accessibility",
                category: .privacy,
                toolName: "悬浮键盘",
                title: "系统与App保护覆盖",
                status: .notInstalled,
                required: true,
                impact: "聚焦自动弹出与拼音输入",
                howToFix: "隐私与安全性 → 系统与App保护覆盖",
                target: .accessibility,
                revealPath: nil
            ))
        } else if let p = input.keyboardProbe, let ax = p.axTrusted, let post = p.postEvent {
            let ok = ax && post
            items.append(PermissionItem(
                id: "kb_accessibility",
                category: .privacy,
                toolName: "悬浮键盘",
                title: "系统与App保护覆盖",
                status: ok ? .granted : .missing,
                required: true,
                impact: "聚焦自动弹出与拼音输入",
                howToFix: "隐私与安全性 → 系统与App保护覆盖",
                target: .keyboardRequestAccessibility,
                revealPath: "/Applications/EldenKeyboard.app",
                tccResetService: "Accessibility",
                tccResetBundleId: "org.elden.EldenKeyboard"
            ))
        } else {
            items.append(PermissionItem(
                id: "kb_accessibility",
                category: .privacy,
                toolName: "悬浮键盘",
                title: "系统与App保护覆盖",
                status: .unknown,
                required: true,
                impact: "聚焦自动弹出与拼音输入",
                howToFix: "隐私与安全性 → 系统与App保护覆盖",
                target: .accessibility,
                revealPath: "/Applications/EldenKeyboard.app",
                tccResetService: "Accessibility",
                tccResetBundleId: "org.elden.EldenKeyboard"
            ))
        }
        }

        // 2. Standalone EldenPad Accessibility / PostEvent (legacy nested .app layout only)
        if !input.padHostedByStatus {
        let padPath = "/Applications/EldenStatus.app/Contents/PlugIns/EldenPad.app"
        if !input.padInstalled {
            items.append(PermissionItem(
                id: "pad_post_event",
                category: .privacy,
                toolName: "虚拟触控板",
                title: "系统与App保护覆盖",
                status: .notInstalled,
                required: false,
                impact: "触控板指针移动与滚轮",
                howToFix: "隐私与安全性 → 系统与App保护覆盖",
                target: .accessibility,
                revealPath: nil
            ))
        } else if let p = input.padProbe, let post = p.postEvent {
            items.append(PermissionItem(
                id: "pad_post_event",
                category: .privacy,
                toolName: "虚拟触控板",
                title: "系统与App保护覆盖",
                status: post ? .granted : .missing,
                required: true,
                impact: "触控板指针移动与滚轮",
                howToFix: "隐私与安全性 → 系统与App保护覆盖",
                target: .accessibility,
                revealPath: padPath,
                tccResetService: "Accessibility",
                tccResetBundleId: "org.elden.EldenPad"
            ))
        } else {
            items.append(PermissionItem(
                id: "pad_post_event",
                category: .privacy,
                toolName: "虚拟触控板",
                title: "系统与App保护覆盖",
                status: .unknown,
                required: true,
                impact: "触控板指针移动与滚轮",
                howToFix: "隐私与安全性 → 系统与App保护覆盖",
                target: .accessibility,
                revealPath: padPath,
                tccResetService: "Accessibility",
                tccResetBundleId: "org.elden.EldenPad"
            ))
        }
        }

        // 3. Host Input Monitoring (global Ctrl+Cmd+Q lock monitor)
        if input.statusInstalled {
            if let p = input.statusProbe, let listen = p.listenEvent {
                items.append(PermissionItem(
                    id: "status_input_monitoring",
                    category: .privacy,
                    toolName: hostAppName,
                    title: "输入监控",
                    status: listen ? .granted : .optional,
                    required: false,
                    impact: "外接键盘 Ctrl+Cmd+Q 快捷锁屏",
                    howToFix: "隐私与安全性 → 输入监控",
                    target: .inputMonitoring,
                    revealPath: hostAppPath,
                    tccResetService: "ListenEvent",
                    tccResetBundleId: hostBundleId
                ))
            }
            // 4. Host Automation (System Events shutdown/reboot dialog)
            if let p = input.statusProbe, let auto = p.automation {
                let st: PermissionStatus
                switch auto {
                case "granted": st = .granted
                case "denied": st = .missing
                case "notDetermined", "notRunning": st = .optional
                default: st = .unknown
                }
                items.append(PermissionItem(
                    id: "status_automation",
                    category: .privacy,
                    toolName: hostAppName,
                    title: "自动化",
                    status: st,
                    required: st == .missing,
                    impact: "菜单栏关机与重启确认窗",
                    howToFix: "隐私与安全性 → 自动化",
                    target: .automation,
                    revealPath: hostAppPath,
                    tccResetService: "AppleEvents",
                    tccResetBundleId: hostBundleId
                ))
            }
        }

        // 5. Background Login Items (BTM) & System Daemon Registration
        if !input.missingDaemonPlistLabels.isEmpty {
            let joined = input.missingDaemonPlistLabels.joined(separator: "、")
            items.append(PermissionItem(
                id: "btm_login_items",
                category: .privacy,
                toolName: "后台服务",
                title: "系统守护未注册",
                status: .missing,
                required: true,
                impact: "缺少自启配置：\(joined)（请到「组件与自启」页修复）",
                howToFix: "组件与自启 → 修复",
                target: .toolsPage,
                revealPath: nil
            ))
        } else if !input.btmStalledLabels.isEmpty {
            let joined = input.btmStalledLabels.joined(separator: "、")
            items.append(PermissionItem(
                id: "btm_login_items",
                category: .privacy,
                toolName: "后台服务",
                title: "登录项与扩展",
                status: .missing,
                required: true,
                impact: "未运行：\(joined)",
                howToFix: "通用 → 登录项与扩展",
                target: .loginItems,
                revealPath: nil
            ))
        } else if !input.disabledDaemonLabels.isEmpty {
            items.append(PermissionItem(
                id: "btm_login_items",
                category: .privacy,
                toolName: "后台服务",
                title: "后台自启已关闭",
                status: .optional,
                required: false,
                impact: "已关闭：" + input.disabledDaemonLabels.joined(separator: "、"),
                howToFix: "组件与自启 → 开启后台服务",
                target: .toolsPage,
                revealPath: nil
            ))
        } else {
            items.append(PermissionItem(
                id: "btm_login_items",
                category: .privacy,
                toolName: "后台服务",
                title: "登录项与扩展",
                status: .granted,
                required: true,
                impact: "允许开机自启与后台守护",
                howToFix: "通用 → 登录项与扩展",
                target: .loginItems,
                revealPath: nil
            ))
        }

        // 6. System Feature: EldenUnlock LoginWindow AuthDB Takeover
        let unlockRevealPath = input.centerAppInstalled ? "/Applications/EldenCenter.app" : "/Applications/EldenUnlock.app"
        if !input.unlockInstalled && !input.unlockPluginInstalled {
            items.append(PermissionItem(
                id: "unlock_authdb",
                category: .systemFeature,
                toolName: "触控锁屏",
                title: "登录窗口接管",
                status: .notInstalled,
                required: false,
                impact: "接管锁屏与开机登录界面",
                howToFix: "在组件页安装",
                target: .toolsPage,
                revealPath: nil
            ))
        } else if !input.unlockDaemonRunning {
            if !input.unlockDaemonPlistExists && !input.unlockDaemonDisabled {
                items.append(PermissionItem(
                    id: "unlock_authdb",
                    category: .systemFeature,
                    toolName: "触控锁屏",
                    title: "解锁后台服务",
                    status: .missing,
                    required: true,
                    impact: "elden-unlockd 尚未注册，请到「组件与自启」页修复触控锁屏",
                    howToFix: "组件与自启 → 修复",
                    target: .toolsPage,
                    revealPath: unlockRevealPath
                ))
            } else if input.unlockDaemonDisabled {
                items.append(PermissionItem(
                    id: "unlock_authdb",
                    category: .systemFeature,
                    toolName: "触控锁屏",
                    title: "解锁后台服务",
                    status: .optional,
                    required: false,
                    impact: "elden-unlockd 开机自启已关闭，开启后即可设置触控锁屏",
                    howToFix: "开启解锁后台服务",
                    target: .enableDaemon(.unlock),
                    revealPath: unlockRevealPath
                ))
            } else {
                items.append(PermissionItem(
                    id: "unlock_authdb",
                    category: .systemFeature,
                    toolName: "触控锁屏",
                    title: "解锁后台服务",
                    status: .missing,
                    required: true,
                    impact: "启动 elden-unlockd 服务",
                    howToFix: "通用 → 登录项与扩展",
                    target: .loginItems,
                    revealPath: unlockRevealPath
                ))
            }
        } else if let u = input.unlockStatus {
            let hasSecret = (u.pinEnabled == true) || (u.patternEnabled == true)
            items.append(PermissionItem(
                id: "unlock_authdb",
                category: .systemFeature,
                toolName: "触控锁屏",
                title: "登录窗口接管",
                status: u.authdbEnabled == true ? .granted : .needsSetup,
                required: true,
                impact: u.authdbEnabled == true ? "已接管锁屏与开机登录" : (hasSecret ? "开启后替代原生锁屏" : "设置数字或手势密码并接管锁屏"),
                howToFix: "解锁设置",
                target: .unlockApp,
                revealPath: unlockRevealPath
            ))

            // 7. Face Unlock Status (if Face component installed)
            if input.faceComponentInstalled || u.faceAvailable == true {
                let enrolled = u.faceEnrolled == true
                items.append(PermissionItem(
                    id: "unlock_face",
                    category: .systemFeature,
                    toolName: "触控锁屏",
                    title: "人脸解锁",
                    status: enrolled ? .granted : .optional,
                    required: false,
                    impact: enrolled ? (u.faceReady == true ? "唤醒前摄自动解锁" : "已录入，锁屏画一次手势激活") : "录入人脸用于唤醒解锁",
                    howToFix: "解锁设置",
                    target: .unlockApp,
                    revealPath: unlockRevealPath
                ))
            }

            // 8. Sudo & Admin Shortcut Auth (optional enhancements)
            items.append(PermissionItem(
                id: "unlock_sudo_admin",
                category: .systemFeature,
                toolName: "触控锁屏",
                title: "sudo 与管理员授权",
                status: (input.sudoPamEnabled || input.adminAnyActive) ? .granted : .optional,
                required: false,
                impact: "用手势 / PIN / 人脸批准提权",
                howToFix: "解锁设置",
                target: .unlockApp,
                revealPath: "/Applications/EldenUnlock.app"
            ))
        }

        return items.sorted(by: sortOrder)
    }
}
