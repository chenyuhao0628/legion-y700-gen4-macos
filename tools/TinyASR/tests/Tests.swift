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
        let mic = TestMic(), field = TestField()
        let speech = Dictation(prepare: { _ in }, authorization: { .authorized }, requestAccess: { _ in
            preconditionFailure("unexpected microphone permission request")
        }, capture: { mic }, recognize: { _, _ in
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

    @MainActor static func microphoneAuthorization() async throws {
        let field = TestField()
        for status: AVAuthorizationStatus in [.denied, .restricted] {
            var requested = 0, captured = 0
            var states = [Dictation.State]()
            let speech = Dictation(
                prepare: { _ in },
                authorization: { status },
                requestAccess: { _ in requested += 1 },
                capture: { captured += 1; return TestMic() },
                recognize: { _, _ in "unused" }
            )
            speech.changed = { states.append($0) }
            speech.begin(language: "auto", target: field, valid: { true })
            try await Task.sleep(for: .milliseconds(200))
            precondition(!speech.active && requested == 0 && captured == 0,
                         "denied/restricted must fail immediately without requesting or starting capture")
            precondition(speech.state == .failed(SpeechFailure.microphone.localizedDescription),
                         "unexpected state for \(status): \(speech.state)")
            precondition(states == [.failed(SpeechFailure.microphone.localizedDescription)],
                         "unexpected transitions for \(status): \(states)")
        }

        // Consecutive .notDetermined calls deduplicate in-flight requests until completion runs.
        var requested = 0, captured = 0
        var completions: [@Sendable () -> Void] = []
        var states = [Dictation.State]()
        let pending = Dictation(
            prepare: { _ in },
            authorization: { .notDetermined },
            requestAccess: { done in
                requested += 1
                completions.append(done)
            },
            capture: { captured += 1; return TestMic() },
            recognize: { _, _ in "unused" }
        )
        pending.changed = { states.append($0) }
        pending.begin(language: "auto", target: field, valid: { true })
        pending.begin(language: "auto", target: field, valid: { true })
        try await Task.sleep(for: .milliseconds(200))
        precondition(!pending.active && requested == 1 && captured == 0 && completions.count == 1,
                     "notDetermined must deduplicate in-flight requestAccess and not start audio capture")
        precondition(pending.state == .failed(SpeechFailure.microphonePending.localizedDescription),
                     "unexpected state for notDetermined: \(pending.state)")
        precondition(states == Array(repeating: .failed(SpeechFailure.microphonePending.localizedDescription), count: 2),
                     "unexpected transitions for notDetermined: \(states)")
        completions.removeFirst()()
        try await Task.sleep(for: .milliseconds(50))
        pending.begin(language: "auto", target: field, valid: { true })
        precondition(!pending.active && requested == 2 && captured == 0 && completions.count == 1,
                     "expected requestAccess to be allowed again after prior completion")
        completions.removeFirst()()

        // Authorization revoked between begin() and the 160ms capture delay must abort before capture().
        var dynamicStatus: AVAuthorizationStatus = .authorized
        var dynamicCaptured = 0
        var dynamicStates = [Dictation.State]()
        let revoked = Dictation(
            prepare: { _ in },
            authorization: { dynamicStatus },
            requestAccess: { _ in preconditionFailure("unexpected requestAccess on async revoke") },
            capture: { dynamicCaptured += 1; return TestMic() },
            recognize: { _, _ in "unused" }
        )
        revoked.changed = { dynamicStates.append($0) }
        revoked.begin(language: "auto", target: field, valid: { true })
        precondition(revoked.active && revoked.state == .waiting)
        dynamicStatus = .denied
        try await waitUntil { !revoked.active }
        precondition(!revoked.active && dynamicCaptured == 0,
                     "revoked authorization before 160ms must not start capture")
        precondition(revoked.state == .failed(SpeechFailure.microphone.localizedDescription),
                     "unexpected state after async revoke: \(revoked.state)")
        precondition(dynamicStates == [.waiting, .failed(SpeechFailure.microphone.localizedDescription)],
                     "unexpected transitions after async revoke: \(dynamicStates)")
        print("PASS microphone authorization preflight, in-flight deduplication and 160ms recheck")
    }

    static func checkMissingPacks(in root: URL) throws {
        let nonexistent = root.appending(path: "does-not-exist")
        precondition(SpeechPack.missing(for: "auto", in: nonexistent).map(\.file)
                     == ["silero_vad.onnx", "tinylid.bin", "zh.tzf", "en-ru-uk.tzf"])
        do {
            try SpeechPack.validate(for: "auto", in: nonexistent)
            preconditionFailure("expected missing packs in nonexistent directory")
        } catch let failure as SpeechFailure {
            precondition(failure == .missing(["silero_vad.onnx", "tinylid.bin", "zh.tzf", "en-ru-uk.tzf"]))
        }

        let packDir = root.appending(path: "packs")
        try FileManager.default.createDirectory(at: packDir, withIntermediateDirectories: true)
        precondition(SpeechPack.missing(for: "bad", in: packDir).isEmpty)
        do {
            try SpeechPack.validate(for: "bad", in: packDir)
            preconditionFailure("expected unknown language to throw missing([])")
        } catch let failure as SpeechFailure {
            precondition(failure == .missing([]))
            let message = failure.localizedDescription
            precondition(!message.isEmpty && !message.contains("·"), message)
        }
        func writeSized(_ pack: SpeechPack, size: Int? = nil) throws {
            let url = pack.url(packDir)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(size ?? pack.bytes))
        }
        try writeSized(SpeechPack.vad)
        try writeSized(SpeechPack.lid)
        try writeSized(SpeechPack.model("zh-Hans")!)
        try writeSized(SpeechPack.model("es")!) // en-es-it-pt.tzf does not cover English
        precondition(SpeechPack.missing(for: "auto", in: packDir).map(\.file) == ["en-ru-uk.tzf"])
        precondition(SpeechPack.missing(for: "zh-Hans", in: packDir).isEmpty)
        precondition(SpeechPack.missing(for: "zh-Hant", in: packDir).isEmpty)
        do {
            try SpeechPack.validate(for: "auto", in: packDir)
            preconditionFailure("expected missing en-ru-uk.tzf")
        } catch let failure as SpeechFailure {
            precondition(failure == .missing(["en-ru-uk.tzf"]))
            let message = failure.localizedDescription
            precondition(message.contains("en-ru-uk.tzf") && !message.contains("·"), message)
        }
        try writeSized(SpeechPack.model("en")!, size: SpeechPack.model("en")!.bytes - 1)
        precondition(SpeechPack.missing(for: "auto", in: packDir).map(\.file) == ["en-ru-uk.tzf"])
        try writeSized(SpeechPack.model("en")!)
        precondition(SpeechPack.missing(for: "auto", in: packDir).isEmpty)
        try SpeechPack.validate(for: "auto", in: packDir)
        print("PASS missing pack detection for nonexistent dir, unknown language, auto vs zh-Hans and byte-size validation")
    }

    static func main() async throws {
        try await lifecycle()
        try await microphoneAuthorization()
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try checkMissingPacks(in: root)
        let codes = SpeechPack.models.flatMap(\.languages)
        precondition(Set(codes).count == codes.count && SpeechPack.models.count == 37)
        precondition(SpeechPack.required("auto").map(\.file) == ["silero_vad.onnx", "tinylid.bin", "zh.tzf", "en-ru-uk.tzf"])
        precondition(SpeechPack.required("zh-Hant").map(\.file) == ["silero_vad.onnx", "zh.tzf"])
        precondition(SpeechPack.required("en").count == 2 && SpeechPack.required("bad").isEmpty)
        let bad = root.appending(path: "bad")
        let short = Data("hello".utf8)
        let pack = SpeechPack(file: "test", languages: [], bytes: 5, download: 5,
                              sha256: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
        try short.write(to: bad)
        try pack.install(bad, root: root)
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
