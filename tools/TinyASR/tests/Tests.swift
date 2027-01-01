// SPDX-License-Identifier: BSD-2-Clause-Patent
import AVFoundation
import Foundation

private final class TestMic: SpeechCapture {
    var listening = false
    func start() { precondition(!listening); listening = true }
    func stop() -> SpeechAudio {
        precondition(listening)
        listening = false
        return SpeechAudio(samples: [0], rate: 16000)
    }
}

@MainActor private final class TestField: DictationTarget {
    var focused = true
    var text = ""
    func valid() -> Bool { focused }
    func insert(_ value: String) { text += value }
}

@main struct SpeechTests {
    @MainActor private static func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor static func lifecycle() async throws {
        for pack in SpeechPack.all {
            let urls = pack.downloadURLs
            precondition(urls.first?.absoluteString == "https://elden.0v0.live/downloads/tinyasr/\(pack.sha256)/\(pack.file).gz")
            precondition(urls.dropFirst().map(\.host) == ["dkaraush.github.io", "raw.githubusercontent.com"])
        }
        let mic = TestMic(), field = TestField()
        let speech = Dictation(prepare: { _ in }, capture: { mic }, recognize: { _, _ in
            Thread.sleep(forTimeInterval: 0.06)
            return "hello"
        })
        func down() { speech.begin(language: "auto", target: field, valid: { true }) }
        down()
        speech.release()
        try await Task.sleep(for: .milliseconds(220))
        precondition(!mic.listening && field.text.isEmpty)
        for action in ["cancel", "late", "lost", "commit"] {
            down()
            try await waitUntil { mic.listening || !speech.active }
            precondition(mic.listening, "\(action): expected microphone start, got \(speech.state)")
            if action == "cancel" { speech.cancel() } else { speech.release() }
            if action == "late" { speech.cancel() }
            field.focused = action != "lost"
            if action == "late" {
                // Cancellation is synchronous. Give the discarded result time to arrive.
                try await Task.sleep(for: .milliseconds(180))
            } else {
                try await waitUntil { !speech.active }
            }
            precondition(!mic.listening && !speech.active && field.text == (action == "commit" ? "hello" : ""),
                         "\(action): unexpected dictation result in \(speech.state)")
            field.focused = true
        }
        print("PASS short press, cancellation, stale result, focus loss and one commit")
    }

    static func main() async throws {
        try await lifecycle()
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let codes = SpeechPack.models.flatMap(\.languages)
        precondition(Set(codes).count == codes.count && SpeechPack.models.count == 37)
        precondition(SpeechPack.required("auto").map(\.file) == ["silero_vad.onnx", "tinylid.bin", "zh.tzf", "en-ru-uk.tzf"])
        precondition(SpeechPack.required("zh-Hant").map(\.file) == ["silero_vad.onnx", "zh.tzf"])
        precondition(SpeechPack.required("en").count == 2 && SpeechPack.required("bad").isEmpty)
        let bad = root.appending(path: "bad")
        let short = Data("hello".utf8)
        let pack = SpeechPack(file: "test", languages: [], bytes: 5, download: 5,
                              sha256: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
        var attempts: [URL] = []
        try await pack.fetch(root: root) { request in
            let url = request.url!
            attempts.append(url)
            if url != pack.downloadURLs.last {
                precondition(request.timeoutInterval == 15)
                throw URLError(.timedOut)
            }
            precondition(request.timeoutInterval == URLRequest(url: url).timeoutInterval)
            try short.write(to: bad)
            return (bad, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        precondition(attempts == pack.downloadURLs && !FileManager.default.fileExists(atPath: bad.path))
        for cancellation in [CancellationError(), URLError(.cancelled)] as [Error] {
            attempts.removeAll()
            do {
                try await pack.fetch(root: root) { request in
                    attempts.append(request.url!)
                    throw cancellation
                }
                preconditionFailure("expected cancellation")
            } catch is CancellationError {}
            precondition(attempts == [pack.downloadURLs[0]])
        }
        print("PASS idle timeout fallback, final source defaults and no retries after cancellation")
        for bytes in ["", "world", "hello world"] {
            try Data(bytes.utf8).write(to: bad)
            do { try pack.install(bad, root: root); preconditionFailure() } catch SpeechFailure.corrupt {}
            let kept = try pack.read(root)
            precondition(kept == short)
        }
        let resampled = try SpeechAudio(samples: Array(repeating: 0, count: 48000), rate: 48000).mono16k()
        precondition(abs(resampled.count - 16000) < 5)
        print("PASS catalog, corrupt and truncated files, atomic replacement, resampling")
        if let source = ProcessInfo.processInfo.environment["TINYASR_MODELS"] {
            let dir = URL(fileURLWithPath: source)
            for model in [SpeechPack.vad, SpeechPack.lid] + SpeechPack.models {
                try model.install(dir.appending(path: model.file + ".gz"), root: root)
                for code in model.languages {
                    do {
                        _ = try TinyRecognizer.transcribe(SpeechAudio(samples: resampled, rate: 16000), language: code, root: root)
                        preconditionFailure("unexpected speech")
                    } catch SpeechFailure.silence {} catch { fatalError("invalid \(code) in \(model.file): \(error)") }
                }
                if !SpeechPack.recommended.contains(where: { $0.id == model.id }) {
                    try FileManager.default.removeItem(at: model.url(root))
                }
            }
            print("PASS all \(codes.count) recognition choices")
        } else if CommandLine.arguments.contains("--network") {
            for pack in SpeechPack.recommended { try await pack.fetch(root: root) }
        } else { return }
        for (lang, voice, sentence, keyword) in [
            ("zh-Hans", "Tingting", "你好，今天的天气非常好，我们一起去公园散步。", "公园"),
            ("en", "Samantha", "Hello, this is a test of speech recognition on the computer.", "computer")
        ] {
            let file = root.appending(path: "sample.aiff")
            let say = Process()
            say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            say.arguments = ["-v", voice, "-o", file.path, sentence]
            try say.run()
            say.waitUntilExit()
            precondition(say.terminationStatus == 0)
            let input = try AVAudioFile(forReading: file)
            let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: UInt32(input.length))!
            try input.read(into: buffer)
            let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
            let audio = SpeechAudio(samples: samples, rate: input.processingFormat.sampleRate)
            for code in [lang, "auto"] {
                let text = try TinyRecognizer.transcribe(audio, language: code, root: root)
                precondition(text.contains(keyword), text)
                print("PASS \(code) · \(text)")
            }
            try FileManager.default.removeItem(at: file)
        }
    }
}
