#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Host unit tests for DisplayRefreshSync (WindowServer <-> DPU Hz sync) and
# ShaderWarmupLedger (iDroid-inspired narrow cache key + crash quarantine).
set -eu
cd "$(dirname "$0")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# 1. Test DisplayRefreshSync.targetWsHz directly from EldenStatus.swift
python3 - "$tmp/sync_core.swift" <<'PY'
import sys
from pathlib import Path

src = Path("EldenStatus.swift").read_text(encoding="utf-8")
start = src.index("enum DisplayRefreshSync {")
end = src.index("\n// MARK: - Panel components", start)
snippet = "import CoreGraphics\nimport Foundation\n\n" + src[start:end] + "\n"
Path(sys.argv[1]).write_text(snippet, encoding="utf-8")
PY

cat >> "$tmp/sync_core.swift" <<'TEST'
// Fixed mode: always sync when WindowServer Hz differs; no-op when matched.
assert(DisplayRefreshSync.targetWsHz(configMode: "120", dailyHz: 120, currentWsHz: 144) == 120)
assert(DisplayRefreshSync.targetWsHz(configMode: "120", dailyHz: 120, currentWsHz: 165) == 120)
assert(DisplayRefreshSync.targetWsHz(configMode: "120", dailyHz: 120, currentWsHz: 60) == 120)
assert(DisplayRefreshSync.targetWsHz(configMode: "120", dailyHz: 120, currentWsHz: 120) == nil)
assert(DisplayRefreshSync.targetWsHz(configMode: "165", dailyHz: 120, currentWsHz: 120) == 165)
assert(DisplayRefreshSync.targetWsHz(configMode: "90", dailyHz: 120, currentWsHz: 144) == 90)
assert(DisplayRefreshSync.targetWsHz(configMode: "60", dailyHz: 120, currentWsHz: 120) == 60)

// Auto mode (passive launch, userInitiated=false): sync on non-integer beat-frequency mismatch
// (144/165 vs 120; 120/144/165 vs 90), preserve matched ceiling (120==120) and exact integer divisors (60 divides 120).
assert(DisplayRefreshSync.targetWsHz(configMode: "auto", dailyHz: 120, currentWsHz: 144) == 120)
assert(DisplayRefreshSync.targetWsHz(configMode: "auto", dailyHz: 120, currentWsHz: 165) == 120)
assert(DisplayRefreshSync.targetWsHz(configMode: "auto", dailyHz: 120, currentWsHz: 90) == 120)
assert(DisplayRefreshSync.targetWsHz(configMode: "auto", dailyHz: 120, currentWsHz: 120) == nil)
assert(DisplayRefreshSync.targetWsHz(configMode: "auto", dailyHz: 120, currentWsHz: 60) == nil)
assert(DisplayRefreshSync.targetWsHz(configMode: "auto", dailyHz: 90, currentWsHz: 120) == 90)
assert(DisplayRefreshSync.targetWsHz(configMode: "auto", dailyHz: 90, currentWsHz: 144) == 90)
assert(DisplayRefreshSync.targetWsHz(configMode: "auto", dailyHz: 90, currentWsHz: 90) == nil)
assert(DisplayRefreshSync.targetWsHz(configMode: "auto", dailyHz: 120, currentWsHz: 0) == nil)

// Auto mode (explicit user switch, userInitiated=true): Fixed 60 Hz -> Auto (120/90) MUST restore ceiling,
// and user-initiated Fixed 165 Hz while already at session-only 165 Hz MUST still return 165 to persist permanently.
assert(DisplayRefreshSync.targetWsHz(configMode: "auto", dailyHz: 120, currentWsHz: 60, userInitiated: true) == 120)
assert(DisplayRefreshSync.targetWsHz(configMode: "auto", dailyHz: 90, currentWsHz: 60, userInitiated: true) == 90)
assert(DisplayRefreshSync.targetWsHz(configMode: "auto", dailyHz: 120, currentWsHz: 120, userInitiated: true) == 120)
assert(DisplayRefreshSync.targetWsHz(configMode: "auto", dailyHz: 90, currentWsHz: 120, userInitiated: true) == 90)
assert(DisplayRefreshSync.targetWsHz(configMode: "165", dailyHz: 120, currentWsHz: 165, userInitiated: true) == 165)
assert(DisplayRefreshSync.targetWsHz(configMode: "165", dailyHz: 120, currentWsHz: 165, userInitiated: false) == nil)
assert(DisplayRefreshSync.targetWsHz(configMode: "120", dailyHz: 120, currentWsHz: 120, userInitiated: true) == 120)
assert(DisplayRefreshSync.targetWsHz(configMode: "120", dailyHz: 120, currentWsHz: 120, userInitiated: false) == nil)

