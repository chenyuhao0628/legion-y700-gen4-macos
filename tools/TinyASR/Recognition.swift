// SPDX-License-Identifier: BSD-2-Clause-Patent
import AVFoundation
import Foundation

struct SpeechAudio {
    let samples: [Float]
    let rate: Double

    func mono16k() throws -> [Float] {
        guard rate.isFinite, rate >= 8000, rate <= 384000, !samples.isEmpty else { throw SpeechFailure.silence }
        if rate == 16000 { return samples }
        guard let src = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let dst = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let converter = AVAudioConverter(from: src, to: dst),
              let input = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: UInt32(samples.count)),
              let output = AVAudioPCMBuffer(pcmFormat: dst, frameCapacity: UInt32(Double(samples.count)*16000/rate) + 512)
        else { throw SpeechFailure.capture }
        input.frameLength = input.frameCapacity
        input.floatChannelData![0].update(from: samples, count: samples.count)
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .endOfStream; return nil }
            supplied = true
            state.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0 else { throw SpeechFailure.capture }
        return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
    }
}

enum TinyRecognizer {
    private struct Word: Decodable { let text: String; let join: Bool? }

    private static func detect(_ pcm: [Float], vad: Data, root: URL) throws -> String {
        let bytes = try SpeechPack.lid.read(root)
        guard let lid = bytes.withUnsafeBytes({ tinylid_load($0.bindMemory(to: UInt8.self).baseAddress, bytes.count) })
        else { throw SpeechFailure.model }
        defer { tinylid_free(lid) }
        guard vad.withUnsafeBytes({ tinylid_set_vad(lid, $0.bindMemory(to: UInt8.self).baseAddress, vad.count) }) == 0
        else { throw SpeechFailure.model }
        tinylid_set_threads(lid, 2)
        var code = [CChar](repeating: 0, count: 64)
        guard tinylid_detect(lid, pcm, pcm.count, "zh-Hans,en", &code, 64, nil) == 1 else { throw SpeechFailure.silence }
        return String(cString: code)
    }

    static func transcribe(_ audio: SpeechAudio, language: String, root: URL = SpeechPack.directory) throws -> String {
        let pcm = try audio.mono16k()
        let vad = try SpeechPack.vad.read(root)
        let code = language == "auto" ? try detect(pcm, vad: vad, root: root) : language
        guard let pack = SpeechPack.model(code) else { throw SpeechFailure.missing([]) }
        try Task.checkCancellation()
        let model = try pack.read(root)
        var error = [CChar](repeating: 0, count: 512)
        let loaded = model.withUnsafeBytes { m in
            vad.withUnsafeBytes { v in
                tinyasr_load(m.bindMemory(to: UInt8.self).baseAddress, m.count,
                             v.bindMemory(to: UInt8.self).baseAddress, v.count, &error, 512)
            }
        }
        guard let loaded else { throw SpeechFailure.model }
        defer { tinyasr_free(loaded) }
        tinyasr_set_threads(loaded, 2)
        guard let file = tinyasr_file_new(loaded, code, 4, &error, 512) else { throw SpeechFailure.model }
        defer { tinyasr_file_free(file) }
        var text = ""
        func drain() throws {
            while let json = tinyasr_file_next(file) {
                try Task.checkCancellation()
                let words = try JSONDecoder().decode([Word].self, from: Data(String(cString: json).utf8))
                for word in words {
                    if !text.isEmpty && word.join != true { text += " " }
                    text += word.text
                }
            }
        }
        try pcm.withUnsafeBufferPointer { samples in
            for start in stride(from: 0, to: samples.count, by: 16000) {
                try Task.checkCancellation()
                tinyasr_file_push(file, samples.baseAddress! + start, min(16000, samples.count - start))
                try drain()
            }
        }
        tinyasr_file_finish(file)
        try drain()
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw SpeechFailure.silence }
        return text
    }
}
