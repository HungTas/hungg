// ZalovR — manual video-call recorder (runs alongside ZolaRK, no shared code)
//
// "Attached-to-Zalo-window" revision.
//  - The REC button + LOG button + badge are added as real subviews of
//    Zalo's own front-most window each scan tick. This is the approach that
//    actually rendered before (the "on call end" build), so the button is
//    guaranteed to show. When you enter a video call the button moves up to
//    that call screen automatically (we always attach to the front window).
//  - No separate overlay window is created (that is why nothing appeared in
//    the previous build — scene-based apps do not show windows we create).
//  - Press REC -> record the front window (the call screen) + microphone.
//    Press STOP -> finish and show a share sheet.
//  - While rendering a frame the buttons are hidden for that instant so the
//    recorded video does not include them.
//  - Every render/record/stop step is guarded; a failure degrades, never
//    crashes.
//  - Plain dylib + ObjC runtime. No CydiaSubstrate/ElleKit/Theos.

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>

static const int kVideoFps = 24;

static const char *kCallHints[] = {
    "zolocallview", "groupcall", "backgroundvideocall",
    "callview", "rtccall", "videochat", "call"
};

static NSString *ZalovrClassNameOf(UIView *v) {
    return NSStringFromClass([v class]) ?: @"";
}

@interface ZalovREngine : NSObject <AVCaptureAudioDataOutputSampleBufferDelegate>
@property (nonatomic, strong) AVAssetWriter *writer;
@property (nonatomic, strong) AVAssetWriterInput *videoInput;
@property (nonatomic, strong) AVAssetWriterInputPixelBufferAdaptor *videoAdaptor;
@property (nonatomic, strong) AVAssetWriterInput *audioInput;
@property (nonatomic, strong) AVCaptureSession *cap;
@property (nonatomic, strong) AVCaptureAudioDataOutput *audioOut;
@property (nonatomic, strong) NSTimer *captureTimer;
@property (nonatomic, strong) NSTimer *scanTimer;
@property (nonatomic, strong) NSTimer *hudTimer;
@property (nonatomic, weak)   UIWindow *activeWindow;
@property (nonatomic, strong) UIButton *recButton;
@property (nonatomic, strong) UIButton *logButton;
@property (nonatomic, strong) UILabel *badge;
@property (nonatomic, weak)   UIView *captureTarget;
@property (nonatomic, copy)   NSString *foundClass;
@property (nonatomic, assign) BOOL recording;
@property (nonatomic, assign) int64_t frameIndex;
@property (nonatomic, strong) dispatch_queue_t writerQueue;
@property (nonatomic, strong) dispatch_queue_t capQueue;
@property (nonatomic, strong) NSURL *outURL;
@property (nonatomic, strong) NSDate *startedAt;
@end

@implementation ZalovREngine

+ (instancetype)shared {
    static ZalovREngine *s; static dispatch_once_t t;
    dispatch_once(&t, ^{ s = [self new]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _writerQueue = dispatch_queue_create("zalovr.writer", DISPATCH_QUEUE_SERIAL);
        _capQueue    = dispatch_queue_create("zalovr.cap",    DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)start {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self ensureControls];
        self.scanTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self
                              selector:@selector(attachOverlay) userInfo:nil repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:self.scanTimer forMode:NSRunLoopCommonModes];
    });
}

#pragma mark - controls (real subviews of Zalo's front window)

- (void)ensureControls {
    if (self.recButton) return;
    self.recButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.recButton.layer.cornerRadius = 24; self.recButton.backgroundColor = [UIColor systemRedColor];
    self.recButton.alpha = 0.92;
    self.recButton.titleLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
    [self.recButton addTarget:self action:@selector(toggle) forControlEvents:UIControlEventTouchUpInside];

    self.logButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.logButton.layer.cornerRadius = 18; self.logButton.backgroundColor = [UIColor systemBlueColor];
    self.logButton.alpha = 0.92;
    self.logButton.titleLabel.font = [UIFont systemFontOfSize:10 weight:UIFontWeightBold];
    [self.logButton setTitle:@"LOG" forState:UIControlStateNormal];
    [self.logButton addTarget:self action:@selector(logDump) forControlEvents:UIControlEventTouchUpInside];

    self.badge = [UILabel new];
    self.badge.numberOfLines = 2; self.badge.textAlignment = NSTextAlignmentLeft;
    self.badge.textColor = [UIColor whiteColor];
    self.badge.font = [UIFont systemFontOfSize:10 weight:UIFontWeightMedium];
    self.badge.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    self.badge.layer.cornerRadius = 8; self.badge.layer.masksToBounds = YES;
}

