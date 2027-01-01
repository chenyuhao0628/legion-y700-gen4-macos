// SPDX-License-Identifier: BSD-2-Clause-Patent
// Drive the plugin entry points with an in-process engine and a socket pair.
// No system authentication, credentials, or visible login windows are involved.
#import <AppKit/AppKit.h>
#import <Security/AuthorizationPlugin.h>
#include <cassert>
#include <atomic>
#include <sys/socket.h>
#include <unistd.h>
#include "EldenUnlockCore.h"

static std::atomic_uint rollbacks{0}, releases{0}, cancellations{0};
static bool onConsole = true;

// Exercise the AppKit decisions without activating the host or covering its displays.
@interface FocusFixture : NSObject
@property BOOL active, isVisible, isKeyWindow;
@property int activations, frontOrders;
@property NSWindowLevel level;
@property NSWindowOcclusionState occlusionState;
@property(strong) NSView *contentView;
@property(strong) NSWindow *attachedSheet, *modalWindow, *keyWindow;
@end
@implementation FocusFixture
- (void)activateIgnoringOtherApps:(BOOL)force { assert(force); self.active = YES; ++self.activations; }
- (void)makeKeyAndOrderFront:(id)sender { (void)sender; self.isKeyWindow = YES; }
- (void)orderFrontRegardless {
    self.isVisible = YES;
    self.occlusionState = NSWindowOcclusionStateVisible;
    ++self.frontOrders;
}
@end
static FocusFixture *application;

static int connectFixture(int fd) {
    int sockets[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
    assert(dup2(sockets[0], fd) == fd);
    close(sockets[0]);
    const int peer = sockets[1];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char line[512] = {};
        assert(read(peer, line, sizeof(line) - 1) > 0);
        std::string request(line), command;
        uint64_t epoch = 0, attempt = 0;
        using namespace elden_unlock::json_detail;
        assert(findJsonString(request, "cmd", command));
        if (command != "status") assert(findJsonU64(request, "uiEpoch", epoch) && epoch);
        std::string response = R"({"ok":true})";
        if (command == "try_boot_autologin" || command == "verify_pattern" ||
            command == "verify_face" || command == "verify_pin") {
            if (command != "try_boot_autologin") assert(findJsonU64(request, "attempt", attempt) && attempt);
            response = R"({"ok":true,"username":"fixture","password":"synthetic"})";
        } else if (command == "verify_native") {
            assert(findJsonU64(request, "attempt", attempt) && attempt);
        } else if (command == "status") {
            response = R"({"faceVisible":true,"faceReady":true,"forceNativePassword":false})";
        } else if (command == "face_cancel") {
            assert(findJsonU64(request, "attempt", attempt) && attempt == 2);
            ++cancellations;
        } else if (command == "handoff_failed") {
            assert(findJsonU64(request, "attempt", attempt) && attempt);
            ++rollbacks;
        } else {
            assert(command == "touch_release");
            ++releases;
        }
        response.push_back('\n');
        assert(write(peer, response.data(), response.size()) == (ssize_t)response.size());
        close(peer);
    });
    return 0;
}

static CFDictionaryRef fixtureSession() {
    return (__bridge_retained CFDictionaryRef)@{
        (__bridge NSString *)kCGSessionOnConsoleKey: @(onConsole),
        @"CGSSessionScreenIsLocked": @YES
    };
}

#define access(path, mode) 0
#define connect(fd, address, length) connectFixture(fd)
#define CGSessionCopyCurrentDictionary() fixtureSession()
#define NSApp application
#include "../Plugin/EldenUnlockMechanism.mm"
#undef NSApp
#undef CGSessionCopyCurrentDictionary
#undef connect
#undef access

static void (^verifyPin)(NSString *, EldenUnlockVerifyCallback);
static void (^verifyPattern)(NSString *, EldenUnlockVerifyCallback);
static void (^verifyPassword)(NSString *, NSString *, EldenUnlockVerifyCallback);

