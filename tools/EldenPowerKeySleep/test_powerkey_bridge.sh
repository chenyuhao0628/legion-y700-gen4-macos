#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Deterministic host unit tests for scripts/elden_powerkey_sleep.c & tools/EldenLockSwitch.h.
# Covers Issues #110 (slow FUS >4.7s & safe cancel at >9.2s) and #130 (wake->INVOKE / UNLOCKING
# power-key race under key_mode=1), plus QuickWake, double-press cancel, and old-kernel fallback.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$DIR/../.." && pwd)"
tmp="$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)/elden-pk-test.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/test_bridge.c" <<'EOF'
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sysexits.h>
#include <unistd.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <IOKit/IOKitLib.h>

static char gTmpDir[512];
static char gCtlPath[600];
static const char *gBridgePath;
static char gFlagPath[600];
static char gReqPath[600];
static char gAckPath[600];
static char gFusPath[600];
static char gPhasePath[600];

#define ELDEN_POWERKEY_TEST_HARNESS 1
#define kUnlockCtlPath gCtlPath
#define kBridgePath gBridgePath
#define ELDEN_FUS_HANDOFF_PATH gFusPath
#define ELDEN_UNLOCK_PHASE_PATH gPhasePath
#define kLockOnSleepFlagPath gFlagPath
#define kPowerKeyReqPath gReqPath
#define kPowerKeyAckPath gAckPath
static void pklog_noop(const char *fmt, ...) { (void)fmt; }
#define PKLOG(fmt, ...) pklog_noop(fmt, ##__VA_ARGS__)

typedef void (*TickCallback)(uint64_t nowMs);

static struct {
  uint64_t clockMs;
  uint64_t pendingSeq;
  int keyMode;
  int deferMs;
  int deferCapMs;
  int protocol;
  uint64_t kernelExpiresAt;
  int forcedSleep;
  uint64_t ctlDuration;
  bool ctlNative;
  bool missingOffConsole;
  int nativeSwitches;
  uint64_t firstBlankMs;
  bool cancelSysctlSupported;
  int authdbOn;
  uint64_t displayRequest;
  bool consoleAtLogin;
  uid_t desktopUid;
  bool consoleUidRoot;
  int ctlReturn;
  int ackCount;
  int lastAckSeq;
  int cancelCount;
  int lastCancelSeq;
  int displaySleepCount;
  int ctlCalls;
  int notifyPrelockCount;
  int notifyCancelCount;
  TickCallback onTick;
} M;

static uint64_t now_ms(void) { return M.clockMs; }

static void write_text(const char *path, const char *s) {
  FILE *f = fopen(path, "w");
  assert(f != NULL);
  fputs(s, f);
  fclose(f);
}

static void set_fus(const char *state, uint64_t ts) {
  char buf[96];
  if (strcmp(state, "PENDING") == 0) {
    snprintf(buf, sizeof(buf), "PENDING %llu %d\n", (unsigned long long)ts, (int)getpid());
  } else {
    snprintf(buf, sizeof(buf), "IDLE %llu\n", (unsigned long long)ts);
  }
  write_text(gFusPath, buf);
}

static void set_phase(const char *phase, uint64_t ts) {
  char buf[96];
  snprintf(buf, sizeof(buf), "%s %llu\n", phase, (unsigned long long)ts);
  write_text(gPhasePath, buf);
}

static void sleep_us(useconds_t us) {
  uint64_t adv = (us + 999u) / 1000u;
  if (adv == 0) adv = 1;
  M.clockMs += adv;
  if (M.onTick) M.onTick(M.clockMs);
  if (M.pendingSeq && M.kernelExpiresAt && M.clockMs >= M.kernelExpiresAt) {
    if (M.protocol != 2) M.forcedSleep++;
    M.pendingSeq = 0;
  }
}

