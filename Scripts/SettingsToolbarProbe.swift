// 使用真实 SwiftUI Window 场景检查工具栏。单独的 NSHostingController 测试不触发场景合并。
import SwiftUI
@testable import EZSwitch

@main @MainActor
struct SettingsToolbarProbe: App {
    private let nav = SettingsNav()
    private let store = ConfigStore(configURL: FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString).appendingPathComponent("config.json"))

    var body: some Scene {
        Window("Toolbar probe", id: "probe") {
            SettingsView(store: store, nav: nav).task {
                try? await Task.sleep(for: .milliseconds(250))
                guard let window = NSApp.windows.first(where: { $0.toolbar != nil }) else { exit(1) }
                window.alphaValue = 0
                for section in [SettingsSection.models, .activity, .usage, .performance, .quota,
                                .extensions, .general, .activity, .quota, .performance, .usage, .models] {
                    nav.section = section
                    try? await Task.sleep(for: .milliseconds(250))
                    window.contentView?.layoutSubtreeIfNeeded()
                    let items = window.toolbar?.items ?? []
                    let actions = items.filter { !$0.label.isEmpty || $0.toolTip != nil }
                    let labels = actions.map { $0.label.isEmpty ? ($0.toolTip ?? "") : $0.label }
                    let search = items.filter { $0 is NSSearchToolbarItem || $0.view is NSSearchField }
                    let expected: [String]
                    switch section {
                    case .models, .remotes: expected = ["添加供应商或路由"]
                    case .activity: expected = ["暂停", "复制列表"]
                    case .usage, .performance: expected = ["刷新", "更多"]
                    case .quota: expected = ["刷新全部", "额度设置"]
                    case .extensions, .general: expected = []
                    }
                    let buttons = actions.filter { item in !search.contains { $0 === item } }
                    print(section, window.title, labels, "search", search.count)
                    guard window.title == section.title, search.count == (section == .activity ? 1 : 0),
                          buttons.count == expected.count + 1,
                          expected.allSatisfy({ label in buttons.contains { $0.label == label || $0.toolTip == label } })
                    else { exit(1) }
                }
                exit(0)
            }
        }
        .defaultSize(width: 1120, height: 760)
    }
}