// Full daemon-follow transition matrix:
// auto 120 -> Steam 165 -> exit Steam 120 -> idle drop 60 (ignored!) -> thermal cap 90 -> fixed 60 -> auto 120 -> Steam 165
assert(DisplayRefreshSync.daemonTargetWsHz(
    configMode: "auto", dailyHz: 120, daemonHz: 120, daemonConfigMode: "auto",
    daemonReason: "自动 · 日常交互", idleDropped: false, displayOn: true, currentWsHz: 120) == nil)
assert(DisplayRefreshSync.daemonTargetWsHz(
    configMode: "auto", dailyHz: 120, daemonHz: 165, daemonConfigMode: "auto",
    daemonReason: "自动 · 游戏加速", idleDropped: false, displayOn: true, currentWsHz: 120) == 165)
assert(DisplayRefreshSync.daemonTargetWsHz(
    configMode: "auto", dailyHz: 120, daemonHz: 144, daemonConfigMode: "auto",
    daemonReason: "自动 · 游戏加速", idleDropped: false, displayOn: true, currentWsHz: 120) == 144)
assert(DisplayRefreshSync.daemonTargetWsHz(
    configMode: "auto", dailyHz: 120, daemonHz: 120, daemonConfigMode: "auto",
    daemonReason: "自动 · 日常交互", idleDropped: false, displayOn: true, currentWsHz: 165) == 120)
assert(DisplayRefreshSync.daemonTargetWsHz(
    configMode: "auto", dailyHz: 90, daemonHz: 90, daemonConfigMode: "auto",
    daemonReason: "自动 · 日常交互", idleDropped: false, displayOn: true, currentWsHz: 165) == 90)
// Transient idle drops MUST be ignored (both via idleDropped flag and legacy reason fallback).
assert(DisplayRefreshSync.daemonTargetWsHz(
    configMode: "auto", dailyHz: 120, daemonHz: 60, daemonConfigMode: "auto",
    daemonReason: "自动 · 静置省电", idleDropped: true, displayOn: true, currentWsHz: 120) == nil)
assert(DisplayRefreshSync.daemonTargetWsHz(
    configMode: "auto", dailyHz: 120, daemonHz: 60, daemonConfigMode: "auto",
    daemonReason: "自动 · 离电静置省电", idleDropped: nil, displayOn: true, currentWsHz: 120) == nil)
// Non-idle thermal/low-power caps still follow daemon Hz cleanly.
assert(DisplayRefreshSync.daemonTargetWsHz(
    configMode: "auto", dailyHz: 120, daemonHz: 90, daemonConfigMode: "auto",
    daemonReason: "自动 · 温控降刷", idleDropped: false, displayOn: true, currentWsHz: 120) == 90)
assert(DisplayRefreshSync.daemonTargetWsHz(
    configMode: "auto", dailyHz: 120, daemonHz: 60, daemonConfigMode: "auto",
    daemonReason: "自动 · 低电量模式", idleDropped: false, displayOn: true, currentWsHz: 120) == 60)
// Stale daemonConfigMode (daemon hasn't reloaded config after user switched 60 -> auto) is ignored.
assert(DisplayRefreshSync.daemonTargetWsHz(
    configMode: "auto", dailyHz: 120, daemonHz: 60, daemonConfigMode: "60",
    daemonReason: "手动省电", idleDropped: false, displayOn: true, currentWsHz: 120) == nil)
// Dark display must never reconfigure WindowServer.
assert(DisplayRefreshSync.daemonTargetWsHz(
    configMode: "auto", dailyHz: 120, daemonHz: 165, daemonConfigMode: "auto",
    daemonReason: "息屏休眠", idleDropped: false, displayOn: false, currentWsHz: 120) == nil)
