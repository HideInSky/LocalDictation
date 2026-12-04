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
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
# 用自己做的“LocalDictation Signing”证书签名（免费，备份在 iCloud 云盘“本地听写-签名证书（重要，别删）”）。
# 签名身份固定，macOS 就认为每个新版本还是同一个 App，“辅助功能”权限不会失效。
# 钥匙串里没有这张证书（比如别人自己编译）就退回临时签名，能用，但每次更新都要重新授权。
ID="LocalDictation Signing"
security find-certificate -c "$ID" >/dev/null 2>&1 || ID=-
[[ "$ID" == - ]] && echo "（没找到“LocalDictation Signing”证书，用临时签名）"
codesign --force --timestamp=none --sign "$ID" "$APP/Contents/Frameworks/"*.dylib
codesign --force --timestamp=none --sign "$ID" "$APP"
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
