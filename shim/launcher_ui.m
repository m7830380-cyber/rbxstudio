// Native UIKit pre-launch settings screen shown before Studio's QApplication starts.
// Lets the user pick UI scale (QT_SCALE_FACTOR), toggle mobile controls, and copy logs.
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>

extern void rbx_launcher_log(const char *fmt, ...);

static NSString *const kPrefScale = @"RbxPortUIScale";
static NSString *const kPrefMobileControls = @"RbxPortMobileControls";
static NSString *const kPrefControlsLayout = @"RbxPortControlsLayoutV1";
static NSString *const kPrefControlsOpacity = @"RbxPortControlsOpacity";
static NSString *const kPrefSelectedPlace = @"RbxPortSelectedPlacePath";

static char g_selected_place_buf[4096] = {0};
const char *rbx_selected_place_path(void) {
    return g_selected_place_buf[0] ? g_selected_place_buf : NULL;
}

typedef struct {
    const char *key;
    const char *label;
    CGFloat w, h;
    CGFloat defX, defY;
    BOOL allowHide;
} RbxLayoutCtrlDef;

static const RbxLayoutCtrlDef kLayoutDefs[] = {
    { "joystick",   "WASD Joystick", 108.0, 108.0, 0.09, 0.80, YES },
    { "leftCol",    "E / Q / Slow",   42.0, 104.0, 0.21, 0.80, YES },
    { "lookPad",    "Look Pad",      112.0, 108.0, 0.91, 0.80, YES },
    { "rightCol",   "Pan & Zoom",     44.0, 106.0, 0.79, 0.80, YES },
    { "actionBar",  "Action Bar",    356.0,  32.0, 0.50, 0.93, YES },
    { "togglePill", "Controls Pill",  74.0,  28.0, 0.93, 0.06, NO  },
};
static const NSUInteger kLayoutDefCount = sizeof(kLayoutDefs) / sizeof(kLayoutDefs[0]);

@interface RbxLayoutItemView : UIView
@property (nonatomic, copy) NSString *ctrlKey;
@property (nonatomic, assign) NSUInteger defIndex;
@property (nonatomic, assign) CGFloat normX;
@property (nonatomic, assign) CGFloat normY;
@property (nonatomic, assign) CGFloat itemScale;
@property (nonatomic, assign) BOOL itemHidden;
@property (nonatomic, assign) BOOL itemSelected;
@end

@implementation RbxLayoutItemView
@end

@interface RbxLayoutEditorVC : UIViewController
@property (nonatomic, strong) UIView *canvasView;
@property (nonatomic, strong) UIView *toolbarCard;
@property (nonatomic, strong) UILabel *selectedLabel;
@property (nonatomic, strong) UIButton *hideBtn;
@property (nonatomic, strong) UISlider *sizeSlider;
@property (nonatomic, strong) UILabel *sizeValLabel;
@property (nonatomic, strong) UISlider *opacitySlider;
@property (nonatomic, strong) UILabel *opacityValLabel;
@property (nonatomic, strong) NSMutableArray<RbxLayoutItemView *> *items;
@property (nonatomic, weak) RbxLayoutItemView *selectedItem;
@property (nonatomic, assign) CGFloat overlayOpacity;
@end

@implementation RbxLayoutEditorVC

- (UIView *)makeMiniBtn:(NSString *)title frame:(CGRect)frame {
    UILabel *l = [[UILabel alloc] initWithFrame:frame];
    l.text = title;
    l.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightBold];
    l.textColor = [UIColor whiteColor];
    l.textAlignment = NSTextAlignmentCenter;
    l.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:0.75];
    l.layer.cornerRadius = 7.0;
    l.layer.masksToBounds = YES;
    l.layer.borderWidth = 1.0;
    l.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    return l;
}

