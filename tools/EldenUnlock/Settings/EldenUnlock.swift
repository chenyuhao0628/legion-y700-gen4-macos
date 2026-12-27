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
        Window("解锁设置", id: "unlock") {
            UnlockHome()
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
                        Text("这些方式仅适用于 EldenUnlock 登录窗口。系统授权和终端仍需账户密码。")
                    }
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
        .frame(width: 492, height: 356)
        .toolbar {
            Button("刷新", systemImage:"arrow.clockwise") { refresh() }.help("刷新解锁状态")
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            if operation == nil { refresh() }
        }
        .sheet(item:$operation, onDismiss: { refresh() }) { op in
            SetupSheet(op:op) { message in result = message; operation = nil }
        }
    }
}

private struct SetupSheet: View {
    let op: Operation
    let finish: (String) -> Void
    @State private var first = ""
    @State private var digits = ""
    @State private var password = ""
    @State private var error = ""
    @State private var confirmed = false
    @State private var busy = false
    @State private var closed = false
    @FocusState private var typing: Bool

    private var heading: String {
        if busy { return op == .enroll ? "看向前摄，慢慢左右转头" : "正在验证…" }
        if confirmed { return "验证当前账户密码" }
        if op.face { return "绘制当前手势密码以确认" }
        if op == .pin { return first.isEmpty ? "输入 4 至 8 位数字" : "再次输入数字密码" }
        return first.isEmpty ? "连接至少 4 个点" : "再次绘制手势密码"
    }

    private func cancel() {
        guard !closed else { return }
        closed = true
        if busy && op == .enroll { Task.detached { _ = UnlockService.send("settings_cancel") } }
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
        password = ""; typing = false; busy = true; error = ""
        Task {
            let reply = await Task.detached { UnlockService.send(cmd,secret:value,password:pass) }.value
            guard !closed else { return }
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

    private var keypad: some View {
        VStack(spacing: 10) {
            Text(String(repeating:"●", count:digits.count)).font(.title2).tracking(7).frame(height:26)
                .accessibilityLabel("已输入 \(digits.count) 位")
            Grid(horizontalSpacing:10, verticalSpacing:8) {
                ForEach(0..<4) { r in
                    GridRow {
                        ForEach(0..<3) { c in
                            let n = r * 3 + c + 1
                            Button {
                                if n == 10 { if !digits.isEmpty { digits.removeLast() } }
                                else if n == 12 { accept(digits) }
                                else if digits.count < 8 { digits += String(n == 11 ? 0 : n) }
                            } label: {
                                Group {
                                    if n == 10 { Image(systemName:"delete.left").accessibilityLabel("退格") }
                                    else if n == 12 { Image(systemName:"arrow.right").accessibilityLabel("继续") }
                                    else { Text(String(n == 11 ? 0 : n)) }
                                }.font(.title2).frame(width:64,height:39)
                            }
                            .buttonStyle(.glass)
                            .disabled(n == 12 ? digits.count < 4 : n == 10 ? digits.isEmpty : digits.count >= 8)
                        }
                    }
                }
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
                SecureField("macOS 登录密码", text:$password).focused($typing)
                    .onSubmit { if !password.isEmpty { submit(first) } }
                    .onAppear { typing = true }
                    .controlSize(.large).frame(width:300)
                Text("将用新解锁方式加密保存本机登录密码。请牢记原密码，以便在需要时登录。")
                    .font(.callout).foregroundStyle(.secondary).frame(width:300)
                Button("验证并保存") { submit(first) }.disabled(password.isEmpty)
                    .buttonStyle(.borderedProminent).controlSize(.large)
            } else if op == .pin {
                keypad
            } else {
                if op == .enroll {
                    Text("录入时需轻转头。日常解锁无需转头，照片或视频可能骗过前摄。")
                        .foregroundStyle(.secondary).font(.callout).frame(width:320)
                } else if op == .remove {
                    Text("验证后将删除本机人脸数据，保留手势和数字密码。")
                        .foregroundStyle(.secondary).font(.callout)
                }
                EldenPatternGridView(gridSize:246,hideTrail:op.face,isDisabled:busy,isError:false,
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
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.screensDidSleepNotification)) { _ in cancel() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.sessionDidResignActiveNotification)) { _ in cancel() }
    }
}
