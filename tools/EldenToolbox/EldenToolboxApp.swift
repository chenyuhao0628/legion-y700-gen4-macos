// SPDX-License-Identifier: BSD-2-Clause-Patent
// EldenToolbox.app — Standalone management hub & permission center for Lenovo Legion Y700 Gen 4 (TB322FC / elden) macOS.
import AppKit
import SwiftUI

@main
struct EldenToolboxApp: App {
    init() {
        if CommandLine.arguments.contains("--probe-status") {
            let snap = ToolboxScanner.scan()
            let missing = snap.actionRequiredPermissions.map(\.id).joined(separator: ",")
            print("TOOLS=\(snap.installedCount)/\(snap.tools.count) MISSING_PERMS=\(snap.actionRequiredPermissions.count) [\(missing)]")
            exit(0)
        }
    }

    var body: some Scene {
        Window("Elden 工具箱", id: "toolbox") {
            ToolboxRootView()
        }
        .defaultSize(width: 900, height: 610)
    }
}

@MainActor
final class ToolboxViewModel: ObservableObject {
    @Published var snapshot: ToolboxSnapshot?
    @Published var scanning = false
    @Published var bannerMessage = ""
    @Published var bannerIsError = false
    @Published var selectedSection: ToolboxSection? = .overview
    @Published var permissionFilter: PermissionFilter = .ungrantedOnly
    @Published var package = ComponentPackage.bundled()
    @Published var componentMessage = ""
    @Published var checkingComponents = false
    @Published var checkingSystem = false
    @Published var changing: ToolCode?
    @Published var aligning = false
    @Published var checkedSystem: SystemRelease?

    var plan: AlignmentPlan? {
        guard let catalog = package?.catalog, let snapshot else { return nil }
        return AlignmentPlan(snapshot.tools, target: catalog)
    }

    var busy: Bool {
        scanning || changing != nil || aligning || checkingComponents || checkingSystem
    }

    func checkSystem() {
        guard !busy else { return }
        checkingSystem = true
        SystemUpdate.check(expectedUpdater: package?.catalog.revisions[ToolCode.ota.id]) { release in
            self.checkedSystem = release
            self.checkingSystem = false
        }
    }

    func align() {
        guard !busy, let source = package, let plan, !plan.changes.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "对齐 \(plan.changes.count) 个组件？"
        alert.informativeText = plan.summary + "。保留现有自启和锁屏设置。完成后会检查系统版本，安装系统更新需要单独确认。"
        alert.addButton(withTitle: "继续")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        aligning = true
        checkedSystem = nil
        Task {
            do {
                try await source.apply(plan.changes, aligning: true)
                let updated = await Task.detached { ToolboxScanner.scan() }.value
                snapshot = updated
                let remaining = AlignmentPlan(updated.tools, target: source.catalog)
                guard remaining.changes.isEmpty else {
                    throw UpdateError("仍需处理 " + remaining.summary)
                }
                aligning = false
                showBanner("组件已更新。请重新打开正在运行的应用。")
                checkSystem()
            } catch is CancellationError {
                aligning = false
                showBanner("已取消下载，未执行对齐。")
            } catch {
                aligning = false
                showBanner("对齐未完成，刷新后可继续。\(error.localizedDescription)", isError: true)
                refresh()
            }
        }
    }

    func checkComponents() {
        guard !busy else { return }
        checkedSystem = nil
        checkingComponents = true
        let initialSelection = UpdateSource.selected
        Task {
            defer { checkingComponents = false }
            let local = ComponentPackage.bundled()
            var selection = initialSelection
            while true {
                do {
                    let remote = try await ComponentPackage.latest(selection: selection)
                    if let local, local.catalog.isNewer(than: remote.catalog) {
                        package = local
                        componentMessage = "内置版本较新，使用 \(local.catalog.tag)"
                    } else {
                        package = remote
                        componentMessage = "\(remote.source.title) · \(remote.catalog.tag)"
                    }
                } catch {
                    package = local
                    let reason = error is CancellationError ? "已取消换源。" : error.localizedDescription
                    componentMessage = reason + (local.map { " 使用内置版本 \($0.catalog.tag)" } ?? " 请下载完整工具箱。")
                }
                // EldenStatus can change the shared preference while the picker is disabled.
                let current = UpdateSource.selected
                guard current != selection else { break }
                selection = current
            }
        }
    }