// Fixed 60 -> auto 120 -> Steam 165 end-to-end decision check:
assert(DisplayRefreshSync.daemonTargetWsHz(
    configMode: "60", dailyHz: 120, daemonHz: 60, daemonConfigMode: "60",
    daemonReason: "手动省电", idleDropped: false, displayOn: true, currentWsHz: 120) == 60)
assert(DisplayRefreshSync.daemonTargetWsHz(
    configMode: "auto", dailyHz: 120, daemonHz: 120, daemonConfigMode: "auto",
    daemonReason: "自动 · 日常交互", idleDropped: false, displayOn: true, currentWsHz: 60) == 120)

// Debouncer: rapid Alt-Tab (120 -> 165 -> 120 within 0.6s) must NOT commit; sustained >=1.0s commits once.
var db = DisplayRefreshSync.Debouncer(dwellSec: 1.0, cooldownSec: 1.5)
assert(db.evaluate(desiredHz: 165, now: 10.0) == nil)
assert(db.evaluate(desiredHz: 165, now: 10.5) == nil)
assert(db.evaluate(desiredHz: nil, now: 10.6) == nil) // Alt-Tab back to desktop cancelled boost
assert(db.evaluate(desiredHz: 165, now: 20.0) == nil)
assert(db.evaluate(desiredHz: 165, now: 21.1) == 165) // Sustained Steam session commits 165 Hz
// Cooldown suppresses immediate flip right after commit, then commits once dwell + cooldown pass.
assert(db.evaluate(desiredHz: 120, now: 21.5) == nil)
assert(db.evaluate(desiredHz: 120, now: 22.5) == nil) // dwell 1.0 ok, cooldown 1.4 < 1.5
assert(db.evaluate(desiredHz: 120, now: 22.7) == 120) // cooldown 1.6 >= 1.5 -> commits 120 Hz
// Explicit user switch suppresses daemon override during cooldown window.
db.recordExternalCommit(at: 30.0)
assert(db.evaluate(desiredHz: 60, now: 30.2) == nil)
assert(db.evaluate(desiredHz: 60, now: 31.3) == nil) // cooldown 1.3 < 1.5
assert(db.evaluate(desiredHz: 60, now: 31.6) == 60)

// ShaderCacheWakePreloader.Gate: respects cooldown, low-power mode, and serious/critical thermals.
var wakeGate = ShaderCacheWakePreloader.Gate(cooldownSec: 20.0)
assert(!wakeGate.shouldTrigger(now: 100.0, lowPowerMode: true, thermalState: .nominal))
assert(!wakeGate.shouldTrigger(now: 100.0, lowPowerMode: false, thermalState: .serious))
assert(!wakeGate.shouldTrigger(now: 100.0, lowPowerMode: false, thermalState: .critical))
assert(wakeGate.shouldTrigger(now: 100.0, lowPowerMode: false, thermalState: .nominal))
assert(!wakeGate.shouldTrigger(now: 110.0, lowPowerMode: false, thermalState: .nominal))
assert(!wakeGate.shouldTrigger(now: 119.9, lowPowerMode: false, thermalState: .fair))
assert(wakeGate.shouldTrigger(now: 120.0, lowPowerMode: false, thermalState: .fair))
print("PASS DisplayRefreshSync targetWsHz, daemonTargetWsHz, Debouncer, and ShaderCacheWakePreloader.Gate")
TEST

