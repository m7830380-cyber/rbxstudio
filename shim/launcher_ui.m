// Native UIKit pre-launch settings screen shown before Studio's QApplication starts.
// Lets the user pick UI scale (QT_SCALE_FACTOR), toggle mobile controls, and copy logs.
#import <UIKit/UIKit.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>

static NSString *const kPrefScale = @"RbxPortUIScale";
static NSString *const kPrefMobileControls = @"RbxPortMobileControls";

static volatile BOOL g_launcher_done = NO;

static double clamp_scale(double v) {
    if (v < 0.40) return 0.40;
    if (v > 1.50) return 1.50;
    return v;
}

static void apply_launch_env(double scale, BOOL mobileControls) {
    char sbuf[32];
    snprintf(sbuf, sizeof sbuf, "%.2f", clamp_scale(scale));
    setenv("QT_AUTO_SCREEN_SCALE_FACTOR", "0", 1);
    setenv("QT_SCALE_FACTOR", sbuf, 1);
    setenv("RBXPORT_UI_SCALE", sbuf, 1);
    setenv("RBXPORT_MOBILE_CONTROLS", mobileControls ? "1" : "0", 1);
}

@interface RbxLauncherVC : UIViewController
@property (nonatomic, strong) UILabel *scaleValueLabel;
@property (nonatomic, strong) UISegmentedControl *presetControl;
@property (nonatomic, strong) UISlider *scaleSlider;
@property (nonatomic, strong) UISwitch *controlsSwitch;
@property (nonatomic, strong) UIButton *copyLogBtn;
@property (nonatomic, assign) double currentScale;
@property (nonatomic, copy) void (^onLaunch)(double scale, BOOL mobileControls);
@end

@implementation RbxLauncherVC