    func change(_ tool: ToolRecord, uninstall: Bool = false) {
        guard !busy else { return }
        checkedSystem = nil
        let source = package
        let script = snapshot?.system.toolkitScriptPath
        changing = tool.code
        Task {
            defer { changing = nil; refresh() }
            do {
                if let source {
                    try await source.apply([tool], uninstall: uninstall)
                } else if let script {
                    let cmd = ComponentPackage.command(script: script, codes: [tool.code], installed: tool.installed, uninstall: uninstall)
                    let (ok, message) = await Task.detached { ToolboxScanner.runAdminScript(shellCommand: cmd) }.value
                    if !ok { throw UpdateError(message) }
                } else {
                    throw UpdateError("找不到组件安装脚本。")
                }
                let action = uninstall ? "已卸载" : (tool.installed ? "已更新" : "已安装")
                let restart = !uninstall && tool.running && tool.code.appPath != nil
                showBanner("\(action)\(tool.code.displayName)。" + (restart ? "重新打开应用后生效。" : ""))
            } catch is CancellationError {
                showBanner("已取消组件下载。")
            } catch {
                showBanner(error.localizedDescription, isError: true)
            }
        }
    }

    enum PermissionFilter: String, CaseIterable, Identifiable {
        case ungrantedOnly = "未授权与待调整"
        case all = "全部权限"
        var id: String { rawValue }
    }

    func refresh(autoFocusPermissionsIfFirstLoad: Bool = false) {
        guard !scanning, !aligning, !checkingSystem, changing == nil else { return }
        scanning = true
        let isFirst = (snapshot == nil)
        Task {
            let snap = await Task.detached(priority: .userInitiated) {
                ToolboxScanner.scan()
            }.value
            self.snapshot = snap
            self.scanning = false
            if isFirst { checkComponents() }
            if autoFocusPermissionsIfFirstLoad && isFirst && !snap.actionRequiredPermissions.isEmpty {
                self.permissionFilter = .ungrantedOnly
            }
        }
    }

    func showBanner(_ message: String, isError: Bool = false) {
        bannerMessage = message
        bannerIsError = isError
    }

    func toggleAutostart(tool: ToolCode, enable: Bool) {
        Task {
            let (ok, msg) = await Task.detached {
                ToolboxScanner.setUserAutostart(tool: tool, enable: enable)
            }.value
            showBanner(msg, isError: !ok)
            refresh()
        }
    }

    func setRotation(_ deg: Int) {
        Task {
            let (ok, msg) = await Task.detached {
                ToolboxScanner.setDisplayRotation(deg)
            }.value
            showBanner(msg, isError: !ok)
            refresh()
        }
    }

    func setRotationLocked(_ locked: Bool) {
        Task {
            let (ok, msg) = await Task.detached {
                ToolboxScanner.setRotationLocked(locked)
            }.value
            showBanner(msg, isError: !ok)
            refresh()
        }
    }

    func resetTcc(service: String, bundleId: String) {
        Task {
            let (ok, msg) = await Task.detached {
                ToolboxScanner.resetTccPermission(service: service, bundleId: bundleId)
            }.value
            showBanner(msg, isError: !ok)
            refresh()
        }
    }

    func runAdminCommand(_ command: String, successFallback: String) {
        Task {
            let (ok, msg) = await Task.detached {
                ToolboxScanner.runAdminScript(shellCommand: command)
            }.value
            showBanner(ok ? (msg.isEmpty ? successFallback : msg) : msg, isError: !ok)
            refresh()
        }
    }
}

private struct ToolboxRootView: View {
    @StateObject private var vm = ToolboxViewModel()

