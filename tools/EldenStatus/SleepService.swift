// SPDX-License-Identifier: BSD-2-Clause-Patent
import Foundation
import CoreAudio
import IOKit.pwr_mgt

struct TransferActivity {
    struct Counters {
        let received: UInt32
        let sent: UInt32
    }
    private var last = [String: Counters]()
    private var lastDisk = [UInt64: UInt64]()
    private var lastTime: TimeInterval?
    private var busyUntil: TimeInterval = 0
    private var networkSince: TimeInterval?
    private var diskSince: TimeInterval?

    // Occasional discovery packets and filesystem flushes must not keep
    // extending the grace period after a copy. Large bursts count immediately.
    private static func active(rate: Double, minimum: Double, start: TimeInterval,
                               now: TimeInterval, since: inout TimeInterval?) -> Bool {
        guard rate >= minimum else {
            since = nil
            return false
        }
        let began = since ?? start
        since = began
        return rate >= 4 * minimum || (began < start && now - began >= 4)
    }

    mutating func update(_ sample: [String: Counters], disks: [UInt64: UInt64], now: TimeInterval) -> Bool {
        defer {
            last = sample
            lastDisk = disks
            lastTime = now
        }
        guard let start = lastTime, now > start, now - start < 10 else {
            busyUntil = 0
            diskSince = nil
            networkSince = nil
            return false
        }
        let duration = now - start
        // Disk traffic also covers Finder copies to USB storage and the microSD card.
        var diskBytes: UInt64 = 0
        for (id, value) in disks {
            guard let before = lastDisk[id], value > before else { continue }
            diskBytes = max(diskBytes, value - before)
        }
        var networkBytes: UInt64 = 0
        for (name, value) in sample {
            guard let before = last[name] else { continue }
            let delta = UInt64(value.received &- before.received) + UInt64(value.sent &- before.sent)
            networkBytes = max(networkBytes, delta)
        }
        let diskBusy = Self.active(rate: Double(diskBytes) / duration, minimum: 1_048_576,
                                   start: start, now: now, since: &diskSince)
        let networkBusy = Self.active(rate: Double(networkBytes) / duration, minimum: 16_384,
                                      start: start, now: now, since: &networkSince)
        if diskBusy || networkBusy { busyUntil = now + 30 }
        return now < busyUntil
    }

    static func counters() -> [String: Counters] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [:] }
        defer { freeifaddrs(list) }
        var result = [String: Counters]()
        var entry = list
        while let item = entry?.pointee {
            entry = item.ifa_next
            guard item.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
                  item.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let data = item.ifa_data?.assumingMemoryBound(to: if_data.self).pointee else { continue }
            result[String(cString: item.ifa_name)] = Counters(received: data.ifi_ibytes, sent: data.ifi_obytes)
        }
        return result
    }

    static func diskCounters() -> [UInt64: UInt64] {
        var result = [UInt64: UInt64]()
        forEachDevice("IOBlockStorageDriver") { service, id in
            guard let stats = registryValue(service, "Statistics") as? [String: NSNumber],
                  let read = stats["Bytes (Read)"], let written = stats["Bytes (Write)"] else { return }
            result[id] = read.uint64Value + written.uint64Value
        }
        return result
    }
}

private func outputRunning() -> Bool {
    func value(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
               _ scope: AudioObjectPropertyScope) -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                  mElement: kAudioObjectPropertyElementMain)
        var number: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: number))
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &number)
        return status == noErr ? number : 0
    }
    let output = value(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                       kAudioObjectPropertyScopeGlobal)
    return output != 0 && value(output, kAudioDevicePropertyDeviceIsRunningSomewhere,
                                kAudioObjectPropertyScopeGlobal) != 0
}

private func displayHeld() -> Bool {
    var status: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsStatus(&status) == kIOReturnSuccess,
          let values = status?.takeRetainedValue() as? [String: NSNumber] else { return true }
    return values["PreventUserIdleDisplaySleep"]?.boolValue == true
}

