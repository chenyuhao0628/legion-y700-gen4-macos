// SPDX-License-Identifier: BSD-2-Clause-Patent
import AVFoundation
import AppKit
import Carbon

// Keep audio in memory. Stop the engine before taking the final snapshot.
protocol SpeechCapture: AnyObject {
    func start() throws
    @discardableResult func stop() -> SpeechAudio
}

private final class Microphone: SpeechCapture {
    private let engine = AVAudioEngine()
    private var samples = [Float]()
    private let lock = NSLock()
    private var rate: Double = 0

    func start() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        rate = format.sampleRate
        guard rate >= 8000, rate <= 384000, format.channelCount > 0,
              format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else { throw SpeechFailure.capture }
        let limit = Int(rate * 120)
        samples.reserveCapacity(limit)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self, let channel = buffer.floatChannelData?[0] else { return }
            lock.lock()
            defer { lock.unlock() }
            let count = min(limit - samples.count, Int(buffer.frameLength))
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: count))
        }
        do { try engine.start() }
        catch { input.removeTap(onBus: 0); throw SpeechFailure.capture }
    }
    @discardableResult func stop() -> SpeechAudio {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        lock.lock()
        defer { lock.unlock() }
        return SpeechAudio(samples: samples, rate: rate)
    }
}

@MainActor protocol DictationTarget: AnyObject {
    func valid() -> Bool
    func insert(_ text: String) throws
}

@MainActor final class SpeechTarget: DictationTarget {
    private let app = NSWorkspace.shared.frontmostApplication
    private let trial: () -> NSTextView?
    private var probe = FocusProbe()
    private var field: AXUIElement?
    private weak var local: NSTextView?
    private var captured = false

    init(trial: @escaping () -> NSTextView? = { nil }) { self.trial = trial }

    func valid() -> Bool {
        guard let app, !app.isTerminated, NSWorkspace.shared.frontmostApplication == app,
              !IsSecureEventInputEnabled(), AXIsProcessTrusted(), CGPreflightPostEventAccess(),
              let state = CGSessionCopyCurrentDictionary() as? [String: Any],
              state[kCGSessionOnConsoleKey as String] as? Bool == true,
              state[kCGSessionLoginDoneKey as String] as? Bool == true,
              state["CGSSessionScreenIsLocked"] as? Bool != true else { return false }
        if app.processIdentifier == getpid() {
            guard let editor = trial(), editor.isEditable, !captured || editor === local else { return false }
            local = editor
        } else {
            guard case .editor(let current, false) = probe.sample(app.processIdentifier, bundle: app.bundleURL, auto: true),
                  !captured || current == field,
                  NSWorkspace.shared.frontmostApplication == app, !IsSecureEventInputEnabled() else { return false }
            field = current
        }
        captured = true
        return true
    }

    func insert(_ text: String) throws {
        guard captured, valid(), let app else { throw SpeechFailure.focus }
        if let local {
            local.insertText(text, replacementRange: local.selectedRange())
            return
        }
        guard let field else { throw SpeechFailure.focus }
        let result = CandidateInsertion.insert(text, into: .editor(field, false), chromium: probe.isChromium) { field, text in
            guard (try? field.isSettable(kAXSelectedTextAttribute)) == true else { return .attributeUnsupported }
            guard valid() else { return .invalidUIElement }
            AXUIElementSetMessagingTimeout(field, 0.25)
            return AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString)
        }
        switch result {
        case .inserted: return
        case .retry: throw SpeechFailure.focus
        case .useKeyboard: break
        }
        guard let source = CGEventSource(stateID: .privateState) else { throw SpeechFailure.access }
        for units in UnicodeTextChunker.chunks(of: text) {
            guard valid(), NSWorkspace.shared.frontmostApplication == app,
                  CGEventSource.flagsState(.combinedSessionState).intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty,
                  let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
            else { throw SpeechFailure.focus }
            for event in [down, up] {
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                event.post(tap: .cghidEventTap)
            }
        }
    }
}

