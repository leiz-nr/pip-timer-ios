// PiPTimer — achromatic PiP countdown / pomodoro / stopwatch.
// Single-file Objective-C + UIKit. Builds with Xcode (GitHub Actions)
// and with clang+lld against minimal SDK stubs (tools/build-local.sh).

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <UserNotifications/UserNotifications.h>
#import <AudioToolbox/AudioToolbox.h>
#import <math.h>
#import <string.h>
#import <stdlib.h>

static NSString * const kNotifyID = @"piptimer.finish";

// ---------------------------------------------------------------- state

typedef NS_ENUM(NSInteger, PTMode) { PTModeTimer = 0, PTModePomodoro = 1, PTModeStopwatch = 2 };
typedef NS_ENUM(NSInteger, PTPhase) { PTPhaseFocus = 0, PTPhaseBreak = 1, PTPhaseLongBreak = 2 };

@interface PTState : NSObject
@property (nonatomic) PTMode mode;
// countdown timer
@property (nonatomic) NSTimeInterval timerDuration;   // selected preset seconds
@property (nonatomic, strong) NSDate *timerEnd;       // nil when not running
@property (nonatomic) NSTimeInterval timerPaused;     // remaining when paused, -1 = idle
@property (nonatomic) BOOL timerFinished;
// pomodoro
@property (nonatomic) PTPhase phase;
@property (nonatomic) NSInteger cycle;                // completed focus sessions in set
@property (nonatomic, strong) NSDate *phaseEnd;
@property (nonatomic) NSTimeInterval phasePaused;     // -1 = idle
@property (nonatomic) BOOL longBreakEnabled;
// stopwatch
@property (nonatomic, strong) NSDate *swStart;
@property (nonatomic) NSTimeInterval swAccumulated;
- (void)save;
- (void)load;
@end

@implementation PTState
- (instancetype)init {
    if ((self = [super init])) {
        _mode = PTModeTimer;
        _timerDuration = 25 * 60;
        _timerPaused = -1;
        _phase = PTPhaseFocus;
        _phasePaused = -1;
        _longBreakEnabled = YES;
    }
    return self;
}
- (void)save {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setInteger:self.mode forKey:@"mode"];
    [d setDouble:self.timerDuration forKey:@"timerDuration"];
    [d setObject:self.timerEnd forKey:@"timerEnd"];
    [d setDouble:self.timerPaused forKey:@"timerPaused"];
    [d setBool:self.timerFinished forKey:@"timerFinished"];
    [d setInteger:self.phase forKey:@"phase"];
    [d setInteger:self.cycle forKey:@"cycle"];
    [d setObject:self.phaseEnd forKey:@"phaseEnd"];
    [d setDouble:self.phasePaused forKey:@"phasePaused"];
    [d setBool:self.longBreakEnabled forKey:@"longBreak"];
    [d setObject:self.swStart forKey:@"swStart"];
    [d setDouble:self.swAccumulated forKey:@"swAccumulated"];
}
- (void)load {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if ([d objectForKey:@"mode"] == nil) return;
    self.mode = [d integerForKey:@"mode"];
    self.timerDuration = [d doubleForKey:@"timerDuration"];
    if (self.timerDuration <= 0) self.timerDuration = 25 * 60;
    self.timerEnd = [d objectForKey:@"timerEnd"];
    self.timerPaused = [d doubleForKey:@"timerPaused"];
    self.timerFinished = [d boolForKey:@"timerFinished"];
    self.phase = [d integerForKey:@"phase"];
    self.cycle = [d integerForKey:@"cycle"];
    self.phaseEnd = [d objectForKey:@"phaseEnd"];
    self.phasePaused = [d doubleForKey:@"phasePaused"];
    self.longBreakEnabled = [d boolForKey:@"longBreak"];
    self.swStart = [d objectForKey:@"swStart"];
    self.swAccumulated = [d doubleForKey:@"swAccumulated"];
}
@end

static NSTimeInterval PTPhaseDuration(PTPhase phase) {
    switch (phase) {
        case PTPhaseFocus: return 25 * 60;
        case PTPhaseBreak: return 5 * 60;
        case PTPhaseLongBreak: return 15 * 60;
    }
    return 25 * 60;
}
static NSString *PTPhaseName(PTPhase phase) {
    switch (phase) {
        case PTPhaseFocus: return @"集中";
        case PTPhaseBreak: return @"休憩";
        case PTPhaseLongBreak: return @"長い休憩";
    }
    return @"";
}
static NSString *PTFormatTime(NSTimeInterval t) {
    if (t < 0) t = 0;
    long total = (long)ceil(t - 0.001);
    if (t > 0 && total == 0) total = 1;
    long h = total / 3600, m = (total % 3600) / 60, s = total % 60;
    if (h > 0) return [NSString stringWithFormat:@"%ld:%02ld:%02ld", h, m, s];
    return [NSString stringWithFormat:@"%02ld:%02ld", m, s];
}

