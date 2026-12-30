/* SPDX-License-Identifier: BSD-2-Clause-Patent */
// rotanim.m — iPadOS 风格屏幕旋转过渡动画 + 可选录屏（TB322FC / macOS 27）
//
// v10 相对 v9：
//   1. 消除硬跳：常驻预创建动画窗口 + CGDisplayRegisterReconfigurationCallback。
//      显示配置“将要改变”时（BeginConfiguration）先用旧画面静态铺满挡住屏幕，
//      方向真的变了（tick 检测 CGDisplayRotation）后在同一窗口上接旋转动画。
//   2. 动画期间隐藏真实的 Assistive Control 键盘窗口（它层级高于我们的窗口、
//      且 CGWindowList 看不到）：检测到方向变化即 SIGTERM 该进程，动画结束
//      orderOut 之后立即用 launchctl asuser 501 重新拉起；带重试与日志。
//   3. FrameCache 断流自愈：didStopWithError 1s 后自动 start；start 失败自动重试。
//
// 旋转本身仍由 sm8750-rotated 完成（MonitorPanel setOrientation，无动画）。
//
// 用法：rotanim                         （常驻；日志为 stderr）
//       rotanim --record 8 /tmp/a.mov   （常驻动画 + ScreenCaptureKit 录屏 8 秒后退出）
//       rotanim --record-only 12 /tmp/a.mov （只录屏，测试用第二实例）
//       rotanim --demo 3                （调试：启动后立即做一次 +90°→0 动画并保持窗口 3 秒）
//       rotanim --red --demo 4          （调试：红色全屏窗口）
// 说明：需要以拥有 GUI 会话的用户运行（launchctl asuser <uid> 或 LaunchAgent），
//       并拥有屏幕录制权限（CGDisplayCreateImage / ScreenCaptureKit）。
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreImage/CoreImage.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <libproc.h>
#import <signal.h>
#import <stdarg.h>
#import <string.h>
#import <stdlib.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import <sys/wait.h>

static BOOL gVerbose = YES;
static double gDemo = 0.0;
static BOOL gRed = NO;
static NSString *gRecordPath = nil;
static double gRecordSeconds = 0.0;
static BOOL gRecordOnly = NO;

static void logmsg(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    fflush(stderr);
}

static const char *kAssistivePath = "/System/Library/Input Methods/Assistive Control.app/Contents/MacOS/Assistive Control";

// 查找正在运行的 Assistive Control 进程；返回首个 PID，没有则 0
static pid_t findAssistivePid(void) {
    int n = proc_listallpids(NULL, 0);
    if (n <= 0) return 0;
    int cap = n + 32;
    pid_t *pids = malloc(sizeof(pid_t) * cap);
    if (!pids) return 0;
    n = proc_listallpids(pids, sizeof(pid_t) * cap);
    pid_t found = 0;
    for (int i = 0; i < n; i++) {
        pid_t p = pids[i];
        if (p <= 1 || p == getpid()) continue;
        char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
        if (proc_pidpath(p, path, sizeof(path)) <= 0) continue;
        if (strstr(path, "Assistive Control.app/Contents/MacOS/Assistive Control")) {
            found = p;
            break;
        }
    }
    free(pids);
    return found;
}

// 终止所有 Assistive Control 进程，返回发出的 SIGTERM 个数
static int killAssistiveProcesses(void) {
    int n = proc_listallpids(NULL, 0);
    if (n <= 0) return 0;
    int cap = n + 32;
    pid_t *pids = malloc(sizeof(pid_t) * cap);
    if (!pids) return 0;
    n = proc_listallpids(pids, sizeof(pid_t) * cap);
    int count = 0;
    for (int i = 0; i < n; i++) {
        pid_t p = pids[i];
        if (p <= 1 || p == getpid()) continue;
        char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
        if (proc_pidpath(p, path, sizeof(path)) <= 0) continue;
        if (strstr(path, "Assistive Control.app/Contents/MacOS/Assistive Control")) {
            if (kill(p, SIGTERM) == 0) {
                count++;
                logmsg("kb: SIGTERM -> %d", (int)p);
            }
        }
    }
    free(pids);
    return count;
}