# Compile the daemon policy and GUI decision code together, without either entrypoint.
grep -q '^// MARK: - Main Loop$' elden-refreshd.swift
sed '/^\/\/ MARK: - Main Loop$/,$d' elden-refreshd.swift > "$tmp/main.swift"
cat "$tmp/sync_core.swift" >> "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'TEST'
do {
    var cfg = RefreshConfig()
    var b = BatteryReading()
    func decide(_ idle: Double, game: Bool = false, tier: ThermalVrrTier = .normal) -> RefreshDecision {
        resolveRefreshDecision(cfg: cfg, idle: idle, lowPowerMode: false, battery: b,
                               isGame: game, thermalTier: tier)
    }
    assert(decide(3.99).targetHz == 120 && decide(4).idleDropped)
    b.update(external: false, capacity: 80)
    assert(decide(2.49).targetHz == 120 && decide(2.5).idleDropped)
    assert(decide(0, game: true).targetHz == 165)
    for (pct, hz) in [(41,120),(40,90),(41,90),(42,120),(20,60),(21,60),(22,90)] {
        b.update(external: false, capacity: pct)
        assert(decide(0).targetHz == hz && b.percent == pct)
    }
    assert(decide(0, game: true).targetHz == 120)
    b.update(external: false, capacity: 20)
    b.update(external: nil, capacity: nil)
    assert(b.isLow && decide(0).fixedOverride)
    b.update(external: true, capacity: 20)
    assert(!b.isLow && !b.isMidLow && decide(0).targetHz == 120)
    assert(decide(0, tier: .warm).targetHz == 90)
    assert(decide(0, tier: .hot).targetHz == 60)
    assert(decide(0, game: true, tier: .hot).targetHz == 90)
    cfg.mode = "144"
    assert(decide(30).targetHz == 144 && decide(30).fixedOverride)
    cfg.mode = "auto"
    var probes = 0
    func idleTimes(on: Bool = true, low: Bool = false, game: Bool = false,
                   tier: ThermalVrrTier = .normal, sleep: Bool = false) -> (Double, Double) {
        RefreshController.idleTimes(cfg: cfg, displayOn: on, low: low, game: game,
                                    tier: tier, sleepDue: sleep) {
            probes += 1
            return 5
        }
    }
    assert(idleTimes(sleep: true) == (5,5) && probes == 1)
    assert(idleTimes(on: false, sleep: true) == (0,5) && probes == 2)
    assert(idleTimes(on: false) == (0,0) && idleTimes(game: true) == (0,0))
    assert(idleTimes(low: true) == (0,0) && idleTimes(tier: .hot) == (0,0) && probes == 2)
    cfg.idle_drop = false
    assert(idleTimes() == (0,0) && probes == 2)
    cfg.idle_drop = true
    assert(idleTimes().0 == 5 && probes == 3)
    var controller = RefreshController(initialMode: 0)
    var panel: Int32 = 0
    var reads = 0
    var writes: [Int32] = []
    func tick(_ idle: Double, _ t: Double, wake: Bool = false, fail: Bool = false) {
        let d = decide(idle)
        controller.sync(hz: d.targetHz, uptime: t, woke: wake, read: { key in
            assert(key == "machdep.sm8750_dpu_mode")
            reads += 1
            return panel
        }, write: { _, value in
            if fail { return false }
            writes.append(value)
            panel = value
            return true
        })
        assert(controller.mode == panel)
        if !fail {
            assert(DisplayRefreshSync.daemonTargetWsHz(configMode: cfg.mode, dailyHz: 120,
                daemonHz: hz(forModeIndex: panel), daemonConfigMode: cfg.mode, daemonReason: d.reason,
                idleDropped: d.idleDropped, displayOn: true, currentWsHz: 120) == nil)
        }
    }
    tick(4, 0)
    tick(5, 1)
    tick(0, 1.1)
    tick(0.2, 1.3)
    assert(reads == 2 && writes == [4,0])
    panel = 4
    tick(0, 1.4, wake: true)
    assert(writes == [4,0,0])
    panel = 3
    tick(0, 3.5, fail: true)
    assert(controller.mode == 3)
    tick(0, 3.75)
    tick(0, 6)
    assert(reads == 6 && writes == [4,0,0,0])
    for (on, mode, dropped, fixed, delay) in [
        (true,"auto",true,false,100000), (true,"auto",false,false,250000),
        (true,"auto",false,true,500000), (true,"90",false,false,500000),
        (false,"auto",false,false,1000000)
    ] {
        assert(nextPollIntervalUs(displayOn: on, mode: mode, idleDropped: dropped,
                                  fixedOverride: fixed) == useconds_t(delay))
    }
}
do {
    var tracker = ThermalVrrTracker()
    var r = ThermalReading()
    r.validState = true
    r.skinC = 36
    r.xoC = 50
    assert(tracker.update(r, now: 0) == .hot)
    r.xoC = 40
    assert(tracker.update(r, now: 2) == .hot)
    assert(tracker.update(ThermalReading(), now: 12) == .hot)
    assert(tracker.update(r, now: 14) == .hot)
    assert(tracker.update(r, now: 24) == .warm)
    assert(tracker.update(r, now: 26) == .warm)
    r.skinC = 0
    assert(tracker.update(r, now: 36) == .warm)
    r.skinC = 40
    assert(tracker.update(r, now: 38) == .warm)
    assert(tracker.update(r, now: 48) == .normal)
}
print("PASS battery hysteresis, thermal dwell, idle touch, DPU retries and wake convergence")
TEST
swiftc "$tmp/main.swift" -framework CoreGraphics -framework Foundation -framework IOKit -o "$tmp/test_refresh"
"$tmp/test_refresh"