// ---------------------------------------------------------------- PiP

@interface PTPiPManager : NSObject <AVPictureInPictureControllerDelegate,
                                     AVPictureInPictureSampleBufferPlaybackDelegate>
@property (nonatomic, strong) AVSampleBufferDisplayLayer *displayLayer;
@property (nonatomic, strong) AVPictureInPictureController *controller;
@property (nonatomic, copy) NSString *lastRenderedText;
- (void)setupInView:(UIView *)hostView;
- (void)renderText:(NSString *)text subText:(NSString *)subText;
- (BOOL)startPiP;
@property (nonatomic, readonly) BOOL isPiPActive;
@end

@implementation PTPiPManager

- (void)setupInView:(UIView *)hostView {
    self.displayLayer = [[AVSampleBufferDisplayLayer alloc] init];
    self.displayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
    self.displayLayer.backgroundColor = [UIColor blackColor].CGColor;
    [hostView.layer addSublayer:self.displayLayer];

    CMTimebaseRef timebase = NULL;
    CMTimebaseCreateWithSourceClock(kCFAllocatorDefault, CMClockGetHostTimeClock(), &timebase);
    if (timebase) {
        CMTimebaseSetTime(timebase, CMTimeMakeWithSeconds(CACurrentMediaTime(), 600));
        CMTimebaseSetRate(timebase, 1.0);
        self.displayLayer.controlTimebase = timebase;
        CFRelease(timebase);
    }

    if ([AVPictureInPictureController isPictureInPictureSupported]) {
        AVPictureInPictureControllerContentSource *source =
            [[AVPictureInPictureControllerContentSource alloc]
                initWithSampleBufferDisplayLayer:self.displayLayer playbackDelegate:self];
        self.controller = [[AVPictureInPictureController alloc] initWithContentSource:source];
        self.controller.delegate = self;
        self.controller.canStartPictureInPictureAutomaticallyFromInline = YES;
    }
}

- (BOOL)isPiPActive { return self.controller.isPictureInPictureActive; }

- (BOOL)startPiP {
    if (!self.controller || !self.controller.isPictureInPicturePossible) return NO;
    [self.controller startPictureInPicture];
    return YES;
}

- (void)renderText:(NSString *)text subText:(NSString *)subText {
    NSString *key = [NSString stringWithFormat:@"%@|%@", text, subText ?: @""];
    if ([key isEqualToString:self.lastRenderedText] &&
        self.displayLayer.status == AVQueuedSampleBufferRenderingStatusRendering &&
        self.displayLayer.readyForMoreMediaData) return;
    self.lastRenderedText = key;

    const int W = 640, H = 360;
    NSDictionary *attrs = @{
        (id)kCVPixelBufferCGImageCompatibilityKey: @YES,
        (id)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    CVPixelBufferRef pb = NULL;
    CVReturn rc = CVPixelBufferCreate(kCFAllocatorDefault, W, H,
                                      kCVPixelFormatType_32BGRA,
                                      (__bridge CFDictionaryRef)attrs, &pb);
    if (rc != kCVReturnSuccess || !pb) return;
    CVPixelBufferLockBaseAddress(pb, 0);
    void *base = CVPixelBufferGetBaseAddress(pb);
    size_t bytesPerRow = CVPixelBufferGetBytesPerRow(pb);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(base, W, H, 8, bytesPerRow, cs,
        (CGBitmapInfo)(kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little));
    CGColorSpaceRelease(cs);
    if (ctx) {
        CGContextSetRGBFillColor(ctx, 0, 0, 0, 1);
        CGContextFillRect(ctx, CGRectMake(0, 0, W, H));
        CGContextTranslateCTM(ctx, 0, H);
        CGContextScaleCTM(ctx, 1, -1);
        UIGraphicsPushContext(ctx);
        UIFont *font = [UIFont monospacedDigitSystemFontOfSize:150 weight:UIFontWeightSemibold];
        NSDictionary *textAttrs = @{ NSFontAttributeName: font,
                                     NSForegroundColorAttributeName: [UIColor whiteColor] };
        CGSize size = [text sizeWithAttributes:textAttrs];
        CGFloat scale = 1.0;
        if (size.width > W - 64) scale = (W - 64) / size.width;
        if (scale < 1.0) {
            font = [UIFont monospacedDigitSystemFontOfSize:150 * scale weight:UIFontWeightSemibold];
            textAttrs = @{ NSFontAttributeName: font,
                           NSForegroundColorAttributeName: [UIColor whiteColor] };
            size = [text sizeWithAttributes:textAttrs];
        }
        CGFloat y = (H - size.height) / 2 - (subText.length ? 24 : 0);
        [text drawInRect:CGRectMake((W - size.width) / 2, y, size.width, size.height)
          withAttributes:textAttrs];
        if (subText.length) {
            UIFont *subFont = [UIFont systemFontOfSize:34 weight:UIFontWeightRegular];
            NSDictionary *subAttrs = @{ NSFontAttributeName: subFont,
                NSForegroundColorAttributeName: [UIColor colorWithWhite:0.62 alpha:1] };
            CGSize subSize = [subText sizeWithAttributes:subAttrs];
            [subText drawInRect:CGRectMake((W - subSize.width) / 2, y + size.height + 8,
                                           subSize.width, subSize.height)
                 withAttributes:subAttrs];
        }
        UIGraphicsPopContext();
        CGContextRelease(ctx);
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);

    CMVideoFormatDescriptionRef fmt = NULL;
    CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pb, &fmt);
    CMSampleTimingInfo timing;
    timing.duration = CMTimeMake(1, 1);
    CMTimebaseRef tb = self.displayLayer.controlTimebase;
    timing.presentationTimeStamp = tb ? CMTimebaseGetTime(tb)
                                      : CMTimeMakeWithSeconds(CACurrentMediaTime(), 600);
    timing.decodeTimeStamp = kCMTimeInvalid;
    CMSampleBufferRef sb = NULL;
    CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, pb, fmt, &timing, &sb);
    if (fmt) CFRelease(fmt);
    if (sb) {
        CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sb, YES);
        if (attachments && CFArrayGetCount(attachments) > 0) {
            CFMutableDictionaryRef att =
                (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
            CFDictionarySetValue(att, kCMSampleAttachmentKey_DisplayImmediately,
                                 kCFBooleanTrue);
        }
        if (self.displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed ||
            self.displayLayer.requiresFlushToResumeDecoding ||
            !self.displayLayer.readyForMoreMediaData) {
            [self.displayLayer flush];
        }
        [self.displayLayer enqueueSampleBuffer:sb];
        CFRelease(sb);
    }
    CVPixelBufferRelease(pb);
}