static const double kPresets[5] = { 0.50, 0.65, 0.75, 1.00, 1.25 };

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.07 green:0.08 blue:0.10 alpha:1.0];

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    double savedScale = [ud objectForKey:kPrefScale] ? [ud doubleForKey:kPrefScale] : 0.75;
    self.currentScale = clamp_scale(savedScale);
    BOOL savedControls = [ud objectForKey:kPrefMobileControls] ? [ud boolForKey:kPrefMobileControls] : YES;

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    [self.view addSubview:scroll];

    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [UIColor colorWithRed:0.11 green:0.12 blue:0.16 alpha:1.0];
    card.layer.cornerRadius = 18.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.09].CGColor;
    [scroll addSubview:card];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14.0;
    [card addSubview:stack];

    // Title
    UILabel *title = [[UILabel alloc] init];
    title.text = @"Roblox Studio iOS";
    title.font = [UIFont systemFontOfSize:24.0 weight:UIFontWeightBold];
    title.textColor = [UIColor whiteColor];
    title.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:title];

    CGRect sb = UIScreen.mainScreen.bounds;
    CGFloat lw = MAX(sb.size.width, sb.size.height);
    CGFloat lh = MIN(sb.size.width, sb.size.height);
    UILabel *sub = [[UILabel alloc] init];
    sub.text = [NSString stringWithFormat:@"Display: %.0f × %.0f pt @%.0fx", lw, lh, UIScreen.mainScreen.scale];
    sub.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightRegular];
    sub.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
    sub.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:sub];

    // UI Size header row
    UIStackView *scaleHdr = [[UIStackView alloc] init];
    scaleHdr.axis = UILayoutConstraintAxisHorizontal;
    scaleHdr.distribution = UIStackViewDistributionEqualSpacing;
    UILabel *scaleLbl = [[UILabel alloc] init];
    scaleLbl.text = @"UI Size";
    scaleLbl.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    scaleLbl.textColor = [UIColor whiteColor];
    self.scaleValueLabel = [[UILabel alloc] init];
    self.scaleValueLabel.font = [UIFont monospacedSystemFontOfSize:13.0 weight:UIFontWeightMedium];
    self.scaleValueLabel.textColor = [UIColor colorWithRed:0.35 green:0.68 blue:1.0 alpha:1.0];
    [scaleHdr addArrangedSubview:scaleLbl];
    [scaleHdr addArrangedSubview:self.scaleValueLabel];
    [stack addArrangedSubview:scaleHdr];

    // Presets
    self.presetControl = [[UISegmentedControl alloc] initWithItems:@[@"50%", @"65%", @"75%", @"100%", @"125%"]];
    self.presetControl.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    if (@available(iOS 13.0, *)) {
        self.presetControl.selectedSegmentTintColor = [UIColor colorWithRed:0.17 green:0.50 blue:1.0 alpha:1.0];
    }
    [self.presetControl setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.85 alpha:1.0],
                                                 NSFontAttributeName: [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium]}
                                      forState:UIControlStateNormal];
    [self.presetControl setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor whiteColor],
                                                 NSFontAttributeName: [UIFont systemFontOfSize:13.0 weight:UIFontWeightBold]}
                                      forState:UIControlStateSelected];
    [self.presetControl addTarget:self action:@selector(presetChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:self.presetControl];

    // Fine slider
    self.scaleSlider = [[UISlider alloc] init];
    self.scaleSlider.minimumValue = 0.40f;
    self.scaleSlider.maximumValue = 1.50f;
    self.scaleSlider.value = (float)self.currentScale;
    self.scaleSlider.minimumTrackTintColor = [UIColor colorWithRed:0.17 green:0.50 blue:1.0 alpha:1.0];
    [self.scaleSlider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:self.scaleSlider];

    UILabel *hint = [[UILabel alloc] init];
    hint.text = @"Smaller % fits more of Studio (Ribbon, 3D Viewport, Explorer) on phone screens. 65%–75% is recommended.";
    hint.font = [UIFont systemFontOfSize:12.0];
    hint.textColor = [UIColor colorWithWhite:0.60 alpha:1.0];
    hint.numberOfLines = 0;
    [stack addArrangedSubview:hint];

    // Divider
    UIView *div = [[UIView alloc] init];
    div.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    [div.heightAnchor constraintEqualToConstant:1.0].active = YES;
    [stack addArrangedSubview:div];

    // Mobile controls switch
    UIStackView *ctrlRow = [[UIStackView alloc] init];
    ctrlRow.axis = UILayoutConstraintAxisHorizontal;
    ctrlRow.alignment = UIStackViewAlignmentCenter;
    ctrlRow.spacing = 10.0;
    UIStackView *ctrlText = [[UIStackView alloc] init];
    ctrlText.axis = UILayoutConstraintAxisVertical;
    ctrlText.spacing = 2.0;
    UILabel *ctrlTitle = [[UILabel alloc] init];
    ctrlTitle.text = @"Mobile Controls Overlay";
    ctrlTitle.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    ctrlTitle.textColor = [UIColor whiteColor];
    UILabel *ctrlSub = [[UILabel alloc] init];
    ctrlSub.text = @"WASD joystick, Look/Orbit pad, Pan/Zoom, Tool shortcuts & Keyboard";
    ctrlSub.font = [UIFont systemFontOfSize:12.0];
    ctrlSub.textColor = [UIColor colorWithWhite:0.60 alpha:1.0];
    ctrlSub.numberOfLines = 0;
    [ctrlText addArrangedSubview:ctrlTitle];
    [ctrlText addArrangedSubview:ctrlSub];
    self.controlsSwitch = [[UISwitch alloc] init];
    self.controlsSwitch.on = savedControls;
    self.controlsSwitch.onTintColor = [UIColor colorWithRed:0.17 green:0.50 blue:1.0 alpha:1.0];
    [ctrlRow addArrangedSubview:ctrlText];
    [ctrlRow addArrangedSubview:self.controlsSwitch];
    [stack addArrangedSubview:ctrlRow];

    // Utility buttons
    UIStackView *utilRow = [[UIStackView alloc] init];
    utilRow.axis = UILayoutConstraintAxisHorizontal;
    utilRow.distribution = UIStackViewDistributionFillEqually;
    utilRow.spacing = 10.0;

    self.copyLogBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.copyLogBtn setTitle:@"Copy Last Log" forState:UIControlStateNormal];
    [self.copyLogBtn setTitleColor:[UIColor colorWithWhite:0.88 alpha:1.0] forState:UIControlStateNormal];
    self.copyLogBtn.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
    self.copyLogBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    self.copyLogBtn.layer.cornerRadius = 10.0;
    [self.copyLogBtn.heightAnchor constraintEqualToConstant:38.0].active = YES;
    [self.copyLogBtn addTarget:self action:@selector(copyLogTapped:) forControlEvents:UIControlEventTouchUpInside];

    UIButton *resetBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [resetBtn setTitle:@"Reset Defaults" forState:UIControlStateNormal];
    [resetBtn setTitleColor:[UIColor colorWithWhite:0.88 alpha:1.0] forState:UIControlStateNormal];
    resetBtn.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
    resetBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    resetBtn.layer.cornerRadius = 10.0;
    [resetBtn.heightAnchor constraintEqualToConstant:38.0].active = YES;
    [resetBtn addTarget:self action:@selector(resetTapped:) forControlEvents:UIControlEventTouchUpInside];

    [utilRow addArrangedSubview:self.copyLogBtn];
    [utilRow addArrangedSubview:resetBtn];
    [stack addArrangedSubview:utilRow];

    // Launch CTA
    UIButton *launchBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [launchBtn setTitle:@"Launch Roblox Studio" forState:UIControlStateNormal];
    [launchBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    launchBtn.titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightBold];
    launchBtn.backgroundColor = [UIColor colorWithRed:0.17 green:0.50 blue:1.0 alpha:1.0];
    launchBtn.layer.cornerRadius = 12.0;
    [launchBtn.heightAnchor constraintEqualToConstant:48.0].active = YES;
    [launchBtn addTarget:self action:@selector(launchTapped:) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:launchBtn];

    // Layout constraints
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    NSLayoutConstraint *cardWidth = [card.widthAnchor constraintEqualToAnchor:safe.widthAnchor constant:-32.0];
    cardWidth.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],

        [card.centerXAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.centerXAnchor],
        [card.topAnchor constraintGreaterThanOrEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:16.0],
        [card.bottomAnchor constraintLessThanOrEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-16.0],
        cardWidth,
        [card.widthAnchor constraintLessThanOrEqualToConstant:520.0],

        [stack.topAnchor constraintEqualToAnchor:card.topAnchor constant:20.0],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-20.0],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20.0],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20.0],
    ]];

    NSLayoutConstraint *centerY = [card.centerYAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.centerYAnchor];
    centerY.priority = UILayoutPriorityDefaultLow;
    centerY.active = YES;

    [self updateScaleUI];
}

