// SPDX-License-Identifier: BSD-2-Clause-Patent
// Event-driven power-key lock-then-sleep bridge for Lenovo Y700 Gen 4 (TB322FC / elden).
//
// Protocol 2 defers each key press until its sequence is ACKed or cancelled.
// A timeout expires in the kernel without sleeping. Legacy kernels stay on the
// native path: their watchdog would force sleep even after a userspace failure.
//
// During a switch the desktop must go off-console and the current EldenUnlock
// window must report SHOWN and settle. Either event can arrive first. Native
// loginwindow has no plugin, so its switch needs console confirmation only.
// The bridge rechecks session ownership before each blank and sleep ACK.

#include <dispatch/dispatch.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <errno.h>
#include <fcntl.h>
#include <notify.h>
#include <os/log.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sysexits.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define ELDEN_AQUA_LOGIN_SWITCH 1
#include "../tools/EldenLockSwitch.h"

extern char **environ;

#define kDeferWatchdogMs         10000
#define kCancelSafetyMarginMs    800  // 500 ms fallback timer plus scheduling margin
#ifndef kBridgePath
#define kBridgePath              "/usr/local/libexec/elden-powerkey-sleep"
#endif
#ifndef kUnlockCtlPath
#define kUnlockCtlPath           "/usr/local/bin/elden-unlock-ctl"
#endif
#define kUnlockSockPath          "/var/run/org.elden.unlock.sock"

#ifndef kLockOnSleepFlagPath
#define kLockOnSleepFlagPath     "/Users/Shared/elden-lock-on-sleep"
#endif
#ifndef kPowerKeyReqPath
#define kPowerKeyReqPath         "/Users/Shared/elden-powerkey-req"
#endif
#ifndef kPowerKeyAckPath
#define kPowerKeyAckPath         "/Users/Shared/elden-powerkey-ack"
#endif
#define kNotifyPrelock           "org.elden.powerkey.prelock"
#define kNotifyCancel            "org.elden.powerkey.cancel"

typedef struct {
  io_service_t svc;
  io_object_t interest;
  io_service_t displaySvc;
  io_object_t displayInterest;
  io_connect_t rootPowerPort;
  io_object_t rootPowerNotifier;
  IONotificationPortRef rootPowerNotifyPort;
  IONotificationPortRef notifyPort;
  uint64_t lastDisplaySeq;
  bool haveDisplaySeq;
  uint64_t lastPowerSeq;
  bool havePowerSeq;
  uint64_t lastPendingSeq;
} BridgeState;

static volatile sig_atomic_t gStopping = 0;
static volatile uint64_t gLatestPowerSeq = 0;
static volatile uint64_t gWakeRescueGen = 0;
static uint32_t gEffectiveDeferMs = 0;
static uint64_t gDisplayPowerSeq = 0;

typedef struct {
  uint64_t seq;
  uint64_t startMs;
  uint64_t switchStartMs;
  uint64_t shownMs;
  bool requireLogin;
  bool requirePlugin;
  bool quick;
} LockRequest;

// A submitted FUS can survive cancellation. Keep its start time until OFFCONSOLE.
// The ACK record lets a delayed display-only action recheck the same lock screen.
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static LockRequest gHandoff;
static LockRequest gDisplayAck;
static bool gLoginQuick = false;
static CFRunLoopRef gMainRunLoop = NULL;

#ifndef ELDEN_POWERKEY_TEST_HARNESS
static os_log_t bridge_log(void) {
  static os_log_t log = NULL;
  if (!log) log = os_log_create("org.elden.powerkey-sleep", "bridge");
  return log;
}

#define PKLOG(fmt, ...) os_log(bridge_log(), "[elden-powerkey-sleep] " fmt, ##__VA_ARGS__)

static uint64_t now_ms(void) {
  return eldenMonotonicMs();
}

static void sleep_us(useconds_t us) {
  usleep(us);
}

static bool write_sysctl_int(const char *name, int val) {
  return sysctlbyname(name, NULL, NULL, &val, sizeof(val)) == 0;
}

static bool read_sysctl_int(const char *name, int *out) {
  size_t size = sizeof(*out);
  return sysctlbyname(name, out, &size, NULL, 0) == 0;
}

static void post_notify(const char *name) {
  (void)notify_post(name);
}

static bool console_uid_is_root(void) {
  struct stat console;
  return stat("/dev/console", &console) == 0 && console.st_uid == 0;
}

static bool is_transition_busy(char *reasonBuf, size_t reasonCap) {
  return eldenIsTransitionActiveAt(ELDEN_FUS_HANDOFF_PATH, ELDEN_UNLOCK_PHASE_PATH,
                                   now_ms(), true, reasonBuf, reasonCap);
}
#endif

