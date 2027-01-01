// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#ifndef ELDEN_FUS_HANDOFF_PATH
#define ELDEN_FUS_HANDOFF_PATH "/Users/Shared/elden-fus-handoff"
#endif

#ifndef ELDEN_UNLOCK_PHASE_PATH
#define ELDEN_UNLOCK_PHASE_PATH "/var/run/elden-unlock-phase"
#endif

static inline uint64_t eldenMonotonicMs(void) {
    struct timespec ts = {0, 0};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

static inline bool eldenReadSingleLine(const char *path, char *buf, size_t cap) {
    if (!path || !buf || cap == 0) return false;
    buf[0] = '\0';
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return false;
    ssize_t n = read(fd, buf, cap - 1);
    close(fd);
    if (n <= 0) return false;
    buf[n] = '\0';
    return true;
}

static inline bool eldenAgeWithin(uint64_t nowMs, uint64_t tsMs, uint64_t limitMs) {
    // A writer may have sampled the clock while the reader opened the file.
    if (tsMs > nowMs) return tsMs - nowMs < 1000ULL;
    return tsMs > 0 && nowMs - tsMs < limitMs;
}

typedef struct {
    uint64_t pendingMs;
    uint64_t finishedMs;
    uint64_t switchStartMs;
    uint64_t phaseMs;
    char phase[32];
} EldenLockTransition;

static inline EldenLockTransition eldenReadLockTransitionAt(const char *handoffPath, const char *phasePath) {
    EldenLockTransition state = {0, 0, 0, 0, {0}};
    char line[128];
    unsigned long long ts = 0, start = 0;
    if (eldenReadSingleLine(handoffPath, line, sizeof(line))) {
        if (sscanf(line, "PENDING %llu", &ts) == 1) {
            state.pendingMs = ts;
        } else if (sscanf(line, "IDLE %llu %llu", &ts, &start) >= 1) {
            state.finishedMs = ts;
            state.switchStartMs = start;
        }
    }
    if (eldenReadSingleLine(phasePath, line, sizeof(line)) &&
        sscanf(line, "%31s %llu", state.phase, &ts) == 2) {
        state.phaseMs = ts;
    }
    return state;
}

static inline bool eldenLockShown(const EldenLockTransition *state, uint64_t sinceMs, uint64_t nowMs) {
    return strcmp(state->phase, "SHOWN") == 0 && state->phaseMs > 0 &&
           state->phaseMs >= sinceMs &&
           (!eldenAgeWithin(nowMs, state->switchStartMs, 15000ULL) || state->phaseMs >= state->switchStartMs) &&
           nowMs >= state->phaseMs && nowMs - state->phaseMs >= 450ULL;
}

// The original FUS submission can outlive its caller, including a timed-out ctl.
// OFFCONSOLE may precede INVOKE, so keep the original start time through this gap.
static inline const char *eldenTransitionReason(const EldenLockTransition *state, uint64_t nowMs) {
    if (eldenAgeWithin(nowMs, state->pendingMs, 15000ULL)) return "fus=PENDING";
    if (strcmp(state->phase, "UNLOCKING") == 0 && eldenAgeWithin(nowMs, state->phaseMs, 10000ULL))
        return "phase=UNLOCKING";
    if (strcmp(state->phase, "INVOKE") == 0 && eldenAgeWithin(nowMs, state->phaseMs, 12000ULL))
        return "phase=INVOKE";
    if (strcmp(state->phase, "SHOWN") == 0 && eldenAgeWithin(nowMs, state->phaseMs, 450ULL))
        return "phase=SHOWN";
    if (eldenAgeWithin(nowMs, state->switchStartMs, 15000ULL) &&
        !(strcmp(state->phase, "DESKTOP") == 0 && state->phaseMs >= state->switchStartMs) &&
        !eldenLockShown(state, state->switchStartMs, nowMs)) return "fus=waiting_for_ui";
    return NULL;
}

static inline bool eldenIsTransitionActiveAt(const char *handoffPath, const char *phasePath,
                                             uint64_t nowMs, bool checkPidAlive,
                                             char *reasonBuf, size_t reasonCap) {
    (void)checkPidAlive;  // A dead submitter cannot withdraw an asynchronous switch.
    EldenLockTransition state = eldenReadLockTransitionAt(handoffPath, phasePath);
    const char *reason = eldenTransitionReason(&state, nowMs);
    if (reasonBuf && reasonCap) snprintf(reasonBuf, reasonCap, "%s", reason ? reason : "");
    return reason != NULL;
}

static inline bool eldenIsFusOrUnlockTransitionActive(void) {
    return eldenIsTransitionActiveAt(ELDEN_FUS_HANDOFF_PATH, ELDEN_UNLOCK_PHASE_PATH,
                                     eldenMonotonicMs(), true, NULL, 0);
}

static inline void eldenWriteFusHandoff(bool pending, uint64_t switchStartMs) {
    char buf[96];
    const unsigned long long now = eldenMonotonicMs();
    int len = pending
        ? snprintf(buf, sizeof(buf), "PENDING %llu %d\n", now, (int)getpid())
        : snprintf(buf, sizeof(buf), "IDLE %llu %llu\n", now, (unsigned long long)switchStartMs);
    if (len <= 0 || (size_t)len >= sizeof(buf)) return;
    // Keep the shared inode (#29). Replace the line before truncating to avoid an empty read.
    int fd = open(ELDEN_FUS_HANDOFF_PATH, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0666);
    if (fd >= 0) {
        if (pwrite(fd, buf, (size_t)len, 0) == len) (void)ftruncate(fd, len);
        (void)fchmod(fd, 0666);
        close(fd);
    }
}

// EldenStatus and the power-key bridge's ctl run as the same Aqua user.
// Resolve the directory by uid, not TMPDIR (launchctl asuser + sudo can differ).
// Keep the descriptor until the *session* changes. SAC returning is too early.
// Never unlink the file: two contenders must always lock the same inode.
static inline int eldenTryLockSwitch(void) {
    char dir[PATH_MAX], path[PATH_MAX];
    size_t n = confstr(_CS_DARWIN_USER_TEMP_DIR, dir, sizeof(dir));
    if (n < 2 || n > sizeof(dir)) return -1;
    int len = snprintf(path, sizeof(path), "%s/org.elden.login-switch.lock", dir);
    if (len < 0 || (size_t)len >= sizeof(path)) return -1;
    int fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_uid != geteuid() ||
        st.st_nlink != 1 || (st.st_mode & 0077)) {
        close(fd);
        errno = EPERM;
        return -1;
    }
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        int error = errno;
        close(fd);
        errno = error;
        return -1;
    }
    return fd;
}