static bool write_sysctl_int(const char *name, int val) {
  if (strcmp(name, "machdep.sm8750_policy_sleep_defer") == 0) {
    int cap = M.deferCapMs > 0 ? M.deferCapMs : 10000;
    M.deferMs = val > cap ? cap : val;
    return true;
  }
  if (strcmp(name, "machdep.sm8750_policy_sleep_ack") == 0) {
    M.ackCount++;
    M.lastAckSeq = val;
    M.pendingSeq = 0;
    return true;
  }
  if (strcmp(name, "machdep.sm8750_policy_sleep_cancel") == 0) {
    M.cancelCount++;
    M.lastCancelSeq = val;
    if (M.cancelSysctlSupported) M.pendingSeq = 0;
    return M.cancelSysctlSupported;
  }
  return false;
}

static bool read_sysctl_int(const char *name, int *out) {
  if (strcmp(name, "machdep.sm8750_policy_sleep_protocol") == 0) {
    *out = M.protocol;
    return M.protocol != 0;
  }
  if (strcmp(name, "machdep.sm8750_policy_sleep_cancel") == 0) {
    *out = 0;
    return M.cancelSysctlSupported;
  }
  if (strcmp(name, "machdep.sm8750_policy_key_mode") == 0) {
    *out = M.keyMode;
    return true;
  }
  if (strcmp(name, "machdep.sm8750_policy_sleep_defer") == 0) {
    *out = M.deferMs;
    return true;
  }
  return false;
}

static void post_notify(const char *name) {
  if (strcmp(name, "org.elden.powerkey.prelock") == 0) M.notifyPrelockCount++;
  else if (strcmp(name, "org.elden.powerkey.cancel") == 0) M.notifyCancelCount++;
}

static bool console_uid_is_root(void) { return M.consoleUidRoot; }

static bool read_u64_prop(io_service_t svc, CFStringRef key, uint64_t *out) {
  (void)svc;
  if (CFEqual(key, CFSTR("sm8750-policy-display-sleep-request")) && M.protocol == 2) {
    *out = M.displayRequest;
    return true;
  }
  if (CFEqual(key, CFSTR("sm8750-policy-display-sleep-seq"))) {
    *out = M.displayRequest >> 32;
    return true;
  }
  if (CFEqual(key, CFSTR("sm8750-policy-power-sleep-pending"))) {
    *out = M.pendingSeq;
    return true;
  }
  return false;
}

static bool is_console_at_loginwindow(uid_t *outDesktopUid) {
  if (outDesktopUid) *outDesktopUid = M.consoleAtLogin ? 0 : M.desktopUid;
  return M.consoleAtLogin;
}

static int unlock_authdb_status(void) { return M.authdbOn; }

static int lock_native_session(void);

static int spawn_bounded(char *const argv[], uint64_t timeoutMs) {
  assert(strcmp(argv[0], "/bin/launchctl") == 0 && strcmp(argv[1], "asuser") == 0);
  assert(strcmp(argv[2], "501") == 0 && strcmp(argv[5], "#501") == 0);
  M.ctlNative = strcmp(argv[7], "lock-native") == 0;
  M.ctlCalls++;
  if (M.ctlNative) {
    assert(strcmp(argv[6], gBridgePath) == 0 && timeoutMs == 8500);
    return lock_native_session();
  }
  assert(strcmp(argv[6], gCtlPath) == 0 && timeoutMs == 3600);
  if (M.ctlDuration) sleep_us((useconds_t)(M.ctlDuration * 1000));
  return M.ctlReturn;
}

