// Native UIKit mobile controls overlay compiled into libqios.dylib.
// Injects real Qt keyboard, mouse (right/middle drag for orbit/pan), and wheel (zoom) events
// into Studio's active / 3D viewport QWindow.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <QtCore/QCoreApplication>
#include <QtCore/QEvent>
#include <QtCore/QMetaObject>
#include <QtCore/QPoint>
#include <QtCore/QPointF>
#include <QtCore/QPointer>
#include <QtCore/QString>
#include <QtGui/QGuiApplication>
#include <QtGui/QKeyEvent>
#include <QtGui/QMouseEvent>
#include <QtGui/QWheelEvent>
#include <QtGui/QWindow>
#include <stdlib.h>
#include <stdio.h>
#include <math.h>

// ---- Qt event injection helpers ----

static QWindow *rbx_find_top_window(void) {
    QWindow *bestExposed = nullptr;
    qint64 bestExposedArea = 0;
    QWindow *bestAny = nullptr;
    qint64 bestAnyArea = 0;
    const auto wins = QGuiApplication::allWindows();
    for (QWindow *w : wins) {
        if (!w || !w->isVisible() || w->parent() != nullptr) continue;
        QSize sz = w->size();
        qint64 area = (qint64)sz.width() * (qint64)sz.height();
        if (area < 10000) continue;
        if (w->isExposed() && area > bestExposedArea) {
            bestExposedArea = area;
            bestExposed = w;
        }
        if (area > bestAnyArea) {
            bestAnyArea = area;
            bestAny = w;
        }
    }
    return bestExposed ? bestExposed : bestAny;
}

static QWindow *rbx_find_key_window(void) {
    if (QWindow *fw = QGuiApplication::focusWindow()) {
        if (fw->isVisible()) return fw;
    }
    return rbx_find_top_window();
}

static QWindow *rbx_find_viewport_window(void) {
    // Only pick a child QWindow if it is exposed AND explicitly looks like a 3D viewport
    // (Studio creates ~90+ child QWindows for docks/ribbons/hidden tabs).
    // Otherwise fall back to the top-level focus window so Qt hit-tests center-screen
    // into the active 3D viewport widget.
    QWindow *bestNamed = nullptr;
    qint64 bestNamedArea = 0;
    const auto wins = QGuiApplication::allWindows();
    for (QWindow *w : wins) {
        if (!w || !w->isVisible() || !w->isExposed() || w->parent() == nullptr) continue;
        QSize sz = w->size();
        qint64 area = (qint64)sz.width() * (qint64)sz.height();
        if (area < 10000) continue;
        QString name = w->objectName();
        if (name.contains(QStringLiteral("OGRE"), Qt::CaseInsensitive) ||
            name.contains(QStringLiteral("Viewport"), Qt::CaseInsensitive) ||
            name.contains(QStringLiteral("Render"), Qt::CaseInsensitive) ||
            name.contains(QStringLiteral("Game"), Qt::CaseInsensitive)) {
            if (area > bestNamedArea) {
                bestNamedArea = area;
                bestNamed = w;
            }
        }
    }
    if (bestNamed) return bestNamed;
    return rbx_find_key_window();
}

static bool g_shift_held = false;

