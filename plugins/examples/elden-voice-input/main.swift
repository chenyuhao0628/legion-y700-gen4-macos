// SPDX-License-Identifier: BSD-2-Clause-Patent
// Official sample plugin: offline TinyASR speech-to-text running out-of-process,
// inserting plain text strictly via EldenStatus Host Broker `input.insert_text`
// (host hard-blocks lockscreen & IsSecureEventInputEnabled password fields).
import AVFoundation
import Darwin
import Foundation

final class MicRecorder {
    private let engine = AVAudioEngine()
    private var samples: [Float] = []
    private let lock = NSLock()
    private var rate: Double = 0
    private(set) var recording = false

    func start() throws {
        guard !recording else { return }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        rate = format.sampleRate
        guard rate >= 8000, rate <= 384000, format.channelCount > 0,
              format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else {
            throw SpeechFailure.capture
        }
        samples.removeAll(keepingCapacity: true)
        let limit = Int(rate * 60)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, _ in
            guard let self, let ch = buf.floatChannelData?[0] else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            let count = min(limit - self.samples.count, Int(buf.frameLength))
            if count > 0 {
                self.samples.append(contentsOf: UnsafeBufferPointer(start: ch, count: count))
            }
        }
        do {
            try engine.start()
            recording = true
        } catch {
            input.removeTap(onBus: 0)
            throw SpeechFailure.capture
        }
    }

    func stop() -> SpeechAudio {
        guard recording else { return SpeechAudio(samples: [], rate: 16000) }
        recording = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        lock.lock()
        let out = SpeechAudio(samples: samples, rate: rate)
        samples.removeAll()
        lock.unlock()
        return out
    }
}

@main
struct VoiceInputPlugin {
    static func main() { run() }

    nonisolated private static func run() {
        Darwin.signal(SIGPIPE, SIG_IGN)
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
        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        let ppid = getppid()
        if ppid > 1 {
            let watcher = DispatchSource.makeProcessSource(identifier: ppid, eventMask: .exit, queue: .global())
            watcher.setEventHandler { _exit(0) }
            watcher.resume()
        }

        let sendLock = NSLock()
        func send(_ obj: [String: Any]) {
            guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
            data.append(0x0A)
            sendLock.lock()
            data.withUnsafeBytes { raw in _ = Darwin.write(fd, raw.baseAddress!, data.count) }
            sendLock.unlock()
        }

        let recorder = MicRecorder()
        let langs = ["auto", "zh-Hans", "en"]
        var langIdx = 0
        var statusText = "就绪（点击开始离线录音）"
        var statusTone = "secondary"
        var busy = false

        func pushCard() {
            let btnTitle = recorder.recording ? "停止并转写" : (busy ? "识别中…" : "开始录音")
            send(["id": UUID().uuidString, "method": "ui.card.set", "params": [
                "title": "离线语音输入 (TinyASR)",
                "symbol": "waveform",
                "placement": "plugins_page",
                "items": [
                    ["kind": "metric", "symbol": "mic.fill", "title": "当前状态", "value": statusText, "tone": statusTone],
                    ["kind": "segmented", "id": "lang", "symbol": "globe", "title": "识别语言",
                     "options": ["自动", "中文", "English"], "int_value": langIdx],
                    ["kind": "button", "id": "record_toggle", "symbol": recorder.recording ? "stop.circle.fill" : "record.circle",
                     "title": "录音后自动插入光标处", "button_title": btnTitle],
                    ["kind": "note", "title": "仅在非锁屏、非密码输入框下允许插入纯文本。"],
                ],
            ]])
        }

        func showHUD(_ title: String, subtitle: String? = nil, symbol: String = "waveform", ms: Int = 1800) {
            var p: [String: Any] = ["title": title, "symbol": symbol, "duration_ms": ms]
            if let subtitle { p["subtitle"] = subtitle }
            send(["id": UUID().uuidString, "method": "ui.overlay.show", "params": p])
        }

        send(["id": "hello", "method": "hello", "params": ["plugin_id": pluginId, "token": token]])
        pushCard()

        let fh = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var buf = Data()
        while true {
            let chunk = fh.availableData
            if chunk.isEmpty { break }
            buf.append(chunk)
            while let nl = buf.firstIndex(of: 0x0A) {
                let line = buf.subdata(in: buf.startIndex..<nl)
                buf.removeSubrange(buf.startIndex...nl)
                guard let msg = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
                if (msg["event"] as? String) == "ui.action", let p = msg["params"] as? [String: Any] {
                    if let rid = msg["id"] as? String { send(["id": rid, "ok": true]) }
                    switch p["action_id"] as? String {
                    case "lang":
                        if let v = p["value"] as? Int, langs.indices.contains(v) {
                            langIdx = v
                            pushCard()
                        }
                    case "record_toggle":
                        if busy { continue }
                        if !recorder.recording {
                            do {
                                try recorder.start()
                                statusText = "录音中…"
                                statusTone = "red"
                                pushCard()
                                showHUD("正在离线录音…", subtitle: "说完后点「停止并转写」", symbol: "mic.fill", ms: 2000)
                            } catch {
                                statusText = "麦克风不可用"
                                statusTone = "orange"
                                pushCard()
                                showHUD("无法启动录音", subtitle: "请检查麦克风权限或设备", symbol: "mic.slash", ms: 2200)
                            }
                        } else {
                            let audio = recorder.stop()
                            let lang = langs[langIdx]
                            busy = true
                            statusText = "正在离线识别…"
                            statusTone = "blue"
                            pushCard()
                            DispatchQueue.global(qos: .userInitiated).async {
                                do {
                                    let text = try TinyRecognizer.transcribe(audio, language: lang)
                                    send(["id": "insert-\(UUID().uuidString)", "method": "input.insert_text", "params": ["text": text]])
                                    statusText = "已识别 \(text.count) 字"
                                    statusTone = "green"
                                    showHUD("语音已输入", subtitle: String(text.prefix(40)), symbol: "checkmark.circle.fill", ms: 2000)
                                } catch {
                                    statusText = "未识别到语音或缺少离线模型"
                                    statusTone = "orange"
                                    showHUD("离线识别未完成", subtitle: "\(error)", symbol: "exclamationmark.triangle", ms: 2200)
                                }
                                busy = false
                                pushCard()
                            }
                        }
                    default: break
                    }
                }
            }
        }
    }
}
