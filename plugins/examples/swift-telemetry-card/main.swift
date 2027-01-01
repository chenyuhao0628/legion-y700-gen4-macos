// SPDX-License-Identifier: BSD-2-Clause-Patent
// Minimal Swift plugin template (~70 lines) for EldenStatus Stage 3 Broker.
import Darwin
import Foundation

let env = ProcessInfo.processInfo.environment
guard let sockPath = env["ELDEN_BROKER_SOCK"],
      let pluginId = env["ELDEN_PLUGIN_ID"],
      let token = env["ELDEN_PLUGIN_TOKEN"] else { exit(1) }

let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
guard fd >= 0 else { exit(2) }
var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
    ptr.withMemoryRebound(to: CChar.self, capacity: maxLen + 1) { dst in
        _ = strncpy(dst, sockPath, maxLen); dst[maxLen] = 0
    }
}
guard withUnsafePointer(to: &addr, { ptr in
    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}) == 0 else { exit(3) }

// Exit cleanly if host terminates (prevents orphan processes).
let ppid = getppid()
if ppid > 1 {
    let watcher = DispatchSource.makeProcessSource(identifier: ppid, eventMask: .exit, queue: .global())
    watcher.setEventHandler { _exit(0) }
    watcher.resume()
}

func send(_ obj: [String: Any]) {
    guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
    data.append(0x0A)
    data.withUnsafeBytes { raw in _ = Darwin.write(fd, raw.baseAddress!, data.count) }
}

var showBarTag = false
var pct = 0, hz = 0
var watts = 0.0, cpuC = 0.0

func syncUI() {
    send(["id": UUID().uuidString, "method": "ui.card.set", "params": [
        "title": "示例遥测卡片",
        "symbol": "sparkles",
        "placement": "home",
        "items": [
            ["kind": "metric", "symbol": "bolt.fill", "title": "实时遥测（来自宿主）",
             "value": "\(pct)% · \(String(format: "%.1f", watts))W · \(hz)Hz", "tone": "green"],
            ["kind": "toggle", "id": "toggle_bar", "symbol": "menubar.rectangle",
             "title": "在顶部菜单栏显示 CPU 温度", "bool_value": showBarTag],
            ["kind": "button", "id": "show_hud", "symbol": "bell.badge",
             "title": "测试无焦点视觉浮层", "button_title": "弹出 HUD"],
        ],
    ]])
    send(["id": UUID().uuidString, "method": "ui.statusbar.set",
          "params": ["text": showBarTag ? "CPU \(Int(round(cpuC)))°C" : ""]])
}

send(["id": "hello", "method": "hello", "params": ["plugin_id": pluginId, "token": token]])
send(["id": "init", "method": "telemetry.get"])

let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
var buffer = Data()
while true {
    let chunk = handle.availableData
    if chunk.isEmpty { break }
    buffer.append(chunk)
    while let nl = buffer.firstIndex(of: 0x0A) {
        let line = buffer.subdata(in: buffer.startIndex..<nl)
        buffer.removeSubrange(buffer.startIndex...nl)
        guard let msg = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
        if (msg["id"] as? String) == "init", let r = msg["result"] as? [String: Any] {
            pct = r["battery_percent"] as? Int ?? pct
            hz = r["refresh_hz"] as? Int ?? hz
            watts = r["display_power_w"] as? Double ?? watts
            cpuC = r["cpu_temp_c"] as? Double ?? cpuC
            syncUI()
        } else if (msg["event"] as? String) == "telemetry.update", let p = msg["params"] as? [String: Any] {
            pct = p["battery_percent"] as? Int ?? pct
            hz = p["refresh_hz"] as? Int ?? hz
            watts = p["display_power_w"] as? Double ?? watts
            cpuC = p["cpu_temp_c"] as? Double ?? cpuC
            syncUI()
        } else if (msg["event"] as? String) == "ui.action", let p = msg["params"] as? [String: Any] {
            if let rid = msg["id"] as? String { send(["id": rid, "ok": true]) }
            switch p["action_id"] as? String {
            case "toggle_bar":
                showBarTag = (p["value"] as? Bool) ?? !showBarTag
                syncUI()
            case "show_hud":
                send(["id": UUID().uuidString, "method": "ui.overlay.show", "params": [
                    "title": "Swift 示例插件运行正常",
                    "subtitle": "\(pct)% · \(hz) Hz · 进程隔离零独立权限",
                    "symbol": "sparkles",
                    "duration_ms": 2000,
                ]])
            default: break
            }
        }
    }
}
