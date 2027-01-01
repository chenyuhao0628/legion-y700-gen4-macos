// SPDX-License-Identifier: BSD-2-Clause-Patent
// Derived from OPPO-Pad-Mini-macOS-Release OPDUnlockMechanism.mm (BSD-2-Clause-Patent),
// adapted for Lenovo Legion Y700 Gen 4 (TB322FC / elden, 1904x3040 16:10 display).
//
// Runs inside SecurityAgentHelper-arm64 (mechanism: EldenUnlockPlugin:pin, replacing loginwindow:login).

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Security/AuthorizationPlugin.h>
#import <Security/AuthorizationTags.h>
#import <os/log.h>

#include <dlfcn.h>
#include <errno.h>
#include <math.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include <string>
#include <atomic>
#include <memory>
#include <vector>

#include "EldenUnlockCore.h"
#include "EldenUnlockBridge.h"

using namespace elden_unlock;

namespace {

static constexpr const char *kDaemonSockPath = "/var/run/org.elden.unlock.sock";

void pluginLog(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
void pluginLog(const char *fmt, ...) {
    char msg[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    os_log(OS_LOG_DEFAULT, "[EldenUnlockPlugin] %{public}s", msg);
}

bool daemonRpc(const std::string &reqJson, std::string &respJson) {
    respJson.clear();
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return false;

    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct timeval tv = { (reqJson.find("face_")!=std::string::npos || reqJson.find("verify_face")!=std::string::npos) ? 16 : 4, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_un addr = {};
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, kDaemonSockPath, sizeof(addr.sun_path));
    if (connect(fd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) != 0) {
        close(fd);
        return false;
    }

    std::string line = reqJson + "\n";
    size_t off = 0;
    while (off < line.size()) {
        ssize_t w = write(fd, line.data() + off, line.size() - off);
        if (w <= 0) {
            secureZeroString(line);
            close(fd);
            return false;
        }
        off += static_cast<size_t>(w);
    }
    secureZeroString(line);

    char buf[4096];
    ssize_t n;
    while ((n = read(fd, buf, sizeof(buf))) > 0) {
        respJson.append(buf, static_cast<size_t>(n));
        if (respJson.find('\n') != std::string::npos || respJson.size() > 16384) break;
    }
    secureZero(buf, sizeof(buf));
    close(fd);
    if (respJson.find('\n') != std::string::npos) return true;
    secureZeroString(respJson);
    return false;
}

typedef CGError (*SLSSetDisplayRotationFn)(CGDirectDisplayID display, uint32_t rotation);

CGError callSLSSetDisplayRotation(CGDirectDisplayID d, uint32_t deg) {
    static SLSSetDisplayRotationFn fn = nullptr;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
        if (h) fn = reinterpret_cast<SLSSetDisplayRotationFn>(dlsym(h, "SLSSetDisplayRotation"));
    });
    if (!fn) return kCGErrorNotImplemented;
    return fn(d, deg);
}

uint32_t readLiveDisplayRotationDeg(CGDirectDisplayID d) {
    return normalizeDisplayRotationDeg(static_cast<int>(llround(CGDisplayRotation(d))));
}

uint32_t readLiveEffectiveScaleMilli(CGDirectDisplayID d) {
    CGDisplayModeRef cur = CGDisplayCopyDisplayMode(d);
    if (!cur) return 0u;
    size_t w = CGDisplayModeGetWidth(cur), h = CGDisplayModeGetHeight(cur);
    CGDisplayModeRelease(cur);
    size_t shortSide = (w < h) ? w : h;
    if (shortSide == 0u) return 0u;
    double eff = static_cast<double>(kEldenPanelShortPx) / static_cast<double>(shortSide);
    return clampDisplayScaleMilli(static_cast<uint32_t>(llround(eff * 1000.0)));
}

void applyHiDPIScaleForSession(CGDirectDisplayID d, uint32_t targetScaleMilli) {
    if (targetScaleMilli < 1000u) return;
    CGDisplayModeRef cur = CGDisplayCopyDisplayMode(d);
    if (!cur) return;
    size_t cw = CGDisplayModeGetWidth(cur), ch = CGDisplayModeGetHeight(cur);
    bool landscape = (cw > ch);
    CGDisplayModeRelease(cur);

    double targetEff = static_cast<double>(targetScaleMilli) / 1000.0;
    size_t shortTarget = static_cast<size_t>(llround(static_cast<double>(kEldenPanelShortPx) / targetEff));
    size_t longTarget  = static_cast<size_t>(llround(static_cast<double>(kEldenPanelLongPx) / targetEff));
    size_t tw = landscape ? longTarget : shortTarget;
    size_t th = landscape ? shortTarget : longTarget;
    if (cw == tw && ch == th) return;

    NSDictionary *opts = @{ (__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES };
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(d, (__bridge CFDictionaryRef)opts);
    if (!modes) return;

    CGDisplayModeRef best = nullptr;
    double bestDiff = 1e9;
    for (CFIndex i = 0; i < CFArrayGetCount(modes); ++i) {
        CGDisplayModeRef m = reinterpret_cast<CGDisplayModeRef>(
            const_cast<void *>(CFArrayGetValueAtIndex(modes, i)));
        size_t w = CGDisplayModeGetWidth(m), h = CGDisplayModeGetHeight(m);
        size_t pw = CGDisplayModeGetPixelWidth(m);
        if (pw != w * 2u) continue;
        if ((landscape && w <= h) || (!landscape && h <= w)) continue;
        double diff = fabs(static_cast<double>(w) - static_cast<double>(tw)) +
                      fabs(static_cast<double>(h) - static_cast<double>(th));
        if (diff < bestDiff) {
            bestDiff = diff;
            best = m;
        }
    }
    if (best && bestDiff <= 4.0) {
        CGDisplayConfigRef cfg = nullptr;
        if (CGBeginDisplayConfiguration(&cfg) == kCGErrorSuccess && cfg) {
            CGConfigureDisplayWithDisplayMode(cfg, d, best, nullptr);
            CGError err = CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
            pluginLog("Align HiDPI mode %zux%zu (target=%u/1000) -> err=%d",
                      CGDisplayModeGetWidth(best), CGDisplayModeGetHeight(best),
                      targetScaleMilli, static_cast<int>(err));
        }
    }
    CFRelease(modes);
}

CGDirectDisplayID screenDisplayID(NSScreen *scr) {
    if (!scr) return kCGNullDirectDisplay;
    NSNumber *num = scr.deviceDescription[@"NSScreenNumber"];
    return [num isKindOfClass:[NSNumber class]] ? static_cast<CGDirectDisplayID>(num.unsignedIntValue) : kCGNullDirectDisplay;
}

CGDirectDisplayID findBuiltinPanelDisplayID(void) {
    CGDirectDisplayID ids[16] = {};
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(16, ids, &count) == kCGErrorSuccess) {
        for (uint32_t i = 0; i < count; ++i) {
            if (CGDisplayIsBuiltin(ids[i])) return ids[i];
        }
        for (uint32_t i = 0; i < count; ++i) {
            if (CGDisplayVendorNumber(ids[i]) == kEldenPanelVendorId &&
                CGDisplayModelNumber(ids[i]) == kEldenPanelModelId) {
                return ids[i];
            }
        }
    }
    CGDirectDisplayID mainId = CGMainDisplayID();
    if (CGDisplayIsBuiltin(mainId) ||
        (CGDisplayVendorNumber(mainId) == kEldenPanelVendorId &&
         CGDisplayModelNumber(mainId) == kEldenPanelModelId)) {
        return mainId;
    }
    return kCGNullDirectDisplay;
}

bool screenNameMatchesElden(NSScreen *scr) {
    if (!scr) return false;
    NSString *name = nil;
    if (@available(macOS 10.15, *)) {
        name = scr.localizedName;
    }
    if (![name isKindOfClass:[NSString class]] || name.length == 0) return false;
    return ([name rangeOfString:@"Y700" options:NSCaseInsensitiveSearch].location != NSNotFound) ||
           ([name rangeOfString:@"Lenovo" options:NSCaseInsensitiveSearch].location != NSNotFound);
}

bool isEldenPanelScreen(NSScreen *scr) {
    if (!scr) return false;
    CGDirectDisplayID did = screenDisplayID(scr);
    UnlockDisplayDescriptor d;
    d.displayId = static_cast<uint32_t>(did);
    if (did != kCGNullDirectDisplay) {
        d.isBuiltin = CGDisplayIsBuiltin(did);
        d.vendorId  = CGDisplayVendorNumber(did);
        d.modelId   = CGDisplayModelNumber(did);
    }
    d.nameMatchesElden = screenNameMatchesElden(scr);
    if (isEldenPanelDescriptor(d)) return true;
    // Last-resort off-console Retina geometry match: TB322FC 16:10 panel (1904x3040 / 3040x1904 physical @ 2x)
    CGFloat sf = scr.backingScaleFactor;
    if (sf >= 1.9) {
        long pw = llround(scr.frame.size.width * sf);
        long ph = llround(scr.frame.size.height * sf);
        long sMin = (pw < ph) ? pw : ph;
        long sMax = (pw < ph) ? ph : pw;
        if (sMin >= 1520 && sMin <= 2544 && sMax >= 2430 && sMax <= 4064) {
            double ratio = static_cast<double>(sMax) / static_cast<double>(sMin);
            if (fabs(ratio - (3040.0 / 1904.0)) < 0.03) return true;
        }
    }
    return false;
}

NSScreen *selectPrimaryUnlockScreen(void) {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (screens.count == 0) return [NSScreen mainScreen];
    CGDirectDisplayID mainId = CGMainDisplayID();
    std::vector<UnlockDisplayDescriptor> descs;
    descs.reserve(screens.count);
    for (NSScreen *scr in screens) {
        CGDirectDisplayID did = screenDisplayID(scr);
        UnlockDisplayDescriptor d;
        d.displayId        = static_cast<uint32_t>(did);
        d.isBuiltin        = (did != kCGNullDirectDisplay) && CGDisplayIsBuiltin(did);
        d.vendorId         = (did != kCGNullDirectDisplay) ? CGDisplayVendorNumber(did) : 0u;
        d.modelId          = (did != kCGNullDirectDisplay) ? CGDisplayModelNumber(did) : 0u;
        d.nameMatchesElden = isEldenPanelScreen(scr);
        d.isMain           = (did != kCGNullDirectDisplay) && (did == mainId);
        d.width            = scr.frame.size.width;
        d.height           = scr.frame.size.height;
        descs.push_back(d);
    }
    int idx = selectUnlockPrimaryDisplayIndex(descs);
    if (idx >= 0 && static_cast<NSUInteger>(idx) < screens.count) {
        return screens[static_cast<NSUInteger>(idx)];
    }
    return [NSScreen mainScreen] ?: screens.firstObject;
}

NSRect currentPrimaryUnlockFrame(NSScreen *primaryScreen) {
    if (primaryScreen && primaryScreen.frame.size.width > 1.0 && primaryScreen.frame.size.height > 1.0) {
        return primaryScreen.frame;
    }
    CGDirectDisplayID d = findBuiltinPanelDisplayID();
    if (d == kCGNullDirectDisplay) d = CGMainDisplayID();
    CGRect b = CGDisplayBounds(d);
    if (b.size.width > 1.0 && b.size.height > 1.0) {
        return NSMakeRect(b.origin.x, b.origin.y, b.size.width, b.size.height);
    }
    return NSMakeRect(0, 0, 1520, 952);
}

NSView *createSecondaryShieldView(NSSize size) {
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, size.width, size.height)];
    root.wantsLayer = YES;
    root.layer.backgroundColor = [NSColor colorWithSRGBRed:0.04 green:0.05 blue:0.07 alpha:1.0].CGColor;
    root.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    NSView *card = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 420, 132)];
    card.wantsLayer = YES;
    card.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.08].CGColor;
    card.layer.cornerRadius = 22.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.18].CGColor;
    card.translatesAutoresizingMaskIntoConstraints = NO;

    NSTextField *title = [NSTextField labelWithString:@"屏幕已锁定"];
    title.font = [NSFont systemFontOfSize:20.0 weight:NSFontWeightSemibold];
    title.textColor = [NSColor colorWithWhite:1.0 alpha:0.94];
    title.alignment = NSTextAlignmentCenter;
    title.translatesAutoresizingMaskIntoConstraints = NO;

    NSTextField *subtitle = [NSTextField labelWithString:@"请在平板主屏输入 PIN / 图案，或直接用键盘输入密码后按回车"];
    subtitle.font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightRegular];
    subtitle.textColor = [NSColor colorWithWhite:1.0 alpha:0.68];
    subtitle.alignment = NSTextAlignmentCenter;
    subtitle.lineBreakMode = NSLineBreakByWordWrapping;
    subtitle.translatesAutoresizingMaskIntoConstraints = NO;

    [card addSubview:title];
    [card addSubview:subtitle];
    [root addSubview:card];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:root.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:root.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:440.0],
        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:26.0],
        [title.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24.0],
        [title.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24.0],
        [subtitle.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:10.0],
        [subtitle.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24.0],
        [subtitle.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24.0],
        [subtitle.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-26.0],
    ]];
    return root;
}

} // namespace

