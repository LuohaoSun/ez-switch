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

    /// 核心宿主（本用户）启动本机 CLI 服务。已 attach 为转发模式时不做任何事。
    @MainActor static func start(in store: ConfigStore, runtime: ExtensionRuntime) {
        service.start(in: store)
    }

    /// 连接者前端：改为只转发给核心。见 `CoreCLI.attach`。
    @MainActor static func attach(store: ConfigStore, forward: @escaping CLICoreRequest) {
        service.attach(store: store, forward: forward)
    }

    @MainActor static func detach() { service.detach() }

    @MainActor static var isForwarding: Bool { service.isForwarding }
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
    /// 转发模式：监听同一个私有套接字，但命令只交给核心，本机 store 不执行任何命令。
    @Published private(set) var isForwarding = false
    private var forward: CLICoreRequest?
    private var server: CLIControlServer?
    private var subscriptions = Set<AnyCancellable>()

    func start(in store: ConfigStore) {
        // 转发模式下本机 store 不得再提供命令服务，哪怕启动顺序在 attach 之后。
        guard forward == nil else { return }
        observe(store, running: store.$runningPort.map { $0 != nil }.eraseToAnyPublisher())
    }

    /// 替换已有的本机服务或转发目标。监听只取决于本机 `cliEnabled`，不依赖本机代理是否运行。
    func attach(store: ConfigStore, forward: @escaping CLICoreRequest) {
        stop()
        self.forward = forward
        isForwarding = true
        observe(store, running: Just(true).eraseToAnyPublisher())
    }

    /// 停止转发并关闭套接字；保持无本机服务状态，不回退到本机执行。
    func detach() {
        stop()
        forward = nil
        isForwarding = false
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
            let path = CLIControlPath.socket(for: store.configURL).path
            if let forward {
                try control.start(respond: CoreCLI.forwarder(via: forward))
                Log.shared.log("cli: forwarding to core on \(path)")
            } else {
                try control.start(store: store)
                Log.shared.log("cli: listening on \(path)")
            }
            server = control
        } catch {
            errorMessage = "命令行服务启动失败，\(error.localizedDescription) 请排除问题后重新启用。"
            Log.shared.log("cli: start failed: \(error)")
        }
    }
}
