// ZaloVR — manual video-call recorder (runs alongside ZolaRK, no shared code)
// Plain dylib + ObjC runtime. No CydiaSubstrate/ElleKit/Theos.
// Inject into the sideloaded IPA exactly like ZolaRK's dylib.

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AVFAudio/AVFAudio.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>

static const int kVideoFps = 24;
static const char *kCallHints[] = { "videocall", "rtccall", "videocalling", "callview", "call" };

@interface ZaloVREngine : NSObject <AVCaptureAudioDataOutputSampleBufferDelegate>
@property (nonatomic, strong) AVAssetWriter *writer;
@property (nonatomic, strong) AVAssetWriterInput *videoInput;
@property (nonatomic, strong) AVAssetWriterInputPixelBufferAdaptor *videoAdaptor;
@property (nonatomic, strong) AVAssetWriterInput *audioInput;
@property (nonatomic, strong) AVCaptureSession *cap;
@property (nonatomic, strong) AVCaptureAudioDataOutput *audioOut;
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic, strong) NSTimer *scanTimer;
@property (nonatomic, strong) NSTimer *hudTimer;
@property (nonatomic, weak)   UIView *captureView;
@property (nonatomic, strong) UIWindow *hudWindow;
@property (nonatomic, strong) UIButton *recButton;
@property (nonatomic, strong) UILabel *badge;
@property (nonatomic, strong) UILabel *toast;
@property (nonatomic, assign) BOOL recording;
@property (nonatomic, assign) BOOL callFound;
@property (nonatomic, assign) int64_t frameIndex;
@property (nonatomic, strong) dispatch_queue_t writerQueue;
@property (nonatomic, strong) dispatch_queue_t capQueue;
@property (nonatomic, strong) NSURL *outURL;
@property (nonatomic, strong) NSDate *startedAt;
@end

@implementation ZaloVREngine

+ (instancetype)shared {
    static ZaloVREngine *s; static dispatch_once_t t;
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

#pragma mark - startup

- (void)start {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self.boot];
    });
}

- (void)boot {
    self.scanTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self
                      selector:@selector(scanForCall) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.scanTimer forMode:NSRunLoopCommonModes];
}

#pragma mark - detect the video-call screen

- (UIWindow *)callWindow {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return [UIApplication sharedApplication].keyWindow;
#pragma clang diagnostic pop
}

- (BOOL)treeHasCall:(UIView *)v {
    for (UIView *c in v.subviews) {
        NSString *n = [NSStringFromClass([c class]) lowercaseString];
        for (const char *h in kCallHints) {
            if ([n containsString:[NSString stringWithUTF8String:h]]) { [self logView:c]; return YES; }
        }
        if ([self treeHasCall:c]) return YES;
    }
    return NO;
}

- (NSArray<UIWindow *> *)allWindows {
    NSMutableArray *out = [NSMutableArray array];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray *wins = [UIApplication sharedApplication].windows;
#pragma clang diagnostic pop
    if ([wins count]) { [out addObjectsFromArray:wins]; return out; }
    for (UIWindow *w in [self callWindow].windowScene.windows) [out addObject:w];
    return out;
}

- (void)scanForCall {
    UIView *foundRoot = nil;
    for (UIWindow *win in [self allWindows]) {
        if (win.rootView && [self treeHasCall:win.rootView]) { foundRoot = win.rootView; self.hudWindow = win; break; }
    }
    if (foundRoot) {
        self.captureView = foundRoot;
        [self showHUDInWindow:self.hudWindow];
    } else {
        [self hideHUD];
    }
}

#pragma mark - HUD (the floating REC button)

- (void)showHUDInWindow:(UIWindow *)win {
    if (!self.recButton) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.layer.cornerRadius = 28; b.backgroundColor = [UIColor systemRedColor];
        b.alpha = 0.92; [b addTarget:self action:@selector(toggle) forControlEvents:UIControlEventTouchUpInside];
        self.recButton = b;
        self.badge = [UILabel new];
        self.badge.textAlignment = NSTextAlignmentCenter; self.badge.textColor = [UIColor whiteColor];
        self.badge.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        self.badge.layer.cornerRadius = 10; self.badge.layer.backgroundColor = [UIColor colorWithWhite:0 alpha:0.6].CGColor;
        self.toast = [UILabel new];
        self.toast.textAlignment = NSTextAlignmentCenter; self.toast.textColor = [UIColor whiteColor];
        self.toast.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        self.toast.alpha = 0;
        self.toast.layer.cornerRadius = 12; self.toast.layer.backgroundColor = [UIColor colorWithWhite:0 alpha:0.7].CGColor;
    }
    CGRect wf = win.bounds;
    self.recButton.frame = CGRectMake(wf.size.width - 60, wf.size.height - 180, 56, 56);
    [win addSubview:self.recButton];
    self.badge.frame = CGRectMake(12, wf.maxY - 48, 78, 20);
    [win addSubview:self.badge];
    [self refreshButton];
}