@interface EldenUnlockWindow : NSWindow
@end
@implementation EldenUnlockWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen *)screen {
    // Allow exact placement on secondary / negative-origin displays without AppKit clamping back to Main Display.
    (void)screen;
    return frameRect;
}
@end

@interface EldenUnlockShieldWindow : NSWindow
@property (nonatomic, weak) NSWindow *primaryUnlockWindow;
@end
@implementation EldenUnlockShieldWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen *)screen {
    (void)screen;
    return frameRect;
}
- (void)mouseDown:(NSEvent *)event {
    (void)event;
    NSWindow *primary = self.primaryUnlockWindow;
    if (primary) {
        [NSApp activateIgnoringOtherApps:YES];
        [primary makeKeyAndOrderFront:nil];
    }
}
@end

struct EldenUnlockPluginCtx {
    const AuthorizationCallbacks *callbacks;
};

// SecurityAgent can invoke the same mechanism again. Each invocation owns its
// window and work items until its last queued callback has drained.
struct UnlockInvocation : std::enable_shared_from_this<UnlockInvocation> {
    const AuthorizationCallbacks *callbacks;
    AuthorizationEngineRef engine;
    const uint64_t uiEpoch = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    std::atomic_bool retired{false};
    std::atomic_uint attempt{0};
    std::atomic_bool touchAcquired{false};