// Map Qt::Key to macOS Carbon kVK_* virtual keycode.
// Roblox Studio's macOS Qt input handler reads QKeyEvent::nativeVirtualKey()
// (where 0x00 == kVK_ANSI_A!). Without this, every synthetic QKeyEvent defaults
// to nativeVirtualKey == 0 and Studio treats every key as 'A'.
static quint32 rbx_qt_to_macos_vk(int qtKey) {
    switch (qtKey) {
        case Qt::Key_A: return 0x00;
        case Qt::Key_S: return 0x01;
        case Qt::Key_D: return 0x02;
        case Qt::Key_F: return 0x03;
        case Qt::Key_H: return 0x04;
        case Qt::Key_G: return 0x05;
        case Qt::Key_Z: return 0x06;
        case Qt::Key_X: return 0x07;
        case Qt::Key_C: return 0x08;
        case Qt::Key_V: return 0x09;
        case Qt::Key_B: return 0x0B;
        case Qt::Key_Q: return 0x0C;
        case Qt::Key_W: return 0x0D;
        case Qt::Key_E: return 0x0E;
        case Qt::Key_R: return 0x0F;
        case Qt::Key_Y: return 0x10;
        case Qt::Key_T: return 0x11;
        case Qt::Key_1: return 0x12;
        case Qt::Key_2: return 0x13;
        case Qt::Key_3: return 0x14;
        case Qt::Key_4: return 0x15;
        case Qt::Key_6: return 0x16;
        case Qt::Key_5: return 0x17;
        case Qt::Key_Equal: return 0x18;
        case Qt::Key_9: return 0x19;
        case Qt::Key_7: return 0x1A;
        case Qt::Key_Minus: return 0x1B;
        case Qt::Key_8: return 0x1C;
        case Qt::Key_0: return 0x1D;
        case Qt::Key_BracketRight: return 0x1E;
        case Qt::Key_O: return 0x1F;
        case Qt::Key_U: return 0x20;
        case Qt::Key_BracketLeft: return 0x21;
        case Qt::Key_I: return 0x22;
        case Qt::Key_P: return 0x23;
        case Qt::Key_Return: return 0x24;
        case Qt::Key_Enter: return 0x4C;
        case Qt::Key_L: return 0x25;
        case Qt::Key_J: return 0x26;
        case Qt::Key_Apostrophe: return 0x27;
        case Qt::Key_K: return 0x28;
        case Qt::Key_Semicolon: return 0x29;
        case Qt::Key_Backslash: return 0x2A;
        case Qt::Key_Comma: return 0x2B;
        case Qt::Key_Slash: return 0x2C;
        case Qt::Key_N: return 0x2D;
        case Qt::Key_M: return 0x2E;
        case Qt::Key_Period: return 0x2F;
        case Qt::Key_Tab: return 0x30;
        case Qt::Key_Space: return 0x31;
        case Qt::Key_QuoteLeft: return 0x32;
        case Qt::Key_Backspace: return 0x33;
        case Qt::Key_Escape: return 0x35;
        case Qt::Key_Control: return 0x37; // kVK_Command (Qt maps ControlModifier to Cmd on macOS)
        case Qt::Key_Shift: return 0x38;
        case Qt::Key_Alt: return 0x3A;
        case Qt::Key_Meta: return 0x3B;    // kVK_Control
        case Qt::Key_Delete: return 0x75;
        case Qt::Key_F1: return 0x7A;
        case Qt::Key_F2: return 0x78;
        case Qt::Key_F3: return 0x63;
        case Qt::Key_F4: return 0x76;
        case Qt::Key_F5: return 0x60;
        case Qt::Key_F6: return 0x61;
        case Qt::Key_F7: return 0x62;
        case Qt::Key_F8: return 0x64;
        case Qt::Key_Left: return 0x7B;
        case Qt::Key_Right: return 0x7C;
        case Qt::Key_Down: return 0x7D;
        case Qt::Key_Up: return 0x7E;
        default: return 0xFF; // Never 0 (kVK_ANSI_A)
    }
}

static quint32 rbx_qt_to_macos_mods(Qt::KeyboardModifiers mods) {
    quint32 m = 0;
    if (mods & Qt::ShiftModifier)   m |= 0x020000; // NSEventModifierFlagShift
    if (mods & Qt::ControlModifier) m |= 0x100000; // NSEventModifierFlagCommand
    if (mods & Qt::AltModifier)     m |= 0x080000; // NSEventModifierFlagOption
    if (mods & Qt::MetaModifier)    m |= 0x040000; // NSEventModifierFlagControl
    return m;
}

static QString rbx_default_key_text(int qtKey, Qt::KeyboardModifiers mods) {
    if (qtKey >= Qt::Key_A && qtKey <= Qt::Key_Z) {
        char base = (mods & Qt::ShiftModifier) ? 'A' : 'a';
        return QString(QChar(base + (qtKey - Qt::Key_A)));
    }
    if (qtKey >= Qt::Key_0 && qtKey <= Qt::Key_9) {
        return QString(QChar('0' + (qtKey - Qt::Key_0)));
    }
    if (qtKey == Qt::Key_Space) return QStringLiteral(" ");
    if (qtKey == Qt::Key_Return || qtKey == Qt::Key_Enter) return QStringLiteral("\r");
    return QString();
}

static int g_ctrl_log_count = 0;

static void rbx_send_key_to(QWindow *w, int qtKey, bool press, Qt::KeyboardModifiers mods = Qt::NoModifier, const QString &text = QString()) {
    if (!w) return;
    if (g_shift_held && qtKey != Qt::Key_Shift) mods |= Qt::ShiftModifier;
    QEvent::Type t = press ? QEvent::KeyPress : QEvent::KeyRelease;
    quint32 vk = rbx_qt_to_macos_vk(qtKey);
    quint32 nmods = rbx_qt_to_macos_mods(mods);
    QString keyText = text.isEmpty() ? rbx_default_key_text(qtKey, mods) : text;
    if (press && g_ctrl_log_count < 12) {
        g_ctrl_log_count++;
        QObject *fo = QGuiApplication::focusObject();
        const char *foCls = (fo && fo->metaObject()) ? fo->metaObject()->className() : "null";
        QByteArray wName = w->objectName().toUtf8();
        fprintf(stderr, "mobile_ctrl: key=0x%x vk=0x%x mods=0x%x win=%p(%s) focus=%s\n",
                qtKey, vk, nmods, (void *)w, wName.constData(), foCls);
        fflush(stderr);
    }
    QCoreApplication::postEvent(w, new QKeyEvent(t, qtKey, mods, vk, vk, nmods, keyText));
}

static void rbx_send_key(int qtKey, bool press, Qt::KeyboardModifiers mods = Qt::NoModifier, const QString &text = QString()) {
    QWindow *w = rbx_find_key_window();
    rbx_send_key_to(w, qtKey, press, mods, text);
}

