// SPDX-License-Identifier: BSD-2-Clause-Patent
import SwiftUI

struct AuthorizationSettings: View {
    let state: Reply
    let refresh: () -> Void
    @State private var change = false
    @State private var faceChange = false
    @State private var password = ""
    @State private var busy = false
    @State private var error = ""
    private var enabled: Bool { state.sudoEnabled == true }
    private var turningOff: Bool { faceChange ? state.sudoFaceEnabled == true : enabled }
    private var action: String { (faceChange ? "sudo_face_" : "sudo_") + (turningOff ? "disable" : "enable") }
    private var explanation: String {
        if state.sudoConflict == true { return "检测到其他 sudo_local 配置，已保留原文件。" }
        if state.sudoAvailable != true { return "未安装终端验证组件。" }
        if state.pinEnabled != true && state.patternEnabled != true { return "请先设置数字或手势密码。" }
        return "仅限本机前台终端。取消时仍可使用账户密码。"
    }
    var body: some View {
        Section("授权用途") {
            Toggle(isOn:Binding(get:{enabled},set:{ _ in faceChange = false; change = true })) {
                Label("终端 sudo",systemImage:"terminal")
                Text(explanation)
            }.toggleStyle(.switch)
                .disabled(state.sudoConflict == true || (!enabled && (state.sudoAvailable != true ||
                    (state.pinEnabled != true && state.patternEnabled != true))))
            if enabled {
                Toggle(isOn:Binding(get:{state.sudoFaceEnabled == true},set:{ _ in faceChange = true; change = true })) {
                    Label("允许 sudo 使用人脸",systemImage:"faceid")
                    Text(state.faceEnrolled == true ? "点按「使用人脸」后，识别通过即批准本次请求。" : "请先录入人脸。")
                }.toggleStyle(.switch).disabled(state.faceEnrolled != true)
            }
        }
        .sheet(isPresented:$change,onDismiss:{ password = ""; error = ""; refresh() }) {
            VStack(spacing:14) {
                Image(systemName:"terminal").font(.largeTitle)
                Text((turningOff ? "关闭" : "启用") + (faceChange ? " sudo 人脸验证" : " sudo 快捷验证")).font(.title2.bold())
                Text(faceChange ? (turningOff ? "关闭后仍可通过图案或数字密码验证。" : "普通前摄可能被照片或视频骗过。启用后，已录入的人脸也能批准管理员命令。本机会单独加密保存授权用的人脸模板。关闭此项或移除人脸时删除。") : turningOff ? "恢复系统原有的终端验证方式。" : "开启后，知道图案或数字密码的人可以在此账户下执行管理员命令。请只批准你刚刚发起的请求。人脸需另行开启。")
                    .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                SecureField("当前账户的 macOS 登录密码",text:$password)
                if !error.isEmpty { Text(error).foregroundStyle(.red) }
                HStack {
                    Button("取消") { change = false }.keyboardShortcut(.cancelAction)
                    Button(turningOff ? "关闭" : "启用") {
                        let pw=password, cmd=action
                        password=""; busy=true
                        Task {
                            let reply=await Task.detached { UnlockService.send(cmd,password:pw) }.value
                            busy=false
                            if reply.ok { change=false } else { error=reply.message }
                        }
                    }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(password.isEmpty)
                }
            }.padding(24).frame(width:390).controlSize(.large).disabled(busy)
                .interactiveDismissDisabled(busy)
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.screensDidSleepNotification)) { _ in
                    password=""; change=false
                }
        }
    }
}