// AVPictureInPictureSampleBufferPlaybackDelegate
- (BOOL)pictureInPictureControllerIsPlaybackPaused:(AVPictureInPictureController *)c { return NO; }
- (CMTimeRange)pictureInPictureControllerTimeRangeForPlayback:(AVPictureInPictureController *)c {
    return CMTimeRangeMake(kCMTimeNegativeInfinity, kCMTimePositiveInfinity);
}
- (void)pictureInPictureController:(AVPictureInPictureController *)c
        didTransitionToRenderSize:(CMVideoDimensions)newRenderSize {}
- (void)pictureInPictureController:(AVPictureInPictureController *)c setPlaying:(BOOL)playing {}
@end

// ---------------------------------------------------------------- audio keep-alive

@interface PTKeepAlive : NSObject
@property (nonatomic, strong) AVAudioPlayer *player;
- (void)start;
- (void)stop;
@end

@implementation PTKeepAlive
- (void)start {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback
             withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
    [session setActive:YES error:nil];
    if (!self.player) {
        // 1 second of silent 16-bit mono PCM WAV, looped at volume 0.
        const int sampleRate = 44100, samples = 44100;
        NSMutableData *data = [NSMutableData dataWithLength:44 + samples * 2];
        unsigned char *b = data.mutableBytes;
        memcpy(b, "RIFF", 4);  *(uint32_t *)(b + 4) = 36 + samples * 2;
        memcpy(b + 8, "WAVEfmt ", 8);
        *(uint32_t *)(b + 16) = 16; *(uint16_t *)(b + 20) = 1; *(uint16_t *)(b + 22) = 1;
        *(uint32_t *)(b + 24) = sampleRate; *(uint32_t *)(b + 28) = sampleRate * 2;
        *(uint16_t *)(b + 32) = 2; *(uint16_t *)(b + 34) = 16;
        memcpy(b + 36, "data", 4); *(uint32_t *)(b + 40) = samples * 2;
        self.player = [[AVAudioPlayer alloc] initWithData:data error:nil];
        self.player.numberOfLoops = -1;
        self.player.volume = 0.0;
    }
    if (!self.player.isPlaying) [self.player play];
}
- (void)stop {
    [self.player pause];
    [[AVAudioSession sharedInstance] setActive:NO
        withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
}
@end

// ---------------------------------------------------------------- view controller

@interface PTViewController : UIViewController
@property (nonatomic, strong) PTState *state;
@property (nonatomic, strong) PTPiPManager *pip;
@property (nonatomic, strong) PTKeepAlive *keepAlive;
@property (nonatomic, strong) NSTimer *tick;
@property (nonatomic, strong) UISegmentedControl *modeControl;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *timeLabel;
@property (nonatomic, strong) UIView *progressTrack;
@property (nonatomic, strong) UIView *progressFill;
@property (nonatomic, strong) UIView *listContainer;
@property (nonatomic, strong) UIButton *primaryButton;
@property (nonatomic, strong) UIButton *resetButton;
@property (nonatomic, strong) UIButton *pipButton;
@property (nonatomic, strong) UIView *pipPreview;
@property (nonatomic, strong) NSMutableArray<UIButton *> *presetButtons;
@property (nonatomic, strong) UISwitch *longBreakSwitch;
@end

@implementation PTViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.state = [[PTState alloc] init];
    [self.state load];
    self.pip = [[PTPiPManager alloc] init];
    self.keepAlive = [[PTKeepAlive alloc] init];
    self.presetButtons = [NSMutableArray array];
    [self buildUI];
    [self restoreAfterRelaunch];
    [self refreshList];
    [self updateUI];
    self.tick = [NSTimer timerWithTimeInterval:0.2 target:self
                                      selector:@selector(onTick) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.tick forMode:NSRunLoopCommonModes];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.pip.displayLayer.frame = self.pipPreview.bounds;
    [self updateProgress];
}