static void rbx_tap_key(int qtKey, Qt::KeyboardModifiers mods = Qt::NoModifier, const QString &text = QString()) {
    rbx_send_key(qtKey, true, mods, text);
    rbx_send_key(qtKey, false, mods, text);
}

static void rbx_send_mouse(QWindow *w, QEvent::Type type, const QPointF &local,
                           Qt::MouseButton btn, Qt::MouseButtons buttons) {
    if (!w) return;
    QPointF global = QPointF(w->mapToGlobal(local.toPoint()));
    QCoreApplication::postEvent(w, new QMouseEvent(type, local, global, btn, buttons, Qt::NoModifier));
}

static void rbx_send_wheel(int deltaY) {
    QWindow *w = rbx_find_viewport_window();
    if (!w) return;
    QPointF local(w->width() * 0.5, w->height() * 0.5);
    QPointF global = QPointF(w->mapToGlobal(local.toPoint()));
    QCoreApplication::postEvent(w, new QWheelEvent(local, global, QPoint(0, 0), QPoint(0, deltaY),
                                                   Qt::NoButton, Qt::NoModifier, Qt::NoScrollPhase, false));
}

// ---- Virtual WASD Joystick ----

@interface RbxJoystickView : UIView
@property (nonatomic, strong) UIView *knob;
@property (nonatomic, assign) BOOL keyW, keyA, keyS, keyD;
@end

@implementation RbxJoystickView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:0.55];
        self.layer.cornerRadius = frame.size.width * 0.5;
        self.layer.borderWidth = 1.5;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;

        UILabel *lbl = [[UILabel alloc] initWithFrame:self.bounds];
        lbl.text = @"WASD";
        lbl.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightBold];
        lbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.35];
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:lbl];

        CGFloat ks = 44.0;
        self.knob = [[UIView alloc] initWithFrame:CGRectMake(0, 0, ks, ks)];
        self.knob.center = CGPointMake(frame.size.width * 0.5, frame.size.height * 0.5);
        self.knob.backgroundColor = [UIColor colorWithRed:0.25 green:0.58 blue:1.0 alpha:0.78];
        self.knob.layer.cornerRadius = ks * 0.5;
        self.knob.layer.borderWidth = 1.5;
        self.knob.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.65].CGColor;
        self.knob.userInteractionEnabled = NO;
        [self addSubview:self.knob];
    }
    return self;
}

- (void)setKey:(int)qtKey held:(BOOL)want state:(BOOL *)cur {
    if (*cur == want) return;
    *cur = want;
    rbx_send_key(qtKey, want);
}

- (void)updateWithPoint:(CGPoint)pt {
    CGPoint c = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    CGFloat maxR = self.bounds.size.width * 0.5 - 22.0;
    CGFloat dx = pt.x - c.x;
    CGFloat dy = pt.y - c.y;
    CGFloat dist = hypot(dx, dy);
    if (dist > maxR && dist > 0.001) {
        dx = dx * maxR / dist;
        dy = dy * maxR / dist;
    }
    self.knob.center = CGPointMake(c.x + dx, c.y + dy);

    CGFloat nx = dx / maxR;
    CGFloat ny = dy / maxR;
    const CGFloat dead = 0.25;
    [self setKey:Qt::Key_W held:(ny < -dead) state:&_keyW];
    [self setKey:Qt::Key_S held:(ny > dead)  state:&_keyS];
    [self setKey:Qt::Key_A held:(nx < -dead) state:&_keyA];
    [self setKey:Qt::Key_D held:(nx > dead)  state:&_keyD];
}

- (void)resetStick {
    self.knob.center = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    [self setKey:Qt::Key_W held:NO state:&_keyW];
    [self setKey:Qt::Key_S held:NO state:&_keyS];
    [self setKey:Qt::Key_A held:NO state:&_keyA];
    [self setKey:Qt::Key_D held:NO state:&_keyD];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self updateWithPoint:[touches.anyObject locationInView:self]];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self updateWithPoint:[touches.anyObject locationInView:self]];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches; (void)event;
    [self resetStick];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches; (void)event;
    [self resetStick];
}
@end

// ---- Camera Look / Orbit / Pan Touchpad ----

@interface RbxLookPadView : UIView
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, assign) BOOL panMode; // NO = RightButton (orbit/look), YES = MiddleButton (pan)
@property (nonatomic, assign) CGPoint lastTouch;
@property (nonatomic, assign) QPointF virtualPos;
@property (nonatomic, assign) QWindow *activeWin;
@property (nonatomic, assign) Qt::MouseButton activeBtn;
@end

@implementation RbxLookPadView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:0.55];
        self.layer.cornerRadius = 18.0;
        self.layer.borderWidth = 1.5;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;

        self.titleLabel = [[UILabel alloc] initWithFrame:self.bounds];
        self.titleLabel.text = @"LOOK\n(Drag)";
        self.titleLabel.numberOfLines = 2;
        self.titleLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
        self.titleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.45];
        self.titleLabel.textAlignment = NSTextAlignmentCenter;
        self.titleLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:self.titleLabel];
    }
    return self;
}

