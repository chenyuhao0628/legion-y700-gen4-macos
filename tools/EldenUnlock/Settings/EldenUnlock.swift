// SPDX-License-Identifier: BSD-2-Clause-Patent
import AppKit
import SwiftUI

private final class UnlockWindowDelegate: NSObject, NSApplicationDelegate {
    static let hostedBareHelper = CommandLine.arguments.contains("--hosted-by-center") ||
        !Bundle.main.bundlePath.hasSuffix(".app")
    private var mainWindow: NSWindow?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "EldenCenter")
        appMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出解锁设置", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if let idx = CommandLine.arguments.firstIndex(of: "--bundle-path"),
           idx + 1 < CommandLine.arguments.count {
            let icns = CommandLine.arguments[idx + 1] + "/Contents/Resources/AppIcon.icns"
            if let img = NSImage(contentsOfFile: icns) {
                NSApp.applicationIconImage = img
            }
        }
        if Self.hostedBareHelper {
            installMainMenu()
            let isSudo = CommandLine.arguments.contains("--sudo")
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: isSudo ? 420 : 500, height: isSudo ? 240 : 560),
                styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            win.title = isSudo ? "EldenUnlock · sudo" : "锁屏与人脸解锁设置"
            win.isReleasedWhenClosed = false
            win.contentView = isSudo
                ? NSHostingView(rootView: TerminalPrompt())
                : NSHostingView(rootView: UnlockHome())
            win.center()
            win.makeKeyAndOrderFront(nil)
            mainWindow = win
        }
        NSApp.activate(ignoringOtherApps: true)
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("org.elden.EldenCenter.activateUnlockUI"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            NSApp.activate(ignoringOtherApps: true)
            self?.mainWindow?.makeKeyAndOrderFront(nil)
            for w in NSApp.windows { w.makeKeyAndOrderFront(nil) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct UnlockApp: App {
    @NSApplicationDelegateAdaptor(UnlockWindowDelegate.self) private var delegate

    init() {
        if CommandLine.arguments.contains("--check-service") {
            let status = UnlockService.send("settings_status")
            print(status.ok ? "EldenUnlock service ready" : status.message)
            exit(status.ok ? 0 : 1)
        }
        if UnlockWindowDelegate.hostedBareHelper {
            let app = NSApplication.shared
            let del = UnlockWindowDelegate()
            app.delegate = del
            app.setActivationPolicy(.regular)
            withExtendedLifetime(del) { app.run() }
            exit(0)
        }
    }
    var body: some Scene {
        Window(CommandLine.arguments.contains("--sudo") ? "EldenUnlock · sudo" : "锁屏与人脸解锁设置", id: "unlock") {
            if CommandLine.arguments.contains("--sudo") { TerminalPrompt() }
            else { UnlockHome() }
        }.windowResizability(.contentSize)
    }
}

private enum Operation: String, Identifiable {
    case pin = "setup_pin", pattern = "setup_pattern"
    case enroll = "settings_enroll", remove = "settings_remove"
    var id: String { rawValue }
    var face: Bool { self == .enroll || self == .remove }
    var title: String {
        switch self {
        case .pin: "设置数字密码"
        case .pattern: "设置手势密码"
        case .enroll: "录入人脸"
        case .remove: "移除人脸"
        }
    }
}

private struct UnlockHome: View {
    @StateObject private var session=SettingsSession()
    @State private var unlock=false
    @State private var status: Reply?
    @State private var operation: Operation?
    @State private var result = ""
    @State private var revision = 0

    private func refresh() {
        revision += 1
        let current = revision
        Task {
            let data = await Task.detached { UnlockService.send("settings_status") }.value
            if revision == current { status = data }
        }
    }

    private func row(_ op: Operation, _ label: String, _ icon: String, _ color: Color,
                     _ subtitle: String, _ action: String, disabled: Bool = false) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 18, weight: .medium))
                .foregroundStyle(.white).frame(width: 36, height: 36)
                .background(color.gradient, in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text(label).font(.headline)
                Text(subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(action) { result = ""; operation = op }
                .controlSize(.large).disabled(disabled)
                .accessibilityLabel(action + label)
        }.padding(.vertical, 5)
    }

    var body: some View {
        Form {
            if let s = status {
                if s.ok && s.vaultCorrupt != true {
                    let face = s.faceEnrolled == true
                    let pattern = s.patternEnabled == true
                    let pin = s.pinEnabled == true
                    let available = s.faceAvailable == true
                    if !session.renewalMessage.isEmpty {
                        Text(session.renewalMessage).fixedSize(horizontal:false,vertical:true)
                    }
                    if s.renewAdmin == true || s.renewSudo == true {
                        Section {
                            let use = s.renewAdmin == true && s.renewSudo == true ? "sudo 和管理员" :
                                (s.renewAdmin == true ? "管理员" : "sudo")
                            Label("更新"+use+"人脸授权",systemImage:"key.fill").font(.headline)
                            Text("服务更新后，请验证一次账户密码以恢复已开启的人脸授权。无需重新录入。")
                                .fixedSize(horizontal:false,vertical:true).foregroundStyle(.secondary)
                            Button("验证并恢复…"){session.lock(); unlock=true}
                        }
                    }
                    Section {
                        let hasMethod = pin || pattern
                        row(.pin, "数字密码", "number", .blue, pin ? "已设置" : "使用 4 至 8 位数字", pin ? "更改…" : "设置…")
                        row(.pattern, "手势密码", "circle.grid.3x3.fill", .indigo,
                            pattern ? "已设置" : "在九宫格中连接至少 4 个点",
                            pattern ? "更改…" : "设置…")
                        row(face ? .remove : .enroll, "人脸解锁", "faceid", .teal,
                            face ? (s.faceReady == true ? "唤醒时自动识别" : "已录入，下次锁屏输入数字或手势后激活") :
                            !hasMethod ? "请先设置数字密码或手势密码" : !available ? "未安装人脸识别组件" : "录入后，唤醒时看向前摄即可（支持数字或手势绑定）",
                            face ? "移除…" : "录入…", disabled: !face && (!hasMethod || !available))
                    } header: { Text("解锁方式") } footer: {
                        Text("首次设置数字或手势密码时会自动启用触控锁屏。人脸支持与数字密码或手势密码任一绑定；更改密码时自动保持人脸有效，移除人脸仅需验证账户密码。")
                    }
                    LockScreenSettings(state: s, refresh: refresh) { message in result = message }
                    AuthorizationSettings(state:s,refresh:refresh)
                    AdminSettings(state:s,refresh:refresh)
                    if !result.isEmpty { Label(result, systemImage:"checkmark.circle.fill").foregroundStyle(.green) }
                } else {
                    Section {
                        Label(s.vaultCorrupt == true ? "无法读取原有配置，已停止更改。" : s.message,
                              systemImage:"exclamationmark.triangle")
                            .fixedSize(horizontal: false, vertical: true)
                        if s.error == "unlock_not_installed" || s.error == "daemon_not_registered" || s.error == "daemon_not_running" {
                            HStack(spacing: 10) {
                                Button("打开 EldenCenter 组件页") {
                                    let host = URL(fileURLWithPath: "/Applications/EldenCenter.app")
                                    if UnlockWindowDelegate.hostedBareHelper ||
                                        NSWorkspace.shared.runningApplications.contains(where: { $0.bundleURL == host }) {
                                        DistributedNotificationCenter.default().postNotificationName(
                                            NSNotification.Name("org.elden.EldenCenter.openCenterUI"),
                                            object: "tools", userInfo: nil, deliverImmediately: true
                                        )
                                    } else {
                                        let config = NSWorkspace.OpenConfiguration()
                                        config.arguments = ["--section", "tools"]
                                        NSWorkspace.shared.openApplication(at: host, configuration: config)
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                if s.error == "daemon_not_running" {
                                    Button("打开登录项与扩展") {
                                        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                                            NSWorkspace.shared.open(url)
                                        }
                                    }
                                }
                                Button("刷新") { refresh() }
                            }
                            .padding(.top, 4)
                        }
                    }
                }
            } else { ProgressView("正在读取解锁设置…") }
        }
        .formStyle(.grouped)
        .frame(width: 492, height: 540)
        .toolbar {
            Button(session.unlocked ? "锁定设置" : "解锁设置",systemImage:session.unlocked ? "lock.open" : "lock") {
                if session.unlocked {session.lock()} else {unlock=true}
            }.help(session.unlocked ? "立即锁定设置" : "验证一次，连续更改设置")
            Button("刷新", systemImage:"arrow.clockwise") { refresh() }.help("刷新解锁状态")
        }
        .sheet(isPresented:$unlock,onDismiss:refresh){SessionUnlock()}
        .onDisappear { session.lock() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.screensDidSleepNotification)) { _ in session.lock() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.sessionDidResignActiveNotification)) { _ in session.lock() }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didHideNotification)) { _ in session.lock() }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            if operation == nil { refresh() }
        }
        .sheet(item:$operation, onDismiss: { refresh() }) { op in
            SetupSheet(
                op: op,
                pinEnabled: status?.pinEnabled == true,
                patternEnabled: status?.patternEnabled == true,
                defaultMode: status?.defaultMode ?? "pin"
            ) { message in result = message; operation = nil }
        }
        .environmentObject(session)
    }
}