struct TerminalPrompt: View {
    @State private var state: Reply?
    @State private var pin = false
    @State private var digits = ""
    @State private var busy = false
    @State private var error = ""
    @State private var scanning = false
    @State private var faceResult: Date?
    @State private var matched = false
    @State private var leaving = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    private let parent = getppid()
    private func face() {
        guard !busy else { return }
        faceResult=nil; matched=false; leaving=false
        busy=true; scanning=true; digits=""; error=""
        Task {
            let reply=await Task.detached { UnlockService.send("sudo_face_scan") }.value
            guard scanning, parent==getppid(), NSApp.isActive else { cancel() }
            matched=reply.ok
            faceResult=Date()
            if reply.ok {
                try? await Task.sleep(for:.milliseconds(reduced ? 220 : 430))
                if !reduced {
                    withAnimation(.easeOut(duration:0.14)) { leaving=true }
                    try? await Task.sleep(for:.milliseconds(145))
                }
                guard scanning, parent==getppid(), NSApp.isActive, !Task.isCancelled else { cancel() }
                // Complete only the still-live, foreground request the user tapped.
                let approval=await Task.detached { UnlockService.send("sudo_face_confirm") }.value
                if approval.ok { exit(0) }
                cancel()
            }
            try? await Task.sleep(for:.milliseconds(reduced ? 240 : 810))
            busy=false; scanning=false; error=reply.message
        }
    }
    private func cancel() -> Never {
        if !scanning { _ = UnlockService.send("sudo_cancel") }
        exit(0)
    }
    private func submit(_ value: String) {
        guard !busy, state?.ok == true else { return }
        digits=""; error=""; busy=true
        let cmd=pin ? "sudo_pin" : "sudo_pattern"
        Task {
            let reply=await Task.detached { UnlockService.send(cmd,secret:value) }.value
            if reply.ok { exit(0) }
            if reply.error != "wrong_secret" || (reply.cooldownRemaining ?? 0)>0 { cancel() }
            busy=false
            error=pin ? "数字密码不匹配" : "手势密码不匹配"
        }
    }
    var body: some View {
        VStack(spacing:12) {
            if let s=state, s.ok {
                Label("sudo 请求管理员权限",systemImage:"terminal").font(.title2.bold())
                Text("本机终端  ·  " + (s.terminal ?? "")).foregroundStyle(.secondary)
                if scanning {
                    EldenFaceIndicator(side:98, inset:20, resultAt:faceResult, matched:matched)
                        .frame(width:160, height:138).clipped()
                    Text(faceResult == nil ? "识别通过后将批准本次 sudo" : matched ? "验证通过" : "识别未通过")
                } else {
                    Text("仅在刚刚发起命令时验证，输入完成即批准。").font(.callout)
                    if s.pinEnabled == true && s.patternEnabled == true {
                        Picker("方式",selection:$pin) {
                            Text("手势密码").tag(false)
                            Text("数字密码").tag(true)
                        }.pickerStyle(.segmented).labelsHidden().frame(width:252)
                            .onChange(of:pin){ digits=""; error="" }
                    }
                    if pin {
                        UnlockDigits(digits:$digits,accept:submit)
                    } else {
                        EldenPatternGridView(gridSize:242,hideTrail:false,isDisabled:busy,isError:false,
                                             onBegin:{error=""}) { nodes in
                            if nodes.count>=4 {submit(nodes.map(String.init).joined(separator:"-"))}
                            else {error="至少连接 4 个点"}
                        }.padding(6).background(Color.indigo.gradient,in:RoundedRectangle(cornerRadius:26))
                    }
                    if s.sudoFaceEnabled == true {
                        Button(s.faceReady == true ? "使用人脸" : "请先用数字或手势密码验证",action:face)
                            .controlSize(.large).disabled(s.faceReady != true)
                    }
                }
                if !error.isEmpty { Text(error).foregroundStyle(.red) }
                Button("改用终端密码",action:{cancel()}).keyboardShortcut(.cancelAction).controlSize(.large)
            } else { ProgressView() }
        }
        .padding(22).frame(width:398,height:524)
        .opacity(leaving ? 0 : 1)
        .disabled(busy && !scanning)
        .task {
            let value=await Task.detached { UnlockService.send("sudo_status") }.value
            guard value.ok, value.terminal != nil, parent==getppid(), parent>1 else { exit(1) }
            pin=value.patternEnabled != true
            state=value
            NSApp.activate(ignoringOtherApps:true)
            try? await Task.sleep(for:.seconds(43))
            if !Task.isCancelled { cancel() }
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didResignActiveNotification)) { _ in
            if scanning { cancel() }
        }
        .onDisappear { cancel() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.screensDidSleepNotification)) { _ in cancel() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.sessionDidResignActiveNotification)) { _ in cancel() }
    }
}

struct UnlockDigits: View {
    @Binding var digits: String
    let accept: (String) -> Void
    var body: some View {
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

}
