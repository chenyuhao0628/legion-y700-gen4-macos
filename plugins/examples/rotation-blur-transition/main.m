/* SPDX-License-Identifier: BSD-2-Clause-Patent */
// EldenCenter sample plugin: rotation-blur-transition
//
// Screen-rotation transition for Y700 (TB322FC / macOS 27.3): a full-screen
// strongly blurred mask (the old frame downscaled 1/8 and smoothed with three
// separable box-blur passes, ~100 px Gaussian sigma at native resolution) is
// shown when the display orientation changes, then scaled 1.0 -> 1.04 and
// faded out over 0.45 s while the real interface in the new orientation
// becomes visible.
//
// Ported from tools/EldenRotate/rotanim.m (PR #64) to an EldenCenter process
// plugin (Protocol v2 `extension` style, like plugins/examples/rotation-hud):
//   - talks to the EldenCenter Broker through ELDEN_BROKER_SOCK (hello + ui.card)
//   - exposes a "rotation blur transition" card with an enable toggle and preview
//   - default state: installed only if the user copies it to the Plugins folder
//     and approves/enables it in the plugin manager
//   - standalone debug runs are still possible (no broker env -> no card)
//
// v29 (plugin v1.2.0):
//   - blur: 1/8 downscale + 3-pass separable box blur (clamped edges) replaces
//     the blocky 1/32 stretch; the mask is smooth and much stronger
//   - snapshots always use the current CGDisplayBounds of the main display, so
//     the cached frame has the right orientation after a rotation
//   - the mask window is a fixed oversized CoverWindow (no setFrame on rotation,
//     no AppKit screen constraint) that fully covers both 1520x952 and
//     952x1520 screens; fixes the seam at the screen edges
//   - CGDisplayRotation watchdog runs at 60 Hz (was 20 Hz)
//
// v28 fixes from review:
//   - main-display changes re-resolve SCDisplay, invalidate pending snapshots,
//     drop the cached mask and re-layout the overlay for the new main display
//   - a completed non-rotation reconfiguration (resolution / refresh rate /
//     display arrangement) clears a precover mask immediately instead of
//     waiting for the 0.6 s timeout
//   - every screenshot request carries a sequence number; only the newest
//     request (and same main-display epoch) may publish a frame to the cache
//     or to an overlay, so a slow old capture cannot overwrite a newer frame
//
// v27 (kept): 20 Hz CGDisplayRotation watchdog (stopped while disabled or
// asleep) because sm8750-rotated emits no CG reconfiguration notifications on
// this device; cached old-orientation tiny bitmap refreshed once at startup,
// after each fade and when the foreground app changes (never while the mask
// is visible).
//
// The rotation itself is done by sm8750-rotated (MonitorPanel setOrientation).
//
// Standalone usage: rotation-blur-transition [-q] [--demo 3] [--red --demo 4]
//                            [--record 8 /tmp/a.mov] [--record-only 12 /tmp/a.mov]
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <errno.h>
#import <stdarg.h>
#import <string.h>
#import <stdlib.h>
#import <unistd.h>

static BOOL gVerbose = YES;
static double gDemo = 0.0;
static BOOL gRed = NO;
static NSString *gRecordPath = nil;
static double gRecordSeconds = 0.0;
static BOOL gRecordOnly = NO;
static FILE *gLogFile = NULL;

// Log to stderr and to ~/Library/Logs/EldenCenter/rotation-blur-transition.log
// (the host redirects a plugin's stderr to /dev/null, so a log file is the
// only way to inspect a deployed plugin's diagnostics).
static void logInit(void) {
    if (gLogFile) return;
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/EldenCenter"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingPathComponent:@"rotation-blur-transition.log"];
    gLogFile = fopen(path.fileSystemRepresentation, "a");
    if (gLogFile) setvbuf(gLogFile, NULL, _IOLBF, 0);
}

static void logmsg(const char *fmt, ...) {
    char buf[2048];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    fprintf(stderr, "%s\n", buf);
    fflush(stderr);
    if (gLogFile) {
        fprintf(gLogFile, "%s\n", buf);
        fflush(gLogFile);
    }
}

// CPU blur for the mask. The snapshot is downscaled to 1/8 per axis and then
// smoothed with three separable box-blur passes (edges clamped) on that small
// bitmap. Three box passes approximate a Gaussian with sigma ~= 12.5 px at
// 1/8 scale, i.e. ~100 px at the native 952x1520 resolution - far smoother
// and much stronger than the old 1/32 single-step stretch, without CoreImage
// or a GPU filter. Runs in well under a millisecond on the tiny bitmap.
static void boxBlur3(const uint8_t *src, uint8_t *dst, size_t w, size_t h, int radius) {
    size_t bytes = w * h * 4;
    uint8_t *a = malloc(bytes), *b = malloc(bytes);
    if (!a || !b) { free(a); free(b); memcpy(dst, src, bytes); return; }
    memcpy(a, src, bytes);
    int win = 2 * radius + 1;
    for (int pass = 0; pass < 3; pass++) {
        // horizontal: a -> b
        for (size_t y = 0; y < h; y++) {
            const uint8_t *row = a + y * w * 4;
            uint8_t *outRow = b + y * w * 4;
            for (int c = 0; c < 4; c++) {
                int sum = 0;
                for (int k = -radius; k <= radius; k++) {
                    int x = k < 0 ? 0 : (k >= (int)w ? (int)w - 1 : k);
                    sum += row[x * 4 + c];
                }
                for (size_t x = 0; x < w; x++) {
                    outRow[x * 4 + c] = (uint8_t)(sum / win);
                    int xr = (int)x + radius + 1; if (xr > (int)w - 1) xr = (int)w - 1;
                    int xl = (int)x - radius; if (xl < 0) xl = 0;
                    sum += row[xr * 4 + c] - row[xl * 4 + c];
                }
            }
        }
        // vertical: b -> a
        for (size_t x = 0; x < w; x++) {
            for (int c = 0; c < 4; c++) {
                int sum = 0;
                for (int k = -radius; k <= radius; k++) {
                    int y = k < 0 ? 0 : (k >= (int)h ? (int)h - 1 : k);
                    sum += b[(y * w + x) * 4 + c];
                }
                for (size_t y = 0; y < h; y++) {
                    a[(y * w + x) * 4 + c] = (uint8_t)(sum / win);
                    int yr = (int)y + radius + 1; if (yr > (int)h - 1) yr = (int)h - 1;
                    int yl = (int)y - radius; if (yl < 0) yl = 0;
                    sum += b[(yr * w + x) * 4 + c] - b[(yl * w + x) * 4 + c];
                }
            }
        }
    }
    memcpy(dst, a, bytes);
    free(a); free(b);
}