static void set_kernel_defer_ms(int ms) {
  int protocol = 0, cancel = 0, actual = 0;
  if (ms > 0 && (!read_sysctl_int("machdep.sm8750_policy_sleep_protocol", &protocol) ||
                 protocol != 2 || !read_sysctl_int("machdep.sm8750_policy_sleep_cancel", &cancel))) {
    PKLOG("prelock unavailable: update system for sleep protocol 2");
    ms = 0;
  }
  bool ok = write_sysctl_int("machdep.sm8750_policy_sleep_defer", ms);
  if (ms > 0 && (!ok || !read_sysctl_int("machdep.sm8750_policy_sleep_defer", &actual) ||
                 actual != ms)) {
    (void)write_sysctl_int("machdep.sm8750_policy_sleep_defer", 0);
    actual = 0;
  }
  __atomic_store_n(&gEffectiveDeferMs, (uint32_t)actual, __ATOMIC_RELEASE);
  PKLOG("sleep_defer protocol=%d effective=%d", protocol, actual);
}

static int key_mode(void) {
  int mode = 0;
  if (!read_sysctl_int("machdep.sm8750_policy_key_mode", &mode)) return 0;
  return mode;
}

static void cancel_kernel_sleep(uint64_t seq, const char *reason) {
  int value = (int)seq;
  bool ok = write_sysctl_int("machdep.sm8750_policy_sleep_cancel", value);
  PKLOG("pseq=%llu safe_cancel reason=%{public}s sysctl_ok=%d",
        (unsigned long long)seq, reason, ok ? 1 : 0);
}

#ifndef ELDEN_POWERKEY_TEST_HARNESS
static void on_exit_signal(int sig) {
  (void)sig;
  gStopping = 1;
  int zero = 0;
  (void)sysctlbyname("machdep.sm8750_policy_sleep_defer", NULL, NULL, &zero, sizeof(zero));
  if (gMainRunLoop) CFRunLoopStop(gMainRunLoop);
}
#endif

static void write_shared_file(const char *path, const char *text) {
  // Non-atomic O_TRUNC write avoids sticky /Users/Shared rename EPERM (Pitfall #29).
  int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0666);
  if (fd >= 0) {
    size_t len = strlen(text);
    if (len > 0) (void)write(fd, text, len);
    (void)fchmod(fd, 0666);
    close(fd);
  }
}

static bool read_shared_file(const char *path, char *buf, size_t cap) {
  if (!buf || cap == 0) return false;
  buf[0] = '\0';
  int fd = open(path, O_RDONLY);
  if (fd < 0) return false;
  ssize_t n = read(fd, buf, cap - 1);
  close(fd);
  if (n < 0) return false;
  buf[n] = '\0';
  return true;
}

#ifndef ELDEN_POWERKEY_TEST_HARNESS
static bool read_u64_prop(io_service_t svc, CFStringRef key, uint64_t *out) {
  if (svc == IO_OBJECT_NULL) return false;
  CFTypeRef ref = IORegistryEntryCreateCFProperty(svc, key, kCFAllocatorDefault, 0);
  if (!ref) return false;
  bool ok = false;
  if (CFGetTypeID(ref) == CFNumberGetTypeID()) {
    int64_t val = 0;
    if (CFNumberGetValue((CFNumberRef)ref, kCFNumberSInt64Type, &val) && val >= 0) {
      *out = (uint64_t)val;
      ok = true;
    }
  }
  CFRelease(ref);
  return ok;
}
#endif

static bool lock_on_sleep_enabled(void) {
  char buf[16];
  // Default enabled when EldenUnlock AuthDB is active; explicit '0' still opts out.
  if (!read_shared_file(kLockOnSleepFlagPath, buf, sizeof(buf))) return true;
  return buf[0] != '0';
}

#ifndef ELDEN_POWERKEY_TEST_HARNESS
static bool is_console_at_loginwindow(uid_t *outDesktopUid) {
  uid_t uid = 0;
  gid_t gid = 0;
  CFStringRef user = SCDynamicStoreCopyConsoleUser(NULL, &uid, &gid);
  if (!user) {
    if (outDesktopUid) *outDesktopUid = 0;
    return true;
  }
  bool atLogin = (uid == 0 || CFEqual(user, CFSTR("loginwindow")) || CFStringGetLength(user) == 0);
  CFRelease(user);
  if (outDesktopUid) *outDesktopUid = atLogin ? 0 : uid;
  return atLogin;
}

// An unavailable status RPC cannot establish that the native lock is selected.
static int unlock_authdb_status(void) {
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
  struct timeval tv = {0, 180000};
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

  struct sockaddr_un addr;
  memset(&addr, 0, sizeof(addr));
  addr.sun_family = AF_UNIX;
  strlcpy(addr.sun_path, kUnlockSockPath, sizeof(addr.sun_path));
  if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
    bool absent = errno == ENOENT;
    close(fd);
    return absent ? 0 : -1;
  }
  static const char req[] = "{\"cmd\":\"status\"}\n";
  if (write(fd, req, sizeof(req) - 1) != (ssize_t)(sizeof(req) - 1)) {
    close(fd);
    return -1;
  }
  char buf[2048];
  size_t total = 0;
  while (total + 1 < sizeof(buf)) {
    ssize_t n = read(fd, buf + total, sizeof(buf) - 1 - total);
    if (n <= 0) break;
    total += (size_t)n;
    if (memchr(buf, '\n', total) != NULL) break;
  }
  close(fd);
  buf[total] = '\0';
  if (strstr(buf, "\"authdbEnabled\":true")) return 1;
  if (strstr(buf, "\"authdbEnabled\":false")) return 0;
  return -1;
}