- (void)setPanMode:(BOOL)panMode {
    _panMode = panMode;
    self.titleLabel.text = panMode ? @"PAN\n(Drag)" : @"LOOK\n(Drag)";
    self.layer.borderColor = panMode
        ? [UIColor colorWithRed:1.0 green:0.72 blue:0.20 alpha:0.70].CGColor
        : [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    QWindow *w = rbx_find_viewport_window();
    if (!w) return;
    self.activeWin = w;
    self.activeBtn = self.panMode ? Qt::MiddleButton : Qt::RightButton;
    self.lastTouch = [touches.anyObject locationInView:self];
    self.virtualPos = QPointF(w->width() * 0.5, w->height() * 0.5);
    rbx_send_mouse(w, QEvent::MouseButtonPress, self.virtualPos, self.activeBtn, self.activeBtn);
    self.backgroundColor = [UIColor colorWithRed:0.15 green:0.32 blue:0.60 alpha:0.65];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (!self.activeWin) return;
    CGPoint pt = [touches.anyObject locationInView:self];
    CGFloat dx = (pt.x - self.lastTouch.x) * 1.6;
    CGFloat dy = (pt.y - self.lastTouch.y) * 1.6;
    self.lastTouch = pt;
    self.virtualPos = QPointF(self.virtualPos.x() + dx, self.virtualPos.y() + dy);
    rbx_send_mouse(self.activeWin, QEvent::MouseMove, self.virtualPos, Qt::NoButton, self.activeBtn);
}

- (void)endLook {
    if (self.activeWin) {
        rbx_send_mouse(self.activeWin, QEvent::MouseButtonRelease, self.virtualPos, self.activeBtn, Qt::NoButton);
        self.activeWin = nullptr;
    }
    self.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:0.55];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches; (void)event;
    [self endLook];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches; (void)event;
    [self endLook];
}
@end

// ---- Hidden UITextField for iOS On-Screen Keyboard Bridge ----

@interface RbxKeyboardBridge : UITextField <UITextFieldDelegate>
@end

@implementation RbxKeyboardBridge

- (instancetype)init {
    if ((self = [super initWithFrame:CGRectMake(-100, -100, 10, 10)])) {
        self.delegate = self;
        self.autocorrectionType = UITextAutocorrectionTypeNo;
        self.autocapitalizationType = UITextAutocapitalizationTypeNone;
        self.spellCheckingType = UITextSpellCheckingTypeNo;
        self.text = @" "; // sentinel space so Backspace always fires
    }
    return self;
}

- (BOOL)textField:(UITextField *)textField shouldChangeCharactersInRange:(NSRange)range replacementString:(NSString *)string {
    (void)textField;
    if (string.length == 0 && range.length > 0) {
        rbx_tap_key(Qt::Key_Backspace);
        self.text = @" ";
        return NO;
    }
    for (NSUInteger i = 0; i < string.length; i++) {
        unichar ch = [string characterAtIndex:i];
        if (ch == '\n' || ch == '\r') {
            rbx_tap_key(Qt::Key_Return, Qt::NoModifier, QStringLiteral("\r"));
        } else {
            QString qs = QString(QChar(ch));
            int qtKey = (ch >= 'a' && ch <= 'z') ? (Qt::Key_A + (ch - 'a')) : (int)ch;
            rbx_tap_key(qtKey, Qt::NoModifier, qs);
        }
    }
    self.text = @" ";
    return NO;
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    rbx_tap_key(Qt::Key_Return, Qt::NoModifier, QStringLiteral("\r"));
    [textField resignFirstResponder];
    return NO;
}
@end

// ---- Passthrough Overlay Window & Controller ----

@interface RbxPassthroughView : UIView
@end
@implementation RbxPassthroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;
}
@end

@interface RbxMobileControlsWindow : UIWindow
@end
@implementation RbxMobileControlsWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    if (v == self || v == self.rootViewController.view) return nil;
    return v;
}
@end

@interface RbxMobileControlsVC : UIViewController
@property (nonatomic, strong) UIView *controlsContainer;
@property (nonatomic, strong) UIButton *togglePill;
@property (nonatomic, strong) RbxJoystickView *joystick;
@property (nonatomic, strong) RbxLookPadView *lookPad;
@property (nonatomic, strong) UIButton *panBtn;
@property (nonatomic, strong) UIButton *shiftBtn;
@property (nonatomic, strong) RbxKeyboardBridge *kbBridge;
@property (nonatomic, assign) BOOL shiftHeld;
@property (nonatomic, assign) BOOL expanded;
@property (nonatomic, strong) NSTimer *zoomTimer;
@property (nonatomic, assign) int zoomDir;
@end

@implementation RbxMobileControlsVC