- (void)layoutOn:(UIWindow *)win {
    CGRect s = win.bounds;
    self.recButton.frame = CGRectMake(s.origin.x + 14, s.origin.y + s.size.height - 160, 48, 48);
    self.logButton.frame = CGRectMake(s.origin.x + 14, s.origin.y + s.size.height - 160 - 48 - 12, 36, 36);
    self.badge.frame     = CGRectMake(s.origin.x + 10, s.origin.y + 44, 224, 46);
}

#pragma mark - find the front-most Zalo window and attach the controls

// The window most likely showing the call: the visible window with the
// highest windowLevel. A separate full-screen call window sits above the
// main window, so its (higher) level wins and the button lands on top of it.
- (UIWindow *)frontWindow {
    UIWindow *best = nil;
    int bestLevel = -2147483648;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in [(UIWindowScene *)scene windows]) {
            if (w.isHidden || w.alpha < 0.5) continue;
            if ((int)w.windowLevel > bestLevel) { bestLevel = (int)w.windowLevel; best = w; }
        }
    }
    return best;
}

- (UIWindow *)presentableWindow {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in [(UIWindowScene *)scene windows])
            if (!w.isHidden && w.rootViewController) return w;
    }
    return nil;
}

- (UIView *)findCallViewIn:(UIView *)v {
    for (UIView *c in v.subviews) {
        NSString *n = [ZalovrClassNameOf(c) lowercaseString];
        for (size_t i = 0; i < sizeof(kCallHints) / sizeof(kCallHints[0]); i++) {
            if ([n containsString:[NSString stringWithUTF8String:kCallHints[i]]]) return c;
        }
        UIView *deep = [self findCallViewIn:c];
        if (deep) return deep;
    }
    return nil;
}

- (void)attachOverlay {
    if (self.recording) return; // keep the target fixed while recording
    UIWindow *win = [self frontWindow];
    if (!win) return;
    self.activeWindow = win;
    self.captureTarget = win;

    // Move each control onto this window if it moved away.
    if (self.recButton.superview != win) {
        [self.recButton removeFromSuperview]; [win addSubview:self.recButton];
    }
    if (self.logButton.superview != win) {
        [self.logButton removeFromSuperview]; [win addSubview:self.logButton];
    }
    if (self.badge.superview != win) {
        [self.badge removeFromSuperview]; [win addSubview:self.badge];
    }
    [self layoutOn:win];

    // Best-effort: which call class is on this window (for the badge only).
    UIView *m = [self findCallViewIn:win];
    self.foundClass = m ? ZalovrClassNameOf(m) : nil;
    self.badge.text = m
        ? [NSString stringWithFormat:@"● CALL: %@\n[REC] start / stop", self.foundClass]
        : @"[REC] start / stop\n[LOG] view dump";
}

- (void)refreshButton {
    if (!self.recButton) return;
    [self.recButton setTitle:self.recording ? @"STOP" : @"REC" forState:UIControlStateNormal];
}

- (void)onHudTick {
    if (!self.recording || !self.startedAt) return;
    int sec = (int)-[self.startedAt timeIntervalSinceNow];
    self.badge.text = [NSString stringWithFormat:@"●●● %02d:%02d\n%@", sec / 60, sec % 60, self.foundClass ?: @"recording"];
}

- (void)toggle { if (self.recording) [self stopRec]; else [self startRec]; }

// Dump the on-screen view tree to a text file and offer to share it.
- (void)logDump {
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"ZalovR view dump — %@\nDetected call class: %@\n",
     [NSDate date].description, self.foundClass ?: @"(none)"];
    [self dumpTreeOf:[self frontWindow] into:s];
    NSString *d = [NSHomeDirectory() stringByAppendingPathComponent:@"ZalovR"];
    [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:NULL];
    NSURL *url = [NSURL fileURLWithPath:[d stringByAppendingPathComponent:@"ZalovR_viewdump.txt"]];
    @try { [s writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:NULL]; }
    @catch (NSException *e) {}
    [self presentShareForURL:url];
}

- (void)dumpTreeOf:(UIWindow *)win into:(NSMutableString *)s {
    if (!win) return;
    [s appendFormat:@"\n=== %@ (lvl=%ld) ===\n", ZalovrClassNameOf(win), (long)win.windowLevel];
    [self dumpView:win.rootViewController.view into:s depth:0];
}