// ----- UI construction (achromatic, divider lists, no cards) -----

- (UILabel *)smallLabel:(NSString *)text {
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    l.textColor = [UIColor secondaryLabelColor];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    return l;
}
- (UIView *)hairline {
    UIView *v = [[UIView alloc] init];
    v.backgroundColor = [UIColor separatorColor];
    v.translatesAutoresizingMaskIntoConstraints = NO;
    [v.heightAnchor constraintEqualToConstant:0.5].active = YES;
    return v;
}

- (void)buildUI {
    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
    ]];
    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:16],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:24],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-24],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-24],
    ]];

    self.modeControl = [[UISegmentedControl alloc]
        initWithItems:@[@"タイマー", @"ポモドーロ", @"ストップウォッチ"]];
    self.modeControl.selectedSegmentIndex = self.state.mode;
    [self.modeControl addTarget:self action:@selector(modeChanged)
               forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:self.modeControl];
    [stack setCustomSpacing:28 afterView:self.modeControl];

    self.statusLabel = [self smallLabel:@""];
    [stack addArrangedSubview:self.statusLabel];
    [stack setCustomSpacing:4 afterView:self.statusLabel];

    self.timeLabel = [[UILabel alloc] init];
    self.timeLabel.font = [UIFont monospacedDigitSystemFontOfSize:76 weight:UIFontWeightSemibold];
    self.timeLabel.textColor = [UIColor labelColor];
    self.timeLabel.textAlignment = NSTextAlignmentLeft;
    self.timeLabel.adjustsFontSizeToFitWidth = YES;
    self.timeLabel.minimumScaleFactor = 0.5;
    [stack addArrangedSubview:self.timeLabel];
    [stack setCustomSpacing:16 afterView:self.timeLabel];

    self.progressTrack = [[UIView alloc] init];
    self.progressTrack.backgroundColor = [UIColor separatorColor];
    self.progressTrack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.progressTrack.heightAnchor constraintEqualToConstant:2].active = YES;
    self.progressFill = [[UIView alloc] init];
    self.progressFill.backgroundColor = [UIColor labelColor];
    [self.progressTrack addSubview:self.progressFill];
    [stack addArrangedSubview:self.progressTrack];
    [stack setCustomSpacing:8 afterView:self.progressTrack];

    self.listContainer = [[UIView alloc] init];
    [stack addArrangedSubview:self.listContainer];
    [stack setCustomSpacing:24 afterView:self.listContainer];

    UIStackView *controls = [[UIStackView alloc] init];
    controls.axis = UILayoutConstraintAxisHorizontal;
    controls.spacing = 12;
    controls.distribution = UIStackViewDistributionFillEqually;
    self.resetButton = [self outlineButton:@"リセット" action:@selector(resetTapped)];
    self.primaryButton = [self filledButton:@"スタート" action:@selector(primaryTapped)];
    [controls addArrangedSubview:self.resetButton];
    [controls addArrangedSubview:self.primaryButton];
    [stack addArrangedSubview:controls];
    [stack setCustomSpacing:12 afterView:controls];

    self.pipButton = [self outlineButton:@"PiPで浮かべる" action:@selector(pipTapped)];
    [stack addArrangedSubview:self.pipButton];
    [stack setCustomSpacing:16 afterView:self.pipButton];

    UILabel *previewCaption = [self smallLabel:@"PiPプレビュー"];
    [stack addArrangedSubview:previewCaption];
    [stack setCustomSpacing:8 afterView:previewCaption];

    self.pipPreview = [[UIView alloc] init];
    self.pipPreview.backgroundColor = [UIColor blackColor];
    self.pipPreview.translatesAutoresizingMaskIntoConstraints = NO;
    [self.pipPreview.heightAnchor constraintEqualToAnchor:self.pipPreview.widthAnchor
                                                multiplier:9.0 / 16.0].active = YES;
    [stack addArrangedSubview:self.pipPreview];
    [self.pip setupInView:self.pipPreview];
}