    // Main queue only.
    EldenUnlockWindow * __strong window;
    NSMutableArray<NSWindow *> * __strong shieldWindows;
    id __strong screenObserver;
    id __strong focusObserver;
    NSMutableArray * __strong wakeObservers;
    bool reconfigCallbackRegistered = false;
    bool completed = false;
    bool waiting = false;
    unsigned faceAttempt = 0;
    unsigned wakeSequence = 0;
    bool recoveredResign = false;

    bool current(unsigned token) const {
        return !retired && token == attempt;
    }
};

using Invocation = std::shared_ptr<UnlockInvocation>;

struct EldenUnlockMechCtx {
    const AuthorizationCallbacks *callbacks;
    AuthorizationEngineRef engine;
    char mechId[64];
    Invocation current;
};

static void teardownShieldWindowsOnMain(NSMutableArray<NSWindow *> *shields) {
    if (!shields) return;
    for (NSWindow *sw in shields) {
        [sw orderOut:nil];
        [sw close];
    }
    [shields removeAllObjects];
}

static void logScreensSnapshot(const char *tag, NSScreen *chosenPrimary) {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    CGDirectDisplayID chosenId = screenDisplayID(chosenPrimary);
    pluginLog("%s: screens=%lu chosenId=0x%x", tag, static_cast<unsigned long>(screens.count), chosenId);
    for (NSUInteger i = 0; i < screens.count; ++i) {
        NSScreen *s = screens[i];
        CGDirectDisplayID sid = screenDisplayID(s);
        NSString *nm = @"";
        if (@available(macOS 10.15, *)) nm = s.localizedName ?: @"";
        pluginLog("  scr[%lu] id=0x%x builtin=%d v=0x%x m=0x%x sf=%.2f name=%s frame=%s",
                  static_cast<unsigned long>(i), sid,
                  (sid != kCGNullDirectDisplay && CGDisplayIsBuiltin(sid)) ? 1 : 0,
                  (sid != kCGNullDirectDisplay) ? CGDisplayVendorNumber(sid) : 0u,
                  (sid != kCGNullDirectDisplay) ? CGDisplayModelNumber(sid) : 0u,
                  static_cast<double>(s.backingScaleFactor),
                  [nm UTF8String],
                  [NSStringFromRect(s.frame) UTF8String]);
    }
}