static void reap_child(void *arg) {
  pid_t pid = (pid_t)(uintptr_t)arg;
  while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
}

// SACSwitchToLoginWindow can block in the caller. Bound the launchctl/sudo
// group and reap it off the power worker on timeout.
static int spawn_bounded(char *const argv[], uint64_t timeoutMs) {
  posix_spawnattr_t attr;
  if (posix_spawnattr_init(&attr) != 0) return EXIT_FAILURE;
  pid_t pid = 0;
  int rc = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
  if (rc == 0) rc = posix_spawnattr_setpgroup(&attr, 0);
  if (rc == 0) rc = posix_spawn(&pid, argv[0], NULL, &attr, argv, environ);
  posix_spawnattr_destroy(&attr);
  if (rc != 0) return EXIT_FAILURE;
  const uint64_t until = now_ms() + timeoutMs;
  do {
    int status = 0;
    pid_t done = waitpid(pid, &status, WNOHANG);
    if (done == pid) return WIFEXITED(status) ? WEXITSTATUS(status) : EXIT_FAILURE;
    if (done < 0 && errno != EINTR) return EXIT_FAILURE;
    sleep_us(20000);
  } while (!gStopping && now_ms() < until);
  (void)kill(-pid, SIGKILL);
  dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), (void *)(uintptr_t)pid, reap_child);
  return EX_TEMPFAIL;
}

#endif

// Invoked through launchctl asuser + sudo -u by the root bridge. The native
// loginwindow path also works when EldenUnlock has never been installed.
static int lock_native_session(void) {
  uid_t desktopUid = 0;
  if (geteuid() < 500) return EX_NOPERM;
  int gate = eldenTryLockSwitch();
  if (gate < 0) return errno == EWOULDBLOCK ? EX_TEMPFAIL : EXIT_FAILURE;
  int result = EX_TEMPFAIL;
  if (!is_console_at_loginwindow(&desktopUid) && desktopUid == geteuid() &&
      eldenSessionOnConsole(true) && !CGDisplayIsAsleep(CGMainDisplayID())) {
    result = eldenSubmitLoginSwitch(gate, false, true);
  }
  close(gate);
  return result;
}

static int spawn_lock_in_session(uid_t desktopUid, const char *subcmd) {
  if (desktopUid < 500) return EXIT_FAILURE;
  const bool native = strcmp(subcmd, "lock-native") == 0;
  const char *tool = native ? kBridgePath : kUnlockCtlPath;
  if (access(tool, X_OK) != 0) return EXIT_FAILURE;
  char uidBuf[32];
  char userSpec[32];
  snprintf(uidBuf, sizeof(uidBuf), "%u", (unsigned)desktopUid);
  snprintf(userSpec, sizeof(userSpec), "#%u", (unsigned)desktopUid);
  char *const argv[] = {"/bin/launchctl", "asuser", uidBuf, "/usr/bin/sudo", "-u", userSpec,
                        (char *)tool, (char *)subcmd, NULL};
  return spawn_bounded(argv, native ? 8500 : 3600);
}

static void cancel_pending_wake_rescue(void) {
  __atomic_add_fetch(&gWakeRescueGen, 1ULL, __ATOMIC_ACQ_REL);
}

static bool current_display_request(uint64_t gen) {
  return !gStopping && __atomic_load_n(&gWakeRescueGen, __ATOMIC_ACQUIRE) == gen;
}

// A busy descriptor alone does not imply that its owner submitted a switch.
// Cover one ctl verification window without following the user into another session.
static bool request_display_lock(uint64_t gen, const char *command) {
  const uint64_t start = now_ms();
  uid_t uid = 0;
  if (is_console_at_loginwindow(&uid)) return false;
  if (strcmp(command, "rescue-native-lock") == 0 && unlock_authdb_status() != 1) return false;
  while (current_display_request(gen) && now_ms() - start < 4000ULL) {
    uid_t current = 0;
    if (is_console_at_loginwindow(&current) || current != uid) return false;
    int rc = spawn_lock_in_session(uid, command);
    PKLOG("request_display_lock cmd=%{public}s uid=%u rc=%d", command, (unsigned)uid, rc);
    if (rc != EX_TEMPFAIL) return rc == 0;
    sleep_us(200000);
  }
  return false;
}

static void *wake_rescue_worker(void *arg) {
  const uint64_t myGen = (uint64_t)(uintptr_t)arg;
  // Give EldenStatus first turn (150 ms + 850 ms) and let WindowServer settle after wake.
  const uint64_t t0 = now_ms();
  while (now_ms() - t0 < 1500ULL) {
    if (!current_display_request(myGen)) return NULL;
    sleep_us(100000);
  }
  char busy[96];
  if (is_transition_busy(busy, sizeof(busy))) {
    PKLOG("wake_rescue gen=%llu skip: %{public}s", (unsigned long long)myGen, busy);
    return NULL;
  }
  (void)request_display_lock(myGen, "rescue-native-lock");
  return NULL;
}