- (RbxLayoutItemView *)buildPreviewForIndex:(NSUInteger)idx {
    const RbxLayoutCtrlDef *d = &kLayoutDefs[idx];
    RbxLayoutItemView *v = [[RbxLayoutItemView alloc] initWithFrame:CGRectMake(0, 0, d->w, d->h)];
    v.ctrlKey = [NSString stringWithUTF8String:d->key];
    v.defIndex = idx;
    v.layer.masksToBounds = YES;

    if (strcmp(d->key, "joystick") == 0) {
        v.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:0.65];
        v.layer.cornerRadius = d->w * 0.5;
        UILabel *lbl = [[UILabel alloc] initWithFrame:v.bounds];
        lbl.text = @"WASD";
        lbl.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightBold];
        lbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.45];
        lbl.textAlignment = NSTextAlignmentCenter;
        [v addSubview:lbl];
        UIView *knob = [[UIView alloc] initWithFrame:CGRectMake((d->w - 44.0) * 0.5, (d->h - 44.0) * 0.5, 44.0, 44.0)];
        knob.backgroundColor = [UIColor colorWithRed:0.25 green:0.58 blue:1.0 alpha:0.78];
        knob.layer.cornerRadius = 22.0;
        knob.layer.borderWidth = 1.5;
        knob.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.65].CGColor;
        [v addSubview:knob];
    } else if (strcmp(d->key, "leftCol") == 0) {
        v.backgroundColor = [UIColor clearColor];
        v.layer.cornerRadius = 9.0;
        [v addSubview:[self makeMiniBtn:@"E ↑"  frame:CGRectMake(1, 0, 40, 32)]];
        [v addSubview:[self makeMiniBtn:@"Q ↓"  frame:CGRectMake(1, 38, 40, 32)]];
        [v addSubview:[self makeMiniBtn:@"Slow" frame:CGRectMake(1, 76, 40, 28)]];
    } else if (strcmp(d->key, "lookPad") == 0) {
        v.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:0.65];
        v.layer.cornerRadius = 18.0;
        UILabel *lbl = [[UILabel alloc] initWithFrame:v.bounds];
        lbl.text = @"LOOK\n(Drag)";
        lbl.numberOfLines = 2;
        lbl.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
        lbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
        lbl.textAlignment = NSTextAlignmentCenter;
        [v addSubview:lbl];
    } else if (strcmp(d->key, "rightCol") == 0) {
        v.backgroundColor = [UIColor clearColor];
        v.layer.cornerRadius = 9.0;
        [v addSubview:[self makeMiniBtn:@"Pan" frame:CGRectMake(1, 0, 42, 30)]];
        [v addSubview:[self makeMiniBtn:@"+"   frame:CGRectMake(1, 36, 42, 32)]];
        [v addSubview:[self makeMiniBtn:@"−"   frame:CGRectMake(1, 74, 42, 32)]];
    } else if (strcmp(d->key, "actionBar") == 0) {
        v.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:0.70];
        v.layer.cornerRadius = 9.0;
        UILabel *lbl = [[UILabel alloc] initWithFrame:v.bounds];
        lbl.text = @"Sel  Mov  Scl  Rot  F  Del  Undo  Jump  KB";
        lbl.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightBold];
        lbl.textColor = [UIColor whiteColor];
        lbl.textAlignment = NSTextAlignmentCenter;
        [v addSubview:lbl];
    } else {
        v.backgroundColor = [UIColor colorWithRed:0.15 green:0.48 blue:0.95 alpha:0.85];
        v.layer.cornerRadius = 14.0;
        UILabel *lbl = [[UILabel alloc] initWithFrame:v.bounds];
        lbl.text = @"Controls";
        lbl.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
        lbl.textColor = [UIColor whiteColor];
        lbl.textAlignment = NSTextAlignmentCenter;
        [v addSubview:lbl];
    }

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(itemTapped:)];
    [v addGestureRecognizer:tap];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(itemDragged:)];
    [v addGestureRecognizer:pan];
    return v;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.05 green:0.06 blue:0.08 alpha:1.0];

    self.canvasView = [[UIView alloc] init];
    self.canvasView.translatesAutoresizingMaskIntoConstraints = NO;
    self.canvasView.backgroundColor = [UIColor colorWithRed:0.08 green:0.10 blue:0.13 alpha:1.0];
    self.canvasView.layer.borderWidth = 1.0;
    self.canvasView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.10].CGColor;
    [self.view addSubview:self.canvasView];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.canvasView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.canvasView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [self.canvasView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [self.canvasView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
    ]];

    UILabel *bgHint = [[UILabel alloc] init];
    bgHint.translatesAutoresizingMaskIntoConstraints = NO;
    bgHint.text = @"3D Viewport Preview\nDrag controls to move • Tap to resize or hide";
    bgHint.numberOfLines = 2;
    bgHint.textAlignment = NSTextAlignmentCenter;
    bgHint.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    bgHint.textColor = [UIColor colorWithWhite:1.0 alpha:0.24];
    [self.canvasView addSubview:bgHint];
    [NSLayoutConstraint activateConstraints:@[
        [bgHint.centerXAnchor constraintEqualToAnchor:self.canvasView.centerXAnchor],
        [bgHint.centerYAnchor constraintEqualToAnchor:self.canvasView.centerYAnchor],
    ]];

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSDictionary *saved = [ud dictionaryForKey:kPrefControlsLayout];
    self.overlayOpacity = [ud objectForKey:kPrefControlsOpacity] ? [ud doubleForKey:kPrefControlsOpacity] : 1.0;
    if (self.overlayOpacity < 0.30) self.overlayOpacity = 0.30;
    if (self.overlayOpacity > 1.0) self.overlayOpacity = 1.0;

    self.items = [NSMutableArray array];
    for (NSUInteger i = 0; i < kLayoutDefCount; i++) {
        const RbxLayoutCtrlDef *d = &kLayoutDefs[i];
        RbxLayoutItemView *v = [self buildPreviewForIndex:i];
        NSDictionary *entry = [saved isKindOfClass:[NSDictionary class]] ? saved[v.ctrlKey] : nil;
        v.normX = ([entry isKindOfClass:[NSDictionary class]] && entry[@"x"]) ? [entry[@"x"] doubleValue] : d->defX;
        v.normY = ([entry isKindOfClass:[NSDictionary class]] && entry[@"y"]) ? [entry[@"y"] doubleValue] : d->defY;
        v.itemScale = ([entry isKindOfClass:[NSDictionary class]] && entry[@"s"]) ? [entry[@"s"] doubleValue] : 1.0;
        if (v.itemScale < 0.55) v.itemScale = 0.55;
        if (v.itemScale > 1.60) v.itemScale = 1.60;
        v.itemHidden = (d->allowHide && [entry isKindOfClass:[NSDictionary class]] && entry[@"h"]) ? [entry[@"h"] boolValue] : NO;
        [self.canvasView addSubview:v];
        [self.items addObject:v];
    }

    // Compact floating top inspector bar
    self.toolbarCard = [[UIView alloc] init];
    self.toolbarCard.translatesAutoresizingMaskIntoConstraints = NO;
    self.toolbarCard.backgroundColor = [UIColor colorWithRed:0.10 green:0.11 blue:0.15 alpha:0.94];
    self.toolbarCard.layer.cornerRadius = 14.0;
    self.toolbarCard.layer.borderWidth = 1.0;
    self.toolbarCard.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.15].CGColor;
    [self.view addSubview:self.toolbarCard];

    UIStackView *tbStack = [[UIStackView alloc] init];
    tbStack.translatesAutoresizingMaskIntoConstraints = NO;
    tbStack.axis = UILayoutConstraintAxisVertical;
    tbStack.spacing = 6.0;
    [self.toolbarCard addSubview:tbStack];

    // Row 1: Selected name + Hide + Reset + Cancel + Save
    UIStackView *row1 = [[UIStackView alloc] init];
    row1.axis = UILayoutConstraintAxisHorizontal;
    row1.spacing = 6.0;
    row1.alignment = UIStackViewAlignmentCenter;

    self.selectedLabel = [[UILabel alloc] init];
    self.selectedLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightBold];
    self.selectedLabel.textColor = [UIColor whiteColor];
    [self.selectedLabel setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    self.hideBtn = [self makeBarBtn:@"Hide" bg:[UIColor colorWithWhite:1.0 alpha:0.12]];
    [self.hideBtn addTarget:self action:@selector(toggleHideSelected) forControlEvents:UIControlEventTouchUpInside];

    UIButton *resetBtn = [self makeBarBtn:@"Reset" bg:[UIColor colorWithWhite:1.0 alpha:0.12]];
    [resetBtn addTarget:self action:@selector(resetLayoutTapped) forControlEvents:UIControlEventTouchUpInside];

    UIButton *cancelBtn = [self makeBarBtn:@"Cancel" bg:[UIColor colorWithWhite:1.0 alpha:0.12]];
    [cancelBtn addTarget:self action:@selector(cancelTapped) forControlEvents:UIControlEventTouchUpInside];

    UIButton *saveBtn = [self makeBarBtn:@"Save" bg:[UIColor colorWithRed:0.17 green:0.50 blue:1.0 alpha:1.0]];
    [saveBtn addTarget:self action:@selector(saveTapped) forControlEvents:UIControlEventTouchUpInside];

    [row1 addArrangedSubview:self.selectedLabel];
    [row1 addArrangedSubview:self.hideBtn];
    [row1 addArrangedSubview:resetBtn];
    [row1 addArrangedSubview:cancelBtn];
    [row1 addArrangedSubview:saveBtn];
    [tbStack addArrangedSubview:row1];

    // Row 2: Size slider + Opacity slider
    UIStackView *row2 = [[UIStackView alloc] init];
    row2.axis = UILayoutConstraintAxisHorizontal;
    row2.spacing = 8.0;
    row2.alignment = UIStackViewAlignmentCenter;

    self.sizeValLabel = [[UILabel alloc] init];
    self.sizeValLabel.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightMedium];
    self.sizeValLabel.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    [self.sizeValLabel.widthAnchor constraintEqualToConstant:68.0].active = YES;

    self.sizeSlider = [[UISlider alloc] init];
    self.sizeSlider.minimumValue = 0.55f;
    self.sizeSlider.maximumValue = 1.60f;
    self.sizeSlider.minimumTrackTintColor = [UIColor colorWithRed:0.17 green:0.50 blue:1.0 alpha:1.0];
    [self.sizeSlider addTarget:self action:@selector(sizeSliderChanged:) forControlEvents:UIControlEventValueChanged];

    self.opacityValLabel = [[UILabel alloc] init];
    self.opacityValLabel.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightMedium];
    self.opacityValLabel.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    [self.opacityValLabel.widthAnchor constraintEqualToConstant:74.0].active = YES;

    self.opacitySlider = [[UISlider alloc] init];
    self.opacitySlider.minimumValue = 0.30f;
    self.opacitySlider.maximumValue = 1.00f;
    self.opacitySlider.value = (float)self.overlayOpacity;
    self.opacitySlider.minimumTrackTintColor = [UIColor colorWithRed:0.17 green:0.50 blue:1.0 alpha:1.0];
    [self.opacitySlider addTarget:self action:@selector(opacitySliderChanged:) forControlEvents:UIControlEventValueChanged];

    [row2 addArrangedSubview:self.sizeValLabel];
    [row2 addArrangedSubview:self.sizeSlider];
    [row2 addArrangedSubview:self.opacityValLabel];
    [row2 addArrangedSubview:self.opacitySlider];
    [tbStack addArrangedSubview:row2];

    NSLayoutConstraint *tbW = [self.toolbarCard.widthAnchor constraintEqualToAnchor:safe.widthAnchor constant:-24.0];
    tbW.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [self.toolbarCard.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8.0],
        [self.toolbarCard.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        tbW,
        [self.toolbarCard.widthAnchor constraintLessThanOrEqualToConstant:560.0],

        [tbStack.topAnchor constraintEqualToAnchor:self.toolbarCard.topAnchor constant:8.0],
        [tbStack.bottomAnchor constraintEqualToAnchor:self.toolbarCard.bottomAnchor constant:-8.0],
        [tbStack.leadingAnchor constraintEqualToAnchor:self.toolbarCard.leadingAnchor constant:12.0],
        [tbStack.trailingAnchor constraintEqualToAnchor:self.toolbarCard.trailingAnchor constant:-12.0],
    ]];

    if (self.items.count > 0) [self selectItem:self.items[0]];
    [self updateOpacityUI];
}

