#!/bin/zsh
# 打包发布：编译 → 生成 Homebrew cask（GitHub 版 + Gitee 版）
# 用法：scripts/release.sh <GitHub 用户名> <Gitee 用户名>
# 生成：build/LocalDictation-<版本>.zip
#       build/tap-github/Casks/local-dictation.rb   （下载地址指向 GitHub Releases）
#       build/tap-gitee/Casks/local-dictation.rb    （下载地址指向 Gitee 发行版，国内快）
set -e
cd "$(dirname "$0")/.."
GH=${1:?"用法：scripts/release.sh <GitHub 用户名> <Gitee 用户名>"}
GE=${2:-$1}

./build.sh --no-install
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)
ZIP="LocalDictation-$VERSION.zip"
SHA=$(shasum -a 256 "build/$ZIP" | cut -d' ' -f1)

gen() { # $1=输出目录 $2=下载地址 $3=主页
  mkdir -p "$1/Casks"
  sed -e "s|{{VERSION}}|$VERSION|" -e "s|{{SHA256}}|$SHA|" \
      -e "s|{{URL}}|$2|" -e "s|{{HOMEPAGE}}|$3|" \
      packaging/local-dictation.rb.template > "$1/Casks/local-dictation.rb"
}
gen build/tap-github "https://github.com/$GH/LocalDictation/releases/download/v#{version}/LocalDictation-#{version}.zip" "https://github.com/$GH/LocalDictation"
gen build/tap-gitee "https://gitee.com/$GE/LocalDictation/releases/download/v#{version}/LocalDictation-#{version}.zip" "https://gitee.com/$GE/LocalDictation"

echo
echo "版本 $VERSION  sha256 $SHA"
echo "安装包：build/$ZIP"
echo "cask：  build/tap-github/Casks/local-dictation.rb"
echo "        build/tap-gitee/Casks/local-dictation.rb"