#ifndef ELDEN_POWERKEY_TEST_HARNESS
static void schedule_display_worker(void *(*worker)(void *), uint64_t powerSeq) {
  if (gStopping) return;
  const uint64_t myGen = __atomic_add_fetch(&gWakeRescueGen, 1ULL, __ATOMIC_ACQ_REL);
  __atomic_store_n(&gDisplayPowerSeq, powerSeq, __ATOMIC_RELEASE);
  pthread_t th;
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  (void)pthread_create(&th, &attr, worker, (void *)(uintptr_t)myGen);
  pthread_attr_destroy(&attr);
}
#endif

typedef struct {
  io_service_t svc;
  uint64_t seq;
  uint64_t startMs;
} PowerSleepTask;

static bool is_seq_still_pending(io_service_t svc, uint64_t mySeq) {
  if (gStopping) return false;
  if (__atomic_load_n(&gLatestPowerSeq, __ATOMIC_ACQUIRE) != mySeq) return false;
  uint64_t pending = 0;
  if (!read_u64_prop(svc, CFSTR("sm8750-policy-power-sleep-pending"), &pending)) return false;
  return pending == mySeq;
}

static bool ack_matches(const char *prefix, uint64_t seq, bool *quick) {
  char want[64];
  snprintf(want, sizeof(want), "%s %llu", prefix, (unsigned long long)seq);
  char got[64];
  if (!read_shared_file(kPowerKeyAckPath, got, sizeof(got))) return false;
  if (strncmp(got, want, strlen(want)) != 0) return false;
  const char *tail = got + strlen(want);
  bool requested = strcmp(tail, " QUICK\n") == 0;
  if (quick) *quick = requested;
  return requested || strcmp(tail, "\n") == 0 || *tail == 0;
}

#ifndef ELDEN_POWERKEY_TEST_HARNESS
static bool display_sleep_now(void) {
  char *const argv[] = {"/usr/bin/pmset", "displaysleepnow", NULL};
  int rc = spawn_bounded(argv, 1200);
  PKLOG("pmset displaysleepnow rc=%d", rc);
  return rc == 0;
}
#endif

typedef enum { kWaiting, kReady, kUnlocked } LockCheck;

static EldenLockTransition lock_transition(void) {
  return eldenReadLockTransitionAt(ELDEN_FUS_HANDOFF_PATH, ELDEN_UNLOCK_PHASE_PATH);
}

// Never infer readiness from an idle fence alone: OFFCONSOLE often precedes INVOKE.
static LockCheck check_lock(const LockRequest *request, const EldenLockTransition *state) {
  const uint64_t now = now_ms();
  if (strcmp(state->phase, "UNLOCKING") == 0 &&
      (state->phaseMs >= request->startMs || eldenAgeWithin(now, state->phaseMs, 10000))) return kUnlocked;
  if (request->requireLogin && strcmp(state->phase, "DESKTOP") == 0 &&
      state->phaseMs > request->startMs) return kUnlocked;
  if (request->shownMs && (state->phaseMs != request->shownMs || strcmp(state->phase, "SHOWN") != 0))
    return kUnlocked;
  if (eldenTransitionReason(state, now)) return kWaiting;
  if (!request->requireLogin) return is_console_at_loginwindow(NULL) ? kUnlocked : kReady;
  if (!is_console_at_loginwindow(NULL) || !console_uid_is_root()) return kWaiting;
  if (request->requirePlugin && !eldenLockShown(state, request->switchStartMs, now)) return kWaiting;
  return kReady;
}

static bool lock_still_ready(const LockRequest *request) {
  EldenLockTransition state = lock_transition();
  return check_lock(request, &state) == kReady;
}

// Preserve the cancellable sequence during the optional QuickWake hold.
static void quick_wake_window(io_service_t svc, const LockRequest *request, uint64_t start) {
  if (!request->quick || key_mode() != 0 || now_ms() - start >= 3900 ||
      !lock_still_ready(request) || !is_seq_still_pending(svc, request->seq)) return;
  if (!display_sleep_now()) return;
  while (now_ms() - start < 4450 && is_seq_still_pending(svc, request->seq) && lock_still_ready(request)) {
    sleep_us(50000);
  }
}

static void notify_cancel_if_latest(uint64_t seq) {
  if (__atomic_load_n(&gLatestPowerSeq, __ATOMIC_ACQUIRE) == seq) post_notify(kNotifyCancel);
}

static bool record_handoff(const LockRequest *request) {
  pthread_mutex_lock(&gLock);
  bool current = __atomic_load_n(&gLatestPowerSeq, __ATOMIC_ACQUIRE) == request->seq;
  if (current) gHandoff = *request;
  pthread_mutex_unlock(&gLock);
  return current;
}

