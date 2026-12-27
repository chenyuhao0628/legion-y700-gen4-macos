// SPDX-License-Identifier: BSD-2-Clause-Patent
import SwiftUI

@main
struct UnlockApp: App {
    init() {
        if CommandLine.arguments.contains("--check-service") {
            let status = UnlockService.send("settings_status")
            print(status.ok ? "EldenUnlock service ready" : status.message)
            exit(status.ok ? 0 : 1)
        }
    }
    var body: some Scene {
        Window(CommandLine.arguments.contains("--sudo") ? "EldenUnlock · sudo" : "解锁设置", id: "unlock") {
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
                        row(.pin, "数字密码", "number", .blue, pin ? "已设置" : "使用 4 至 8 位数字", pin ? "更改…" : "设置…")
                        row(.pattern, "手势密码", "circle.grid.3x3.fill", .indigo,
                            face ? "更改前请先移除人脸" : pattern ? "已设置" : "在九宫格中连接至少 4 个点",
                            pattern ? "更改…" : "设置…", disabled: face)
                        row(face ? .remove : .enroll, "人脸解锁", "faceid", .teal,
                            face ? (s.faceReady == true ? "唤醒时自动识别" : "已录入，下次锁屏请先画一次图案") :
                            !pattern ? "请先设置手势密码" : !available ? "未安装人脸识别组件" : "录入后，唤醒时看向前摄即可",
                            face ? "移除…" : "录入…", disabled: !pattern || (!face && !available))
                    } header: { Text("解锁方式") } footer: {
                        Text("人脸默认只用于登录窗口。授权其他用途需单独开启。")
                    }
                    AuthorizationSettings(state:s,refresh:refresh)
                    AdminSettings(state:s,refresh:refresh)
                    if s.authdbEnabled != true {
                        Text("登录窗口插件尚未启用。保存设置不会自动启用或替换系统登录窗口。")
                            .foregroundStyle(.orange)
                    }
                    if !result.isEmpty { Label(result, systemImage:"checkmark.circle.fill").foregroundStyle(.green) }
                } else {
                    Label(s.vaultCorrupt == true ? "无法读取原有配置，已停止更改。" : s.message,
                          systemImage:"exclamationmark.triangle")
                }
            } else { ProgressView("正在读取解锁设置…") }
        }
        .formStyle(.grouped)
        .frame(width: 492, height: 480)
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
            SetupSheet(op:op) { message in result = message; operation = nil }
        }
        .environmentObject(session)
    }
}

private struct SetupSheet: View {
    @EnvironmentObject var session: SettingsSession
    let op: Operation
    let finish: (String) -> Void
    @State private var first = ""
    @State private var digits = ""
    @State private var password = ""
    @State private var error = ""
    @State private var confirmed = false
    @State private var busy = false
    @State private var closed = false
    @State private var enrollment: EnrollmentRequest?
    @FocusState private var typing: Bool

    private var heading: String {
        if busy { return op == .enroll ? "看向前摄，慢慢左右转头" : "正在验证…" }
        if confirmed { return session.unlocked ? "确认保存" : "验证当前账户密码" }
        if op.face { return "绘制当前手势密码以确认" }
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
        let cmd = op.rawValue, pass = password
        let request = op == .enroll ? EnrollmentRequest() : nil
        enrollment = request
        password = ""; typing = false; busy = true; error = ""
        Task {
            let reply: Reply
            if op.face {reply=await Task.detached {UnlockService.send(cmd,secret:value,enrollment:request)}.value}
            else {reply=await session.perform(cmd,password:pass,secret:value)}
            guard !closed else { return }
            enrollment = nil
            busy = false
            if reply.ok {
                closed = true; first = ""
                finish(op == .enroll ? "已录入人脸" : op == .remove ? "已移除人脸" :
                        op == .pin ? "已保存数字密码" : "已保存手势密码")
            } else {
                error = reply.message
                if confirmed { typing = true }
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
            } else if confirmed {
                if !session.unlocked {
                    SecureField("macOS 登录密码", text:$password).focused($typing)
                    .onSubmit { if !password.isEmpty { submit(first) } }
                    .onAppear { typing = true }
                    .controlSize(.large).frame(width:300)
                }
                Text("将用新解锁方式加密保存本机登录密码。请牢记原密码，以便在需要时登录。")
                    .font(.callout).foregroundStyle(.secondary).frame(width:300)
                Button(session.unlocked ? "保存" : "验证并保存") { submit(first) }.disabled(!session.unlocked && password.isEmpty)
                    .buttonStyle(.borderedProminent).controlSize(.large)
            } else if op == .pin {
                UnlockDigits(digits:$digits,accept:accept)
            } else {
                if op == .enroll {
                    Text("录入时需轻转头。日常解锁无需转头，照片或视频可能骗过前摄。")
                        .foregroundStyle(.secondary).font(.callout).frame(width:320)
                } else if op == .remove {
                    Text("验证后将删除本机人脸数据，保留手势和数字密码。")
                        .foregroundStyle(.secondary).font(.callout)
                }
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
        .padding(20).frame(width:430).frame(minHeight:confirmed ? 265 : 423)
        .background(.background)
        .interactiveDismissDisabled()
        .onDisappear { enrollment?.cancel() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.screensDidSleepNotification)) { _ in cancel() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.sessionDidResignActiveNotification)) { _ in cancel() }
    }
}