- (void)updateScaleUI {
    CGRect sb = UIScreen.mainScreen.bounds;
    CGFloat lw = MAX(sb.size.width, sb.size.height);
    CGFloat lh = MIN(sb.size.width, sb.size.height);
    int vw = (int)(lw / self.currentScale + 0.5);
    int vh = (int)(lh / self.currentScale + 0.5);
    self.scaleValueLabel.text = [NSString stringWithFormat:@"%d%%  (%d × %d)", (int)(self.currentScale * 100.0 + 0.5), vw, vh];

    NSInteger matched = UISegmentedControlNoSegment;
    for (int i = 0; i < 5; i++) {
        if (fabs(self.currentScale - kPresets[i]) < 0.015) { matched = i; break; }
    }
    self.presetControl.selectedSegmentIndex = matched;
}

- (void)presetChanged:(UISegmentedControl *)seg {
    NSInteger idx = seg.selectedSegmentIndex;
    if (idx >= 0 && idx < 5) {
        self.currentScale = kPresets[idx];
        self.scaleSlider.value = (float)self.currentScale;
        [self updateScaleUI];
    }
}

- (void)sliderChanged:(UISlider *)slider {
    // Snap to 0.05 increments
    double v = round(slider.value * 20.0) / 20.0;
    self.currentScale = clamp_scale(v);
    [self updateScaleUI];
}