// Keep only a real, unresolved submission. A failed ctl or a completed lock
// must never make the next press wait for an OFFCONSOLE that cannot arrive.
static void finish_handoff(const LockRequest *request, bool ready) {
  EldenLockTransition state = lock_transition();
  bool pending = eldenAgeWithin(now_ms(), state.pendingMs, 15000);
  bool prelock = ack_matches("PRELOCK", request->seq, NULL) && state.finishedMs < request->startMs;
  bool returning = strcmp(state.phase, "UNLOCKING") == 0 ||
                   (strcmp(state.phase, "DESKTOP") == 0 && state.phaseMs > request->startMs);
  pthread_mutex_lock(&gLock);
  if (__atomic_load_n(&gLatestPowerSeq, __ATOMIC_ACQUIRE) == request->seq) {
    if (ready || returning || (!pending && !prelock)) gHandoff = (LockRequest){0};
    if (ready) gLoginQuick = request->quick;
  }
  pthread_mutex_unlock(&gLock);
}

// A cancelled request can still own the FUS. Reuse its observation only after
// its exact OFFCONSOLE or the corresponding ctl handoff reaches IDLE.
static bool handoff_complete(LockRequest *request, const EldenLockTransition *state) {
  if (!request->requirePlugin) return state->finishedMs >= request->startMs;
  if (ack_matches("OFFCONSOLE", request->seq, &request->quick)) return true;
  return state->switchStartMs >= request->startMs && state->finishedMs >= state->switchStartMs;
}

static bool wait_for_lock(io_service_t svc, LockRequest *request, uint64_t start, uint64_t deadline,
                          uid_t desktopUid, bool alreadyLocked) {
  const uint64_t seq = request->seq;
  const bool submit = !alreadyLocked && request->requireLogin;
  bool owner = false;
  bool offConsole = !submit;
  bool loginSeen = alreadyLocked;
  LockRequest prior = {0};

  if (submit) {
    EldenLockTransition state = lock_transition();
    if (check_lock(request, &state) == kUnlocked) return false;
    request->switchStartMs = eldenAgeWithin(now_ms(), state.pendingMs, 15000) ? state.pendingMs : start;
    if (!record_handoff(request)) return false;
    if (request->requirePlugin) {
      char reqBuf[32];
      snprintf(reqBuf, sizeof(reqBuf), "%llu\n", (unsigned long long)seq);
      write_shared_file(kPowerKeyAckPath, "");
      write_shared_file(kPowerKeyReqPath, reqBuf);
      post_notify(kNotifyPrelock);
    }
  } else if (alreadyLocked) {
    pthread_mutex_lock(&gLock);
    prior = gHandoff;
    request->quick = request->requirePlugin && gLoginQuick;
    pthread_mutex_unlock(&gLock);
    // A stable loginwindow can predate this press. Only a recent outstanding
    // submission needs the previous owner's confirmation.
    if (prior.seq && eldenAgeWithin(now_ms(), prior.startMs, 15000)) {
      offConsole = false;
      request->switchStartMs = prior.switchStartMs;
      request->requirePlugin = prior.requirePlugin;
    }
  }

  uint64_t nextFallback = start + (request->requirePlugin ? 300 : 0);
  while (now_ms() < deadline && is_seq_still_pending(svc, seq)) {
    EldenLockTransition state = lock_transition();
    bool login = is_console_at_loginwindow(NULL);
    if (eldenAgeWithin(now_ms(), state.pendingMs, 15000)) request->switchStartMs = state.pendingMs;
    if (loginSeen && !login) return false;
    if (login) loginSeen = true;

    if (!offConsole && prior.seq) {
      offConsole = handoff_complete(&prior, &state);
      if (offConsole) request->quick = prior.quick;
    } else if (!offConsole) {
      if (!owner && ack_matches("PRELOCK", seq, &request->quick)) owner = true;
      if (ack_matches("OFFCONSOLE", seq, &request->quick)) {
        offConsole = true;
      } else if (!owner && state.finishedMs >= start && state.switchStartMs >= start) {
        offConsole = true;
      }
    }

    LockCheck readiness = check_lock(request, &state);
    if (readiness == kUnlocked) return false;
    if (offConsole && readiness == kReady) {
      if (request->requirePlugin) request->shownMs = state.phaseMs;
      return true;
    }

    // Both helpers verify the original Aqua session under the same switch gate.
    if (submit && !owner && !offConsole && !login && now_ms() >= nextFallback &&
        now_ms() - start < 1500 && !eldenTransitionReason(&state, now_ms())) {
      uid_t current = 0;
      if (is_console_at_loginwindow(&current) || current != desktopUid) return false;
      int rc = spawn_lock_in_session(desktopUid, request->requirePlugin ? "lock" : "lock-native");
      PKLOG("pseq=%llu session lock rc=%d", (unsigned long long)seq, rc);
      if (rc == 0) offConsole = true;
      nextFallback = rc == EX_TEMPFAIL ? now_ms() + 200 : UINT64_MAX;
      continue;
    }
    sleep_us(20000);
  }
  return false;
}