    var body: some View {
        NavigationSplitView {
            List(ToolboxSection.allCases, selection: $vm.selectedSection) { sec in
                HStack(spacing: 8) {
                    Label(sec.title, systemImage: sec.symbol)
                    Spacer()
                    if sec == .tools, let plan = vm.plan, !plan.changes.isEmpty {
                        Text("\(plan.changes.count)").font(.caption.bold()).foregroundStyle(.orange)
                    }
                    if sec == .permissions, let count = vm.snapshot?.actionRequiredPermissions.count, count > 0 {
                        Text("\(count)")
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.orange, in: Capsule())
                    }
                }
                .padding(.vertical, 3)
                .tag(sec)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 205, ideal: 225, max: 255)
        } detail: {
            VStack(spacing: 0) {
                if !vm.bannerMessage.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: vm.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(vm.bannerIsError ? .red : .green)
                        Text(vm.bannerMessage)
                            .font(.callout)
                            .lineLimit(2)
                        Spacer()
                        Button("关闭") { vm.bannerMessage = "" }
                            .buttonStyle(.borderless)
                            .font(.caption)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background((vm.bannerIsError ? Color.red : Color.green).opacity(0.10))
                    Divider()
                }

                if let snap = vm.snapshot {
                    switch vm.selectedSection ?? .overview {
                    case .overview:
                        OverviewPage(snap: snap, vm: vm)
                    case .permissions:
                        PermissionsPage(snap: snap, vm: vm)
                    case .tools:
                        ToolsPage(snap: snap, vm: vm)
                    case .diagnostics:
                        DiagnosticsPage(snap: snap, vm: vm)
                    }
                } else {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在检测工具状态与系统权限…")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .toolbar {
                ToolbarItemGroup {
                    if vm.scanning {
                        ProgressView().controlSize(.small)
                    }
                    Button {
                        vm.refresh()
                    } label: {
                        Label("刷新状态", systemImage: "arrow.clockwise")
                    }
                    .help("重新扫描所有组件与系统隐私权限")
                }
            }
        }
        .frame(minWidth: 780, minHeight: 520)
        .onAppear {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            vm.refresh(autoFocusPermissionsIfFirstLoad: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            vm.refresh()
        }
    }
}

// MARK: - 1. Overview Page

private struct OverviewPage: View {
    let snap: ToolboxSnapshot
    @ObservedObject var vm: ToolboxViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center, spacing: 16) {
                    Image(systemName: snap.actionRequiredPermissions.isEmpty ? "checkmark.seal.fill" : "exclamationmark.shield.fill")
                        .font(.system(size: 38))
                        .foregroundStyle(snap.actionRequiredPermissions.isEmpty ? Color.green : Color.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(snap.actionRequiredPermissions.isEmpty ? "关键权限已就绪" : "发现 \(snap.actionRequiredPermissions.count) 项未授权或未启用项")
                            .font(.title2.bold())
                        Text(snap.actionRequiredPermissions.isEmpty
                             ? "已安装组件所需的权限已开启。"
                             : "部分功能（如悬浮键盘自动弹出、触控板指针控制或触控锁屏）尚未完成授权，点击右侧按钮可逐项快速调整。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !snap.actionRequiredPermissions.isEmpty {
                        Button("立即调整权限") {
                            vm.permissionFilter = .ungrantedOnly
                            vm.selectedSection = .permissions
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }
                }
                .padding(18)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke((snap.actionRequiredPermissions.isEmpty ? Color.green : Color.orange).opacity(0.35), lineWidth: 1)
                )

                // Metric cards
                if let plan = vm.plan, !plan.changes.isEmpty {
                    Button("\(plan.changes.count) 个组件待对齐，查看详情") { vm.selectedSection = .tools }
                }
                HStack(spacing: 12) {
                    StatCard(title: "已安装组件", value: "\(snap.installedCount) / \(snap.tools.count)", symbol: "shippingbox.fill", tint: .blue)
                    StatCard(title: "运行中服务", value: "\(snap.runningCount)", symbol: "bolt.circle.fill", tint: .teal)
                    StatCard(
                        title: "待调整权限",
                        value: "\(snap.actionRequiredPermissions.count)",
                        symbol: "hand.raised.fill",
                        tint: snap.actionRequiredPermissions.isEmpty ? .green : .orange
                    )
                    StatCard(
                        title: "触控锁屏",
                        value: snap.unlockStatus?.authdbEnabled == true ? "已接管" : "原生锁屏",
                        symbol: "lock.ipad",
                        tint: snap.unlockStatus?.authdbEnabled == true ? .green : .orange
                    )
                }

                // Quick launchers
                VStack(alignment: .leading, spacing: 10) {
                    Text("常用快捷入口").font(.headline)
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        QuickActionButton(title: "解锁设置", subtitle: "PIN / 手势 / 人脸 / 锁屏开关", symbol: "lock.ipad", tint: .teal) {
                            ToolboxScanner.openTarget(.unlockApp)
                        }
                        QuickActionButton(title: "未授权调整", subtitle: "逐项检查并直达系统设置", symbol: "checkmark.shield", tint: .orange) {
                            vm.permissionFilter = .ungrantedOnly
                            vm.selectedSection = .permissions
                        }
                        QuickActionButton(title: "辅助功能设置", subtitle: "键盘与触控板授权入口", symbol: "accessibility", tint: .blue) {
                            ToolboxScanner.openTarget(.accessibility)
                        }
                        QuickActionButton(title: "登录项与扩展", subtitle: "管理后台守护进程许可", symbol: "switch.2", tint: .indigo) {
                            ToolboxScanner.openTarget(.loginItems)
                        }
                        QuickActionButton(title: "启动悬浮键盘", subtitle: "唤起 EldenKeyboard", symbol: "keyboard", tint: .purple) {
                            ToolboxScanner.launchApp("/Applications/EldenKeyboard.app")
                        }
                        QuickActionButton(title: "启动状态中心", subtitle: "打开菜单栏 EldenStatus", symbol: "menubar.rectangle", tint: .cyan) {
                            ToolboxScanner.launchApp("/Applications/EldenStatus.app")
                        }
                    }
                }
            }
            .padding(20)
        }
    }
}