- (void)dumpView:(UIView *)v into:(NSMutableString *)s depth:(int)depth {
    if (!v || depth > 6) return;
    for (UIView *c in v.subviews) {
        NSString *n = ZalovrClassNameOf(c);
        if (n.length == 0) continue;
        [s appendFormat:@"%@  %@  frame=%@\n",
         [@" " stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0],
         n, NSStringFromCGRect(c.frame)];
        [self dumpView:c into:s depth:depth + 1];
    }
}

#pragma mark - record

- (void)startRec {
    if (self.recording) return;
    UIWindow *win = self.activeWindow ?: [self frontWindow];
    if (!win) return;
    self.captureTarget = win;

    int W = (int)(win.bounds.size.width), H = (int)(win.bounds.size.height);
    W = (W / 2) * 2; H = (H / 2) * 2; if (W < 320) W = 320; if (H < 320) H = 320;

    self.outURL = [self outputURL];
    NSError *werr = NULL;
    self.writer = [[AVAssetWriter alloc] initWithURL:self.outURL fileType:AVFileTypeMPEG4 error:&werr];
    if (!self.writer) return;

    NSDictionary *vs = @{
        (id)AVVideoWidthKey: @((int)W),
        (id)AVVideoHeightKey: @((int)H),
        (id)AVVideoCodecKey: @"avc1",
        (id)AVVideoExpectedSourceFrameRateKey: @(kVideoFps),
        (id)AVVideoAverageBitRateKey: @12000000,
    };
    self.videoInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:vs];
    self.videoInput.expectsMediaDataInRealTime = YES;
    self.videoAdaptor = [AVAssetWriterInputPixelBufferAdaptor
                         assetWriterInputPixelBufferAdaptorWithAssetWriterInput:self.videoInput
                         sourcePixelBufferAttributes:@{
                            (id)kCVPixelBufferWidthKey: @((int)W),
                            (id)kCVPixelBufferHeightKey: @((int)H),
                            (id)kCVPixelBufferPixelFormatTypeKey: @((int)kCVPixelFormatType_32BGRA)
                         }];
    [self.writer addInput:self.videoInput];

    NSDictionary *aus = @{
        (id)AVFormatIDKey: @((int)kAudioFormatMPEG4AAC),
        (id)AVSampleRateKey: @44100,
        (id)AVNumberOfChannelsKey: @1,
    };
    self.audioInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:aus];
    self.audioInput.expectsMediaDataInRealTime = YES;
    [self.writer addInput:self.audioInput];

    @try {
        dispatch_sync(self.writerQueue, ^{
            @try {
                [self.writer startWriting];
                [self.writer startSessionAtSourceTime:kCMTimeZero];
            } @catch (NSException *e) {}
        });
    } @catch (NSException *e) {}

    @try { [self startAudio]; } @catch (NSException *e) {}

    self.frameIndex = 0; self.startedAt = [NSDate date];
    self.captureTimer = [NSTimer timerWithTimeInterval:1.0/kVideoFps target:self
                           selector:@selector(onTick) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.captureTimer forMode:NSRunLoopCommonModes];
    self.hudTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self
                      selector:@selector(onHudTick) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.hudTimer forMode:NSRunLoopCommonModes];
    self.recording = YES;
    [self refreshButton];
}

- (void)startAudio {
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    @try {
        [sess setCategory:AVAudioSessionCategoryPlayAndRecord
                    mode:AVAudioSessionModeMeasurement
                 options:AVAudioSessionCategoryOptionMixWithOthers error:NULL];
        [sess setActive:YES error:NULL];
    } @catch (NSException *e) {}
    self.cap = [[AVCaptureSession alloc] init];
    @try {
        [self.cap beginConfiguration];
        [self.cap setSessionPreset:AVCaptureSessionPresetLow];
        AVCaptureDeviceInput *in = [[AVCaptureDeviceInput alloc]
                                    initWithDevice:[AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio]
                                    error:NULL];
        if (in) [self.cap addInput:in];
        self.audioOut = [[AVCaptureAudioDataOutput alloc] init];
        if ([self.cap canAddOutput:self.audioOut]) {
            [self.cap addOutput:self.audioOut];
            [self.audioOut setSampleBufferDelegate:self queue:self.writerQueue];
        }
        [self.cap commitConfiguration];
    } @catch (NSException *e) { self.audioOut = nil; }
    if (self.audioOut) dispatch_async(self.capQueue, ^{
        @try { [self.cap startRunning]; } @catch (NSException *e) {}
    });
}