private struct SetupSheet: View {
    @EnvironmentObject var session: SettingsSession
    let op: Operation
    let pinEnabled: Bool
    let patternEnabled: Bool
    let defaultMode: String
    let finish: (String) -> Void
    @State private var first = ""
    @State private var digits = ""
    @State private var password = ""
    @State private var error = ""
    @State private var confirmed = false
    @State private var enrollUsePin = false
    @State private var busy = false
    @State private var closed = false
    @State private var enrollment: EnrollmentRequest?
    @FocusState private var typing: Bool

    private var heading: String {
        if busy { return op == .enroll ? "看向前摄，慢慢左右转头" : "正在验证…" }
        if op == .remove { return session.unlocked ? "确认移除本机人脸数据" : "验证当前账户密码以移除人脸" }
        if confirmed { return session.unlocked ? "确认保存" : "验证当前账户密码" }
        if op == .enroll { return enrollUsePin ? "输入当前数字密码以确认" : "绘制当前手势密码以确认" }
        if op == .pin { return first.isEmpty ? "输入 4 至 8 位数字" : "再次输入数字密码" }
        return first.isEmpty ? "连接至少 4 个点" : "再次绘制手势密码"
    }

    private func cancel() {
        guard !closed else { return }
        closed = true
        enrollment?.cancel()
        first = ""; digits = ""; password = ""
        finish("")
    }