- (void)hideHUD {
    [self.recButton removeFromSuperview];
    [self.badge removeFromSuperview];
    self.callFound = NO;
}

- (void)refreshButton {
    self.recButton.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    [self.recButton setTitle:self.recording ? @"STOP" : @"REC" forState:UIControlStateNormal];
    self.badge.backgroundColor = self.recording ? [UIColor systemRedColor] : [UIColor colorWithWhite:0 alpha:0.6];
}

- (void)onHudTick {
    if (!self.recording || !self.startedAt) { self.badge.text = @"REC"; return; }
    int sec = (int)-[self.startedAt timeIntervalSinceNow];
    int m = sec / 60, s = sec % 60;
    self.badge.text = [NSString stringWithFormat:@"● %02d:%02d", m, s];
}

- (void)toggle {
    if (self.recording) [self stopRec]; else [self startRec];
}

#pragma mark - record

- (void)startRec {
    if (self.recording) return;
    UIWindow *win = [self callWindow];
    UIView *root = self.captureView ?: (win ? win.rootView : nil);
    if (!root) { [self toast:@"No screen to record"]; return; }
    self.captureView = root;

    int W = (int)(root.bounds.size.width), H = (int)(root.bounds.size.height);
    W = (W / 2) * 2; H = (H / 2) * 2; if (W < 320) W = 320; if (H < 320) H = 320;

    NSError *e = nil;
    self.outURL = [self outputURL];
    self.writer = [[AVAssetWriter alloc] initWithURL:self.outURL fileType:AVFileTypeMPEG4 error:&e];
    if (!self.writer) { [self toast:@"Can't create file"]; return; }

    NSDictionary *vs = @{
        (id)kCMAVVideoWidthKey: @((int)W),
        (id)kCMAVVideoHeightKey: @((int)H),
        (id)kCMAVVideoCodecKey: @"avc1",
        (id)kCMAVVideoExpectedSourceFrameRateKey: @kVideoFps,
        (id)kCMAVVideoAverageBitRateKey: @12000000,
        (id)kCMAVVideoMaxKeyFrameInterval: @2,
    };
    self.videoInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:vs];
    self.videoInput.expectsMediaDataInRealtime = YES;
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
        (id)AVEncoderAudioBitRateKey: @96000,
    };
    self.audioInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:aus];
    self.audioInput.expectsMediaDataInRealtime = YES;
    [self.writer addInput:self.audioInput];

    dispatch_async(self.writerQueue, ^{
        [self.writer startWriting];
        [self.writer startSessionAtSourceTime:kCMTimeZero];
    });

    [self startAudio];
    self.frameIndex = 0; self.startedAt = [NSDate date];
    self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(onTick)];
    self.link.preferredFrameRate = kVideoFps;
    [[NSRunLoop mainRunLoop] addObserver:self.link forMode:NSRunLoopCommonModes];
    self.hudTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self
                     selector:@selector(onHudTick) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.hudTimer forMode:NSRunLoopCommonModes];
    self.recording = YES;
    [self refreshButton];
    [self toast:@"● REC  (mở loa ngoài để thu cả 2 chiều)"];
}

- (void)startAudio {
    NSError *err = nil;
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    [sess setCategory:AVAudioSessionCategoryPlayAndRecord
                mode:AVAudioSessionModeMeasurement
             options:AVAudioSessionCategoryOptionMixWithOthers error:nil];
    [sess setActive:YES error:nil];

    self.cap = [[AVCaptureSession alloc] init];
    [self.cap beginConfiguration];
    [self.cap setSessionPreset:AVCaptureSessionPresetLow];
    AVCaptureDeviceInput *in = [[AVCaptureDeviceInput alloc]
                                initWithDevice:[AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio]
                                error:&err];
    if (in) [self.cap addInput:in];
    self.audioOut = [[AVCaptureAudioDataOutput alloc] init];
    if ([self.cap canAddOutput:self.audioOut]) {
        [self.cap addOutput:self.audioOut];
        [self.audioOut setSampleBufferDelegate:self queue:self.writerQueue];
    }
    [self.cap commitConfiguration];
    dispatch_async(self.capQueue, ^{ [self.cap startRunning]; });
}