// While holding flock, use the length of the same inode as a pending bit.
// Closing a timed-out ctl (or losing a process) must not erase a submission.
static inline bool eldenSwitchPending(int fd) {
    struct stat st;
    return fstat(fd, &st) != 0 || st.st_size != 0;
}

static inline bool eldenBeginSwitch(int fd, bool soleLockedDesktop) {
    if (eldenSwitchPending(fd) && !soleLockedDesktop) {
        errno = EWOULDBLOCK;
        return false;
    }
    if (ftruncate(fd, 1) != 0) return false;
    eldenWriteFusHandoff(true, 0);
    return true;
}

static inline void eldenFinishSwitch(int fd) {
    if (!eldenSwitchPending(fd)) return;
    EldenLockTransition state = eldenReadLockTransitionAt(ELDEN_FUS_HANDOFF_PATH, ELDEN_UNLOCK_PHASE_PATH);
    eldenWriteFusHandoff(false, state.pendingMs);
    (void)ftruncate(fd, 0);
}

static inline void eldenClearSwitch(int fd) {
    eldenWriteFusHandoff(false, 0);
    (void)ftruncate(fd, 0);
}

#ifdef ELDEN_AQUA_LOGIN_SWITCH
#include <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <sysexits.h>

// A missing dictionary during a transition confirms neither console state.
static inline bool eldenSessionOnConsole(bool expected) {
    CFDictionaryRef session = CGSessionCopyCurrentDictionary();
    if (!session) return false;
    CFTypeRef active = CFDictionaryGetValue(session, kCGSessionOnConsoleKey);
    bool matches = active && CFEqual(active, expected ? kCFBooleanTrue : kCFBooleanFalse);
    CFRelease(session);
    return matches;
}

// Call from the Aqua user while holding eldenTryLockSwitch(). A caller that
// times out leaves the pending bit intact until the session actually changes.
static inline int eldenSubmitLoginSwitch(int fd, bool recovery, bool native) {
    void *handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/A/login", RTLD_LAZY);
    typedef void (*SwitchFn)(void);
    SwitchFn submit = handle ? (SwitchFn)dlsym(handle, "SACSwitchToLoginWindow") : NULL;
    if (!submit) return EXIT_FAILURE;
    if (!eldenBeginSwitch(fd, recovery)) return EX_TEMPFAIL;
    submit();
    // With no EldenStatus to observe OFFCONSOLE, allow the native helper to
    // verify slower handoffs itself, within the bridge's cancellation window.
    const int attempts = native ? 160 : 60;
    for (int i = 0; i < attempts; ++i) {
        if (eldenSessionOnConsole(false)) {
            if (native) eldenClearSwitch(fd);
            else eldenFinishSwitch(fd);
            return EXIT_SUCCESS;
        }
        usleep(50000);
    }
    return EX_TEMPFAIL;
}
#endif
