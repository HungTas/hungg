// ZalovR — manual video-call recorder (runs alongside ZolaRK, no shared code)
//
// "Always-on button" revision (plain APIs only — guaranteed to compile).
//  - A small REC button + status badge live in their own floating windows.
//    They are ALWAYS visible, so you can press REC during a call without
//    waiting for anything to be detected.
//  - The overlay windows pass touches through everywhere except the REC
//    button, so all of Zalo's own call controls still work normally.
//  - Press REC -> records the call screen (the call window if it is
//    detected, otherwise the main window) + microphone. Press STOP ->
//    finishes and shows a share sheet.
//  - The badge shows which call-screen class was found, for diagnosis.
//  - Screen via CALayer renderInContext -> AVAssetWriter (H.264 + AAC).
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

// A clear window that only captures touches on one interactive view
// (the REC button) and passes everything else through to the app behind it.
@interface ZalovrOverlayWindow : UIWindow
@property (nonatomic, strong) NSArray<UIView *> *interactive;
@end

@implementation ZalovrOverlayWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    for (UIView *it in self.interactive)
        if (it && CGRectContainsPoint(it.frame, point))
            return [it hitTest:point withEvent:event];
    return nil; // let the touch fall through to the app underneath
}
@end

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
@property (nonatomic, strong) ZalovrOverlayWindow *btnWin;
@property (nonatomic, strong) ZalovrOverlayWindow *badgeWin;
@property (nonatomic, strong) ZalovrOverlayWindow *logWin;
@property (nonatomic, strong) UIButton *recButton;
@property (nonatomic, strong) UIButton *logButton;
@property (nonatomic, strong) UILabel *badge;
@property (nonatomic, weak)   UIView *captureTarget;
@property (nonatomic, weak)   UIView *foundCallView;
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
        [self setupOverlay];
        self.scanTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self
                              selector:@selector(scanForCall) userInfo:nil repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:self.scanTimer forMode:NSRunLoopCommonModes];
    });
}

#pragma mark - floating overlay (always-visible REC button + badge)

- (ZalovrOverlayWindow *)makeOverlayAt:(CGRect)frame {
    ZalovrOverlayWindow *w = [[ZalovrOverlayWindow alloc] initWithFrame:frame];
    w.windowLevel = UIWindowLevelAlert;
    w.backgroundColor = [UIColor clearColor];
    w.hidden = NO;
    w.rootViewController = [UIViewController new];
    return w;
}

- (void)setupOverlay {
    if (self.btnWin) return;

    // Button window: bottom-left corner, away from Zalo's bottom bar.
    self.btnWin = [self makeOverlayAt:[self buttonFrame]];
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.layer.cornerRadius = 24; b.backgroundColor = [UIColor systemRedColor];
    b.alpha = 0.9; [b addTarget:self action:@selector(toggle) forControlEvents:UIControlEventTouchUpInside];
    self.recButton = b;
    [self.btnWin.rootViewController.view addSubview:b];
    self.btnWin.interactive = @[b];
    [self positionButton];

    // LOG button window: next to REC, bottom-left. Dumps the view tree.
    self.logWin = [self makeOverlayAt:[self logButtonFrame]];
    UIButton *lbtn = [UIButton buttonWithType:UIButtonTypeSystem];
    lbtn.layer.cornerRadius = 18; lbtn.backgroundColor = [UIColor systemBlueColor];
    lbtn.alpha = 0.9; [lbtn addTarget:self action:@selector(logDump) forControlEvents:UIControlEventTouchUpInside];
    lbtn.titleLabel.font = [UIFont systemFontOfSize:10 weight:UIFontWeightBold];
    [lbtn setTitle:@"LOG" forState:UIControlStateNormal];
    self.logButton = lbtn;
    [self.logWin.rootViewController.view addSubview:lbtn];
    self.logWin.interactive = @[lbtn];
    [self positionLogButton];

    // Badge window: top-left corner.
    self.badgeWin = [self makeOverlayAt:[self badgeFrame]];
    UILabel *lb = [UILabel new];
    lb.numberOfLines = 3; lb.textAlignment = NSTextAlignmentLeft;
    lb.textColor = [UIColor whiteColor];
    lb.font = [UIFont systemFontOfSize:10 weight:UIFontWeightMedium];
    lb.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    lb.layer.cornerRadius = 8; lb.layer.masksToBounds = YES;
    self.badge = lb;
    [self.badgeWin.rootViewController.view addSubview:lb];
    [self positionBadge];
}

- (CGRect)buttonFrame {
    CGRect s = UIScreen.mainScreen.bounds;
    return CGRectMake(s.origin.x + 14, s.origin.y + s.size.height - 150, 48, 48);
}

- (CGRect)logButtonFrame {
    CGRect s = UIScreen.mainScreen.bounds;
    return CGRectMake(s.origin.x + 14, s.origin.y + s.size.height - 150 - 10 - 36, 36, 36);
}

- (CGRect)badgeFrame {
    CGRect s = UIScreen.mainScreen.bounds;
    return CGRectMake(s.origin.x + 10, s.origin.y + 44, 224, 46);
}

- (void)positionButton {
    if (!self.btnWin || !self.recButton) return;
    self.recButton.frame = self.btnWin.rootViewController.view.bounds;
    self.btnWin.frame = [self buttonFrame];
}

