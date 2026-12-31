// Native UIKit mobile controls overlay compiled into libqios.dylib.
// Injects real Qt keyboard, mouse (right/middle drag for orbit/pan), and wheel (zoom) events
// into Studio's active / 3D viewport QWindow.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <QtCore/QCoreApplication>
#include <QtCore/QEvent>
#include <QtCore/QEventLoop>
#include <QtCore/QMetaObject>
#include <QtCore/QPoint>
#include <QtCore/QPointF>
#include <QtCore/QPointer>
#include <QtCore/QString>
#include <QtGui/QCursor>
#include <QtGui/QGuiApplication>
#include <QtGui/QKeyEvent>
#include <QtGui/QMouseEvent>
#include <QtGui/QWheelEvent>
#include <QtGui/QWindow>
#include <QtGui/qpa/qwindowsysteminterface.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <math.h>
#include <dlfcn.h>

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

static bool rbx_qwindow_view_visible(QWindow *w) {
    if (!w) return false;
    // Check full QWindow ancestor chain: a child QWindow can report isVisible()==true
    // even when its parent (e.g. hidden StartPageWindow) has isVisible()==false.
    for (QWindow *p = w; p; p = p->parent()) {
        if (!p->isVisible()) return false;
    }
    WId wid = w->winId();
    if (!wid) return true;
    UIView *v = (__bridge UIView *)(void *)wid;
    if (![v isKindOfClass:[UIView class]]) return true;
    if (v.window == nil) return false;
    for (UIView *sv = v; sv; sv = sv.superview) {
        if (sv.hidden || sv.alpha <= 0.01) return false;
    }
    return true;
}

static bool rbx_is_viewport_name(const QString &name) {
    return name.contains(QStringLiteral("QEngineWidget"), Qt::CaseInsensitive) ||
           name.contains(QStringLiteral("OGRE"), Qt::CaseInsensitive);
}

static bool rbx_is_non_viewport_plugin(const QString &name) {
    return name.contains(QStringLiteral("StartPage"), Qt::CaseInsensitive) ||
           name.contains(QStringLiteral("Ribbon"), Qt::CaseInsensitive) ||
           name.contains(QStringLiteral("Toolbox"), Qt::CaseInsensitive) ||
           name.contains(QStringLiteral("Explorer"), Qt::CaseInsensitive) ||
           name.contains(QStringLiteral("TerrainEditor"), Qt::CaseInsensitive) ||
           name.contains(QStringLiteral("Footer"), Qt::CaseInsensitive) ||
           name.contains(QStringLiteral("SystemMenu"), Qt::CaseInsensitive) ||
           name.contains(QStringLiteral("Toolbar"), Qt::CaseInsensitive) ||
           name.contains(QStringLiteral("Dialog"), Qt::CaseInsensitive) ||
           name.contains(QStringLiteral("Debugger"), Qt::CaseInsensitive);
}

static bool rbx_is_named_render(const QString &name) {
    return name.contains(QStringLiteral("Viewport"), Qt::CaseInsensitive) ||
           name.contains(QStringLiteral("Render"), Qt::CaseInsensitive) ||
           name.contains(QStringLiteral("Game"), Qt::CaseInsensitive);
}

static bool rbx_qwindow_is_hosting_metal(QWindow *w) {
    if (!w) return false;
    WId wid = w->winId();
    if (!wid) return false;
    UIView *v = (__bridge UIView *)(void *)wid;
    if (![v isKindOfClass:[UIView class]]) return false;
    // Use strstr rather than strncmp: KVO wraps RbxHosting_QUIView as
    // NSKVONotifying_RbxHosting_QUIView on QEngineWidgetWindow!
    const char *cname = class_getName(object_getClass(v));
    return cname && strstr(cname, "RbxHosting_") != nullptr;
}

static QWindow *rbx_find_viewport_window(void) {
    // 1. Prefer focused QEngineWidgetWindow if visibly hosted.
    if (QWindow *fw = QGuiApplication::focusWindow()) {
        if (fw->width() >= 32 && fw->height() >= 32 &&
            rbx_qwindow_view_visible(fw) &&
            rbx_is_viewport_name(fw->objectName())) {
            return fw;
        }
    }
    // 2. Always prefer QEngineWidgetWindow / OGRE (with visible ancestors) over any
    //    other RbxHosting_QUIView (StartPage, Ribbon, Toolbox, Explorer, etc.).
    QWindow *bestEngineHosting = nullptr;
    qint64 bestEngineHostingArea = 0;
    QWindow *bestEngine = nullptr;
    qint64 bestEngineArea = 0;
    QWindow *bestEngineFallback = nullptr;
    qint64 bestEngineFallbackArea = 0;
    QWindow *bestHosting = nullptr;
    qint64 bestHostingArea = 0;
    QWindow *bestNamed = nullptr;
    qint64 bestNamedArea = 0;
    const auto wins = QGuiApplication::allWindows();
    for (QWindow *w : wins) {
        if (!w || !w->isVisible()) continue;
        QSize sz = w->size();
        if (sz.width() < 32 || sz.height() < 32) continue;
        qint64 area = (qint64)sz.width() * (qint64)sz.height();
        QString name = w->objectName();
        bool viewVis = rbx_qwindow_view_visible(w);
        bool hosting = rbx_qwindow_is_hosting_metal(w);
        if (rbx_is_viewport_name(name)) {
            if (viewVis && hosting && area >= bestEngineHostingArea) {
                bestEngineHostingArea = area;
                bestEngineHosting = w;
            }
            if (viewVis && area >= bestEngineArea) {
                bestEngineArea = area;
                bestEngine = w;
            } else if (area >= bestEngineFallbackArea) {
                bestEngineFallbackArea = area;
                bestEngineFallback = w;
            }
            continue;
        }
        if (hosting && viewVis && !rbx_is_non_viewport_plugin(name) && area >= bestHostingArea) {
            bestHostingArea = area;
            bestHosting = w;
        }
        if (viewVis && w->isExposed() && w->parent() != nullptr && area >= 10000 && rbx_is_named_render(name)) {
            if (area >= bestNamedArea) {
                bestNamedArea = area;
                bestNamed = w;
            }
        }
    }
    if (bestEngineHosting) return bestEngineHosting;
    if (bestEngine) return bestEngine;
    if (bestEngineFallback) return bestEngineFallback;
    if (bestHosting) return bestHosting;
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

static int g_mouse_log_count = 0;

static void rbx_update_virtual_cursor(double gx, double gy) {
    static void (*fn)(double, double) = nullptr;
    static bool lookedUp = false;
    if (!lookedUp) {
        lookedUp = true;
        fn = (void (*)(double, double))dlsym(RTLD_DEFAULT, "rbxport_set_virtual_cursor");
    }
    if (fn) fn(gx, gy);
}

static void rbx_update_mouse_delta(double dx, double dy) {
    static void (*fn)(double, double) = nullptr;
    static bool lookedUp = false;
    if (!lookedUp) {
        lookedUp = true;
        fn = (void (*)(double, double))dlsym(RTLD_DEFAULT, "rbxport_set_mouse_delta");
    }
    if (fn) fn(dx, dy);
}

static void rbx_update_pressed_buttons(Qt::MouseButtons buttons) {
    static void (*fn)(uint32_t) = nullptr;
    static bool lookedUp = false;
    if (!lookedUp) {
        lookedUp = true;
        fn = (void (*)(uint32_t))dlsym(RTLD_DEFAULT, "rbxport_set_pressed_mouse_buttons");
    }
    if (!fn) return;
    uint32_t mask = 0;
    if (buttons & Qt::LeftButton)   mask |= 1u;
    if (buttons & Qt::RightButton)  mask |= 2u;
    if (buttons & Qt::MiddleButton) mask |= 4u;
    fn(mask);
}

static bool rbx_consume_cursor_warp(double *gx, double *gy) {
    static bool (*fn)(double *, double *) = nullptr;
    static bool lookedUp = false;
    if (!lookedUp) {
        lookedUp = true;
        fn = (bool (*)(double *, double *))dlsym(RTLD_DEFAULT, "rbxport_consume_cursor_warp");
    }
    return fn ? fn(gx, gy) : false;
}

static void rbx_begin_nsevent_mouse(uint64_t nsType, double gx, double gy,
                                    double dx, double dy,
                                    NSInteger buttonNumber, uint64_t mods) {
    static void (*fn)(uint64_t, double, double, double, double, NSInteger, uint64_t) = nullptr;
    static bool lookedUp = false;
    if (!lookedUp) {
        lookedUp = true;
        fn = (void (*)(uint64_t, double, double, double, double, NSInteger, uint64_t))
            dlsym(RTLD_DEFAULT, "rbxport_begin_nsevent_mouse");
    }
    if (fn) fn(nsType, gx, gy, dx, dy, buttonNumber, mods);
}

static void rbx_end_nsevent_mouse(void) {
    static void (*fn)(void) = nullptr;
    static bool lookedUp = false;
    if (!lookedUp) {
        lookedUp = true;
        fn = (void (*)(void))dlsym(RTLD_DEFAULT, "rbxport_end_nsevent_mouse");
    }
    if (fn) fn();
}

static void rbx_send_mouse(QWindow *w, QEvent::Type type, const QPointF &local,
                           Qt::MouseButton btn, Qt::MouseButtons buttons,
                           double dx = 0.0, double dy = 0.0) {
    rbx_update_pressed_buttons(buttons);
    if (!w || !w->isVisible()) return;

    QPointF global = QPointF(w->mapToGlobal(local.toPoint()));
    rbx_update_virtual_cursor(global.x(), global.y());
    QCursor::setPos(global.toPoint());

    if (g_mouse_log_count < 16) {
        g_mouse_log_count++;
        QByteArray wName = w->objectName().toUtf8();
        fprintf(stderr, "mobile_ctrl: mouse type=%d btn=0x%x btns=0x%x local=(%.1f,%.1f) global=(%.1f,%.1f) d=(%.1f,%.1f) exp=%d win=%p(%s:%s)\n",
                (int)type, (unsigned)btn, (unsigned)buttons,
                local.x(), local.y(), global.x(), global.y(), dx, dy,
                w->isExposed() ? 1 : 0,
                (void *)w, w->metaObject()->className(), wName.constData());
        fflush(stderr);
    }
    // Set synthetic AppKit NSEvent as [NSApp currentEvent] and invoke any registered
    // NSEvent local monitors BEFORE Qt processes the mouse event, so QEngineWidget's
    // mousePressEvent/mouseMoveEvent sees valid [NSApp currentEvent] deltaX/deltaY/CGEvent
    // and Studio's locked-mouse NSEvent local monitor receives deltaX/deltaY directly.
    uint64_t nsType = 0;
    NSInteger btnNum = 0;
    if (type == QEvent::MouseButtonPress) {
        if (btn == Qt::RightButton)       { nsType = 3;  btnNum = 1; } // NSEventTypeRightMouseDown
        else if (btn == Qt::MiddleButton) { nsType = 25; btnNum = 2; } // NSEventTypeOtherMouseDown
        else if (btn == Qt::LeftButton)   { nsType = 1;  btnNum = 0; } // NSEventTypeLeftMouseDown
    } else if (type == QEvent::MouseButtonRelease) {
        if (btn == Qt::RightButton)       { nsType = 4;  btnNum = 1; } // NSEventTypeRightMouseUp
        else if (btn == Qt::MiddleButton) { nsType = 26; btnNum = 2; } // NSEventTypeOtherMouseUp
        else if (btn == Qt::LeftButton)   { nsType = 2;  btnNum = 0; } // NSEventTypeLeftMouseUp
    } else if (type == QEvent::MouseMove) {
        if (buttons & Qt::RightButton)       { nsType = 7;  btnNum = 1; } // NSEventTypeRightMouseDragged
        else if (buttons & Qt::MiddleButton) { nsType = 27; btnNum = 2; } // NSEventTypeOtherMouseDragged
        else if (buttons & Qt::LeftButton)   { nsType = 6;  btnNum = 0; } // NSEventTypeLeftMouseDragged
        else                                 { nsType = 5;  btnNum = 0; } // NSEventTypeMouseMoved
    }
    if (nsType != 0) {
        uint64_t nmods = g_shift_held ? 0x020000ULL : 0ULL;
        rbx_begin_nsevent_mouse(nsType, global.x(), global.y(), dx, dy, btnNum, nmods);
    }

    // Deliver QMouseEvent directly to the target QWindow (QEngineWidgetWindow) synchronously.
    // On iOS (libqios), QWindowSystemInterface::handleMouseEvent misroutes/drops child QWindow
    // mouse events through QHighDpi + top-level hit-testing, whereas direct QCoreApplication::sendEvent
    // reliably enters QEngineWidget::mousePressEvent -> lockMouse -> NSEvent local monitor.
    Qt::KeyboardModifiers qmods = g_shift_held ? Qt::ShiftModifier : Qt::NoModifier;
    QMouseEvent ev(type, local, local, global, btn, buttons, qmods, Qt::MouseEventNotSynthesized);
    QCoreApplication::sendEvent(w, &ev);

    if (nsType != 0) {
        rbx_end_nsevent_mouse();
    }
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

@implementation RbxJoystickView {
    __weak UITouch *_activeTouch;
}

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
    _activeTouch = nil;
    self.knob.center = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    [self setKey:Qt::Key_W held:NO state:&_keyW];
    [self setKey:Qt::Key_S held:NO state:&_keyS];
    [self setKey:Qt::Key_A held:NO state:&_keyA];
    [self setKey:Qt::Key_D held:NO state:&_keyD];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (_activeTouch) return;
    UITouch *t = touches.anyObject;
    if (!t) return;
    _activeTouch = t;
    [self updateWithPoint:[t locationInView:self]];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    UITouch *t = _activeTouch;
    if (!t || ![touches containsObject:t]) return;
    [self updateWithPoint:[t locationInView:self]];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    UITouch *t = _activeTouch;
    if (!t || [touches containsObject:t]) [self resetStick];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    UITouch *t = _activeTouch;
    if (!t || [touches containsObject:t]) [self resetStick];
}
@end

// ---- Camera Look / Orbit / Pan Touchpad ----

@interface RbxLookPadView : UIView
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, assign) BOOL panMode; // NO = RightButton (orbit/look), YES = MiddleButton (pan)
@property (nonatomic, assign) CGPoint lastTouch;
@property (nonatomic, assign) Qt::MouseButton activeBtn;
@end