// 返回 src 的高斯模糊版本（CoreImage；用于旋转过渡的底层虚化背景）
static CGImageRef createBlurredImage(CGImageRef src, size_t sw, size_t sh, double radius) {
    CIImage *ci = [CIImage imageWithCGImage:src];
    if (!ci) return NULL;
    CIFilter *f = [CIFilter filterWithName:@"CIGaussianBlur"];
    if (!f) return NULL;
    [f setValue:ci forKey:kCIInputImageKey];
    [f setValue:@(radius) forKey:kCIInputRadiusKey];
    CIImage *o = [f valueForKey:kCIOutputImageKey];
    if (!o) return NULL;
    o = [o imageByCroppingToRect:CGRectMake(0, 0, sw, sh)];
    static CIContext *ciCtx = nil;
    if (!ciCtx) ciCtx = [CIContext contextWithOptions:nil];
    return [ciCtx createCGImage:o fromRect:CGRectMake(0, 0, sw, sh)];
}

// 低成本"虚化"：把画面缩到 1/16 再让 CA 放大铺满（比 CoreImage 高斯模糊快得多）
static CGImageRef createTinyImage(CGImageRef src, size_t sw, size_t sh) {
    size_t tw = sw / 32, th = sh / 32;
    if (tw < 8) tw = 8;
    if (th < 8) th = 8;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, tw, th, 8, tw * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGImageRef out = NULL;
    if (ctx) {
        CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
        CGContextDrawImage(ctx, CGRectMake(0, 0, tw, th), src);
        out = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
    }
    CGColorSpaceRelease(cs);
    return out;
}

// 把任意 CGImage 画到 cw×ch 的位图里（用于动画里的 new 画面）
static CGImageRef copyDisplayImageSized(CGImageRef img, size_t cw, size_t ch) {
    if (!img) return NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, cw, ch, 8, cw * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGImageRef out = NULL;
    if (ctx) {
        CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
        CGContextDrawImage(ctx, CGRectMake(0, 0, cw, ch), img);
        out = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
    }
    CGColorSpaceRelease(cs);
    return out;
}

// ---- ScreenCaptureKit recording ----
@interface Recorder : NSObject <SCRecordingOutputDelegate, SCStreamDelegate>
@property (nonatomic, strong) SCStream *stream;
@property (nonatomic, strong) SCRecordingOutput *recording;
@property (nonatomic) BOOL finished;      // recordingOutputDidFinishRecording 已回调（影片已就绪）
@property (nonatomic) BOOL failed;        // 录制/收尾任一环节失败
@property (nonatomic) BOOL exited;
@end

@implementation Recorder

- (void)finishAndExit {
    if (self.exited) return;
    self.exited = YES;
    int code = self.failed ? 1 : 0;
    logmsg("record: exit (%s)", self.failed ? "failure" : "ok");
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
                    // 等到 recordingOutputDidFinishRecording 才退出；超过 15 秒未完成按失败处理（不再把超时视为成功）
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
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self finishAndExit]; });
    }
}

@end

// ---- FrameCache: 常驻 ScreenCaptureKit 流，保存最近一帧画面（用于旋转前的旧画面缓存）----
@interface FrameCache : NSObject <SCStreamOutput, SCStreamDelegate>
@property (nonatomic, strong) SCStream *stream;
@property (nonatomic) CGImageRef last;
@property (nonatomic) BOOL paused;   // YES: 过渡遮罩显示期间，暂停把屏幕帧存入 last（防止遮罩帧被当作下一轮旧帧）
- (CGImageRef)copyLastImage;         // 返回 +1 的 retained 快照（线程安全）
- (void)setLastImage:(CGImageRef)img; // 接管 +1 所有权（线程安全）
@end

@implementation FrameCache

- (void)start {
    if (self.stream) { logmsg("framecache: start skipped (already running)"); return; }
    logmsg("framecache: start()");
    [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *content, NSError *error) {
        if (error || content.displays.count == 0) {
            logmsg("framecache: shareableContent error: %s", error ? error.localizedDescription.UTF8String : "no display");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self start]; });
            return;
        }
        SCDisplay *display = content.displays.firstObject;
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
        SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
        cfg.width = (size_t)CGDisplayPixelsWide(CGMainDisplayID());
        cfg.height = (size_t)CGDisplayPixelsHigh(CGMainDisplayID());
        cfg.minimumFrameInterval = CMTimeMake(1, 30);
        cfg.pixelFormat = kCVPixelFormatType_32BGRA;
        cfg.queueDepth = 5;
        cfg.showsCursor = NO;
        SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:self];
        NSError *err = nil;
        if (![stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0) error:&err]) {
            logmsg("framecache: addStreamOutput error: %s", err ? err.localizedDescription.UTF8String : "?");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self start]; });
            return;
        }
        self.stream = stream;
        [stream startCaptureWithCompletionHandler:^(NSError *e) {
            logmsg("framecache: startCapture %s (%zux%zu)", e ? e.localizedDescription.UTF8String : "ok", cfg.width, cfg.height);
            if (!e) {
                dispatch_async(dispatch_get_main_queue(), ^{ [self seed]; });
            } else {
                if (self.stream == stream) self.stream = nil;
                // 失败：稍后重试
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (!self.stream) [self start];
                });
            }
        }];
    }];
}