static void releasePixelData(void *info, const void *data, size_t size) {
    (void)info; (void)size;
    free((void *)data);
}

static CGImageRef createTinyImage(CGImageRef src, size_t sw, size_t sh) {
    size_t tw = sw / 8, th = sh / 8;
    if (tw < 16) tw = 16;
    if (th < 16) th = 16;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, tw, th, 8, tw * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGImageRef out = NULL;
    if (ctx) {
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        CGContextDrawImage(ctx, CGRectMake(0, 0, tw, th), src);
        CGImageRef scaled = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
        if (scaled) {
            CFDataRef data = CGDataProviderCopyData(CGImageGetDataProvider(scaled));
            CGImageRelease(scaled);
            if (data) {
                size_t bytes = tw * th * 4;
                uint8_t *blur = malloc(bytes);
                if (blur && (size_t)CFDataGetLength(data) >= bytes) {
                    boxBlur3(CFDataGetBytePtr(data), blur, tw, th, 12); // ~100 px sigma at native size
                    CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, blur, bytes, releasePixelData);
                    if (prov) {
                        out = CGImageCreate(tw, th, 8, 32, tw * 4, cs,
                                            (CGBitmapInfo)kCGImageAlphaNoneSkipLast,
                                            prov, NULL, false, kCGRenderingIntentDefault);
                        CGDataProviderRelease(prov);
                    } else {
                        free(blur);
                    }
                } else {
                    free(blur);
                }
                CFRelease(data);
            }
        }
    }
    CGColorSpaceRelease(cs);
    return out;
}

// ---- ScreenCaptureKit recording (debug-only, requires macOS 15+) ----
@interface Recorder : NSObject <SCRecordingOutputDelegate, SCStreamDelegate>
@property (nonatomic, strong) SCStream *stream;
@property (nonatomic, strong) SCRecordingOutput *recording;
@property (nonatomic) BOOL finished;      // recordingOutputDidFinishRecording 已回调（影片已就绪）
@property (nonatomic) BOOL failed;        // 录制/收尾任一环节失败
@property (nonatomic) BOOL exited;
@end

@implementation Recorder

- (void)finishAndExit {
    @synchronized (self) {
        if (self.exited) return;
        self.exited = YES;
    }
    logmsg("record: exit (%s)", self.failed ? "failure" : "ok");
    int code = self.failed ? 1 : 0;
    exit(code);
}

- (void)start {
    [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *content, NSError *error) {
        if (error || content.displays.count == 0) {
            logmsg("record: shareableContent error: %s", error ? error.localizedDescription.UTF8String : "no display");
            exit(1);
        }
        SCDisplay *display = content.displays.firstObject;
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
        SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
        cfg.width = (size_t)CGDisplayPixelsWide(CGMainDisplayID());
        cfg.height = (size_t)CGDisplayPixelsHigh(CGMainDisplayID());
        cfg.minimumFrameInterval = CMTimeMake(1, 60);
        cfg.pixelFormat = kCVPixelFormatType_32BGRA;
        cfg.queueDepth = 8;
        cfg.showsCursor = NO;
        SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:self];
        SCRecordingOutputConfiguration *rc = [[SCRecordingOutputConfiguration alloc] init];
        rc.outputURL = [NSURL fileURLWithPath:gRecordPath];
        rc.videoCodecType = AVVideoCodecTypeH264;
        rc.outputFileType = AVFileTypeQuickTimeMovie;
        SCRecordingOutput *ro = [[SCRecordingOutput alloc] initWithConfiguration:rc delegate:self];
        NSError *err = nil;
        if (![stream addRecordingOutput:ro error:&err]) {
            logmsg("record: addRecordingOutput error: %s", err ? err.localizedDescription.UTF8String : "?");
            exit(1);
        }
        self.stream = stream;
        self.recording = ro;
        logmsg("record: configured %zux%zu @60fps -> %s", cfg.width, cfg.height, gRecordPath.UTF8String);
        [stream startCaptureWithCompletionHandler:^(NSError *startError) {
            if (startError) {
                logmsg("record: startCapture error: %s", startError.localizedDescription.UTF8String);
                exit(1);
            }
            logmsg("record: started, %.1fs", gRecordSeconds);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(gRecordSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [stream stopCaptureWithCompletionHandler:^(NSError *stopError) {
                    logmsg("record: stopCapture done (err=%s)", stopError ? stopError.localizedDescription.UTF8String : "none");
                    if (stopError) self.failed = YES;
                    // Wait for recordingOutputDidFinishRecording before exiting; a 15 s timeout is a failure.
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        if (!self.finished) {
                            logmsg("record: finalize timeout - movie may be incomplete");
                            self.failed = YES;
                            [self finishAndExit];
                        }
                    });
                }];
            });
        }];
    }];
}

- (void)recordingOutputDidStartRecording:(SCRecordingOutput *)recordingOutput {
    logmsg("record: didStartRecording");
}

- (void)recordingOutputDidFinishRecording:(SCRecordingOutput *)recordingOutput {
    logmsg("record: didFinishRecording");
    self.finished = YES;
    [self finishAndExit];
}

- (void)recordingOutput:(SCRecordingOutput *)recordingOutput didFailWithError:(NSError *)error {
    logmsg("record: didFailWithError: %s", error ? error.localizedDescription.UTF8String : "?");
    self.failed = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self finishAndExit]; });
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    logmsg("record: stream didStopWithError: %s", error ? error.localizedDescription.UTF8String : "?");
    if (error) {
        self.failed = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self finishAndExit]; });
    }
}

@end

