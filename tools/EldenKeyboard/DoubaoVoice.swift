// SPDX-License-Identifier: BSD-2-Clause-Patent
import Carbon
import Foundation
import Observation

// Only an explicit voice shortcut may change the input source. Doubao owns audio.
@MainActor
enum DoubaoVoice {
    nonisolated static let sourceID = "com.bytedance.inputmethod.doubaoime.pinyin"
    enum Failure: String, Error {
        case missing = "请先添加豆包输入法"
        case failed = "未能切到豆包"
        case cancelled = "已取消语音操作"
    }

    static func enabledSource() -> TISInputSource? {
        let filter = [kTISPropertyInputSourceID as String: sourceID as Any,
                      kTISPropertyInputSourceIsSelectCapable as String: true] as CFDictionary
        return (TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource])?.first
    }

    static func select() throws {
        guard let source = enabledSource() else { throw Failure.missing }
        guard TISSelectInputSource(source) == noErr else { throw Failure.failed }
    }

    static func prepare(current: () -> String, select: () throws -> Void, valid: () -> Bool) async throws {
        try Task.checkCancellation()
        guard valid() else { throw Failure.cancelled }
        let previous = current()
        if previous == sourceID { return }
        try select()
        // TIS can acknowledge the switch before the IME is ready for a shortcut.
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(50))
            guard valid() else { throw Failure.cancelled }
            let id = current()
            if id == sourceID {
                try await Task.sleep(for: .milliseconds(180))
                guard valid(), current() == sourceID else { throw Failure.cancelled }
                return
            }
            if !id.isEmpty && id != previous { throw Failure.cancelled }
        }
        throw Failure.failed
    }
}

// Own one press until finger-up or the next accessibility activation.
// Release a posted key immediately on cancellation, even during an input
// source switch or a keepalive.
@MainActor @Observable
final class ShortcutPress {
    // One action may be pinned in the toolbar as well as shown in the grid.
    // Only the initiating button and input method may release a held key.
    enum Owner: Equatable {
        case gesture(UUID), accessibility(UUID)
    }
    struct Output {
        var refresh: (() -> Bool)?
        let release: () -> Void
    }
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var output: Output?
    @ObservationIgnored private var holdEngaged = false
    private(set) var id: String?
    private(set) var owner: Owner?

    @ObservationIgnored let speech = Dictation()

    var isEngaged: Bool {
        guard owner != nil else { return false }
        if case .listening = speech.state { return true }
        return holdEngaged
    }

    func beginSpeech(owner: Owner, language: String, valid: @escaping () -> Bool) {
        stop()
        id = Shortcut.voice.id
        self.owner = owner
        speech.begin(language: language, target: SpeechTarget(), valid: valid)
    }

    // Only a confirmed end or second accessibility action may commit audio.
    // Gesture cancellation, focus loss and view teardown call stop instead.
    func finish() {
        holdEngaged = false
        guard speech.active else { stop(); return }
        owner = nil
        id = nil
        speech.release()
    }

    func stop() {
        holdEngaged = false
        if speech.active { speech.cancel() }
        task?.cancel()
        task = nil
        output?.release()
        output = nil
        id = nil
        owner = nil
    }

    func begin(_ shortcut: Shortcut, owner: Owner? = nil, valid: @escaping () -> Bool, current: @escaping () -> String,
               select: @escaping () throws -> Void, press: @escaping () -> Output?,
               message: @escaping (String) -> Void) {
        stop()
        id = shortcut.id
        self.owner = owner
        task = Task { [weak self] in
            defer { if !Task.isCancelled { self?.stop() } }
            do {
                // Ignore quick taps and swipes on hold-only toolbar buttons.
                if shortcut.isHold {
                    try await Task.sleep(for: .milliseconds(160))
                    guard !Task.isCancelled else { return }
                    self?.holdEngaged = true
                }
                if shortcut.isVoice {
                    try await DoubaoVoice.prepare(current: current, select: select, valid: valid)
                }
                func ready() -> Bool {
                    !Task.isCancelled && valid() && (!shortcut.isVoice || current() == DoubaoVoice.sourceID)
                }
                guard ready() else { return }
                guard let down = press() else { message("请授权辅助功能"); return }
                self?.output = down
                if !shortcut.isHold {
                    try await Task.sleep(for: .milliseconds(35))
                    return
                }
                var ticks = 0
                let start = ProcessInfo.processInfo.systemUptime
                while ready() && ProcessInfo.processInfo.systemUptime - start < 120 {
                    try await Task.sleep(for: .milliseconds(100))
                    ticks += 1
                    // Y700's virtual HID clears held keys after 3 seconds of silence.
                    if ticks % 10 == 0, ready(), down.refresh?() == false { break }
                }
            } catch let error as DoubaoVoice.Failure {
                message(error.rawValue)
            } catch { /* finger lifted or panel dismissed */ }
        }
    }
}