private func otherSleepHold() -> Bool {
    var status: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&status) == kIOReturnSuccess,
          let processes = status?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return true }
    let blocking = ["PreventUserIdleSystemSleep", "PreventSystemSleep", "NoIdleSleepAssertion",
                    "PreventUserIdleDisplaySleep", "NetworkClientActive", "SoftwareUpdateTask"]
    for (pid, assertions) in processes where pid.int32Value != getpid() {
        for assertion in assertions {
            if let type = assertion["AssertType"] as? String, blocking.contains(type),
               (assertion["AssertLevel"] as? NSNumber)?.intValue != 0 { return true }
        }
    }
    return false
}

private func registryValue(_ device: io_service_t, _ key: String) -> AnyObject? {
    IORegistryEntryCreateCFProperty(device, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

private func forEachDevice(_ name: String, visit: (io_service_t, UInt64) -> Void) {
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(name),
                                       &iterator) == KERN_SUCCESS else { return }
    defer { IOObjectRelease(iterator) }
    while case let device = IOIteratorNext(iterator), device != 0 {
        defer { IOObjectRelease(device) }
        var id: UInt64 = 0
        if IORegistryEntryGetRegistryEntryID(device, &id) == KERN_SUCCESS { visit(device, id) }
    }
}

struct PeripheralActivity {
    private var stamps = [UInt64: UInt64]()
    var connected: Bool { !stamps.isEmpty }

    mutating func update(_ current: [UInt64: UInt64]) -> Bool {
        defer { stamps = current }
        return current.contains { id, stamp in
            guard let old = stamps[id] else { return false }
            return stamp > old
        }
    }

    static func accepts(usage: Int, builtIn: Bool, transport: String,
                        product: String = "", vendor: Int = 0, device: Int = 0) -> Bool {
        guard !builtIn, usage == 2 || usage == 6 else { return false }
        return isExternalKeyboard(transport: transport, product: product, vendor: vendor, device: device)
    }

    static func timestamps() -> [UInt64: UInt64] {
        var result = [UInt64: UInt64]()
        forEachDevice("IOHIDEventService") { device, id in
            // Elden's on-screen keyboard also reports USB keyboard usage.
            guard registryValue(device, "PrimaryUsagePage") as? Int == 1,
                  let usage = registryValue(device, "PrimaryUsage") as? Int,
                  accepts(usage: usage, builtIn: registryValue(device, "Built-In") as? Bool == true,
                          transport: registryValue(device, "Transport") as? String ?? "",
                          product: registryValue(device, "Product") as? String ?? "",
                          vendor: registryValue(device, "VendorID") as? Int ?? 0,
                          device: registryValue(device, "ProductID") as? Int ?? 0) else { return }
            let properties = registryValue(device, "HIDEventServiceProperties") as? [String: Any]
            result[id] = (properties?["LastActivityTimestamp"] as? NSNumber)?.uint64Value ?? 0
        }
        return result
    }
}

struct PmsetPowerSettings: Codable, Equatable {
    var batteryLowPower: Int?
    var acLowPower: Int?
    var batteryPowerNap: Int?
    var acPowerNap: Int?

    var powerNapDisabled: Bool? {
        if let b = batteryPowerNap, let a = acPowerNap { return b == 0 && a == 0 }
        if let b = batteryPowerNap { return b == 0 }
        if let a = acPowerNap { return a == 0 }
        return nil
    }

    static func parse(pmsetCustomOutput text: String) -> PmsetPowerSettings {
        var result = PmsetPowerSettings()
        enum Section { case none, battery, ac }
        var section: Section = .none
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Battery Power:") { section = .battery; continue }
            if line.hasPrefix("AC Power:") { section = .ac; continue }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, let val = Int(parts[1]) else { continue }
            switch (section, parts[0]) {
            case (.battery, "lowpowermode"): result.batteryLowPower = val
            case (.ac, "lowpowermode"): result.acLowPower = val
            case (.battery, "powernap"): result.batteryPowerNap = val
            case (.ac, "powernap"): result.acPowerNap = val
            default: break
            }
        }
        return result
    }
}

/// Manages root-only macOS background power toggles (Power Nap, Spotlight indexing,
/// and dark-screen temporary Low Power Mode with exact pre-dark restore).
/// Never runs subprocesses on steady-state ticks: only probes once on startup and acts on transitions.
struct BackgroundPowerController {
    struct SavedLowPower: Codable, Equatable {
        var battery: Int
        var ac: Int
    }

