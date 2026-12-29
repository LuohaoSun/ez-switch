#!/bin/bash
# 在可用的 macOS 图形会话中运行。使用与应用相同的 SwiftPM 调试模块和资源。
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --target EZSwitch
bin=$(swift build --show-bin-path)
args=()
for file in .build/out/Intermediates.noindex/swift-nio.build/Debug/CNIO*.build/CNIO*.modulemap; do
    if [[ -f "$file" ]]; then args+=(-Xcc "-fmodule-map-file=$PWD/$file"); fi
done
swiftc -sdk "$(xcrun --show-sdk-path)" -parse-as-library -I "$bin" \
    -I .build/checkouts/swift-nio/Sources/CNIOWindows/include \
    -I .build/checkouts/swift-atomics/Sources/_AtomicsShims/include \
    "${args[@]}" Scripts/SettingsToolbarProbe.swift "$bin"/*.o -o "$bin/SettingsToolbarProbe"
"$bin/SettingsToolbarProbe"