- (void)loadView {
    self.view = [[RbxPassthroughView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.view.backgroundColor = [UIColor clearColor];
}

- (UIButton *)makeBtn:(NSString *)title size:(CGSize)sz {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
    b.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:0.62];
    b.layer.cornerRadius = 9.0;
    b.layer.borderWidth = 1.0;
    b.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    [b.widthAnchor constraintEqualToConstant:sz.width].active = YES;
    [b.heightAnchor constraintEqualToConstant:sz.height].active = YES;
    return b;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.expanded = YES;

    self.kbBridge = [[RbxKeyboardBridge alloc] init];
    [self.view addSubview:self.kbBridge];

    // Container for all controls except the toggle pill
    self.controlsContainer = [[RbxPassthroughView alloc] init];
    self.controlsContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.controlsContainer];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.controlsContainer.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.controlsContainer.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [self.controlsContainer.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [self.controlsContainer.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
    ]];

    // Draggable Collapse/Expand Pill
    self.togglePill = [UIButton buttonWithType:UIButtonTypeSystem];
    self.togglePill.frame = CGRectMake(UIScreen.mainScreen.bounds.size.width - 96, 10, 74, 28);
    [self.togglePill setTitle:@"Controls" forState:UIControlStateNormal];
    [self.togglePill setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.togglePill.titleLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
    self.togglePill.backgroundColor = [UIColor colorWithRed:0.15 green:0.48 blue:0.95 alpha:0.82];
    self.togglePill.layer.cornerRadius = 14.0;
    self.togglePill.layer.borderWidth = 1.0;
    self.togglePill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    [self.togglePill addTarget:self action:@selector(toggleControls) forControlEvents:UIControlEventTouchUpInside];
    UIPanGestureRecognizer *panPill = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragPill:)];
    [self.togglePill addGestureRecognizer:panPill];
    [self.view addSubview:self.togglePill];

    // Left: WASD Joystick + E/Q/Shift column
    self.joystick = [[RbxJoystickView alloc] initWithFrame:CGRectMake(0, 0, 108, 108)];
    self.joystick.translatesAutoresizingMaskIntoConstraints = NO;
    [self.controlsContainer addSubview:self.joystick];

    UIButton *btnUp = [self makeBtn:@"E ↑" size:CGSizeMake(40, 32)];
    [btnUp addTarget:self action:@selector(keyEDown) forControlEvents:UIControlEventTouchDown];
    [btnUp addTarget:self action:@selector(keyEUp) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];

    UIButton *btnDn = [self makeBtn:@"Q ↓" size:CGSizeMake(40, 32)];
    [btnDn addTarget:self action:@selector(keyQDown) forControlEvents:UIControlEventTouchDown];
    [btnDn addTarget:self action:@selector(keyQUp) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];

    self.shiftBtn = [self makeBtn:@"Slow" size:CGSizeMake(40, 28)];
    [self.shiftBtn addTarget:self action:@selector(toggleShift) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *leftCol = [[UIStackView alloc] initWithArrangedSubviews:@[btnUp, btnDn, self.shiftBtn]];
    leftCol.translatesAutoresizingMaskIntoConstraints = NO;
    leftCol.axis = UILayoutConstraintAxisVertical;
    leftCol.spacing = 6.0;
    [self.controlsContainer addSubview:leftCol];

    // Right: Look/Orbit Pad + Pan toggle + Zoom +/-
    self.lookPad = [[RbxLookPadView alloc] initWithFrame:CGRectMake(0, 0, 112, 108)];
    self.lookPad.translatesAutoresizingMaskIntoConstraints = NO;
    [self.controlsContainer addSubview:self.lookPad];

    self.panBtn = [self makeBtn:@"Pan" size:CGSizeMake(42, 30)];
    [self.panBtn addTarget:self action:@selector(togglePan) forControlEvents:UIControlEventTouchUpInside];

    UIButton *btnZoomIn = [self makeBtn:@"+" size:CGSizeMake(42, 32)];
    [btnZoomIn addTarget:self action:@selector(zoomInDown) forControlEvents:UIControlEventTouchDown];
    [btnZoomIn addTarget:self action:@selector(zoomStop) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];

    UIButton *btnZoomOut = [self makeBtn:@"−" size:CGSizeMake(42, 32)];
    [btnZoomOut addTarget:self action:@selector(zoomOutDown) forControlEvents:UIControlEventTouchDown];
    [btnZoomOut addTarget:self action:@selector(zoomStop) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];

    UIStackView *rightCol = [[UIStackView alloc] initWithArrangedSubviews:@[self.panBtn, btnZoomIn, btnZoomOut]];
    rightCol.translatesAutoresizingMaskIntoConstraints = NO;
    rightCol.axis = UILayoutConstraintAxisVertical;
    rightCol.spacing = 6.0;
    [self.controlsContainer addSubview:rightCol];

    // Bottom-center quick action bar
    UIButton *bSel = [self makeBtn:@"Sel" size:CGSizeMake(36, 30)];
    [bSel addTarget:self action:@selector(toolSel) forControlEvents:UIControlEventTouchUpInside];
    UIButton *bMov = [self makeBtn:@"Mov" size:CGSizeMake(36, 30)];
    [bMov addTarget:self action:@selector(toolMov) forControlEvents:UIControlEventTouchUpInside];
    UIButton *bScl = [self makeBtn:@"Scl" size:CGSizeMake(36, 30)];
    [bScl addTarget:self action:@selector(toolScl) forControlEvents:UIControlEventTouchUpInside];
    UIButton *bRot = [self makeBtn:@"Rot" size:CGSizeMake(36, 30)];
    [bRot addTarget:self action:@selector(toolRot) forControlEvents:UIControlEventTouchUpInside];
    UIButton *bFoc = [self makeBtn:@"F" size:CGSizeMake(30, 30)];
    [bFoc addTarget:self action:@selector(actFocus) forControlEvents:UIControlEventTouchUpInside];
    UIButton *bDel = [self makeBtn:@"Del" size:CGSizeMake(34, 30)];
    [bDel addTarget:self action:@selector(actDelete) forControlEvents:UIControlEventTouchUpInside];
    UIButton *bUndo = [self makeBtn:@"Undo" size:CGSizeMake(40, 30)];
    [bUndo addTarget:self action:@selector(actUndo) forControlEvents:UIControlEventTouchUpInside];
    UIButton *bJump = [self makeBtn:@"Jump" size:CGSizeMake(40, 30)];
    [bJump addTarget:self action:@selector(keySpaceDown) forControlEvents:UIControlEventTouchDown];
    [bJump addTarget:self action:@selector(keySpaceUp) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    UIButton *bKB = [self makeBtn:@"KB" size:CGSizeMake(32, 30)];
    [bKB addTarget:self action:@selector(toggleKeyboard) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *bar = [[UIStackView alloc] initWithArrangedSubviews:@[bSel, bMov, bScl, bRot, bFoc, bDel, bUndo, bJump, bKB]];
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    bar.axis = UILayoutConstraintAxisHorizontal;
    bar.spacing = 4.0;
    [self.controlsContainer addSubview:bar];

    [NSLayoutConstraint activateConstraints:@[
        [self.joystick.leadingAnchor constraintEqualToAnchor:self.controlsContainer.leadingAnchor constant:12.0],
        [self.joystick.bottomAnchor constraintEqualToAnchor:self.controlsContainer.bottomAnchor constant:-12.0],
        [self.joystick.widthAnchor constraintEqualToConstant:108.0],
        [self.joystick.heightAnchor constraintEqualToConstant:108.0],

        [leftCol.leadingAnchor constraintEqualToAnchor:self.joystick.trailingAnchor constant:8.0],
        [leftCol.bottomAnchor constraintEqualToAnchor:self.joystick.bottomAnchor],

        [self.lookPad.trailingAnchor constraintEqualToAnchor:self.controlsContainer.trailingAnchor constant:-12.0],
        [self.lookPad.bottomAnchor constraintEqualToAnchor:self.controlsContainer.bottomAnchor constant:-12.0],
        [self.lookPad.widthAnchor constraintEqualToConstant:112.0],
        [self.lookPad.heightAnchor constraintEqualToConstant:108.0],

        [rightCol.trailingAnchor constraintEqualToAnchor:self.lookPad.leadingAnchor constant:-8.0],
        [rightCol.bottomAnchor constraintEqualToAnchor:self.lookPad.bottomAnchor],

        [bar.centerXAnchor constraintEqualToAnchor:self.controlsContainer.centerXAnchor],
        [bar.bottomAnchor constraintEqualToAnchor:self.controlsContainer.bottomAnchor constant:-10.0],
    ]];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // Keep draggable pill within screen bounds on rotation
    CGRect b = self.view.bounds;
    CGRect f = self.togglePill.frame;
    if (f.origin.x > b.size.width - f.size.width - 6) f.origin.x = b.size.width - f.size.width - 12;
    if (f.origin.x < 6) f.origin.x = 6;
    if (f.origin.y > b.size.height - f.size.height - 6) f.origin.y = b.size.height - f.size.height - 12;
    if (f.origin.y < 6) f.origin.y = 6;
    self.togglePill.frame = f;
}

- (void)dragPill:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:self.view];
    CGPoint c = self.togglePill.center;
    c.x += t.x; c.y += t.y;
    self.togglePill.center = c;
    [g setTranslation:CGPointZero inView:self.view];
}