static void *power_sleep_worker(void *arg) {
  PowerSleepTask *task = (PowerSleepTask *)arg;
  const uint64_t seq = task->seq;
  const uint64_t start = task->startMs;
  io_service_t svc = task->svc;
  free(task);

  uint32_t deferMs = __atomic_load_n(&gEffectiveDeferMs, __ATOMIC_ACQUIRE);
  if (!deferMs || !is_seq_still_pending(svc, seq)) {
    IOObjectRelease(svc);
    return NULL;
  }
  const uint64_t deadline = start + deferMs - kCancelSafetyMarginMs;
  cancel_pending_wake_rescue();
  uid_t desktopUid = 0;
  bool alreadyLocked = is_console_at_loginwindow(&desktopUid);
  int authdb = unlock_authdb_status();
  if (authdb < 0) {
    if (is_seq_still_pending(svc, seq)) cancel_kernel_sleep(seq, "authdb_status_unavailable");
    IOObjectRelease(svc);
    return NULL;
  }
  bool requireLogin = alreadyLocked || key_mode() != 0 || (lock_on_sleep_enabled() && authdb);
  LockRequest request = {.seq = seq, .startMs = start, .requireLogin = requireLogin,
                         .requirePlugin = requireLogin && authdb};
  PKLOG("pseq=%llu alreadyLocked=%d requireLogin=%d plugin=%d",
        (unsigned long long)seq, alreadyLocked, requireLogin, request.requirePlugin);

  bool ready = is_seq_still_pending(svc, seq) &&
      wait_for_lock(svc, &request, start, deadline, desktopUid, alreadyLocked);
  finish_handoff(&request, ready);
  if (ready && now_ms() < deadline && is_seq_still_pending(svc, seq)) {
    // Recheck after the last console notification and again after QuickWake.
    sleep_us(20000);
    quick_wake_window(svc, &request, start);
  }
  if (!is_seq_still_pending(svc, seq)) {
    notify_cancel_if_latest(seq);
  } else if (!ready || !lock_still_ready(&request) || now_ms() >= deadline) {
    cancel_kernel_sleep(seq, now_ms() >= deadline ? "handoff_timeout" : "unlocked_during_wait");
    notify_cancel_if_latest(seq);
  } else {
    pthread_mutex_lock(&gLock);
    if (is_seq_still_pending(svc, seq)) {
      gDisplayAck = request;
      if (!write_sysctl_int("machdep.sm8750_policy_sleep_ack", (int)seq)) {
        gDisplayAck = (LockRequest){0};
        cancel_kernel_sleep(seq, "ack_failed");
      } else {
        PKLOG("pseq=%llu lock ready, ACK", (unsigned long long)seq);
      }
    }
    pthread_mutex_unlock(&gLock);
  }
  IOObjectRelease(svc);
  return NULL;
}

static void *sleep_display_now_legacy(void *arg) {
  const uint64_t gen = (uint64_t)(uintptr_t)arg;
  const uint64_t powerSeq = __atomic_load_n(&gDisplayPowerSeq, __ATOMIC_ACQUIRE);
  if (!current_display_request(gen)) return NULL;
  if (powerSeq) {
    // The kernel pairs dseq with the exact pseq, including USB/DP downgrades.
    // A previous cancellation cannot suppress a later, independently ACKed press.
    pthread_mutex_lock(&gLock);
    LockRequest ack = gDisplayAck;
    pthread_mutex_unlock(&gLock);
    if (ack.seq == powerSeq && __atomic_load_n(&gLatestPowerSeq, __ATOMIC_ACQUIRE) == powerSeq &&
        lock_still_ready(&ack) && current_display_request(gen)) (void)display_sleep_now();
    return NULL;
  }

  // A direct display event (legacy kernel or system sleep off) has no pseq.
  const uint64_t start = now_ms();
  bool login = is_console_at_loginwindow(NULL);
  int authdb = unlock_authdb_status();
  if (authdb < 0) return NULL;
  int mode = key_mode();
  LockRequest request = {.startMs = start, .switchStartMs = login ? 0 : start,
                         .requireLogin = login || authdb || mode != 0,
                         .requirePlugin = authdb};
  bool submitted = login || !request.requireLogin;
  while (current_display_request(gen) && now_ms() - start < 10000) {
    EldenLockTransition state = lock_transition();
    LockCheck readiness = check_lock(&request, &state);
    if (readiness == kUnlocked || (login && !is_console_at_loginwindow(NULL))) return NULL;
    if (submitted && readiness == kReady) {
      if (request.requirePlugin) request.shownMs = state.phaseMs;
      if (mode != 2 && current_display_request(gen) && lock_still_ready(&request))
        (void)display_sleep_now();
      return NULL;
    }
    if (!submitted && !eldenTransitionReason(&state, now_ms())) {
      submitted = request_display_lock(gen, authdb ? "lock" : "lock-native");
      if (!submitted) return NULL;
    }
    sleep_us(40000);
  }
  return NULL;
}

static bool display_request(io_service_t svc, uint64_t *seq, uint64_t *powerSeq) {
  uint64_t request = 0;
  if (read_u64_prop(svc, CFSTR("sm8750-policy-display-sleep-request"), &request)) {
    *seq = request >> 32;
    *powerSeq = (uint32_t)request;
    return true;
  }
  *powerSeq = 0;
  return read_u64_prop(svc, CFSTR("sm8750-policy-display-sleep-seq"), seq);
}

