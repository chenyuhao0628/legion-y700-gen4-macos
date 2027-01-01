#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -eu
cd "$(dirname "$0")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
sed '/^\/\/ MARK: - Main Loop$/,$d' elden-refreshd.swift > "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'TEST'
var config = SleepSettings()
var policy = SleepPolicy()
var input = SleepSample(time: 1000, uptime: 0, displayOn: true, plugged: false, percent: 60, idle: 0)
func tick(_ t: Double, held: Bool = false) -> SleepDecision {
    input.time = 1000 + t
    input.uptime = t
    return policy.evaluate(config, input, otherSleepHold: { held })
}
let legacy = try JSONDecoder().decode(SleepSettings.self, from: Data(#"{"battery":{"key":2}}"#.utf8))
assert(legacy.battery.key == .lock && legacy.battery.sleepSeconds == -1 && !legacy.protectAudio)
assert(legacy.plugged == SleepProfile())
let encoded = try JSONEncoder().encode(legacy)
let decoded = try JSONDecoder().decode(SleepSettings.self, from: encoded)
assert(decoded == legacy)
assert(tick(0) == SleepDecision(key: .sleep, hold: false))
config.battery.key = .lock
config.battery.idleSeconds = 30
config.plugged.key = .display
config.plugged.sleepSeconds = 0
assert(tick(1).key == .lock)
input.plugged = true
assert(tick(2) == SleepDecision(key: .display, hold: true))
input.plugged = false
config.battery.key = .sleep
config.keepRunning = true
input.idle = 30
input.displayBusy = true
assert(tick(30) == SleepDecision(key: .display, hold: true))
input.displayBusy = false
assert(tick(31).action == .blank)
input.displayOn = false
assert(tick(32).hold && tick(900).action == .none)
config.keepRunning = false
config.battery.sleepSeconds = 60
input.displayOn = true
input.idle = 0
assert(tick(901).action == .none)
config.displayRequest = 1902
assert(tick(902).action == .blank)
assert(tick(903).action == .none)
policy = SleepPolicy(handledDisplay: policy.handledDisplay)
assert(tick(904).action == .none)
input.displayOn = false
assert(tick(905).action == .none)
assert(tick(964).action == .none)
assert(tick(965, held: true).action == .none)
input.keyPending = true
assert(tick(966).action == .none)
input.keyPending = false
assert(tick(967).action == .sleep)
assert(tick(968).action == .none)
policy.sleepRejected(at: 968)
assert(tick(1027).action == .none && tick(1028).action == .sleep)
input.displayOn = true
assert(tick(1030).action == .none)
input.displayOn = false
assert(tick(1040).action == .none)
input.plugged = true
assert(tick(1100).action == .none && tick(1400).hold)
input.plugged = false
assert(tick(1401).action == .none)
input.displayOn = true
assert(tick(1440).action == .none && tick(1700).action == .none)

config.keepRunning = true
config.sleepAt = 2800
assert(tick(1799).action == .none)
assert(tick(1800).action == .blank)
input.displayOn = false
assert(tick(1801).action == .none)
assert(tick(1803) == SleepDecision(key: .display, hold: false, action: .sleep))
assert(tick(1804) == SleepDecision(key: .display, hold: false))
policy = SleepPolicy(handledTimer: policy.handledTimer)
assert(tick(1805).action == .none && tick(1810).action == .none)
config.sleepAt = 2812
input.docked = true
assert(tick(1812).action == .none)
input.docked = false
assert(tick(1813).action == .none)
config.sleepAt = 2814
input.displayOn = true
assert(tick(1814).action == .none)
assert(tick(1819).action == .blank)
input.displayOn = false
assert(tick(1820).action == .none)
input.displayOn = true
assert(tick(1821).action == .none && tick(1830).action == .none)
config.sleepAt = 2831
assert(tick(1831).action == .blank)
input.displayOn = false
config.sleepAt = nil
assert(tick(1832).action == .none && tick(1839).action == .none)
config.sleepAt = 2840
assert(tick(1900).action == .none)
config = SleepSettings()
config.protectTransfers = true
config.protectAudio = true
input.transferring = true
assert(tick(1901) == SleepDecision(key: .display, hold: true))
input.transferring = false
input.playing = true
assert(tick(1902).hold)
input.playing = false
assert(!tick(1903).hold)

var transfers = TransferActivity()
func network(_ read: UInt32, _ written: UInt32, at t: Double) -> Bool {
    transfers.update(["en0": .init(received: read, sent: written)], disks: [:], now: t)
}
assert(!network(.max - 2048, 0, at: 1))
assert(!network(34000, 0, at: 3))
assert(network(68000, 0, at: 5))
for t in stride(from: 7.0, through: 33, by: 2) { assert(network(68000, 0, at: t)) }
assert(!network(68000, 0, at: 35))
assert(network(68000, 200000, at: 37))
assert(!transfers.update([:], disks: [2: 100], now: 50))
assert(!transfers.update([:], disks: [2: 3_000_100], now: 52))
assert(transfers.update([:], disks: [2: 6_000_100], now: 54))

func testCopyReleaseWithBackgroundTraffic() {
    var activity = TransferActivity()
    var rx: UInt32 = 0
    var bytes: UInt64 = 0
    let packets: [UInt32] = [0,18,23,11,6,14,8,22,24,12,16,23,13,25,52,13,24,20,29,20,36,13,32,19,39,20,9,19,6]
    for (index, kib) in packets.enumerated() {
        rx += kib * 1024
        if index == 3 { bytes += 32 * 1024 * 1024 }
        if index == 11 { bytes += 3 * 1024 * 1024 }
        let active = activity.update(["en0": .init(received: rx, sent: 0)], disks: [2: bytes], now: Double(index * 2))
        assert(active == (3..<18).contains(index))
    }
}
testCopyReleaseWithBackgroundTraffic()

assert(!PeripheralActivity.accepts(usage: 6, builtIn: true, transport: "USB"))
assert(!PeripheralActivity.accepts(usage: 4, builtIn: false, transport: "USB"))
assert(PeripheralActivity.accepts(usage: 2, builtIn: false, transport: "Bluetooth Low Energy"))
assert(PeripheralActivity.accepts(usage: 6, builtIn: false, transport: "USB"))
assert(PeripheralActivity.accepts(usage: 6, builtIn: false, transport: "BLE"))
assert(!PeripheralActivity.accepts(usage: 6, builtIn: false, transport: "USB", product: "Elden Virtual Keyboard"))
assert(!PeripheralActivity.accepts(usage: 6, builtIn: false, transport: "USB", vendor: 0x1af4, device: 0x4b42))
var events = PeripheralActivity()
assert(!events.update([21: 1000]) && events.connected)
assert(!events.update([21: 1000, 22: 1200]))
assert(events.update([21: 1010]))
assert(!events.update([:]) && !events.connected)
config.wakeWithKeyboard = true
input.keyboardOrMouse = true
assert(tick(1904).hold)
input.peripheralInput = true
assert(tick(1905).action == .wake)
input.displayOn = true
input.idle = 120
input.playing = true
input.percent = 10
config.saveAtLowCharge = true
config.keepRunning = true
assert(tick(1906).key == .sleep)
assert(tick(1911).action == .blank)
input.displayOn = false
assert(tick(1912).action == .none)
assert(tick(1971).action == .none && tick(1972).action == .sleep)
input.plugged = true
assert(tick(1973).key == .display && tick(1974).hold)

func restart() {
    policy = SleepPolicy(handledTimer: policy.handledTimer, timerState: policy.timerState,
                         handledDisplay: policy.handledDisplay)
}
policy = SleepPolicy()
config = SleepSettings()
input = SleepSample(time: 0, uptime: 0, displayOn: true, plugged: false, percent: 60, idle: 0)
config.displayRequest = 3000.01
assert(tick(2000).action == .none && tick(2001).action == .blank)
config.sleepAt = 3010
assert(tick(2010).action == .blank && policy.timerState == .blanking)
restart()
input.displayOn = false
assert(tick(2011).action == .none && policy.timerState == .dark)
restart()
assert(tick(2012).action == .none && tick(2014).action == .sleep)
assert(policy.timerState == .requested)
restart()
assert(tick(2015).action == .none && tick(2019).action == .none)
input.displayOn = true
assert(tick(2020).action == .none)
config.sleepAt = 3025
assert(tick(2025).action == .blank)
input.displayOn = false
assert(tick(2026).action == .none)
restart()
input.displayOn = true
assert(tick(2027).action == .none && policy.timerState == .interrupted)
config.sleepAt = 3035
assert(tick(2035).action == .blank)
input.docked = true
input.displayOn = false
assert(tick(2036).action == .none && policy.timerState == .docked)
input.docked = false
restart()
assert(tick(2037).action == .none && tick(2040).action == .none)
input.displayOn = true
assert(tick(2041).action == .none)
config.sleepAt = 3050
assert(tick(2050).action == .blank)
assert(tick(2060).action == .none && policy.timerState == .failed)
config.sleepAt = 3061
assert(tick(2100).action == .none && policy.timerState == .expired)

// keepRunningPluggedOnly & KeepAliveMode: remembers preferred scope across quick-tile toggle.
var modeCfg = SleepSettings()
assert(modeCfg.keepAliveMode == .off)
modeCfg.keepAliveMode = .pluggedOnly
assert(modeCfg.keepRunning && modeCfg.keepRunningPluggedOnly && modeCfg.keepAliveMode == .pluggedOnly)
modeCfg.keepAliveMode = .off
assert(!modeCfg.keepRunning && modeCfg.keepRunningPluggedOnly && modeCfg.keepAliveMode == .off)
modeCfg.keepRunning = true
assert(modeCfg.keepAliveMode == .pluggedOnly)
modeCfg.keepAliveMode = .always
assert(modeCfg.keepRunning && !modeCfg.keepRunningPluggedOnly && modeCfg.keepAliveMode == .always)

// keepRunningPluggedOnly: holds on AC, releases immediately on battery so deep sleep works overnight.
policy = SleepPolicy()
config = SleepSettings()
config.keepRunning = true
config.keepRunningPluggedOnly = true
input = SleepSample(time: 4000, uptime: 3000, displayOn: true, plugged: true, percent: 80, idle: 0)
assert(tick(3001) == SleepDecision(key: .display, hold: true))
input.plugged = false
assert(tick(3002) == SleepDecision(key: .sleep, hold: false))
// Unplugging while already screen-off with system-default sleep (-1) releases hold immediately.
input.plugged = true
input.displayOn = false
assert(tick(3005).hold)
input.plugged = false
assert(!tick(3006).hold)
// With an explicit battery sleep delay (30 s), unplugging while dark triggers delayed deep sleep cleanly.
input.plugged = true
config.battery.sleepSeconds = 30
assert(tick(3010).hold)
input.plugged = false
assert(tick(3011).action == .none)
assert(tick(3040).action == .none)
let sleepDec = tick(3041)
assert(sleepDec.action == .sleep && !sleepDec.hold)

// PmsetPowerSettings parser & BackgroundPowerController (dark LPM save/restore + Power Nap + Spotlight + crash recovery)
let samplePmset = """
Battery Power:
 Sleep On Power Button 1
 lowpowermode         0
 powernap             1
AC Power:
 Sleep On Power Button 1
 lowpowermode         1
 powernap             1
"""
let parsedPmset = PmsetPowerSettings.parse(pmsetCustomOutput: samplePmset)
assert(parsedPmset.batteryLowPower == 0 && parsedPmset.acLowPower == 1)
assert(parsedPmset.batteryPowerNap == 1 && parsedPmset.acPowerNap == 1 && parsedPmset.powerNapDisabled == false)
assert(BackgroundPowerController.parseSpotlightDisabled("/:\n\tIndexing enabled.\n") == false)
assert(BackgroundPowerController.parseSpotlightDisabled("/:\n\tIndexing disabled.\n") == true)
assert(BackgroundPowerController.parseSpotlightDisabled("unknown") == nil)

do {
    let restoreFile = NSTemporaryDirectory() + "elden-test-lpm-\(getpid()).json"
    unlink(restoreFile)
    defer { unlink(restoreFile) }

    var pmBattLpm = 0
    var pmAcLpm = 1
    var pmPowerNap = 1
    var mdDisabled = false
    var cmds: [String] = []
    let runner: BackgroundPowerController.Runner = { path, args in
        let joined = ([path] + args).joined(separator: " ")
        cmds.append(joined)
        if path == "/usr/bin/pmset" && args == ["-g", "custom"] {
            return (0, "Battery Power:\n lowpowermode \(pmBattLpm)\n powernap \(pmPowerNap)\nAC Power:\n lowpowermode \(pmAcLpm)\n powernap \(pmPowerNap)\n")
        }
        if path == "/usr/bin/pmset" && args == ["-a", "lowpowermode", "1"] {
            pmBattLpm = 1; pmAcLpm = 1; return (0, "")
        }
        if path == "/usr/bin/pmset" && args == ["-b", "lowpowermode", "0", "-c", "lowpowermode", "1"] {
            pmBattLpm = 0; pmAcLpm = 1; return (0, "")
        }
        if path == "/usr/bin/pmset" && args == ["-a", "lowpowermode", "0"] {
            pmBattLpm = 0; pmAcLpm = 0; return (0, "")
        }
        if path == "/usr/bin/pmset" && args == ["-a", "powernap", "0"] {
            pmPowerNap = 0; return (0, "")
        }
        if path == "/usr/bin/pmset" && args == ["-a", "powernap", "1"] {
            pmPowerNap = 1; return (0, "")
        }
        if path == "/usr/bin/mdutil" && args == ["-s", "/"] {
            return (0, mdDisabled ? "/:\n\tIndexing disabled.\n" : "/:\n\tIndexing enabled.\n")
        }
        if path == "/usr/bin/mdutil" && args == ["-i", "off", "/"] {
            mdDisabled = true; return (0, "")
        }
        if path == "/usr/bin/mdutil" && args == ["-i", "on", "/"] {
            mdDisabled = false; return (0, "")
        }
        return (1, "unexpected: \(joined)")
    }

    var ctrl = BackgroundPowerController(restorePath: restoreFile)
    var bgCfg = SleepSettings()
    // Initial sync with nil overrides probes once and makes zero writes.
    assert(!ctrl.sync(settings: bgCfg, darkKeepActive: false, run: runner))
    assert(ctrl.powerNapDisabled == false && ctrl.spotlightDisabled == false && !ctrl.darkLowPowerActive)
    let probeCount = cmds.count
    assert(!ctrl.sync(settings: bgCfg, darkKeepActive: false, run: runner))
    assert(cmds.count == probeCount)

    // Enable darkLowPowerMode + enter dark keep-alive: captures mixed (batt=0, ac=1), sets -a lowpowermode 1.
    bgCfg.darkLowPowerMode = true
    assert(ctrl.sync(settings: bgCfg, darkKeepActive: true, run: runner))
    assert(ctrl.darkLowPowerActive && pmBattLpm == 1 && pmAcLpm == 1)
    assert(FileManager.default.fileExists(atPath: restoreFile))

    // Simulate daemon crash & restart while dark LPM was active, then wake up: restores exact (batt=0, ac=1)!
    var recovered = BackgroundPowerController(restorePath: restoreFile)
    assert(recovered.darkLowPowerActive)
    assert(recovered.sync(settings: bgCfg, darkKeepActive: false, run: runner))
    assert(!recovered.darkLowPowerActive && pmBattLpm == 0 && pmAcLpm == 1)
    assert(!FileManager.default.fileExists(atPath: restoreFile))

    // Power Nap & Spotlight opt-in toggles run once per change.
    bgCfg.disablePowerNap = true
    bgCfg.disableSpotlightIndexing = true
    _ = recovered.sync(settings: bgCfg, darkKeepActive: false, run: runner)
    assert(pmPowerNap == 0 && mdDisabled == true && recovered.powerNapDisabled == true && recovered.spotlightDisabled == true)
    let afterApply = cmds.count
    _ = recovered.sync(settings: bgCfg, darkKeepActive: false, run: runner)
    assert(cmds.count == afterApply)
    bgCfg.disablePowerNap = false
    bgCfg.disableSpotlightIndexing = false
    _ = recovered.sync(settings: bgCfg, darkKeepActive: false, run: runner)
    assert(pmPowerNap == 1 && mdDisabled == false && recovered.powerNapDisabled == false && recovered.spotlightDisabled == false)
}

func testDeferredSleepRequests() {
    var policy = SleepPolicy()
    var cfg = SleepSettings()
    var sample = SleepSample(time: 100, uptime: 100, displayOn: true, plugged: false, percent: 60, idle: 0)
    var blanks = 0, sleeps = 0
    func step(_ at: Double, blocked: Bool = false, reject: Bool = false) -> SleepDecision {
        sample.time = at
        sample.uptime = at
        return policy.evaluate(cfg, sample, blankDisplay: { hold in
            assert(!sample.keyPending)
            assert(hold == cfg.keepRunning)
            guard !blocked else { return .deferred }
            blanks += 1
            return reject ? .rejected : .accepted
        }, requestSleep: {
            assert(!sample.keyPending)
            guard !blocked else { return .deferred }
            sleeps += 1
            return reject ? .rejected : .accepted
        })
    }

    cfg.displayRequest = 100
    sample.keyPending = true
    assert(step(100).action == .none && policy.handledDisplay == nil)
    sample.keyPending = false
    assert(step(100.7).action == .blank && policy.handledDisplay == 100)
    assert(step(101.2).action == .none && blanks == 1)

    // The handoff can start after the sample, just before pmset or IOPMSleepSystem.
    cfg.displayRequest = 102
    assert(step(102, blocked: true).action == .none && policy.handledDisplay == 100)
    policy = SleepPolicy(handledDisplay: policy.handledDisplay)
    assert(step(102.5).action == .blank && policy.handledDisplay == 102)
    assert(step(103).action == .none && blanks == 2)
    cfg.displayRequest = 104
    assert(step(104, blocked: true).action == .none)
    assert(step(109.1).action == .none && blanks == 2)
    cfg.displayRequest = 110
    sample.displayOn = false
    sample.keyPending = true
    assert(step(110).action == .none)
    sample.displayOn = true
    sample.keyPending = false
    assert(step(111).action == .none && blanks == 2)

    cfg.keepRunning = true
    cfg.sleepAt = 120
    assert(step(120, blocked: true).action == .none && policy.timerState == .blanking)
    assert(step(120.5).action == .blank && blanks == 3)
    sample.displayOn = false
    assert(step(121).action == .none && policy.timerState == .dark)
    let deferred = step(123, blocked: true)
    assert(deferred.action == .none && deferred.hold && policy.timerState == .dark && sleeps == 0)
    assert(step(123.5).action == .sleep && policy.timerState == .requested)
    assert(step(124).action == .none && sleeps == 1)
    cfg.sleepAt = 127
    policy = SleepPolicy()
    assert(step(127).action == .none)
    assert(step(129, blocked: true).action == .none && policy.timerState == .dark)
    policy = SleepPolicy(handledTimer: policy.handledTimer, timerState: policy.timerState)
    assert(step(130).action == .none && step(132, reject: true).action == .none)
    assert(policy.timerState == .failed && step(133).action == .none && sleeps == 2)
    cfg.sleepAt = 135
    assert(step(135, blocked: true).action == .none && policy.timerState == .dark)
    sample.docked = true
    assert(step(136).action == .none && policy.timerState == .docked)
    sample.docked = false
    assert(step(137).action == .none && sleeps == 2)
    cfg.sleepAt = 140
    assert(step(140, blocked: true).action == .none)
    assert(step(170).action == .none && policy.timerState == .expired && sleeps == 2)
    sample.displayOn = true
    cfg.displayRequest = 171
    assert(step(171, reject: true).action == .none && blanks == 4)
    assert(step(172).action == .none && blanks == 4)
}
testDeferredSleepRequests()

// Use the daemon's imported lock protocol against real handoff and phase files.
do {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("elden-fence-\(getpid())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fus = dir.appendingPathComponent("fus-handoff").path
    let phase = dir.appendingPathComponent("unlock-phase").path
    func pending(_ now: UInt64) -> Bool {
        SleepService.isFusOrUnlockTransitionActive(handoffPath: fus, phasePath: phase, nowMs: now)
    }

    try "IDLE 10000\n".write(toFile: fus, atomically: true, encoding: .utf8)
    try "DESKTOP 10000\n".write(toFile: phase, atomically: true, encoding: .utf8)
    assert(!pending(10100))
    try "PENDING 10000 2147483647\n".write(toFile: fus, atomically: true, encoding: .utf8)
    assert(pending(15000) && pending(24999) && !pending(25000))

    try "IDLE 26000 25200\n".write(toFile: fus, atomically: true, encoding: .utf8)
    assert(pending(26100))  // DESKTOP is from the previous switch.
    try "SHOWN 25100\n".write(toFile: phase, atomically: true, encoding: .utf8)
    assert(pending(27000))
    try "INVOKE 30000\n".write(toFile: phase, atomically: true, encoding: .utf8)
    assert(pending(35000))
    try "SHOWN 35000\n".write(toFile: phase, atomically: true, encoding: .utf8)
    assert(pending(35449) && !pending(35450))
    try "UNLOCKING 36000\n".write(toFile: phase, atomically: true, encoding: .utf8)
    assert(pending(37000))
    try "DESKTOP 37200\n".write(toFile: phase, atomically: true, encoding: .utf8)
    assert(!pending(37250))
}

print("PASS sleep profiles, blank, lock, background, delayed and timed sleep, low battery, transfers, peripherals, plugged-only keep-alive, dark LPM, PowerNap/Spotlight & FUS transition fence")
TEST
swiftc -import-objc-header ../EldenLockSwitch.h \
    "$tmp/main.swift" ../EldenKeyboard/FocusPolicy.swift SleepPolicy.swift SleepService.swift -o "$tmp/test"
"$tmp/test"