- (UIButton *)filledButton:(NSString *)title action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor systemBackgroundColor] forState:UIControlStateNormal];
    b.backgroundColor = [UIColor labelColor];
    b.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    b.layer.cornerRadius = 10;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b.heightAnchor constraintEqualToConstant:52].active = YES;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}
- (UIButton *)outlineButton:(NSString *)title action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    b.backgroundColor = [UIColor clearColor];
    b.layer.borderColor = [UIColor separatorColor].CGColor;
    b.layer.borderWidth = 1;
    b.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightRegular];
    b.layer.cornerRadius = 10;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b.heightAnchor constraintEqualToConstant:52].active = YES;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

// ----- list area per mode -----

- (void)refreshList {
    for (UIView *v in [self.listContainer.subviews copy]) [v removeFromSuperview];
    [self.presetButtons removeAllObjects];
    UIStackView *list = [[UIStackView alloc] init];
    list.axis = UILayoutConstraintAxisVertical;
    list.spacing = 0;
    list.translatesAutoresizingMaskIntoConstraints = NO;
    [self.listContainer addSubview:list];
    [NSLayoutConstraint activateConstraints:@[
        [list.topAnchor constraintEqualToAnchor:self.listContainer.topAnchor],
        [list.leadingAnchor constraintEqualToAnchor:self.listContainer.leadingAnchor],
        [list.trailingAnchor constraintEqualToAnchor:self.listContainer.trailingAnchor],
        [list.bottomAnchor constraintEqualToAnchor:self.listContainer.bottomAnchor],
    ]];
    [list addArrangedSubview:[self hairline]];

    if (self.state.mode == PTModeTimer) {
        NSArray<NSNumber *> *presets = @[@5, @10, @15, @25, @50];
        for (NSNumber *min in presets) {
            [list addArrangedSubview:[self presetRow:[NSString stringWithFormat:@"%@分", min]
                                             minutes:min.doubleValue]];
            [list addArrangedSubview:[self hairline]];
        }
        [list addArrangedSubview:[self presetRow:@"カスタム…" minutes:-1]];
        [list addArrangedSubview:[self hairline]];
    } else if (self.state.mode == PTModePomodoro) {
        [list addArrangedSubview:[self infoRow:@"集中" value:@"25分" valueInset:0]];
        [list addArrangedSubview:[self hairline]];
        [list addArrangedSubview:[self infoRow:@"休憩" value:@"5分" valueInset:0]];
        [list addArrangedSubview:[self hairline]];
        UIView *row = [self infoRow:@"長い休憩（4回ごと）" value:@"15分" valueInset:64];
        self.longBreakSwitch = [[UISwitch alloc] init];
        self.longBreakSwitch.on = self.state.longBreakEnabled;
        self.longBreakSwitch.onTintColor = [UIColor labelColor];
        [self.longBreakSwitch addTarget:self action:@selector(longBreakToggled)
                       forControlEvents:UIControlEventValueChanged];
        self.longBreakSwitch.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:self.longBreakSwitch];
        [NSLayoutConstraint activateConstraints:@[
            [self.longBreakSwitch.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
            [self.longBreakSwitch.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        ]];
        [list addArrangedSubview:row];
        [list addArrangedSubview:[self hairline]];
    } else {
        [list addArrangedSubview:[self infoRow:@"経過時間を計測" value:@"" valueInset:0]];
        [list addArrangedSubview:[self hairline]];
    }
    [self updatePresetSelection];
}

- (UIButton *)presetRow:(NSString *)title minutes:(double)minutes {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.tag = (NSInteger)minutes;
    b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightRegular];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b.heightAnchor constraintEqualToConstant:52].active = YES;
    UILabel *mark = [[UILabel alloc] init];
    mark.text = @"●";
    mark.font = [UIFont systemFontOfSize:10];
    mark.textColor = [UIColor labelColor];
    mark.tag = 99;
    mark.translatesAutoresizingMaskIntoConstraints = NO;
    [b addSubview:mark];
    [NSLayoutConstraint activateConstraints:@[
        [mark.trailingAnchor constraintEqualToAnchor:b.trailingAnchor],
        [mark.centerYAnchor constraintEqualToAnchor:b.centerYAnchor],
    ]];
    [b addTarget:self action:@selector(presetTapped:) forControlEvents:UIControlEventTouchUpInside];
    [self.presetButtons addObject:b];
    return b;
}
- (UIView *)infoRow:(NSString *)title value:(NSString *)value valueInset:(CGFloat)inset {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [row.heightAnchor constraintEqualToConstant:52].active = YES;
    UILabel *t = [[UILabel alloc] init];
    t.text = title;
    t.font = [UIFont systemFontOfSize:17];
    t.textColor = [UIColor labelColor];
    t.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:t];
    UILabel *v = [[UILabel alloc] init];
    v.text = value;
    v.font = [UIFont monospacedDigitSystemFontOfSize:17 weight:UIFontWeightRegular];
    v.textColor = [UIColor secondaryLabelColor];
    v.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:v];
    [NSLayoutConstraint activateConstraints:@[
        [t.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [t.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [v.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-inset],
        [v.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
    ]];
    return row;
}
- (void)updatePresetSelection {
    for (UIButton *b in self.presetButtons) {
        BOOL selected = (b.tag > 0 && fabs(b.tag * 60 - self.state.timerDuration) < 1);
        [b viewWithTag:99].hidden = !selected;
    }
}

// ----- derived values -----

- (BOOL)isRunning {
    switch (self.state.mode) {
        case PTModeTimer: return self.state.timerEnd != nil;
        case PTModePomodoro: return self.state.phaseEnd != nil;
        case PTModeStopwatch: return self.state.swStart != nil;
    }
    return NO;
}
- (NSTimeInterval)displaySeconds {
    NSDate *now = [NSDate date];
    switch (self.state.mode) {
        case PTModeTimer:
            if (self.state.timerEnd) return MAX(0, [self.state.timerEnd timeIntervalSinceDate:now]);
            if (self.state.timerPaused >= 0) return self.state.timerPaused;
            if (self.state.timerFinished) return 0;
            return self.state.timerDuration;
        case PTModePomodoro:
            if (self.state.phaseEnd) return MAX(0, [self.state.phaseEnd timeIntervalSinceDate:now]);
            if (self.state.phasePaused >= 0) return self.state.phasePaused;
            return PTPhaseDuration(self.state.phase);
        case PTModeStopwatch: {
            NSTimeInterval t = self.state.swAccumulated;
            if (self.state.swStart) t += [now timeIntervalSinceDate:self.state.swStart];
            return t;
        }
    }
    return 0;
}
- (double)progressFraction {
    if (self.state.mode == PTModeStopwatch) return 0;
    NSTimeInterval total = self.state.mode == PTModeTimer
        ? self.state.timerDuration : PTPhaseDuration(self.state.phase);
    if (total <= 0) return 0;
    double f = 1.0 - [self displaySeconds] / total;
    return MIN(1, MAX(0, f));
}
- (NSString *)statusText {
    switch (self.state.mode) {
        case PTModeTimer:
            if (self.state.timerFinished) return @"終了";
            if ([self isRunning]) return @"計測中";
            if (self.state.timerPaused >= 0) return @"一時停止中";
            return @"タイマー";
        case PTModePomodoro: {
            NSMutableString *dots = [NSMutableString string];
            for (int i = 0; i < 4; i++) [dots appendString:(i < self.state.cycle ? @"●" : @"○")];
            NSString *base = [NSString stringWithFormat:@"%@  %@", PTPhaseName(self.state.phase), dots];
            if ([self isRunning]) return base;
            if (self.state.phasePaused >= 0) return [base stringByAppendingString:@"  一時停止中"];
            return base;
        }
        case PTModeStopwatch:
            if ([self isRunning]) return @"計測中";
            if (self.state.swAccumulated > 0) return @"一時停止中";
            return @"ストップウォッチ";
    }
    return @"";
}
- (NSString *)pipSubText {
    if (self.state.mode == PTModePomodoro) return PTPhaseName(self.state.phase);
    if (self.state.mode == PTModeTimer && self.state.timerFinished) return @"終了";
    return nil;
}

// ----- actions -----

- (void)modeChanged {
    self.state.mode = self.modeControl.selectedSegmentIndex;
    [self.state save];
    [self refreshList];
    [self updateUI];
}
- (void)longBreakToggled {
    self.state.longBreakEnabled = self.longBreakSwitch.isOn;
    [self.state save];
}
- (void)presetTapped:(UIButton *)sender {
    if (sender.tag < 0) { [self promptCustomMinutes]; return; }
    self.state.timerDuration = sender.tag * 60;
    self.state.timerEnd = nil;
    self.state.timerPaused = -1;
    self.state.timerFinished = NO;
    [self cancelNotification];
    [self.state save];
    [self updatePresetSelection];
    [self updateUI];
}
- (void)promptCustomMinutes {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"カスタム" message:@"分数を入力"
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.keyboardType = UIKeyboardTypeNumberPad;
        tf.placeholder = @"分";
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"キャンセル"
                                              style:UIAlertActionStyleCancel handler:nil]];
    __weak PTViewController *weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"設定" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) {
            double min = alert.textFields.firstObject.text.doubleValue;
            if (min <= 0 || min > 24 * 60) return;
            PTViewController *s = weakSelf;
            s.state.timerDuration = min * 60;
            s.state.timerEnd = nil;
            s.state.timerPaused = -1;
            s.state.timerFinished = NO;
            [s cancelNotification];
            [s.state save];
            [s updatePresetSelection];
            [s updateUI];
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)primaryTapped {
    if ([self isRunning]) [self pause];
    else [self start];
    [self.state save];
    [self updateUI];
}
- (void)start {
    [self requestNotificationPermission];
    NSDate *now = [NSDate date];
    switch (self.state.mode) {
        case PTModeTimer: {
            NSTimeInterval remain = self.state.timerPaused >= 0
                ? self.state.timerPaused : self.state.timerDuration;
            self.state.timerFinished = NO;
            self.state.timerPaused = -1;
            self.state.timerEnd = [now dateByAddingTimeInterval:remain];
            [self scheduleNotificationIn:remain title:@"タイマー終了" body:@"設定した時間が経過した"];
            break;
        }
        case PTModePomodoro: {
            NSTimeInterval remain = self.state.phasePaused >= 0
                ? self.state.phasePaused : PTPhaseDuration(self.state.phase);
            self.state.phasePaused = -1;
            self.state.phaseEnd = [now dateByAddingTimeInterval:remain];
            [self schedulePhaseNotificationIn:remain];
            break;
        }
        case PTModeStopwatch:
            self.state.swStart = now;
            break;
    }
    [self.keepAlive start];
}
- (void)pause {
    NSDate *now = [NSDate date];
    switch (self.state.mode) {
        case PTModeTimer:
            self.state.timerPaused = MAX(0, [self.state.timerEnd timeIntervalSinceDate:now]);
            self.state.timerEnd = nil;
            break;
        case PTModePomodoro:
            self.state.phasePaused = MAX(0, [self.state.phaseEnd timeIntervalSinceDate:now]);
            self.state.phaseEnd = nil;
            break;
        case PTModeStopwatch:
            self.state.swAccumulated += [now timeIntervalSinceDate:self.state.swStart];
            self.state.swStart = nil;
            break;
    }
    [self cancelNotification];
    if (!self.pip.isPiPActive) [self.keepAlive stop];
}
- (void)resetTapped {
    switch (self.state.mode) {
        case PTModeTimer:
            self.state.timerEnd = nil;
            self.state.timerPaused = -1;
            self.state.timerFinished = NO;
            break;
        case PTModePomodoro:
            self.state.phaseEnd = nil;
            self.state.phasePaused = -1;
            self.state.phase = PTPhaseFocus;
            self.state.cycle = 0;
            break;
        case PTModeStopwatch:
            self.state.swStart = nil;
            self.state.swAccumulated = 0;
            break;
    }
    [self cancelNotification];
    if (!self.pip.isPiPActive) [self.keepAlive stop];
    [self.state save];
    [self updateUI];
}
- (void)pipTapped {
    [self.keepAlive start];
    [self renderPiPFrame];
    if (![self.pip startPiP]) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"PiPを開始できない"
                             message:@"この端末または現在の状態ではPiPが利用できない"
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"閉じる"
                                                  style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    }
}