- (void)seed {
    if (self.paused) { logmsg("framecache: seed skipped (paused)"); return; }   // 过渡遮罩显示期间不截帧，避免把遮罩存入 last
    CGImageRef img = CGDisplayCreateImage(CGMainDisplayID());
    if (!img) { logmsg("framecache: seed failed (CGDisplayCreateImage NULL)"); return; }
    size_t w = CGImageGetWidth(img);
    size_t h = CGImageGetHeight(img);
    logmsg("framecache: seeded %zux%zu", w, h);
    [self setLastImage:img];   // 移交唯一所有权；此后不再访问 img
}

- (void)restart {
    SCStream *old = self.stream;
    self.stream = nil;
    if (old) {
        [old stopCaptureWithCompletionHandler:^(NSError *e) { }];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self start];
    });
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen) return;
    if (self.paused) return;      // 过渡动画/遮罩显示期间不采集，避免把模糊遮罩帧当作旧帧
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pb) return;
    CIImage *ci = [CIImage imageWithCVPixelBuffer:pb];
    if (!ci) return;
    static CIContext *ctx = nil;
    if (!ctx) ctx = [CIContext contextWithOptions:nil];
    CGImageRef img = [ctx createCGImage:ci fromRect:ci.extent];
    if (!img) return;
    [self setLastImage:img];
}

- (CGImageRef)copyLastImage {
    @synchronized (self) {
        CGImageRef cur = self.last;
        if (cur) CFRetain(cur);
        return cur;
    }
}

- (void)setLastImage:(CGImageRef)img {
    @synchronized (self) {
        if (self.last) CGImageRelease(self.last);
        self.last = img;
    }
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    logmsg("framecache: didStopWithError: %s", error ? error.localizedDescription.UTF8String : "?");
    if (stream != self.stream) return;      // 旧流的停止回调，忽略
    self.stream = nil;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!self.stream) {
            logmsg("framecache: auto-restart after stop");
            [self start];
        }
    });
}

@end

// ---- rotation transition animation ----
@interface RotAnimator : NSObject
@property (nonatomic) int lastRot;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) NSWindow *win;
@property (nonatomic, strong) CALayer *baseLayer;
@property (nonatomic, strong) CALayer *topLayer;
@property (nonatomic, strong) CALayer *shadeLayer;
@property (nonatomic) CFTimeInterval animEnd;
@property (nonatomic) CFTimeInterval precoverDeadline;
@property (nonatomic) BOOL animating;
@property (nonatomic) int animPhase;   // 0 idle, 1 rotating snapshot, 2 crossfade to new frame
@property (nonatomic) BOOL precoverActive;
@property (nonatomic) BOOL kbRestorePending;
@property (nonatomic) int kbRetries;
@property (nonatomic) pid_t kbKillPid;
@property (nonatomic) CFTimeInterval kbKillTime;
@property (nonatomic) pid_t cachedAssistivePid;
@property (nonatomic) CFTimeInterval lastKbScan;
@property (nonatomic, strong) Recorder *recorder;
@property (nonatomic, strong) FrameCache *frameCache;
@property (nonatomic) CGImageRef cachedSmall;
@property (nonatomic) CGImageRef cachedTiny;
@property (nonatomic) CFTimeInterval lastCache;
- (void)precoverForRotation;
@end

static void displayReconfigCallback(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *userInfo) {
    if (flags & kCGDisplayBeginConfigurationFlag) {
        RotAnimator *anim = (__bridge RotAnimator *)userInfo;
        if (gVerbose) logmsg("reconfig: begin flags=0x%x rot=%d mainThread=%d", (unsigned)flags,
                             (int)llround(CGDisplayRotation(CGMainDisplayID())), (int)[NSThread isMainThread]);
        if ([NSThread isMainThread]) {
            [anim precoverForRotation];
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                [anim precoverForRotation];
            });
        }
    }
}

