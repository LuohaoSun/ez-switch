import SwiftUI
import AppKit

/// 侧栏「扩展」页：居中的原生卡片纵列。卡片由 `BuiltinExtensions.panes` 动态挂载；
/// 本页不引用任何具体连接器类型或字面量。
struct ExtensionsPane: View {
    @ObservedObject var store: ConfigStore
    /// 连接器区块添加供应商成功后跳到“供应商与路由”页；容器（SettingsView）负责切换侧栏。
    var onOpenSuppliers: (() -> Void)? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppDesign.Space.section) {
                if BuiltinExtensions.panes.isEmpty {
                    Text("当前构建没有可用的扩展。")
                        .foregroundStyle(.secondary)
                }
                ForEach(BuiltinExtensions.panes) { entry in
                    entry.makeView(store) { onOpenSuppliers?() }
                }
            }
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, AppDesign.Space.page)
            .padding(.bottom, AppDesign.Space.page)
        }
        .background(AppDesign.canvas)
        .safeAreaInset(edge: .top, spacing: 0) {
            AppPageHeader(title: "扩展", subtitle: "启用和管理可选功能")
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, AppDesign.Space.page)
                .padding(.top, AppDesign.Space.page)
                .padding(.bottom, AppDesign.Space.section)
                .background(AppDesign.canvas)
        }
    }
}
