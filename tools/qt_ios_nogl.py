#!/usr/bin/env python3
"""Make Qt 5.15's iOS platform plugin build with -no-opengl.

Studio's Qt is built without OpenGL (Roblox renders with Metal), so the iOS plugin must be too, or its
QPlatformIntegration vtable would not match the one Studio's QtGui expects. Upstream the plugin always
composites raster windows through OpenGL ES; here the backing store hands its image to the view's
CALayer as a CGImage instead, and the GL context (qioscontext.*) is left out.

    qt_ios_nogl.py QTBASE_SRC
"""
import pathlib
import re
import sys

IOS = pathlib.Path(sys.argv[1]) / "src/plugins/platforms/ios"


def patch(name, *pairs):
    p = IOS / name
    s = p.read_text()
    for old, new in pairs:
        if s.count(old) != 1:
            sys.exit(f"qt_ios_nogl: {name}: expected exactly one {old!r}")
        s = s.replace(old, new)
    p.write_text(s)


patch("kernel.pro",
      ("    qioscontext.mm \\\n", ""),
      ("    qioscontext.h \\\n", ""))

patch("qiosintegration.h",
      ("    QPlatformOpenGLContext *createPlatformOpenGLContext(QOpenGLContext *context) const override;\n", ""))

patch("qiosintegration.mm",
      ('#include "qioscontext.h"\n', ""),
      ("    case BufferQueueingOpenGL:\n        return true;\n    case OpenGL:\n    case ThreadedOpenGL:\n        return true;\n",
       "    case BufferQueueingOpenGL:\n    case OpenGL:\n    case ThreadedOpenGL:\n        return false;\n"),
      ("    case RasterGLSurface:\n        return true;\n", "    case RasterGLSurface:\n        return false;\n"),
      ("""QPlatformOpenGLContext *QIOSIntegration::createPlatformOpenGLContext(QOpenGLContext *context) const
{
    return new QIOSContext(context);
}
""", ""))

patch("qioswindow.mm", ('#include "qioscontext.h"\n', ""))

# A plain CALayer, so the backing store can set its contents.
patch("quiview.mm", ("    return [CAEAGLLayer class];\n", "    return [CALayer class];\n"))

bs_h = IOS / "qiosbackingstore.h"
bs_h_src = bs_h.read_text()
bs_h_new, n_sub = re.subn(
    r"(void\s+flush\s*\([^)]*\)\s*(?:override|Q_DECL_OVERRIDE)?\s*;)",
    r"void resize(const QSize &size, const QRegion &staticContents) override;\n    \1",
    bs_h_src,
)
if n_sub != 1:
    sys.exit(f"qt_ios_nogl: qiosbackingstore.h: expected 1 flush() decl, got {n_sub}")
bs_h.write_text(bs_h_new)

(IOS / "qiosbackingstore.mm").write_text(r'''// Replaced by tools/qt_ios_nogl.py: present the raster image through Core Animation, no OpenGL.
#include "qiosbackingstore.h"
#include "qioswindow.h"

#include <QtGui/QImage>
#include <QtGui/QPainter>
#include <QtGui/private/qwindow_p.h>

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

QT_BEGIN_NAMESPACE

QIOSBackingStore::QIOSBackingStore(QWindow *window)
    : QRasterBackingStore(window)
{
}

QIOSBackingStore::~QIOSBackingStore()
{
}

void QIOSBackingStore::resize(const QSize &size, const QRegion &staticContents)
{
    QRasterBackingStore::resize(size, staticContents);

    // QRasterBackingStore allocates its QImage via malloc() without zeroing.
    // On iOS (especially with mimalloc reusing freed pages), any unpainted area
    // such as gaps between tabs, margins, or newly exposed resize regions would
    // otherwise display random heap colors / static noise.
    QImage *img = static_cast<QImage *>(paintDevice());
    if (!img || img->isNull())
        return;

    const QColor clearColor = img->hasAlphaChannel()
        ? QColor(0, 0, 0, 0)
        : QColor(255, 255, 255, 255);

    if (staticContents.isEmpty()) {
        img->fill(clearColor);
    } else {
        const QRegion full(QRect(QPoint(0, 0), size));
        const QRegion dirty = full.subtracted(staticContents);
        if (!dirty.isEmpty()) {
            QPainter p(img);
            p.setCompositionMode(QPainter::CompositionMode_Source);
            for (const QRect &r : dirty)
                p.fillRect(r, clearColor);
        }
    }
}

void QIOSBackingStore::flush(QWindow *window, const QRegion &region, const QPoint &offset)
{
    Q_UNUSED(region);
    Q_UNUSED(offset);

    // Raster child windows are already drawn into their top-level's image.
    if (window != this->window() || !window->handle())
        return;

    UIView *view = reinterpret_cast<UIView *>(window->handle()->winId());
    QImage img = toImage();
    CGImageRef image = img.toCGImage();
    if (!image)
        return;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    view.layer.opaque = !img.hasAlphaChannel();
    if (!img.hasAlphaChannel())
        view.layer.backgroundColor = [UIColor whiteColor].CGColor;
    view.layer.contents = (id)image;
    view.layer.contentsScale = window->devicePixelRatio();
    [CATransaction commit];
    CGImageRelease(image);
}

QT_END_NAMESPACE
''')
print("qt_ios_nogl: patched", IOS)