- (UIButton *)makeBarBtn:(NSString *)title bg:(UIColor *)bg {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    b.backgroundColor = bg;
    b.layer.cornerRadius = 7.0;
    b.contentEdgeInsets = UIEdgeInsetsMake(5, 9, 5, 9);
    return b;
}

- (void)applyVisualsForItem:(RbxLayoutItemView *)v {
    const RbxLayoutCtrlDef *d = &kLayoutDefs[v.defIndex];
    CGRect area = self.canvasView.bounds;
    if (area.size.width < 10.0 || area.size.height < 10.0) return;

    v.transform = CGAffineTransformIdentity;
    v.bounds = CGRectMake(0, 0, d->w, d->h);
    v.transform = CGAffineTransformMakeScale(v.itemScale, v.itemScale);

    CGFloat halfW = d->w * v.itemScale * 0.5;
    CGFloat halfH = d->h * v.itemScale * 0.5;
    CGFloat cx = v.normX * area.size.width;
    CGFloat cy = v.normY * area.size.height;
    CGFloat minX = halfW + 4.0, maxX = area.size.width - halfW - 4.0;
    CGFloat minY = halfH + 4.0, maxY = area.size.height - halfH - 4.0;
    if (minX <= maxX) cx = MAX(minX, MIN(maxX, cx));
    else cx = area.size.width * 0.5;
    if (minY <= maxY) cy = MAX(minY, MIN(maxY, cy));
    else cy = area.size.height * 0.5;
    v.center = CGPointMake(cx, cy);

    v.alpha = v.itemHidden ? 0.22 : (strcmp(d->key, "togglePill") == 0 ? 1.0 : self.overlayOpacity);
    if (v.itemSelected) {
        v.layer.borderWidth = 2.0;
        v.layer.borderColor = [UIColor colorWithRed:0.25 green:0.65 blue:1.0 alpha:1.0].CGColor;
    } else if (v.itemHidden) {
        v.layer.borderWidth = 1.5;
        v.layer.borderColor = [UIColor colorWithRed:1.0 green:0.35 blue:0.35 alpha:0.8].CGColor;
    } else {
        v.layer.borderWidth = 1.2;
        v.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    for (RbxLayoutItemView *v in self.items) {
        [self applyVisualsForItem:v];
    }
}

- (void)selectItem:(RbxLayoutItemView *)item {
    for (RbxLayoutItemView *v in self.items) {
        v.itemSelected = (v == item);
        [self applyVisualsForItem:v];
    }
    self.selectedItem = item;
    if (!item) return;
    [self.canvasView bringSubviewToFront:item];
    const RbxLayoutCtrlDef *d = &kLayoutDefs[item.defIndex];
    self.selectedLabel.text = [NSString stringWithUTF8String:d->label];
    self.sizeSlider.value = (float)item.itemScale;
    self.sizeValLabel.text = [NSString stringWithFormat:@"Size %d%%", (int)(item.itemScale * 100.0 + 0.5)];
    self.hideBtn.enabled = d->allowHide;
    self.hideBtn.alpha = d->allowHide ? 1.0 : 0.35;
    [self.hideBtn setTitle:(item.itemHidden ? @"Show" : @"Hide") forState:UIControlStateNormal];
    self.hideBtn.backgroundColor = item.itemHidden
        ? [UIColor colorWithRed:0.85 green:0.28 blue:0.28 alpha:0.85]
        : [UIColor colorWithWhite:1.0 alpha:0.12];
}

- (void)updateOpacityUI {
    self.opacityValLabel.text = [NSString stringWithFormat:@"Alpha %d%%", (int)(self.overlayOpacity * 100.0 + 0.5)];
    for (RbxLayoutItemView *v in self.items) {
        [self applyVisualsForItem:v];
    }
}

- (void)itemTapped:(UITapGestureRecognizer *)g {
    RbxLayoutItemView *v = (RbxLayoutItemView *)g.view;
    if ([v isKindOfClass:[RbxLayoutItemView class]]) [self selectItem:v];
}

- (void)itemDragged:(UIPanGestureRecognizer *)g {
    RbxLayoutItemView *v = (RbxLayoutItemView *)g.view;
    if (![v isKindOfClass:[RbxLayoutItemView class]]) return;
    if (g.state == UIGestureRecognizerStateBegan) {
        [self selectItem:v];
    }
    CGPoint t = [g translationInView:self.canvasView];
    [g setTranslation:CGPointZero inView:self.canvasView];
    CGRect area = self.canvasView.bounds;
    if (area.size.width < 10.0 || area.size.height < 10.0) return;
    CGPoint c = CGPointMake(v.center.x + t.x, v.center.y + t.y);
    v.normX = MAX(0.0, MIN(1.0, c.x / area.size.width));
    v.normY = MAX(0.0, MIN(1.0, c.y / area.size.height));
    [self applyVisualsForItem:v];
}

- (void)sizeSliderChanged:(UISlider *)s {
    if (!self.selectedItem) return;
    CGFloat val = round(s.value * 20.0) / 20.0;
    self.selectedItem.itemScale = MAX(0.55, MIN(1.60, val));
    self.sizeValLabel.text = [NSString stringWithFormat:@"Size %d%%", (int)(self.selectedItem.itemScale * 100.0 + 0.5)];
    [self applyVisualsForItem:self.selectedItem];
}

- (void)opacitySliderChanged:(UISlider *)s {
    self.overlayOpacity = MAX(0.30, MIN(1.00, round(s.value * 20.0) / 20.0));
    [self updateOpacityUI];
}

- (void)toggleHideSelected {
    if (!self.selectedItem) return;
    const RbxLayoutCtrlDef *d = &kLayoutDefs[self.selectedItem.defIndex];
    if (!d->allowHide) return;
    self.selectedItem.itemHidden = !self.selectedItem.itemHidden;
    [self selectItem:self.selectedItem];
}

- (void)resetLayoutTapped {
    self.overlayOpacity = 1.0;
    self.opacitySlider.value = 1.0f;
    for (RbxLayoutItemView *v in self.items) {
        const RbxLayoutCtrlDef *d = &kLayoutDefs[v.defIndex];
        v.normX = d->defX;
        v.normY = d->defY;
        v.itemScale = 1.0;
        v.itemHidden = NO;
    }
    [self updateOpacityUI];
    if (self.selectedItem) [self selectItem:self.selectedItem];
}

- (void)cancelTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)saveTapped {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    for (RbxLayoutItemView *v in self.items) {
        dict[v.ctrlKey] = @{
            @"x": @(v.normX),
            @"y": @(v.normY),
            @"s": @(v.itemScale),
            @"h": @(v.itemHidden),
        };
    }
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setObject:dict forKey:kPrefControlsLayout];
    [ud setDouble:self.overlayOpacity forKey:kPrefControlsOpacity];
    [ud synchronize];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

