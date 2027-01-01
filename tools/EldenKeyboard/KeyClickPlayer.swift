// SPDX-License-Identifier: BSD-2-Clause-Patent
import Foundation

protocol KeyClickOutput: AnyObject {
    func playClick()
    func stop()
    func setCustomSoundURL(_ url: URL?)
}

extension KeyClickOutput {
    func setCustomSoundURL(_ url: URL?) {}
}

final class KeyClickPlayer: @unchecked Sendable {
    // UI state is read before enqueueing. Only the serial queue touches the
    // output and its idle deadline, including during rapid stop/play cycles.
    @MainActor var enabled = true {
        didSet { if !enabled { stop() } }
    }
    @MainActor var suspended = false {
        didSet { if suspended { stop() } }
    }

    private let output: KeyClickOutput
    private let queue = DispatchQueue(label: "org.elden.keyboard.sound", qos: .userInteractive)
    private var idleStop: DispatchWorkItem?

    init(output: KeyClickOutput) {
        self.output = output
    }

    @MainActor func setCustomSoundURL(_ url: URL?) {
        queue.async {
            self.idleStop?.cancel()
            self.idleStop = nil
            self.output.setCustomSoundURL(url)
        }
    }

    @MainActor func playClick() {
        guard enabled, !suspended else { return }
        queue.async {
            self.idleStop?.cancel()
            self.output.playClick()
            // Keep the engine warm only within a burst of typing. Even a silent
            // running engine can hold Core Audio's idle-sleep assertion (#83).
            let work = DispatchWorkItem { [output = self.output] in output.stop() }
            self.idleStop = work
            self.queue.asyncAfter(deadline: .now() + 1, execute: work)
        }
    }

    func stop() {
        queue.async {
            self.idleStop?.cancel()
            self.idleStop = nil
            self.output.stop()
        }
    }
}