@implementation RbxLookPadView {
    __weak UITouch *_activeTouch;
    QPointer<QWindow> _activeWin;
    QPointF _virtualPos;
}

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
    if (_activeTouch) return;
    if (_activeWin) [self endLook];
    UITouch *touch = touches.anyObject;
    if (!touch) return;
    QWindow *w = rbx_find_viewport_window();
    static bool dumpedWins = false;
    if (!dumpedWins) {
        dumpedWins = true;
        const auto all = QGuiApplication::allWindows();
        fprintf(stderr, "mobile_ctrl: lookPad target=%p allWindows=%d\n", (void *)w, (int)all.size());
        for (QWindow *cw : all) {
            if (!cw) continue;
            QByteArray nm = cw->objectName().toUtf8();
            const char *vcls = "nil";
            if (WId wid = cw->winId()) {
                UIView *v = (__bridge UIView *)(void *)wid;
                if ([v isKindOfClass:[UIView class]]) vcls = class_getName(object_getClass(v));
            }
            fprintf(stderr, "  win=%p cls=%s name=%s vis=%d exp=%d par=%p sz=%dx%d view=%s\n",
                    (void *)cw, cw->metaObject()->className(), nm.constData(),
                    cw->isVisible() ? 1 : 0, cw->isExposed() ? 1 : 0,
                    (void *)cw->parent(), cw->width(), cw->height(), vcls);
        }
        fflush(stderr);
    }
    if (!w) return;
    _activeTouch = touch;
    _activeWin = w;
    self.activeBtn = self.panMode ? Qt::MiddleButton : Qt::RightButton;
    self.lastTouch = [touch locationInView:self];
    _virtualPos = QPointF(w->width() * 0.5, w->height() * 0.5);
    rbx_consume_cursor_warp(nullptr, nullptr);
    w->requestActivate();
    rbx_send_mouse(w, QEvent::MouseMove, _virtualPos, Qt::NoButton, Qt::NoButton);
    rbx_send_mouse(w, QEvent::MouseButtonPress, _virtualPos, self.activeBtn, self.activeBtn);
    self.backgroundColor = [UIColor colorWithRed:0.15 green:0.32 blue:0.60 alpha:0.65];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    UITouch *touch = _activeTouch;
    if (!touch || ![touches containsObject:touch]) return;
    QWindow *w = _activeWin.data();
    if (!w) {
        [self endLook];
        return;
    }
    CGPoint pt = [touch locationInView:self];
    double sens = [[NSUserDefaults standardUserDefaults] objectForKey:@"RbxPortLookSensitivity"]
        ? [[NSUserDefaults standardUserDefaults] doubleForKey:@"RbxPortLookSensitivity"] : 1.8;
    if (sens < 0.5) sens = 0.5;
    if (sens > 4.0) sens = 4.0;
    CGFloat dx = (pt.x - self.lastTouch.x) * sens;
    CGFloat dy = (pt.y - self.lastTouch.y) * sens;
    self.lastTouch = pt;
    double wgx = 0.0, wgy = 0.0;
    if (rbx_consume_cursor_warp(&wgx, &wgy)) {
        QPointF warpedLocal = QPointF(w->mapFromGlobal(QPoint((int)llround(wgx), (int)llround(wgy))));
        if (w->width() > 20 && w->height() > 20) {
            if (warpedLocal.x() < 8.0) warpedLocal.setX(8.0);
            if (warpedLocal.x() > w->width() - 8.0) warpedLocal.setX(w->width() - 8.0);
            if (warpedLocal.y() < 8.0) warpedLocal.setY(8.0);
            if (warpedLocal.y() > w->height() - 8.0) warpedLocal.setY(w->height() - 8.0);
        }
        _virtualPos = warpedLocal;
    }
    double nx = _virtualPos.x() + dx;
    double ny = _virtualPos.y() + dy;
    if (w->width() > 20 && w->height() > 20) {
        if (nx < 8.0) nx = 8.0;
        if (nx > w->width() - 8.0) nx = w->width() - 8.0;
        if (ny < 8.0) ny = 8.0;
        if (ny > w->height() - 8.0) ny = w->height() - 8.0;
    }
    _virtualPos = QPointF(nx, ny);
    rbx_update_mouse_delta(dx, dy);
    rbx_send_mouse(w, QEvent::MouseMove, _virtualPos, Qt::NoButton, self.activeBtn, dx, dy);
}