@end

static UIWindow *g_launcher_win = nil;
static BOOL g_launcher_started = NO;
static void (*g_orig_did_finish_launching)(id, SEL, NSNotification *) = NULL;
static void (*g_orig_will_terminate)(id, SEL) = NULL;
static void *(*g_get_event_dispatcher)(void) = NULL;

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

@interface RbxLauncherVC : UIViewController <UIDocumentPickerDelegate>
@property (nonatomic, strong) UILabel *scaleValueLabel;
@property (nonatomic, strong) UISegmentedControl *presetControl;
@property (nonatomic, strong) UISlider *scaleSlider;
@property (nonatomic, strong) UISwitch *controlsSwitch;
@property (nonatomic, strong) UIButton *editLayoutBtn;
@property (nonatomic, strong) UIButton *importPlaceBtn;
@property (nonatomic, strong) UIButton *clearPlaceBtn;
@property (nonatomic, strong) UILabel *placeStatusLabel;
@property (nonatomic, copy) NSString *selectedPlacePath;
@property (nonatomic, strong) UIButton *logCopyBtn;
@property (nonatomic, strong) UIButton *launchBtn;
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

    UIView *contentView = [[UIView alloc] init];
    contentView.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:contentView];

    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [UIColor colorWithRed:0.11 green:0.12 blue:0.16 alpha:1.0];
    card.layer.cornerRadius = 18.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.09].CGColor;
    [contentView addSubview:card];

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
    [self.controlsSwitch addTarget:self action:@selector(controlsSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    [ctrlRow addArrangedSubview:ctrlText];
    [ctrlRow addArrangedSubview:self.controlsSwitch];
    [stack addArrangedSubview:ctrlRow];

    // Edit Controls Layout button
    self.editLayoutBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.editLayoutBtn setTitle:@"Edit Controls Layout" forState:UIControlStateNormal];
    [self.editLayoutBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.editLayoutBtn.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    self.editLayoutBtn.backgroundColor = [UIColor colorWithRed:0.17 green:0.50 blue:1.0 alpha:0.25];
    self.editLayoutBtn.layer.cornerRadius = 10.0;
    self.editLayoutBtn.layer.borderWidth = 1.0;
    self.editLayoutBtn.layer.borderColor = [UIColor colorWithRed:0.25 green:0.58 blue:1.0 alpha:0.55].CGColor;
    [self.editLayoutBtn.heightAnchor constraintEqualToConstant:38.0].active = YES;
    [self.editLayoutBtn addTarget:self action:@selector(editLayoutTapped:) forControlEvents:UIControlEventTouchUpInside];
    self.editLayoutBtn.enabled = savedControls;
    self.editLayoutBtn.alpha = savedControls ? 1.0 : 0.45;
    [stack addArrangedSubview:self.editLayoutBtn];

    // Import .rbxl / .rbxlx place file row
    UIStackView *placeRow = [[UIStackView alloc] init];
    placeRow.axis = UILayoutConstraintAxisHorizontal;
    placeRow.spacing = 8.0;

    self.importPlaceBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.importPlaceBtn setTitle:@"Import Place (.rbxl / .rbxlx)" forState:UIControlStateNormal];
    [self.importPlaceBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.importPlaceBtn.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    self.importPlaceBtn.backgroundColor = [UIColor colorWithRed:0.18 green:0.62 blue:0.42 alpha:0.32];
    self.importPlaceBtn.layer.cornerRadius = 10.0;
    self.importPlaceBtn.layer.borderWidth = 1.0;
    self.importPlaceBtn.layer.borderColor = [UIColor colorWithRed:0.24 green:0.78 blue:0.52 alpha:0.55].CGColor;
    [self.importPlaceBtn.heightAnchor constraintEqualToConstant:38.0].active = YES;
    [self.importPlaceBtn addTarget:self action:@selector(importPlaceTapped:) forControlEvents:UIControlEventTouchUpInside];

    self.clearPlaceBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.clearPlaceBtn setTitle:@"Clear" forState:UIControlStateNormal];
    [self.clearPlaceBtn setTitleColor:[UIColor colorWithWhite:0.90 alpha:1.0] forState:UIControlStateNormal];
    self.clearPlaceBtn.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    self.clearPlaceBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    self.clearPlaceBtn.layer.cornerRadius = 10.0;
    [self.clearPlaceBtn.widthAnchor constraintEqualToConstant:64.0].active = YES;
    [self.clearPlaceBtn.heightAnchor constraintEqualToConstant:38.0].active = YES;
    [self.clearPlaceBtn addTarget:self action:@selector(clearPlaceTapped:) forControlEvents:UIControlEventTouchUpInside];

    [placeRow addArrangedSubview:self.importPlaceBtn];
    [placeRow addArrangedSubview:self.clearPlaceBtn];
    [stack addArrangedSubview:placeRow];

    self.placeStatusLabel = [[UILabel alloc] init];
    self.placeStatusLabel.font = [UIFont systemFontOfSize:12.0];
    self.placeStatusLabel.textColor = [UIColor colorWithWhite:0.62 alpha:1.0];
    self.placeStatusLabel.numberOfLines = 2;
    [stack addArrangedSubview:self.placeStatusLabel];

    NSString *savedPlace = [ud stringForKey:kPrefSelectedPlace];
    if (savedPlace.length > 0 && [NSFileManager.defaultManager fileExistsAtPath:savedPlace]) {
        self.selectedPlacePath = savedPlace;
    }
    [self updatePlaceUI];

    // Utility buttons
    UIStackView *utilRow = [[UIStackView alloc] init];
    utilRow.axis = UILayoutConstraintAxisHorizontal;
    utilRow.distribution = UIStackViewDistributionFillEqually;
    utilRow.spacing = 10.0;

    self.logCopyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.logCopyBtn setTitle:@"Copy Last Log" forState:UIControlStateNormal];
    [self.logCopyBtn setTitleColor:[UIColor colorWithWhite:0.88 alpha:1.0] forState:UIControlStateNormal];
    self.logCopyBtn.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
    self.logCopyBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    self.logCopyBtn.layer.cornerRadius = 10.0;
    [self.logCopyBtn.heightAnchor constraintEqualToConstant:38.0].active = YES;
    [self.logCopyBtn addTarget:self action:@selector(copyLogTapped:) forControlEvents:UIControlEventTouchUpInside];

    UIButton *resetBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [resetBtn setTitle:@"Reset Defaults" forState:UIControlStateNormal];
    [resetBtn setTitleColor:[UIColor colorWithWhite:0.88 alpha:1.0] forState:UIControlStateNormal];
    resetBtn.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
    resetBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    resetBtn.layer.cornerRadius = 10.0;
    [resetBtn.heightAnchor constraintEqualToConstant:38.0].active = YES;
    [resetBtn addTarget:self action:@selector(resetTapped:) forControlEvents:UIControlEventTouchUpInside];

    [utilRow addArrangedSubview:self.logCopyBtn];
    [utilRow addArrangedSubview:resetBtn];
    [stack addArrangedSubview:utilRow];

    // Launch CTA
    self.launchBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.launchBtn setTitle:@"Launch Roblox Studio" forState:UIControlStateNormal];
    [self.launchBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.launchBtn.titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightBold];
    self.launchBtn.backgroundColor = [UIColor colorWithRed:0.17 green:0.50 blue:1.0 alpha:1.0];
    self.launchBtn.layer.cornerRadius = 12.0;
    [self.launchBtn.heightAnchor constraintEqualToConstant:48.0].active = YES;
    [self.launchBtn addTarget:self action:@selector(launchTapped:) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:self.launchBtn];

    // Layout constraints
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    NSLayoutConstraint *cardWidth = [card.widthAnchor constraintEqualToAnchor:contentView.widthAnchor constant:-32.0];
    cardWidth.priority = UILayoutPriorityDefaultHigh;
    NSLayoutConstraint *contentMinH = [contentView.heightAnchor constraintGreaterThanOrEqualToAnchor:scroll.frameLayoutGuide.heightAnchor];
    NSLayoutConstraint *centerY = [card.centerYAnchor constraintEqualToAnchor:contentView.centerYAnchor];
    centerY.priority = UILayoutPriorityDefaultLow;

    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],

        [contentView.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [contentView.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [contentView.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [contentView.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [contentView.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
        contentMinH,

        [card.centerXAnchor constraintEqualToAnchor:contentView.centerXAnchor],
        centerY,
        [card.topAnchor constraintGreaterThanOrEqualToAnchor:contentView.topAnchor constant:16.0],
        [card.bottomAnchor constraintLessThanOrEqualToAnchor:contentView.bottomAnchor constant:-16.0],
        cardWidth,
        [card.widthAnchor constraintLessThanOrEqualToConstant:520.0],

        [stack.topAnchor constraintEqualToAnchor:card.topAnchor constant:20.0],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-20.0],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20.0],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20.0],
    ]];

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