// ---- EldenCenter Broker client (injected ELDEN_BROKER_SOCK / ELDEN_PLUGIN_ID / ELDEN_PLUGIN_TOKEN) ----
@interface EldenBroker : NSObject
@property (nonatomic, copy) void (^onAction)(NSString *reqId, NSString *actionId, id value);
@property (nonatomic) BOOL connected;
- (instancetype)initWithEnvironment;
- (void)sendMethod:(NSString *)method params:(NSDictionary *)params;
@end

@implementation EldenBroker {
    int _fd;
    NSMutableData *_inbuf;
    dispatch_source_t _readSrc;
}

- (instancetype)initWithEnvironment {
    NSDictionary *env = NSProcessInfo.processInfo.environment;
    NSString *path = env[@"ELDEN_BROKER_SOCK"];
    NSString *pluginId = env[@"ELDEN_PLUGIN_ID"];
    NSString *token = env[@"ELDEN_PLUGIN_TOKEN"];
    if (path.length == 0 || pluginId.length == 0 || token.length == 0) {
        return nil;
    }
    int s = socket(AF_UNIX, SOCK_STREAM, 0);
    if (s < 0) return nil;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, path.fileSystemRepresentation, sizeof(addr.sun_path) - 1);
    if (connect(s, (const struct sockaddr *)&addr, (socklen_t)sizeof(addr)) != 0) {
        logmsg("broker: connect failed: %s", strerror(errno));
        close(s);
        return nil;
    }
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, (socklen_t)sizeof(one));
    if ((self = [super init])) {
        _fd = s;
        _inbuf = [NSMutableData data];
        _connected = YES;
        [self sendRaw:@{@"id": @"hello", @"method": @"hello",
                        @"params": @{@"plugin_id": pluginId, @"token": token}}];
        [self startReading];
    }
    return self;
}

- (void)sendRaw:(NSDictionary *)obj {
    if (!self.connected) return;
    NSError *err = nil;
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:&err];
    if (!d) { logmsg("broker: JSON encode failed"); return; }
    NSMutableData *m = [d mutableCopy];
    [m appendBytes:"\n" length:1];
    const uint8_t *p = m.bytes;
    size_t left = m.length;
    while (left > 0) {
        ssize_t n = write(_fd, p, left);
        if (n <= 0) { self.connected = NO; break; }
        p += n;
        left -= (size_t)n;
    }
}

- (void)sendMethod:(NSString *)method params:(NSDictionary *)params {
    [self sendRaw:@{@"id": [[NSUUID UUID] UUIDString], @"method": method, @"params": params ?: @{}}];
}

- (void)startReading {
    _readSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)_fd, 0, dispatch_get_main_queue());
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_readSrc, ^{
        EldenBroker *s = weakSelf;
        if (!s) return;
        uint8_t tmp[4096];
        ssize_t n = read(s->_fd, tmp, sizeof(tmp));
        if (n <= 0) {
            logmsg("broker: disconnected by host");
            s.connected = NO;
            exit(0);
        }
        [s->_inbuf appendBytes:tmp length:(NSUInteger)n];
        NSData *nlData = [NSData dataWithBytes:"\n" length:1];
        while (YES) {
            NSRange nl = [s->_inbuf rangeOfData:nlData options:0 range:NSMakeRange(0, s->_inbuf.length)];
            if (nl.location == NSNotFound) break;
            NSData *line = [s->_inbuf subdataWithRange:NSMakeRange(0, nl.location)];
            [s->_inbuf replaceBytesInRange:NSMakeRange(0, nl.location + 1) withBytes:NULL length:0];
            if (line.length == 0) continue;
            id obj = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
            if (![obj isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *msg = obj;
            NSString *event = msg[@"event"];
            if ([event isKindOfClass:[NSString class]] && [event isEqualToString:@"ui.action"]) {
                NSDictionary *p = [msg[@"params"] isKindOfClass:[NSDictionary class]] ? msg[@"params"] : @{};
                NSString *reqId = [msg[@"id"] isKindOfClass:[NSString class]] ? msg[@"id"] : @"";
                NSString *actionId = [p[@"action_id"] isKindOfClass:[NSString class]] ? p[@"action_id"] : @"";
                if (reqId.length) [s sendRaw:@{@"id": reqId, @"ok": @YES}];
                if (s.onAction) s.onAction(reqId, actionId, p[@"value"]);
            }
        }
    });
    dispatch_resume(_readSrc);
}

@end

// ---- rotation transition animation (event-driven + 20 Hz watchdog) ----
// 遮罩窗口需要比屏幕大一圈并覆盖到屏幕之外。AppKit 默认的窗口约束
// (-constrainFrameRect:toScreen:) 会把越界的窗口拉回屏幕范围内，结果窗口边缘
// 正好落在屏幕边上（或只差 1px），屏幕边缘就会露出一圈清晰画面。重写为不约束。
@interface CoverWindow : NSWindow
@end
@implementation CoverWindow
- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen *)screen {
    (void)screen;
    return frameRect;
}
@end

@interface RotAnimator : NSObject
@property (nonatomic) int lastRot;
@property (nonatomic, strong) NSWindow *win;
@property (nonatomic, strong) CALayer *baseLayer;
@property (nonatomic, strong) Recorder *recorder;
@property (nonatomic) BOOL animating;       // 0.45 s fade-out is running
@property (nonatomic) BOOL precoverActive;  // static blurred cover shown before the new orientation arrives
@property (nonatomic) CGImageRef lastTiny;  // +1; last blurred mask bitmap (tiny, CPU-downscaled), fallback for the fade
@property (nonatomic) NSUInteger generation; // invalidates pending hide blocks when a new event supersedes them
@property (nonatomic, strong) SCDisplay *captureDisplay; // resolved for the current main display; nil until ready
@property (nonatomic, strong) NSTimer *watchdog; // 20 Hz CGDisplayRotation watchdog; stopped while disabled/asleep
@property (nonatomic) NSUInteger captureSeq;  // newest screenshot request; older completions must not publish
@property (nonatomic) NSUInteger captureEpoch; // bumped when the main display changes; invalidates in-flight work
@property (nonatomic) CGDirectDisplayID captureMainDisplayID;
@property (nonatomic) BOOL enabled;
@property (nonatomic) BOOL asleep;
@property (nonatomic, strong) EldenBroker *broker;
- (void)start;
- (void)precoverForRotation;
- (void)rotationDidChangeIfNeeded;
- (void)displayConfigurationDidEnd;
- (void)startWatchdog;
- (void)stopWatchdog;
- (void)refreshTinyCache;
- (void)setTransitionEnabled:(BOOL)enabled;
- (void)pushCard;
@end