- (void)positionLogButton {
    if (!self.logWin || !self.logButton) return;
    self.logButton.frame = self.logWin.rootViewController.view.bounds;
    self.logWin.frame = [self logButtonFrame];
}

- (void)positionBadge {
    if (!self.badgeWin || !self.badge) return;
    self.badge.frame = self.badgeWin.rootViewController.view.bounds;
    self.badgeWin.frame = [self badgeFrame];
}

- (void)layoutOverlay {
    [self positionButton];
    [self positionLogButton];
    [self positionBadge];
}

#pragma mark - detect the video-call screen

- (NSArray<UIWindow *> *)appWindows {
    NSMutableArray *out = [NSMutableArray array];
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in [(UIWindowScene *)scene windows])
            if (w != self.btnWin && w != self.badgeWin && ![out containsObject:w])
                [out addObject:w];
    }
    return out;
}

- (UIWindow *)bestWindow {
    for (UIWindow *w in [self appWindows])
        if (!w.isHidden && w.alpha > 0.05 && w.rootViewController) return w;
    return [[self appWindows] firstObject];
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

- (void)collectSample:(NSMutableArray<NSString *> *)out from:(UIView *)v depth:(int)depth {
    if (depth < 0 || out.count >= 3) return;
    for (UIView *c in v.subviews) {
        if (out.count >= 3) break;
        NSString *n = ZalovrClassNameOf(c);
        if (n.length > 0 && ![out containsObject:n]) [out addObject:n];
        [self collectSample:out from:c depth:depth - 1];
    }
}

- (void)scanForCall {
    [self layoutOverlay];

    if (self.recording) return; // keep the capture target stable while recording

    UIView *found = nil;
    UIWindow *foundWin = nil;
    for (UIWindow *win in [self appWindows]) {
        if (win.isHidden || win.alpha < 0.05) continue;
        UIView *m = [self findCallViewIn:win];
        if (m) { found = m; foundWin = win; break; }
    }

    self.foundCallView = found;
    self.foundClass = found ? ZalovrClassNameOf(found) : nil;

    UIWindow *target = foundWin ?: [self bestWindow];
    self.captureTarget = target ? target.rootViewController.view : nil;

    if (self.foundClass) {
        self.badge.text = [NSString stringWithFormat:@"● CALL: %@\n[REC] tap to start/stop", self.foundClass];
    } else {
        NSMutableArray *names = [NSMutableArray array];
        [self collectSample:names from:[self bestWindow].rootViewController.view depth:1];
        NSString *s = names.count ? [names componentsJoinedByString:@" / "] : @"(main)";
        self.badge.text = [NSString stringWithFormat:@"top view: %@\n[REC] tap to record", s];
    }
}

- (void)refreshButton {
    if (!self.recButton) return;
    self.recButton.titleLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
    [self.recButton setTitle:self.recording ? @"STOP" : @"REC" forState:UIControlStateNormal];
}

- (void)onHudTick {
    if (!self.recording || !self.startedAt) return;
    int sec = (int)-[self.startedAt timeIntervalSinceNow];
    self.badge.text = [NSString stringWithFormat:@"●●● %02d:%02d\n%@", sec / 60, sec % 60, self.foundClass ?: @"main"];
}

- (void)toggle { if (self.recording) [self stopRec]; else [self startRec]; }

// Dump the on-screen view tree to a text file and offer to share it.
- (void)logDump {
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"ZalovR view dump — %@", [NSDate date].description];
    [s appendFormat:@"\nDetected call class: %@\n", self.foundClass ?: @"(none)"];
    for (UIWindow *w in [self appWindows]) {
        [s appendFormat:@"\n=== WINDOW %@ (hidden=%d) ===\n",
         [ZalovrClassNameOf(w) stringByAppendingString:[NSString stringWithFormat:@" lvl=%ld", (long)w.windowLevel]],
         (int)w.isHidden];
        [self dumpView:[self dumpRootOf:w] into:s depth:0];
    }
    NSString *d = [NSHomeDirectory() stringByAppendingPathComponent:@"ZalovR"];
    [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:NULL];
    NSURL *url = [NSURL fileURLWithPath:[d stringByAppendingPathComponent:@"ZalovR_viewdump.txt"]];
    @try { [s writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:NULL]; }
    @catch (NSException *e) {}
    [self presentShareForURL:url];
}

- (UIView *)dumpRootOf:(UIWindow *)w { return w.rootViewController.view ?: w; }

- (void)dumpView:(UIView *)v into:(NSMutableString *)s depth:(int)depth {
    if (!v || depth > 6) return;
    for (UIView *c in v.subviews) {
        NSString *n = ZalovrClassNameOf(c);
        if (n.length == 0) continue;
        [s appendFormat:@"%@  %@  frame=%@\n", [@" " stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0],
         n, NSStringFromCGRect(c.frame)];
        [self dumpView:c into:s depth:depth + 1];
    }
}

#pragma mark - record

- (void)startRec {
    if (self.recording) return;
    UIView *rec = self.captureTarget ?: [self bestWindow].rootViewController.view;
    if (!rec) return;
    self.captureTarget = rec;

    int W = (int)(rec.bounds.size.width), H = (int)(rec.bounds.size.height);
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
        @try {
            CGContextSaveGState(ctx);
            [layer renderInContext:ctx];
            CGContextRestoreGState(ctx);
        } @catch (NSException *e) {}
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
    UIViewController *root = [self bestWindow].rootViewController;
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