- (void)controlsSwitchChanged:(UISwitch *)sw {
    self.editLayoutBtn.enabled = sw.isOn;
    self.editLayoutBtn.alpha = sw.isOn ? 1.0 : 0.45;
}

- (void)editLayoutTapped:(id)sender {
    (void)sender;
    RbxLayoutEditorVC *ed = [[RbxLayoutEditorVC alloc] init];
    ed.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:ed animated:YES completion:nil];
}

- (void)updatePlaceUI {
    if (self.selectedPlacePath.length > 0 && [NSFileManager.defaultManager fileExistsAtPath:self.selectedPlacePath]) {
        self.placeStatusLabel.text = [NSString stringWithFormat:@"Selected place: %@", self.selectedPlacePath.lastPathComponent];
        self.placeStatusLabel.textColor = [UIColor colorWithRed:0.45 green:0.88 blue:0.64 alpha:1.0];
        self.clearPlaceBtn.hidden = NO;
    } else {
        self.selectedPlacePath = nil;
        self.placeStatusLabel.text = @"No place file selected (launches to Start Page).";
        self.placeStatusLabel.textColor = [UIColor colorWithWhite:0.60 alpha:1.0];
        self.clearPlaceBtn.hidden = YES;
    }
}

- (void)importPlaceTapped:(id)sender {
    (void)sender;
    UIDocumentPickerViewController *picker = nil;
    if (@available(iOS 14.0, *)) {
        picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeItem] asCopy:YES];
    } else {
        picker = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[@"public.item", @"public.data"]
                                                                        inMode:UIDocumentPickerModeImport];
    }
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)clearPlaceTapped:(id)sender {
    (void)sender;
    self.selectedPlacePath = nil;
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kPrefSelectedPlace];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [self updatePlaceUI];
}

