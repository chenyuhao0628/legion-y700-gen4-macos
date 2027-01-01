// SPDX-License-Identifier: BSD-2-Clause-Patent
import Foundation

enum ShortPress: Int32, Codable, CaseIterable {
    case sleep = 0, display = 1, lock = 2
}

struct SleepProfile: Codable, Equatable {
    var key = ShortPress.sleep
    var idleSeconds = 0       // 0 leaves display idle to macOS
    var sleepSeconds = -1     // -1 follows macOS, 0 holds indefinitely

    init() {}
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        key = try fields.decodeIfPresent(ShortPress.self, forKey: .key) ?? .sleep
        idleSeconds = try fields.decodeIfPresent(Int.self, forKey: .idleSeconds) ?? 0
        sleepSeconds = try fields.decodeIfPresent(Int.self, forKey: .sleepSeconds) ?? -1
        guard idleSeconds >= 0, sleepSeconds >= -1 else { throw CocoaError(.fileReadCorruptFile) }
    }
}

struct SleepSettings: Codable, Equatable {
    static let url = URL(fileURLWithPath: "/Users/Shared/elden-sleep.json")
    var battery = SleepProfile()
    var plugged = SleepProfile()
    var keepRunning = false
    var keepRunningPluggedOnly = false
    var darkLowPowerMode = false
    var disablePowerNap: Bool?
    var disableSpotlightIndexing: Bool?
    var displayRequest: TimeInterval?
    var sleepAt: TimeInterval?
    var protectTransfers = false
    var protectAudio = false
    var saveAtLowCharge = false
    var wakeWithKeyboard = false