@implementation RotAnimator

- (instancetype)init {
    if ((self = [super init])) {
        _lastRot = (int)llround(CGDisplayRotation(CGMainDisplayID()));
        _win = nil;
        _cachedSmall = NULL;
        _cachedTiny = NULL;
        _lastCache = 0;
        _animating = NO;
        _precoverActive = NO;
        _kbRestorePending = NO;
        _kbRetries = 0;
        _kbKillPid = 0;
        _kbKillTime = 0;
        _cachedAssistivePid = 0;
        _lastKbScan = 0;
    }
    return self;
}

- (void)start {
    logmsg("start: sharedApplication");
    [NSApplication sharedApplication];
    logmsg("start: got app");
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    logmsg("start: policy set");
    if (gRecordOnly) {
        self.recorder = [[Recorder alloc] init];
        [self.recorder start];
        logmsg("start: record-only mode");
        [[NSRunLoop mainRunLoop] run];
        return;
    }
    [self buildWindow];
    CGDisplayRegisterReconfigurationCallback(displayReconfigCallback, (__bridge void *)self);
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.004 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
    self.frameCache = [[FrameCache alloc] init];
    [self.frameCache start];
    if (gDemo > 0.0) {
        [NSTimer scheduledTimerWithTimeInterval:0.6 target:self selector:@selector(demoFire:) userInfo:nil repeats:NO];
    }
    if (gRecordPath) {
        self.recorder = [[Recorder alloc] init];
        [self.recorder start];
    }
    logmsg("start: entering run loop (rot=%d)", self.lastRot);
    [[NSRunLoop mainRunLoop] run];
    logmsg("start: run loop returned");
}

// 预创建全屏动画窗口与各层（只做一次）；平时 orderOut
- (void)buildWindow {
    NSRect frame = [NSScreen mainScreen].frame;
    NSWindow *win = [[NSWindow alloc] initWithContentRect:frame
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
    base.bounds = CGRectMake(0, 0, frame.size.width, frame.size.height);
    base.position = CGPointMake(frame.size.width / 2.0, frame.size.height / 2.0);
    base.contentsGravity = kCAGravityResize;
    base.transform = CATransform3DIdentity;
    base.backgroundColor = [NSColor clearColor].CGColor;
    [rootLayer addSublayer:base];

    CALayer *top = [CALayer layer];
    top.anchorPoint = CGPointMake(0.5, 0.5);
    top.bounds = CGRectMake(0, 0, frame.size.width, frame.size.height);
    top.position = CGPointMake(frame.size.width / 2.0, frame.size.height / 2.0);
    top.contentsGravity = kCAGravityResize;
    top.opacity = 0.0f;
    [rootLayer addSublayer:top];

    CALayer *shade = [CALayer layer];
    shade.anchorPoint = CGPointMake(0.5, 0.5);
    shade.bounds = CGRectMake(0, 0, frame.size.width, frame.size.height);
    shade.position = CGPointMake(frame.size.width / 2.0, frame.size.height / 2.0);
    shade.backgroundColor = [NSColor blackColor].CGColor;
    shade.opacity = 0.0f;
    [rootLayer addSublayer:shade];

    [win orderOut:nil];
    self.baseLayer = base;
    self.topLayer = top;
    self.shadeLayer = shade;
    self.win = win;
    logmsg("window: prebuilt %ld frame=%.0fx%.0f", (long)win.windowNumber, (double)frame.size.width, (double)frame.size.height);
}

// 显示重配开始（方向切换前）先铺一层旧画面，避免出现"新方向真实界面"的硬跳
- (void)precoverForRotation {
    if (self.animating || self.precoverActive) return;
    int rot = (int)llround(CGDisplayRotation(CGMainDisplayID()));
    if (rot != self.lastRot) return;         // 方向已变，交给 tick 走正常动画
    CGImageRef oldImg = self.frameCache ? [self.frameCache copyLastImage] : NULL;
    if (!oldImg && self.cachedSmall) oldImg = (CGImageRef)CFRetain(self.cachedSmall);
    if (!oldImg) { logmsg("precover: no cached image yet"); return; }
    NSRect frame = [NSScreen mainScreen].frame;
    if (!self.win) [self buildWindow];
    CGFloat cw = frame.size.width, ch = frame.size.height;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self.win setFrame:frame display:NO];
    [self.baseLayer removeAllAnimations];
    self.baseLayer.bounds = CGRectMake(0, 0, cw, ch);
    self.baseLayer.position = CGPointMake(cw / 2.0, ch / 2.0);
    self.baseLayer.transform = CATransform3DIdentity;
    self.baseLayer.opacity = 0.0f;
    self.baseLayer.contents = nil;
    [self.topLayer removeAllAnimations];
    self.topLayer.bounds = CGRectMake(0, 0, cw, ch);
    self.topLayer.position = CGPointMake(cw / 2.0, ch / 2.0);
    self.topLayer.transform = CATransform3DIdentity;
    self.topLayer.opacity = 1.0f;
    self.topLayer.contentsGravity = kCAGravityResize;
    self.topLayer.contents = (__bridge id)oldImg;
    [self.shadeLayer removeAllAnimations];
    self.shadeLayer.opacity = 0.0f;
    [CATransaction commit];
    [self.win orderFrontRegardless];
    self.precoverActive = YES;
    if (self.frameCache) self.frameCache.paused = YES;
    self.precoverDeadline = CACurrentMediaTime() + 0.6;
    if (gVerbose) logmsg("precover rot=%d frame=%.0fx%.0f window=%ld", rot, (double)cw, (double)ch, (long)self.win.windowNumber);
    if (oldImg) CGImageRelease(oldImg);
}

