#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Host unit tests for EldenLockWakeState in LockWakeState.swift (no GUI/WindowServer needed).
set -euo pipefail
cd "$(dirname "$0")"
tmp="$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)/elden-switch.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/main.swift" <<'TESTS'
import Foundation

// 1. Idle display sleep -> normal wake triggers lockscreen takeover.
do {
    var st = EldenLockWakeState()
    st.onDisplaySleepBegan(onConsole: true)
    assert(st.isDisplaySleeping && st.isSleeping && st.pendingLockAfterSleep)
    assert(!st.shouldRescueAwakeNativeLock(onConsole: true, screenLocked: true, wakeCheckPending: false))
    assert(st.onDisplayWakeCompleted(onConsole: true, screenLocked: false))
    // A second wake notification and preheated shield teardown must not lose the sleep request.
    assert(st.onSystemWakeCompleted(displayAsleep: false, onConsole: true, screenLocked: true))
    assert(st.consumeWakeLockRequest(screenLocked: false, at: .primary))
    assert(!st.consumeWakeLockRequest(screenLocked: false, at: .primary))
    assert(!st.isSleeping && !st.pendingLockAfterSleep)
    assert(st.beginSwitchAttempt(onConsole: true))
    assert(st.switchedForCurrentLock)
    // Duplicate attempt while already switching is suppressed.
    assert(!st.beginSwitchAttempt(onConsole: true))
    st.onSessionResignedConsole()
    assert(st.switchedForCurrentLock && !st.prelockInFlight && !st.pendingLockAfterSleep)
    st.onSessionReturnedToConsole()
    assert(!st.switchedForCurrentLock && !st.isSleeping && !st.pendingLockAfterSleep)
}

// #53: native lock is still drawing at the early wake check. A notification
// and an asynchronous AuthDB response cannot race the scheduled handoff.
func testNativeLockDuringWake() {
    for stillLocked in [false, true] {
        var st = EldenLockWakeState()
        st.onDisplaySleepBegan(onConsole: true)
        assert(st.onDisplayWakeCompleted(onConsole: true, screenLocked: true))
        assert(!st.consumeWakeLockRequest(screenLocked: true, at: .primary))
        assert(!st.shouldRescueAwakeNativeLock(onConsole: true, screenLocked: true, wakeCheckPending: true))
        st.onNativeUnlock()
        assert(st.pendingLockAfterSleep)
        assert(st.consumeWakeLockRequest(screenLocked: stillLocked, at: .rescue))
        assert(st.beginSwitchAttempt(onConsole: true))
        assert(!st.consumeWakeLockRequest(screenLocked: true, at: .rescue))
    }
    var st = EldenLockWakeState()
    assert(st.onDisplayWakeCompleted(onConsole: true, screenLocked: true))
    assert(!st.consumeWakeLockRequest(screenLocked: true, at: .primary))
    assert(!st.consumeWakeLockRequest(screenLocked: false, at: .rescue))
}
testNativeLockDuringWake()

// 2. Dark wake (didWake while display is still asleep) MUST NOT consume pendingLockAfterSleep.
do {
    var st = EldenLockWakeState()
    st.onDisplaySleepBegan(onConsole: true)
    st.onSystemSleepBegan(onConsole: true)
    assert(st.pendingLockAfterSleep)
    assert(!st.onSystemWakeCompleted(displayAsleep: true, onConsole: true, screenLocked: true))
    assert(!st.consumeWakeLockRequest(screenLocked: true, at: .rescue))
    assert(st.isDisplaySleeping && !st.isSystemSleeping && st.pendingLockAfterSleep)
    // Subsequent real display wake still triggers takeover.
    assert(st.onDisplayWakeCompleted(onConsole: true, screenLocked: true))
    assert(st.consumeWakeLockRequest(screenLocked: true, at: .rescue))
    assert(!st.isSleeping && !st.pendingLockAfterSleep)
}