- (void)onTick {
    UIView *v = self.captureTarget;
    CALayer *layer = v ? v.layer : nil;
    if (!v || !layer || !self.recording || layer.bounds.size.width < 1) return;
    int W = (int)(v.bounds.size.width), H = (int)(v.bounds.size.height);
    W = (W / 2) * 2; H = (H / 2) * 2;
    CVPixelBufferPoolRef pool = self.videoAdaptor.pixelBufferPool;
    if (!pool) return;
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) != kCVReturnSuccess) return;
    CVPixelBufferLockBaseAddress(pb, 0);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(pb), W, H, 8,
                                              CVPixelBufferGetBytesPerRow(pb), cs,
                                              kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(cs);
    if (ctx) {
        CGContextClearRect(ctx, CGRectMake(0, 0, W, H));
        // Hide our own controls for the frame being captured.
        self.recButton.alpha = 0; self.logButton.alpha = 0; self.badge.alpha = 0;
        @try {
            CGContextSaveGState(ctx);
            [layer renderInContext:ctx];
            CGContextRestoreGState(ctx);
        } @catch (NSException *e) {}
        self.recButton.alpha = 0.92; self.logButton.alpha = 0.92; self.badge.alpha = 1.0;
        CGContextRelease(ctx);
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    int64_t ts = self.frameIndex++;
    CVPixelBufferRef keep = pb;
    dispatch_async(self.writerQueue, ^{
        @try {
            if (keep && self.videoAdaptor)
                [self.videoAdaptor appendPixelBuffer:keep withPresentationTime:CMTimeMake(ts, kVideoFps)];
        } @catch (NSException *e) {}
        if (keep) CVPixelBufferRelease(keep);
    });
}

- (void)captureOutput:(AVCaptureOutput *)out
 didOutputSampleBuffer:(CMSampleBufferRef)sb
 fromConnection:(AVCaptureConnection *)conn {
    if (self.recording && self.audioInput && sb && [self.audioInput isReadyForMoreMediaData])
        [self.audioInput appendSampleBuffer:sb];
}

- (void)stopRec {
    if (!self.recording) return;
    self.recording = NO;
    [self.hudTimer invalidate];
    [self.captureTimer invalidate];
    dispatch_async(self.capQueue, ^{
        @try {
            [self.cap stopRunning];
            if (self.audioOut) [self.cap removeOutput:self.audioOut];
        } @catch (NSException *e) {}
        self.audioOut = nil;
    });
    dispatch_async(self.writerQueue, ^{
        @try {
            [self.videoInput markAsFinished];
            [self.audioInput markAsFinished];
            [self.writer finishWritingWithCompletionHandler:^(void) {
                BOOL ok = (self.writer.status == AVAssetWriterStatusCompleted);
                NSURL *savedURL = self.outURL;
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self resetEngine];
                    self.badge.text = ok ? [@"Đã lưu: " stringByAppendingString:[savedURL lastPathComponent]] : @"Lỗi ghi";
                    if (ok && savedURL) [self presentShareForURL:savedURL];
                    self.outURL = nil;
                });
            }];
        } @catch (NSException *e) {}
    });
    [self refreshButton];
}

- (void)resetEngine {
    self.writer = nil; self.videoInput = nil; self.videoAdaptor = nil;
    self.audioInput = nil; self.cap = nil; self.audioOut = nil;
}

- (NSURL *)outputURL {
    NSString *d = [NSHomeDirectory() stringByAppendingPathComponent:@"ZalovR"];
    [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:NULL];
    NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"yyyyMMdd_HHmmss";
    return [NSURL fileURLWithPath:[d stringByAppendingPathComponent:[NSString stringWithFormat:@"ZalovR_%@.mp4", [f stringFromDate:[NSDate date]]]]];
}

- (void)presentShareForURL:(NSURL *)url {
    UIViewController *root = [self presentableWindow].rootViewController;
    if (!root) return;
    @try {
        UIActivityViewController *ac = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
        if (root.presentedViewController) [root dismissViewControllerAnimated:NO completion:NULL];
        [root presentViewController:ac animated:YES completion:NULL];
    } @catch (NSException *e) {}
}

@end

__attribute__((constructor))
static void ZalovrEntry(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[ZalovREngine shared] start];
    });
}
