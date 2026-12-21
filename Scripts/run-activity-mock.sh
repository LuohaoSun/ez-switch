#!/bin/bash
# ./Scripts/run-activity-mock.sh [--build-only]
# 独立编译活动页，不解析 SwiftPM 依赖，也不链接代理、配置、存储或更新器。
set -euo pipefail
if [[ $# -gt 1 || ( $# -eq 1 && $1 != --build-only ) ]]; then
    echo '用法: ./Scripts/run-activity-mock.sh [--build-only]' >&2
    exit 2
fi

cd "$(dirname "$0")/.."
src=Sources/EZSwitch
out="$PWD/.build/activity-mock"
app="$out/EZSwitchActivityMock.app"
mkdir -p "$app/Contents/MacOS"

# 复用原始格式化和复制逻辑，避免引入同文件中的真实数据库与配置依赖。
awk '
    BEGIN { print "import SwiftUI\nimport AppKit" }
    /^enum (UsageFormat|PerformanceFormat) \{/ || /^struct UsageDateRange:/ || /^func copyText\(/ { emit = 1; count++ }
    emit { print }
    /^}/ { emit = 0 }
    END { if (count != 4 || emit) exit 1 }
' "$src/UsageViewModel.swift" "$src/UIComponents.swift" > "$out/DisplaySupport.swift"

xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -module-name EZSwitchActivityMock \
    "$src"/Activity*.swift "$src"/{LogWindowView,DesignSystem,UsageCardStyle,TTFTBreakdownView}.swift \
    "$src"/{UsageTypes,PerformanceTypes,UsageChartSelection,RequestShape}.swift "$out/DisplaySupport.swift" \
    Scripts/ActivityMock.swift -o "$app/Contents/MacOS/EZSwitchActivityMock"

printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>local.ezswitch.activitymock</string>
    <key>CFBundleExecutable</key><string>EZSwitchActivityMock</string>
    <key>CFBundleName</key><string>EZ Switch 活动模拟</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>NSHighResolutionCapable</key><true/>
</dict></plist>' > "$app/Contents/Info.plist"
codesign --force --sign - "$app"
echo "$app"
if [[ ${1:-} != --build-only ]]; then
    open "$app"
fi