@MainActor final class Dictation {
    enum State: Equatable { case idle, waiting, listening, recognizing, failed(String) }
    var changed: (State) -> Void = { _ in }
    private(set) var state: State = .idle { didSet { changed(state) } }
    private let prepare: (String) throws -> Void
    private let authorization: () -> AVAuthorizationStatus
    private let requestAccess: (@escaping @Sendable () -> Void) -> Void
    private let capture: () -> SpeechCapture?
    private let recognize: @Sendable (SpeechAudio, String) throws -> String
    private var stillValid: () -> Bool = { false }
    private var requestingAccess = false
    private var mic: SpeechCapture?
    private var task: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var target: DictationTarget?
    private var language = ""
    var active: Bool { target != nil }

    init(prepare: @escaping (String) throws -> Void = { language in
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else { throw SpeechFailure.access }
        try SpeechPack.validate(for: language)
    }, authorization: @escaping () -> AVAuthorizationStatus = {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }, requestAccess: @escaping (@escaping @Sendable () -> Void) -> Void = { done in
        AVCaptureDevice.requestAccess(for: .audio) { _ in done() }
    }, capture: @escaping () -> SpeechCapture? = {
        Microphone()
    }, recognize: @escaping @Sendable (SpeechAudio, String) throws -> String = {
        try TinyRecognizer.transcribe($0, language: $1)
    }) {
        self.prepare = prepare
        self.authorization = authorization
        self.requestAccess = requestAccess
        self.capture = capture
        self.recognize = recognize
    }

    private func checkMicrophoneAuthorization() throws {
        switch authorization() {
        case .authorized:
            return
        case .notDetermined:
            // The authorization dialog can steal focus and swallow the release.
            if !requestingAccess {
                requestingAccess = true
                requestAccess { [weak self] in
                    guard let self else { return }
                    Task { @MainActor in
                        self.requestingAccess = false
                    }
                }
            }
            throw SpeechFailure.microphonePending
        case .denied, .restricted:
            throw SpeechFailure.microphone
        @unknown default:
            throw SpeechFailure.microphone
        }
    }

    func begin(language: String, target: DictationTarget, valid: @escaping () -> Bool) {
        reset()
        do { try prepare(language) } catch { fail(error); return }
        guard valid(), target.valid() else { fail(SpeechFailure.focus); return }
        do { try checkMicrophoneAuthorization() } catch { fail(error); return }
        stillValid = valid
        self.target = target
        self.language = language
        state = .waiting
        task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(160))
                try Task.checkCancellation()
                guard let self, self.target === target else { return }
                guard valid(), target.valid() else { throw SpeechFailure.focus }
                try checkMicrophoneAuthorization()
                guard let capture = capture() else { throw SpeechFailure.microphone }
                try capture.start()
                mic = capture
                state = .listening
            } catch {
                if !Task.isCancelled, let self, self.target === target { self.fail(error) }
            }
        }
        watchdog = Task { [weak self] in
            let start = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard !Task.isCancelled, let self, self.target === target else { return }
                if !valid() || !target.valid() { fail(SpeechFailure.focus); return }
                if ProcessInfo.processInfo.systemUptime - start >= 120 { fail(SpeechFailure.timeout); return }
            }
        }
    }

    func release() {
        if case .recognizing = state { return }
        guard let mic, let target else { cancel(); return }
        let audio = mic.stop()
        self.mic = nil
        guard stillValid(), target.valid() else { fail(SpeechFailure.focus); return }
        state = .recognizing
        let code = language, recognize = self.recognize
        task = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) { try recognize(audio, code) }
            do {
                let text = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                onCancel: { worker.cancel() })
                try Task.checkCancellation()
                guard let self, self.target === target else { return }
                guard stillValid(), target.valid() else { throw SpeechFailure.focus }
                try target.insert(text)
                cancel()
            } catch {
                if !Task.isCancelled, let self, self.target === target { self.fail(error) }
            }
        }
    }
    private func reset() {
        task?.cancel()
        task = nil
        watchdog?.cancel()
        watchdog = nil
        mic?.stop()
        mic = nil
        target = nil
        stillValid = { false }
    }
    private func fail(_ error: Error) {
        reset()
        state = .failed(error.localizedDescription)
    }
    func cancel() {
        reset()
        state = .idle
    }
}
