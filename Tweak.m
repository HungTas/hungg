// ZalovR — manual video-call recorder (runs alongside ZolaRK, no shared code)
//
// Internal audio capture ("bên trong"): taps AVAudioEngine's output node to
// grab the other party's voice as the app plays it (no speakerphone), encodes
// it to AAC in-process, and muxes it into the MP4 alongside the screen video.
// A microphone track is kept as a guaranteed fallback so the file always has
// usable audio even if the in-process encoder is unavailable.
//
// Detection walks each UIWindow (catches overlay call UI such as
// ZaloCallView attached straight to the window). The badge shows the
// detected class name for diagnosis. All render/encode/capture steps are
// wrapped so a failure degrades, never crashes.
//
// Plain dylib + ObjC runtime. No CydiaSubstrate/ElleKit/Theos.

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AVFAudio/AVFAudio.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>

static const int kVideoFps = 24;
static const double kAudioRate = 44100.0;

static const char *kCallHints[] = {
    "zolocallview", "groupcall", "backgroundvideocall",
    "callview", "rtccall", "videochat", "call"
};

// ---- in-process engine capture (remote-side audio) ----
static AVAudioEngine *gEngineRef = nil;

@interface AVAudioEngine (ZalovRTap)
- (void)zalovrStartHook;
@end

@implementation AVAudioEngine (ZalovRTap)
- (void)zalovrStartHook {
    gEngineRef = (AVAudioEngine *)self;
    @try { [self zalovrStartHook]; } @catch (NSException *e) {}
}
@end

// AudioToolbox AAC encoder + resample caches (touched only on the writer queue).
static AudioConverterRef gAacEnc = NULL;
static CMAudioFormatDescriptionRef gAacFmt = NULL;
static BOOL gAacReady = NO;

static void ZalovrEnsureAac(void) {
    if (gAacReady || gAacEnc) return;
    @try {
        AudioStreamBasicDescription src = {0};
        src.mSampleRate = kAudioRate;
        src.mFormatID = kAudioFormatLinearPCM;
        src.mFormatFlags = kAudioFormatFlagIsFloat;
        src.mChannelsPerFrame = 1;
        src.mBitsPerChannel = 32;
        src.mBytesPerFrame = 4;
        src.mFramesPerPacket = 1;

        AudioStreamBasicDescription dst = {0};
        dst.mSampleRate = kAudioRate;
        dst.mFormatID = kAudioFormatMPEG4AAC;
        dst.mFormatFlags = kAudioFormatFlagsMPEG4AAC;
        dst.mChannelsPerFrame = 1;
        dst.mBitsPerSample = 16;
        dst.mFramesPerPacket = 1;

        if (AudioConverterNew(&src, &dst, &gAacEnc) == noErr && gAacEnc) {
            CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &dst,
                                           kAudioSubType_MPEG4AAC,
                                           NULL, 0, NULL, 0, NULL, &gAacFmt);
            gAacReady = (gAacFmt != NULL);
        }
    } @catch (NSException *e) { gAacReady = NO; }
}

static void ZalovrTeardownAac(void) {
    if (gAacEnc) { AudioConverterDispose(gAacEnc); gAacEnc = NULL; }
    if (gAacFmt) { CFRelease(gAacFmt); gAacFmt = NULL; }
    gAacReady = NO;
}