#ifndef ELDEN_POWERKEY_TEST_HARNESS
static void check_and_fire(BridgeState *st) {
  if (st->svc == IO_OBJECT_NULL) return;

  // 1. Deferred power-key sleep sequence (sm8750-sleep=1 Plan A path)
  uint64_t pseq = 0;
  if (__atomic_load_n(&gEffectiveDeferMs, __ATOMIC_ACQUIRE) &&
      read_u64_prop(st->svc, CFSTR("sm8750-policy-power-sleep-seq"), &pseq)) {
    if (!st->havePowerSeq) {
      st->lastPowerSeq = pseq;
      st->havePowerSeq = true;
    } else if (pseq > st->lastPowerSeq) {
      st->lastPowerSeq = pseq;
      __atomic_store_n(&gLatestPowerSeq, pseq, __ATOMIC_RELEASE);
      PowerSleepTask *task = (PowerSleepTask *)malloc(sizeof(PowerSleepTask));
      if (task) {
        IOObjectRetain(st->svc);
        task->svc = st->svc;
        task->seq = pseq;
        task->startMs = now_ms();
        pthread_t th;
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        if (pthread_create(&th, &attr, power_sleep_worker, task) != 0) {
          IOObjectRelease(st->svc);
          free(task);
          // Do NOT synthesize an unsafe sleep ACK on thread-creation failure; safely cancel instead.
          cancel_kernel_sleep(pseq, "pthread_create_failed");
        }
        pthread_attr_destroy(&attr);
      } else {
        cancel_kernel_sleep(pseq, "oom");
      }
    }
  }

  // If kernel cancelled a pending deferred sleep (double-press or safe-cancel), drop HUD curtain.
  uint64_t pending = 0;
  if (read_u64_prop(st->svc, CFSTR("sm8750-policy-power-sleep-pending"), &pending)) {
    if (st->lastPendingSeq != 0 && pending == 0) {
      post_notify(kNotifyCancel);
    }
    st->lastPendingSeq = pending;
  }

  // 2. Display-sleep sequence (key_mode=1, USB/DP dock downgrade, or sm8750-sleep=0)
  uint64_t dseq = 0, powerSeq = 0;
  if (display_request(st->svc, &dseq, &powerSeq)) {
    if (!st->haveDisplaySeq) {
      st->lastDisplaySeq = dseq;
      st->haveDisplaySeq = true;
    } else if (dseq > st->lastDisplaySeq) {
      st->lastDisplaySeq = dseq;
      PKLOG("dseq=%llu received", (unsigned long long)dseq);
      // The event loop must remain available to invalidate a slow ctl on wake.
      schedule_display_worker(sleep_display_now_legacy, powerSeq);
    }
  }
}

static void on_service_interest(void *refcon, io_service_t service, uint32_t messageType,
                                void *messageArgument) {
  (void)service;
  (void)messageArgument;
  BridgeState *st = (BridgeState *)refcon;
  if (!st) return;
  if (messageType == kIOMessageServicePropertyChange) {
    check_and_fire(st);
  } else if (messageType == kIOMessageServiceIsTerminated) {
    if (st->interest != IO_OBJECT_NULL) {
      IOObjectRelease(st->interest);
      st->interest = IO_OBJECT_NULL;
    }
    if (st->svc != IO_OBJECT_NULL) {
      IOObjectRelease(st->svc);
      st->svc = IO_OBJECT_NULL;
    }
    st->haveDisplaySeq = false;
    st->havePowerSeq = false;
    st->lastPendingSeq = 0;
  }
}

static void on_display_interest(void *refcon, io_service_t service, uint32_t messageType,
                                void *messageArgument) {
  (void)service;
  (void)messageArgument;
  BridgeState *st = (BridgeState *)refcon;
  if (!st) return;
  if (messageType == kIOMessageDeviceWillPowerOff) {
    cancel_pending_wake_rescue();
  } else if (messageType == kIOMessageDeviceHasPoweredOn) {
    schedule_display_worker(wake_rescue_worker, 0);
  } else if (messageType == kIOMessageServiceIsTerminated) {
    if (st->displayInterest != IO_OBJECT_NULL) {
      IOObjectRelease(st->displayInterest);
      st->displayInterest = IO_OBJECT_NULL;
    }
    if (st->displaySvc != IO_OBJECT_NULL) {
      IOObjectRelease(st->displaySvc);
      st->displaySvc = IO_OBJECT_NULL;
    }
  }
}

static void on_root_power_callback(void *refcon, io_service_t service, natural_t messageType,
                                   void *messageArgument) {
  (void)service;
  BridgeState *st = (BridgeState *)refcon;
  if (!st) return;
  switch (messageType) {
    case kIOMessageCanSystemSleep:
      if (st->rootPowerPort != IO_OBJECT_NULL) {
        (void)IOAllowPowerChange(st->rootPowerPort, (intptr_t)messageArgument);
      }
      break;
    case kIOMessageSystemWillSleep:
      cancel_pending_wake_rescue();
      if (st->rootPowerPort != IO_OBJECT_NULL) {
        (void)IOAllowPowerChange(st->rootPowerPort, (intptr_t)messageArgument);
      }
      break;
    case kIOMessageSystemHasPoweredOn:
      schedule_display_worker(wake_rescue_worker, 0);
      break;
    default:
      break;
  }
}