- (void)showPlaceAlert:(NSString *)title message:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                                message:msg
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *src = urls.firstObject;
    if (!src) return;
    NSString *ext = src.pathExtension.lowercaseString;
    if (![ext isEqualToString:@"rbxl"] && ![ext isEqualToString:@"rbxlx"]) {
        [self showPlaceAlert:@"Unsupported File"
                     message:@"Please choose a Roblox place file ending in .rbxl or .rbxlx."];
        return;
    }

    BOOL accessing = [src startAccessingSecurityScopedResource];
    NSArray<NSURL *> *docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask];
    NSURL *docsDir = docs.firstObject ?: [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Documents"] isDirectory:YES];
    NSURL *placesDir = [docsDir URLByAppendingPathComponent:@"ImportedPlaces" isDirectory:YES];
    NSError *err = nil;
    [NSFileManager.defaultManager createDirectoryAtURL:placesDir withIntermediateDirectories:YES attributes:nil error:&err];
    NSString *fname = src.lastPathComponent.length > 0 ? src.lastPathComponent : [@"ImportedPlace." stringByAppendingString:ext];
    NSURL *dst = [placesDir URLByAppendingPathComponent:fname];
    [NSFileManager.defaultManager removeItemAtURL:dst error:nil];
    BOOL ok = [NSFileManager.defaultManager copyItemAtURL:src toURL:dst error:&err];
    if (accessing) [src stopAccessingSecurityScopedResource];

    if (!ok) {
        [self showPlaceAlert:@"Import Failed"
                     message:(err ? err.localizedDescription : @"Could not copy selected file into app Documents.")];
        return;
    }

    self.selectedPlacePath = dst.path;
    [[NSUserDefaults standardUserDefaults] setObject:self.selectedPlacePath forKey:kPrefSelectedPlace];
    [[NSUserDefaults standardUserDefaults] synchronize];
    rbx_launcher_log("launcher_ui: imported place %s", self.selectedPlacePath.fileSystemRepresentation);
    [self updatePlaceUI];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    (void)controller;
}