- (void)resetTapped:(id)sender {
    (void)sender;
    self.currentScale = 0.75;
    self.scaleSlider.value = 0.75f;
    self.controlsSwitch.on = YES;
    [self updateScaleUI];
}

- (void)copyLogTapped:(id)sender {
    (void)sender;
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    const char *envLog = getenv("RBXPORT_LOG");
    if (envLog && *envLog) [paths addObject:[NSString stringWithUTF8String:envLog]];
    const char *home = getenv("HOME");
    if (home && *home) [paths addObject:[[NSString stringWithUTF8String:home] stringByAppendingPathComponent:@"Documents/RobloxStudioPort.log"]];
    [paths addObject:@"/var/mobile/Documents/RobloxStudioPort.log"];

    NSString *content = nil;
    for (NSString *p in paths) {
        NSData *d = [NSData dataWithContentsOfFile:p];
        if (d.length > 0) {
            NSUInteger maxBytes = 65536;
            NSData *tail = d.length > maxBytes ? [d subdataWithRange:NSMakeRange(d.length - maxBytes, maxBytes)] : d;
            content = [[NSString alloc] initWithData:tail encoding:NSUTF8StringEncoding];
            if (!content) content = [[NSString alloc] initWithData:tail encoding:NSISOLatin1StringEncoding];
            break;
        }
    }
    if (content.length > 0) {
        UIPasteboard.generalPasteboard.string = content;
        [self.copyLogBtn setTitle:@"Copied!" forState:UIControlStateNormal];
    } else {
        [self.copyLogBtn setTitle:@"No Log Found" forState:UIControlStateNormal];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self.copyLogBtn setTitle:@"Copy Last Log" forState:UIControlStateNormal];
    });
}

- (void)launchTapped:(id)sender {
    (void)sender;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setDouble:self.currentScale forKey:kPrefScale];
    [ud setBool:self.controlsSwitch.isOn forKey:kPrefMobileControls];
    [ud synchronize];
    if (self.onLaunch) self.onLaunch(self.currentScale, self.controlsSwitch.isOn);
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

@end

void rbx_run_launcher_ui(void) {
    const char *synth = getenv("RBXPORT_SYNTH_AUTH");
    const char *skip = getenv("RBXPORT_SKIP_LAUNCHER");
    const char *direct = getenv("RBXPORT_DIRECT");
    if ((synth && *synth == '1') || (skip && *skip == '1') || (direct && *direct == '1')) {
        return;
    }

    @autoreleasepool {
        g_launcher_done = NO;
        UIApplication *app = UIApplication.sharedApplication;
        UIWindowScene *scene = nil;
        if (@available(iOS 13.0, *)) {
            for (UIScene *s in app.connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]]) {
                    scene = (UIWindowScene *)s;
                    break;
                }
            }
        }
        UIWindow *win = scene ? [[UIWindow alloc] initWithWindowScene:scene]
                              : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
        win.windowLevel = UIWindowLevelAlert + 10.0;

        RbxLauncherVC *vc = [[RbxLauncherVC alloc] init];
        __weak UIWindow *weakWin = win;
        vc.onLaunch = ^(double scale, BOOL mobileControls) {
            apply_launch_env(scale, mobileControls);
            UIWindow *w = weakWin;
            w.hidden = YES;
            w.rootViewController = nil;
            g_launcher_done = YES;
        };
        win.rootViewController = vc;
        [win makeKeyAndVisible];

        while (!g_launcher_done) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true);
        }
        win.hidden = YES;
        win.rootViewController = nil;
    }
}