// 3. System wake with display already awake (s2idle didWake-only path) triggers takeover.
do {
    var st = EldenLockWakeState()
    st.onSystemSleepBegan(onConsole: true)
    assert(st.onSystemWakeCompleted(displayAsleep: false, onConsole: true, screenLocked: false))
    assert(st.consumeWakeLockRequest(screenLocked: false, at: .primary))
    assert(!st.isSleeping && !st.pendingLockAfterSleep)
}

// 4. Awake native LWDefaultScreenLockUI rescue works even if pendingLockAfterSleep was never set.
do {
    var st = EldenLockWakeState()
    assert(st.onDisplayWakeCompleted(onConsole: true, screenLocked: true))
    assert(st.consumeWakeLockRequest(screenLocked: true, at: .rescue))
    // Native unlock completed during the primary wake delay.
    assert(st.onDisplayWakeCompleted(onConsole: true, screenLocked: true))
    assert(!st.consumeWakeLockRequest(screenLocked: false, at: .primary))
    assert(!st.onDisplayWakeCompleted(onConsole: false, screenLocked: true))
    assert(!st.onDisplayWakeCompleted(onConsole: true, screenLocked: false))
    assert(st.shouldRescueAwakeNativeLock(onConsole: true, screenLocked: true, wakeCheckPending: false))
    assert(!st.shouldRescueAwakeNativeLock(onConsole: true, screenLocked: false, wakeCheckPending: false))
    assert(!st.shouldRescueAwakeNativeLock(onConsole: false, screenLocked: true, wakeCheckPending: false))
}

// 5. Cancelling power-key sleep cannot retract an already issued login request.
do {
    var st = EldenLockWakeState()
    st.onPowerKeyPrelockStarted()
    assert(st.prelockInFlight)
    assert(!st.consumeWakeLockRequest(screenLocked: true, at: .rescue))
    assert(st.beginSwitchAttempt(onConsole: true))
    st.onPowerKeyCancelOrTimeout()
    assert(!st.prelockInFlight && st.switchInFlight)
    assert(!st.beginSwitchAttempt(onConsole: true))
    assert(!st.onSwitchVerifyTimeout(onConsole: true, screenLocked: false, soleDesktop: true))
    assert(st.beginSwitchAttempt(onConsole: true))
    st.onSessionResignedConsole()
    st.onPowerKeyCancelOrTimeout()
    assert(!st.switchInFlight && st.switchedForCurrentLock)
}

// 6. Once started, only a verified timeout on the original, sole, locked desktop may retry.
do {
    var st = EldenLockWakeState()
    assert(!st.onSwitchVerifyTimeout(onConsole: true, screenLocked: true, soleDesktop: true))
    assert(st.beginSwitchAttempt(onConsole: true))
    for _ in 0..<EldenLockWakeState.maxNativeRescueRetries {
        assert(st.onSwitchVerifyTimeout(onConsole: true, screenLocked: true, soleDesktop: true))
        assert(st.switchInFlight && !st.beginSwitchAttempt(onConsole: true))
    }
    assert(!st.onSystemWakeCompleted(displayAsleep: false, onConsole: true, screenLocked: true))
    assert(!st.onSwitchVerifyTimeout(onConsole: true, screenLocked: true, soleDesktop: true))
    assert(st.nativeRescueRetries == EldenLockWakeState.maxNativeRescueRetries)
    assert(!st.onDisplayWakeCompleted(onConsole: true, screenLocked: true))
    assert(!st.shouldRescueAwakeNativeLock(onConsole: true, screenLocked: true, wakeCheckPending: false))
    st.onDisplaySleepBegan(onConsole: true)
    assert(!st.onDisplayWakeCompleted(onConsole: true, screenLocked: true))
    assert(st.nativeRescueRetries == 0)
    assert(st.onSwitchVerifyTimeout(onConsole: true, screenLocked: true, soleDesktop: true))
}