- (void)endLook {
    QWindow *w = _activeWin.data();
    if (w) {
        rbx_send_mouse(w, QEvent::MouseButtonRelease, _virtualPos, self.activeBtn, Qt::NoButton);
    } else {
        rbx_update_pressed_buttons(Qt::NoButton);
    }
    _activeTouch = nil;
    _activeWin = nullptr;
    self.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:0.55];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    UITouch *touch = _activeTouch;
    if (!touch || [touches containsObject:touch]) [self endLook];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    UITouch *touch = _activeTouch;
    if (!touch || [touches containsObject:touch]) [self endLook];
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
            Qt::KeyboardModifiers mods = Qt::NoModifier;
            int qtKey = (int)ch;
            if (ch >= 'a' && ch <= 'z') {
                qtKey = Qt::Key_A + (ch - 'a');
            } else if (ch >= 'A' && ch <= 'Z') {
                qtKey = Qt::Key_A + (ch - 'A');
                mods |= Qt::ShiftModifier;
            }
            rbx_tap_key(qtKey, mods, qs);
        }
    }
    self.text = @" ";
    return NO;
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    rbx_tap_key(Qt::Key_Return, Qt::NoModifier, QStringLiteral("\r"));
    [textField resignFirstResponder];
    QWindow *top = rbx_find_top_window();
    if (top && top->winId()) {
        UIView *v = (__bridge UIView *)(void *)top->winId();
        if ([v isKindOfClass:[UIView class]] && v.window) {
            [v.window makeKeyWindow];
        }
    }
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

static NSString *const kPrefControlsLayout = @"RbxPortControlsLayoutV1";
static NSString *const kPrefControlsOpacity = @"RbxPortControlsOpacity";
static NSString *const kPrefLookSensitivity = @"RbxPortLookSensitivity";
static NSString *const kPrefCustomButtons = @"RbxPortCustomButtonsV1";

typedef struct {
    const char *id;
    const char *name;
    int qtKey;
    Qt::KeyboardModifiers mods;
    int special; // 0=key, 1=LClick, 2=RClick, 3=MClick, 4=ZoomIn, 5=ZoomOut
} RbxCustomActionDef;

static const RbxCustomActionDef kRbxCustomActions[] = {
    { "Space",     "Space (Jump)",     Qt::Key_Space,     Qt::NoModifier,      0 },
    { "Shift",     "Shift (Slow)",     Qt::Key_Shift,     Qt::NoModifier,      0 },
    { "Ctrl",      "Cmd / Ctrl",       Qt::Key_Control,   Qt::NoModifier,      0 },
    { "Alt",       "Alt / Option",     Qt::Key_Alt,       Qt::NoModifier,      0 },
    { "E",         "E (Up)",           Qt::Key_E,         Qt::NoModifier,      0 },
    { "Q",         "Q (Down)",         Qt::Key_Q,         Qt::NoModifier,      0 },
    { "R",         "R (Rotate)",       Qt::Key_R,         Qt::NoModifier,      0 },
    { "T",         "T (Tilt)",         Qt::Key_T,         Qt::NoModifier,      0 },
    { "F",         "F (Focus)",        Qt::Key_F,         Qt::NoModifier,      0 },
    { "C",         "C",                Qt::Key_C,         Qt::NoModifier,      0 },
    { "X",         "X",                Qt::Key_X,         Qt::NoModifier,      0 },
    { "Z",         "Z",                Qt::Key_Z,         Qt::NoModifier,      0 },
    { "W",         "W",                Qt::Key_W,         Qt::NoModifier,      0 },
    { "A",         "A",                Qt::Key_A,         Qt::NoModifier,      0 },
    { "S",         "S",                Qt::Key_S,         Qt::NoModifier,      0 },
    { "D",         "D",                Qt::Key_D,         Qt::NoModifier,      0 },
    { "Tab",       "Tab",              Qt::Key_Tab,       Qt::NoModifier,      0 },
    { "Esc",       "Esc",              Qt::Key_Escape,    Qt::NoModifier,      0 },
    { "Backspace", "Backspace",        Qt::Key_Backspace, Qt::NoModifier,      0 },
    { "Delete",    "Delete",           Qt::Key_Delete,    Qt::NoModifier,      0 },
    { "Enter",     "Enter / Return",   Qt::Key_Return,    Qt::NoModifier,      0 },
    { "F5",        "F5 (Play)",        Qt::Key_F5,        Qt::NoModifier,      0 },
    { "Cmd+Z",     "Cmd+Z (Undo)",     Qt::Key_Z,         Qt::ControlModifier, 0 },
    { "Cmd+Y",     "Cmd+Y (Redo)",     Qt::Key_Y,         Qt::ControlModifier, 0 },
    { "Cmd+D",     "Cmd+D (Duplicate)",Qt::Key_D,         Qt::ControlModifier, 0 },
    { "Cmd+C",     "Cmd+C (Copy)",     Qt::Key_C,         Qt::ControlModifier, 0 },
    { "Cmd+V",     "Cmd+V (Paste)",    Qt::Key_V,         Qt::ControlModifier, 0 },
    { "Cmd+X",     "Cmd+X (Cut)",      Qt::Key_X,         Qt::ControlModifier, 0 },
    { "Cmd+G",     "Cmd+G (Group)",    Qt::Key_G,         Qt::ControlModifier, 0 },
    { "Cmd+S",     "Cmd+S (Save)",     Qt::Key_S,         Qt::ControlModifier, 0 },
    { "Cmd+1",     "Cmd+1 (Select)",   Qt::Key_1,         Qt::ControlModifier, 0 },
    { "Cmd+2",     "Cmd+2 (Move)",     Qt::Key_2,         Qt::ControlModifier, 0 },
    { "Cmd+3",     "Cmd+3 (Scale)",    Qt::Key_3,         Qt::ControlModifier, 0 },
    { "Cmd+4",     "Cmd+4 (Rotate)",   Qt::Key_4,         Qt::ControlModifier, 0 },
    { "1",         "Key 1",            Qt::Key_1,         Qt::NoModifier,      0 },
    { "2",         "Key 2",            Qt::Key_2,         Qt::NoModifier,      0 },
    { "3",         "Key 3",            Qt::Key_3,         Qt::NoModifier,      0 },
    { "4",         "Key 4",            Qt::Key_4,         Qt::NoModifier,      0 },
    { "5",         "Key 5",            Qt::Key_5,         Qt::NoModifier,      0 },
    { "LClick",    "Left Click",       0,                 Qt::NoModifier,      1 },
    { "RClick",    "Right Click",      0,                 Qt::NoModifier,      2 },
    { "MClick",    "Middle Click",     0,                 Qt::NoModifier,      3 },
    { "ZoomIn",    "Zoom In",          0,                 Qt::NoModifier,      4 },
    { "ZoomOut",   "Zoom Out",         0,                 Qt::NoModifier,      5 },
};

static const RbxCustomActionDef *rbx_find_custom_action(NSString *actId) {
    const char *cid = actId.UTF8String;
    if (cid) {
        for (size_t i = 0; i < sizeof(kRbxCustomActions) / sizeof(kRbxCustomActions[0]); i++) {
            if (strcmp(kRbxCustomActions[i].id, cid) == 0) return &kRbxCustomActions[i];
        }
    }
    return &kRbxCustomActions[0];
}

static UIColor *rbx_custom_color(NSInteger idx, BOOL active) {
    CGFloat a = active ? 0.90 : 0.72;
    switch (idx) {
        case 1:  return [UIColor colorWithRed:0.15 green:0.48 blue:0.95 alpha:a]; // Blue
        case 2:  return [UIColor colorWithRed:0.14 green:0.62 blue:0.38 alpha:a]; // Green
        case 3:  return [UIColor colorWithRed:0.85 green:0.55 blue:0.12 alpha:a]; // Amber
        case 4:  return [UIColor colorWithRed:0.80 green:0.22 blue:0.24 alpha:a]; // Red
        case 5:  return [UIColor colorWithRed:0.54 green:0.30 blue:0.82 alpha:a]; // Purple
        default: return active
            ? [UIColor colorWithRed:0.17 green:0.50 blue:1.0 alpha:a]
            : [UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:0.68];      // Dark
    }
}

static NSString *rbx_color_name(NSInteger idx) {
    switch (idx) {
        case 1: return @"Blue";
        case 2: return @"Green";
        case 3: return @"Amber";
        case 4: return @"Red";
        case 5: return @"Purple";
        default: return @"Dark";
    }
}

typedef struct {
    const char *key;
    const char *label;
    CGFloat w, h;
    CGFloat defX, defY; // normalized [0..1] center within safe area
} RbxCtrlDef;

static const RbxCtrlDef kRbxCtrlDefs[] = {
    { "joystick",   "Joystick",   108.0, 108.0, 0.09, 0.80 },
    { "leftCol",    "E / Q / Slow", 42.0, 104.0, 0.21, 0.80 },
    { "lookPad",    "Look Pad",   112.0, 108.0, 0.91, 0.80 },
    { "rightCol",   "Pan / Zoom",  44.0, 106.0, 0.79, 0.80 },
    { "actionBar",  "Action Bar", 356.0,  32.0, 0.50, 0.93 },
    { "togglePill", "Pill",        74.0,  28.0, 0.93, 0.06 },
};

static const RbxCtrlDef *rbx_ctrl_def(NSString *key) {
    const char *ck = key.UTF8String;
    if (!ck) return NULL;
    for (size_t i = 0; i < sizeof(kRbxCtrlDefs) / sizeof(kRbxCtrlDefs[0]); i++) {
        if (strcmp(kRbxCtrlDefs[i].key, ck) == 0) return &kRbxCtrlDefs[i];
    }
    return NULL;
}

