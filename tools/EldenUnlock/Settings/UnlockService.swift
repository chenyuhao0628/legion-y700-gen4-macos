// SPDX-License-Identifier: BSD-2-Clause-Patent
import Darwin
import Foundation

struct Reply: Decodable, Sendable {
    let ok: Bool
    var error: String?
    var pinEnabled, patternEnabled, faceAvailable, faceEnrolled, faceReady: Bool?
    var defaultMode: String?
    var authdbEnabled, authdbAutoEnabled, authdbPluginInstalled, isAdmin, vaultCorrupt: Bool?
    var sudoFaceEnabled, sudoEnabled, sudoAvailable, sudoConflict: Bool?
    var terminal: String?
    var renewSudo, renewAdmin: Bool?
    var renewedSudo, renewedAdmin: Bool?
    var settingsKey: String?
    var adminGroups: [String:Int]?
    var adminAvailable, adminFace: Bool?
    var verifiedUID: UInt32?
    var cooldownRemaining: Int?

    var message: String {
        switch error {
        case "session_expired": return "设置已锁定，请重新验证账户密码。"
        case "admin_config": return "授权配置与预期不一致。请刷新状态，若显示需要恢复，请先关闭对应项目。"
        case "admin_required": return "此项仅限本机管理员账户更改。"
        case "plugin_missing": return "未找到登录窗口锁屏插件（EldenUnlockPlugin.bundle），请重新安装解锁工具。"
        case "vault_missing": return "请先设置数字密码或手势密码。"
        case "authdb_enable_failed": return "启用登录窗口触控锁屏失败，系统登录配置未更改。"
        case "authdb_disable_failed": return "恢复系统原生登录窗口失败，请检查原厂备份或刷新重试。"
        case "sudo_config": return "无法安全更新 sudo 配置，已保留原文件。"
        case "face_cleanup": return "无法清除旧的人脸授权。请刷新状态并重试，清除前无法重新启用。"
        case "wrong_password": return "账户密码不正确，请重试。"
        case "wrong_secret": return "密码或图案不匹配，请重试。"
        case "locked_out": return "请稍后再试，或先用系统密码登录。"
        case "unauthorized": return "无法确认应用身份，请从「应用程序」打开已安装的 EldenUnlock。"
        case "desktop_unavailable": return "无法确认当前桌面和屏幕状态。请解锁平板并在屏幕亮起后刷新。"
        case "wrong_user": return "请切换到已设置解锁的账户。"
        case "face_manual": return "请改用手势或数字密码，验证通过后可再次使用人脸。"
        case "expired": return "请求已过期，请重新验证。"
        case "face_setup": return "请打开 EldenUnlock 并解锁设置，以更新人脸授权。"
        case "face_move": return "没有检测到转头动作，请慢慢向左右转头。"
        case "face_missing": return "未检测到清晰的人脸，请调整光线后重试。"
        case "face_multiple": return "画面中只能有一个人。"
        case "face_different": return "请保持同一张脸在画面内。"
        case "face_camera": return "前摄不可用，请关闭占用相机的应用。"
        case "face_cancel": return "录入已取消。"
        case "face_unavailable": return "未完成录入，请刷新后检查人脸状态。"
        case "remove_face_first": return "请先移除人脸，再更改图案。"
        case "vault_corrupt": return "无法读取解锁配置，已停止更改。"
        case "save_failed": return "保存失败，原设置未更改。"
        case "unknown_command": return "请更新平板的 EldenUnlock 服务。"
        case "unlock_not_installed": return "尚未安装触控锁屏系统组件，请在 EldenCenter 的「组件与自启」页安装「EldenUnlock 触控锁屏」。"
        case "daemon_not_registered": return "解锁后台服务尚未注册，请到「组件与自启」页选择「开启解锁服务」或「修复…」。"
        case "daemon_not_running": return "解锁后台服务（elden-unlockd）当前未运行，请检查「系统设置 → 通用 → 登录项与扩展」或在 EldenCenter 中开启后台服务后刷新。"
        default: return "无法确认解锁服务状态，请刷新后重试。"
        }
    }
}

// The sending thread owns close(). Shutdown interrupts a blocked read without
// risking a second close on a descriptor that has since been reused.
final class EnrollmentRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var socketFD: Int32 = -1

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func attach(_ fd: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        socketFD = fd
        return true
    }
    func detach() {
        lock.lock()
        socketFD = -1
        lock.unlock()
    }
    func cancel() {
        lock.lock()
        cancelled = true
        if socketFD >= 0 { shutdown(socketFD, SHUT_RDWR) }
        lock.unlock()
    }
}

enum UnlockService {
    static func classifyConnectFailure(errnoValue: Int32, pluginInstalled: Bool, daemonPlistExists: Bool) -> String? {
        guard errnoValue == ENOENT || errnoValue == ECONNREFUSED else { return nil }
        if !pluginInstalled { return "unlock_not_installed" }
        if !daemonPlistExists { return "daemon_not_registered" }
        return "daemon_not_running"
    }

    // Use the existing system daemon. Never pass credentials to a shell or argv.
    static func send(_ command: String, secret: String = "", password: String = "", scope: String = "", session: String = "",
                     enrollment: EnrollmentRequest? = nil) -> Reply {
        if enrollment?.isCancelled == true { return Reply(ok:false,error:"face_cancel") }
        let failed = Reply(ok: false)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return failed }
        defer { close(fd) }
        var one: Int32 = 1
        var wait = timeval(tv_sec: 18, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        for option in [SO_SNDTIMEO, SO_RCVTIMEO] {
            setsockopt(fd, SOL_SOCKET, option, &wait, socklen_t(MemoryLayout<timeval>.size))
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        addr.sun_len = UInt8(size)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: "/var/run/org.elden.unlock.sock".utf8)
        }
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
        }
        if result != 0 {
            let err = errno
            let fm = FileManager.default
            let code = classifyConnectFailure(
                errnoValue: err,
                pluginInstalled: fm.fileExists(atPath: "/Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle"),
                daemonPlistExists: fm.fileExists(atPath: "/Library/LaunchDaemons/org.elden.unlockd.plist")
            )
            return Reply(ok: false, error: code)
        }
        var uid = uid_t.max, gid = gid_t.max
        guard getpeereid(fd, &uid, &gid) == 0, uid == 0 else { return failed }
        if enrollment?.attach(fd) == false { return Reply(ok:false,error:"face_cancel") }
        defer { enrollment?.detach() }
        var body = ["cmd":command]
        if !scope.isEmpty { body["scope"] = scope }
        if !session.isEmpty { body["session"] = session }
        if !secret.isEmpty { body["secret"] = secret }
        if !password.isEmpty { body["password"] = password }
        guard var data = try? JSONEncoder().encode(body) else { return failed }
        data.append(10)
        defer { data.resetBytes(in: 0..<data.count) }
        let sent = data.withUnsafeBytes { buf -> Bool in
            var offset = 0
            while offset < buf.count {
                let n = write(fd, buf.baseAddress!.advanced(by: offset), buf.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
        guard sent else { return failed }
        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 2048)
        while response.count < 16384 {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return failed }
            response.append(contentsOf: chunk.prefix(n))
            if response.last == 10 { return (try? JSONDecoder().decode(Reply.self, from: response)) ?? failed }
        }
        return failed
    }
}