    private func accept(_ value: String) {
        guard !busy && !closed else { return }
        error = ""
        if op.face { submit(value); return }
        digits = ""
        if first.isEmpty { first = value; return }
        if first != value { first = ""; error = "两次输入不一致，请重新设置。"; return }
        confirmed = true
    }

    private func submit(_ value: String) {
        guard !busy && !closed else { return }
        let cmd: String
        if op == .enroll {
            cmd = enrollUsePin ? "settings_enroll_pin" : "settings_enroll"
        } else {
            cmd = op.rawValue
        }
        let pass = password
        let request = op == .enroll ? EnrollmentRequest() : nil
        enrollment = request
        password = ""; typing = false; busy = true; error = ""
        Task {
            let reply: Reply
            if op == .enroll {
                reply = await Task.detached { UnlockService.send(cmd, secret: value, enrollment: request) }.value
            } else {
                reply = await session.perform(cmd, password: pass, secret: op == .remove ? "" : value)
            }
            guard !closed else { return }
            enrollment = nil
            busy = false
            if reply.ok {
                closed = true; first = ""
                let base = op == .enroll ? "已录入人脸" : op == .remove ? "已移除人脸" :
                    op == .pin ? "已保存数字密码" : "已保存手势密码"
                finish(reply.authdbAutoEnabled == true ? base + "，并已自动启用触控锁屏" : base)
            } else {
                error = reply.message
                if confirmed || op == .remove { typing = true }
            }
        }
    }