@interface RbxMobileControlsVC : UIViewController
@property (nonatomic, strong) UIView *controlsContainer;
@property (nonatomic, strong) UIButton *togglePill;
@property (nonatomic, strong) UIButton *editBtn;
@property (nonatomic, strong) RbxJoystickView *joystick;
@property (nonatomic, strong) UIStackView *leftCol;
@property (nonatomic, strong) RbxLookPadView *lookPad;
@property (nonatomic, strong) UIStackView *rightCol;
@property (nonatomic, strong) UIStackView *actionBar;
@property (nonatomic, strong) UIButton *panBtn;
@property (nonatomic, strong) UIButton *shiftBtn;
@property (nonatomic, strong) RbxKeyboardBridge *kbBridge;
@property (nonatomic, assign) BOOL shiftHeld;
@property (nonatomic, assign) BOOL expanded;
@property (nonatomic, assign) BOOL editMode;
@property (nonatomic, copy) NSString *selectedKey;
@property (nonatomic, strong) UIView *editHud;
@property (nonatomic, strong) UILabel *editTitleLbl;
@property (nonatomic, strong) UIButton *editHideBtn;
@property (nonatomic, strong) UIButton *editBtnProps;
@property (nonatomic, strong) UISlider *scaleSlider;
@property (nonatomic, strong) UISlider *opacitySlider;
@property (nonatomic, strong) UISlider *sensSlider;
@property (nonatomic, strong) UILabel *scaleValLbl;
@property (nonatomic, strong) UILabel *opacityValLbl;
@property (nonatomic, strong) UILabel *sensValLbl;
@property (nonatomic, strong) NSMutableArray<UIGestureRecognizer *> *editGestures;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *customButtons;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIButton *> *customBtnViews;
@property (nonatomic, strong) NSMutableSet<NSString *> *heldCustomIds;
@property (nonatomic, strong) NSMutableSet<NSString *> *toggledCustomIds;
@property (nonatomic, strong) NSTimer *zoomTimer;
@property (nonatomic, assign) int zoomDir;
@end

@implementation RbxMobileControlsVC {
    BOOL _eHeld;
    BOOL _qHeld;
    BOOL _spaceHeld;
    BOOL _draggingPill;
}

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

    self.editBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.editBtn.frame = CGRectMake(0, 0, 46, 28);
    [self.editBtn setTitle:@"Edit" forState:UIControlStateNormal];
    [self.editBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.editBtn.titleLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
    self.editBtn.backgroundColor = [UIColor colorWithRed:0.12 green:0.14 blue:0.19 alpha:0.82];
    self.editBtn.layer.cornerRadius = 14.0;
    self.editBtn.layer.borderWidth = 1.0;
    self.editBtn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.30].CGColor;
    [self.editBtn addTarget:self action:@selector(toggleEditMode) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.editBtn];

    // Left: WASD Joystick + E/Q/Shift column
    self.joystick = [[RbxJoystickView alloc] initWithFrame:CGRectMake(0, 0, 108, 108)];
    [self.controlsContainer addSubview:self.joystick];

    UIButton *btnUp = [self makeBtn:@"E ↑" size:CGSizeMake(40, 32)];
    [btnUp addTarget:self action:@selector(keyEDown) forControlEvents:UIControlEventTouchDown];
    [btnUp addTarget:self action:@selector(keyEUp) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];

    UIButton *btnDn = [self makeBtn:@"Q ↓" size:CGSizeMake(40, 32)];
    [btnDn addTarget:self action:@selector(keyQDown) forControlEvents:UIControlEventTouchDown];
    [btnDn addTarget:self action:@selector(keyQUp) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];

    self.shiftBtn = [self makeBtn:@"Slow" size:CGSizeMake(40, 28)];
    [self.shiftBtn addTarget:self action:@selector(toggleShift) forControlEvents:UIControlEventTouchUpInside];

    self.leftCol = [[UIStackView alloc] initWithArrangedSubviews:@[btnUp, btnDn, self.shiftBtn]];
    self.leftCol.frame = CGRectMake(0, 0, 42, 104);
    self.leftCol.axis = UILayoutConstraintAxisVertical;
    self.leftCol.spacing = 6.0;
    [self.controlsContainer addSubview:self.leftCol];

    // Right: Look/Orbit Pad + Pan toggle + Zoom +/-
    self.lookPad = [[RbxLookPadView alloc] initWithFrame:CGRectMake(0, 0, 112, 108)];
    [self.controlsContainer addSubview:self.lookPad];

    self.panBtn = [self makeBtn:@"Pan" size:CGSizeMake(42, 30)];
    [self.panBtn addTarget:self action:@selector(togglePan) forControlEvents:UIControlEventTouchUpInside];

    UIButton *btnZoomIn = [self makeBtn:@"+" size:CGSizeMake(42, 32)];
    [btnZoomIn addTarget:self action:@selector(zoomInDown) forControlEvents:UIControlEventTouchDown];
    [btnZoomIn addTarget:self action:@selector(zoomStop) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];

    UIButton *btnZoomOut = [self makeBtn:@"−" size:CGSizeMake(42, 32)];
    [btnZoomOut addTarget:self action:@selector(zoomOutDown) forControlEvents:UIControlEventTouchDown];
    [btnZoomOut addTarget:self action:@selector(zoomStop) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];

    self.rightCol = [[UIStackView alloc] initWithArrangedSubviews:@[self.panBtn, btnZoomIn, btnZoomOut]];
    self.rightCol.frame = CGRectMake(0, 0, 44, 106);
    self.rightCol.axis = UILayoutConstraintAxisVertical;
    self.rightCol.spacing = 6.0;
    [self.controlsContainer addSubview:self.rightCol];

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

    self.actionBar = [[UIStackView alloc] initWithArrangedSubviews:@[bSel, bMov, bScl, bRot, bFoc, bDel, bUndo, bJump, bKB]];
    self.actionBar.frame = CGRectMake(0, 0, 356, 32);
    self.actionBar.axis = UILayoutConstraintAxisHorizontal;
    self.actionBar.spacing = 4.0;
    [self.controlsContainer addSubview:self.actionBar];

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    CGFloat alpha = [ud objectForKey:kPrefControlsOpacity] ? [ud doubleForKey:kPrefControlsOpacity] : 1.0;
    if (alpha < 0.25) alpha = 0.25;
    if (alpha > 1.0) alpha = 1.0;
    self.controlsContainer.alpha = alpha;

    self.editGestures = [NSMutableArray array];
    NSArray<UIView *> *editableViews = @[self.joystick, self.leftCol, self.lookPad, self.rightCol, self.actionBar];
    NSArray<NSString *> *editableKeys = @[@"joystick", @"leftCol", @"lookPad", @"rightCol", @"actionBar"];
    for (NSUInteger i = 0; i < editableViews.count; i++) {
        UIView *v = editableViews[i];
        v.accessibilityIdentifier = editableKeys[i];
        UIPanGestureRecognizer *pg = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleEditPan:)];
        pg.enabled = NO;
        pg.cancelsTouchesInView = YES;
        [v addGestureRecognizer:pg];
        [self.editGestures addObject:pg];
        UITapGestureRecognizer *tg = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleEditTap:)];
        tg.enabled = NO;
        tg.cancelsTouchesInView = YES;
        [v addGestureRecognizer:tg];
        [self.editGestures addObject:tg];
    }
    self.selectedKey = @"lookPad";
    self.customBtnViews = [NSMutableDictionary dictionary];
    self.heldCustomIds = [NSMutableSet set];
    self.toggledCustomIds = [NSMutableSet set];
    [self loadAndRebuildCustomButtons];
    [self buildEditHud];
}

- (NSMutableDictionary *)customDefForId:(NSString *)cid {
    if (!cid) return nil;
    for (NSMutableDictionary *d in self.customButtons) {
        if ([d[@"id"] isEqualToString:cid]) return d;
    }
    return nil;
}

- (void)saveCustomButtons {
    [[NSUserDefaults standardUserDefaults] setObject:self.customButtons forKey:kPrefCustomButtons];
}

- (void)removeEditGesturesForView:(UIView *)v {
    if (!v) return;
    for (UIGestureRecognizer *gr in [v.gestureRecognizers copy]) {
        [self.editGestures removeObject:gr];
        [v removeGestureRecognizer:gr];
    }
}

- (void)loadAndRebuildCustomButtons {
    for (UIButton *b in self.customBtnViews.allValues) {
        [self removeEditGesturesForView:b];
        [b removeFromSuperview];
    }
    [self.customBtnViews removeAllObjects];
    NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:kPrefCustomButtons];
    self.customButtons = [NSMutableArray array];
    if ([saved isKindOfClass:[NSArray class]]) {
        for (id item in saved) {
            if ([item isKindOfClass:[NSDictionary class]] && item[@"id"]) {
                [self.customButtons addObject:[item mutableCopy]];
            }
        }
    }
    for (NSMutableDictionary *def in self.customButtons) {
        [self createViewForCustomDef:def];
    }
}

- (UIButton *)createViewForCustomDef:(NSMutableDictionary *)def {
    NSString *cid = def[@"id"];
    NSString *lbl = [def[@"label"] isKindOfClass:[NSString class]] ? def[@"label"] : @"Btn";
    NSInteger colIdx = [def[@"color"] integerValue];
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.bounds = CGRectMake(0, 0, 56, 36);
    [b setTitle:lbl forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
    b.titleLabel.adjustsFontSizeToFitWidth = YES;
    b.titleLabel.minimumScaleFactor = 0.65;
    b.backgroundColor = rbx_custom_color(colIdx, NO);
    b.layer.cornerRadius = 10.0;
    b.layer.borderWidth = 1.0;
    b.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
    b.accessibilityIdentifier = cid;
    b.userInteractionEnabled = YES;

    [b addTarget:self action:@selector(customBtnDown:) forControlEvents:UIControlEventTouchDown];
    [b addTarget:self action:@selector(customBtnUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];

    UIPanGestureRecognizer *pg = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleEditPan:)];
    pg.enabled = self.editMode;
    pg.cancelsTouchesInView = YES;
    [b addGestureRecognizer:pg];
    [self.editGestures addObject:pg];

    UITapGestureRecognizer *tg = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleEditTap:)];
    tg.enabled = self.editMode;
    tg.cancelsTouchesInView = YES;
    [b addGestureRecognizer:tg];
    [self.editGestures addObject:tg];

    [self.controlsContainer addSubview:b];
    self.customBtnViews[cid] = b;
    return b;
}

