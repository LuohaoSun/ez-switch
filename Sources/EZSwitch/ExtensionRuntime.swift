import SwiftUI

/// 每条流独立的观察器，只接收累计有效事件数和上报量，不接触请求正文。
protocol StreamOutputObserver: Sendable {
    mutating func observe(cumulative: Int)
    func calibrate(output: Int?)
}

struct ExtensionPaneEntry: Identifiable {
    let id: String
    let makeView: @MainActor (ConfigStore, @escaping () -> Void) -> AnyView
}

/// Settings observes one generic signal; connector-specific state stays in its pane.
@MainActor
final class ExtensionRuntime: ObservableObject {
    static let shared = ExtensionRuntime()
    @Published private(set) var revision = 0
    private weak var startedStore: ConfigStore?

    func start(in store: ConfigStore) {
        // 应用和设置页都可能触发启动，重复打开设置不应重建已有的扩展服务。
        guard startedStore !== store else { return }
        startedStore = store
        BuiltinExtensions.start(in: store, runtime: self)
    }

    func connectionChanged() { revision += 1 }
}
