import SwiftUI
import AppKit

/// 侧栏「扩展」页：居中的原生卡片纵列。卡片由 `BuiltinExtensions.panes` 动态挂载；
/// 本页不引用任何具体连接器类型或字面量。
struct ExtensionsPane: View {
    @ObservedObject var store: ConfigStore
    /// 连接器区块添加供应商成功后跳到“供应商与路由”页；容器（SettingsView）负责切换侧栏。
    var onOpenSuppliers: (() -> Void)? = nil

    var body: some View {
        PanePage(title: "扩展", subtitle: "启用和管理可选功能") {
            if BuiltinExtensions.panes.isEmpty {
                AppPageState(
                    title: "暂无可用扩展",
                    detail: "当前构建没有可用的扩展。",
                    symbol: "puzzlepiece.extension"
                )
            }
            ForEach(BuiltinExtensions.panes) { entry in
                entry.makeView(store) { onOpenSuppliers?() }
            }
        }
    }
}