- (void)fireCustomAction:(NSString *)actId press:(BOOL)press {
    const RbxCustomActionDef *ad = rbx_find_custom_action(actId);
    if (!ad) return;
    if (ad->special == 0) {
        rbx_send_key(ad->qtKey, press, ad->mods);
    } else if (ad->special >= 1 && ad->special <= 3) {
        QWindow *w = rbx_find_viewport_window();
        if (!w) return;
        Qt::MouseButton mb = (ad->special == 1) ? Qt::LeftButton : (ad->special == 2 ? Qt::RightButton : Qt::MiddleButton);
        QPointF pt(w->width() * 0.5, w->height() * 0.5);
        rbx_send_mouse(w, press ? QEvent::MouseButtonPress : QEvent::MouseButtonRelease,
                       pt, mb, press ? mb : Qt::NoButton);
    } else if (ad->special == 4 && press) {
        rbx_send_wheel(120);
    } else if (ad->special == 5 && press) {
        rbx_send_wheel(-120);
    }
}

- (void)customBtnDown:(UIButton *)sender {
    if (self.editMode) return;
    NSString *cid = sender.accessibilityIdentifier;
    NSMutableDictionary *def = [self customDefForId:cid];
    if (!def) return;
    NSString *mode = def[@"mode"] ?: @"hold";
    NSString *act = def[@"action"] ?: @"Space";
    NSInteger colIdx = [def[@"color"] integerValue];
    if ([mode isEqualToString:@"toggle"]) {
        BOOL wasOn = [self.toggledCustomIds containsObject:cid];
        if (wasOn) {
            [self.toggledCustomIds removeObject:cid];
            [self fireCustomAction:act press:NO];
            sender.backgroundColor = rbx_custom_color(colIdx, NO);
        } else {
            [self.toggledCustomIds addObject:cid];
            [self fireCustomAction:act press:YES];
            sender.backgroundColor = rbx_custom_color(colIdx, YES);
        }
    } else if ([mode isEqualToString:@"tap"]) {
        sender.backgroundColor = rbx_custom_color(colIdx, YES);
        [self fireCustomAction:act press:YES];
        [self fireCustomAction:act press:NO];
    } else {
        if (![self.heldCustomIds containsObject:cid]) {
            [self.heldCustomIds addObject:cid];
            sender.backgroundColor = rbx_custom_color(colIdx, YES);
            [self fireCustomAction:act press:YES];
        }
    }
}

- (void)customBtnUp:(UIButton *)sender {
    if (self.editMode) return;
    NSString *cid = sender.accessibilityIdentifier;
    NSMutableDictionary *def = [self customDefForId:cid];
    if (!def) return;
    NSString *mode = def[@"mode"] ?: @"hold";
    NSString *act = def[@"action"] ?: @"Space";
    NSInteger colIdx = [def[@"color"] integerValue];
    if ([mode isEqualToString:@"tap"]) {
        sender.backgroundColor = rbx_custom_color(colIdx, NO);
    } else if ([mode isEqualToString:@"hold"]) {
        if ([self.heldCustomIds containsObject:cid]) {
            [self.heldCustomIds removeObject:cid];
            sender.backgroundColor = rbx_custom_color(colIdx, NO);
            [self fireCustomAction:act press:NO];
        }
    }
}

- (UIView *)controlViewForKey:(NSString *)key {
    if ([key isEqualToString:@"joystick"]) return self.joystick;
    if ([key isEqualToString:@"leftCol"]) return self.leftCol;
    if ([key isEqualToString:@"lookPad"]) return self.lookPad;
    if ([key isEqualToString:@"rightCol"]) return self.rightCol;
    if ([key isEqualToString:@"actionBar"]) return self.actionBar;
    return self.customBtnViews[key];
}

- (UISlider *)makeHudRow:(UIStackView *)stack title:(NSString *)title min:(float)min max:(float)max val:(float)val valueLabel:(UILabel *__strong *)outLbl sel:(SEL)sel {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 6.0;
    row.alignment = UIStackViewAlignmentCenter;

    UILabel *lbl = [[UILabel alloc] init];
    lbl.text = title;
    lbl.textColor = [UIColor colorWithWhite:0.9 alpha:1.0];
    lbl.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
    [lbl.widthAnchor constraintEqualToConstant:66.0].active = YES;

    UISlider *sl = [[UISlider alloc] init];
    sl.minimumValue = min;
    sl.maximumValue = max;
    sl.value = val;
    [sl addTarget:self action:sel forControlEvents:UIControlEventValueChanged];

    UILabel *vl = [[UILabel alloc] init];
    vl.textColor = [UIColor whiteColor];
    vl.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightMedium];
    vl.textAlignment = NSTextAlignmentRight;
    [vl.widthAnchor constraintEqualToConstant:38.0].active = YES;
    *outLbl = vl;

    [row addArrangedSubview:lbl];
    [row addArrangedSubview:sl];
    [row addArrangedSubview:vl];
    [stack addArrangedSubview:row];
    return sl;
}

- (void)buildEditHud {
    UIView *hud = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 340, 142)];
    hud.backgroundColor = [UIColor colorWithRed:0.08 green:0.10 blue:0.14 alpha:0.92];
    hud.layer.cornerRadius = 14.0;
    hud.layer.borderWidth = 1.0;
    hud.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
    hud.hidden = YES;
    [self.view addSubview:hud];
    self.editHud = hud;

    UIStackView *root = [[UIStackView alloc] initWithFrame:CGRectInset(hud.bounds, 10, 8)];
    root.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    root.axis = UILayoutConstraintAxisVertical;
    root.spacing = 6.0;
    [hud addSubview:root];

    UIStackView *top = [[UIStackView alloc] init];
    top.axis = UILayoutConstraintAxisHorizontal;
    top.spacing = 6.0;
    top.alignment = UIStackViewAlignmentCenter;

    self.editTitleLbl = [[UILabel alloc] init];
    self.editTitleLbl.text = @"Look Pad";
    self.editTitleLbl.textColor = [UIColor whiteColor];
    self.editTitleLbl.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightBold];
    self.editTitleLbl.lineBreakMode = NSLineBreakByTruncatingTail;

    UIButton *addBtn = [self makeBtn:@"+ Add" size:CGSizeMake(50, 24)];
    addBtn.backgroundColor = [UIColor colorWithRed:0.16 green:0.58 blue:0.35 alpha:0.95];
    [addBtn addTarget:self action:@selector(onAddCustomButton) forControlEvents:UIControlEventTouchUpInside];

    self.editBtnProps = [self makeBtn:@"Edit" size:CGSizeMake(40, 24)];
    self.editBtnProps.backgroundColor = [UIColor colorWithRed:0.42 green:0.32 blue:0.78 alpha:0.95];
    [self.editBtnProps addTarget:self action:@selector(onEditSelectedCustomButton) forControlEvents:UIControlEventTouchUpInside];
    self.editBtnProps.hidden = YES;

    self.editHideBtn = [self makeBtn:@"Hide" size:CGSizeMake(44, 24)];
    [self.editHideBtn addTarget:self action:@selector(toggleSelectedHidden) forControlEvents:UIControlEventTouchUpInside];
    UIButton *rst = [self makeBtn:@"Reset" size:CGSizeMake(44, 24)];
    [rst addTarget:self action:@selector(resetControlsLayout) forControlEvents:UIControlEventTouchUpInside];
    UIButton *done = [self makeBtn:@"Done" size:CGSizeMake(44, 24)];
    done.backgroundColor = [UIColor colorWithRed:0.15 green:0.48 blue:0.95 alpha:0.95];
    [done addTarget:self action:@selector(toggleEditMode) forControlEvents:UIControlEventTouchUpInside];

    [top addArrangedSubview:self.editTitleLbl];
    [top addArrangedSubview:addBtn];
    [top addArrangedSubview:self.editBtnProps];
    [top addArrangedSubview:self.editHideBtn];
    [top addArrangedSubview:rst];
    [top addArrangedSubview:done];
    [root addArrangedSubview:top];

    UILabel *slbl = nil, *olbl = nil, *nlbl = nil;
    self.scaleSlider = [self makeHudRow:root title:@"Scale" min:0.55f max:1.65f val:1.0f valueLabel:&slbl sel:@selector(onScaleChanged:)];
    self.scaleValLbl = slbl;
    self.opacitySlider = [self makeHudRow:root title:@"Opacity" min:0.25f max:1.0f val:1.0f valueLabel:&olbl sel:@selector(onOpacityChanged:)];
    self.opacityValLbl = olbl;
    self.sensSlider = [self makeHudRow:root title:@"Look Sens" min:0.5f max:4.0f val:1.8f valueLabel:&nlbl sel:@selector(onSensChanged:)];
    self.sensValLbl = nlbl;
}

- (void)restoreStudioKeyWindow {
    QWindow *top = rbx_find_top_window();
    if (top && top->winId()) {
        UIView *v = (__bridge UIView *)(void *)top->winId();
        if ([v isKindOfClass:[UIView class]] && v.window) {
            [v.window makeKeyWindow];
        }
    }
}