static void rebuildShieldWindowsOnMain(const Invocation &m, NSScreen *primaryScreen) {
    if (m->retired || m->completed) return;
    if (!m->shieldWindows) {
        m->shieldWindows = [NSMutableArray array];
    } else {
        teardownShieldWindowsOnMain(m->shieldWindows);
    }
    CGDirectDisplayID primaryId = screenDisplayID(primaryScreen);
    for (NSScreen *scr in [NSScreen screens]) {
        CGDirectDisplayID sid = screenDisplayID(scr);
        if (scr == primaryScreen || (primaryId != kCGNullDirectDisplay && sid == primaryId)) continue;
        NSRect f = scr.frame;
        if (f.size.width <= 1.0 || f.size.height <= 1.0) continue;
        EldenUnlockShieldWindow *sw = [[EldenUnlockShieldWindow alloc]
            initWithContentRect:f
                      styleMask:NSWindowStyleMaskBorderless
                        backing:NSBackingStoreBuffered
                          defer:NO];
        sw.primaryUnlockWindow = m->window;
        sw.backgroundColor = [NSColor blackColor];
        sw.opaque = YES;
        sw.hasShadow = NO;
        sw.releasedWhenClosed = NO;
        sw.level = NSScreenSaverWindowLevel + 10;
        sw.canBecomeVisibleWithoutLogin = YES;
        sw.hidesOnDeactivate = NO;
        sw.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                NSWindowCollectionBehaviorStationary |
                                NSWindowCollectionBehaviorFullScreenAuxiliary;
        sw.contentView = createSecondaryShieldView(f.size);
        [sw setFrame:f display:YES];
        [sw orderFrontRegardless];
        [m->shieldWindows addObject:sw];
        pluginLog("  shield id=0x%x target=%s actual=%s",
                  sid, [NSStringFromRect(f) UTF8String], [NSStringFromRect(sw.frame) UTF8String]);
    }
}

static bool loginSessionOnConsole() {
    NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    if (![session[(__bridge NSString *)kCGSessionOnConsoleKey] boolValue]) return false;
    struct stat console{};
    return (stat("/dev/console", &console) == 0 && console.st_uid == 0) ||
           [session[@"CGSSessionScreenIsLocked"] boolValue];
}

static void restoreUnlockFocusOnMain(const Invocation &m, const char *reason) {
    EldenUnlockWindow *window = m->window;
    if (m->retired || m->completed || !window.contentView || window.attachedSheet || NSApp.modalWindow ||
        (NSApp.keyWindow && NSApp.keyWindow != window) || !loginSessionOnConsole()) return;

    if (window.level != NSScreenSaverWindowLevel + 12) window.level = NSScreenSaverWindowLevel + 12;
    const bool visible = window.isVisible && (window.occlusionState & NSWindowOcclusionStateVisible);
    if (visible && window.isKeyWindow && NSApp.active) return;
    pluginLog("UI refocus reason=%s ui=%llu visible=%d key=%d active=%d", reason,
              (unsigned long long)m->uiEpoch, visible, window.isKeyWindow, NSApp.active);
    [NSApp activateIgnoringOtherApps:YES];
    [window makeKeyAndOrderFront:nil];
    [window orderFrontRegardless];
}

static void relayoutAllUnlockWindowsOnMain(const Invocation &m, const char *reason, bool checkOnly = false) {
    if (m->retired || m->completed || !m->window) return;
    NSScreen *screen = selectPrimaryUnlockScreen();
    if (!screen) return;
    NSRect frame = currentPrimaryUnlockFrame(screen);
    const NSUInteger count = [NSScreen screens].count;
    const bool layoutChanged = !NSEqualRects(m->window.frame, frame) ||
                               m->shieldWindows.count + 1 != count;
    if (!checkOnly || layoutChanged) {
        logScreensSnapshot(reason, screen);
        [m->window setFrame:frame display:YES];
        m->window.contentView.frame = NSMakeRect(0, 0, frame.size.width, frame.size.height);
        rebuildShieldWindowsOnMain(m, screen);
    }
    if (!CGDisplayIsAsleep(screenDisplayID(screen))) restoreUnlockFocusOnMain(m, reason);
}

static void eldenDisplayReconfigCallback(CGDirectDisplayID display,
                                         CGDisplayChangeSummaryFlags flags,
                                         void *userInfo) {
    (void)display;
    if (flags & kCGDisplayBeginConfigurationFlag) return;
    auto m = static_cast<UnlockInvocation *>(userInfo)->shared_from_this();
    dispatch_async(dispatch_get_main_queue(), ^{
        relayoutAllUnlockWindowsOnMain(m, "CGDisplayReconfig");
    });
}

static void observeUnlockWindow(Invocation m) {
    m->reconfigCallbackRegistered =
        CGDisplayRegisterReconfigurationCallback(eldenDisplayReconfigCallback, m.get()) == kCGErrorSuccess;
    m->screenObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:NSApplicationDidChangeScreenParametersNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *) {
            relayoutAllUnlockWindowsOnMain(m, "DidChangeScreenParameters");
        }];
    // Some short panel wakes deliver no workspace wake. Retry a lost activation
    // once, without competing with another system sheet or the desktop.
    m->focusObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:NSApplicationDidResignActiveNotification object:NSApp
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *) {
            if (m->retired || m->completed || m->recoveredResign) return;
            m->recoveredResign = true;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                if (!NSApp.active) relayoutAllUnlockWindowsOnMain(m, "ResignActive", true);
            });
        }];

    NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    m->wakeObservers = [NSMutableArray array];
    for (NSNotificationName name in @[NSWorkspaceScreensDidWakeNotification, NSWorkspaceDidWakeNotification,
                                      NSWorkspaceSessionDidBecomeActiveNotification]) {
        id observer = [workspace addObserverForName:name object:nil queue:NSOperationQueue.mainQueue
            usingBlock:^(NSNotification *note) {
                if (m->retired || m->completed) return;
                m->recoveredResign = false;
                unsigned sequence = ++m->wakeSequence;
                pluginLog("UI wake ui=%llu event=%s", (unsigned long long)m->uiEpoch, note.name.UTF8String);
                // The panel and the login session can return in either order.
                for (int delay : {0, 350, 900}) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                        if (sequence == m->wakeSequence)
                            relayoutAllUnlockWindowsOnMain(m, "Wake", true);
                    });
                }
            }];
        [m->wakeObservers addObject:observer];
    }
}

static void releaseTouchAsync(const Invocation &m) {
    if (!m->touchAcquired.exchange(false)) return;
    const uint64_t uiEpoch = m->uiEpoch;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        std::string resp;
        daemonRpc("{\"cmd\":\"touch_release\",\"uiEpoch\":" + std::to_string(uiEpoch) + "}", resp);
    });
}