# 2. Test ShaderWarmupLedger (narrow key, warm skip, crash quarantine, compiler-key reset, force)
grep -q '^// MARK: - Main Entrypoint$' EldenShaderWarmup.swift
sed '/^\/\/ MARK: - Main Entrypoint$/,$d' EldenShaderWarmup.swift > "$tmp/warmup_core.swift"
cat >> "$tmp/warmup_core.swift" <<'TEST'
let root = FileManager.default.temporaryDirectory.appendingPathComponent("elden-warmup-test-\(UUID().uuidString)", isDirectory: true)
defer { try? FileManager.default.removeItem(at: root) }
let ledger = ShaderWarmupLedger(dir: root)

let keyA = ShaderWarmupLedger.computeCacheKey(compilerIdentityData: Data([1, 2, 3, 4]), osBuild: "26C62")
let keyA2 = ShaderWarmupLedger.computeCacheKey(compilerIdentityData: Data([1, 2, 3, 4]), osBuild: "26C62")
let keyB = ShaderWarmupLedger.computeCacheKey(compilerIdentityData: Data([9, 9, 9, 9]), osBuild: "26C62")
assert(keyA == keyA2 && keyA != keyB && keyA.count == 64)

let stages = ["s1", "s2", "s3"]
var executed: [String] = []
let r1 = try! ledger.runAll(cacheKey: keyA, stages: stages, force: false) { st in
    executed.append(st)
    return st != "s2"
}
assert(r1.ran && r1.completed == ["s1", "s3"] && r1.skipped == ["s2"] && executed == stages)
assert((try! String(contentsOf: ledger.progressURL, encoding: .utf8)) == "done 2 3 1\n")

// Warm run with same narrow compiler key: must skip completely (0 executions).
executed.removeAll()
let r2 = try! ledger.runAll(cacheKey: keyA, stages: stages, force: false) { st in
    executed.append(st); return true
}
assert(!r2.ran && executed.isEmpty)
assert((try! String(contentsOf: ledger.progressURL, encoding: .utf8)) == "idle 2 3 1\n")

// An already warm installation keeps its narrow key; only a forced or cold
// run may enter the new stage. A failure there cannot disable the blur chain.
do {
    let extra = DesktopWarmup.stage
    let plan = ["coreimage.blur-chain", extra]
    let desktop = ShaderWarmupLedger(dir: root.appendingPathComponent("desktop"))
    assert(DesktopWarmup.allowed(elapsed: 4.99, lowPower: false, thermal: .nominal))
    assert(DesktopWarmup.allowed(elapsed: 2.0, lowPower: false, thermal: .fair))
    assert(!DesktopWarmup.allowed(elapsed: 5.0, lowPower: false, thermal: .nominal))
    assert(!DesktopWarmup.allowed(elapsed: 0, lowPower: true, thermal: .nominal))
    for pressure in [ProcessInfo.ThermalState.serious, .critical] {
        assert(!DesktopWarmup.allowed(elapsed: 0, lowPower: false, thermal: pressure))
    }
    _ = try! desktop.runAll(cacheKey: keyA, stages: [plan[0]], force: false) { _ in true }
    let warm = try! desktop.runAll(cacheKey: keyA, stages: plan, force: false) { _ in fatalError() }
    assert(!warm.ran && warm.completed == [plan[0]])
    assert((try! String(contentsOf: desktop.progressURL, encoding: .utf8)) == "idle 1 1 0\n")
    let cold = try! desktop.runAll(cacheKey: keyA, stages: plan, force: true) { stage in
        let marker = try String(contentsOf: desktop.currentURL, encoding: .utf8)
        assert(marker == stage + "\n")
        return true
    }
    assert(cold.completed == plan)
    try! desktop.beginStage(extra)
    _ = try! desktop.recoverCrashMarker()
    try! desktop.beginStage(extra)
    let replay = try! desktop.runAll(cacheKey: keyA, stages: plan, force: true) { stage in
        assert(stage == plan[0])
        return true
    }
    assert(replay.completed == [plan[0]] && replay.skipped == [extra])
    assert(desktop.loadQuarantine() == [extra])
}

