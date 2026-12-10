#!/bin/bash
# Build static Qt (qtbase only) for iOS devices. Only the UIKit platform plugin (libqios.a) and its
# support libraries are used: port.py links them against Studio's own Qt frameworks.
#
#   build_qt_ios.sh VERSION PREFIX [extra configure flags from qt_probe.py...]
set -euo pipefail
VER=$1
PREFIX=$2
shift 2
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
  -no-openssl -qt-pcre -qt-libpng -qt-libjpeg ${EXTRA[@]+"${EXTRA[@]}"} "$@" 2>&1 | tee configure.out
make -j"$(sysctl -n hw.ncpu)" > make.log 2>&1 || { tail -150 make.log; exit 1; }
make install > install.log 2>&1 || { tail -80 install.log; exit 1; }
cp configure.out "$PREFIX/configure.out"
[ -f config.summary ] && cp config.summary "$PREFIX/"
echo "$*" > "$PREFIX/probe-flags.txt"
test -f "$PREFIX/plugins/platforms/libqios.a"
echo "Qt $VER for iOS installed at $PREFIX"