static void displayReconfigCallback(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *userInfo) {
    (void)display;
    RotAnimator *anim = (__bridge RotAnimator *)userInfo;
    void (^handle)(void) = ^{
        if (!anim.enabled) return;
        if (flags & kCGDisplayBeginConfigurationFlag) {
            if (gVerbose) logmsg("reconfig: begin flags=0x%x rot=%d mainThread=%d", (unsigned)flags,
                                 (int)llround(CGDisplayRotation(CGMainDisplayID())), (int)[NSThread isMainThread]);
            [anim precoverForRotation];
        } else {
            if (gVerbose) logmsg("reconfig: end flags=0x%x rot=%d", (unsigned)flags,
                                 (int)llround(CGDisplayRotation(CGMainDisplayID())));
            [anim displayConfigurationDidEnd];
        }
    };
    if ([NSThread isMainThread]) handle();
    else dispatch_async(dispatch_get_main_queue(), handle);
}

@implementation RotAnimator

- (instancetype)init {
    if ((self = [super init])) {
        _lastRot = (int)llround(CGDisplayRotation(CGMainDisplayID()));
        _captureMainDisplayID = CGMainDisplayID();
        _win = nil;
        _animating = NO;
        _precoverActive = NO;
        _lastTiny = NULL;
        _generation = 0;
        _captureSeq = 0;
        _captureEpoch = 0;
        _enabled = NO;
        _asleep = NO;
    }
    return self;
}

- (void)dealloc {
    [_watchdog invalidate];
    if (_lastTiny) CGImageRelease(_lastTiny);
}

- (void)storeLastTiny:(CGImageRef)tiny {
    if (_lastTiny) CGImageRelease(_lastTiny);
    _lastTiny = tiny;
}

- (void)clearLastTiny {
    if (_lastTiny) { CGImageRelease(_lastTiny); _lastTiny = NULL; }
}