// 7. A second wake or queued rescue while the first loginwindow is starting used to
// issue a second SAC request just before the first session signalled readiness.
func testSlowLoginHandoff() {
    for lateSystemWake in [false, true] {
        var st = EldenLockWakeState()
        st.onDisplaySleepBegan(onConsole: true)
        st.onSystemSleepBegan(onConsole: true)
        assert(st.onDisplayWakeCompleted(onConsole: true, screenLocked: true))
        assert(st.consumeWakeLockRequest(screenLocked: true, at: .rescue))
        assert(st.beginSwitchAttempt(onConsole: true))
        if lateSystemWake {
            assert(!st.onSystemWakeCompleted(displayAsleep: false, onConsole: true, screenLocked: true))
        }
        st.onNativeUnlock() // old lock shield teardown cannot retract the switch
        assert(!st.consumeWakeLockRequest(screenLocked: true, at: .rescue))
        assert(!st.shouldRescueAwakeNativeLock(onConsole: true, screenLocked: true, wakeCheckPending: false))
        assert(st.switchInFlight && st.nativeRescueRetries == 0)
        assert(!st.beginSwitchAttempt(onConsole: true))
        st.onSessionResignedConsole()
        assert(!st.onSwitchVerifyTimeout(onConsole: true, screenLocked: true, soleDesktop: true))
        assert(!st.switchInFlight && st.switchedForCurrentLock)
        st.onSessionReturnedToConsole()
        assert(st.beginSwitchAttempt(onConsole: true))
    }
}
testSlowLoginHandoff()

do {
    var st = EldenLockWakeState()
    assert(st.beginSwitchAttempt(onConsole: true))
    assert(!st.onSwitchVerifyTimeout(onConsole: true, screenLocked: true, soleDesktop: false))
    assert(st.nativeRescueRetries == 0)
    assert(!st.onDisplayWakeCompleted(onConsole: true, screenLocked: true))
    assert(!st.beginSwitchAttempt(onConsole: true))
    st.onNativeUnlock()
    assert(st.beginSwitchAttempt(onConsole: true))
    // Verification expiring during sleep must keep phase == .switching (and switchGate held)
    // and defer soleDesktop validation until wake.
    st.onDisplaySleepBegan(onConsole: true)
    assert(!st.onSwitchVerifyTimeout(onConsole: true, screenLocked: true, soleDesktop: false))
    assert(st.switchInFlight && st.switchVerifyDeferred)
    assert(!st.onDisplayWakeCompleted(onConsole: true, screenLocked: true))
    assert(st.consumeDeferredSwitchVerify())
    assert(!st.consumeDeferredSwitchVerify())
    // Wake with another session already starting must NOT retry or release switchGate.
    assert(!st.onSwitchVerifyTimeout(onConsole: true, screenLocked: true, soleDesktop: false))
    assert(st.waitingForUnlock && st.nativeRescueRetries == 0)
    // The next sleep renews verification without allowing an unverified first request.
    st.onDisplaySleepBegan(onConsole: true)
    assert(st.switchInFlight && st.switchVerifyDeferred && !st.beginSwitchAttempt(onConsole: true))
    assert(!st.onSystemWakeCompleted(displayAsleep: true, onConsole: true, screenLocked: true))
    assert(!st.consumeDeferredSwitchVerify())
    assert(!st.onDisplayWakeCompleted(onConsole: true, screenLocked: true))
    assert(!st.consumeWakeLockRequest(screenLocked: true, at: .rescue))
    assert(st.consumeDeferredSwitchVerify())
    assert(st.onSwitchVerifyTimeout(onConsole: true, screenLocked: true, soleDesktop: true))
    assert(st.switchInFlight && st.nativeRescueRetries == 1)
}

for sleep in [false, true] {
    var st = EldenLockWakeState()
    assert(st.beginSwitchAttempt(onConsole: true))
    st.onPowerKeyPrelockStarted()
    assert(!st.onSwitchVerifyTimeout(onConsole: true, screenLocked: false, soleDesktop: true))
    assert(st.switchInFlight && st.nativeRescueRetries == 0)
    if sleep {
        st.onSystemSleepBegan(onConsole: true)
        assert(!st.onSwitchVerifyTimeout(onConsole: false, screenLocked: false, soleDesktop: false))
        assert(!st.onSystemWakeCompleted(displayAsleep: false, onConsole: true, screenLocked: true))
    } else {
        st.onPowerKeyCancelOrTimeout()
    }
    assert(st.switchInFlight && !st.prelockInFlight && st.switchVerifyDeferred)
    assert(st.consumeDeferredSwitchVerify())
    assert(!st.consumeDeferredSwitchVerify())
    assert(st.onSwitchVerifyTimeout(onConsole: true, screenLocked: true, soleDesktop: true))
    assert(st.nativeRescueRetries == 1 && st.switchInFlight)
    assert(!st.onSwitchVerifyTimeout(onConsole: true, screenLocked: false, soleDesktop: true))
    assert(!st.switchedForCurrentLock)
}

