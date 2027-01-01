// SPDX-License-Identifier: BSD-2-Clause-Patent
// Official sample plugin: watches built-in display rotation and shows a smooth non-activating
// orientation HUD via EldenStatus's `ui.overlay` capability (zero in-process injection).
import AppKit
import CoreGraphics
import Darwin
import Foundation

final class BrokerClient {
    private let fd: Int32
    private var buf = Data()
    private var readSource: DispatchSourceRead?
    var onAction: ((String, String, Any?) -> Void)?

    init?() {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["ELDEN_BROKER_SOCK"],
              let pid = env["ELDEN_PLUGIN_ID"],
              let token = env["ELDEN_PLUGIN_TOKEN"] else { return nil }
        let s = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen + 1) { dst in
                _ = strncpy(dst, path, maxLen); dst[maxLen] = 0
            }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { Darwin.close(s); return nil }
        var one: Int32 = 1
        _ = Darwin.setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        self.fd = s
        send(["id": "hello", "method": "hello", "params": ["plugin_id": pid, "token": token]])
        startReading()
    }

    func send(_ obj: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(0x0A)
        data.withUnsafeBytes { raw in _ = Darwin.write(fd, raw.baseAddress!, data.count) }
    }

    private func startReading() {
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            var tmp = [UInt8](repeating: 0, count: 4096)
            let n = Darwin.read(self.fd, &tmp, tmp.count)
            if n <= 0 { _exit(0) }
            self.buf.append(contentsOf: tmp[0..<n])
            while let nl = self.buf.firstIndex(of: 0x0A) {
                let line = self.buf.subdata(in: self.buf.startIndex..<nl)
                self.buf.removeSubrange(self.buf.startIndex...nl)
                guard let msg = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
                if (msg["event"] as? String) == "ui.action", let p = msg["params"] as? [String: Any] {
                    let reqId = (msg["id"] as? String) ?? ""
                    let actionId = (p["action_id"] as? String) ?? ""
                    self.onAction?(reqId, actionId, p["value"])
                }
            }
        }
        src.resume()
        readSource = src
    }
}

@MainActor
final class RotationHUDController: NSObject, NSApplicationDelegate {
    private var broker: BrokerClient?
    private var parentWatcher: DispatchSourceProcess?
    private var hudEnabled = true
    private var lastRotationDeg: Int = -1

    private func builtInRotationDegrees() -> Int {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return 0 }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return 0 }
        let target = ids.first(where: { CGDisplayIsBuiltin($0) != 0 }) ?? ids[0]
        return Int(round(CGDisplayRotation(target))) % 360
    }

    private func label(for deg: Int) -> (title: String, symbol: String) {
        switch (deg % 360 + 360) % 360 {
        case 90:  return ("横屏（90°）", "ipad.landscape")
        case 180: return ("倒置竖屏（180°）", "ipad")
        case 270: return ("反向横屏（270°）", "ipad.landscape")
        default:  return ("竖屏（0°）", "ipad")
        }
    }

    private func pushCard() {
        let info = label(for: lastRotationDeg)
        broker?.send(["id": UUID().uuidString, "method": "ui.card.set", "params": [
            "title": "屏幕旋转方向 HUD",
            "symbol": "rotate.right",
            "placement": "plugins_page",
            "items": [
                ["kind": "metric", "symbol": info.symbol, "title": "当前屏幕方向", "value": info.title, "tone": "blue"],
                ["kind": "toggle", "id": "hud_enabled", "symbol": "sparkles.rectangle.stack",
                 "title": "旋转时弹出方向提示浮层", "subtitle": "通过宿主 ui.overlay 渲染，无焦点抢占",
                 "bool_value": hudEnabled],
                ["kind": "button", "id": "preview_hud", "symbol": "eye",
                 "title": "预览当前方向提示", "button_title": "预览"],
            ],
        ]])
    }

    private func showOrientationHUD(for deg: Int) {
        let info = label(for: deg)
        broker?.send(["id": UUID().uuidString, "method": "ui.overlay.show", "params": [
            "title": info.title,
            "subtitle": "屏幕方向已切换",
            "symbol": info.symbol,
            "duration_ms": 1400,
        ]])
    }

    @objc private func screenParametersChanged(_ note: Notification) {
        let deg = builtInRotationDegrees()
        guard deg != lastRotationDeg else { return }
        lastRotationDeg = deg
        pushCard()
        if hudEnabled { showOrientationHUD(for: deg) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Darwin.signal(SIGPIPE, SIG_IGN)
        let ppid = getppid()
        if ppid > 1 {
            let src = DispatchSource.makeProcessSource(identifier: ppid, eventMask: .exit, queue: .main)
            src.setEventHandler { _exit(0) }
            src.resume()
            parentWatcher = src
        }
        guard let client = BrokerClient() else { _exit(1) }
        broker = client
        lastRotationDeg = builtInRotationDegrees()
        client.onAction = { [weak self] reqId, actionId, value in
            guard let self else { return }
            if !reqId.isEmpty { self.broker?.send(["id": reqId, "ok": true]) }
            switch actionId {
            case "hud_enabled":
                self.hudEnabled = (value as? Bool) ?? !self.hudEnabled
                self.pushCard()
            case "preview_hud":
                self.showOrientationHUD(for: self.lastRotationDeg)
            default: break
            }
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(screenParametersChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        pushCard()
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let ctrl = RotationHUDController()
    app.delegate = ctrl
    app.run()
}