    init() {}
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        battery = try fields.decodeIfPresent(SleepProfile.self, forKey: .battery) ?? SleepProfile()
        plugged = try fields.decodeIfPresent(SleepProfile.self, forKey: .plugged) ?? SleepProfile()
        keepRunning = try fields.decodeIfPresent(Bool.self, forKey: .keepRunning) ?? false
        keepRunningPluggedOnly = try fields.decodeIfPresent(Bool.self, forKey: .keepRunningPluggedOnly) ?? false
        darkLowPowerMode = try fields.decodeIfPresent(Bool.self, forKey: .darkLowPowerMode) ?? false
        disablePowerNap = try fields.decodeIfPresent(Bool.self, forKey: .disablePowerNap)
        disableSpotlightIndexing = try fields.decodeIfPresent(Bool.self, forKey: .disableSpotlightIndexing)
        displayRequest = try fields.decodeIfPresent(TimeInterval.self, forKey: .displayRequest)
        sleepAt = try fields.decodeIfPresent(TimeInterval.self, forKey: .sleepAt)
        protectTransfers = try fields.decodeIfPresent(Bool.self, forKey: .protectTransfers) ?? false
        protectAudio = try fields.decodeIfPresent(Bool.self, forKey: .protectAudio) ?? false
        saveAtLowCharge = try fields.decodeIfPresent(Bool.self, forKey: .saveAtLowCharge) ?? false
        wakeWithKeyboard = try fields.decodeIfPresent(Bool.self, forKey: .wakeWithKeyboard) ?? false
    }

    func effectiveKeepRunning(plugged: Bool) -> Bool {
        keepRunning && (!keepRunningPluggedOnly || plugged)
    }

    enum KeepAliveMode: Int, CaseIterable {
        case off = 0
        case pluggedOnly = 1
        case always = 2
    }

    var keepAliveMode: KeepAliveMode {
        get {
            guard keepRunning else { return .off }
            return keepRunningPluggedOnly ? .pluggedOnly : .always
        }
        set {
            switch newValue {
            case .off:
                // Preserve keepRunningPluggedOnly so toggling the quick tile back on restores preferred scope.
                keepRunning = false
            case .pluggedOnly:
                keepRunning = true
                keepRunningPluggedOnly = true
            case .always:
                keepRunning = true
                keepRunningPluggedOnly = false
            }
        }
    }

    func saving(_ s: SleepSample) -> Bool {
        saveAtLowCharge && !s.plugged && (0...10).contains(s.percent)
    }

    func idleDue(_ s: SleepSample) -> Bool {
        var idle = (s.plugged ? plugged : battery).idleSeconds
        if saving(s) { idle = idle > 0 ? min(idle, 120) : 120 }
        return s.displayOn && idle > 0 && s.idle >= Double(idle)
    }

    func save() throws {
        // Non-atomic direct write avoids EPERM rename failure on root-owned files
        // inside sticky /Users/Shared (Pitfall #29).
        try JSONEncoder().encode(self).write(to: Self.url)
        chmod(Self.url.path, 0o666)
    }

    static func load() throws -> Self {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd == -1 && errno == ENOENT { return Self() }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let data = try file.read(upToCount: 8192), data.count < 8192 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

enum SleepTimerState: String, Codable {
    case blanking, dark, requested, interrupted, docked, expired, failed
}

struct SleepReport: Codable, Equatable {
    static let url = URL(fileURLWithPath: "/var/run/elden-sleep-state.json")
    var pid = getpid()
    var keyMode: ShortPress?
    var hold = false
    var transfer = false
    var audio = false
    var saving = false
    var peripheral = false
    var docked = false
    var darkLowPowerActive = false
    var powerNapDisabled: Bool?
    var spotlightDisabled: Bool?
    var lastTimer: TimeInterval?
    var timerState: SleepTimerState?
    var lastDisplay: TimeInterval?
    var error: String?

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = try c.decodeIfPresent(pid_t.self, forKey: .pid) ?? 0
        keyMode = try c.decodeIfPresent(ShortPress.self, forKey: .keyMode)
        hold = try c.decodeIfPresent(Bool.self, forKey: .hold) ?? false
        transfer = try c.decodeIfPresent(Bool.self, forKey: .transfer) ?? false
        audio = try c.decodeIfPresent(Bool.self, forKey: .audio) ?? false
        saving = try c.decodeIfPresent(Bool.self, forKey: .saving) ?? false
        peripheral = try c.decodeIfPresent(Bool.self, forKey: .peripheral) ?? false
        docked = try c.decodeIfPresent(Bool.self, forKey: .docked) ?? false
        darkLowPowerActive = try c.decodeIfPresent(Bool.self, forKey: .darkLowPowerActive) ?? false
        powerNapDisabled = try c.decodeIfPresent(Bool.self, forKey: .powerNapDisabled)
        spotlightDisabled = try c.decodeIfPresent(Bool.self, forKey: .spotlightDisabled)
        lastTimer = try c.decodeIfPresent(TimeInterval.self, forKey: .lastTimer)
        timerState = try c.decodeIfPresent(SleepTimerState.self, forKey: .timerState)
        lastDisplay = try c.decodeIfPresent(TimeInterval.self, forKey: .lastDisplay)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }

    static func read() -> Self? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

struct SleepSample {
    var time: TimeInterval
    var uptime: TimeInterval
    var displayOn: Bool
    var plugged: Bool
    var percent: Int
    var idle: TimeInterval
    var docked = false
    var keyPending = false
    var displayBusy = false
    var transferring = false
    var playing = false
    var keyboardOrMouse = false
    var peripheralInput = false
}

struct SleepDecision: Equatable {
    enum Action { case none, blank, wake, sleep }
    var key: ShortPress
    var hold: Bool
    var action = Action.none
}

struct SleepPolicy {
    enum Submission { case deferred, accepted, rejected }

    private var darkSince: TimeInterval?
    private var lastSource: Bool?
    private var lastBlank: TimeInterval?
    private var sleepRequested: TimeInterval?
    private var retryAfter = -Double.infinity
    private(set) var handledTimer: TimeInterval?
    private(set) var timerState: SleepTimerState?
    private(set) var handledDisplay: TimeInterval?

    init(handledTimer: TimeInterval? = nil, timerState: SleepTimerState? = nil, handledDisplay: TimeInterval? = nil) {
        self.handledTimer = handledTimer
        self.timerState = timerState
        self.handledDisplay = handledDisplay
    }

    mutating func sleepRejected(at uptime: TimeInterval) {
        if timerState == .dark || timerState == .requested { timerState = .failed }
        sleepRequested = nil
        retryAfter = uptime + 60
    }

    // Persist both stages so a restart between display sleep and system sleep
    // can finish a pending timer or recognize a user who has already woken it.
    private mutating func updateTimer(_ date: TimeInterval?, _ s: SleepSample) {
        guard let date else {
            handledTimer = nil
            timerState = nil
            return
        }
        guard date <= s.time else { return }
        if date != handledTimer {
            handledTimer = date
            timerState = s.time - date < 30 ? .blanking : .expired
        }
        guard timerState == .blanking || timerState == .dark else { return }
        if s.docked { timerState = .docked }
        else if s.time - date >= 30 { timerState = .expired }
        else if !s.displayOn { timerState = .dark }
        else if timerState == .dark { timerState = .interrupted }
        else if s.time - date >= 10 { timerState = .failed }
    }

    mutating func evaluate(_ cfg: SleepSettings, _ s: SleepSample,
                           otherSleepHold: () -> Bool = { false },
                           blankDisplay: (_ hold: Bool) -> Submission = { _ in .accepted },
                           requestSleep: () -> Submission = { .accepted }) -> SleepDecision {
        let profile = s.plugged ? cfg.plugged : cfg.battery
        let saving = cfg.saving(s)
        let background = (cfg.protectTransfers && s.transferring) || (cfg.protectAudio && s.playing)
        let listen = cfg.wakeWithKeyboard && s.keyboardOrMouse && !saving
        let keep = !saving && (cfg.effectiveKeepRunning(plugged: s.plugged) || background || listen)
        let delay = saving ? 60 : profile.sleepSeconds
        let key = (keep || s.docked) && profile.key == .sleep ? ShortPress.display : profile.key
        var result = SleepDecision(key: key, hold: keep || delay >= 0)

        if s.displayOn {
            if darkSince != nil {
                retryAfter = -.infinity
                lastBlank = s.uptime
            }
            darkSince = nil
            sleepRequested = nil
        } else if darkSince == nil || lastSource != s.plugged {
            darkSince = s.uptime
            sleepRequested = nil
            lastBlank = nil
        }
        lastSource = s.plugged

        updateTimer(cfg.sleepAt, s)
        var immediate = false
        if let date = cfg.displayRequest, date != handledDisplay, date <= s.time {
            // A dark panel already satisfies the request. Never replay it after wake.
            immediate = s.displayOn && s.time - date <= 5
            if !immediate { handledDisplay = date }
        }

        if s.displayOn {
            let due = cfg.idleDue(s) && !s.displayBusy
            let canBlank = s.uptime - (lastBlank ?? -.infinity) >= 5
            let shouldBlank = immediate || ((timerState == .blanking || due) && canBlank)
            guard !s.keyPending, shouldBlank else { return result }
            let submission = blankDisplay(result.hold)
            guard submission != .deferred else { return result }
            // Throttle actual pmset attempts, including a reported system refusal.
            if immediate { handledDisplay = cfg.displayRequest }
            lastBlank = s.uptime
            if submission == .accepted { result.action = .blank }
            return result
        }
        guard !s.keyPending, let start = darkSince else { return result }
        let elapsed = s.uptime - start
        if listen && s.peripheralInput && elapsed >= 0.6 {
            if timerState == .dark { timerState = .interrupted }
            result.action = .wake
            return result
        }
        if let sleepRequested {
            if s.uptime - sleepRequested < 10 { result.hold = false }
            return result
        }
        guard !s.docked else { return result }
        let delayed = delay > 0 && !keep && elapsed >= Double(delay) && s.uptime >= retryAfter
        if (timerState == .dark && elapsed >= 2) || (delayed && !otherSleepHold()) {
            switch requestSleep() {
            case .deferred:
                break
            case .rejected:
                sleepRejected(at: s.uptime)
            case .accepted:
                result.action = .sleep
                result.hold = false
                sleepRequested = s.uptime
                if timerState == .dark { timerState = .requested }
            }
        }
        return result
    }
}