    typealias Runner = (_ path: String, _ args: [String]) -> (status: Int32, output: String)

    static let defaultRestorePath = "/var/run/elden-dark-lpm-restore.json"
    private let restorePath: String

    private var probed = false
    private(set) var powerNapDisabled: Bool?
    private(set) var spotlightDisabled: Bool?
    private(set) var darkLowPowerActive = false
    private var savedLowPower: SavedLowPower?
    private var appliedPowerNap: Bool?
    private var appliedSpotlight: Bool?

    init(restorePath: String = BackgroundPowerController.defaultRestorePath) {
        self.restorePath = restorePath
        if let data = try? Data(contentsOf: URL(fileURLWithPath: restorePath)),
           let saved = try? JSONDecoder().decode(SavedLowPower.self, from: data) {
            self.savedLowPower = saved
            self.darkLowPowerActive = true
        }
    }

    static func parseSpotlightDisabled(_ output: String) -> Bool? {
        let lower = output.lowercased()
        if lower.contains("indexing disabled") { return true }
        if lower.contains("indexing enabled") { return false }
        return nil
    }

    static func defaultRunner(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        } catch {
            return (-1, "")
        }
    }

    private func persistSavedLowPower(_ saved: SavedLowPower?) {
        guard !restorePath.isEmpty else { return }
        if let saved, let data = try? JSONEncoder().encode(saved) {
            try? data.write(to: URL(fileURLWithPath: restorePath), options: .atomic)
        } else {
            unlink(restorePath)
        }
    }

    private mutating func probeInitial(run: Runner) {
        guard !probed else { return }
        probed = true
        let pm = run("/usr/bin/pmset", ["-g", "custom"])
        if pm.status == 0 {
            let parsed = PmsetPowerSettings.parse(pmsetCustomOutput: pm.output)
            powerNapDisabled = parsed.powerNapDisabled
        }
        let md = run("/usr/bin/mdutil", ["-s", "/"])
        if md.status == 0 {
            spotlightDisabled = Self.parseSpotlightDisabled(md.output)
        }
    }

    /// Returns true if Low Power Mode was toggled on this call (caller should re-evaluate power curve).
    @discardableResult
    mutating func sync(settings: SleepSettings, darkKeepActive: Bool,
                       run: Runner = BackgroundPowerController.defaultRunner) -> Bool {
        probeInitial(run: run)
        var lpmChanged = false

        // 1. Dark-screen keep-alive temporary Low Power Mode (auto-restored on wake / release / exit)
        let wantDarkLpm = settings.darkLowPowerMode && darkKeepActive
        if wantDarkLpm && !darkLowPowerActive {
            let pm = run("/usr/bin/pmset", ["-g", "custom"])
            let parsed = pm.status == 0 ? PmsetPowerSettings.parse(pmsetCustomOutput: pm.output) : PmsetPowerSettings()
            let origBatt = parsed.batteryLowPower ?? 0
            let origAC = parsed.acLowPower ?? 0
            let snapshot = SavedLowPower(battery: origBatt, ac: origAC)
            if origBatt == 1 && origAC == 1 {
                savedLowPower = snapshot
                darkLowPowerActive = true
                persistSavedLowPower(snapshot)
            } else {
                let res = run("/usr/bin/pmset", ["-a", "lowpowermode", "1"])
                if res.status == 0 {
                    savedLowPower = snapshot
                    darkLowPowerActive = true
                    persistSavedLowPower(snapshot)
                    lpmChanged = true
                }
            }
        } else if !wantDarkLpm && (darkLowPowerActive || savedLowPower != nil) {
            lpmChanged = restoreLowPower(run: run)
        }

        // 2. Power Nap opt-in override (only touched when user explicitly sets non-nil value)
        if let wantDisablePowerNap = settings.disablePowerNap,
           appliedPowerNap != wantDisablePowerNap || powerNapDisabled != wantDisablePowerNap {
            let targetVal = wantDisablePowerNap ? "0" : "1"
            let res = run("/usr/bin/pmset", ["-a", "powernap", targetVal])
            if res.status == 0 {
                appliedPowerNap = wantDisablePowerNap
                powerNapDisabled = wantDisablePowerNap
            }
        }

        // 3. Spotlight indexing opt-in override (only touched when user explicitly sets non-nil value)
        if let wantDisableSpotlight = settings.disableSpotlightIndexing,
           appliedSpotlight != wantDisableSpotlight || spotlightDisabled != wantDisableSpotlight {
            let targetVal = wantDisableSpotlight ? "off" : "on"
            let res = run("/usr/bin/mdutil", ["-i", targetVal, "/"])
            if res.status == 0 {
                appliedSpotlight = wantDisableSpotlight
                spotlightDisabled = wantDisableSpotlight
            }
        }

        return lpmChanged
    }

    @discardableResult
    mutating func restoreLowPower(run: Runner = BackgroundPowerController.defaultRunner) -> Bool {
        guard let saved = savedLowPower else {
            darkLowPowerActive = false
            persistSavedLowPower(nil)
            return false
        }
        var changed = false
        if saved.battery != 1 || saved.ac != 1 {
            let args: [String]
            if saved.battery == saved.ac {
                args = ["-a", "lowpowermode", "\(saved.battery)"]
            } else {
                args = ["-b", "lowpowermode", "\(saved.battery)", "-c", "lowpowermode", "\(saved.ac)"]
            }
            let res = run("/usr/bin/pmset", args)
            if res.status != 0 {
                // Keep savedLowPower so next tick / shutdown retries restoration cleanly.
                return false
            }
            changed = true
        }
        savedLowPower = nil
        darkLowPowerActive = false
        persistSavedLowPower(nil)
        return changed
    }

    mutating func stop(run: Runner = BackgroundPowerController.defaultRunner) {
        if darkLowPowerActive || savedLowPower != nil {
            _ = restoreLowPower(run: run)
        }
    }
}

