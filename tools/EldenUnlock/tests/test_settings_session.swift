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
    static let key=String(repeating:"x",count:64)
    static let closed=DispatchSemaphore(value:0)
    static func send(_ command: String,secret: String="",password: String="",
                     scope: String="",session: String="") -> Reply {
        if command=="settings_open" {
            if password=="reopen" {
                precondition(closed.wait(timeout:.now()) == .success)
                return Reply(ok:true,settingsKey:key,renewedSudo:false,renewedAdmin:true)
            }
            guard password=="fixture" else {return Reply(ok:false,error:"wrong_password")}
            return Reply(ok:true,settingsKey:key)
        }
        precondition(password.isEmpty)
        if command=="settings_close" {
            Thread.sleep(forTimeInterval:0.05)
            closed.signal()
            return Reply(ok:true)
        }
        precondition(session==key)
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
        r=await s.perform("settings_open",password:"reopen")
        precondition(r.ok && s.unlocked)
        precondition(r.settingsKey==nil && r.renewedSudo==false && r.renewedAdmin==true)
        precondition(s.renewalMessage.contains("sudo 人脸授权恢复失败") && s.renewalMessage.contains("管理员人脸授权已恢复"))
        s.lock()
        r=await s.perform("admin_enable",password:"",scope:"preferences")
        precondition(!r.ok && !s.unlocked)
        print("PASS: settings verification reuse, invalidation and explicit lock")
    }
}