- (void)demoFire:(NSTimer *)t {
    if (gRed) {
        NSRect frame = [NSScreen mainScreen].frame;
        CGFloat cw = frame.size.width, ch = frame.size.height;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [self.win setFrame:frame display:NO];
        [self.baseLayer removeAllAnimations];
        self.baseLayer.bounds = CGRectMake(0, 0, cw, ch);
        self.baseLayer.position = CGPointMake(cw / 2.0, ch / 2.0);
        self.baseLayer.contents = nil;
        self.baseLayer.transform = CATransform3DIdentity;
        self.baseLayer.opacity = 1.0f;
        self.baseLayer.backgroundColor = [NSColor redColor].CGColor;
        [self.topLayer removeAllAnimations];
        self.topLayer.opacity = 0.0f;
        self.topLayer.contents = nil;
        [self.shadeLayer removeAllAnimations];
        self.shadeLayer.opacity = 0.0f;
        [CATransaction commit];
        [self.win orderFrontRegardless];
        if (self.frameCache) self.frameCache.paused = YES;
        self.animating = YES;
        self.animPhase = 2;
        self.animEnd = CACurrentMediaTime() + gDemo;
        logmsg("red demo window=%ld kept %.1fs", (long)self.win.windowNumber, gDemo);
        return;
    }
    int rot = self.lastRot;
    [self animateFrom:rot + 90 to:rot];
    self.animEnd = CACurrentMediaTime() + gDemo;
    logmsg("demo window kept %.1fs", gDemo);
}

- (void)tick:(NSTimer *)t {
    int rot = (int)llround(CGDisplayRotation(CGMainDisplayID()));
    if (rot != self.lastRot) {
        int old = self.lastRot;
        self.lastRot = rot;
        if (gVerbose) logmsg("rotate %d -> %d", old, rot);
        // 顺序交给 animateFrom：先用旧画面盖屏（快速路径），再杀键盘、等退出、抓新画面。
        [self animateFrom:old to:rot];
        return;
    }
    CFTimeInterval now = CACurrentMediaTime();
    if (self.animating && self.kbKillPid > 0 && (now - self.kbKillTime) > 0.06) {
        if (kill(self.kbKillPid, 0) == 0) {
            logmsg("kb: pid %d still alive after 60ms, SIGKILL", (int)self.kbKillPid);
            kill(self.kbKillPid, SIGKILL);
        }
        self.kbKillPid = 0;
    }
    if (self.animating) {
        if ((self.animPhase == 1 || self.animPhase == 2) && now >= self.animEnd) {
            self.animating = NO;
            self.animPhase = 0;
            [self.win orderOut:nil];
            self.precoverActive = NO;
            logmsg("hidden");
            self.frameCache.paused = NO;
            [self.frameCache seed];
            [self.frameCache restart];
            [self restoreAssistiveKeyboard];
            return;
        }
    }
    if (self.precoverActive && !self.animating && now >= self.precoverDeadline) {
        self.precoverActive = NO;
        [self.win orderOut:nil];
        if (self.frameCache) self.frameCache.paused = NO;
        logmsg("precover timeout, hidden");
    }
    // 空闲时低频刷新 Assistive Control 的 PID 缓存，供旋转瞬间的快速路径直接使用
    if (!self.animating && (now - self.lastKbScan) > 0.25) {
        self.lastKbScan = now;
        self.cachedAssistivePid = findAssistivePid();
    }
}