static void teardownUnlockWindow(const Invocation &m) {
    if (m->reconfigCallbackRegistered) {
        CGDisplayRemoveReconfigurationCallback(eldenDisplayReconfigCallback, m.get());
        m->reconfigCallbackRegistered = false;
    }
    if (m->screenObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:m->screenObserver];
        m->screenObserver = nil;
    }
    if (m->focusObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:m->focusObserver];
        m->focusObserver = nil;
    }
    for (id observer in m->wakeObservers)
        [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:observer];
    m->wakeObservers = nil;
    teardownShieldWindowsOnMain(m->shieldWindows);
    [m->window orderOut:nil];
    [m->window close];
    m->window = nil;
}

static std::string attemptFields(const Invocation &m, unsigned token) {
    return ",\"uiEpoch\":" + std::to_string(m->uiEpoch) + ",\"attempt\":" + std::to_string(token);
}

static void rollbackHandoff(const Invocation &m, unsigned token) {
    const std::string fields = attemptFields(m, token);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        std::string response;
        daemonRpc("{\"cmd\":\"handoff_failed\"" + fields + "}", response);
    });
}

static void requestNewLogin(Invocation m, EldenUnlockVerifyCallback done) {
    if (m->retired || !m->completed || !m->waiting) return;
    OSStatus rc = errAuthorizationInternal;
    if (loginSessionOnConsole() && m->callbacks->RequestInterrupt) {
        m->waiting = false;
        rc = m->callbacks->RequestInterrupt(m->engine);
        if (rc != noErr) m->waiting = true;
    }
    pluginLog("Handoff interrupt ui=%llu rc=%d", (unsigned long long)m->uiEpoch, (int)rc);
    if (!m->retired && done) done(rc == noErr, nil, 0, 0, 0, NO);
    if (rc == noErr) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (m->retired) return;
            pluginLog("Handoff interrupt still pending ui=%llu", (unsigned long long)m->uiEpoch);
            m->waiting = true;
            if (done) done(NO, nil, 0, 0, 0, NO);
        });
    }
}

static bool completeUnlock(Invocation m, const std::string &username, std::string &password,
                           const char *provider, unsigned token, EldenUnlockVerifyCallback done) {
    if (!m->current(token) || m->completed) {
        secureZeroString(password);
        return false;
    }

    AuthorizationValue uv = {username.size() + 1, const_cast<char *>(username.c_str())};
    AuthorizationValue pv = {password.size() + 1, const_cast<char *>(password.c_str())};
    const char *step = "username";
    OSStatus rc = m->callbacks->SetContextValue(
        m->engine, kAuthorizationEnvironmentUsername, kAuthorizationContextFlagExtractable, &uv);
    if (rc == noErr && !m->retired) {
        step = "password";
        rc = m->callbacks->SetContextValue(
            m->engine, kAuthorizationEnvironmentPassword, kAuthorizationContextFlagExtractable, &pv);
    }
    secureZeroString(password);
    if (m->retired) return false;
    if (rc == noErr) {
        step = "result";
        rc = m->callbacks->SetResult(m->engine, kAuthorizationResultAllow);
    }
    pluginLog("Handoff ui=%llu attempt=%u provider=%s step=%s rc=%d",
              (unsigned long long)m->uiEpoch, token, provider, step, (int)rc);
    if (m->retired) return false;
    if (rc != noErr) {
        if (done) {
            rollbackHandoff(m, token);
            done(NO, @"handoff_failed", 0, 0, 0, NO);
            relayoutAllUnlockWindowsOnMain(m, "HandoffFailed", true);
        }
        return false;
    }

    m->completed = true;
    for (EldenUnlockShieldWindow *shield in m->shieldWindows) shield.primaryUnlockWindow = nil;
    releaseTouchAsync(m);
    if (done) {
        done(YES, nil, 0, 0, 0, NO);
        // Only the engine can start another invocation after accepting Allow.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (!m->current(token)) return;
            m->waiting = true;
            pluginLog("Handoff waiting ui=%llu login=%d visible=%d key=%d",
                      (unsigned long long)m->uiEpoch, loginSessionOnConsole(), m->window.isVisible, m->window.isKeyWindow);
            done(NO, @"handoff_waiting", 0, 0, 0, NO);
        });
    }
    return true;
}