- (void)resetTapped:(id)sender {
    (void)sender;
    self.currentScale = 0.75;
    self.scaleSlider.value = 0.75f;
    self.controlsSwitch.on = YES;
    self.editLayoutBtn.enabled = YES;
    self.editLayoutBtn.alpha = 1.0;
    self.selectedPlacePath = nil;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud removeObjectForKey:kPrefControlsLayout];
    [ud removeObjectForKey:kPrefControlsOpacity];
    [ud removeObjectForKey:@"RbxPortLookSensitivity"];
    [ud removeObjectForKey:@"RbxPortCustomButtonsV1"];
    [ud removeObjectForKey:kPrefSelectedPlace];
    [ud synchronize];
    [self updatePlaceUI];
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
        [self.logCopyBtn setTitle:@"Copied!" forState:UIControlStateNormal];
    } else {
        [self.logCopyBtn setTitle:@"No Log Found" forState:UIControlStateNormal];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self.logCopyBtn setTitle:@"Copy Last Log" forState:UIControlStateNormal];
    });
}

- (void)launchTapped:(id)sender {
    (void)sender;
    if (g_launcher_started) return;
    self.launchBtn.enabled = NO;
    [self.launchBtn setTitle:@"Launching Roblox Studio..." forState:UIControlStateNormal];
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setDouble:self.currentScale forKey:kPrefScale];
    [ud setBool:self.controlsSwitch.isOn forKey:kPrefMobileControls];
    if (self.selectedPlacePath.length > 0 && [NSFileManager.defaultManager fileExistsAtPath:self.selectedPlacePath]) {
        strlcpy(g_selected_place_buf, self.selectedPlacePath.fileSystemRepresentation, sizeof g_selected_place_buf);
        [ud setObject:self.selectedPlacePath forKey:kPrefSelectedPlace];
    } else {
        g_selected_place_buf[0] = '\0';
        [ud removeObjectForKey:kPrefSelectedPlace];
    }
    [ud synchronize];
    if (self.onLaunch) self.onLaunch(self.currentScale, self.controlsSwitch.isOn);
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

@end