- (void)toggleControls {
    self.expanded = !self.expanded;
    self.controlsContainer.hidden = !self.expanded;
    [self.togglePill setTitle:(self.expanded ? @"Controls" : @"Show Pad") forState:UIControlStateNormal];
}

- (void)keyEDown { rbx_send_key(Qt::Key_E, true); }
- (void)keyEUp   { rbx_send_key(Qt::Key_E, false); }
- (void)keyQDown { rbx_send_key(Qt::Key_Q, true); }
- (void)keyQUp   { rbx_send_key(Qt::Key_Q, false); }
- (void)keySpaceDown { rbx_send_key(Qt::Key_Space, true, Qt::NoModifier, QStringLiteral(" ")); }
- (void)keySpaceUp   { rbx_send_key(Qt::Key_Space, false, Qt::NoModifier, QStringLiteral(" ")); }

- (void)toggleShift {
    self.shiftHeld = !self.shiftHeld;
    g_shift_held = self.shiftHeld;
    rbx_send_key(Qt::Key_Shift, self.shiftHeld);
    self.shiftBtn.backgroundColor = self.shiftHeld
        ? [UIColor colorWithRed:0.17 green:0.50 blue:1.0 alpha:0.85]
        : [UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:0.62];
}

- (void)togglePan {
    self.lookPad.panMode = !self.lookPad.panMode;
    self.panBtn.backgroundColor = self.lookPad.panMode
        ? [UIColor colorWithRed:0.85 green:0.55 blue:0.10 alpha:0.85]
        : [UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:0.62];
}

