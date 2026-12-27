// SPDX-License-Identifier: BSD-2-Clause-Patent
import SwiftUI

private struct AdminPrompt: View {
    let right: String
    let title: String
    let source: String
    let session: String
    let finish: (UInt32) -> Void
    @State private var status: Reply?
    @State private var pin = false
    @State private var digits = ""
    @State private var busy = false
    @State private var error = ""
    @State private var scanning = false
    @State private var resultAt: Date?
    @State private var matched = false
    @State private var leaving = false
    @State private var done = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    private func send(_ command: String, _ value: String = "") async -> Reply {
        let scope=right, id=session
        return await Task.detached {
            UnlockService.send(command, secret:value, scope:scope, session:id)
        }.value
    }
    private func end(_ result: UInt32) {
        guard !done else { return }
        done=true
        digits=""
        finish(result)
    }
    private func verify(_ value: String? = nil) {
        guard !done, !busy, status?.ok == true else { return }
        let face=value == nil
        busy=true; digits=""; error=""; scanning=face; resultAt=nil; matched=false
        Task {
            let reply=await send(face ? "admin_scan" : pin ? "admin_pin" : "admin_pattern",value ?? "")
            guard !done else { return }
            if face {
                resultAt=Date()
                matched=reply.ok && reply.verifiedUID != nil
                try? await Task.sleep(for:.milliseconds(reduced ? 220 : matched ? 430 : 810))
                if matched && !reduced {
                    withAnimation(.easeOut(duration:0.14)) { leaving=true }
                    try? await Task.sleep(for:.milliseconds(145))
                }
            }
            guard !done else { return }
            if reply.ok, let uid=reply.verifiedUID { end(uid); return }
            if reply.error == "expired" || reply.error == "use_password" ||
                (reply.cooldownRemaining ?? 0)>0 { end(0); return }
            if reply.error == "face_manual" {status?.adminFace=false}
            busy=false; scanning=false
            error=reply.error == "wrong_secret" && pin ? "数字密码不正确" : reply.message
        }
    }
    var body: some View {
        VStack(spacing:12) {
            if let status {
                Label(title,systemImage:"lock.shield").font(.title2.bold())
                Text(source).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                Text(right).font(.caption.monospaced()).foregroundStyle(.secondary)
                if scanning {
                    EldenFaceIndicator(side:98,inset:20,resultAt:resultAt,matched:matched)
                        .frame(width:160,height:138).clipped()
                    Text(resultAt == nil ? "识别通过后将批准本次请求" : matched ? "验证通过" : "识别未通过")
                } else {
                    VStack(spacing:10) {
                        if status.pinEnabled == true && status.patternEnabled == true {
                            Picker("方式",selection:$pin) {
                                Text("手势密码").tag(false)
                                Text("数字密码").tag(true)
                            }.pickerStyle(.segmented).labelsHidden().frame(width:252)
                                .onChange(of:pin){ digits=""; error="" }
                        }
                        if pin {
                            UnlockDigits(digits:$digits,accept:{verify($0)})
                        } else {
                            EldenPatternGridView(gridSize:232,hideTrail:false,isDisabled:busy,isError:false,
                                                 onBegin:{error=""}) { nodes in
                                if nodes.count>=4 {verify(nodes.map(String.init).joined(separator:"-"))}
                                else {error="至少连接 4 个点"}
                            }.padding(6).background(Color.indigo.gradient,in:RoundedRectangle(cornerRadius:26))
                        }
                        if status.adminFace == true {
                            Button("使用人脸",systemImage:"faceid") { verify() }.controlSize(.large)
                        }
                    }.disabled(busy)
                }
                if !error.isEmpty {Text(error).foregroundStyle(.red)}
                HStack {
                    Button("取消") {end(.max)}.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("使用系统密码") {end(0)}
                }.controlSize(.large)
            } else {ProgressView()}
        }
        .frame(width:354,height:510).padding(22)
        .opacity(leaving ? 0 : 1)
        .task {
            let reply=await send("admin_status")
            guard reply.ok, reply.pinEnabled == true || reply.patternEnabled == true else {end(0);return}
            pin=reply.patternEnabled != true
            status=reply
            try? await Task.sleep(for:.seconds(50))
            if !Task.isCancelled {end(.max)}
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.screensDidSleepNotification)) { _ in end(.max) }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.sessionDidResignActiveNotification)) { _ in end(.max) }
        .onDisappear { done=true; digits="" }
    }
}

@_cdecl("EldenAdminView")
func adminView(_ right: NSString,_ title: NSString,_ source: NSString,_ id: NSString,
               _ finish: @escaping @convention(block) (UInt32)->Void) -> NSView {
    NSHostingView(rootView:AdminPrompt(right:right as String,title:title as String,source:source as String,
                                        session:id as String,finish:finish))
}

@_cdecl("EldenAdminCancel")
func adminCancel(_ right: NSString,_ session: NSString) {
    let scope=right as String, id=session as String
    Task.detached { _ = UnlockService.send("admin_cancel",scope:scope,session:id) }
}
