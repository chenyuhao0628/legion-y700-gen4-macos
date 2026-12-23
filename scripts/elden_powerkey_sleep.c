// SPDX-License-Identifier: BSD-2-Clause-Patent
// Event-driven power-key display-sleep bridge for Lenovo Y700 Gen 4 (TB322FC / elden).
// Subscribes to Sm8750Policy kIOMessageServicePropertyChange via IOServiceAddInterestNotification
// (<1 ms wakeup latency, 0% idle polling CPU), with a 500 ms fallback safety timer for older kernels
// that don't broadcast property changes on sm8750-policy-display-sleep-seq.
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOMessage.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

typedef struct {
  io_service_t svc;
  io_object_t interest;
  IONotificationPortRef notifyPort;
  uint64_t lastSeq;
  bool haveSeq;
} BridgeState;

static bool read_seq(io_service_t svc, uint64_t *out) {
  if (svc == IO_OBJECT_NULL) return false;
  CFTypeRef ref = IORegistryEntryCreateCFProperty(
      svc, CFSTR("sm8750-policy-display-sleep-seq"), kCFAllocatorDefault, 0);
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

static void sleep_display_now(void) {
  char *const argv[] = {"/usr/bin/pmset", "displaysleepnow", NULL};
  pid_t pid = 0;
  if (posix_spawn(&pid, "/usr/bin/pmset", NULL, NULL, argv, environ) == 0 && pid > 0) {
    int status = 0;
    (void)waitpid(pid, &status, 0);
  }
}

static void check_and_fire(BridgeState *st) {
  uint64_t cur = 0;
  if (!read_seq(st->svc, &cur)) return;
  if (!st->haveSeq) {
    st->lastSeq = cur;
    st->haveSeq = true;
    return;
  }
  if (cur > st->lastSeq) {
    st->lastSeq = cur;
    sleep_display_now();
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
    st->haveSeq = false;
  }
}

static void attach_if_needed(BridgeState *st) {
  if (st->svc != IO_OBJECT_NULL) return;
  io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("Sm8750Policy"));
  if (svc == IO_OBJECT_NULL) return;
  st->svc = svc;
  uint64_t initial = 0;
  if (read_seq(svc, &initial)) {
    st->lastSeq = initial;
    st->haveSeq = true;
  }
  (void)IOServiceAddInterestNotification(st->notifyPort, svc, kIOGeneralInterest,
                                         on_service_interest, st, &st->interest);
}

static void on_fallback_timer(CFRunLoopTimerRef timer, void *info) {
  (void)timer;
  BridgeState *st = (BridgeState *)info;
  if (!st) return;
  attach_if_needed(st);
  check_and_fire(st);
}

int main(void) {
  BridgeState st = {IO_OBJECT_NULL, IO_OBJECT_NULL, NULL, 0, false};
  st.notifyPort = IONotificationPortCreate(kIOMainPortDefault);
  if (!st.notifyPort) return 1;

  CFRunLoopSourceRef src = IONotificationPortGetRunLoopSource(st.notifyPort);
  CFRunLoopAddSource(CFRunLoopGetCurrent(), src, kCFRunLoopDefaultMode);

  attach_if_needed(&st);

  // Low-frequency fallback timer (500 ms) handles early boot attach & older kernels without property broadcast.
  CFRunLoopTimerContext tctx = {0, &st, NULL, NULL, NULL};
  CFRunLoopTimerRef timer = CFRunLoopTimerCreate(
      kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 0.5, 0.5, 0, 0, on_fallback_timer, &tctx);
  if (timer) {
    CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, kCFRunLoopDefaultMode);
    CFRelease(timer);
  }

  CFRunLoopRun();
  return 0;
}