@interface ZalovREngine : NSObject <AVCaptureAudioDataOutputSampleBufferDelegate>
@property (nonatomic, strong) AVAssetWriter *writer;
@property (nonatomic, strong) AVAssetWriterInput *videoInput;
@property (nonatomic, strong) AVAssetWriterInputPixelBufferAdaptor *videoAdaptor;
@property (nonatomic, strong) AVAssetWriterInput *audioInput;    // mic (fallback)
@property (nonatomic, strong) AVAssetWriterInput *remoteInput;   // in-process
@property (nonatomic, strong) AVCaptureSession *cap;
@property (nonatomic, strong) AVCaptureAudioDataOutput *audioOut;
@property (nonatomic, strong) NSTimer *captureTimer;
@property (nonatomic, strong) NSTimer *scanTimer;
@property (nonatomic, strong) NSTimer *hudTimer;
@property (nonatomic, weak)   UIView *captureView;
@property (nonatomic, strong) UIWindow *hudWindow;
@property (nonatomic, strong) UIButton *recButton;
@property (nonatomic, strong) UILabel *badge;
@property (nonatomic, assign) BOOL recording;
@property (nonatomic, assign) BOOL remoteTapped;
@property (nonatomic, assign) BOOL remoteDead;
@property (nonatomic, assign) int64_t frameIndex;
@property (nonatomic, assign) int64_t remoteFrames;
@property (nonatomic, strong) AVAudioConverter *resampler;
@property (nonatomic, strong) AVAudioFormat *stdAudioFormat;
@property (nonatomic, strong) dispatch_queue_t writerQueue;
@property (nonatomic, strong) dispatch_queue_t capQueue;
@property (nonatomic, strong) NSURL *outURL;
@property (nonatomic, strong) NSDate *startedAt;
@property (nonatomic, copy)   NSString *detectedClass;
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
        self.scanTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self
                              selector:@selector(scanForCall) userInfo:nil repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:self.scanTimer forMode:NSRunLoopCommonModes];
    });
}

#pragma mark - detect the video-call screen

- (NSArray<UIWindow *> *)allWindows {
    NSMutableArray *out = [NSMutableArray array];
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in [(UIWindowScene *)scene windows])
            if (![out containsObject:w]) [out addObject:w];
    }
    return out;
}

- (UIView *)findCallViewIn:(UIView *)v {
    for (UIView *c in v.subviews) {
        NSString *n = [NSStringFromClass([c class]) lowercaseString];
        for (size_t i = 0; i < sizeof(kCallHints) / sizeof(kCallHints[0]); i++) {
            if ([n containsString:[NSString stringWithUTF8String:kCallHints[i]]]) return c;
        }
        UIView *deep = [self findCallViewIn:c];
        if (deep) return deep;
    }
    return nil;
}

- (void)scanForCall {
    if (self.recording) {
        if (self.hudWindow) self.captureView = self.hudWindow;
        return;
    }
    UIView *foundView = nil;
    UIWindow *foundWindow = nil;
    for (UIWindow *win in [self allWindows]) {
        if (win.isHidden || win.alpha < 0.05) continue;
        UIView *m = [self findCallViewIn:win];
        if (m) { foundView = m; foundWindow = win; break; }
    }
    if (foundView && foundWindow) {
        self.hudWindow = foundWindow;
        self.detectedClass = NSStringFromClass([foundView class]);
        self.captureView = foundWindow; // record the whole window incl. overlays
        [self showHUD];
    } else {
        [self hideHUD];
    }
}

#pragma mark - HUD

- (void)showHUD {
    UIWindow *win = self.hudWindow;
    if (!win) return;
    if (!self.recButton) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.layer.cornerRadius = 28; b.backgroundColor = [UIColor systemRedColor];
        b.alpha = 0.92; [b addTarget:self action:@selector(toggle) forControlEvents:UIControlEventTouchUpInside];
        self.recButton = b;
        self.badge = [UILabel new];
        self.badge.numberOfLines = 2; self.badge.textAlignment = NSTextAlignmentCenter;
        self.badge.textColor = [UIColor whiteColor];
        self.badge.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
        self.badge.backgroundColor = [UIColor colorWithWhite:0 alpha:0.6];
        self.badge.layer.cornerRadius = 10;
    }
    CGFloat maxX = win.bounds.origin.x + win.bounds.size.width;
    CGFloat maxY = win.bounds.origin.y + win.bounds.size.height;
    self.recButton.frame = CGRectMake(maxX - 60, maxY - 180, 56, 56);
    if (self.recButton.superview != win) [win addSubview:self.recButton];
    self.badge.text = [NSString stringWithFormat:@"REC (in)\n%@", self.detectedClass ?: @"?"];
    self.badge.frame = CGRectMake(12, 60, 190, 40);
    if (self.badge.superview != win) [win addSubview:self.badge];
    [self refreshButton];
}

- (void)hideHUD {
    [self.recButton removeFromSuperview];
    [self.badge removeFromSuperview];
    self.captureView = nil; self.hudWindow = nil; self.detectedClass = nil;
}