- (void)start {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    if (gRecordOnly) {
        self.recorder = [[Recorder alloc] init];
        [self.recorder start];
        logmsg("start: record-only mode");
        [[NSRunLoop mainRunLoop] run];
        return;
    }
    [self buildWindow];
    self.captureMainDisplayID = CGMainDisplayID();
    self.lastRot = (int)llround(CGDisplayRotation(self.captureMainDisplayID));
    self.enabled = YES;
    [self prepareCapture];
    CGDisplayRegisterReconfigurationCallback(displayReconfigCallback, (__bridge void *)self);
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(screenParametersChanged:)
                                                 name:NSApplicationDidChangeScreenParametersNotification
                                               object:nil];
    NSNotificationCenter *wsc = [[NSWorkspace sharedWorkspace] notificationCenter];
    [wsc addObserver:self selector:@selector(workspaceWillSleep:) name:NSWorkspaceWillSleepNotification object:nil];
    [wsc addObserver:self selector:@selector(screensDidSleep:) name:NSWorkspaceScreensDidSleepNotification object:nil];
    [wsc addObserver:self selector:@selector(workspaceDidWake:) name:NSWorkspaceDidWakeNotification object:nil];
    [wsc addObserver:self selector:@selector(screensDidWake:) name:NSWorkspaceScreensDidWakeNotification object:nil];
    [wsc addObserver:self selector:@selector(appDidActivate:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
    self.broker = [[EldenBroker alloc] initWithEnvironment];
    if (self.broker) {
        __weak typeof(self) weakSelf = self;
        self.broker.onAction = ^(NSString *reqId, NSString *actionId, id value) {
            RotAnimator *s = weakSelf;
            if (!s) return;
            if ([actionId isEqualToString:@"transition_enabled"]) {
                BOOL on = [value isKindOfClass:[NSNumber class]] ? [value boolValue] : !s.enabled;
                [s setTransitionEnabled:on];
            } else if ([actionId isEqualToString:@"preview_transition"]) {
                [s previewTransition];
            }
        };
        [self pushCard];
        logmsg("plugin: broker connected (%s)", NSProcessInfo.processInfo.environment[@"ELDEN_PLUGIN_ID"].UTF8String ?: "?");
    } else {
        logmsg("plugin: standalone mode (no broker environment)");
    }
    if (gDemo > 0.0) {
        // One-shot debug timer only (never armed in the normal resident path).
        [NSTimer scheduledTimerWithTimeInterval:0.6 target:self selector:@selector(demoFire:) userInfo:nil repeats:NO];
    }
    if (gRecordPath) {
        self.recorder = [[Recorder alloc] init];
        [self.recorder start];
    }
    [self startWatchdog];
    logmsg("start: plugins rotation transition (60Hz watchdog) run loop (rot=%d)", self.lastRot);
    [[NSRunLoop mainRunLoop] run];
    logmsg("start: run loop returned");
}

- (void)pushCard {
    if (!self.broker) return;
    [self.broker sendMethod:@"ui.card.set" params:@{
        @"title": @"旋转模糊过渡",
        @"symbol": @"rotate.right",
        @"placement": @"plugins_page",
        @"items": @[
            @{@"kind": @"metric", @"symbol": @"speedometer", @"title": @"状态",
              @"value": (self.enabled ? @"已启用" : @"已停用"), @"tone": @"blue"},
            @{@"kind": @"toggle", @"id": @"transition_enabled", @"symbol": @"sparkles.rectangle.stack",
              @"title": @"启用旋转模糊过渡",
              @"subtitle": @"方向切换时显示 0.45s 全屏模糊遮罩（ScreenCaptureKit 单帧截图）",
              @"bool_value": @(self.enabled)},
            @{@"kind": @"button", @"id": @"preview_transition", @"symbol": @"eye",
              @"title": @"预览过渡动画", @"button_title": @"预览"},
        ],
    }];
}

- (void)setTransitionEnabled:(BOOL)enabled {
    if (_enabled == enabled) { [self pushCard]; return; }
    _enabled = enabled;
    if (!enabled) {
        [self stopWatchdog];
        self.generation++;
        self.precoverActive = NO;
        self.animating = NO;
        [self.win orderOut:nil];
        [self clearLastTiny];
        logmsg("plugin: transition disabled");
    } else {
        self.lastRot = (int)llround(CGDisplayRotation(CGMainDisplayID()));
        [self checkMainDisplayChange];
        [self prepareCapture];
        [self refreshTinyCache];
        if (!self.asleep) [self startWatchdog];
        logmsg("plugin: transition enabled (rot=%d)", self.lastRot);
    }
    [self pushCard];
}

- (void)previewTransition {
    if (!self.enabled || self.animating || self.precoverActive) return;
    if (self.lastTiny) {
        CGImageRef t = (CGImageRef)CFRetain(self.lastTiny);
        [self startFadeWithTiny:t old:self.lastRot now:self.lastRot];
        return;
    }
    [self animateFrom:self.lastRot + 90 to:self.lastRot];
}

- (NSRect)mainScreenFrame {
    // 屏幕旋转完成的瞬间 NSScreen.frame 可能还没更新（要到下一轮 runloop / 通知），
    // 而 CGDisplayRotation / CGDisplayBounds 已经反映新方向。若此时仍用旧的
    // NSScreen 尺寸去设置遮罩窗口，0→270（横→竖）时窗口只有新屏的一部分，
    // 未覆盖的区域露出下面的新界面，形成一条笔直的「切割线」。
    // 主屏在屏幕坐标系里的原点固定为 (0,0)，尺寸直接取 CGDisplayBounds。
    CGDirectDisplayID mid = CGMainDisplayID();
    CGRect cb = CGDisplayBounds(mid);
    if (cb.size.width > 0 && cb.size.height > 0) {
        for (NSScreen *s in [NSScreen screens]) {
            NSNumber *num = s.deviceDescription[@"NSScreenNumber"];
            if (num && (CGDirectDisplayID)[num unsignedIntValue] == mid &&
                s.frame.size.width == cb.size.width && s.frame.size.height == cb.size.height)
                return s.frame;
        }
        return NSMakeRect(0, 0, cb.size.width, cb.size.height);
    }
    for (NSScreen *s in [NSScreen screens]) {
        NSNumber *num = s.deviceDescription[@"NSScreenNumber"];
        if (num && (CGDirectDisplayID)[num unsignedIntValue] == mid) return s.frame;
    }
    NSScreen *m = [NSScreen mainScreen];
    return m ? m.frame : NSMakeRect(0, 0, 1280, 720);
}

- (void)resetOverlayForDisplayChange {
    self.generation++;
    self.precoverActive = NO;
    self.animating = NO;
    [self.win orderOut:nil];
    [self.baseLayer removeAllAnimations];
    self.baseLayer.opacity = 0.0f;
    self.baseLayer.contents = nil;
    self.baseLayer.transform = CATransform3DIdentity;
}

// Re-bind ScreenCaptureKit and the overlay window when the system main display
// changes. Every in-flight snapshot is invalidated (captureSeq/captureEpoch),
// the cached frame from the old display is dropped and a new SCDisplay is
// resolved for the new main display.
- (void)checkMainDisplayChange {
    CGDirectDisplayID mid = CGMainDisplayID();
    if (mid == self.captureMainDisplayID) return;
    logmsg("display: main changed %u -> %u", (unsigned)self.captureMainDisplayID, (unsigned)mid);
    self.captureMainDisplayID = mid;
    self.captureDisplay = nil;
    self.captureEpoch++;
    self.captureSeq++;
    [self clearLastTiny];
    [self resetOverlayForDisplayChange];
    self.lastRot = (int)llround(CGDisplayRotation(mid));
    if (self.enabled) [self prepareCapture];
}

- (void)screenParametersChanged:(NSNotification *)note {
    (void)note;
    if (!self.enabled) return;
    [self checkMainDisplayChange];
    int rot = (int)llround(CGDisplayRotation(CGMainDisplayID()));
    if (rot != self.lastRot) { [self rotationDidChangeIfNeeded]; return; }
    if (self.precoverActive && !self.animating) {
        self.generation++;
        self.precoverActive = NO;
        [self.win orderOut:nil];
        logmsg("reconfig: non-rotation change; precover cleared");
    }
    if (!self.animating) [self refreshTinyCache];
}

// Completed reconfiguration callback (flags without kCGDisplayBeginConfigurationFlag).
- (void)displayConfigurationDidEnd {
    if (!self.enabled) return;
    [self checkMainDisplayChange];
    int rot = (int)llround(CGDisplayRotation(CGMainDisplayID()));
    if (rot != self.lastRot) { [self rotationDidChangeIfNeeded]; return; }
    if (self.precoverActive && !self.animating) {
        self.generation++;
        self.precoverActive = NO;
        [self.win orderOut:nil];
        logmsg("reconfig: non-rotation change; precover cleared");
    }
    if (!self.animating) [self refreshTinyCache];
}

// Resolve the SCDisplay for the current main display for SCScreenshotManager.
// Only retried (every 5 s) when ScreenCaptureKit reports an error / the main
// display is not in the list (e.g. before Screen Recording is granted). An
// epoch guard makes results from a previous main display unusable.
- (void)prepareCapture {
    if (!self.enabled) return;
    NSUInteger epoch = self.captureEpoch;
    CGDirectDisplayID wantID = self.captureMainDisplayID;
    __weak typeof(self) weakSelf = self;
    [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *content, NSError *error) {
        SCDisplay *d = nil;
        if (!error) {
            for (SCDisplay *x in content.displays) {
                if (x.displayID == wantID) { d = x; break; }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            RotAnimator *s = weakSelf;
            if (!s || !s.enabled) return;
            if (epoch != s.captureEpoch) return;   // a newer prepareCapture already covers the new main display
            if (CGMainDisplayID() != wantID) { [s checkMainDisplayChange]; return; }
            if (d) {
                s.captureDisplay = d;
                logmsg("capture: ready display=%u %ux%u", (unsigned)d.displayID, (unsigned)d.width, (unsigned)d.height);
                [s refreshTinyCache];
                return;
            }
            logmsg("capture: shareableContent error: %s (retry in 5s)", error ? error.localizedDescription.UTF8String : "main display not found");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                RotAnimator *s2 = weakSelf;
                if (!s2 || !s2.enabled || s2.captureEpoch != epoch) return;
                [s2 prepareCapture];
            });
        });
    }];
}