final class SleepService {
    private var settings = SleepSettings()
    private var policy: SleepPolicy
    private var assertion: IOPMAssertionID = 0
    private var activity: IOPMAssertionID = 0
    private var peripherals = PeripheralActivity()
    private var bgPower = BackgroundPowerController()
    private var configVersion: TimeInterval?
    private var transfers = TransferActivity()
    private var lastActivityCheck = -Double.infinity
    private var report = SleepReport()
    private var published: SleepReport?
    private var nextPublish: TimeInterval = 0
    private var configError: String?
    private var actionError: String?
    private var errorUntil: TimeInterval = 0
    private static let keyControl = "machdep.sm8750_policy_key_mode"

    static func isFusOrUnlockTransitionActive(
        handoffPath: String = ELDEN_FUS_HANDOFF_PATH,
        phasePath: String = ELDEN_UNLOCK_PHASE_PATH,
        nowMs: UInt64 = eldenMonotonicMs()
    ) -> Bool {
        eldenIsTransitionActiveAt(handoffPath, phasePath, nowMs, true, nil, 0)
    }

    init() {
        let last = SleepReport.read()
        policy = SleepPolicy(handledTimer: last?.lastTimer, timerState: last?.timerState,
                             handledDisplay: last?.lastDisplay)
    }

