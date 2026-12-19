import EZSwitch

// 瘦入口：产品 ezswitch-core（无 UI 核心进程）。全部逻辑在共享库 EZSwitch 内，
// 由 `public @MainActor func runCore() async` 接管。
await runCore()