// One-image snapshot via SCScreenshotManager. The completion always runs on the
// main queue. img is a +1 CGImageRef (caller releases) or NULL. `current` is
// YES only when this request is still the newest one and the main display has
// not changed; stale completions are dropped here and must not publish a frame.
- (NSUInteger)requestSnapshotWithCompletion:(void (^)(CGImageRef img, BOOL current))completion {
    NSUInteger seq = ++self.captureSeq;
    NSUInteger epoch = self.captureEpoch;
    SCDisplay *d = self.captureDisplay;
    if (!d) { logmsg("snapshot: capture display not ready"); completion(NULL, NO); return seq; }
    CGDirectDisplayID wantID = self.captureMainDisplayID;
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:d excludingWindows:@[]];
    SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
    // SCDisplay 的 width/height 是 resolve 那一刻的值，屏幕旋转后同一个
    // SCDisplay 对象不会更新；继续用旧值截图会让新方向截出的位图尺寸与
    // 实际屏幕方向相反（例如竖屏截成 1520x952 横图），下一次旋转时就把
    // 变形的旧帧铺到遮罩上。始终按当前主屏的 CGDisplayBounds 取宽高。
    CGRect curBounds = CGDisplayBounds(wantID);
    cfg.width = (size_t)curBounds.size.width;
    cfg.height = (size_t)curBounds.size.height;
    cfg.pixelFormat = kCVPixelFormatType_32BGRA;
    cfg.showsCursor = NO;
    __weak typeof(self) weakSelf = self;
    [SCScreenshotManager captureImageWithFilter:filter configuration:cfg
                              completionHandler:^(CGImageRef image, NSError *err) {
        if (err || !image) {
            NSError *e = err;
            dispatch_async(dispatch_get_main_queue(), ^{
                logmsg("snapshot: error %s", e ? e.localizedDescription.UTF8String : "no image");
                completion(NULL, NO);
            });
            return;
        }
        CGImageRef retained = CGImageRetain(image);
        dispatch_async(dispatch_get_main_queue(), ^{
            RotAnimator *s = weakSelf;
            BOOL current = s && seq == s.captureSeq && epoch == s.captureEpoch && CGMainDisplayID() == wantID;
            if (!current) {
                CGImageRelease(retained);
                completion(NULL, NO);
                return;
            }
            completion(retained, YES);
        });
    }];
    return seq;
}

// ---- rotation watchdog + cached old-frame mask -------------------------------

- (void)startWatchdog {
    if (!self.enabled || self.asleep) return;
    if (self.watchdog) return;
    self.watchdog = [NSTimer scheduledTimerWithTimeInterval:0.016 target:self selector:@selector(watchdogTick:) userInfo:nil repeats:YES];
    self.watchdog.tolerance = 0.01;
}

- (void)stopWatchdog {
    [self.watchdog invalidate];
    self.watchdog = nil;
}

- (void)watchdogTick:(NSTimer *)t {
    if (!self.enabled) return;
    [self checkMainDisplayChange];
    [self rotationDidChangeIfNeeded];
}

