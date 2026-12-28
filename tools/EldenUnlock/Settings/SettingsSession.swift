// SPDX-License-Identifier: BSD-2-Clause-Patent
import SwiftUI
import Combine

@MainActor
final class SettingsSession: ObservableObject {
    @Published private(set) var unlocked=false
    @Published private(set) var renewalMessage=""
    private var token=""
    private var pendingClose: Task<Void,Never>?
    private var expiration: Task<Void,Never>?
    private var epoch=0

    func lock() {
        epoch += 1
        expiration?.cancel()
        let notify=unlocked
        let oldToken=token
        token=""
        renewalMessage=""
        unlocked=false
        if notify {
            let prev = pendingClose
            pendingClose = Task.detached {
                await prev?.value
                _ = UnlockService.send("settings_close", session: oldToken)
            }
        }
    }
    private func renew() {
        expiration?.cancel()
        expiration=Task { [weak self] in
            try? await Task.sleep(for:.seconds(300))
            if !Task.isCancelled {self?.lock()}
        }
    }
    func perform(_ command: String,password: String,secret: String="",scope: String="") async -> Reply {
        let generation=epoch
        let expired=Reply(ok:false,error:"session_expired")
        if !unlocked {
            guard !password.isEmpty else {return expired}
            await pendingClose?.value
            guard generation==epoch else {return expired}
            pendingClose=nil
            var reply=await Task.detached {UnlockService.send("settings_open",password:password)}.value
            guard generation==epoch else {return expired}
            guard reply.ok, let key=reply.settingsKey, key.count==64 else {return reply}
            token=key
            reply.settingsKey=nil
            var outcomes=[String]()
            if let ok=reply.renewedSudo {outcomes.append(ok ? "sudo 人脸授权已恢复。" : "sudo 人脸授权恢复失败，请重新验证。")}
            if let ok=reply.renewedAdmin {outcomes.append(ok ? "管理员人脸授权已恢复。" : "管理员人脸授权恢复失败，请重新验证。")}
            renewalMessage=outcomes.joined(separator:"\n")
            unlocked=true
            renew()
            if command=="settings_open" {return reply}
        }
        if command=="settings_open" {return Reply(ok:true)}
        let key=token
        let reply=await Task.detached {
            UnlockService.send(command,secret:secret,scope:scope,session:key)
        }.value
        guard generation==epoch else {return expired}
        if reply.error=="session_expired" || reply.error=="unauthorized" || reply.error=="desktop_unavailable" {lock()}
        else if reply.ok {renew()}
        return reply
    }
}

struct SessionUnlock: View {
    @EnvironmentObject var session: SettingsSession
    @Environment(\.dismiss) private var dismiss
    @State private var password=""
    @State private var busy=false
    @State private var error=""
    var body: some View {
        VStack(spacing:16) {
            Image(systemName:"lock.open").font(.largeTitle)
            Text("解锁设置").font(.title2.bold())
            Text("验证一次即可连续更改设置。关闭窗口、熄屏、切换用户或 5 分钟未更改设置后自动锁定。若服务更新，验证时会一并恢复之前已开启的人脸授权。")
                .fixedSize(horizontal:false,vertical:true).foregroundStyle(.secondary)
            SecureField("当前账户的 macOS 登录密码",text:$password)
            if !error.isEmpty {Text(error).foregroundStyle(.red)}
            HStack {
                Button("取消"){dismiss()}.keyboardShortcut(.cancelAction)
                Spacer()
                if busy {ProgressView().controlSize(.small)}
                Button("解锁") {
                    let pw=password
                    password=""; busy=true
                    Task {
                        let reply=await session.perform("settings_open",password:pw)
                        busy=false
                        if reply.ok {dismiss()} else {error=reply.message}
                    }
                }.keyboardShortcut(.defaultAction).disabled(password.isEmpty)
            }
        }.controlSize(.large).padding(24).frame(width:388).disabled(busy)
            .interactiveDismissDisabled(busy)
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.screensDidSleepNotification)) { _ in
                password=""; dismiss()
            }
    }
}