// Intercept +[QIOSApplicationStateTracker applicationDidFinishLaunching:] so UIKit finishes
// launching and enters UIApplicationMain's runloop cleanly while our native launcher UI is shown.
// Blocking inside studio_main() before QApplication::exec() prevents UIApplicationDidFinishLaunching
// from returning, leaving iOS stuck on a black launch screen.
static void rbx_hook_did_finish_launching(id self, SEL _cmd, NSNotification *note) {
    const char *synth = getenv("RBXPORT_SYNTH_AUTH");
    const char *skip = getenv("RBXPORT_SKIP_LAUNCHER");
    const char *direct = getenv("RBXPORT_DIRECT");
    const char *autoEnv = getenv("RBXPORT_LAUNCHER_AUTOLAUNCH_S");
    BOOL hasAuto = (autoEnv && *autoEnv && atoi(autoEnv) > 0);

    if ((skip && *skip == '1') || (direct && *direct == '1') || ((synth && *synth == '1') && !hasAuto)) {
        rbx_launcher_log("launcher_ui: skipped (synth=%s skip=%s direct=%s)",
                         synth ?: "-", skip ?: "-", direct ?: "-");
        if (g_orig_did_finish_launching) g_orig_did_finish_launching(self, _cmd, note);
        return;
    }

    g_launcher_started = NO;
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
    if (win.bounds.size.width <= 0.0 || win.bounds.size.height <= 0.0) {
        win.frame = UIScreen.mainScreen.bounds;
    }
    win.backgroundColor = [UIColor colorWithRed:0.07 green:0.08 blue:0.10 alpha:1.0];
    win.windowLevel = UIWindowLevelAlert + 10.0;

    RbxLauncherVC *vc = [[RbxLauncherVC alloc] init];
    id savedSelf = self;
    NSNotification *savedNote = note;
    vc.onLaunch = ^(double scale, BOOL mobileControls) {
        if (g_launcher_started) return;
        g_launcher_started = YES;
        apply_launch_env(scale, mobileControls);
        rbx_launcher_log("launcher_ui: launching Studio (scale=%.2f, mobile_controls=%d)",
                         clamp_scale(scale), mobileControls ? 1 : 0);

        // Replace launcher UI with a lightweight loading screen instead of hiding
        // g_launcher_win immediately (which leaves a pitch-black screen while Studio
        // fetches startup config / loads fonts before creating its first QUIWindow).
        if (g_launcher_win) {
            UIViewController *loadingVC = [[UIViewController alloc] init];
            loadingVC.view.backgroundColor = [UIColor colorWithRed:0.07 green:0.08 blue:0.10 alpha:1.0];

            UIActivityIndicatorView *spin = nil;
            if (@available(iOS 13.0, *)) {
                spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
                spin.color = [UIColor whiteColor];
            } else {
                spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleWhiteLarge];
            }
            spin.translatesAutoresizingMaskIntoConstraints = NO;
            [spin startAnimating];

            UILabel *lbl = [[UILabel alloc] init];
            lbl.translatesAutoresizingMaskIntoConstraints = NO;
            lbl.text = @"Starting Roblox Studio...";
            lbl.font = [UIFont systemFontOfSize:18.0 weight:UIFontWeightSemibold];
            lbl.textColor = [UIColor whiteColor];
            lbl.textAlignment = NSTextAlignmentCenter;

            UILabel *sub = [[UILabel alloc] init];
            sub.translatesAutoresizingMaskIntoConstraints = NO;
            sub.text = @"Connecting to Roblox & loading assets";
            sub.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular];
            sub.textColor = [UIColor colorWithWhite:0.62 alpha:1.0];
            sub.textAlignment = NSTextAlignmentCenter;

            UIStackView *st = [[UIStackView alloc] initWithArrangedSubviews:@[spin, lbl, sub]];
            st.translatesAutoresizingMaskIntoConstraints = NO;
            st.axis = UILayoutConstraintAxisVertical;
            st.alignment = UIStackViewAlignmentCenter;
            st.spacing = 10.0;
            [loadingVC.view addSubview:st];
            [NSLayoutConstraint activateConstraints:@[
                [st.centerXAnchor constraintEqualToAnchor:loadingVC.view.centerXAnchor],
                [st.centerYAnchor constraintEqualToAnchor:loadingVC.view.centerYAnchor],
            ]];

            g_launcher_win.rootViewController = loadingVC;
            g_launcher_win.userInteractionEnabled = NO;
            g_launcher_win.windowLevel = UIWindowLevelNormal - 1.0;

            __block id obs = nil;
            obs = [NSNotificationCenter.defaultCenter addObserverForName:UIWindowDidBecomeVisibleNotification
                                                                  object:nil
                                                                   queue:NSOperationQueue.mainQueue
                                                              usingBlock:^(NSNotification *n) {
                id w = n.object;
                if (!w || w == g_launcher_win) return;
                const char *cname = class_getName(object_getClass(w));
                if (cname && strstr(cname, "QUIWindow")) {
                    if (g_launcher_win) {
                        g_launcher_win.hidden = YES;
                        g_launcher_win.rootViewController = nil;
                        g_launcher_win = nil;
                    }
                    if (obs) {
                        [NSNotificationCenter.defaultCenter removeObserver:obs];
                        obs = nil;
                    }
                }
            }];
        }

        // Let UIKit commit one frame of the loading screen before Studio's main() runs.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            if (g_orig_did_finish_launching) {
                g_orig_did_finish_launching(savedSelf, _cmd, savedNote);
            }
        });
    };

    win.rootViewController = vc;
    [win makeKeyAndVisible];
    g_launcher_win = win;
    rbx_launcher_log("launcher_ui: presented window bounds=%.0fx%.0f scene=%p",
                     win.bounds.size.width, win.bounds.size.height, scene);

    if (hasAuto) {
        int sec = atoi(autoEnv);
        rbx_launcher_log("launcher_ui: auto-launch scheduled in %ds", sec);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!g_launcher_started) {
                [vc launchTapped:nil];
            }
        });
    }
}

static void rbx_hook_will_terminate(id self, SEL _cmd) {
    if (!g_launcher_started || (g_get_event_dispatcher && !g_get_event_dispatcher())) {
        rbx_launcher_log("launcher_ui: skipped applicationWillTerminate (started=%d)", g_launcher_started ? 1 : 0);
        return;
    }
    if (g_orig_will_terminate) g_orig_will_terminate(self, _cmd);
}

void rbx_install_launcher_hook(void) {
    Class cls = objc_getClass("QIOSApplicationStateTracker");
    if (!cls) {
        rbx_launcher_log("launcher_ui: QIOSApplicationStateTracker class not found");
        return;
    }
    SEL sel = @selector(applicationDidFinishLaunching:);
    Method m = class_getClassMethod(cls, sel);
    if (!m) {
        rbx_launcher_log("launcher_ui: +[QIOSApplicationStateTracker applicationDidFinishLaunching:] not found");
        return;
    }
    g_orig_did_finish_launching = (void (*)(id, SEL, NSNotification *))method_getImplementation(m);
    method_setImplementation(m, (IMP)rbx_hook_did_finish_launching);
    rbx_launcher_log("launcher_ui: hooked +[QIOSApplicationStateTracker applicationDidFinishLaunching:]");

    g_get_event_dispatcher = (void *(*)(void))dlsym(RTLD_DEFAULT, "_ZN16QCoreApplication15eventDispatcherEv");
    Method termM = class_getClassMethod(cls, @selector(applicationWillTerminate));
    if (termM) {
        g_orig_will_terminate = (void (*)(id, SEL))method_getImplementation(termM);
        method_setImplementation(termM, (IMP)rbx_hook_will_terminate);
    }
}