extern "C" NSView *EldenCreateUnlockRootView(
    NSString *, void (^pin)(NSString *, EldenUnlockVerifyCallback),
    void (^pattern)(NSString *, EldenUnlockVerifyCallback),
    void (^native)(NSString *, NSString *, EldenUnlockVerifyCallback),
    void (^)(NSString *, NSString *, BOOL),
    void (^)(EldenUnlockStatusCallback)) {
    verifyPin = pin;
    verifyPattern = pattern;
    verifyPassword = native;
    return [NSView new];
}

enum Failure { none, username, password, result };
static Failure failure;
static int users, passwords, results, interrupts, deactivations;

static void waitUntil(bool (^ready)(), double seconds = 2) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!ready() && deadline.timeIntervalSinceNow > 0)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
    assert(ready());
}

static void checkWakeFocus() {
    application = [FocusFixture new];
    FocusFixture *window = [FocusFixture new];
    window.contentView = [NSView new];
    auto m = std::make_shared<UnlockInvocation>();
    m->window = (EldenUnlockWindow *)(id)window;
    onConsole = false;
    restoreUnlockFocusOnMain(m, "OtherSession");
    onConsole = true;
    application.modalWindow = m->window;
    restoreUnlockFocusOnMain(m, "SystemModal");
    application.modalWindow = nil;
    assert(!application.activations);
    restoreUnlockFocusOnMain(m, "Wake");
    assert(window.level == NSScreenSaverWindowLevel + 12 && window.isKeyWindow);
    restoreUnlockFocusOnMain(m, "WakeAgain");
    assert(application.activations == 1 && window.frontOrders == 1);
    window.occlusionState = 0;
    restoreUnlockFocusOnMain(m, "Covered");
    application.active = NO;
    m->completed = true;
    restoreUnlockFocusOnMain(m, "AlreadySubmitted");
    m->completed = false;
    m->retired = true;
    restoreUnlockFocusOnMain(m, "OldWindow");
    assert(application.activations == 2 && window.frontOrders == 2);

    // Use real notification centers with no presented window. Queued work
    // should retire with the invocation, even after several wake events.
    auto observed = std::make_shared<UnlockInvocation>();
    observeUnlockWindow(observed);
    auto workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationDidResignActiveNotification object:application];
    assert(observed->recoveredResign);
    [workspace postNotificationName:NSWorkspaceScreensDidWakeNotification object:nil];
    [workspace postNotificationName:NSWorkspaceDidWakeNotification object:nil];
    [workspace postNotificationName:NSWorkspaceSessionDidBecomeActiveNotification object:nil];
    assert(!observed->recoveredResign && observed->wakeSequence == 3);
    observed->completed = true;
    [workspace postNotificationName:NSWorkspaceScreensDidWakeNotification object:nil];
    assert(observed->wakeSequence == 3);
    teardownUnlockWindow(observed);
    observed->completed = false;
    [workspace postNotificationName:NSWorkspaceDidWakeNotification object:nil];
    assert(observed->wakeSequence == 3 && !observed->reconfigCallbackRegistered);
}