// ----- tick / transitions -----

- (void)onTick {
    NSDate *now = [NSDate date];
    BOOL changed = NO;
    if (self.state.mode == PTModeTimer && self.state.timerEnd &&
        [now compare:self.state.timerEnd] != NSOrderedAscending) {
        self.state.timerEnd = nil;
        self.state.timerFinished = YES;
        changed = YES;
        [self finishFeedback];
        if (!self.pip.isPiPActive) [self.keepAlive stop];
    }
    if (self.state.mode == PTModePomodoro && self.state.phaseEnd &&
        [now compare:self.state.phaseEnd] != NSOrderedAscending) {
        [self advancePhaseFrom:self.state.phaseEnd];
        changed = YES;
        [self finishFeedback];
    }
    if (changed) [self.state save];
    [self updateUI];
}

- (void)advancePhaseFrom:(NSDate *)endedAt {
    // Move to next phase; if we were away long, walk forward through phases.
    NSDate *cursor = endedAt;
    for (int guard = 0; guard < 64; guard++) {
        if (self.state.phase == PTPhaseFocus) {
            self.state.cycle += 1;
            if (self.state.longBreakEnabled && self.state.cycle >= 4) {
                self.state.phase = PTPhaseLongBreak;
            } else {
                self.state.phase = PTPhaseBreak;
            }
        } else {
            if (self.state.phase == PTPhaseLongBreak) self.state.cycle = 0;
            self.state.phase = PTPhaseFocus;
        }
        NSTimeInterval dur = PTPhaseDuration(self.state.phase);
        NSDate *nextEnd = [cursor dateByAddingTimeInterval:dur];
        if ([nextEnd timeIntervalSinceNow] > 0) {
            self.state.phaseEnd = nextEnd;
            self.state.phasePaused = -1;
            [self schedulePhaseNotificationIn:[nextEnd timeIntervalSinceNow]];
            return;
        }
        cursor = nextEnd;
    }
    self.state.phaseEnd = nil;
    self.state.phasePaused = -1;
}