- (void)zoomTick {
    rbx_send_wheel(self.zoomDir * 120);
}
- (void)zoomInDown {
    self.zoomDir = 1;
    rbx_send_wheel(120);
    [self.zoomTimer invalidate];
    self.zoomTimer = [NSTimer scheduledTimerWithTimeInterval:0.09 target:self selector:@selector(zoomTick) userInfo:nil repeats:YES];
}
- (void)zoomOutDown {
    self.zoomDir = -1;
    rbx_send_wheel(-120);
    [self.zoomTimer invalidate];
    self.zoomTimer = [NSTimer scheduledTimerWithTimeInterval:0.09 target:self selector:@selector(zoomTick) userInfo:nil repeats:YES];
}
- (void)zoomStop {
    [self.zoomTimer invalidate];
    self.zoomTimer = nil;
}

- (void)toolSel  { rbx_tap_key(Qt::Key_1, Qt::ControlModifier); }
- (void)toolMov  { rbx_tap_key(Qt::Key_2, Qt::ControlModifier); }
- (void)toolScl  { rbx_tap_key(Qt::Key_3, Qt::ControlModifier); }
- (void)toolRot  { rbx_tap_key(Qt::Key_4, Qt::ControlModifier); }
- (void)actFocus { rbx_tap_key(Qt::Key_F); }
- (void)actDelete { rbx_tap_key(Qt::Key_Backspace); }
- (void)actUndo  { rbx_tap_key(Qt::Key_Z, Qt::ControlModifier); }

- (void)toggleKeyboard {
    if (self.kbBridge.isFirstResponder) [self.kbBridge resignFirstResponder];
    else [self.kbBridge becomeFirstResponder];
}

@end

static RbxMobileControlsWindow *g_ctrl_win = nil;

// ---- QIOSTextInputResponder focus-change IME crash guard ----
// When Qt switches focus (e.g. Play Solo activating the PlayClient viewport tab),
// QIOSInputContext::setFocusObject() calls reset() -> -[QIOSTextInputResponder setMarkedText:nil ...],
// AFTER QGuiApplication::focusObject() has already moved to the new widget. That blasts an empty
// QInputMethodEvent into the newly focused PlayClient viewport before its internals are ready,
// crashing with SIGSEGV (fault=0x0) in RobloxStudioCore.
// Fix: track which QObject actually had active marked text. If setMarkedText:(nil/"") or unmarkText
// is called when focusObject() is a different QObject, let QIOSTextInputResponder clear its own
// UIKit ivars but suppress sendEventToFocusObject: so no stale QInputMethodEvent is sent.

static QPointer<QObject> g_ime_active_focus;
static bool g_ime_suppress_send = false;

static void (*g_orig_setMarkedText)(id, SEL, NSString *, NSRange) = nullptr;
static void (*g_orig_unmarkText)(id, SEL) = nullptr;
static uintptr_t (*g_orig_sendEventToFocusObject)(id, SEL, QEvent *) = nullptr;

static void rbx_swizzled_setMarkedText(id self, SEL _cmd, NSString *markedText, NSRange selectedRange) {
    QObject *focus = QGuiApplication::focusObject();
    BOOL empty = (markedText == nil || markedText.length == 0);
    if (empty) {
        if (!focus || g_ime_active_focus.data() != focus) {
            const char *cls = (focus && focus->metaObject()) ? focus->metaObject()->className() : "null";
            fprintf(stderr, "ime_guard: suppressing stale empty setMarkedText on %s\n", cls);
            fflush(stderr);
            g_ime_active_focus = nullptr;
            bool prev = g_ime_suppress_send;
            g_ime_suppress_send = true;
            if (g_orig_setMarkedText) g_orig_setMarkedText(self, _cmd, markedText, selectedRange);
            g_ime_suppress_send = prev;
            return;
        }
        g_ime_active_focus = nullptr;
        if (g_orig_setMarkedText) g_orig_setMarkedText(self, _cmd, markedText, selectedRange);
        return;
    }
    g_ime_active_focus = focus;
    if (g_orig_setMarkedText) g_orig_setMarkedText(self, _cmd, markedText, selectedRange);
}