// 2-strike crash recovery (iDroid #3853):
// Strike 1 inside s2 (`current` left behind) + force replay -> records strike 1, retries s2;
// if s2 succeeds on retry, its strike is cleared!
try! ledger.beginStage("s2")
executed.removeAll()
let r3a = try! ledger.runAll(cacheKey: keyA, stages: stages, force: true) { st in
    executed.append(st); return true
}
assert(r3a.ran && r3a.quarantined == nil && r3a.recovery == CrashRecoveryResult(stage: "s2", strikes: 1, quarantined: false))
assert(r3a.completed == stages && r3a.skipped.isEmpty && executed == stages)
assert(ledger.loadQuarantine().isEmpty && ledger.loadCrashStrikes().isEmpty)
assert(!FileManager.default.fileExists(atPath: ledger.currentURL.path))

// Repeated crash (2 consecutive strikes on s2 without intervening success) -> permanently quarantined!
try! ledger.beginStage("s2")
let rec1 = try! ledger.recoverCrashMarker()
assert(rec1 == CrashRecoveryResult(stage: "s2", strikes: 1, quarantined: false))
assert(ledger.loadCrashStrikes()["s2"] == 1 && ledger.loadQuarantine().isEmpty)
try! ledger.beginStage("s2")
executed.removeAll()
let r3 = try! ledger.runAll(cacheKey: keyA, stages: stages, force: true) { st in
    executed.append(st); return true
}
assert(r3.ran && r3.quarantined == "s2" && r3.recovery == CrashRecoveryResult(stage: "s2", strikes: 2, quarantined: true))
assert(r3.completed == ["s1", "s3"] && r3.skipped == ["s2"] && executed == ["s1", "s3"])
assert(ledger.loadQuarantine().contains("s2") && ledger.loadCrashStrikes()["s2"] == nil)
assert(!FileManager.default.fileExists(atPath: ledger.currentURL.path))

// Compiler identity update (keyB): clears old quarantine and strikes, re-runs all stages cleanly.
executed.removeAll()
let r4 = try! ledger.runAll(cacheKey: keyB, stages: stages, force: false) { st in
    executed.append(st); return true
}
assert(r4.ran && r4.completed == stages && r4.skipped.isEmpty && executed == stages && ledger.loadQuarantine().isEmpty && ledger.loadCrashStrikes().isEmpty)