- (void)onMain:(dispatch_block_t)block {
    if ([NSThread isMainThread]) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

- (void)workspaceWillSleep:(NSNotification *)n { self.asleep = YES; [self stopWatchdog]; }
- (void)screensDidSleep:(NSNotification *)n { self.asleep = YES; [self stopWatchdog]; }
- (void)workspaceDidWake:(NSNotification *)n {
    self.asleep = NO;
    if (!self.enabled) return;
    [self startWatchdog];
    [self rotationDidChangeIfNeeded];
    [self refreshTinyCache];
}
- (void)screensDidWake:(NSNotification *)n {
    self.asleep = NO;
    if (!self.enabled) return;
    [self startWatchdog];
    [self rotationDidChangeIfNeeded];
    [self refreshTinyCache];
}
- (void)appDidActivate:(NSNotification *)n { if (self.enabled) [self refreshTinyCache]; }

// Refresh the cached blurred old-frame (1/32 tiny bitmap) with one screenshot.
// Only the newest request may publish; an older completion is dropped.
- (void)refreshTinyCache {
    if (!self.enabled) return;
    if (!self.captureDisplay) return;
    if (self.precoverActive || self.animating) return;
    __weak typeof(self) weakSelf = self;
    [self requestSnapshotWithCompletion:^(CGImageRef img, BOOL current) {
        RotAnimator *s = weakSelf;
        if (!s) { if (img) CGImageRelease(img); return; }
        if (!current || !img) { if (img) CGImageRelease(img); return; }
        if (!s.enabled || s.precoverActive || s.animating) { CGImageRelease(img); return; }
        size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
        CGImageRef tiny = createTinyImage(img, w, h);
        CGImageRelease(img);
        if (!tiny) return;
        [s storeLastTiny:tiny];
        if (gVerbose) logmsg("cache: seeded %zux%zu", w, h);
    }];
}

// Pre-create the full-screen overlay window and its single mask layer (once); hidden normally.
- (void)buildWindow {
    NSRect frame = [self mainScreenFrame];
    // 固定超大窗口（以后方向切换不再 setFrame / 改图层 bounds）。
    // 关键：主屏旋转时 CG 屏幕坐标系的高度会变（1520x952 <-> 952x1520），但窗口在
    // WindowServer 里的 CG 位置保持不变。所以要让窗口在 y 方向延伸得足够长
    // （NS y 从 -800 到 1800，经 CG 换算后覆盖 CG y -848..1752），同时横屏(高 952)
    // 与竖屏(高 1520)的屏幕都完整落在窗口内部、远离窗口边界，
    // 屏幕边缘就不会露出一圈清晰画面（“切割线”）。
    const CGFloat ov = 200.0;
    const CGFloat ovBottom = 800.0;
    CGFloat sideW = MAX(frame.size.width, frame.size.height) + 2 * ov;   // 1920
    CGFloat sideH = 2600.0;
    NSWindow *win = [[CoverWindow alloc] initWithContentRect:NSMakeRect(-ov, -ovBottom, sideW, sideH)
                                                styleMask:NSWindowStyleMaskBorderless
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    win.level = CGWindowLevelForKey(kCGMaximumWindowLevelKey);
    win.ignoresMouseEvents = YES;
    win.opaque = NO;
    win.backgroundColor = [NSColor clearColor];
    win.hasShadow = NO;
    win.releasedWhenClosed = NO;
    win.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary;
    NSView *view = win.contentView;
    view.wantsLayer = YES;
    CALayer *rootLayer = view.layer;
    rootLayer.backgroundColor = [NSColor clearColor].CGColor;

    CALayer *base = [CALayer layer];
    base.anchorPoint = CGPointMake(0.5, 0.5);
    base.bounds = CGRectMake(0, 0, sideW, sideH);
    base.position = CGPointMake(sideW / 2.0, sideH / 2.0);
    base.contentsGravity = kCAGravityResizeAspectFill;
    base.transform = CATransform3DIdentity;
    base.opacity = 0.0f;
    base.backgroundColor = [NSColor clearColor].CGColor;
    [rootLayer addSublayer:base];

    [win orderOut:nil];
    self.baseLayer = base;
    self.win = win;
    logmsg("window: prebuilt %ld fixedCover=%.0fx%.0f@%.0f,%.0f", (long)win.windowNumber, (double)sideW, (double)sideH, -ov, -ovBottom);
}

// Show the tiny bitmap stretched across the main screen (strong blur look), static.
- (void)showMaskWithTiny:(CGImageRef)tiny {
    // 窗口与图层是固定尺寸的超大窗口（见 buildWindow），这里不再改 frame/bounds/position。
    // 仅更新内容并显形；任何方向下窗口都完整盖住主屏。
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self.baseLayer removeAllAnimations];
    self.baseLayer.transform = CATransform3DIdentity;
    self.baseLayer.opacity = 1.0f;
    // 保持长宽比铺满（方形窗口下总是填满）；旧帧与新方向比例不同时裁剪而非拉伸。
    self.baseLayer.contentsGravity = kCAGravityResizeAspectFill;
    self.baseLayer.backgroundColor = [NSColor clearColor].CGColor;
    self.baseLayer.contents = (__bridge id)tiny;
    [CATransaction commit];
    [self.win orderFrontRegardless];
    [CATransaction flush];
    if (gVerbose) {
        NSRect wf = self.win.frame;
        CGRect cb = CGDisplayBounds(CGMainDisplayID());
        logmsg("mask: win=%.0fx%.0f@%.0f,%.0f cg=%.0fx%.0f tiny=%zux%zu cover=%.0fx%.0f",
               (double)wf.size.width, (double)wf.size.height, (double)wf.origin.x, (double)wf.origin.y,
               (double)cb.size.width, (double)cb.size.height,
               CGImageGetWidth(tiny), CGImageGetHeight(tiny),
               (double)self.baseLayer.bounds.size.width, (double)self.baseLayer.bounds.size.height);
    }
}

// Display reconfiguration is starting (old orientation still current): show the
// cached old frame or request one snapshot of the old frame, and arm a short
// timeout in case the new configuration never reports a rotation change.
- (void)precoverForRotation {
    if (!self.enabled) return;
    [self checkMainDisplayChange];
    if (self.animating || self.precoverActive) return;
    int rot = (int)llround(CGDisplayRotation(CGMainDisplayID()));
    if (rot != self.lastRot) { [self rotationDidChangeIfNeeded]; return; }
    NSUInteger gen = ++self.generation;
    if (self.lastTiny) {
        [self showMaskWithTiny:self.lastTiny];
        self.precoverActive = YES;
        self.animating = NO;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            RotAnimator *s2 = weakSelf;
            if (!s2 || s2.generation != gen || !s2.precoverActive || s2.animating) return;
            s2.precoverActive = NO;
            [s2.win orderOut:nil];
            if (gVerbose) logmsg("precover timeout, hidden");
        });
        if (gVerbose) logmsg("precover(cached) rot=%d", rot);
        return;
    }
    __weak typeof(self) weakSelf = self;
    [self requestSnapshotWithCompletion:^(CGImageRef img, BOOL current) {
        RotAnimator *s = weakSelf;
        if (!s) { if (img) CGImageRelease(img); return; }
        if (!current || !img) { if (img) CGImageRelease(img); return; }
        if (s.generation != gen) { CGImageRelease(img); return; }
        if (!s.enabled || s.animating || s.precoverActive) { CGImageRelease(img); return; }
        size_t sw = CGImageGetWidth(img), sh = CGImageGetHeight(img);
        CGImageRef tiny = createTinyImage(img, sw, sh);
        CGImageRelease(img);
        if (!tiny) { logmsg("precover: downscale failed"); return; }
        [s storeLastTiny:tiny];
        [s showMaskWithTiny:tiny];
        s.precoverActive = YES;
        s.animating = NO;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            RotAnimator *s2 = weakSelf;
            if (!s2 || s2.generation != gen || !s2.precoverActive || s2.animating) return;
            s2.precoverActive = NO;
            [s2.win orderOut:nil];
            if (gVerbose) logmsg("precover timeout, hidden");
        });
        if (gVerbose) logmsg("precover rot=%d frame=%zux%zu", rot, sw, sh);
    }];
}

// Called from the reconfiguration notification(s), the screen-parameters
// notification and the 20 Hz watchdog; a pure comparison of the current
// rotation with lastRot. No overlay cleanup here: a precover mask must survive
// until the rotation arrives or its 0.6 s timeout fires (the completed
// non-rotation reconfiguration paths clear it explicitly).
- (void)rotationDidChangeIfNeeded {
    if (!self.enabled) return;
    [self checkMainDisplayChange];
    int rot = (int)llround(CGDisplayRotation(CGMainDisplayID()));
    if (rot == self.lastRot) return;
    int old = self.lastRot;
    self.lastRot = rot;
    if (gVerbose) logmsg("rotate %d -> %d", old, rot);
    [self animateFrom:old to:rot];
}