- (void)refreshButton {
    if (!self.recButton) return;
    self.recButton.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    [self.recButton setTitle:self.recording ? @"STOP" : @"REC" forState:UIControlStateNormal];
}

- (void)onHudTick {
    if (!self.recording || !self.startedAt) {
        self.badge.text = [NSString stringWithFormat:@"REC (in)\n%@", self.detectedClass ?: @""];
        return;
    }
    int sec = (int)-[self.startedAt timeIntervalSinceNow];
    self.badge.text = [NSString stringWithFormat:@"● %02d:%02d\n%@", sec / 60, sec % 60, self.detectedClass ?: @""];
}

- (void)toggle { if (self.recording) [self stopRec]; else [self startRec]; }

#pragma mark - record

- (void)startRec {
    if (self.recording) return;
    UIView *root = self.captureView;
    if (!root) return;
    self.captureView = root;

    int W = (int)(root.bounds.size.width), H = (int)(root.bounds.size.height);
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
        (id)AVSampleRateKey: @(44100),
        (id)AVNumberOfChannelsKey: @1,
    };
    self.audioInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:aus];
    self.audioInput.expectsMediaDataInRealTime = YES;
    [self.writer addInput:self.audioInput];

    self.remoteInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:[aus copy]];
    self.remoteInput.expectsMediaDataInRealTime = YES;
    @try { [self.writer addInput:self.remoteInput]; }
    @catch (NSException *e) { self.remoteInput = nil; }

    @try {
        dispatch_sync(self.writerQueue, ^{
            @try {
                [self.writer startWriting];
                [self.writer startSessionAtSourceTime:kCMTimeZero];
            } @catch (NSException *e) {}
        });
    } @catch (NSException *e) {}

    @try { [self startAudio]; } @catch (NSException *e) {}
    @try { [self startRemoteTap]; } @catch (NSException *e) {}

    self.frameIndex = 0; self.remoteFrames = 0; self.startedAt = [NSDate date];
    self.remoteDead = NO; self.resampler = nil; self.stdAudioFormat = nil;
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

// In-process remote-audio tap: capture what the app itself plays (the other
// party's voice) without speakerphone. Silent no-op if the engine is absent.
- (void)startRemoteTap {
    if (!gEngineRef) return;
    @try {
        [gEngineRef.outputNode installTapOnBus:0 bufferSize:2048 format:nil
            block:^(AVAudioPCMBuffer *pcm, AVAudioTime *when) {
                [ZalovREngine shared appendRemote:pcm];
            }];
        self.remoteTapped = YES;
    } @catch (NSException *e) {
        self.remoteTapped = NO;
        self.remoteDead = YES;
    }
}

