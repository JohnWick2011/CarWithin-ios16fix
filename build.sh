#!/bin/bash
# 编译 CarWithin（iOS 16 补丁版，不签名：TrollStore 会用自己的方式永久签名）
# 前置：装了完整 Xcode（/Applications/Xcode.app），仅 Command Line Tools 不行
set -euo pipefail
cd "$(dirname "$0")"

if ! xcodebuild -version >/dev/null 2>&1; then
  echo "找不到 Xcode。请先安装 Xcode，并执行：sudo xcode-select -s /Applications/Xcode.app"
  exit 1
fi

if [ ! -f App/BundledIdentity/certificate.p7b ] || [ ! -f App/BundledIdentity/leaf.cer ] || [ ! -f App/BundledIdentity/private.x963 ]; then
  echo "App/BundledIdentity 下的三个身份文件不全，先回填再编译"
  exit 1
fi

# 重新生成工程（会保留已写入的 Bundle ID）
TDS_BUNDLE_IDENTIFIER=com.hanlinzhou.SameDeviceCarPlayPoC python3 Tools/generate_project.py

# 使用 -target + iphoneos SDK，避免某些 Xcode 版本把 scheme destination 解析成 macOS。
# 本仓库图标来自 App/Assets.xcassets，交给 actool 正常编译。
rm -rf build/source
xcodebuild -project TDSCarKit.xcodeproj -target TDSCarKit \
  -configuration Release -sdk iphoneos \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  SYMROOT="$PWD/build/source" OBJROOT="$PWD/build/source/obj"

APP="build/source/Release-iphoneos/TDSCarKit.app"
[ -d "$APP" ] || { echo "构建产物不存在：$APP"; exit 1; }

for f in certificate.p7b leaf.cer private.x963; do
  [ -f "$APP/$f" ] || { echo "构建产物缺少 $f，身份资源没被打进包"; exit 1; }
done

echo "编译完成：$APP"