static NSView *createUnlockView(Invocation m, NSString *initialJson) {
    auto makeVerifyBlock = ^(const char *rpcCmd, const char *providerTag) {
        return ^(NSString *secret, EldenUnlockVerifyCallback done) {
            if (m->retired || m->completed) return;
            const unsigned token = ++m->attempt;
            const bool face = strcmp(rpcCmd, "verify_face") == 0;
            m->faceAttempt = face ? token : 0;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                if (!m->current(token)) return;
                std::string req = std::string("{\"cmd\":\"") + rpcCmd + "\"" + attemptFields(m, token) +
                                  ",\"secret\":\"" + json_detail::escape(secret.UTF8String ?: "") + "\"}";

                std::string resp;
                bool rpcOk = daemonRpc(req, resp);
                secureZeroString(req);

                bool ok = false;
                std::string errCode = "daemon_unreachable";
                std::string user = kDefaultUser;
                __block std::string pass;
                uint64_t failCnt = 0, cdRem = 0, triesLeft = 0;
                bool forceNative = !rpcOk;

                if (rpcOk) {
                    (void)json_detail::findJsonBool(resp, "ok", ok);
                    (void)json_detail::findJsonString(resp, "error", errCode);
                    (void)json_detail::findJsonString(resp, "username", user);
                    (void)json_detail::findJsonString(resp, "password", pass);
                    (void)json_detail::findJsonU64(resp, "failCount", failCnt);
                    (void)json_detail::findJsonU64(resp, "cooldownRemaining", cdRem);
                    (void)json_detail::findJsonU64(resp, "triesUntilNextLock", triesLeft);
                    (void)json_detail::findJsonBool(resp, "forceNativePassword", forceNative);
                }
                secureZeroString(resp);

                if (!rpcOk || (ok && pass.empty())) rollbackHandoff(m, token);
                if (errCode == "expired") errCode = "handoff_failed";
                // Recheck the panel during the face animation. Manual entry
                // submits in the same main queue turn as its fade.
                if (ok && !pass.empty() && face) {
                    dispatch_sync(dispatch_get_main_queue(), ^{
                        if (m->current(token) && done) done(NO, @"face_matched", 0, 0, 5, NO);
                    });
                    constexpr double kDrawSeconds = 0.15;
                    constexpr double kHoldSeconds = 0.50;
                    const double fadeStart = NSDate.date.timeIntervalSince1970 + kDrawSeconds + kHoldSeconds;
                    double deadline = fadeStart;
                    bool fading = false;
                    const double started = NSProcessInfo.processInfo.systemUptime;
                    for (;;) {
                        double left = deadline - NSDate.date.timeIntervalSince1970;
                        if (left > 0) usleep(static_cast<useconds_t>(std::min(left, 0.08) * 1e6));
                        if (!m->current(token)) {
                            secureZeroString(pass);
                            return;
                        }
                        bool visible=false, ready=false, manual=true;
                        std::string state;
                        if (!daemonRpc(R"({"cmd":"status"})", state) ||
                            !json_detail::findJsonBool(state, "faceVisible", visible) || !visible ||
                            !json_detail::findJsonBool(state, "faceReady", ready) || !ready ||
                            !json_detail::findJsonBool(state, "forceNativePassword", manual) || manual ||
                            NSProcessInfo.processInfo.systemUptime - started > 1.1 ||
                            NSDate.date.timeIntervalSince1970 > deadline + 0.45) {
                            ok = false;
                            errCode = "face_cancel";
                            rollbackHandoff(m, token);
                            break;
                        }
                        if (NSDate.date.timeIntervalSince1970 >= deadline) {
                            if (fading) break;
                            dispatch_sync(dispatch_get_main_queue(), ^{
                                if (m->current(token) && done) done(NO, @"unlock_fade", 0, 0, 5, NO);
                            });
                            fading = true;
                            deadline = NSDate.date.timeIntervalSince1970 + 0.18;
                        }
                    }
                }
                if (ok && !pass.empty()) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (m->current(token)) {
                            m->faceAttempt = 0;
                            if (!face && done) done(NO, @"unlock_fade", 0, 0, 5, NO);
                        }
                        completeUnlock(m, user, pass, providerTag, token, done);
                    });
                } else {
                    secureZeroString(pass);
                    NSString *nsErr = [NSString stringWithUTF8String:errCode.c_str()];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (!m->current(token)) return;
                        m->faceAttempt = 0;
                        if (done) {
                            done(NO, nsErr,
                                 static_cast<uint32_t>(failCnt),
                                 static_cast<uint32_t>(cdRem),
                                 static_cast<uint32_t>(triesLeft),
                                 forceNative ? YES : NO);
                        }
                    });
                }
            });
        };
    };

    auto onVerifyPin = makeVerifyBlock("verify_pin", "pin");
    auto pattern = makeVerifyBlock("verify_pattern", "pattern");
    auto face = makeVerifyBlock("verify_face", "face");
    auto onVerifyPattern = ^(NSString *value, EldenUnlockVerifyCallback done) {
        if ([value isEqualToString:@"handoff:retry"]) {
            requestNewLogin(m, done);
        } else if ([value isEqualToString:@"face:cancel"]) {
            if (!m->faceAttempt || !m->current(m->faceAttempt)) return;
            const unsigned token = ++m->attempt;
            rollbackHandoff(m, m->faceAttempt);
            m->faceAttempt = 0;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                std::string reply;
                daemonRpc("{\"cmd\":\"face_cancel\"" + attemptFields(m, token) + "}", reply);
            });
        } else if ([value isEqualToString:@"face:match"]) face(@"", done);
        else pattern(value, done);
    };

    auto onVerifyNative = ^(NSString *username, NSString *password, EldenUnlockVerifyCallback done) {
        if (m->retired || m->completed) return;
        const unsigned token = ++m->attempt;
        std::string uStr = (username && username.length > 0) ? [username UTF8String] : kDefaultUser;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            if (!m->current(token)) return;
            __block std::string pStr = password.UTF8String ?: "";
            std::string req = "{\"cmd\":\"verify_native\"" + attemptFields(m, token) + ",\"username\":\"" +
                              json_detail::escape(uStr) + "\",\"password\":\"" +
                              json_detail::escape(pStr) + "\"}";
            std::string resp;
            bool rpcOk = daemonRpc(req, resp);
            secureZeroString(req);

            bool ok = false;
            std::string error;
            if (rpcOk) {
                (void)json_detail::findJsonBool(resp, "ok", ok);
                (void)json_detail::findJsonString(resp, "error", error);
            }
            secureZeroString(resp);

            // System password entry remains available when the helper is down.
            if (ok || !rpcOk) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (m->current(token) && done) done(NO, @"unlock_fade", 0, 0, 5, NO);
                    completeUnlock(m, uStr, pStr, rpcOk ? "native_password" : "native_direct_fallback", token, done);
                });
            } else {
                secureZeroString(pStr);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!m->current(token)) return;
                    if (done) done(NO, error == "wrong_password" ? @"wrong_password" : @"handoff_failed",
                                   0, 0, 0, NO);
                });
            }
        });
    };

    auto onUpdatePrefs = ^(NSString *defaultMode, NSString *handedness, BOOL hidePattern) {
        std::string dm = defaultMode ? [defaultMode UTF8String] : "pin";
        std::string hd = handedness ? [handedness UTF8String] : "center";
        bool hp = hidePattern ? true : false;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            std::string req = "{\"cmd\":\"set_prefs\",\"defaultMode\":\"" +
                              json_detail::escape(dm) + "\",\"handedness\":\"" +
                              json_detail::escape(hd) + "\",\"hidePattern\":" +
                              (hp ? "true" : "false") + "}";
            std::string resp;
            daemonRpc(req, resp);
        });
    };

    auto onFetchStatus = ^(EldenUnlockStatusCallback done) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            std::string resp;
            if (!daemonRpc("{\"cmd\":\"status\"}", resp)) resp = "{}";
            NSString *ns = [NSString stringWithUTF8String:resp.c_str()] ?: @"{}";
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!m->retired && !m->completed && done) done(ns);
            });
        });
    };

    return EldenCreateUnlockRootView(
        initialJson, onVerifyPin, onVerifyPattern, onVerifyNative, onUpdatePrefs, onFetchStatus);
}