- (void)presentCustomButtonEditorForId:(NSString *)editId draft:(NSMutableDictionary *)draft {
    NSMutableDictionary *existing = [self customDefForId:editId];
    BOOL isNew = (existing == nil);
    if (!draft) {
        draft = existing ? [existing mutableCopy] : [@{
            @"label": @"Btn",
            @"action": @"Space",
            @"mode": @"hold",
            @"color": @(1),
        } mutableCopy];
    }
    NSString *initLabel = draft[@"label"] ?: @"Btn";
    NSString *chosenAction = draft[@"action"] ?: @"Space";
    NSString *chosenMode = draft[@"mode"] ?: @"hold";
    NSInteger chosenColor = [draft[@"color"] integerValue];

    [self.view.window makeKeyWindow];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:(isNew ? @"Add Custom Button" : @"Edit Custom Button")
                                                                message:@"Set label, action, mode and color"
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Button Label (e.g. Jump, Undo)";
        tf.text = initLabel;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];

    __weak RbxMobileControlsVC *weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"Action: %s", rbx_find_custom_action(chosenAction)->name]
                                           style:UIAlertActionStyleDefault
                                         handler:^(UIAlertAction *a) {
        (void)a;
        NSString *typed = ac.textFields.firstObject.text;
        if (typed.length > 0) draft[@"label"] = typed;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *pick = [UIAlertController alertControllerWithTitle:@"Choose Action"
                                                                          message:nil
                                                                   preferredStyle:UIAlertControllerStyleActionSheet];
            size_t n = sizeof(kRbxCustomActions) / sizeof(kRbxCustomActions[0]);
            for (size_t i = 0; i < n; i++) {
                NSString *aid = [NSString stringWithUTF8String:kRbxCustomActions[i].id];
                NSString *aname = [NSString stringWithUTF8String:kRbxCustomActions[i].name];
                [pick addAction:[UIAlertAction actionWithTitle:aname style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
                    (void)act;
                    if ([draft[@"label"] isEqualToString:@"Btn"] || [draft[@"label"] isEqualToString:chosenAction]) {
                        draft[@"label"] = aid;
                    }
                    draft[@"action"] = aid;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [weakSelf presentCustomButtonEditorForId:editId draft:draft];
                    });
                }]];
            }
            [pick addAction:[UIAlertAction actionWithTitle:@"Back" style:UIAlertActionStyleCancel handler:^(UIAlertAction *act) {
                (void)act;
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf presentCustomButtonEditorForId:editId draft:draft];
                });
            }]];
            if (pick.popoverPresentationController) {
                pick.popoverPresentationController.sourceView = weakSelf.editHud;
                pick.popoverPresentationController.sourceRect = weakSelf.editHud.bounds;
            }
            [weakSelf presentViewController:pick animated:YES completion:nil];
        });
    }]];

    [ac addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"Mode: %@", [chosenMode capitalizedString]]
                                           style:UIAlertActionStyleDefault
                                         handler:^(UIAlertAction *a) {
        (void)a;
        NSString *typed = ac.textFields.firstObject.text;
        if (typed.length > 0) draft[@"label"] = typed;
        draft[@"mode"] = [chosenMode isEqualToString:@"hold"] ? @"tap"
                       : ([chosenMode isEqualToString:@"tap"] ? @"toggle" : @"hold");
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf presentCustomButtonEditorForId:editId draft:draft];
        });
    }]];

    [ac addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"Color: %@", rbx_color_name(chosenColor)]
                                           style:UIAlertActionStyleDefault
                                         handler:^(UIAlertAction *a) {
        (void)a;
        NSString *typed = ac.textFields.firstObject.text;
        if (typed.length > 0) draft[@"label"] = typed;
        draft[@"color"] = @((chosenColor + 1) % 6);
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf presentCustomButtonEditorForId:editId draft:draft];
        });
    }]];

    [ac addAction:[UIAlertAction actionWithTitle:@"Save" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        (void)a;
        NSString *typed = ac.textFields.firstObject.text;
        NSString *finalLbl = (typed.length > 0) ? typed : chosenAction;
        if (isNew) {
            NSString *nid = [NSString stringWithFormat:@"c_%lld_%u",
                             (long long)[[NSDate date] timeIntervalSince1970], arc4random_uniform(10000)];
            NSMutableDictionary *nd = [@{
                @"id": nid, @"label": finalLbl, @"action": chosenAction, @"mode": chosenMode,
                @"color": @(chosenColor), @"x": @(0.50), @"y": @(0.55), @"s": @(1.0), @"h": @(NO)
            } mutableCopy];
            [weakSelf.customButtons addObject:nd];
            [weakSelf createViewForCustomDef:nd];
            weakSelf.selectedKey = nid;
        } else {
            existing[@"label"] = finalLbl;
            existing[@"action"] = chosenAction;
            existing[@"mode"] = chosenMode;
            existing[@"color"] = @(chosenColor);
            UIButton *bv = weakSelf.customBtnViews[editId];
            if (bv) {
                [bv setTitle:finalLbl forState:UIControlStateNormal];
                bv.backgroundColor = rbx_custom_color(chosenColor, NO);
            }
        }
        [weakSelf saveCustomButtons];
        [weakSelf.view setNeedsLayout];
        [weakSelf.view layoutIfNeeded];
        [weakSelf refreshEditVisuals];
        [weakSelf restoreStudioKeyWindow];
    }]];

    if (!isNew) {
        [ac addAction:[UIAlertAction actionWithTitle:@"Delete Button" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            (void)a;
            UIButton *bv = weakSelf.customBtnViews[editId];
            [weakSelf removeEditGesturesForView:bv];
            [bv removeFromSuperview];
            [weakSelf.customBtnViews removeObjectForKey:editId];
            [weakSelf.customButtons removeObject:existing];
            [weakSelf.heldCustomIds removeObject:editId];
            [weakSelf.toggledCustomIds removeObject:editId];
            [weakSelf saveCustomButtons];
            weakSelf.selectedKey = @"lookPad";
            [weakSelf.view setNeedsLayout];
            [weakSelf refreshEditVisuals];
            [weakSelf restoreStudioKeyWindow];
        }]];
    }

    [ac addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
        (void)a;
        [weakSelf restoreStudioKeyWindow];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onAddCustomButton {
    [self presentCustomButtonEditorForId:nil draft:nil];
}

- (void)onEditSelectedCustomButton {
    if ([self customDefForId:self.selectedKey]) {
        [self presentCustomButtonEditorForId:self.selectedKey draft:nil];
    }
}

- (void)refreshEditVisuals {
    NSDictionary *saved = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kPrefControlsLayout];
    NSMutableArray<NSString *> *keys = [@[@"joystick", @"leftCol", @"lookPad", @"rightCol", @"actionBar"] mutableCopy];
    for (NSMutableDictionary *cd in self.customButtons) {
        if (cd[@"id"]) [keys addObject:cd[@"id"]];
    }
    for (NSString *k in keys) {
        UIView *v = [self controlViewForKey:k];
        if (!v) continue;
        NSMutableDictionary *cdef = [self customDefForId:k];
        if (self.editMode) {
            BOOL isHid = NO;
            if (cdef) {
                isHid = [cdef[@"h"] boolValue];
            } else {
                NSDictionary *entry = [saved isKindOfClass:[NSDictionary class]] ? saved[k] : nil;
                isHid = [entry isKindOfClass:[NSDictionary class]] && [entry[@"h"] boolValue];
            }
            v.hidden = NO;
            v.alpha = isHid ? 0.35 : 1.0;
            BOOL sel = [k isEqualToString:self.selectedKey];
            v.layer.borderWidth = sel ? 2.0 : 1.0;
            v.layer.borderColor = sel
                ? [UIColor colorWithRed:0.25 green:0.65 blue:1.0 alpha:0.95].CGColor
                : [UIColor colorWithWhite:1.0 alpha:0.45].CGColor;
        } else {
            v.alpha = 1.0;
            if (v == self.joystick || v == self.lookPad) {
                v.layer.borderWidth = 1.5;
                if (v == self.lookPad) ((RbxLookPadView *)v).panMode = ((RbxLookPadView *)v).panMode;
                else v.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
            } else if (cdef) {
                v.layer.borderWidth = 1.0;
                v.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
            } else {
                v.layer.borderWidth = 0.0;
            }
        }
    }
    if (self.editMode) {
        NSMutableDictionary *cdef = [self customDefForId:self.selectedKey];
        const RbxCtrlDef *def = cdef ? NULL : rbx_ctrl_def(self.selectedKey);
        self.editBtnProps.hidden = (cdef == nil);
        if (cdef) {
            self.editTitleLbl.text = [NSString stringWithFormat:@"%@ (%@)", cdef[@"label"] ?: @"Btn", cdef[@"action"] ?: @""];
        } else {
            self.editTitleLbl.text = def ? [NSString stringWithUTF8String:def->label] : self.selectedKey;
        }
        double sc = 1.0;
        BOOL isHid = NO;
        if (cdef) {
            sc = cdef[@"s"] ? [cdef[@"s"] doubleValue] : 1.0;
            isHid = [cdef[@"h"] boolValue];
        } else {
            NSDictionary *entry = [saved isKindOfClass:[NSDictionary class]] ? saved[self.selectedKey] : nil;
            sc = ([entry isKindOfClass:[NSDictionary class]] && entry[@"s"]) ? [entry[@"s"] doubleValue] : 1.0;
            isHid = [entry isKindOfClass:[NSDictionary class]] && [entry[@"h"] boolValue];
        }
        [self.editHideBtn setTitle:(isHid ? @"Show" : @"Hide") forState:UIControlStateNormal];
        self.scaleSlider.value = (float)sc;
        self.scaleValLbl.text = [NSString stringWithFormat:@"%.2fx", sc];

        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        double op = [ud objectForKey:kPrefControlsOpacity] ? [ud doubleForKey:kPrefControlsOpacity] : 1.0;
        double sens = [ud objectForKey:kPrefLookSensitivity] ? [ud doubleForKey:kPrefLookSensitivity] : 1.8;
        self.opacitySlider.value = (float)op;
        self.opacityValLbl.text = [NSString stringWithFormat:@"%d%%", (int)llround(op * 100.0)];
        self.sensSlider.value = (float)sens;
        self.sensValLbl.text = [NSString stringWithFormat:@"%.1fx", sens];
    }
}