// Regression (compiler upgrade 1st/2nd-run crash): keyA is warm in state.json -> bump to keyB ->
// run 1 crashes inside s2 (strike 1, leaving `current` on disk without updating state.json) ->
// run 2 with keyB MUST NOT wipe `current` (records strike 1 and retries s2) ->
// if run 2 ALSO crashes inside s2 (strike 2), run 3 MUST quarantine s2 and complete s1, s3!
let keyC = ShaderWarmupLedger.computeCacheKey(compilerIdentityData: Data([7, 7, 7, 7]), osBuild: "26C62")
assert(keyC != keyB)
let rootCrash = FileManager.default.temporaryDirectory.appendingPathComponent("elden-warmup-bump-crash-\(UUID().uuidString)", isDirectory: true)
defer { try? FileManager.default.removeItem(at: rootCrash) }
let crashLedger = ShaderWarmupLedger(dir: rootCrash)
// Step 1: Warm on keyA (with s1 quarantined previously, then state.json saved with keyA).
_ = try! crashLedger.runAll(cacheKey: keyA, stages: stages, force: false) { _ in true }
try! crashLedger.appendQuarantine("s1")
assert(crashLedger.loadState()?.cacheKey == keyA)
assert(crashLedger.loadQuarantine().contains("s1"))
// Step 2: Upgrade to keyB; run 1 clears keyA quarantine, persists attempted_key=keyB, starts s2, and "crashes".
var crashedInS2 = false
var sawAttemptedKeyInRun1: String? = nil
var sawClearedQuarantineInRun1 = false
let snapStateBefore = try! Data(contentsOf: crashLedger.stateURL)
_ = try! crashLedger.runAll(cacheKey: keyB, stages: stages, force: false) { st in
    if st == "s2" {
        sawAttemptedKeyInRun1 = crashLedger.loadAttemptedKey()
        sawClearedQuarantineInRun1 = crashLedger.loadQuarantine().isEmpty
        crashedInS2 = true
    }
    return true
}
assert(crashedInS2 && sawAttemptedKeyInRun1 == keyB && sawClearedQuarantineInRun1)
// Rewind state.json back to keyA and leave current="s2" (exact disk state after SIGSEGV inside s2 on run 1 of keyB).
try! snapStateBefore.write(to: crashLedger.stateURL, options: .atomic)
try! crashLedger.beginStage("s2")
assert(crashLedger.loadState()?.cacheKey == keyA)
assert(crashLedger.loadAttemptedKey() == keyB)
// Step 3a: Run 2 records strike 1, does NOT wipe attempted_key, and simulates crashing inside s2 a 2nd time.
let recBump1 = try! crashLedger.recoverCrashMarker()
assert(recBump1 == CrashRecoveryResult(stage: "s2", strikes: 1, quarantined: false))
try! crashLedger.beginStage("s2")
// Step 3b: Run 3 with keyB hits strike 2 -> MUST quarantine s2 and complete s1, s3!
executed.removeAll()
let rBump2 = try! crashLedger.runAll(cacheKey: keyB, stages: stages, force: false) { st in
    executed.append(st); return true
}
assert(rBump2.ran && rBump2.quarantined == "s2" && rBump2.recovery == CrashRecoveryResult(stage: "s2", strikes: 2, quarantined: true))
assert(rBump2.completed == ["s1", "s3"] && rBump2.skipped == ["s2"] && executed == ["s1", "s3"])
assert(crashLedger.loadQuarantine() == ["s2"])
assert(crashLedger.loadState()?.cacheKey == keyB)
// Step 4: Run 4 with keyB is now warm (0 executions).
executed.removeAll()
let rBump3 = try! crashLedger.runAll(cacheKey: keyB, stages: stages, force: false) { st in
    executed.append(st); return true
}
assert(!rBump3.ran && executed.isEmpty)
// Step 5: Upgrade again to keyC clears keyB's s2 quarantine and runs all stages!
executed.removeAll()
let rBump4 = try! crashLedger.runAll(cacheKey: keyC, stages: stages, force: false) { st in
    executed.append(st); return true
}
assert(rBump4.ran && rBump4.completed == stages && rBump4.skipped.isEmpty && crashLedger.loadQuarantine().isEmpty)

// Regression (concurrent run lock): while run A holds run.lock and has an active `current` marker,
// a concurrent run B MUST exit cleanly without incrementing strikes or quarantining run A's in-flight stage!
let rootLock = FileManager.default.temporaryDirectory.appendingPathComponent("elden-warmup-lock-\(UUID().uuidString)", isDirectory: true)
defer { try? FileManager.default.removeItem(at: rootLock) }
let lockLedger = ShaderWarmupLedger(dir: rootLock)
let heldFD = try! lockLedger.tryAcquireRunLock()!
try! lockLedger.beginStage("s2")
executed.removeAll()
let rConcurrent = try! lockLedger.runAll(cacheKey: keyA, stages: stages, force: true) { st in
    executed.append(st); return true
}
assert(!rConcurrent.ran && rConcurrent.quarantined == nil && rConcurrent.recovery == nil && executed.isEmpty)
assert(lockLedger.loadQuarantine().isEmpty && lockLedger.loadCrashStrikes().isEmpty)
assert(FileManager.default.fileExists(atPath: lockLedger.currentURL.path))
assert(!lockLedger.resetQuarantine()) // resetQuarantine also refuses to race with an active run
lockLedger.endStage()
lockLedger.releaseRunLock(heldFD)