static void startUnlock(Invocation m) {
    // 0. Optional cold-boot dev auto-login fast path (only when autologin=1 boot-arg + autoLoginUser active)
    {
        std::string autoResp;
        for (int attempt = 0; attempt < 40 && !m->retired; ++attempt) {
            if (access(kDaemonSockPath, F_OK) == 0) break;
            usleep(100000);
        }
        if (m->retired) return;
        if (daemonRpc("{\"cmd\":\"try_boot_autologin\",\"uiEpoch\":" +
                      std::to_string(m->uiEpoch) + "}", autoResp)) {
            bool ok = false;
            std::string user;
            __block std::string pass;
            (void)json_detail::findJsonBool(autoResp, "ok", ok);
            (void)json_detail::findJsonString(autoResp, "username", user);
            (void)json_detail::findJsonString(autoResp, "password", pass);
            secureZeroString(autoResp);
            if (ok && !user.empty() && !pass.empty()) {
                __block bool accepted = false;
                dispatch_sync(dispatch_get_main_queue(), ^{
                    accepted = completeUnlock(m, user, pass, "boot_autologin", 0, nil);
                });
                if (accepted) return;
            }
            secureZeroString(pass);
        }
    }

    // 1. Notify daemon (arms audiomxd UID-0 spin guard & touch hook)
    if (m->retired) return;
    std::string acqResp;
    if (daemonRpc("{\"cmd\":\"touch_acquire\",\"uiEpoch\":" + std::to_string(m->uiEpoch) + "}", acqResp)) {
        bool ok = false;
        m->touchAcquired = json_detail::findJsonBool(acqResp, "ok", ok) && ok;
    }
    if (m->retired) {
        releaseTouchAsync(m);
        return;
    }

    // 2. Fetch status JSON (safe fallback to Touch QWERTY native password if daemon is down)
    std::string statusResp;
    if (!daemonRpc("{\"cmd\":\"status\"}", statusResp)) {
        statusResp = "{\"ok\":false,\"vaultPresent\":false,\"vaultCorrupt\":true,\"username\":\"erhai\",\"pinEnabled\":false,\"pinLength\":4,\"patternEnabled\":false,\"defaultMode\":\"pin\",\"handedness\":\"center\",\"hidePattern\":false,\"failCount\":0,\"cooldownRemaining\":0,\"triesUntilNextLock\":0,\"forceNativePassword\":true}";
        pluginLog("daemon status unreachable -> forcing native password fallback");
    }

    DisplayAlignState savedDisplay;
    {
        bool hasDisp = false;
        uint64_t rot = 0, sc = kDefaultScaleMilli;
        bool autoRot = true, locked = false;
        if (json_detail::findJsonBool(statusResp, "displayStatePresent", hasDisp) && hasDisp) {
            (void)json_detail::findJsonU64(statusResp, "displayRotationDeg", rot);
            (void)json_detail::findJsonU64(statusResp, "displayScaleMilli", sc);
            (void)json_detail::findJsonBool(statusResp, "autoRotateEnable", autoRot);
            (void)json_detail::findJsonBool(statusResp, "rotationLocked", locked);
            savedDisplay.hasSaved         = true;
            savedDisplay.rotationDeg      = normalizeDisplayRotationDeg(static_cast<int>(rot));
            savedDisplay.scaleMilli       = clampDisplayScaleMilli(static_cast<uint32_t>(sc));
            savedDisplay.autoRotateEnable = autoRot;
            savedDisplay.rotationLocked   = locked;
        }
    }
    NSString *initialJson = [NSString stringWithUTF8String:statusResp.c_str()] ?: @"{}";

    dispatch_async(dispatch_get_main_queue(), ^{
        if (m->retired) return;
        // Strictly align rotation & HiDPI ONLY on the built-in TB322FC panel (never mutate external DP monitors).
        CGDirectDisplayID panelDisp = findBuiltinPanelDisplayID();
        uint32_t liveDeg = (panelDisp != kCGNullDirectDisplay) ? readLiveDisplayRotationDeg(panelDisp) : 0u;
        uint32_t liveScaleMilli = (panelDisp != kCGNullDirectDisplay) ? readLiveEffectiveScaleMilli(panelDisp) : kDefaultScaleMilli;
        uint32_t targetDeg = computeLockscreenTargetRotation(savedDisplay, static_cast<int>(liveDeg));
        uint32_t targetScaleMilli = computeLockscreenTargetScaleMilli(savedDisplay, liveScaleMilli);

        if (savedDisplay.hasSaved && panelDisp != kCGNullDirectDisplay && CGDisplayIsBuiltin(panelDisp)) {
            if (targetDeg != liveDeg) {
                callSLSSetDisplayRotation(panelDisp, targetDeg);
            }
            uint32_t curScaleMilli = readLiveEffectiveScaleMilli(panelDisp);
            int32_t scaleDiff = static_cast<int32_t>(curScaleMilli) - static_cast<int32_t>(targetScaleMilli);
            if (targetScaleMilli >= 1000u && (scaleDiff > 25 || scaleDiff < -25)) {
                applyHiDPIScaleForSession(panelDisp, targetScaleMilli);
            }
        }

        if (m->retired) return;
        NSScreen *primaryScreen = selectPrimaryUnlockScreen();
        NSRect scrFrame = currentPrimaryUnlockFrame(primaryScreen);
        EldenUnlockWindow *win = [[EldenUnlockWindow alloc]
            initWithContentRect:scrFrame
                      styleMask:NSWindowStyleMaskBorderless
                        backing:NSBackingStoreBuffered
                          defer:NO];
        win.backgroundColor = [NSColor blackColor];
        win.opaque = YES;
        win.hasShadow = NO;
        win.releasedWhenClosed = NO;
        win.level = NSScreenSaverWindowLevel + 12;
        win.canBecomeVisibleWithoutLogin = YES;
        win.hidesOnDeactivate = NO;
        win.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                 NSWindowCollectionBehaviorStationary |
                                 NSWindowCollectionBehaviorFullScreenAuxiliary;

        NSView *rootView = createUnlockView(m, initialJson);
        rootView.frame = NSMakeRect(0, 0, scrFrame.size.width, scrFrame.size.height);
        rootView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        win.contentView = rootView;
        m->window = win;
        [win setFrame:scrFrame display:YES];
        logScreensSnapshot("UI SHOW INIT", primaryScreen);
        rebuildShieldWindowsOnMain(m, primaryScreen);

        observeUnlockWindow(m);

        // SecurityAgentHelper can move on-console after the window appears.
        for (int delay : {350, 900}) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                relayoutAllUnlockWindowsOnMain(m, "PostOnConsole", true);
            });
        }

        if (m->retired) return;
        [NSApp activateIgnoringOtherApps:YES];
        [win makeKeyAndOrderFront:nil];
        [win orderFrontRegardless];
        pluginLog("UI SHOWN ui=%llu target=%s actual=%s shields=%lu rot=%u effScale=%u",
                  (unsigned long long)m->uiEpoch,
                  [NSStringFromRect(scrFrame) UTF8String],
                  [NSStringFromRect(win.frame) UTF8String],
                  static_cast<unsigned long>(m->shieldWindows.count),
                  (panelDisp != kCGNullDirectDisplay) ? readLiveDisplayRotationDeg(panelDisp) : 0u,
                  (panelDisp != kCGNullDirectDisplay) ? readLiveEffectiveScaleMilli(panelDisp) : 0u);
        // A queued orderFront can outlive this mechanism. Check the actual touch
        // window before reporting readiness or hiding the native input keyboard.
        const uint64_t uiEpoch = m->uiEpoch;
        for (int delayMs : {0, 700, 1800}) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                EldenUnlockWindow *visibleWindow = m->window;
                if (m->retired || m->completed || !visibleWindow.isVisible || !visibleWindow.contentView) return;
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    std::string resp;
                    daemonRpc("{\"cmd\":\"ui_shown\",\"uiEpoch\":" + std::to_string(uiEpoch) + "}", resp);
                });
            });
        }
    });
}

