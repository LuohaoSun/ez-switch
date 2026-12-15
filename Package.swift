// swift-tools-version:5.9
import PackageDescription
import Foundation

let extensions = ["Proxy", "CLI", "TPS"]
let disabled = extensions.filter { ProcessInfo.processInfo.environment["EZSWITCH_DISABLE_\($0.uppercased())"] == "1" }
let extensionExcludes = disabled.map { "Extensions/\($0)" }
let extensionSettings: [SwiftSetting] = extensions.filter { !disabled.contains($0) }
    .map { .define("EZSWITCH_\($0.uppercased())_EXTENSION") }

let package = Package(
    name: "EZSwitch",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "EZSwitch", targets: ["EZSwitch"])
    ] + (disabled.contains("CLI") ? [] : [.executable(name: "ezs", targets: ["EZSCLI"])]),
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.62.0")
    ],
    targets: [
        .executableTarget(
            name: "EZSwitch",
            dependencies: [
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ],
            path: "Sources/EZSwitch",
            exclude: extensionExcludes,
            resources: [
                // 预设供应商品牌图标，随 target 生成 EZSwitch_EZSwitch.bundle；
                // build-app.sh 再把该 bundle 复制进 .app/Contents/Resources。
                .copy("Resources/ProviderIcons")
            ],
            swiftSettings: extensionSettings,
            linkerSettings: [
                // SwiftPM 在 macOS 13 部署目标下会把 LC_BUILD_VERSION.sdk 写成 13.0，
                // 导致系统按老 SDK 应用渲染。保留 minOS 13.0，同时把链接 SDK 标为 27.0。
                .unsafeFlags(["-Xlinker", "-platform_version",
                              "-Xlinker", "macos",
                              "-Xlinker", "13.0",
                              "-Xlinker", "27.0"])
            ]
        ),
        .testTarget(
            name: "EZSwitchTests",
            dependencies: ["EZSwitch"],
            path: "Tests/EZSwitchTests",
            exclude: extensionExcludes,
            swiftSettings: extensionSettings
        )
    ] + (disabled.contains("CLI") ? [] : [
        .executableTarget(name: "EZSCLI", path: "Sources/EZSCLI"),
        .testTarget(
            name: "EZSCLITests",
            dependencies: ["EZSCLI"],
            path: "Tests/EZSCLITests"
        )
    ])
)
