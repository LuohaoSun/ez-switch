import AppKit
import Combine
import SwiftUI

enum CLIExtension {
    static let settingsKey = "cli"
    @MainActor private static let service = CLIService()

    @MainActor static var pane: ExtensionPaneEntry {
        ExtensionPaneEntry(id: settingsKey) { store, _ in
            AnyView(CLISettingsSection(store: store, service: service))
        }
    }

    @MainActor static func start(in store: ConfigStore, runtime: ExtensionRuntime) {
        service.start(in: store)
    }
}

extension ExtensionSettings {
    /// 未配置时沿用旧版行为。损坏的节点保留原值并停用监听。
    var cliEnabled: Bool {
        guard let value = extensionValue(for: CLIExtension.settingsKey) else { return true }
        guard let node = value.objectValue else { return false }
        guard let field = node["enabled"] else { return true }
        guard case .bool(let enabled) = field else { return false }
        return enabled
    }

    mutating func setCLIEnabled(_ enabled: Bool) {
        let key = CLIExtension.settingsKey
        if let value = extensionValue(for: key), value.objectValue == nil { return }
        var node = extensionValue(for: key)?.objectValue ?? [:]
        node["enabled"] = .bool(enabled)
        setExtensionValue(.object(node), for: key)
    }
}

/// 由扩展入口持有。配置热加载与面板开关共用一条启停路径，面板关闭不影响控制服务。
@MainActor
final class CLIService: ObservableObject {
    @Published private(set) var errorMessage: String?
    private var server: CLIControlServer?
    private var subscriptions = Set<AnyCancellable>()

    func start(in store: ConfigStore) {
        observe(store, running: store.$runningPort.map { $0 != nil }.eraseToAnyPublisher())
    }

    func observe(_ store: ConfigStore, running: AnyPublisher<Bool, Never>) {
        stop()
        store.$config.map { $0.extensions.cliEnabled }
            .combineLatest(running)
            .map { $0.0 && $0.1 }
            .removeDuplicates()
            .sink { [weak self, weak store] enabled in
                guard let self, let store else { return }
                self.setListening(enabled, store: store)
            }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.stop() }
            .store(in: &subscriptions)
    }

    func stop() {
        subscriptions.removeAll()
        server?.stop()
        server = nil
        errorMessage = nil
    }

    private func setListening(_ enabled: Bool, store: ConfigStore) {
        errorMessage = nil
        guard enabled else {
            server?.stop()
            server = nil
            return
        }
        guard server == nil else { return }
        let control = CLIControlServer(configURL: store.configURL)
        do {
            try control.start(store: store)
            server = control
            Log.shared.log("cli: listening on \(CLIControlPath.socket(for: store.configURL).path)")
        } catch {
            errorMessage = "命令行服务启动失败，\(error.localizedDescription) 请排除问题后重新启用。"
            Log.shared.log("cli: start failed: \(error)")
        }
    }
}
