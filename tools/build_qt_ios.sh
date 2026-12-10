#!/bin/bash
# Build static Qt (qtbase only) for iOS devices. Only the UIKit platform plugin (libqios.a) and its
# support libraries are used: port.py links them against Studio's own Qt frameworks.
#
#   build_qt_ios.sh VERSION PREFIX [extra configure flags from qt_probe.py...]
set -euo pipefail
VER=$1
PREFIX=$2
shift 2
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=${RUNNER_TEMP:-/tmp}/qt-ios-build
mkdir -p "$WORK"
cd "$WORK"

TAR="qtbase-everywhere-opensource-src-$VER.tar.xz"
[ -f "$TAR" ] || curl -fL --retry 3 -o "$TAR" "https://download.qt.io/archive/qt/${VER%.*}/$VER/submodules/$TAR"
rm -rf src build
mkdir src build
tar -xf "$TAR" -C src --strip-components 1

# Xcode 14+ has no bitcode; the 5.15 uikit mkspec still adds -fembed-bitcode.
sed -i '' 's/+= bitcode /+= /' src/mkspecs/common/uikit.conf
if grep -q bitcode src/mkspecs/common/uikit.conf; then
  echo "could not remove bitcode from uikit.conf" >&2
  exit 1
fi

# kIOMasterPortDefault is marked unavailable on iOS in current SDKs; it is MACH_PORT_NULL (0), "default port".
grep -rl kIOMasterPortDefault src/src | xargs sed -i '' 's/kIOMasterPortDefault/0/g'

# Studio's Qt has no OpenGL; the 5.15 iOS plugin needs patching to build (and present) without it.
for f in "$@"; do
  if [ "$f" = "-no-opengl" ]; then python3 "$HERE/qt_ios_nogl.py" src; fi
done

EXTRA=()
for f in "$@"; do
  if [ "$f" = "-feature-vulkan" ]; then
    # Studio's Qt has Vulkan virtuals in QPlatformIntegration; the iOS build must have them too.
    curl -fL --retry 3 -o vk.tgz https://github.com/KhronosGroup/Vulkan-Headers/archive/refs/tags/v1.2.162.tar.gz
    rm -rf vk && mkdir vk && tar -xzf vk.tgz -C vk --strip-components 1
    EXTRA+=(-I "$WORK/vk/include")
  fi
done

cd build
../src/configure -prefix "$PREFIX" -xplatform macx-ios-clang -sdk iphoneos \
  -release -static -opensource -confirm-license -nomake examples -nomake tests \
  -no-openssl -qt-pcre -no-libpng -no-libjpeg ${EXTRA[@]+"${EXTRA[@]}"} "$@" 2>&1 | tee configure.out
# Only libqios is used (Studio's own QtGui does image decoding), so libpng/libjpeg are left out; libpng
# 1.6.37 does not build against current SDKs anyway (<fp.h>). -k gathers every error in one run.
if ! make -k -j"$(sysctl -n hw.ncpu)" > make.log 2>&1; then
  grep -nE "error:|\*\*\*" make.log | head -80
  exit 1
fi
make install > install.log 2>&1 || { tail -80 install.log; exit 1; }
cp configure.out "$PREFIX/configure.out"
[ -f config.summary ] && cp config.summary "$PREFIX/"
echo "$*" > "$PREFIX/probe-flags.txt"
test -f "$PREFIX/plugins/platforms/libqios.a"
echo "Qt $VER for iOS installed at $PREFIX"