static void rbx_swizzled_unmarkText(id self, SEL _cmd) {
    QObject *focus = QGuiApplication::focusObject();
    if (!focus || g_ime_active_focus.data() != focus) {
        g_ime_active_focus = nullptr;
        bool prev = g_ime_suppress_send;
        g_ime_suppress_send = true;
        if (g_orig_unmarkText) g_orig_unmarkText(self, _cmd);
        g_ime_suppress_send = prev;
        return;
    }
    g_ime_active_focus = nullptr;
    if (g_orig_unmarkText) g_orig_unmarkText(self, _cmd);
}

static uintptr_t rbx_swizzled_sendEventToFocusObject(id self, SEL _cmd, QEvent *event) {
    if (g_ime_suppress_send) return 0;
    if (g_orig_sendEventToFocusObject) return g_orig_sendEventToFocusObject(self, _cmd, event);
    return 0;
}

static void rbx_install_ime_crash_guard(void) {
    static bool installed = false;
    if (installed) return;
    installed = true;

    Class cls = objc_getClass("QIOSTextInputResponder");
    if (!cls) {
        fprintf(stderr, "ime_guard: QIOSTextInputResponder class not found\n");
        fflush(stderr);
        return;
    }

    int okSet = 0, okUnmark = 0, okSend = 0;
    if (Method m = class_getInstanceMethod(cls, @selector(setMarkedText:selectedRange:))) {
        g_orig_setMarkedText = (void (*)(id, SEL, NSString *, NSRange))method_setImplementation(
            m, (IMP)rbx_swizzled_setMarkedText);
        okSet = (g_orig_setMarkedText != nullptr);
    }
    if (Method m = class_getInstanceMethod(cls, @selector(unmarkText))) {
        g_orig_unmarkText = (void (*)(id, SEL))method_setImplementation(
            m, (IMP)rbx_swizzled_unmarkText);
        okUnmark = (g_orig_unmarkText != nullptr);
    }
    if (Method m = class_getInstanceMethod(cls, @selector(sendEventToFocusObject:))) {
        g_orig_sendEventToFocusObject = (uintptr_t (*)(id, SEL, QEvent *))method_setImplementation(
            m, (IMP)rbx_swizzled_sendEventToFocusObject);
        okSend = (g_orig_sendEventToFocusObject != nullptr);
    }
    fprintf(stderr, "ime_guard: hooked QIOSTextInputResponder (setMarkedText=%d unmarkText=%d sendEvent=%d)\n",
            okSet, okUnmark, okSend);
    fflush(stderr);
}

extern "C" __attribute__((visibility("default"))) void rbx_install_mobile_controls_delayed(void) {
    rbx_install_ime_crash_guard();

    // CI-only Play Solo autotest hook (strictly env-gated, never active on real devices).
    const char *autoPlay = getenv("RBXPORT_AUTOTEST_PLAY_S");
    if (autoPlay && atoi(autoPlay) > 0) {
        int delayS = atoi(autoPlay);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delayS * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            const auto wins = QGuiApplication::allWindows();
            QWindow *top = rbx_find_top_window();
            QWindow *vp = rbx_find_viewport_window();
            QWindow *fw = QGuiApplication::focusWindow();
            QObject *fo = QGuiApplication::focusObject();
            fprintf(stderr, "autotest: triggering F5 Play Solo (allWindows=%d top=%p vp=%p fw=%p fo=%s)\n",
                    (int)wins.size(), (void *)top, (void *)vp, (void *)fw,
                    (fo && fo->metaObject()) ? fo->metaObject()->className() : "null");
            for (QWindow *w : wins) {
                if (!w || !w->isVisible()) continue;
                QSize sz = w->size();
                if ((qint64)sz.width() * (qint64)sz.height() < 10000) continue;
                QByteArray nm = w->objectName().toUtf8();
                fprintf(stderr, "autotest:   win=%p parent=%p exposed=%d %dx%d cls=%s name=%s\n",
                        (void *)w, (void *)w->parent(), w->isExposed() ? 1 : 0,
                        sz.width(), sz.height(), w->metaObject()->className(), nm.constData());
            }
            fflush(stderr);
            QWindow *target = top ? top : vp;
            if (target) {
                rbx_send_key_to(target, Qt::Key_F5, true);
                rbx_send_key_to(target, Qt::Key_F5, false);
            }
        });
    }

    const char *synth = getenv("RBXPORT_SYNTH_AUTH");
    const char *direct = getenv("RBXPORT_DIRECT");
    if ((synth && *synth == '1') || (direct && *direct == '1')) return;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        const char *en = getenv("RBXPORT_MOBILE_CONTROLS");
        if (en && *en == '0') return;
        if (g_ctrl_win) return;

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
        RbxMobileControlsWindow *w = scene
            ? [[RbxMobileControlsWindow alloc] initWithWindowScene:scene]
            : [[RbxMobileControlsWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
        w.windowLevel = UIWindowLevelStatusBar + 5.0;
        w.backgroundColor = [UIColor clearColor];
        w.rootViewController = [[RbxMobileControlsVC alloc] init];
        w.hidden = NO;
        g_ctrl_win = w;
    });
}