- (void)scheduleHideForGeneration:(NSUInteger)gen after:(CFTimeInterval)delay reason:(const char *)reason {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        RotAnimator *s = weakSelf;
        if (!s || s.generation != gen) return;
        BOOL wasAnimating = s.animating;
        s.animating = NO;
        s.precoverActive = NO;
        [s.win orderOut:nil];
        if (gVerbose) logmsg("hidden (%s, animating=%d)", reason, (int)wasAnimating);
        if (wasAnimating) [s refreshTinyCache];   // next rotation can use the new-orientation frame as its old mask
    });
}

// Fade-out: reuse the masked old frame captured at precover; if we have none
// (rotation callback without a begin event), request one snapshot now.
// No rotation, crop, or distortion of the old image: only blur mask + 1.04 scale + fade.
- (void)animateFrom:(int)old to:(int)now {
    if (!self.enabled) return;
    if (!self.win) [self buildWindow];
    CGImageRef tinyUse = self.lastTiny ? (CGImageRef)CFRetain(self.lastTiny) : NULL;
    if (tinyUse) {
        [self startFadeWithTiny:tinyUse old:old now:now];   // takes ownership of tinyUse
        return;
    }
    NSUInteger gen = ++self.generation;
    __weak typeof(self) weakSelf = self;
    [self requestSnapshotWithCompletion:^(CGImageRef img, BOOL current) {
        RotAnimator *s = weakSelf;
        if (!s) { if (img) CGImageRelease(img); return; }
        if (!current || !img) {
            if (img) CGImageRelease(img);
            return;
        }
        if (s.generation != gen) { CGImageRelease(img); return; }
        CGImageRef tiny = createTinyImage(img, CGImageGetWidth(img), CGImageGetHeight(img));
        CGImageRelease(img);
        if (!tiny) {
            if (gVerbose) logmsg("anim %d -> %d skipped (no snapshot available)", old, now);
            if (s.precoverActive || s.animating) {
                s.precoverActive = NO;
                s.animating = NO;
                [s.win orderOut:nil];
            }
            return;
        }
        [s storeLastTiny:tiny];       // keep as fallback (store takes +1 ownership)
        [s startFadeWithTiny:(CGImageRef)CFRetain(tiny) old:old now:now];
    }];
}

// Start the actual 0.45 s fade using a +1 owned tiny bitmap.
- (void)startFadeWithTiny:(CGImageRef)tinyUse old:(int)old now:(int)now {
    if (!tinyUse) return;
    size_t tw = CGImageGetWidth(tinyUse), th = CGImageGetHeight(tinyUse);
    CFTimeInterval t0 = CACurrentMediaTime();
    [self showMaskWithTiny:tinyUse];

    // Overall slight zoom (1.0 -> 1.04) and mask fade-out (0.45 s).
    const CFTimeInterval dur = 0.45;
    CAMediaTimingFunction *curve = [CAMediaTimingFunction functionWithControlPoints:0.30f :0.0f :0.20f :1.0f];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CABasicAnimation *bScale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    bScale.fromValue = @1.0;
    bScale.toValue = @1.04;
    bScale.duration = dur;
    bScale.timingFunction = curve;
    [self.baseLayer addAnimation:bScale forKey:@"maskScale"];
    self.baseLayer.transform = CATransform3DMakeScale(1.04, 1.04, 1.0);
    CABasicAnimation *bOp = [CABasicAnimation animationWithKeyPath:@"opacity"];
    bOp.fromValue = @1.0;
    bOp.toValue = @0.0;
    bOp.duration = dur;
    bOp.timingFunction = curve;
    [self.baseLayer addAnimation:bOp forKey:@"maskFade"];
    self.baseLayer.opacity = 0.0f;
    [CATransaction commit];

    CGImageRelease(tinyUse);
    self.precoverActive = NO;
    self.animating = YES;
    NSUInteger gen = ++self.generation;
    [self scheduleHideForGeneration:gen after:dur + 0.05 reason:"fade complete"];
    if (gVerbose) logmsg("anim %d -> %d dur=%.2f tiny=%zux%zu cover_ms=%.1f", old, now, dur, tw, th,
                         (CACurrentMediaTime() - t0) * 1000.0);
}

// Debug-only path (--demo / --red --demo).
- (void)demoFire:(NSTimer *)t {
    if (!self.enabled) return;
    if (gRed) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [self.baseLayer removeAllAnimations];
        self.baseLayer.contents = nil;
        self.baseLayer.transform = CATransform3DIdentity;
        self.baseLayer.opacity = 1.0f;
        self.baseLayer.backgroundColor = [NSColor redColor].CGColor;
        [CATransaction commit];
        [self.win orderFrontRegardless];
        self.animating = YES;
        NSUInteger gen = ++self.generation;
        [self scheduleHideForGeneration:gen after:gDemo reason:"red demo"];
        logmsg("red demo window=%ld kept %.1fs", (long)self.win.windowNumber, gDemo);
        return;
    }
    int rot = self.lastRot;
    [self animateFrom:rot + 90 to:rot];
    logmsg("demo requested");
}

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        logInit();
        logmsg("main: start (rotation-blur-transition plugin)");
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "-q") == 0) gVerbose = NO;
            else if (strcmp(argv[i], "--demo") == 0 && i + 1 < argc) gDemo = atof(argv[++i]);
            else if (strcmp(argv[i], "--red") == 0) gRed = YES;
            else if (strcmp(argv[i], "--record") == 0 && i + 2 < argc) {
                gRecordSeconds = atof(argv[++i]);
                gRecordPath = [NSString stringWithUTF8String:argv[++i]];
            }
            else if (strcmp(argv[i], "--record-only") == 0 && i + 2 < argc) {
                gRecordSeconds = atof(argv[++i]);
                gRecordPath = [NSString stringWithUTF8String:argv[++i]];
                gRecordOnly = YES;
            }
        }
        RotAnimator *a = [[RotAnimator alloc] init];
        [a start];
    }
    return 0;
}