- (void)restoreAfterRelaunch {
    NSDate *now = [NSDate date];
    if (self.state.timerEnd && [now compare:self.state.timerEnd] != NSOrderedAscending) {
        self.state.timerEnd = nil;
        self.state.timerFinished = YES;
    }
    if (self.state.phaseEnd && [now compare:self.state.phaseEnd] != NSOrderedAscending) {
        [self advancePhaseFrom:self.state.phaseEnd];
    }
    if ([self isRunning] || self.state.swStart) [self.keepAlive start];
    [self.state save];
}

- (void)finishFeedback {
    AudioServicesPlaySystemSound(1005); // system alert tone
    AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
}

// ----- notifications -----

- (void)requestNotificationPermission {
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound)
                          completionHandler:^(BOOL granted, NSError *error) {}];
}
- (void)schedulePhaseNotificationIn:(NSTimeInterval)seconds {
    NSString *title, *body;
    if (self.state.phase == PTPhaseFocus) {
        title = @"休憩の時間";
        body = @"集中セッションが終わった";
    } else {
        title = @"集中の時間";
        body = @"休憩が終わった";
    }
    [self scheduleNotificationIn:seconds title:title body:body];
}
- (void)scheduleNotificationIn:(NSTimeInterval)seconds title:(NSString *)title body:(NSString *)body {
    if (seconds < 1) seconds = 1;
    UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
    content.title = title;
    content.body = body;
    content.sound = [UNNotificationSound defaultSound];
    UNTimeIntervalNotificationTrigger *trigger =
        [UNTimeIntervalNotificationTrigger triggerWithTimeInterval:seconds repeats:NO];
    UNNotificationRequest *request =
        [UNNotificationRequest requestWithIdentifier:kNotifyID content:content trigger:trigger];
    [[UNUserNotificationCenter currentNotificationCenter]
        addNotificationRequest:request withCompletionHandler:nil];
}
- (void)cancelNotification {
    [[UNUserNotificationCenter currentNotificationCenter]
        removePendingNotificationRequestsWithIdentifiers:@[kNotifyID]];
}

