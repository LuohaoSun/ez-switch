// swift-tools-version:5.9
import PackageDescription
import Foundation

let extensions = ["Proxy", "CLI", "TPS", "Free", "Quota"]
let disabled = extensions.filter { ProcessInfo.processInfo.environment["EZSWITCH_DISABLE_\($0.uppercased())"] == "1" }
let extensionExcludes = disabled.map { "Extensions/\($0)" }
let extensionSettings: [SwiftSetting] = extensions.filter { !disabled.contains($0) }
    .map { .define("EZSWITCH_\($0.uppercased())_EXTENSION") }

// 最终可执行文件（EZSwitch / ezswitch-core）的链接设置。
// SwiftPM 在 macOS 13 部署目标下会把 LC_BUILD_VERSION.sdk 写成 13.0，
// 导致系统按老 SDK 应用渲染。保留 minOS 13.0，同时把链接 SDK 标为 27.0。
// 链接发生在入口 target 上，所以 flags 挂在入口而不是共享库上。
let sdkLinkerSettings: [LinkerSetting] = [
    .unsafeFlags(["-Xlinker", "-platform_version",
                  "-Xlinker", "macos",
                  "-Xlinker", "13.0",
                  "-Xlinker", "27.0"])
]

// 构建分离：
//   EZSwitch      共享库 target（Sources/EZSwitch，全部业务代码 + 资源），
//                 保持 `@testable import EZSwitch` 与 EZSwitch_EZSwitch.bundle 不变；
//                 需导出 `public @MainActor func runFrontend()` 与
//                 `public @MainActor func runCore() async`。
//   EZSwitchApp   瘦入口 -> 产品 EZSwitch（菜单栏 App，调用 runFrontend()）
//   EZSwitchCore  瘦入口 -> 产品 ezswitch-core（无 UI 核心进程，调用 runCore()）
let package = Package(
    name: "EZSwitch",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "EZSwitch", targets: ["EZSwitchApp"]),
        .executable(name: "ezswitch-core", targets: ["EZSwitchCore"])
    ] + (disabled.contains("CLI") ? [] : [.executable(name: "ezs", targets: ["EZSCLI"])]),
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.62.0")
    ],
    targets: [
        .target(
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
            swiftSettings: extensionSettings
        ),
        .executableTarget(
            name: "EZSwitchApp",
            dependencies: ["EZSwitch"],
            path: "Sources/EZSwitchApp",
            linkerSettings: sdkLinkerSettings
        ),
        .executableTarget(
            name: "EZSwitchCore",
            dependencies: ["EZSwitch"],
            path: "Sources/EZSwitchCore",
            linkerSettings: sdkLinkerSettings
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