- (void)toggleEditMode {
    self.editMode = !self.editMode;
    if (self.editMode) {
        [self releaseActiveInputs];
        if (!self.expanded) [self toggleControls];
    }
    for (UIGestureRecognizer *gr in self.editGestures) gr.enabled = self.editMode;
    for (UIView *sub in @[self.leftCol, self.rightCol, self.actionBar]) {
        for (UIView *b in sub.subviews) b.userInteractionEnabled = !self.editMode;
    }
    self.editHud.hidden = !self.editMode;
    [self.editBtn setTitle:(self.editMode ? @"Done" : @"Edit") forState:UIControlStateNormal];
    self.editBtn.backgroundColor = self.editMode
        ? [UIColor colorWithRed:0.15 green:0.48 blue:0.95 alpha:0.95]
        : [UIColor colorWithRed:0.12 green:0.14 blue:0.19 alpha:0.82];
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    [self refreshEditVisuals];
}

- (void)handleEditTap:(UITapGestureRecognizer *)g {
    if (!self.editMode || !g.view.accessibilityIdentifier) return;
    self.selectedKey = g.view.accessibilityIdentifier;
    [self refreshEditVisuals];
}

- (void)handleEditPan:(UIPanGestureRecognizer *)g {
    if (!self.editMode || !g.view.accessibilityIdentifier) return;
    UIView *v = g.view;
    NSString *key = v.accessibilityIdentifier;
    self.selectedKey = key;
    CGPoint t = [g translationInView:self.controlsContainer];
    CGPoint c = v.center;
    c.x += t.x; c.y += t.y;
    v.center = c;
    [g setTranslation:CGPointZero inView:self.controlsContainer];
    if (g.state == UIGestureRecognizerStateBegan) [self refreshEditVisuals];
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        CGRect cb = self.controlsContainer.bounds;
        if (cb.size.width > 10.0 && cb.size.height > 10.0) {
            CGFloat nx = MAX(0.0, MIN(1.0, (c.x - cb.origin.x) / cb.size.width));
            CGFloat ny = MAX(0.0, MIN(1.0, (c.y - cb.origin.y) / cb.size.height));
            NSMutableDictionary *cdef = [self customDefForId:key];
            if (cdef) {
                cdef[@"x"] = @(nx);
                cdef[@"y"] = @(ny);
                [self saveCustomButtons];
            } else {
                NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
                NSMutableDictionary *layout = [[ud dictionaryForKey:kPrefControlsLayout] mutableCopy] ?: [NSMutableDictionary dictionary];
                NSMutableDictionary *entry = [layout[key] isKindOfClass:[NSDictionary class]]
                    ? [layout[key] mutableCopy] : [NSMutableDictionary dictionary];
                entry[@"x"] = @(nx);
                entry[@"y"] = @(ny);
                layout[key] = entry;
                [ud setObject:layout forKey:kPrefControlsLayout];
            }
            [self.view setNeedsLayout];
        }
    }
}

- (void)onScaleChanged:(UISlider *)sl {
    if (!self.selectedKey) return;
    NSMutableDictionary *cdef = [self customDefForId:self.selectedKey];
    if (cdef) {
        cdef[@"s"] = @(sl.value);
        [self saveCustomButtons];
    } else {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        NSMutableDictionary *layout = [[ud dictionaryForKey:kPrefControlsLayout] mutableCopy] ?: [NSMutableDictionary dictionary];
        NSMutableDictionary *entry = [layout[self.selectedKey] isKindOfClass:[NSDictionary class]]
            ? [layout[self.selectedKey] mutableCopy] : [NSMutableDictionary dictionary];
        entry[@"s"] = @(sl.value);
        layout[self.selectedKey] = entry;
        [ud setObject:layout forKey:kPrefControlsLayout];
    }
    self.scaleValLbl.text = [NSString stringWithFormat:@"%.2fx", sl.value];
    [self.view setNeedsLayout];
}

- (void)onOpacityChanged:(UISlider *)sl {
    [[NSUserDefaults standardUserDefaults] setDouble:sl.value forKey:kPrefControlsOpacity];
    self.controlsContainer.alpha = sl.value;
    self.opacityValLbl.text = [NSString stringWithFormat:@"%d%%", (int)llround(sl.value * 100.0)];
}

- (void)onSensChanged:(UISlider *)sl {
    [[NSUserDefaults standardUserDefaults] setDouble:sl.value forKey:kPrefLookSensitivity];
    self.sensValLbl.text = [NSString stringWithFormat:@"%.1fx", sl.value];
}

- (void)toggleSelectedHidden {
    if (!self.selectedKey) return;
    NSMutableDictionary *cdef = [self customDefForId:self.selectedKey];
    if (cdef) {
        cdef[@"h"] = @(![cdef[@"h"] boolValue]);
        [self saveCustomButtons];
    } else {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        NSMutableDictionary *layout = [[ud dictionaryForKey:kPrefControlsLayout] mutableCopy] ?: [NSMutableDictionary dictionary];
        NSMutableDictionary *entry = [layout[self.selectedKey] isKindOfClass:[NSDictionary class]]
            ? [layout[self.selectedKey] mutableCopy] : [NSMutableDictionary dictionary];
        BOOL next = ![entry[@"h"] boolValue];
        entry[@"h"] = @(next);
        layout[self.selectedKey] = entry;
        [ud setObject:layout forKey:kPrefControlsLayout];
    }
    [self refreshEditVisuals];
}

- (void)resetControlsLayout {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud removeObjectForKey:kPrefControlsLayout];
    [ud removeObjectForKey:kPrefCustomButtons];
    [ud setDouble:1.0 forKey:kPrefControlsOpacity];
    [ud setDouble:1.8 forKey:kPrefLookSensitivity];
    self.controlsContainer.alpha = 1.0;
    self.selectedKey = @"lookPad";
    [self loadAndRebuildCustomButtons];
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    [self refreshEditVisuals];
}

- (void)applyLayoutForView:(UIView *)v key:(NSString *)key inBounds:(CGRect)area saved:(NSDictionary *)saved allowHide:(BOOL)allowHide {
    const RbxCtrlDef *def = rbx_ctrl_def(key);
    if (!v || !def || area.size.width < 10.0 || area.size.height < 10.0) return;
    NSDictionary *entry = [saved isKindOfClass:[NSDictionary class]] ? saved[key] : nil;
    CGFloat nx = ([entry isKindOfClass:[NSDictionary class]] && entry[@"x"]) ? [entry[@"x"] doubleValue] : def->defX;
    CGFloat ny = ([entry isKindOfClass:[NSDictionary class]] && entry[@"y"]) ? [entry[@"y"] doubleValue] : def->defY;
    CGFloat sc = ([entry isKindOfClass:[NSDictionary class]] && entry[@"s"]) ? [entry[@"s"] doubleValue] : 1.0;
    BOOL hidden = (allowHide && [entry isKindOfClass:[NSDictionary class]] && entry[@"h"]) ? [entry[@"h"] boolValue] : NO;
    if (sc < 0.55) sc = 0.55;
    if (sc > 1.65) sc = 1.65;

    v.hidden = hidden;
    v.transform = CGAffineTransformIdentity;
    v.bounds = CGRectMake(0, 0, def->w, def->h);
    v.transform = CGAffineTransformMakeScale(sc, sc);

    CGFloat halfW = def->w * sc * 0.5;
    CGFloat halfH = def->h * sc * 0.5;
    CGFloat cx = area.origin.x + nx * area.size.width;
    CGFloat cy = area.origin.y + ny * area.size.height;
    CGFloat minX = area.origin.x + halfW + 4.0;
    CGFloat maxX = area.origin.x + area.size.width - halfW - 4.0;
    CGFloat minY = area.origin.y + halfH + 4.0;
    CGFloat maxY = area.origin.y + area.size.height - halfH - 4.0;
    if (minX <= maxX) cx = MAX(minX, MIN(maxX, cx));
    else cx = CGRectGetMidX(area);
    if (minY <= maxY) cy = MAX(minY, MIN(maxY, cy));
    else cy = CGRectGetMidY(area);
    v.center = CGPointMake(cx, cy);
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    NSDictionary *saved = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kPrefControlsLayout];
    CGRect cb = self.controlsContainer.bounds;
    BOOL allowHide = !self.editMode;
    [self applyLayoutForView:self.joystick  key:@"joystick"  inBounds:cb saved:saved allowHide:allowHide];
    [self applyLayoutForView:self.leftCol   key:@"leftCol"   inBounds:cb saved:saved allowHide:allowHide];
    [self applyLayoutForView:self.lookPad   key:@"lookPad"   inBounds:cb saved:saved allowHide:allowHide];
    [self applyLayoutForView:self.rightCol  key:@"rightCol"  inBounds:cb saved:saved allowHide:allowHide];
    [self applyLayoutForView:self.actionBar key:@"actionBar" inBounds:cb saved:saved allowHide:allowHide];
    for (NSMutableDictionary *cd in self.customButtons) {
        NSString *cid = cd[@"id"];
        UIButton *bv = self.customBtnViews[cid];
        if (!bv || cb.size.width < 10.0 || cb.size.height < 10.0) continue;
        CGFloat nx = cd[@"x"] ? [cd[@"x"] doubleValue] : 0.50;
        CGFloat ny = cd[@"y"] ? [cd[@"y"] doubleValue] : 0.55;
        CGFloat sc = cd[@"s"] ? [cd[@"s"] doubleValue] : 1.0;
        if (sc < 0.55) sc = 0.55;
        if (sc > 1.65) sc = 1.65;
        bv.hidden = (allowHide && [cd[@"h"] boolValue]);
        bv.transform = CGAffineTransformIdentity;
        bv.bounds = CGRectMake(0, 0, 56.0, 36.0);
        bv.transform = CGAffineTransformMakeScale(sc, sc);
        CGFloat cx = MAX(cb.origin.x + 28.0 * sc + 4.0, MIN(cb.origin.x + cb.size.width - 28.0 * sc - 4.0, cb.origin.x + nx * cb.size.width));
        CGFloat cy = MAX(cb.origin.y + 18.0 * sc + 4.0, MIN(cb.origin.y + cb.size.height - 18.0 * sc - 4.0, cb.origin.y + ny * cb.size.height));
        bv.center = CGPointMake(cx, cy);
    }

    if (!_draggingPill) {
        CGRect safeRect = self.view.safeAreaLayoutGuide.layoutFrame;
        if (safeRect.size.width < 10.0) safeRect = self.view.bounds;
        [self applyLayoutForView:self.togglePill key:@"togglePill" inBounds:safeRect saved:saved allowHide:NO];
    }
    self.editBtn.center = CGPointMake(self.togglePill.frame.origin.x - 28.0, self.togglePill.center.y);
    if (self.editHud) {
        CGRect safeRect = self.view.safeAreaLayoutGuide.layoutFrame;
        if (safeRect.size.width < 10.0) safeRect = self.view.bounds;
        CGFloat hw = MIN(340.0, safeRect.size.width - 24.0);
        self.editHud.bounds = CGRectMake(0, 0, hw, 142.0);
        self.editHud.center = CGPointMake(CGRectGetMidX(safeRect), safeRect.origin.y + 82.0);
    }
}