// ----- rendering -----

- (void)updateUI {
    self.statusLabel.text = [self statusText];
    self.timeLabel.text = PTFormatTime([self displaySeconds]);
    NSString *primary;
    if ([self isRunning]) primary = @"一時停止";
    else if ((self.state.mode == PTModeTimer && self.state.timerPaused >= 0) ||
             (self.state.mode == PTModePomodoro && self.state.phasePaused >= 0) ||
             (self.state.mode == PTModeStopwatch && self.state.swAccumulated > 0))
        primary = @"再開";
    else primary = @"スタート";
    [self.primaryButton setTitle:primary forState:UIControlStateNormal];
    [self updateProgress];
    [self renderPiPFrame];
}
- (void)updateProgress {
    if (!self.progressTrack) return;
    CGFloat w = self.progressTrack.bounds.size.width * [self progressFraction];
    self.progressFill.frame = CGRectMake(0, 0, w, 2);
}
- (void)renderPiPFrame {
    [self.pip renderText:PTFormatTime([self displaySeconds]) subText:[self pipSubText]];
}
@end

// ---------------------------------------------------------------- app / scene

@interface PTSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end
@implementation PTSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
        options:(UISceneConnectionOptions *)connectionOptions {
    UIWindowScene *windowScene = (UIWindowScene *)scene;
    self.window = [[UIWindow alloc] initWithWindowScene:windowScene];
    self.window.rootViewController = [[PTViewController alloc] init];
    [self.window makeKeyAndVisible];
}
@end

@interface PTAppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation PTAppDelegate
- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)launchOptions { return YES; }
- (UISceneConfiguration *)application:(UIApplication *)application
    configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession
                                   options:(UISceneConnectionOptions *)options {
    UISceneConfiguration *config =
        [[UISceneConfiguration alloc] initWithName:@"Default Configuration"
                                      sessionRole:connectingSceneSession.role];
    config.delegateClass = [PTSceneDelegate class];
    return config;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([PTAppDelegate class]));
    }
}