    var body: some View {
        VStack(spacing:10) {
            Text(op.title).font(.title2.bold())
            Text(heading).foregroundStyle(.secondary)
            if busy {
                Spacer()
                if op == .enroll {
                    Image(systemName:"faceid").font(.system(size:64)).foregroundStyle(.teal)
                        .symbolEffect(.pulse, options:.repeating)
                    Text("保持画面中只有你一人").foregroundStyle(.secondary)
                } else { ProgressView() }
                Spacer()
            } else if confirmed || op == .remove {
                if !session.unlocked {
                    SecureField("macOS 登录密码", text:$password).focused($typing)
                    .onSubmit { if !password.isEmpty { submit(first) } }
                    .onAppear { typing = true }
                    .controlSize(.large).frame(width:300)
                }
                Text(op == .remove
                     ? "验证后将删除本机人脸数据与人脸授权，保留数字和手势密码。"
                     : "将用新解锁方式加密保存本机登录密码。请牢记原密码，以便在需要时登录。")
                    .font(.callout).foregroundStyle(.secondary).frame(width:300)
                Button(op == .remove ? (session.unlocked ? "确认移除" : "验证并移除") : (session.unlocked ? "保存" : "验证并保存")) {
                    submit(first)
                }
                .disabled(!session.unlocked && password.isEmpty)
                .buttonStyle(.borderedProminent).controlSize(.large)
            } else if op == .pin {
                UnlockDigits(digits:$digits,accept:accept)
            } else if op == .enroll {
                Text("录入时需轻转头。日常解锁无需转头，照片或视频可能骗过前摄。")
                    .foregroundStyle(.secondary).font(.callout).frame(width:320)
                if pinEnabled && patternEnabled {
                    Picker("验证方式", selection: $enrollUsePin) {
                        Text("数字密码确认").tag(true)
                        Text("手势密码确认").tag(false)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                    .onChange(of: enrollUsePin) { digits = ""; error = "" }
                }
                if enrollUsePin {
                    UnlockDigits(digits: $digits, accept: accept)
                } else {
                    EldenPatternGridView(gridSize:246,hideTrail:false,isDisabled:busy,isError:false,
                                         onBegin:{ error = "" }) { nodes in
                        if nodes.count >= 4 { accept(nodes.map(String.init).joined(separator:"-")) }
                        else { error = "至少连接 4 个点。" }
                    }
                    .padding(6).background(Color.indigo.gradient, in:RoundedRectangle(cornerRadius:26))
                }
            } else {
                EldenPatternGridView(gridSize:246,hideTrail:false,isDisabled:busy,isError:false,
                                     onBegin:{ error = "" }) { nodes in
                    if nodes.count >= 4 { accept(nodes.map(String.init).joined(separator:"-")) }
                    else { error = "至少连接 4 个点。" }
                }
                .padding(6).background(Color.indigo.gradient, in:RoundedRectangle(cornerRadius:26))
            }
            if !error.isEmpty { Text(error).font(.callout).foregroundStyle(.red) }
            Button("取消") { cancel() }.keyboardShortcut(.cancelAction).controlSize(.large)
                .disabled(busy && op != .enroll)
        }
        .multilineTextAlignment(.center)
        .padding(20).frame(width:430).frame(minHeight:(confirmed || op == .remove) ? 265 : 423)
        .background(.background)
        .interactiveDismissDisabled()
        .onAppear {
            if op == .enroll {
                enrollUsePin = pinEnabled && (!patternEnabled || defaultMode == "pin")
            }
        }
        .onDisappear { enrollment?.cancel() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.screensDidSleepNotification)) { _ in cancel() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.sessionDidResignActiveNotification)) { _ in cancel() }
    }
}