- (void)hideKeyboardForRotation {
    pid_t p = self.cachedAssistivePid;
    self.cachedAssistivePid = 0;
    if (p > 1 && kill(p, SIGTERM) == 0) {
        self.kbRestorePending = YES;
        self.kbRetries = 0;
        self.kbKillPid = p;
        self.kbKillTime = CACurrentMediaTime();
        logmsg("kb: SIGTERM(cached) -> %d", (int)p);
        return;
    }
    p = findAssistivePid();
    int c = killAssistiveProcesses();
    if (c > 0) {
        self.kbRestorePending = YES;
        self.kbRetries = 0;
        self.kbKillPid = p;
        self.kbKillTime = CACurrentMediaTime();
        logmsg("kb: hidden for rotation (%d process)", c);
    } else {
        logmsg("kb: not running at rotation");
    }
}

// 在 GUI 用户 501 会话里重新拉起 Assistive Control（与手动恢复用过的命令一致）
- (void)spawnAssistiveKeyboard {
    pid_t pid = fork();
    if (pid == 0) {
        setsid();
        int dn = open("/dev/null", O_RDWR);
        if (dn >= 0) { dup2(dn, 0); dup2(dn, 1); dup2(dn, 2); if (dn > 2) close(dn); }
        char *argv[] = {"/bin/launchctl", "asuser", "501",
                        "/System/Library/Input Methods/Assistive Control.app/Contents/MacOS/Assistive Control",
                        "launchd", "-s", NULL};
        execv("/bin/launchctl", argv);
        _exit(127);
    }
    logmsg("kb: restore spawn pid=%d", (int)pid);
}

- (void)restoreAssistiveKeyboard {
    // v19：Assistive Control 已停用（改用 EldenKeyboard；系统触控坐标 bug）。动画后不再自动拉起它。
    self.kbRestorePending = NO;
    self.kbRetries = 0;
    return;
    if (!self.kbRestorePending) return;
    if (findAssistivePid() > 0) {
        logmsg("kb: already running, no restore needed");
        self.kbRestorePending = NO;
        self.kbRetries = 0;
        return;
    }
    if (self.kbRetries >= 8) {
        logmsg("kb: restore giving up after %d tries", self.kbRetries);
        self.kbRestorePending = NO;
        self.kbRetries = 0;
        return;
    }
    self.kbRetries++;
    [self spawnAssistiveKeyboard];
    __weak RotAnimator *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        RotAnimator *s = weakSelf;
        if (!s) return;
        pid_t p = findAssistivePid();
        if (p > 0) {
            logmsg("kb: restored pid=%d", (int)p);
            s.kbRestorePending = NO;
            s.kbRetries = 0;
        } else if (s.kbRestorePending) {
            logmsg("kb: not visible yet, retry %d", s.kbRetries);
            [s restoreAssistiveKeyboard];
        }
    });
}

- (void)captureCache {
    CGImageRef img = CGDisplayCreateImage(CGMainDisplayID());
    if (!img) return;
    NSScreen *screen = [NSScreen mainScreen];
    NSRect frame = screen.frame;
    size_t sw = (size_t)frame.size.width, sh = (size_t)frame.size.height;
    CGImageRef small = copyDisplayImageSized(img, sw, sh);
    CGImageRelease(img);
    if (!small) return;
    CGImageRef tiny = createTinyImage(small, sw, sh);
    if (self.cachedSmall) CGImageRelease(self.cachedSmall);
    if (self.cachedTiny) CGImageRelease(self.cachedTiny);
    self.cachedSmall = small;
    self.cachedTiny = tiny;
}