// Tap -> resample to 44.1k mono float -> encode to AAC -> in-process input.
// Any failure disables the remote track; the mic input keeps the file valid.
- (void)appendRemote:(AVAudioPCMBuffer *)pcm {
    if (!self.recording || !self.remoteInput || self.remoteDead) return;
    if (!pcm || pcm.frameLength == 0 || !pcm.format) return;
    dispatch_async(self.writerQueue, ^{
        @try {
            ZalovrEnsureAac();
            if (!gAacReady || !gAacEnc || !gAacFmt) { self.remoteDead = YES; return; }

            if (!self.stdAudioFormat)
                self.stdAudioFormat = [AVAudioFormat standardFormatWithSampleRate:44100 channels:1];
            if (!self.stdAudioFormat) { self.remoteDead = YES; return; }

            if (!self.resampler) {
                NSError *ce = nil;
                self.resampler = [[AVAudioConverter alloc] initFromFormat:pcm.format toFormat:self.stdAudioFormat error:&ce];
                if (!self.resampler) { self.remoteDead = YES; return; }
            }

            AVAudioBuffer *inBl = [AVAudioBuffer bufferWithPCMBuffer:pcm];
            double ratio = (pcm.format.sampleRate > 0) ? (44100.0 / pcm.format.sampleRate) : 1.0;
            AVAudioFrameCount cap = (AVAudioFrameCount)(pcm.frameLength * ratio) + 32;
            AVAudioPCMBuffer *outBl = [AVAudioPCMBuffer pcmBufferWithFormat:self.stdAudioFormat frameCapacity:cap error:NULL];
            if (!outBl) { self.remoteDead = YES; return; }
            AVAudioConverterInputBlock block = ^AVAudioBuffer *(AVAudioFrameCount off, BOOL *atEnd) {
                *atEnd = NO; return inBl;
            };
            AVAudioFrameOffset consumed = 0;
            [self.resampler convertInputFromBlock:block withInputOffset:0 inputError:NULL
                             toOutputBuffer:&outBl consumedInput:&consumed outputStatus:NULL];
            if (outBl.frameLength == 0 || !outBl.floatChannelData[0]) return;

            UInt8 bytes[8192];
            AudioBufferList abl;
            abl.mNumberOfBuffers = 1;
            abl.mBuffers[0].mData = outBl.floatChannelData[0];
            abl.mBuffers[0].mDataByteSize = (UInt32)outBl.frameLength * sizeof(float);
            UInt32 inN = (UInt32)outBl.frameLength;
            UInt32 outN = sizeof(bytes);
            if (AudioConverterFillBuffer(gAacEnc, &abl, &inN, bytes, &outN, NULL) != noErr || outN == 0)
                return;

            int64_t base = self.remoteFrames;
            self.remoteFrames += (int64_t)outBl.frameLength;

            CMSampleBufferRef sb = NULL;
            CMItemCount sampleCount = 1;
            if (CMSampleBufferCreate(kCFAllocatorDefault, gAacFmt,
                                     false, false,
                                     CMTimeMake(base, 44100),
                                     CMTimeMake((int64_t)outBl.frameLength, 44100),
                                     1, &sampleCount,
                                     0, NULL,
                                     0, NULL,
                                     &sb) != noErr || !sb)
                return;
            CMSampleBufferDataBufferRef db = NULL;
            if (CMSampleBufferCreateDataBuffer(kCFAllocatorDefault, sb, bytes, (CFIndex)outN,
                                               NULL, NULL, &db) != noErr) {
                CFRelease(sb); return;
            }
            @try {
                if ([self.remoteInput isReadyForMoreMediaData])
                    [self.remoteInput appendSampleBuffer:sb];
            } @catch (NSException *e) {}
            CFRelease(sb);
        } @catch (NSException *e) { self.remoteDead = YES; }
    });
}

- (void)onTick {
    UIView *v = self.captureView;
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
        self.recButton.alpha = 0; self.badge.alpha = 0;
        @try {
            CGContextSaveGState(ctx);
            [layer renderInContext:ctx];
            CGContextRestoreGState(ctx);
        } @catch (NSException *e) {}
        self.recButton.alpha = 1; self.badge.alpha = 1;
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
    if (self.remoteTapped && gEngineRef) {
        @try { [gEngineRef.outputNode removeTapOnBus:0]; } @catch (NSException *e) {}
    }
    self.remoteTapped = NO;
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
            if (self.remoteInput) [self.remoteInput markAsFinished];
            [self.writer finishWritingWithCompletionHandler:^(void) {
                BOOL ok = (self.writer.status == AVAssetWriterStatusCompleted);
                NSURL *savedURL = self.outURL;
                ZalovrTeardownAac();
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
    self.audioInput = nil; self.remoteInput = nil; self.cap = nil; self.audioOut = nil;
    self.resampler = nil; self.stdAudioFormat = nil;
}

- (NSURL *)outputURL {
    NSString *d = [NSHomeDirectory() stringByAppendingPathComponent:@"ZalovR"];
    [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:NULL];
    NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"yyyyMMdd_HHmmss";
    return [NSURL fileURLWithPath:[d stringByAppendingPathComponent:[NSString stringWithFormat:@"ZalovR_%@.mp4", [f stringFromDate:[NSDate date]]]]];
}

- (void)presentShareForURL:(NSURL *)url {
    UIViewController *root = nil;
    for (UIWindow *w in [self allWindows]) { if (w.rootViewController) { root = w.rootViewController; break; } }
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
    Class eng = NSClassFromString(@"AVAudioEngine");
    if (eng) {
        Method a = class_getInstanceMethod(eng, @selector(start));
        Method b = class_getInstanceMethod(eng, @selector(zalovrStartHook));
        if (a && b) method_exchangeImplementations(a, b);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [[ZalovREngine shared] start];
    });
}
