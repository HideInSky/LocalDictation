#!/bin/zsh
# 打包发布：编译 → 生成 Homebrew cask（GitHub 版 + Gitee 版）
# 用法：scripts/release.sh <GitHub 用户名> <Gitee 用户名>
# 生成：build/LocalDictation-<版本>.zip
#       build/tap/Casks/local-dictation.rb      （下载地址指向 GitHub Releases）
#       build/tap/Casks/local-dictation-cn.rb   （下载地址指向 Gitee 发行版，国内快）
set -e
cd "$(dirname "$0")/.."
GH=${1:?"用法：scripts/release.sh <GitHub 用户名> <Gitee 用户名>"}
GE=${2:-$1}

./build.sh --no-install
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)
ZIP="LocalDictation-$VERSION.zip"
SHA=$(shasum -a 256 "build/$ZIP" | cut -d' ' -f1)

TAP=build/tap
gen() { # $1=cask 名 $2=另一个 cask 名 $3=下载地址 $4=主页
  mkdir -p "$TAP/Casks"
  sed -e "s|{{TOKEN}}|$1|" -e "s|{{OTHER}}|$2|" -e "s|{{VERSION}}|$VERSION|" -e "s|{{SHA256}}|$SHA|" \
      -e "s|{{URL}}|$3|" -e "s|{{HOMEPAGE}}|$4|" \
      packaging/local-dictation.rb.template > "$TAP/Casks/$1.rb"
}
# 国外：从 GitHub 下载；国内：从 Gitee 下载。两个放在同一个 tap 仓库里（GitHub 和 Gitee 各一份）
gen local-dictation local-dictation-cn \
  "https://github.com/$GH/LocalDictation/releases/download/v#{version}/LocalDictation-#{version}.zip" "https://github.com/$GH/LocalDictation"
gen local-dictation-cn local-dictation \
  "https://gitee.com/$GE/LocalDictation/releases/download/v#{version}/LocalDictation-#{version}.zip" "https://gitee.com/$GE/LocalDictation"
# 旁边有 homebrew-tap 仓库就直接更新进去
if [[ -d ../homebrew-tap ]]; then mkdir -p ../homebrew-tap/Casks && cp "$TAP/Casks/"*.rb ../homebrew-tap/Casks/; fi

echo
echo "版本 $VERSION  sha256 $SHA"
echo "安装包：build/$ZIP"
echo "cask：  $TAP/Casks/local-dictation.rb（GitHub）、local-dictation-cn.rb（Gitee）"
[[ -d ../homebrew-tap ]] && echo "已更新到 ../homebrew-tap/Casks/"
