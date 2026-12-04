#!/bin/zsh
# 编译「本地听写.app」（Apple 芯片 + Intel 通用），默认装到 ~/Applications
# 用法：./build.sh              编译并安装
#       ./build.sh --no-install 只编译到 build/
# 第一次编译会自动下载 sherpa-onnx 运行库（约 47 MB）并编译 llama-server，都放在 vendor/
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

# AI 纠错用的 llama-server：从源码编译成一个独立文件放进 App，用户不用装 Homebrew。
# 只编 Apple 芯片版（约 20 MB，压缩后 9 MB）；Intel Mac 上 App 会改用 Homebrew 装的 llama.cpp。
# 第一次编译要下载 llama.cpp 源码（约 30 MB）并编译几分钟，需要 cmake（brew install cmake）。
LLAMA_VER=b12774
LLAMA="vendor/llama-server-$LLAMA_VER"
if [[ ! -x "$LLAMA" ]]; then
  if command -v cmake >/dev/null; then
    echo "编译 llama-server $LLAMA_VER …"
    mkdir -p vendor
    SRC="vendor/llama.cpp-$LLAMA_VER"
    rm -rf "$SRC"
    curl -L --fail "https://github.com/ggml-org/llama.cpp/archive/refs/tags/$LLAMA_VER.tar.gz" | tar xz -C vendor
    cmake -S "$SRC" -B "$SRC/build" -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
      -DBUILD_SHARED_LIBS=OFF -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF \
      -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON \
      -DLLAMA_CURL=OFF -DLLAMA_OPENSSL=OFF \
      -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_SERVER=ON >/dev/null
    cmake --build "$SRC/build" --target llama-server -j >/dev/null
    cp "$SRC/build/bin/llama-server" "$LLAMA" && strip -x "$LLAMA" # 去掉调试符号：23 MB → 20 MB
    cp "$SRC/LICENSE" vendor/llama.cpp-LICENSE # MIT 许可要求随程序附上
    rm -rf "$SRC"
  else
    echo "（没有 cmake，App 里不带 llama-server，AI 纠错要用 Homebrew 装的 llama.cpp）"
  fi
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
if [[ -x "$LLAMA" ]]; then
  cp "$LLAMA" "$APP/Contents/MacOS/llama-server"
  cp vendor/llama.cpp-LICENSE "$APP/Contents/Resources/llama.cpp-LICENSE.txt"
fi
# 用自己做的“LocalDictation Signing”证书签名（免费，备份在 iCloud 云盘“本地听写-签名证书（重要，别删）”）。
# 签名身份固定，macOS 就认为每个新版本还是同一个 App，“辅助功能”权限不会失效。
# 钥匙串里没有这张证书（比如别人自己编译）就退回临时签名，能用，但每次更新都要重新授权。
ID="LocalDictation Signing"
security find-certificate -c "$ID" >/dev/null 2>&1 || ID=-
[[ "$ID" == - ]] && echo "（没找到“LocalDictation Signing”证书，用临时签名）"
codesign --force --timestamp=none --sign "$ID" "$APP/Contents/Frameworks/"*.dylib
[[ -x "$APP/Contents/MacOS/llama-server" ]] && codesign --force --timestamp=none --sign "$ID" "$APP/Contents/MacOS/llama-server"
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
