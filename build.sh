#!/bin/zsh
# 编译「本地听写.app」（Apple 芯片 + Intel 通用），默认装到 ~/Applications
# 用法：./build.sh              编译并安装
#       ./build.sh --no-install 只编译到 build/
# 第一次编译会自动下载 sherpa-onnx 运行库（约 47 MB，放在 vendor/）
set -e
cd "$(dirname "$0")"

SHERPA_VER=v2.0.3
SHERPA="vendor/sherpa-onnx-$SHERPA_VER-osx-universal2-shared"
if [[ ! -d "$SHERPA" ]]; then
  mkdir -p vendor
  echo "下载 sherpa-onnx $SHERPA_VER …"
  curl -L --fail -o vendor/sherpa.tar.bz2 \
    "https://github.com/k2-fsa/sherpa-onnx/releases/download/$SHERPA_VER/sherpa-onnx-$SHERPA_VER-osx-universal2-shared.tar.bz2"
  tar xjf vendor/sherpa.tar.bz2 -C vendor
  rm vendor/sherpa.tar.bz2
fi

APP="build/本地听写.app"
rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -target $arch-apple-macos14.0 \
    -import-objc-header "$SHERPA/include/sherpa-onnx/c-api/c-api.h" \
    -L "$SHERPA/lib" -lsherpa-onnx-c-api \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    Sources/*.swift -o build/LocalDictation-$arch
done
lipo -create build/LocalDictation-arm64 build/LocalDictation-x86_64 -output "$APP/Contents/MacOS/LocalDictation"
rm build/LocalDictation-*
cp "$SHERPA/lib/libsherpa-onnx-c-api.dylib" "$SHERPA/lib/libonnxruntime.dylib" "$APP/Contents/Frameworks/"
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/setup.command "$APP/Contents/Resources/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
codesign --force --sign - "$APP/Contents/Frameworks/"*.dylib
codesign --force --sign - "$APP"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)
(cd build && ditto -c -k --keepParent 本地听写.app "LocalDictation-$VERSION.zip")
echo "built: $APP  (+ build/LocalDictation-$VERSION.zip 可直接发给别人)"
if [[ "$1" != "--no-install" ]]; then
  pkill -x LocalDictation 2>/dev/null || true
  mkdir -p ~/Applications
  rm -rf ~/Applications/本地听写.app
  cp -R "$APP" ~/Applications/
  echo "installed: ~/Applications/本地听写.app"
fi
