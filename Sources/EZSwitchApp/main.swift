import EZSwitch

// 瘦入口：产品 EZSwitch（菜单栏 App）。全部逻辑在共享库 EZSwitch 内，
// 由 `public @MainActor func runFrontend()` 接管（通常转调 RouterApp.main()）。
MainActor.assumeIsolated { runFrontend() }