private struct StatCard: View {
    let title: String
    let value: String
    let symbol: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: symbol).foregroundStyle(tint)
                Spacer()
            }
            Text(value).font(.title3.bold())
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct QuickActionButton: View {
    let title: String
    let subtitle: String
    let symbol: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(tint.gradient, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 2. Permissions & Unauthorized Adjustment Page

private struct PermissionsPage: View {
    let snap: ToolboxSnapshot
    @ObservedObject var vm: ToolboxViewModel

    private var displayedItems: [PermissionItem] {
        switch vm.permissionFilter {
        case .ungrantedOnly:
            return snap.unauthorizedOrOptionalPermissions
        case .all:
            return snap.allPermissionsSorted
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("权限与授权").font(.title3.bold())
                Spacer()
                Picker("筛选", selection: $vm.permissionFilter) {
                    Text("未授权 (\(snap.unauthorizedOrOptionalPermissions.count))")
                        .tag(ToolboxViewModel.PermissionFilter.ungrantedOnly)
                    Text("全部 (\(snap.permissions.count))")
                        .tag(ToolboxViewModel.PermissionFilter.all)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if displayedItems.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "checkmark.shield.fill")
                                .font(.system(size: 40))
                                .foregroundStyle(.green)
                            Text("全部权限已就绪").font(.headline)
                            Button("查看全部") { vm.permissionFilter = .all }
                                .buttonStyle(.bordered)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 44)
                    } else {
                        ForEach(PermissionCategory.allCases, id: \.self) { category in
                            let group = displayedItems.filter { $0.category == category }
                            if !group.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(category.rawValue)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.leading, 4)

                                    VStack(spacing: 0) {
                                        ForEach(Array(group.enumerated()), id: \.element.id) { idx, item in
                                            PermissionRow(item: item, vm: vm)
                                            if idx < group.count - 1 {
                                                Divider().padding(.leading, 54)
                                            }
                                        }
                                    }
                                    .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                                    )
                                }
                            }
                        }
                    }

                    // Compact footer: quick privacy shortcuts + 1-line refresh note
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text("系统设置直达").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Spacer()
                            ForEach([
                                ("辅助功能", SettingsTarget.accessibility),
                                ("输入监控", SettingsTarget.inputMonitoring),
                                ("自动化", SettingsTarget.automation),
                                ("相机", SettingsTarget.camera),
                                ("登录项", SettingsTarget.loginItems),
                            ], id: \.0) { label, target in
                                Button(label) { ToolboxScanner.openTarget(target) }
                                    .controlSize(.small)
                            }
                        }
                        Text("授权完成后切回本窗口自动刷新；更新后若旧开关失效，点行尾「⋯ → 重置旧记录」再重新开启。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 4)
                }
                .padding(20)
            }
        }
    }
}

private struct PermissionRow: View {
    let item: PermissionItem
    @ObservedObject var vm: ToolboxViewModel

    private var statusColor: Color {
        switch item.status {
        case .granted: return .green
        case .missing: return .red
        case .needsSetup, .unknown: return .orange
        case .optional: return .blue
        case .notInstalled: return .secondary
        }
    }

    private var rowSymbol: String {
        switch item.status {
        case .granted: return "checkmark.shield.fill"
        case .missing: return "exclamationmark.shield.fill"
        case .needsSetup, .unknown: return "gearshape.fill"
        case .optional: return "circle.dashed"
        case .notInstalled: return "minus.circle"
        }
    }

