// SPDX-License-Identifier: BSD-2-Clause-Patent
import SwiftUI

private enum Scope: String, Identifiable, CaseIterable {
    case install, preferences, finder, extras, systemApps, face
    var id: String {rawValue}
    var title: String {
        switch self {
        case .install: "安装软件"
        case .preferences: "系统设置"
        case .finder: "访达文件操作"
        case .extras: "扩展操作"
        case .systemApps: "系统应用通用授权"
        case .face: "允许管理员授权使用人脸"
        }
    }
    var symbol: String {
        switch self {
        case .install: "shippingbox"
        case .preferences: "gearshape"
        case .finder: "folder.badge.gearshape"
        case .extras: "puzzlepiece.extension"
        case .systemApps: "lock.shield"
        case .face: "faceid"
        }
    }
    var subtitle: String {
        switch self {
        case .install: "软件包、字体与开发文档安装"
        case .preferences: "包括用户与群组、安全性、网络和启动磁盘等"
        case .finder: "在访达中手动更改受保护的文件"
        case .extras: "后台项目管理、辅助工具安装与字体移除"
        case .systemApps: "仅限安装器、系统设置和访达直接发起的请求"
        case .face: "仅用于上方已开启的项目，与 sudo 分开设置"
        }
    }
}

struct AdminSettings: View {
    @EnvironmentObject var session: SettingsSession
    let state: Reply
    let refresh: () -> Void
    @State private var selection: Scope?
    @State private var busy=false
    @State private var password=""
    @State private var error=""
    private func status(_ scope: Scope) -> Int {
        scope == .face ? (state.adminFace == true ? 1 : 0) : (state.adminGroups?[scope.rawValue] ?? 0)
    }
    private var hasAdmin: Bool {state.adminGroups?.values.contains(1) == true}
    private func canEnable(_ scope: Scope) -> Bool {
        state.adminAvailable == true && (state.pinEnabled == true || state.patternEnabled == true) &&
            (scope != .face || (state.faceEnrolled == true && hasAdmin))
    }
    private func change(_ scope: Scope) {
        let pw=password, action=status(scope)==0 ? "admin_enable":"admin_disable"
        password=""; busy=true
        Task {
            let reply=await session.perform(action,password:pw,scope:scope.rawValue)
            busy=false
            if reply.ok {selection=nil} else {error=reply.message}
        }
    }
    var body: some View {
        Section {
            ForEach(Scope.allCases) { scope in
                Toggle(isOn:Binding(get:{status(scope) != 0},set:{ _ in selection=scope })) {
                    Label(scope.title,systemImage:scope.symbol)
                    Text(status(scope)<0 ? "配置不完整，请先关闭以恢复系统验证" : scope.subtitle)
                }.toggleStyle(.switch).disabled(status(scope)==0 && !canEnable(scope))
            }
        } header: {Text("系统管理员授权")} footer: {
            Text(state.adminAvailable != true ? "未安装管理员验证组件。" :
                "支持的本机请求可以用手势或数字密码批准。需要账户原密码、专用凭证或其他管理员时，请使用系统验证。")
        }
        .sheet(item:$selection,onDismiss:{password=""; error=""; refresh()}) { scope in
            let disable=status(scope) != 0
            VStack(spacing:16) {
                Image(systemName:scope.symbol).font(.largeTitle)
                Text((disable ? "关闭" : "启用") + "「" + scope.title + "」").font(.title2.bold())
                Text(disable ? (scope == .face ? "删除管理员授权专用的人脸模板。锁屏和 sudo 不受影响。" : "恢复本项的系统授权规则，保留原有解锁方式。") :
                    scope == .face ? "普通前摄可能被照片或视频骗过。设备会单独加密保存授权用的人脸模板。点「使用人脸」后匹配成功即批准本次操作。" :
                    scope == .systemApps ? "此项会为三条通用管理员规则增加可选验证。仅安装器、系统设置和访达直接发起时可用。其他来源仍走系统验证。请仅批准刚刚亲自发起的请求。" :
                    "知道本机数字或手势密码的人也能批准这类管理员请求。请核对来源，仅批准你本人发起的操作。可随时关闭并恢复原规则。")
                    .fixedSize(horizontal:false,vertical:true).foregroundStyle(.secondary)
                if !session.unlocked { SecureField("当前管理员的 macOS 登录密码",text:$password) }
                if !error.isEmpty {Text(error).foregroundStyle(.red).fixedSize(horizontal:false,vertical:true)}
                HStack {
                    Button("取消"){ selection=nil }.keyboardShortcut(.cancelAction)
                    Spacer()
                    if busy {ProgressView().controlSize(.small)}
                    Button(disable ? "关闭" : "启用"){change(scope)}.disabled(!session.unlocked && password.isEmpty)
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            }.controlSize(.large).padding(24).frame(width:400)
                .disabled(busy).interactiveDismissDisabled(busy)
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.screensDidSleepNotification)) { _ in
                    password=""; selection=nil
                }
        }
    }
}
