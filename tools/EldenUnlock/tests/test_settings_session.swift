// SPDX-License-Identifier: BSD-2-Clause-Patent
// Build with SettingsSession.swift alone. Never connect to the real daemon.
import Foundation

struct Reply: Sendable {
    let ok: Bool
    var error: String?
    var settingsKey: String?
    var renewedSudo, renewedAdmin: Bool?
    var message: String {error ?? ""}
}
enum UnlockService {
    static let lock = NSLock()
    static nonisolated(unsafe) var events: [String] = []
    static let key=String(repeating:"x",count:64)
    static func resetEvents() {
        lock.withLock { events.removeAll() }
    }
    static func snapshotEvents() -> [String] {
        lock.withLock { events }
    }
    static func send(_ command: String,secret: String="",password: String="",
                     scope: String="",session: String="") -> Reply {
        if command=="settings_close" {
            usleep(20_000)
            lock.withLock { events.append("close:\(session)") }
            return Reply(ok:true)
        }
        if command=="settings_open" {
            guard password=="fixture" else {return Reply(ok:false,error:"wrong_password")}
            lock.withLock { events.append("open") }
            return Reply(ok:true,settingsKey:key,renewedSudo:false,renewedAdmin:true)
        }
        precondition(password.isEmpty)
        precondition(session==key)
        if command=="sleep" {return Reply(ok:false,error:"desktop_unavailable")}
        if command=="expire" {return Reply(ok:false,error:"session_expired")}
        return Reply(ok:command=="sudo_enable" || command=="admin_enable" || command=="setup_pin")
    }
}
@main struct TestSession {
    @MainActor static func main() async {
        let s=SettingsSession()
        var r=await s.perform("sudo_enable",password:"")
        precondition(!r.ok && !s.unlocked)
        r=await s.perform("sudo_enable",password:"incorrect")
        precondition(!r.ok && !s.unlocked)
        r=await s.perform("sudo_enable",password:"fixture")
        precondition(r.ok && s.unlocked)
        r=await s.perform("admin_enable",password:"",scope:"finder")
        precondition(r.ok && s.unlocked)
        r=await s.perform("setup_pin",password:"",secret:"1234")
        precondition(r.ok && s.unlocked)
        r=await s.perform("expire",password:"")
        precondition(!r.ok && !s.unlocked)
        r=await s.perform("settings_open",password:"fixture")
        precondition(r.ok && s.unlocked)
        precondition(r.settingsKey==nil && r.renewedSudo==false && r.renewedAdmin==true)
        precondition(s.renewalMessage.contains("sudo 人脸授权恢复失败") && s.renewalMessage.contains("管理员人脸授权已恢复"))
        // Lock immediately followed by re-open must await settings_close before settings_open.
        UnlockService.resetEvents()
        s.lock()
        r=await s.perform("settings_open",password:"fixture")
        precondition(r.ok && s.unlocked)
        precondition(UnlockService.snapshotEvents() == ["close:\(UnlockService.key)", "open"])
        s.lock()
        r=await s.perform("admin_enable",password:"",scope:"preferences")
        precondition(!r.ok && !s.unlocked)
        r=await s.perform("settings_open",password:"fixture")
        precondition(r.ok && s.unlocked)
        r=await s.perform("sleep",password:"")
        precondition(r.error=="desktop_unavailable" && !s.unlocked)
        print("PASS: settings verification reuse, invalidation, close ordering and explicit lock")
    }
}