// Regression (--reset-quarantine): after a stage is quarantined (2 strikes) and state.json is saved with keyA,
// resetQuarantine() MUST clear quarantine + strikes AND invalidate state.json so the next normal run (force=false)
// re-warms all stages without requiring --force.
try! lockLedger.beginStage("s2")
_ = try! lockLedger.recoverCrashMarker()
try! lockLedger.beginStage("s2")
let rQ1 = try! lockLedger.runAll(cacheKey: keyA, stages: stages, force: false) { _ in true }
assert(rQ1.ran && rQ1.quarantined == "s2" && rQ1.skipped == ["s2"])
assert(!lockLedger.shouldRun(cacheKey: keyA, forceFlag: false))
assert(lockLedger.resetQuarantine())
assert(lockLedger.loadQuarantine().isEmpty && lockLedger.loadCrashStrikes().isEmpty)
assert(lockLedger.shouldRun(cacheKey: keyA, forceFlag: false))
executed.removeAll()
let rQ2 = try! lockLedger.runAll(cacheKey: keyA, stages: stages, force: false) { st in
    executed.append(st); return true
}
assert(rQ2.ran && rQ2.completed == stages && rQ2.skipped.isEmpty && executed == stages)

// ShaderCachePreloader: newest-first selection, byte budget cap, max-file cap, symlink rejection, missing root.
let preloadRoot = FileManager.default.temporaryDirectory.appendingPathComponent("elden-preload-test-\(UUID().uuidString)", isDirectory: true)
defer { try? FileManager.default.removeItem(at: preloadRoot) }
try! FileManager.default.createDirectory(at: preloadRoot, withIntermediateDirectories: true)
let fOld = preloadRoot.appendingPathComponent("old.bin")
let fNew = preloadRoot.appendingPathComponent("new.bin")
let fHuge = preloadRoot.appendingPathComponent("huge.bin")
let fLink = preloadRoot.appendingPathComponent("link.bin")
try! Data(repeating: 0x11, count: 4096).write(to: fOld)
try! Data(repeating: 0x22, count: 8192).write(to: fNew)
try! Data(repeating: 0x33, count: 20480).write(to: fHuge)
try! FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: fOld.path)
try! FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2000)], ofItemAtPath: fNew.path)
try! FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 3000)], ofItemAtPath: fHuge.path)
try! FileManager.default.createSymbolicLink(at: fLink, withDestinationURL: fNew)
let missingRoot = preloadRoot.appendingPathComponent("does-not-exist")

let cands = ShaderCachePreloader.candidateFiles(
    in: [missingRoot, preloadRoot],
    maxTotalBytes: 10_000,
    maxFileBytes: 16_384,
    maxFiles: 8
)
// fHuge exceeds maxFileBytes (16384), fLink is symlink, fNew (8192) is newest and fits; fOld (4096) would exceed 10000.
assert(cands.count == 1 && cands[0].url.lastPathComponent == "new.bin" && cands[0].size == 8192)
let stats = ShaderCachePreloader.preload(
    roots: [missingRoot, preloadRoot],
    maxTotalBytes: 16_384,
    maxFileBytes: 16_384,
    maxFiles: 8
)
assert(stats.files == 2 && stats.bytes == 12_288)

// Forced re-warm crash while state.json is already warm: next non-force run records strike 1 with ran == false
// and preserves prior completedStages/skippedStages in progress file.
try! lockLedger.beginStage("s2")
let rWarmSkip = try! lockLedger.runAll(cacheKey: keyA, stages: stages, force: false) { _ in true }
assert(!rWarmSkip.ran && rWarmSkip.recovery == CrashRecoveryResult(stage: "s2", strikes: 1, quarantined: false))
assert(lockLedger.loadCrashStrikes()["s2"] == 1)
lockLedger.clearCrashStrike(for: "s2")
print("PASS ShaderWarmupLedger 2-strike quarantine, compiler-bump, flock, reset-quarantine, and ShaderCachePreloader")
TEST
swiftc "$tmp/warmup_core.swift" -framework AppKit -framework CoreImage -framework Foundation -framework Metal -o "$tmp/test_warmup"
"$tmp/test_warmup"