do {
    var st = EldenLockWakeState()
    st.onPowerKeyPrelockStarted()
    assert(!st.onDisplayWakeCompleted(onConsole: true, screenLocked: true))
    assert(st.prelockInFlight)
    st.onSystemSleepBegan(onConsole: true)
    assert(st.onSystemWakeCompleted(displayAsleep: false, onConsole: true, screenLocked: true))
    assert(!st.prelockInFlight)
}

// 8. A different TMPDIR must not let the CLI overtake the Aqua process.
func testCrossProcessSwitchGate() throws {
    func probe(_ submit: Bool = false) throws -> Int32 {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
        child.arguments = submit ? ["submit"] : []
        child.environment = ["TMPDIR": "/tmp"]
        try child.run()
        child.waitUntilExit()
        return child.terminationStatus
    }
    let fd = eldenTryLockSwitch()
    precondition(fd >= 0)
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    let busy = try probe()
    assert(busy == 1)
    try handle.close()
    let free = try probe()
    assert(free == 0)
    // Model ctl exiting without observing off-console. Neither a second ctl nor
    // EldenStatus can treat the free descriptor as an unsubmitted request.
    let submitted = try probe(true)
    let refused = try probe(true)
    assert(submitted == 0 && refused == 3)
    // The submitting process has already exited, but its SAC request can still run.
    assert(eldenIsFusOrUnlockTransitionActive())
    let reopened = eldenTryLockSwitch()
    assert(reopened >= 0 && eldenSwitchPending(reopened))
    assert(!eldenBeginSwitch(reopened, false))
    assert(eldenBeginSwitch(reopened, true))
    eldenFinishSwitch(reopened)
    assert(!eldenSwitchPending(reopened))
    // Off-console can arrive before the first plugin callback.
    assert(eldenIsFusOrUnlockTransitionActive())
    eldenClearSwitch(reopened)
    assert(!eldenIsFusOrUnlockTransitionActive())
    close(reopened)
}
try testCrossProcessSwitchGate()

print("PASS: lock wake, slow handoff, bounded recovery and cross-process exclusion")
TESTS

# Keep synthetic pending records out of the running desktop's gate & shared handoff file.
sed -e "s|/org.elden.login-switch.lock|/${tmp##*/}/test.lock|" \
    -e "s|/Users/Shared/elden-fus-handoff|$tmp/test-fus-handoff|" \
    -e "s|/var/run/elden-unlock-phase|$tmp/test-unlock-phase|" \
    ../EldenLockSwitch.h > "$tmp/EldenLockSwitch.h"
clang++ -std=c++17 -Wall -Wextra -Werror -I"$tmp" -x c++ - -o "$tmp/probe" <<'CPP'
#include "EldenLockSwitch.h"
int main(int argc, char **) {
    int fd = eldenTryLockSwitch();
    if (fd < 0) return errno == EWOULDBLOCK ? 1 : 2;
    if (argc > 1 && !eldenBeginSwitch(fd, false)) return 3;
    return 0; // Process exit must release the lock.
}
CPP
swiftc -import-objc-header "$tmp/EldenLockSwitch.h" LockWakeState.swift "$tmp/main.swift" -o "$tmp/test_lock_manager"
"$tmp/test_lock_manager" "$tmp/probe"

# Also run cross-component powerkey bridge & safe-cancel C harness (#110 / #130).
bash ../EldenPowerKeySleep/test_powerkey_bridge.sh