    private var hasExtraMenu: Bool {
        let canReset = item.tccResetService != nil && item.tccResetBundleId != nil &&
            item.status != .granted && item.status != .notInstalled
        let canReveal = item.revealPath != nil && FileManager.default.fileExists(atPath: item.revealPath!)
        return canReset || canReveal
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: rowSymbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(statusColor.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("\(item.toolName) · \(item.title)")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(item.status.badgeText)
                        .font(.caption2.bold())
                        .foregroundStyle(statusColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(statusColor.opacity(0.14), in: Capsule())
                }
                Text(item.impact)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            HStack(spacing: 6) {
                if hasExtraMenu {
                    Menu {
                        if let svc = item.tccResetService, let bid = item.tccResetBundleId,
                           item.status != .granted && item.status != .notInstalled {
                            Button("重置旧授权记录") {
                                vm.resetTcc(service: svc, bundleId: bid)
                            }
                        }
                        if let reveal = item.revealPath, FileManager.default.fileExists(atPath: reveal) {
                            Button("在访达中显示") {
                                ToolboxScanner.revealInFinder(reveal)
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }

                if item.status != .notInstalled {
                    if item.status.needsAttention {
                        Button(item.target.actionLabel) {
                            ToolboxScanner.openTarget(item.target)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(statusColor)
                        .controlSize(.small)
                        .frame(minWidth: 66)
                    } else {
                        Button(item.status == .granted ? "查看" : item.target.actionLabel) {
                            ToolboxScanner.openTarget(item.target)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .frame(minWidth: 66)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

// MARK: - 3. Tools & Autostart Page

private struct ToolsPage: View {
    let snap: ToolboxSnapshot
    @ObservedObject var vm: ToolboxViewModel
    @AppStorage(UpdateSource.key, store: UpdateSource.preferences) private var source = UpdateSource.configured

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("组件与自启").font(.title3.bold())
                    Spacer()
                    Button(vm.checkingSystem ? "正在检查系统…" : "检查系统更新…") {
                        vm.checkSystem()
                    }
                    .disabled(vm.busy || vm.plan?.changes.contains(where: { $0.code == .ota }) == true)
                    Button(vm.checkingComponents ? "正在检查组件…" : "检查组件更新") {
                        vm.checkComponents()
                    }
                    .disabled(vm.busy)
                }
                HStack {
                    Picker("更新下载源", selection: $source) {
                        ForEach(UpdateSource.allCases, id: \.self) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .frame(maxWidth: 240)
                    .disabled(vm.busy)
                    .onChange(of: source) { vm.checkComponents() }
                    Text(source == .configured ? "组件直连 GitHub，系统沿用机内更新设置。" : "用于组件和系统更新。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if !vm.componentMessage.isEmpty {
                    Text(vm.componentMessage).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let plan = vm.plan {
                    if !plan.changes.isEmpty {
                        HStack(spacing: 16) {
                            Text(plan.summary).font(.callout).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button(vm.aligning ? "正在对齐…" : "一键对齐…") { vm.align() }
                                .buttonStyle(.borderedProminent)
                                .disabled(vm.busy)
                        }
                    } else if !plan.newer.isEmpty {
                        Text(plan.summary).foregroundStyle(.secondary)
                    } else if let system = vm.checkedSystem {
                        if system.pendingRestart {
                            Text("系统已写入，请重启后再次检查。")
                        } else if system.updateAvailable {
                            Text("组件已对齐，系统更新将在安装并重启后生效。")
                        } else {
                            Label("当前运行的系统与已安装组件均已对齐", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    } else {
                        Text("组件已对齐，点击「检查系统更新」核对当前运行的系统。").foregroundStyle(.secondary)
                    }
                }

                ForEach(snap.tools) { rec in
                    ToolRowCard(record: rec, vm: vm)
                }
            }
            .padding(20)
        }
    }
}

private struct ToolRowCard: View {
    let record: ToolRecord
    @ObservedObject var vm: ToolboxViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: record.code.symbol)
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background((record.installed ? Color.accentColor : Color.gray).gradient, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(record.code.displayName).font(.headline)
                        Text(record.code.tierBadge)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                        Text(record.installed ? (record.running ? "运行中" : "已安装") : "未安装")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(record.installed ? (record.running ? Color.green : Color.blue) : Color.secondary, in: Capsule())
                    }
                    Text(record.detail).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
            }
            HStack(spacing: 8) {
                let status = vm.package?.catalog.status(for: record)
                if let status {
                    Text(status.label(online: vm.package?.zipDigest != nil))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(status == .update || status == .repair ? Color.orange : Color.secondary)
                        .help(record.catalog.map { "\($0.tag) · \(($0.revisions[record.id] ?? "").prefix(10))" } ?? "")
                }
                Spacer()
                if record.installed, let app = record.code.appPath, record.code != .toolbox {
                    Button("打开") { ToolboxScanner.launchApp(app) }
                        .controlSize(.small)
                }
                if record.installed && record.code.supportsUserAutostart {
                    Toggle("登录自启", isOn: Binding(
                        get: { record.autostartEnabled },
                        set: { vm.toggleAutostart(tool: record.code, enable: $0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
                if vm.changing == record.code {
                    ProgressView().controlSize(.small)
                    Text("处理中…").font(.caption)
                } else if vm.package != nil || vm.snapshot?.system.toolkitScriptPath != nil {
                    if let action = status?.action ?? (status == nil && !record.installed ? "安装…" : nil) {
                        Button(action) {
                            vm.change(record)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    if record.installed, record.code != .toolbox {
                        Button("卸载…") {
                            vm.change(record, uninstall: true)
                        }
                        .controlSize(.small)
                    }
                }
            }
            .disabled(vm.busy)

            Text(record.code.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !record.extras.isEmpty {
                HStack(spacing: 8) {
                    ForEach(record.extras, id: \.self) { tag in
                        Text(tag)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
                    }
                }
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - 4. Diagnostics & Recovery Page

private struct DiagnosticsPage: View {
    let snap: ToolboxSnapshot
    @ObservedObject var vm: ToolboxViewModel
    @State private var confirmRestoreLock = false

    var body: some View {
        Form {
            Section("设备与运行环境") {
                LabeledContent("系统版本", value: snap.system.macOSVersion)
                LabeledContent("SIP 状态", value: snap.system.sipSummary)
                LabeledContent("电源键锁屏延迟握手", value: snap.system.powerkeyDeferMs > 0 ? "已就绪 (\(snap.system.powerkeyDeferMs) ms)" : "未开启")
                LabeledContent("机内 OTA 磁盘租约", value: snap.system.espLeaseReady ? "EldenEspDisk 可用" : "未检测到")
            }

            Section("屏幕方向与自动旋转") {
                HStack {
                    Text("内屏初始方向")
                    Spacer()
                    ForEach([("横屏 90°", 90), ("反向横屏 270°", 270), ("竖屏 0°", 0)], id: \.1) { title, deg in
                        Button(title) { vm.setRotation(deg) }
                            .buttonStyle(.bordered)
                    }
                }
                if let locked = snap.system.rotationLocked {
                    Toggle("锁定自动旋转", isOn: Binding(
                        get: { locked },
                        set: { vm.setRotationLocked($0) }
                    ))
                }
            }

            Section("救援与诊断工具") {
                if let restore = snap.system.restoreAuthDbPath {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("一键恢复系统原生登录窗口").font(.headline)
                            Text("遇到锁屏异常时，从原厂备份即时恢复 system.login.console。").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("恢复原生锁屏…", role: .destructive) { confirmRestoreLock = true }
                    }
                    .confirmationDialog("确认恢复系统原生登录窗口？", isPresented: $confirmRestoreLock) {
                        Button("恢复原生锁屏", role: .destructive) {
                            vm.runAdminCommand("bash '\(restore)'", successFallback: "已恢复系统原生登录窗口。")
                        }
                        Button("取消", role: .cancel) {}
                    }
                }
                if let bb = snap.system.blackboxScriptPath {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("采集黑匣子诊断日志").font(.headline)
                            Text("自动脱敏收集内核复位记录、dmesg 与硬件遥测，便于反馈问题。").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("采集日志…") {
                            vm.runAdminCommand("bash '\(bb)'", successFallback: "黑匣子日志已采集完成。")
                        }
                    }
                }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("打开系统设置 → 隐私与安全性").font(.headline)
                        Text("快速核对辅助功能、输入监控、自动化与登录项设置。").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("打开辅助功能") { ToolboxScanner.openTarget(.accessibility) }
                    Button("登录项与扩展") { ToolboxScanner.openTarget(.loginItems) }
                }
            }
        }
        .formStyle(.grouped)
    }
}