int main() { @autoreleasepool {
    checkWakeFocus();
    AuthorizationCallbacks cb{};
    cb.version = kAuthorizationCallbacksVersion;
    cb.SetContextValue = [](AuthorizationEngineRef, AuthorizationString key, AuthorizationContextFlags,
                            const AuthorizationValue *value) -> OSStatus {
        assert(value && value->length);
        if (!strcmp(key, kAuthorizationEnvironmentUsername)) {
            ++users;
            return failure == username ? errAuthorizationInternal : noErr;
        }
        assert(!strcmp(key, kAuthorizationEnvironmentPassword));
        ++passwords;
        return failure == password ? errAuthorizationInternal : noErr;
    };
    cb.SetResult = [](AuthorizationEngineRef, AuthorizationResult decision) -> OSStatus {
        assert(decision == kAuthorizationResultAllow);
        ++results;
        return failure == result ? errAuthorizationInternal : noErr;
    };
    cb.RequestInterrupt = [](AuthorizationEngineRef) -> OSStatus {
        return ++interrupts == 1 ? errAuthorizationInternal : noErr;
    };
    cb.DidDeactivate = [](AuthorizationEngineRef) -> OSStatus { ++deactivations; return noErr; };

    __block int errors = 0, accepted = 0, waiting = 0;
    auto done = ^(BOOL ok, NSString *event, uint32_t, uint32_t, uint32_t, BOOL) {
        if (ok) ++accepted;
        else if ([event isEqual:@"handoff_failed"]) ++errors;
        else if ([event isEqual:@"handoff_waiting"]) ++waiting;
        else abort();
    };
    Invocation pending;
    for (Failure fault : {username, password, result}) {
        auto m = std::make_shared<UnlockInvocation>();
        m->callbacks = &cb;
        m->attempt = 1;
        m->touchAcquired = true;
        failure = fault;
        users = passwords = results = 0;
        std::string secret = "synthetic";
        assert(!completeUnlock(m, "fixture", secret, "pattern", 1, done));
        assert(secret.empty() && !m->completed && m->touchAcquired);
        assert(users == 1 && passwords == (fault != username) && results == (fault == result));
        failure = none;
        secret = "retry";
        m->attempt = 2;
        assert(completeUnlock(m, "fixture", secret, "native_password", 2, done));
        assert(secret.empty() && m->completed && !m->touchAcquired);
        int before = results;
        secret = "duplicate";
        assert(!completeUnlock(m, "fixture", secret, "pattern", 2, done));
        assert(secret.empty() && results == before);
        if (pending) retireInvocation(pending);
        pending = m;
    }
    assert(errors == 3 && accepted == 3);
    waitUntil(^bool { return releases == 3 && rollbacks == 3; });
    waitUntil(^bool { return waiting == 1; }, 7);
    assert(pending->waiting && !interrupts);
    onConsole = false;
    requestNewLogin(pending, nil);
    assert(!interrupts && pending->waiting);
    onConsole = true;
    requestNewLogin(pending, nil);
    assert(interrupts == 1 && pending->waiting);
    requestNewLogin(pending, nil);
    requestNewLogin(pending, nil);
    assert(interrupts == 2 && !pending->waiting);
    waitUntil(^bool { return pending->waiting; }, 7);
    requestNewLogin(pending, nil);
    assert(interrupts == 3 && !pending->waiting);
    retireInvocation(pending);

    auto active = std::make_shared<UnlockInvocation>();
    active->callbacks = &cb;
    createUnlockView(active, @"{}");
    __block int fades = 0, matched = 0;
    auto input = ^(BOOL ok, NSString *event, uint32_t, uint32_t, uint32_t, BOOL) {
        if ([event isEqual:@"face_matched"]) ++matched;
        else if ([event isEqual:@"unlock_fade"]) ++fades;
        else done(ok, event, 0, 0, 0, NO);
    };
    verifyPattern(@"face:match", input);
    waitUntil(^bool { return matched == 1; });
    verifyPattern(@"face:cancel", input);
    failure = password;
    verifyPattern(@"0-1-2-5", input);
    verifyPattern(@"face:cancel", input); // A stale cancel cannot consume a manual attempt.
    waitUntil(^bool { return errors == 4 && cancellations == 1; });
    verifyPin(@"1234", input);
    waitUntil(^bool { return errors == 5; });
    failure = none;
    verifyPassword(@"fixture", @"synthetic", input);
    waitUntil(^bool { return accepted == 4 && rollbacks == 6; });
    assert(fades == 3 && active->completed);
    retireInvocation(active);
    verifyPin = nil;
    verifyPattern = nil;
    verifyPassword = nil;

    AuthorizationPluginRef plugin = nullptr;
    const AuthorizationPluginInterface *api = nullptr;
    assert(AuthorizationPluginCreate(&cb, &plugin, &api) == noErr);
    AuthorizationMechanismRef ref = nullptr;
    assert(api->MechanismCreate(plugin, reinterpret_cast<AuthorizationEngineRef>(&cb), "pin", &ref) == noErr);
    results = 0;
    for (int i = 1; i <= 3; ++i) {
        if (i == 3) {
            assert(api->MechanismDeactivate(ref) == noErr);
            waitUntil(^bool { return deactivations == 1; });
        }
        assert(api->MechanismInvoke(ref) == noErr);
        waitUntil(^bool { return results == i; });
    }
    assert(api->MechanismDestroy(ref) == noErr);
    assert(api->PluginDestroy(plugin) == noErr);
    puts("PASS: unlock submission errors, retry, stalled handoff, activation and repeated invocation");
} }