static CFDictionaryRef simulated_session(void) {
  if (M.missingOffConsole && M.nativeSwitches) return NULL;
  const void *keys[] = {kCGSessionOnConsoleKey};
  const void *values[] = {M.consoleAtLogin ? kCFBooleanFalse : kCFBooleanTrue};
  return CFDictionaryCreate(NULL, keys, values, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
}

static void simulated_switch(void) { M.nativeSwitches++; }

static bool display_sleep_now(void) {
  if (M.displaySleepCount++ == 0) M.firstBlankMs = M.clockMs;
  return true;
}

#define IOObjectRelease(x) ((void)(x))

// Exercise the real gate and wait loop in an isolated user temp directory.
// Stub the OS session boundary so no test can call SAC on the host desktop.
#define ELDEN_AQUA_LOGIN_SWITCH 1
#define confstr(name, buf, size) ((size_t)snprintf(buf, size, "%s", gTmpDir) + 1)
#define CGSessionCopyCurrentDictionary() simulated_session()
#define dlopen(path, flags) ((void *)1)
#define dlsym(handle, name) simulated_switch
#define usleep(delay) sleep_us(delay)
#include "../tools/EldenLockSwitch.h"
#undef usleep
#undef dlsym
#undef dlopen
#undef CGSessionCopyCurrentDictionary
#undef confstr

static bool is_transition_busy(char *reasonBuf, size_t reasonCap) {
  return eldenIsTransitionActiveAt(gFusPath, gPhasePath, now_ms(), true, reasonBuf, reasonCap);
}

#define geteuid() M.desktopUid
#define CGDisplayIsAsleep(display) 0
#include "../scripts/elden_powerkey_sleep.c"
#undef CGDisplayIsAsleep
#undef geteuid

static void reset_env(uint64_t tStart) {
  memset(&M, 0, sizeof(M));
  M.clockMs = tStart;
  M.deferCapMs = 10000;
  M.protocol = 2;
  M.cancelSysctlSupported = true;
  M.authdbOn = true;
  M.desktopUid = 501;
  M.consoleUidRoot = false;
  M.ctlReturn = EX_TEMPFAIL;
  gStopping = 0;
  gLatestPowerSeq = 0;
  gWakeRescueGen = 1;
  gDisplayPowerSeq = 0;
  gDisplayAck = (LockRequest){0};
  gHandoff = (LockRequest){0};
  gLoginQuick = false;
  unlink(gFlagPath);
  write_text(gCtlPath, "");
  assert(chmod(gCtlPath, 0700) == 0);
  write_text(gReqPath, "");
  write_text(gAckPath, "");
  set_fus("IDLE", tStart);
  set_phase("DESKTOP", tStart);
  set_kernel_defer_ms(kDeferWatchdogMs);
}

static void run_power_worker(uint64_t seq) {
  M.pendingSeq = seq;
  if (M.deferMs) M.kernelExpiresAt = M.clockMs + M.deferMs;
  __atomic_store_n(&gLatestPowerSeq, seq, __ATOMIC_RELEASE);
  PowerSleepTask *task = (PowerSleepTask *)calloc(1, sizeof(PowerSleepTask));
  task->svc = IO_OBJECT_NULL;
  task->seq = seq;
  task->startMs = M.clockMs;
  (void)power_sleep_worker(task);
}

static void display_event(uint64_t origin) {
  const uint64_t nextSeq = (M.displayRequest >> 32) + 1;
  M.displayRequest = (nextSeq << 32) | origin;
  uint64_t seq = 0;
  assert(display_request(IO_OBJECT_NULL, &seq, &gDisplayPowerSeq));
  assert(seq == nextSeq && gDisplayPowerSeq == origin);
  (void)sleep_display_now_legacy((void *)(uintptr_t)gWakeRescueGen);
}

// Scenario 1: Slow FUS (6.5 s, > old 4.7 s timeout) succeeds cleanly within 10 s defer (#110)
static void tick_slow_fus_success(uint64_t now) {
  if (now >= 10050 && now < 10080) {
    set_fus("PENDING", 10050);
    write_text(gAckPath, "PRELOCK 1\n");
  }
  if (now >= 12000 && now < 12030) {
    // ConsoleUser flips early mid-FUS (before OFFCONSOLE!)
    M.consoleUidRoot = M.consoleAtLogin = true;
    set_phase("INVOKE", 12000);
  }
  if (now >= 16300 && now < 16330) {
    set_phase("SHOWN", 16300);
  }
  if (now >= 16500 && now < 16530) {
    set_fus("IDLE", 16500);
    write_text(gAckPath, "OFFCONSOLE 1\n");
  }
}

// Scenario 2: Ultra-slow FUS (> 9.2 s timeout) MUST safe-cancel with ZERO sleep ACK and ZERO pmset (#110)
static void tick_slow_fus_timeout(uint64_t now) {
  if (now >= 20050 && now < 20080) {
    set_fus("PENDING", 20050);
    write_text(gAckPath, "PRELOCK 2\n");
  }
  if (now >= 23000 && now < 23030) {
    // ConsoleUser flips early, plugin still in INVOKE, OFFCONSOLE never arrives!
    M.consoleUidRoot = M.consoleAtLogin = true;
    set_phase("INVOKE", 23000);
  }
}

// Scenario 3: Wake -> EldenUnlockPlugin INVOKE -> immediate power key under key_mode=1 (#130)
static void tick_invoke_then_shown(uint64_t now) {
  if (now >= 30600 && now < 30630) {
    set_phase("SHOWN", 30600);
  }
}

// Scenario 5: Power key pressed during UNLOCKING (mid-return to desktop) -> waits for DESKTOP or cancels
static void tick_unlocking_to_desktop(uint64_t now) {
  if (now >= 50500 && now < 50530) {
    set_phase("DESKTOP", 50500);
    M.consoleAtLogin = false;
  }
}

// Scenario 6: QuickWake with double-press cancel mid-hold
static void tick_quick_wake_cancel(uint64_t now) {
  if (now >= 60050 && now < 60080) {
    set_fus("PENDING", 60050);
    write_text(gAckPath, "PRELOCK 6 QUICK\n");
  }
  if (now >= 60300 && now < 60330) {
    M.consoleUidRoot = M.consoleAtLogin = true;
    set_phase("SHOWN", 60300);
  }
  if (now >= 60800 && now < 60830) {
    set_fus("IDLE", 60800);
    write_text(gAckPath, "OFFCONSOLE 6 QUICK\n");
  }
  if (now >= 61500) {
    // User presses power key again during quick-wake window -> kernel clears pending
    M.pendingSeq = 0;
  }
}

static void tick_late_shown(uint64_t now) {
  if (now >= 100020 && now < 100300) {
    set_fus("PENDING", 100020);
    write_text(gAckPath, "PRELOCK 10\n");
  }
  if (now >= 100300) {
    M.consoleUidRoot = M.consoleAtLogin = true;
    set_fus("IDLE", 100300);
    write_text(gAckPath, "OFFCONSOLE 10\n");
  }
  if (now >= 100400) set_phase("INVOKE", 100400);
  if (now >= 100900) set_phase("SHOWN", 100900);
}

static void tick_unlock_before_ack(uint64_t now) {
  if (now >= 110020 && now < 110300) {
    set_fus("PENDING", 110020);
    write_text(gAckPath, "PRELOCK 11\n");
  }
  if (now >= 110300) {
    M.consoleUidRoot = M.consoleAtLogin = true;
    set_fus("IDLE", 110300);
    write_text(gAckPath, "OFFCONSOLE 11\n");
    set_phase("SHOWN", 110300);
  }
  if (now >= 110500) set_phase("UNLOCKING", 110500);
  if (now >= 110850) {
    set_phase("DESKTOP", 110850);
    M.consoleUidRoot = M.consoleAtLogin = false;
  }
}

static void tick_ctl(uint64_t now) {
  if (!M.ctlCalls) return;
  M.consoleAtLogin = M.consoleUidRoot = true;
  if (M.authdbOn) {
    write_text(gFusPath, "IDLE 140400 140310\n");
    if (now >= 140650) set_phase("INVOKE", 140650);
    if (now >= 141000) set_phase("SHOWN", 141000);
  } else {
    set_fus("IDLE", now);
  }
}

static void tick_quick_unlock(uint64_t now) {
  if (now < 160600) return;
  M.consoleAtLogin = M.consoleUidRoot = false;
  set_phase("DESKTOP", 160600);
}

static void tick_next_press(uint64_t now) {
  if (now < 170300) return;
  write_text(gAckPath, "OFFCONSOLE 17\n");
  write_text(gFusPath, "IDLE 170300 169900\n");
  if (now >= 170600) set_phase("SHOWN", 170600);
}

static void run_regressions(void) {
  reset_env(100000);
  M.keyMode = 1;
  set_phase("SHOWN", 98000);  // Leftover phase from a previous login.
  M.onTick = tick_late_shown;
  run_power_worker(10);
  assert(M.ackCount == 1 && M.clockMs >= 101350 && !M.ctlCalls);
  display_event(10);
  assert(M.displaySleepCount == 1 && M.firstBlankMs >= 101350);
  printf("PASS [10] OFFCONSOLE before INVOKE waits for this window's SHOWN + 450 ms\n");

  reset_env(110000);
  M.onTick = tick_unlock_before_ack;
  run_power_worker(11);
  sleep_us(500000);
  assert(!M.ackCount && M.cancelCount == 1 && !M.consoleAtLogin && !M.displaySleepCount);
  printf("PASS [11] unlock during the settle interval cancels the pending sleep\n");

  reset_env(120000);
  M.keyMode = 1;
  cancel_kernel_sleep(12, "previous_timeout");
  M.consoleAtLogin = M.consoleUidRoot = true;
  set_phase("SHOWN", 120100);
  sleep_us(800000);
  run_power_worker(13);
  assert(M.ackCount == 1 && M.lastAckSeq == 13);
  display_event(12);
  assert(!M.displaySleepCount);
  display_event(13);
  assert(M.displaySleepCount == 1);
  printf("PASS [12] cancellation of pseq 12 does not suppress valid dseq for pseq 13\n");

  reset_env(130000);
  M.keyMode = 1;
  M.consoleAtLogin = M.consoleUidRoot = true;
  set_phase("SHOWN", 129000);
  run_power_worker(14);
  assert(M.ackCount == 1);
  M.consoleAtLogin = M.consoleUidRoot = false;
  set_phase("DESKTOP", 130010);
  display_event(14);
  assert(!M.displaySleepCount);
  printf("PASS [13] desktop return after ACK invalidates delayed display event\n");

  for (int legacy = 0; legacy < 2; ++legacy) {
    reset_env(140000);
    M.keyMode = 1;
    M.ctlReturn = 0;
    M.ctlDuration = 150;
    M.onTick = tick_ctl;
    if (legacy) display_event(0);
    else run_power_worker(15);
    assert(M.ctlCalls == 1 && M.clockMs >= 141450);
    assert(legacy ? M.displaySleepCount == 1 : M.ackCount == 1);
  }
  printf("PASS [14] ctl completion before INVOKE waits for SHOWN on deferred and direct blank paths\n");

  for (int mode = 0; mode <= 2; ++mode) {
    reset_env(150000);
    assert(unlink(gCtlPath) == 0 && access(gCtlPath, X_OK) == -1 && errno == ENOENT);
    M.authdbOn = false;
    M.keyMode = mode;
    M.ctlDuration = 50;
    M.ctlReturn = 0;
    M.onTick = tick_ctl;
    run_power_worker(16);
    assert(M.ackCount == 1 && !M.notifyPrelockCount && !M.cancelCount);
    assert(M.ctlCalls == (mode ? 1 : 0) && M.nativeSwitches == M.ctlCalls);
    if (mode == 1) display_event(16);
    assert(M.displaySleepCount == (mode == 1));
  }
  printf("PASS [15] all native key modes work with the optional ctl executable absent\n");

  reset_env(160000);
  M.consoleAtLogin = M.consoleUidRoot = true;
  gLoginQuick = true;
  set_phase("SHOWN", 159000);
  M.onTick = tick_quick_unlock;
  run_power_worker(17);
  assert(M.displaySleepCount == 1 && M.cancelCount == 1 && !M.ackCount);
  printf("PASS [16] QuickWake desktop return cancels before ACK\n");

  reset_env(170000);
  M.consoleAtLogin = M.consoleUidRoot = true;
  M.keyMode = 1;
  gHandoff = (LockRequest){.seq = 17, .startMs = 169800, .requireLogin = true, .requirePlugin = true};
  set_phase("SHOWN", 168000);
  set_fus("PENDING", 169900);
  M.onTick = tick_next_press;
  run_power_worker(18);
  assert(M.ackCount == 1 && M.clockMs >= 171050);
  printf("PASS [17] new press during a cancelled switch recognizes only its fresh UI\n");

  reset_env(180000);
  M.ctlDuration = 9500;
  M.ctlReturn = 0;
  M.onTick = tick_ctl;
  run_power_worker(19);
  assert(!M.ackCount && M.cancelCount == 1 && !M.forcedSleep);
  printf("PASS [18] late ctl completion cannot ACK an expired request\n");

  reset_env(190000);
  M.ctlReturn = EXIT_FAILURE;
  run_power_worker(20);
  assert(!M.ackCount && !M.displaySleepCount && M.cancelCount == 1);
  assert(!gHandoff.seq);
  M.consoleAtLogin = M.consoleUidRoot = true;
  M.keyMode = 1;
  set_phase("SHOWN", M.clockMs);
  sleep_us(800000);
  run_power_worker(21);
  display_event(21);
  assert(M.ackCount == 1 && M.displaySleepCount == 1);
  printf("PASS [19] failed ctl cancels, subsequent manual lock accepts a fresh press\n");

  reset_env(200000);
  M.authdbOn = 0;
  M.consoleAtLogin = M.consoleUidRoot = true;
  M.keyMode = 1;
  run_power_worker(21);
  assert(M.ackCount == 1 && !M.ctlCalls && !M.notifyPrelockCount);
  display_event(21);
  assert(M.displaySleepCount == 1);
  printf("PASS [20] already locked native loginwindow needs no plugin SHOWN\n");

  reset_env(210000);
  M.authdbOn = -1;
  run_power_worker(22);
  assert(!M.ackCount && M.cancelCount == 1 && !M.notifyPrelockCount);
  display_event(0);
  assert(!M.displaySleepCount && !M.ctlCalls);
  printf("PASS [21] status timeout cannot silently select native sleep\n");

  for (int mode = 1; mode <= 2; ++mode) {
    reset_env(220000);
    assert(unlink(gCtlPath) == 0 && access(gCtlPath, X_OK) == -1 && errno == ENOENT);
    M.protocol = 0;
    M.keyMode = mode;
    M.authdbOn = false;
    M.onTick = tick_ctl;
    set_kernel_defer_ms(kDeferWatchdogMs);
    display_event(0);
    assert(M.ctlNative && M.nativeSwitches == 1 && M.displaySleepCount == (mode == 1));
  }
  printf("PASS [22] old kernel direct display events honor native lock and blank without ctl\n");

  reset_env(110000);
  M.onTick = tick_unlock_before_ack;
  run_power_worker(11);
  assert(!gHandoff.seq && M.cancelCount == 1);
  sleep_us(500000);
  M.onTick = NULL;
  M.consoleAtLogin = M.consoleUidRoot = true;
  set_phase("SHOWN", M.clockMs);
  sleep_us(800000);
  run_power_worker(23);
  assert(M.ackCount == 1 && M.lastAckSeq == 23);
  printf("PASS [23] cancelled unlock does not suppress later manual lock\n");

  reset_env(240000);
  assert(unlink(gCtlPath) == 0);
  M.keyMode = 1;
  M.authdbOn = false;
  M.onTick = tick_ctl;
  M.missingOffConsole = true;
  run_power_worker(24);
  assert(M.nativeSwitches == 1 && !M.displaySleepCount && !M.ackCount && M.cancelCount == 1);
  int gate = eldenTryLockSwitch();
  assert(gate >= 0 && eldenSwitchPending(gate));
  eldenClearSwitch(gate);
  close(gate);
  printf("PASS [24] missing Aqua confirmation cancels despite loginwindow and root console\n");

  reset_env(250000);
  assert(unlink(gCtlPath) == 0);
  M.keyMode = 2;
  M.authdbOn = false;
  gate = eldenTryLockSwitch();
  assert(gate >= 0);
  run_power_worker(25);
  assert(!M.nativeSwitches && !M.ackCount && !M.displaySleepCount && M.cancelCount == 1);
  close(gate);
  printf("PASS [25] native fallback cannot overtake the Aqua switch gate\n");
}

int main(int argc, char **argv) {
  assert(argc == 2);
  gBridgePath = argv[0];
  snprintf(gTmpDir, sizeof(gTmpDir), "%s", argv[1]);
  snprintf(gCtlPath, sizeof(gCtlPath), "%s/elden-unlock-ctl", gTmpDir);
  snprintf(gFlagPath, sizeof(gFlagPath), "%s/lock-on-sleep", gTmpDir);
  snprintf(gReqPath, sizeof(gReqPath), "%s/req", gTmpDir);
  snprintf(gAckPath, sizeof(gAckPath), "%s/ack", gTmpDir);
  snprintf(gFusPath, sizeof(gFusPath), "%s/fus", gTmpDir);
  snprintf(gPhasePath, sizeof(gPhasePath), "%s/phase", gTmpDir);

  // 1. #110 slow FUS (6.5 s): must wait for OFFCONSOLE + SHOWN settle (450 ms) and then ACK cleanly.
  reset_env(10000);
  M.keyMode = 0;
  M.onTick = tick_slow_fus_success;
  run_power_worker(1);
  assert(M.ackCount == 1 && M.lastAckSeq == 1);
  assert(M.cancelCount == 0);
  assert(M.clockMs >= 16750); // 16300 SHOWN + 450 ms settle!
  printf("PASS [1] #110 slow FUS (6.5s) waited for OFFCONSOLE + SHOWN settle -> ACK\n");

  // 2. #110 ultra-slow FUS (> 9.2 s): MUST safe-cancel, ZERO sleep ACK, ZERO pmset displaysleepnow!
  reset_env(20000);
  M.keyMode = 1;
  M.onTick = tick_slow_fus_timeout;
  run_power_worker(2);
  assert(M.ackCount == 0);
  assert(M.cancelCount == 1 && M.lastCancelSeq == 2);
  assert(M.displaySleepCount == 0);
  assert(M.clockMs >= 29200 && M.clockMs < 29500);
  sleep_us(1000000);
  display_event(2);
  assert(!M.forcedSleep && !M.pendingSeq);
  assert(M.displaySleepCount == 0);
  assert(M.ctlCalls == 0);
  printf("PASS [2] #110 timeout (>9.2s) -> safe_cancel, 0 sleep ACK, 0 pmset (stale dseq ignored)\n");

  // 3. #130 wake -> EldenUnlockPlugin INVOKE -> immediate power key (alreadyLocked=true, key_mode=1)
  reset_env(30000);
  M.keyMode = 1;
  M.consoleUidRoot = M.consoleAtLogin = true;
  set_phase("INVOKE", 29950);
  M.onTick = tick_invoke_then_shown;
  run_power_worker(3);
  assert(M.ackCount == 1 && M.lastAckSeq == 3);
  assert(M.cancelCount == 0);
  assert(M.clockMs >= 31050); // waited for INVOKE -> SHOWN(30600) + 450 ms settle!
  display_event(3);
  assert(M.displaySleepCount == 1);
  printf("PASS [3] #130 alreadyLocked + INVOKE held until SHOWN+450ms settle -> ACK + clean display blank\n");

  // 4. A legacy watchdog cannot cancel. Never start a FUS on its native sleep path.
  for (int version = 0; version <= 2; version++) {
    reset_env(40000);
    M.protocol = version;
    M.cancelSysctlSupported = version == 1;
    M.deferCapMs = 6000;
    set_kernel_defer_ms(kDeferWatchdogMs);
    assert(!gEffectiveDeferMs && !M.deferMs);
    M.keyMode = 0;
    run_power_worker(4);
    assert(!M.notifyPrelockCount && !M.ctlCalls && !M.ackCount);
    assert(!M.kernelExpiresAt && !M.displaySleepCount);
  }
  printf("PASS [4] legacy kernel or missing cancel capability leaves prelock disarmed\n");

  // 5. #130 UNLOCKING in flight + power key -> waits for DESKTOP, then safe-cancels instead of sleeping unlocked desktop!
  reset_env(50000);
  M.keyMode = 1;
  M.consoleUidRoot = M.consoleAtLogin = true;
  set_phase("UNLOCKING", 49900);
  M.onTick = tick_unlocking_to_desktop;
  run_power_worker(5);
  assert(M.clockMs < 50500);
  assert(M.ackCount == 0);
  assert(M.cancelCount == 1 && M.lastCancelSeq == 5);
  assert(M.displaySleepCount == 0);
  printf("PASS [5] #130 UNLOCKING transition aborted before DESKTOP -> safe_cancel (never sleeps unlocked desktop)\n");

  // 6. QuickWake blanking + double-press cancel mid-window -> 0 sleep ACK
  reset_env(60000);
  M.keyMode = 0;
  M.onTick = tick_quick_wake_cancel;
  run_power_worker(6);
  assert(M.displaySleepCount == 1); // blanked during quick_wake_window
  assert(M.ackCount == 0);          // cancelled before sleep ACK!
  assert(M.notifyCancelCount >= 1);
  printf("PASS [6] QuickWake double-press cancel aborts before sleep ACK\n");

  // 7. Legacy display-sleep path (non-power-ack, e.g. USB/DP dock) aborts if FUS PENDING is active
  reset_env(70000);
  set_fus("PENDING", 69900);
  (void)sleep_display_now_legacy((void *)(uintptr_t)gWakeRescueGen);
  assert(M.displaySleepCount == 0);
  assert(M.ctlCalls == 0);
  printf("PASS [7] Legacy/dock display-sleep path aborts when FUS PENDING fence is active\n");

  // 8. Double-press cancelled first prelock, second press sees early alreadyLocked while FUS still PENDING
  reset_env(80000);
  M.keyMode = 1;
  gHandoff = (LockRequest){.seq = 7, .startMs = 79700, .requireLogin = true, .requirePlugin = true};
  M.consoleUidRoot = M.consoleAtLogin = true; // ConsoleUser flipped early!
  set_fus("PENDING", 79800);
  run_power_worker(8);
  assert(M.ackCount == 0);
  assert(M.cancelCount == 1 && M.lastCancelSeq == 8);
  assert(M.displaySleepCount == 0);
  printf("PASS [8] Cross-generation cancelled prelock + early alreadyLocked -> safe_cancel, 0 sleep\n");

  // 9. wake_rescue_worker must skip while FUS/INVOKE transition is active, and run when idle
  reset_env(90000);
  M.ctlReturn = 0;
  set_fus("PENDING", 90000);
  (void)wake_rescue_worker((void *)(uintptr_t)gWakeRescueGen);
  assert(M.ctlCalls == 0);
  set_fus("IDLE", 92000);
  (void)wake_rescue_worker((void *)(uintptr_t)gWakeRescueGen);
  assert(M.ctlCalls == 1);
  printf("PASS [9] wake_rescue_worker skips during active FUS fence and rescues when idle\n");

  run_regressions();
  return 0;
}
EOF

clang -O2 -Wall -Wextra -Werror \
  -I"$REPO_ROOT/scripts" -I"$REPO_ROOT/tools" \
  -framework CoreFoundation -framework IOKit \
  "$tmp/test_bridge.c" -o "$tmp/test_bridge"
"$tmp/test_bridge" "$tmp"