static void retireInvocation(Invocation m) {
    if (!m) return;
    m->retired = true;
    releaseTouchAsync(m);
    dispatch_async(dispatch_get_main_queue(), ^{
        teardownUnlockWindow(m);
    });
}

static OSStatus eldenMechInvoke(AuthorizationMechanismRef inMechanism) {
    auto *mech = static_cast<EldenUnlockMechCtx *>(inMechanism);
    auto m = std::make_shared<UnlockInvocation>();
    m->callbacks = mech->callbacks;
    m->engine = mech->engine;
    retireInvocation(std::atomic_exchange(&mech->current, m));
    pluginLog("INVOKE mech=%s pid=%d ui=%llu", mech->mechId, getpid(), (unsigned long long)m->uiEpoch);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        startUnlock(m);
    });
    return noErr;
}

static OSStatus eldenMechDeactivate(AuthorizationMechanismRef inMechanism) {
    auto *mech = static_cast<EldenUnlockMechCtx *>(inMechanism);
    auto m = std::atomic_exchange(&mech->current, Invocation{});
    retireInvocation(m);
    const auto callbacks = mech->callbacks;
    const auto engine = mech->engine;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (m) pluginLog("DEACTIVATE ui=%llu", (unsigned long long)m->uiEpoch);
        callbacks->DidDeactivate(engine);
    });
    return noErr;
}

static OSStatus eldenMechDestroy(AuthorizationMechanismRef inMechanism) {
    auto *mech = static_cast<EldenUnlockMechCtx *>(inMechanism);
    retireInvocation(std::atomic_exchange(&mech->current, Invocation{}));
    delete mech;
    return noErr;
}

static OSStatus eldenMechCreate(AuthorizationPluginRef inPlugin,
                                AuthorizationEngineRef inEngine,
                                AuthorizationMechanismId mechanismId,
                                AuthorizationMechanismRef *outMechanism) {
    EldenUnlockMechCtx *m = new EldenUnlockMechCtx();
    m->callbacks = static_cast<EldenUnlockPluginCtx *>(inPlugin)->callbacks;
    m->engine = inEngine;
    strlcpy(m->mechId, mechanismId ? mechanismId : "", sizeof(m->mechId));
    *outMechanism = m;
    return errAuthorizationSuccess;
}

static OSStatus eldenPluginDestroy(AuthorizationPluginRef inPlugin) {
    delete static_cast<EldenUnlockPluginCtx *>(inPlugin);
    return errAuthorizationSuccess;
}

static AuthorizationPluginInterface gEldenPluginInterface = {
    kAuthorizationPluginInterfaceVersion,
    eldenPluginDestroy,
    eldenMechCreate,
    eldenMechInvoke,
    eldenMechDeactivate,
    eldenMechDestroy,
};

extern "C" OSStatus AuthorizationPluginCreate(
    const AuthorizationCallbacks *callbacks,
    AuthorizationPluginRef *outPlugin,
    const AuthorizationPluginInterface **outPluginInterface)
{
    EldenUnlockPluginCtx *p = new EldenUnlockPluginCtx();
    p->callbacks = callbacks;
    *outPlugin = p;
    *outPluginInterface = &gEldenPluginInterface;
    pluginLog("AuthorizationPluginCreate OK callbacksVer=%u", (unsigned)callbacks->version);
    return errAuthorizationSuccess;
}
