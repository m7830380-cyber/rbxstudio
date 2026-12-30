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
    r"void beginPaint(const QRegion &region) override;\n    \1",
    bs_h_src,
)
if n_sub != 1:
    sys.exit(f"qt_ios_nogl: qiosbackingstore.h: expected 1 flush() decl, got {n_sub}")
bs_h.write_text(bs_h_new)

(IOS / "qiosbackingstore.mm").write_text(r'''// Replaced by tools/qt_ios_nogl.py: present the raster image through Core Animation, no OpenGL.
#include "qiosbackingstore.h"
#include "qioswindow.h"

#include <QtGui/QImage>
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

void QIOSBackingStore::beginPaint(const QRegion &region)
{
    const QImage *before = static_cast<const QImage *>(paintDevice());
    const QSize oldSize = (before && !before->isNull()) ? before->size() : QSize();
    const QImage::Format oldFmt = (before && !before->isNull()) ? before->format() : QImage::Format_Invalid;

    // QRasterBackingStore::resize() only records m_requestedSize; the actual QImage
    // is allocated lazily here inside QRasterBackingStore::beginPaint() via malloc()
    // without zeroing. With mimalloc reusing freed pages, any unpainted gap (tab
    // spacings, dock margins, newly resized regions) would show random heap colors
    // or static noise unless we clear freshly allocated backing images here.
    // Check size/format rather than cacheKey(): view.layer.contents retains the
    // previous CGImage, so copy-on-write detach changes cacheKey() on partial
    // repaints where existing pixels must be preserved.
    QRasterBackingStore::beginPaint(region);

    QImage *img = static_cast<QImage *>(paintDevice());
    if (!img || img->isNull())
        return;

    if (img->size() != oldSize || img->format() != oldFmt) {
        img->fill(img->hasAlphaChannel()
            ? QColor(0, 0, 0, 0)
            : QColor(255, 255, 255, 255));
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
    if (!img.hasAlphaChannel() && view.layer.sublayers.count == 0)
        view.layer.backgroundColor = [UIColor whiteColor].CGColor;
    view.layer.contents = (id)image;
    view.layer.contentsScale = window->devicePixelRatio();
    [CATransaction commit];
    CGImageRelease(image);
}

QT_END_NAMESPACE
''')
print("qt_ios_nogl: patched", IOS)