static void attach_if_needed(BridgeState *st) {
  if (st->displaySvc == IO_OBJECT_NULL) {
    io_service_t dsvc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NativeGopDisplay"));
    if (dsvc == IO_OBJECT_NULL) {
      dsvc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IODisplayWrangler"));
    }
    if (dsvc != IO_OBJECT_NULL) {
      st->displaySvc = dsvc;
      (void)IOServiceAddInterestNotification(st->notifyPort, dsvc, kIOGeneralInterest,
                                             on_display_interest, st, &st->displayInterest);
    }
  }
  if (st->svc != IO_OBJECT_NULL) return;
  io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("Sm8750Policy"));
  if (svc == IO_OBJECT_NULL) return;
  st->svc = svc;
  uint64_t initial = 0, powerSeq = 0;
  st->lastDisplaySeq = display_request(svc, &initial, &powerSeq) ? initial : 0;
  st->haveDisplaySeq = true;
  uint64_t pinit = 0;
  st->lastPowerSeq = read_u64_prop(svc, CFSTR("sm8750-policy-power-sleep-seq"), &pinit) ? pinit : 0;
  st->havePowerSeq = true;
  __atomic_store_n(&gLatestPowerSeq, st->lastPowerSeq, __ATOMIC_RELEASE);
  (void)IOServiceAddInterestNotification(st->notifyPort, svc, kIOGeneralInterest,
                                         on_service_interest, st, &st->interest);
  // Arm kernel pre-lock defer watchdog once attached to Sm8750Policy.
  set_kernel_defer_ms(kDeferWatchdogMs);
}

static void on_fallback_timer(CFRunLoopTimerRef timer, void *info) {
  (void)timer;
  BridgeState *st = (BridgeState *)info;
  if (!st) return;
  attach_if_needed(st);
  check_and_fire(st);
}

int main(int argc, char **argv) {
  if (argc == 2 && strcmp(argv[1], "lock-native") == 0) return lock_native_session();
  if (argc != 1) return EX_USAGE;
  signal(SIGPIPE, SIG_IGN);
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = on_exit_signal;
  sigaction(SIGTERM, &sa, NULL);
  sigaction(SIGINT, &sa, NULL);

  BridgeState st;
  memset(&st, 0, sizeof(st));
  st.notifyPort = IONotificationPortCreate(kIOMainPortDefault);
  if (!st.notifyPort) return 1;

  gMainRunLoop = CFRunLoopGetCurrent();
  CFRunLoopSourceRef src = IONotificationPortGetRunLoopSource(st.notifyPort);
  CFRunLoopAddSource(gMainRunLoop, src, kCFRunLoopDefaultMode);

  st.rootPowerPort = IORegisterForSystemPower(&st, &st.rootPowerNotifyPort,
                                              on_root_power_callback, &st.rootPowerNotifier);
  if (st.rootPowerPort != IO_OBJECT_NULL && st.rootPowerNotifyPort != NULL) {
    CFRunLoopAddSource(gMainRunLoop, IONotificationPortGetRunLoopSource(st.rootPowerNotifyPort),
                       kCFRunLoopDefaultMode);
  }

  attach_if_needed(&st);

  // Low-frequency fallback timer (500 ms) handles early boot attach & older kernels.
  CFRunLoopTimerContext tctx = {0, &st, NULL, NULL, NULL};
  CFRunLoopTimerRef timer = CFRunLoopTimerCreate(
      kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 0.5, 0.5, 0, 0, on_fallback_timer, &tctx);
  if (timer) {
    CFRunLoopAddTimer(gMainRunLoop, timer, kCFRunLoopDefaultMode);
    CFRelease(timer);
  }

  CFRunLoopRun();

  cancel_pending_wake_rescue();
  set_kernel_defer_ms(0);
  if (st.rootPowerNotifier != IO_OBJECT_NULL) {
    (void)IODeregisterForSystemPower(&st.rootPowerNotifier);
  }
  if (st.rootPowerPort != IO_OBJECT_NULL) {
    (void)IOServiceClose(st.rootPowerPort);
  }
  if (st.rootPowerNotifyPort != NULL) {
    IONotificationPortDestroy(st.rootPowerNotifyPort);
  }
  if (st.displayInterest != IO_OBJECT_NULL) IOObjectRelease(st.displayInterest);
  if (st.displaySvc != IO_OBJECT_NULL) IOObjectRelease(st.displaySvc);
  if (st.interest != IO_OBJECT_NULL) IOObjectRelease(st.interest);
  if (st.svc != IO_OBJECT_NULL) IOObjectRelease(st.svc);
  IONotificationPortDestroy(st.notifyPort);
  return 0;
}
#endif
