#!/bin/bash
# 构建 EZSwitch.app 并（可选）安装到 /Applications。
#
#   ./Scripts/build-app.sh            只构建，产物在 .build/apps.noindex/EZSwitch.app
#   ./Scripts/build-app.sh --install  构建后安装到 /Applications 并重启、验证服务
#
# 两个关键点：
#  1. Package.swift 显式把链接 SDK 标为 27.0，同时保持 macOS 13 最低版本；否则
#     SwiftPM 会写入 sdk 13.0，系统按老 SDK 应用渲染，新窗口外观不会生效。
#  2. ad-hoc 签名必须重新做（改过二进制的 bundle 签名会失效，系统会拒绝启动）。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/.."
APP_NAME=EZSwitch
OLD_APP_NAME=ModelRouter
# SwiftPM 为 EZSwitch 包内 EZSwitch target 生成的资源 bundle（<包名>_<target名>.bundle），
# 内含 Resources/ProviderIcons 的预设品牌图标；必须随 .app 一起分发，
# 否则 ProviderPresetIcon 只能回退到 SwiftPM 产物、.app 将依赖 .build。
SWIFT_RESOURCE_BUNDLE="${APP_NAME}_${APP_NAME}.bundle"
BUNDLE_ID=local.sunluohao.ezswitch
INSTALL_DIR=/Applications
# 中间应用包不进入 Spotlight 和启动器的常规应用扫描范围。
DIST=.build/apps.noindex/$APP_NAME.app

echo "==> Responses translator"
"$SCRIPT_DIR/build-translator.sh"

echo "==> swift build -c release"
swift build -c release

echo "==> 收集 Swift 依赖许可证"
python3 Tools/collect-swift-licenses.py .build/swift-licenses

echo "==> 组装 $DIST"
rm -rf "$DIST"
mkdir -p "$DIST/Contents/MacOS" "$DIST/Contents/Resources"
cp .build/release/$APP_NAME "$DIST/Contents/MacOS/$APP_NAME"
# 构建分离：核心进程是独立产品 ezswitch-core，需随 .app 分发并单独 ad-hoc 签名。
cp .build/release/ezswitch-core "$DIST/Contents/MacOS/ezswitch-core"
codesign --force -s - "$DIST/Contents/MacOS/ezswitch-core"
if [[ "${EZSWITCH_DISABLE_CLI:-0}" != "1" ]]; then
    cp .build/release/ezs "$DIST/Contents/MacOS/ezs"
fi
cp .build/ezs-responses-bridge "$DIST/Contents/MacOS/ezs-responses-bridge"
cp -R .build/bridge-licenses "$DIST/Contents/Resources/ThirdPartyLicenses"
cp -R .build/swift-licenses "$DIST/Contents/Resources/ThirdPartyLicenses/swift"
cp ThirdParty/README.md "$DIST/Contents/Resources/ThirdPartyLicenses/README.md"
# 预设品牌图标来源（lobehub/lobe-icons，MIT）的许可与来源说明。
mkdir -p "$DIST/Contents/Resources/ThirdPartyLicenses/provider-icons"
cp ThirdParty/provider-icons/lobe-icons/LICENSE "$DIST/Contents/Resources/ThirdPartyLicenses/provider-icons/LICENSE"
cp ThirdParty/provider-icons/README.md "$DIST/Contents/Resources/ThirdPartyLicenses/provider-icons/README.md"
cp LICENSE "$DIST/Contents/Resources/LICENSE.txt"
echo "==> 复制 SwiftPM 资源 bundle：$SWIFT_RESOURCE_BUNDLE"
cp -R ".build/release/$SWIFT_RESOURCE_BUNDLE" "$DIST/Contents/Resources/$SWIFT_RESOURCE_BUNDLE"
codesign --force -s - "$DIST/Contents/MacOS/ezs-responses-bridge"
cp Resources/Info.plist "$DIST/Contents/Info.plist"
cp Resources/AppIcon.icns "$DIST/Contents/Resources/AppIcon.icns"

echo "==> ad-hoc 签名"
codesign --force -s - "$DIST" 2>&1 | tail -1

echo "==> 构建信息"
vtool -show-build "$DIST/Contents/MacOS/$APP_NAME" | grep -E "minos|sdk"

if [[ "${1:-}" != "--install" ]]; then
    echo "完成：$PWD/$DIST"
    exit 0
fi

echo "==> 安装到 $INSTALL_DIR/$APP_NAME.app"
pkill -f "$APP_NAME.app" || true
pkill -f "$OLD_APP_NAME.app" || true
sleep 1
rm -rf "$INSTALL_DIR/$APP_NAME.app" "$INSTALL_DIR/$OLD_APP_NAME.app"
cp -R "$DIST" "$INSTALL_DIR/$APP_NAME.app"
codesign --force -s - "$INSTALL_DIR/$APP_NAME.app" 2>&1 | tail -1
codesign --verify --deep --strict "$INSTALL_DIR/$APP_NAME.app"
rm -rf "$DIST"

echo "==> 启动并验证"
open "$INSTALL_DIR/$APP_NAME.app"
CONFIG_PATH="$HOME/Library/Application Support/EZSwitch/config.json"
if [[ ! -f "$CONFIG_PATH" ]]; then
  CONFIG_PATH="$HOME/Library/Application Support/ModelRouter/config.json"
fi
PORT=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["port"])' "$CONFIG_PATH" 2>/dev/null || echo 8788)
echo -n "GET 127.0.0.1:$PORT/v1/models → "
for _ in {1..20}; do
  if RESPONSE=$(curl -sS --max-time 1 "http://127.0.0.1:$PORT/v1/models" 2>/dev/null); then
    printf '%s' "$RESPONSE" | head -c 200
    break
  fi
  sleep 0.25
done
echo
echo "完成：已安装 $INSTALL_DIR/$APP_NAME.app (bundle id: ${BUNDLE_ID})"