private struct LockScreenSettings: View {
    @EnvironmentObject var session: SettingsSession
    let state: Reply
    let refresh: () -> Void
    let onChanged: (String) -> Void
    @State private var confirm = false
    @State private var password = ""
    @State private var busy = false
    @State private var error = ""

    private var enabled: Bool { state.authdbEnabled == true }
    private var hasMethod: Bool { state.pinEnabled == true || state.patternEnabled == true }
    private var pluginInstalled: Bool { state.authdbPluginInstalled ?? true }
    private var isAdmin: Bool { state.isAdmin ?? true }
    private var canEnable: Bool { hasMethod && pluginInstalled && isAdmin }
    private var canToggle: Bool { enabled ? isAdmin : canEnable }

    private var subtitle: String {
        if enabled {
            return "息屏锁屏与开机登录已由触控锁屏接管，并自动屏蔽系统辅助虚拟键盘。"
        }
        if !pluginInstalled { return "未安装登录窗口锁屏插件（EldenUnlockPlugin.bundle）。" }
        if !isAdmin { return "仅管理员账户可启用或停用登录窗口插件。" }
        if !hasMethod { return "请先在上方设置数字密码或手势密码。" }
        return "当前仍为系统原生锁屏；打开此开关后将接管锁屏与登录窗口。"
    }

    private func submit() {
        let pw = password
        let turningOff = enabled
        let cmd = turningOff ? "authdb_disable" : "authdb_enable"
        password = ""; busy = true; error = ""
        Task {
            let reply = await session.perform(cmd, password: pw)
            busy = false
            if reply.ok {
                confirm = false
                onChanged(turningOff ? "已恢复系统原生登录窗口" : "已启用触控锁屏与登录窗口")
            } else {
                error = reply.message
            }
        }
    }

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { enabled }, set: { _ in confirm = true })) {
                Label("启用触控锁屏（登录窗口）", systemImage: "lock.ipad")
                Text(subtitle)
                    .foregroundStyle(!enabled && hasMethod && pluginInstalled ? Color.orange : Color.secondary)
            }
            .toggleStyle(.switch)
            .disabled(!canToggle)
        } header: {
            Text("锁屏与登录窗口")
        } footer: {
            Text("启用时会自动关闭免密自动登录并屏蔽登录界面的系统辅助小键盘；可随时关闭恢复原生登录窗口。")
        }
        .sheet(isPresented: $confirm, onDismiss: { password = ""; error = ""; refresh() }) {
            let turningOff = enabled
            VStack(spacing: 16) {
                Image(systemName: turningOff ? "lock.open.display" : "lock.ipad").font(.largeTitle)
                Text(turningOff ? "恢复系统原生登录窗口" : "启用触控锁屏（登录窗口）").font(.title2.bold())
                Text(turningOff
                     ? "关闭后将恢复 macOS 原生登录与锁屏界面，已保存的数字、手势密码与管理员授权设置不受影响。"
                     : "启用后，锁屏、息屏唤醒与开机登录将切换为液态玻璃触控界面（同时关闭免密自动登录并屏蔽系统虚拟小键盘）。原厂授权配置已安全备份，可随时一键恢复。")
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
                if !session.unlocked {
                    SecureField("当前管理员的 macOS 登录密码", text: $password)
                        .onSubmit { if !password.isEmpty { submit() } }
                }
                if !error.isEmpty {
                    Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("取消") { confirm = false }.keyboardShortcut(.cancelAction)
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button(turningOff ? "关闭并恢复原生" : "启用触控锁屏") { submit() }
                        .disabled(!session.unlocked && password.isEmpty)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(.large).padding(24).frame(width: 410)
            .disabled(busy).interactiveDismissDisabled(busy)
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in
                password = ""; confirm = false
            }
        }
    }
}