- (void)animateFrom:(int)old to:(int)now {
    if (!self.win) [self buildWindow];
    NSRect ns = [NSScreen mainScreen].frame;
    CGRect cb = CGDisplayBounds(CGMainDisplayID());
    CGFloat cw = cb.size.width > 0 ? cb.size.width : ns.size.width;
    CGFloat ch = cb.size.height > 0 ? cb.size.height : ns.size.height;
    NSRect frame = NSMakeRect(ns.origin.x, ns.origin.y, cw, ch);

    // FrameCache 的 last 在后台采帧线程中替换：用加锁的 copyLastImage 取 +1 引用（避免读取/retain 之间的悬空竞态）。
    // 另外过渡期间暂停采帧，避免把模糊遮罩帧当作下一轮旋转的“旧帧”。
    if (self.frameCache) self.frameCache.paused = YES;
    CGImageRef oldImg = self.frameCache ? [self.frameCache copyLastImage] : NULL;
    if (!oldImg && self.cachedSmall) oldImg = (CGImageRef)CFRetain(self.cachedSmall);
    if (!oldImg && self.cachedTiny) oldImg = (CGImageRef)CFRetain(self.cachedTiny);

    // ---- 阶段 1：立即盖屏：全屏高强度模糊（旧画面 /32，CPU 缩放）+ 45% 黑色半透明遮罩 ----
    // v21：不做旋转、不裁切旧图；整屏是一层烟色毛玻璃遮罩，随后整体轻微放大并淡出，露出新方向界面。
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self.win setFrame:frame display:NO];
    CGImageRef tinyFirst = NULL;
    if (oldImg) tinyFirst = createTinyImage(oldImg, CGImageGetWidth(oldImg), CGImageGetHeight(oldImg));
    [self.baseLayer removeAllAnimations];
    self.baseLayer.bounds = CGRectMake(0, 0, cw, ch);
    self.baseLayer.anchorPoint = CGPointMake(0.5, 0.5);
    self.baseLayer.position = CGPointMake(cw / 2.0, ch / 2.0);
    self.baseLayer.transform = CATransform3DIdentity;
    self.baseLayer.opacity = 1.0f;
    self.baseLayer.contents = (__bridge id)(tinyFirst ? tinyFirst : oldImg);
    self.baseLayer.contentsGravity = kCAGravityResizeAspectFill;
    self.baseLayer.backgroundColor = [NSColor clearColor].CGColor;

    [self.topLayer removeAllAnimations];
    self.topLayer.opacity = 0.0f;
    self.topLayer.contents = nil;

    // shadeLayer = 全屏半透明烟色玻璃（黑色 45%）
    [self.shadeLayer removeAllAnimations];
    self.shadeLayer.bounds = CGRectMake(0, 0, cw, ch);
    self.shadeLayer.anchorPoint = CGPointMake(0.5, 0.5);
    self.shadeLayer.position = CGPointMake(cw / 2.0, ch / 2.0);
    self.shadeLayer.transform = CATransform3DIdentity;
    self.shadeLayer.contents = nil;
    self.shadeLayer.backgroundColor = [NSColor blackColor].CGColor;
    self.shadeLayer.opacity = 0.0f;
    [CATransaction commit];
    [self.win orderFrontRegardless];
    [CATransaction flush];
    CFTimeInterval tCover = CACurrentMediaTime();

    // ---- 阶段 2：整体轻度缩放（1.0→1.04）+ 遮罩淡出（0.45s）→ 露出新方向界面 ----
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

    self.shadeLayer.opacity = 0.0f;
    [CATransaction commit];

    if (tinyFirst) { CGImageRelease(tinyFirst); tinyFirst = NULL; }
    if (oldImg) CGImageRelease(oldImg);
    self.precoverActive = NO;
    self.animating = YES;
    self.animPhase = 1;
    self.animEnd = CACurrentMediaTime() + dur;
    if (gVerbose) logmsg("anim(v25) %d -> %d frame=%.0fx%.0f wf=%.0fx%.0f root=%.0fx%.0f blur=%s window=%ld total_ms=%.0f", old, now, (double)cw, (double)ch, (double)self.win.frame.size.width, (double)self.win.frame.size.height, (double)self.win.contentView.layer.bounds.size.width, (double)self.win.contentView.layer.bounds.size.height, oldImg ? "yes" : "no", (long)self.win.windowNumber, (CACurrentMediaTime() - tCover) * 1000.0);
}

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        logmsg("main: start");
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
