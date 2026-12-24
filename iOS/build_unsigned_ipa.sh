#!/usr/bin/env bash
# 在任意 Mac / GitHub Actions macOS runner 上编译未签名 .ipa
# 用法：bash build_unsigned_ipa.sh
# 产物：iOS/WiTalk-iOS-unsigned.ipa（用 Sideloadly / 爱思助手 在 Windows 上用免费 Apple ID 签名安装）
set -euo pipefail
cd "$(dirname "$0")"

if ! command -v xcodegen >/dev/null 2>&1; then
  if command -v brew >/dev/null 2>&1; then
    echo "==> 安装 xcodegen ..."
    brew install xcodegen
  else
    echo "缺少 xcodegen，请先安装：https://github.com/yonaskolb/XcodeGen" >&2
    exit 1
  fi
fi

echo "==> 生成 Xcode 工程"
xcodegen generate

echo "==> 编译（未签名）"
xcodebuild \
  -project WiTalk.xcodeproj \
  -scheme WiTalk \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

APP_PATH="build/Build/Products/Release-iphoneos/WiTalk.app"
if [ ! -d "$APP_PATH" ]; then
  echo "编译产物不存在：$APP_PATH" >&2
  exit 1
fi

echo "==> 打包 ipa"
rm -rf out
mkdir -p out/Payload
cp -R "$APP_PATH" out/Payload/
rm -f WiTalk-iOS-unsigned.ipa
(cd out && zip -qr ../WiTalk-iOS-unsigned.ipa Payload)
rm -rf out

ls -lh WiTalk-iOS-unsigned.ipa
echo "完成：iOS/WiTalk-iOS-unsigned.ipa"