- (void)dragPill:(UIPanGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) _draggingPill = YES;
    CGPoint t = [g translationInView:self.view];
    CGPoint c = self.togglePill.center;
    c.x += t.x; c.y += t.y;
    self.togglePill.center = c;
    self.editBtn.center = CGPointMake(self.togglePill.frame.origin.x - 28.0, c.y);
    [g setTranslation:CGPointZero inView:self.view];
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        _draggingPill = NO;
        CGRect safeRect = self.view.safeAreaLayoutGuide.layoutFrame;
        if (safeRect.size.width > 10.0 && safeRect.size.height > 10.0) {
            CGFloat nx = MAX(0.0, MIN(1.0, (c.x - safeRect.origin.x) / safeRect.size.width));
            CGFloat ny = MAX(0.0, MIN(1.0, (c.y - safeRect.origin.y) / safeRect.size.height));
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            NSMutableDictionary *layout = [[ud dictionaryForKey:kPrefControlsLayout] mutableCopy] ?: [NSMutableDictionary dictionary];
            NSMutableDictionary *entry = [layout[@"togglePill"] isKindOfClass:[NSDictionary class]]
                ? [layout[@"togglePill"] mutableCopy] : [NSMutableDictionary dictionary];
            entry[@"x"] = @(nx);
            entry[@"y"] = @(ny);
            layout[@"togglePill"] = entry;
            [ud setObject:layout forKey:kPrefControlsLayout];
        }
    }
}

- (void)releaseActiveInputs {
    [self zoomStop];
    [self.joystick resetStick];
    [self.lookPad endLook];
    if (_eHeld) { _eHeld = NO; rbx_send_key(Qt::Key_E, false); }
    if (_qHeld) { _qHeld = NO; rbx_send_key(Qt::Key_Q, false); }
    if (_spaceHeld) { _spaceHeld = NO; rbx_send_key(Qt::Key_Space, false, Qt::NoModifier, QStringLiteral(" ")); }
    for (NSString *cid in [self.heldCustomIds copy]) {
        NSMutableDictionary *cd = [self customDefForId:cid];
        if (cd) {
            [self fireCustomAction:cd[@"action"] press:NO];
            UIButton *bv = self.customBtnViews[cid];
            if (bv) bv.backgroundColor = rbx_custom_color([cd[@"color"] integerValue], NO);
        }
    }
    [self.heldCustomIds removeAllObjects];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self releaseActiveInputs];
}

- (void)toggleControls {
    self.expanded = !self.expanded;
    if (!self.expanded) [self releaseActiveInputs];
    self.controlsContainer.hidden = !self.expanded;
    [self.togglePill setTitle:(self.expanded ? @"Controls" : @"Show Pad") forState:UIControlStateNormal];
}

- (void)keyEDown { _eHeld = YES; rbx_send_key(Qt::Key_E, true); }
- (void)keyEUp   { if (_eHeld) { _eHeld = NO; rbx_send_key(Qt::Key_E, false); } }
- (void)keyQDown { _qHeld = YES; rbx_send_key(Qt::Key_Q, true); }
- (void)keyQUp   { if (_qHeld) { _qHeld = NO; rbx_send_key(Qt::Key_Q, false); } }
- (void)keySpaceDown { _spaceHeld = YES; rbx_send_key(Qt::Key_Space, true, Qt::NoModifier, QStringLiteral(" ")); }
- (void)keySpaceUp   { if (_spaceHeld) { _spaceHeld = NO; rbx_send_key(Qt::Key_Space, false, Qt::NoModifier, QStringLiteral(" ")); } }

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
    if (self.kbBridge.isFirstResponder) {
        [self.kbBridge resignFirstResponder];
        QWindow *top = rbx_find_top_window();
        if (top && top->winId()) {
            UIView *v = (__bridge UIView *)(void *)top->winId();
            if ([v isKindOfClass:[UIView class]] && v.window) {
                [v.window makeKeyWindow];
            }
        }
    } else {
        [self.kbBridge becomeFirstResponder];
    }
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
    QGuiApplication::setQuitOnLastWindowClosed(false);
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
            fprintf(stderr, "autotest: testing multi-step Look RightButton + Pan MiddleButton on vp=%p\n", (void *)vp);
            fflush(stderr);
            if (vp) {
                QPointer<QWindow> qvp(vp);
                QPointF p0(vp->width() * 0.5, vp->height() * 0.5);
                rbx_send_mouse(vp, QEvent::MouseButtonPress, p0, Qt::RightButton, Qt::RightButton);
                for (int step = 1; step <= 4; step++) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(step * 100 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                        if (QWindow *w = qvp.data()) {
                            rbx_send_mouse(w, QEvent::MouseMove, QPointF(p0.x() + step * 18.0, p0.y() + step * 7.0), Qt::NoButton, Qt::RightButton);
                        }
                    });
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(550 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    if (QWindow *w = qvp.data()) {
                        rbx_send_mouse(w, QEvent::MouseButtonRelease, QPointF(p0.x() + 72.0, p0.y() + 28.0), Qt::RightButton, Qt::NoButton);
                    }
                    fprintf(stderr, "autotest: Look press+drag+release completed\n");
                    fflush(stderr);
                });
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(750 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    if (QWindow *w = qvp.data()) {
                        rbx_send_mouse(w, QEvent::MouseButtonPress, p0, Qt::MiddleButton, Qt::MiddleButton);
                    }
                });
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(900 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    if (QWindow *w = qvp.data()) {
                        rbx_send_mouse(w, QEvent::MouseMove, QPointF(p0.x() - 20.0, p0.y() + 12.0), Qt::NoButton, Qt::MiddleButton);
                    }
                });
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1050 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    if (QWindow *w = qvp.data()) {
                        rbx_send_mouse(w, QEvent::MouseButtonRelease, QPointF(p0.x() - 20.0, p0.y() + 12.0), Qt::MiddleButton, Qt::NoButton);
                    }
                    fprintf(stderr, "autotest: Pan press+drag+release completed\n");
                    fflush(stderr);
                });
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                QWindow *target = rbx_find_top_window();
                if (!target) target = rbx_find_viewport_window();
                if (target) {
                    rbx_send_key_to(target, Qt::Key_F5, true);
                    rbx_send_key_to(target, Qt::Key_F5, false);
                }
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                QWindow *pvp = rbx_find_viewport_window();
                fprintf(stderr, "autotest: Play Solo Look + WASD check on vp=%p\n", (void *)pvp);
                fflush(stderr);
                if (pvp) {
                    QPointer<QWindow> qpvp(pvp);
                    QPointF p1(pvp->width() * 0.5, pvp->height() * 0.5);
                    rbx_send_key(Qt::Key_W, true);
                    rbx_send_mouse(pvp, QEvent::MouseButtonPress, p1, Qt::RightButton, Qt::RightButton);
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(180 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                        if (QWindow *w = qpvp.data()) {
                            rbx_send_mouse(w, QEvent::MouseMove, QPointF(p1.x() + 28.0, p1.y() - 10.0), Qt::NoButton, Qt::RightButton);
                        }
                    });
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(360 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                        if (QWindow *w = qpvp.data()) {
                            rbx_send_mouse(w, QEvent::MouseButtonRelease, QPointF(p1.x() + 28.0, p1.y() - 10.0), Qt::RightButton, Qt::NoButton);
                        }
                        rbx_send_key(Qt::Key_W, false);
                        fprintf(stderr, "autotest: Play Solo Look + WASD completed\n");
                        fflush(stderr);
                    });
                }
            });
        });
    }

    const char *direct = getenv("RBXPORT_DIRECT");
    if (direct && *direct == '1') return;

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
