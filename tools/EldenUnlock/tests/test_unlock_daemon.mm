// SPDX-License-Identifier: BSD-2-Clause-Patent
// Exercise the real request dispatcher in-process, without starting the
// daemon, changing system preferences, or using the host's login account.
#include "Authorization/AdminPolicy.h"
#include "../../EldenLockSwitch.h"
#include <cassert>

static EldenLockTransition phase{};
static unsigned writes = 0;
static unsigned keyboardCalls = 0;
static bool capturePhase(const char *path, const std::string &text, mode_t mode,
                         const std::function<bool(const char *)> & = {}) {
    assert(!strcmp(path, ELDEN_UNLOCK_PHASE_PATH) && mode == 0644);
    unsigned long long ms;
    assert(sscanf(text.c_str(), "%31s %llu", phase.phase, &ms) == 2);
    phase.phaseMs = ms;
    ++writes;
    return true;
}

#define main unusedUnlockDaemonMain
#define writeTextFileAtomic capturePhase
#define suppressLoginWindowAssistiveKeyboard() (++keyboardCalls)
#define loadLockout() elden_unlock::LockoutState{}
#define saveLockout(state) ((void)(state))
#define verifyMacOSPassword(user, pass) ((user) == "fixture" && (pass) == "test")
#define isDevAutoLoginBootArgEnabled() false
#define isAutoLoginEnabled() false
#define hasBootAutoLoginMarker() false
#include "../elden-unlockd.mm"
#undef main
#undef writeTextFileAtomic
#undef suppressLoginWindowAssistiveKeyboard
#undef loadLockout
#undef saveLockout
#undef verifyMacOSPassword
#undef isDevAutoLoginBootArgEnabled
#undef isAutoLoginEnabled
#undef hasBootAutoLoginMarker

static const PeerInfo helper{-1, 21, 0, kHelper, true, true, true};
static const PeerInfo other{-1, 22, 0, kHelper, true, true, true};
static const PeerInfo root{-1, 21, 0, "/usr/local/bin/elden-unlock-ctl", true, false, true};

static std::string request(const std::string &command, unsigned epoch, unsigned attempt = 0) {
    std::string req = R"({"cmd":")" + command + "\"";
    if (epoch) req += ",\"uiEpoch\":" + std::to_string(epoch);
    if (attempt) req += ",\"attempt\":" + std::to_string(attempt);
    if (command == "verify_native") req += R"(,"username":"fixture","password":"test")";
    return req + "}";
}

static void expect(const std::string &command, unsigned epoch, unsigned attempt = 0,
                   const std::string &error = "", const PeerInfo &peer = helper) {
    auto response = handleRequest(request(command, epoch, attempt), peer);
    if (!error.empty()) {
        assert(response == errJson(error));
        return;
    }
    bool ok = false;
    assert(json_detail::findJsonBool(response, "ok", ok) && ok);
}

int main() { @autoreleasepool {
    // Restart with a window already on screen. Native login remains viable.
    expect("verify_native", 10, 1);
    assert(!writes && gTouchOwner == -1);

    expect("try_boot_autologin", 20, 0, "boot_arg_disabled");
    expect("verify_native", 20, 1);
    assert(gUnlockPhase == "INVOKE" && gTouchOwner == -1);
    expect("touch_acquire", 20);
    expect("ui_shown", 20);
    unsigned shown = writes;
    expect("ui_shown", 20);
    expect("touch_acquire", 20);
    assert(writes == shown && keyboardCalls == 2);
    expect("verify_native", 20, 1);
    expect("ui_shown", 20, 0, "expired");
    expect("handoff_failed", 20, 1, "unauthorized", root);
    expect("handoff_failed", 20, 1, "expired", other);
    expect("handoff_failed", 19, 1, "expired");
    expect("handoff_failed", 20, 0, "bad_request");
    assert(gUnlockPhase == "UNLOCKING" && writes == shown + 1);
    const uint64_t beforeFailure = eldenMonotonicMs();
    expect("handoff_failed", 20, 1);
    assert(gTouchOwner == helper.pid && phase.phaseMs >= beforeFailure);
    assert(!eldenLockShown(&phase, beforeFailure, phase.phaseMs + 449));
    assert(eldenLockShown(&phase, beforeFailure, phase.phaseMs + 450));
    expect("handoff_failed", 20, 1, "expired");
    expect("ui_shown", 20);
    assert(writes == shown + 2);

    // Cancellation may arrive before the queued scan, or after it succeeded.
    expect("face_cancel", 20, 3);
    expect("verify_face", 20, 2, "expired");
    LoginAttempt scan;
    assert(scan.begin(helper, request("verify_face", 20, 4), "verify_face"));
    expect("face_cancel", 20, 5);
    assert(!scan.startHandoff(helper) && gUnlockPhase == "SHOWN");
    expect("verify_native", 20, 6);
    expect("face_cancel", 20, 7);
    expect("handoff_failed", 20, 6);
    expect("verify_native", 20, 8);
    expect("verify_native", 20, 9);
    expect("handoff_failed", 20, 8, "expired");
    assert(gUnlockPhase == "UNLOCKING");
    expect("handoff_failed", 20, 9);

    // The same helper hosts another login while the old release is queued.
    LoginAttempt previous;
    assert(previous.begin(helper, request("verify_pin", 20, 10), "verify_pin"));
    expect("try_boot_autologin", 30, 0, "boot_arg_disabled");
    expect("touch_acquire", 20, 0, "expired");
    expect("touch_acquire", 30);
    expect("ui_shown", 30);
    assert(!previous.startHandoff(helper) && gUnlockPhase == "SHOWN");
    expect("verify_native", 30, 1);
    const auto cancelCount = faceCancel.load();
    expect("try_boot_autologin", 20, 0, "expired");
    expect("touch_acquire", 20, 0, "expired");
    expect("touch_release", 20, 0, "expired");
    expect("touch_release", 30, 0, "expired", other);
    expect("face_cancel", 20, 11, "expired");
    expect("face_cancel", 30, 1, "expired");
    for (auto cmd : {"verify_native", "verify_pattern", "verify_pin", "verify_face"})
        expect(cmd, 20, 12, "expired");
    expect("handoff_failed", 20, 1, "expired");
    assert(faceCancel == cancelCount && gUnlockPhase == "UNLOCKING" && gTouchEpoch == 30);
    writeUnlockPhase("DESKTOP");
    expect("handoff_failed", 30, 1, "expired");
    expect("verify_native", 30, 2);
    assert(gUnlockPhase == "DESKTOP");
    expect("touch_release", 30);
    expect("touch_release", 30, 0, "expired");
    expect("touch_acquire", 30, 0, "expired");
    assert(gTouchOwner == -1);

    // Previous bundles have either no epoch or an epoch only on touch RPCs.
    for (unsigned epoch : {0, 40}) {
        expect("try_boot_autologin", 0, 0, "boot_arg_disabled");
        expect("touch_acquire", epoch);
        expect("face_cancel", 0);
        expect("verify_native", 0);
        assert(gUnlockPhase == "UNLOCKING");
        expect("touch_release", epoch);
    }
    puts("PASS: unlockd handoff rollback, owner replacement, cancellation, desktop and legacy helpers");
} }
