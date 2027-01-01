// SPDX-License-Identifier: BSD-2-Clause-Patent
// Each optional desktop extension has its own broker connection and child processes.
import AppKit
import Darwin
import Foundation

final class DesktopPlugin {
    private let env = ProcessInfo.processInfo.environment
    private let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    private var input = Data()
    private var reader: DispatchSourceRead?
    private var termination: DispatchSourceSignal?
    private var clock: DispatchSourceTimer?
    private var children: [String: Process] = [:]
    private let role: String
    private let title: String
    private let assets: URL

    init() {
        guard let directory = env["ELDEN_PLUGIN_DIR"], let id = env["ELDEN_PLUGIN_ID"],
              let suffix = id.split(separator: "-").last else { exit(64) }
        let root = URL(fileURLWithPath: directory)
        assets = root
        role = String(suffix)
        guard let data = try? Data(contentsOf: root.appendingPathComponent("manifest.json")),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = manifest["name"] as? String else { exit(65) }
        title = name
    }

    private func send(_ id: String, _ method: String, _ params: [String: String]) {
        guard var data = try? JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params]) else {
            stop(65)
        }
        data.append(10)
        let count = data.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
        if count != data.count { stop(74) }
    }

    func start() throws {
        guard fd >= 0, let path = env["ELDEN_BROKER_SOCK"],
              let id = env["ELDEN_PLUGIN_ID"], let token = env["ELDEN_PLUGIN_TOKEN"] else { exit(64) }
        try FileManager.default.createDirectory(at: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/EldenDesktopExtras"), withIntermediateDirectories: true)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let length = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < length else { exit(64) }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let result = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { exit(69) }
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let signalSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        signalSource.setEventHandler { self.stop(0) }
        termination = signalSource
        signalSource.resume()
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { self.receive() }
        reader = source
        source.resume()
        send("hello", "hello", ["plugin_id": id, "token": token])
    }

    private func receive() {
        var buffer = [UInt8](repeating: 0, count: 8192)
        let size = Darwin.read(fd, &buffer, buffer.count)
        guard size > 0 else { stop(0) }
        input.append(contentsOf: buffer.prefix(size))
        while let end = input.firstIndex(of: 10) {
            let line = input.prefix(upTo: end)
            input.removeSubrange(...end)
            guard let msg = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { stop(65) }
            if msg["ok"] as? Bool == false { stop(77) }
            if msg["id"] as? String == "hello", msg["ok"] as? Bool == true {
                if role == "gestures" { launch("strip") }
                if role == "windows" { launch("windows") }
                if role == "tone" {
                    let timer = DispatchSource.makeTimerSource(queue: .main)
                    timer.setEventHandler { self.launch("tick") }
                    timer.schedule(deadline: .now(), repeating: 60)
                    clock = timer
                    timer.resume()
                }
                send("panel", "ui.panel.set", ["title": title, "mode": "window", "button_title": "打开"])
            } else if msg["event"] as? String == "ui.panel.open" {
                launch(role)
            }
        }
    }

    private func launch(_ name: String) {
        if let running = children[name], running.isRunning {
            if name != "tick" {
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name("org.elden.desktop.reopen." + name), object: nil, userInfo: nil, deliverImmediately: true)
            }
            return
        }
        let child = Process()
        if name == "tick" || name == "restore" {
            child.executableURL = URL(fileURLWithPath: "/bin/bash")
            child.arguments = [assets.appendingPathComponent("tone.sh").path, name]
        } else {
            child.executableURL = assets.appendingPathComponent(name + ".app/Contents/MacOS/applet")
        }
        child.environment = env.filter { !$0.key.hasPrefix("ELDEN_PLUGIN_") && $0.key != "ELDEN_BROKER_SOCK" }
        child.terminationHandler = { process in
            DispatchQueue.main.async {
                guard self.children[name] === process else { return }
                self.children.removeValue(forKey: name)
                if name == "strip" || name == "windows" { self.stop(70) }
                if process.terminationStatus != 0 {
                    NSLog("Desktop plugin %@ exited with status %d", name, process.terminationStatus)
                }
            }
        }
        do {
            try child.run()
            children[name] = child
        } catch { stop(69) }
    }

    private func stop(_ status: Int32) -> Never {
        clock?.cancel()
        for child in children.values where child.isRunning {
            if let app = NSRunningApplication(processIdentifier: child.processIdentifier) {
                app.terminate()
            } else {
                child.terminate()
            }
        }
        let deadline = Date().addingTimeInterval(0.55)
        while children.values.contains(where: { $0.isRunning }) && Date() < deadline {
            usleep(10_000)
        }
        for child in children.values where child.isRunning {
            kill(child.processIdentifier, SIGKILL)
        }
        if clock != nil {
            clock = nil
            launch("restore")
        }
        close(fd)
        exit(status)
    }
}

let plugin = DesktopPlugin()
try plugin.start()
dispatchMain()