- (void)onTick {
    UIView *v = self.captureView;
    CALayer *layer = self.hudWindow ? self.hudWindow.layer : (v ? v.layer : nil);
    if (!v || !self.recording || !layer) return;
    int W = (int)(v.bounds.size.width), H = (int)(v.bounds.size.height);
    W = (W / 2) * 2; H = (H / 2) * 2;
    CVPixelBufferPoolRef pool = self.videoAdaptor.pixelBufferPool;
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
        self.recButton.alpha = 0; self.badge.alpha = 0;
        CGContextSaveGState(ctx);
        [layer renderInContext:ctx];
        CGContextRestoreGState(ctx);
        self.recButton.alpha = 1; self.badge.alpha = 1;
        CGContextRelease(ctx);
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    int64_t ts = self.frameIndex++;
    CVPixelBufferRef keep = pb;
    dispatch_async(self.writerQueue, ^{
        if (self.videoAdaptor && [self.videoAdaptor pixelBufferReadyForMoreVideoSamples])
            [self.videoAdaptor appendPixelBuffer:keep withPresentationTime:CMTimeMake(ts, kVideoFps)];
        CVPixelBufferRelease(keep);
    });
}

- (void)captureOutput:(AVCaptureOutput *)out
 didOutputSampleBuffer:(CMSampleBufferRef)sb
 fromConnection:(AVCaptureConnection *)conn {
    if (self.recording && self.audioInput &&
        [self.audioInput isReadyForMoreMediaData]) {
        [self.audioInput appendSampleBuffer:sb];
    }
}

- (void)stopRec {
    if (!self.recording) return;
    self.recording = NO;
    [self.hudTimer invalidate];
    [self.link invalidate];
    [self startStopAudio];
    dispatch_async(self.writerQueue, ^{
        [self.videoInput markAsFinished];
        [self.audioInput markAsFinished];
        [self.writer finishWritingWithCompletionHandler:^(BOOL ok) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self resetEngine];
                if (ok && self.outURL)
                    [self toast:@"Đã lưu: " + [self.outURL lastPathComponent]];
                [self logMsg:@"saved " + self.outURL.absoluteString];
            });
        }];
    });
    [self refreshButton];
}

- (void)startStopAudio {
    dispatch_async(self.capQueue, ^{
        [self.cap stopRunning];
        [self.cap removeOutput:self.audioOut];
        [self.cap removeInput:self.cap.inputs.firstObject];
        self.audioOut = nil;
    });
}

- (void)resetEngine {
    self.writer = nil; self.videoInput = nil; self.videoAdaptor = nil;
    self.audioInput = nil; self.cap = nil; self.audioOut = nil;
    self.link = nil; self.outURL = nil; self.startedAt = nil;
}

- (void)toast:(NSString *)s {
    [self.toast removeFromSuperview];
    UILabel *l = [UILabel new]; l.text = s; l.textAlignment = NSTextAlignmentCenter;
    l.textColor = [UIColor whiteColor]; l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.75]; l.layer.cornerRadius = 10;
    l.layer.masksToBounds = YES; [l sizeToFit]; l.frame = CGRectMake(12, 12, l.frame.size.width + 16, l.frame.size.height + 12);
    [self.hudWindow addSubview:l];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [UIView animateWithDuration:0.5 animations:^{ l.alpha = 0; }
                         completion:^(BOOL _f){ [l removeFromSuperview]; }];
    });
}

- (NSURL *)outputURL {
    NSString *d = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ZaloVR"];
    [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"yyyyMMdd_HHmmss";
    return [NSURL fileURLWithPath:[d stringByAppendingPathComponent:[NSString stringWithFormat:@"ZaloVR_%@.mp4", [f stringFromDate:[NSDate date]]]]];
}

#pragma mark - debug log

- (void)logView:(UIView *)v {
    [self logMsg:[NSString stringWithFormat:@"match: %@ (super=%@)",
                  NSStringFromClass([v class]), NSStringFromClass([v.superclass class])]];
}

- (void)logMsg:(NSString *)line {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ZaloVR_log.txt"];
    NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"HH:mm:ss";
    NSString *stamp = [NSString stringWithFormat:@"[%@] %@\n", [f stringFromDate:[NSDate date]], line];
    [stamp appendToFile:path encoding:NSUTF8StringEncoding error:nil];
}

@end

__attribute__((constructor))
static void ZalovrEntry(void) {
    [ZaloVREngine shared];
    [ZaloVREngine shared].recButton = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        [ZaloVREngine shared start];
    });
}