    private func hold(_ enabled: Bool) {
        if enabled && assertion == 0 {
            let code = IOPMAssertionCreateWithName("PreventUserIdleSystemSleep" as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn), "Elden 后台运行" as CFString, &assertion)
            if code != kIOReturnSuccess { report.error = "系统拒绝保持运行" }
        } else if !enabled && assertion != 0 {
            if IOPMAssertionRelease(assertion) == kIOReturnSuccess { assertion = 0 }
            else { report.error = "无法解除保持运行" }
        }
        report.hold = assertion != 0
    }

    func stop() {
        bgPower.stop()
        hold(false)
        if report.keyMode != nil { _ = writeSysctlInt32(Self.keyControl, 0) }
    }

    /// Returns true if dark-screen Low Power Mode transitioned so caller can re-evaluate clocks immediately.
    @discardableResult
    func tick(_ sample: SleepSample, configVersion version: Double,
              transitionPending: () -> Bool, dockActive: () -> Bool) -> Bool {
        var s = sample
        if version != configVersion {
            configVersion = version
            lastActivityCheck = -.infinity
            actionError = nil
            do {
                settings = try SleepSettings.load()
                configError = nil
            } catch {
                settings = SleepSettings()
                configError = "读取休眠设置失败"
            }
        }
        if s.uptime >= errorUntil { actionError = nil }
        report.error = configError ?? actionError
        report.saving = settings.saving(s)
        report.docked = s.docked
        let pollInputs = settings.wakeWithKeyboard && !report.saving
        if !s.displayOn || s.uptime - lastActivityCheck >= 2 {
            s.peripheralInput = peripherals.update(pollInputs ? PeripheralActivity.timestamps() : [:])
        }
        let profile = s.plugged ? settings.plugged : settings.battery
        if s.uptime - lastActivityCheck >= 2 || (!s.displayOn && profile.sleepSeconds > 0) {
            lastActivityCheck = s.uptime
            report.audio = settings.protectAudio && outputRunning()
            if settings.protectTransfers {
                report.transfer = transfers.update(TransferActivity.counters(),
                    disks: TransferActivity.diskCounters(), now: s.uptime)
            } else {
                transfers = TransferActivity()
                report.transfer = false
            }
        }
        s.playing = report.audio
        s.transferring = report.transfer
        s.keyboardOrMouse = pollInputs && peripherals.connected
        report.peripheral = s.keyboardOrMouse
        if settings.idleDue(s) { s.displayBusy = displayHeld() }
        func fail(_ reason: String) {
            report.error = reason
            actionError = reason
            errorUntil = s.uptime + 15
        }
        func blankDisplay(keepRunning: Bool) -> SleepPolicy.Submission {
            hold(keepRunning)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            process.arguments = ["displaysleepnow"]
            guard !transitionPending() else { return .deferred }
            do {
                try process.run()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else {
                    fail("系统拒绝息屏")
                    return .rejected
                }
                return .accepted
            } catch {
                fail("无法执行息屏")
                return .rejected
            }
        }
        func requestSleep() -> SleepPolicy.Submission {
            let port = IOPMFindPowerManagement(kIOMainPortDefault)
            defer { if port != 0 { IOServiceClose(port) } }
            guard !dockActive(), !transitionPending() else { return .deferred }
            hold(false)
            guard port != 0, IOPMSleepSystem(port) == kIOReturnSuccess else {
                fail("系统拒绝休眠")
                return .rejected
            }
            return .accepted
        }
        let decision = policy.evaluate(settings, s, otherSleepHold: otherSleepHold,
                                       blankDisplay: blankDisplay, requestSleep: requestSleep)
        if let current = readSysctlInt32(Self.keyControl) {
            report.keyMode = ShortPress(rawValue: current)
            if !s.keyPending && current != decision.key.rawValue {
                if writeSysctlInt32(Self.keyControl, decision.key.rawValue) { report.keyMode = decision.key }
                else { report.error = "电源键设置未生效" }
            }
        }
        hold(decision.hold)
        let darkKeepActive = !s.displayOn && decision.hold && decision.action != .sleep
        let lpmChanged = bgPower.sync(settings: settings, darkKeepActive: darkKeepActive)
        report.darkLowPowerActive = bgPower.darkLowPowerActive
        report.powerNapDisabled = bgPower.powerNapDisabled
        report.spotlightDisabled = bgPower.spotlightDisabled
        if decision.action == .wake {
            let code = IOPMAssertionDeclareUserActivity("Elden 键鼠唤亮" as CFString, kIOPMUserActiveLocal, &activity)
            if code != kIOReturnSuccess { fail("键鼠唤亮失败") }
        }
        report.lastTimer = policy.handledTimer
        report.lastDisplay = policy.handledDisplay
        report.timerState = policy.timerState
        publish(at: s.uptime)
        return lpmChanged
    }

    private func publish(at uptime: TimeInterval) {
        if report != published && uptime >= nextPublish {
            do {
                try JSONEncoder().encode(report).write(to: SleepReport.url, options: .atomic)
                published = report
            } catch {
                NSLog("Sleep report: %@", error.localizedDescription)
                nextPublish = uptime + 10
            }
        }
    }
}
