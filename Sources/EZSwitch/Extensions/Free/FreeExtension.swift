import SwiftUI
import Combine

struct FreeSettings: Codable, Equatable {
    var enabled = false
    var routeID: UUID?
    var imported: [String: String] = [:]
    var request: UUID?
    var completed: UUID?
    var updated: Int?
    var problem: String?
    var unavailable: [String] = []

    static func read(_ settings: ExtensionSettings) -> Self {
        (try? settings.extensionValue(for: "freeModels")?.decode(Self.self)) ?? Self()
    }

    func write(to settings: inout ExtensionSettings) throws {
        var values = settings.extensionValue(for: "freeModels")?.objectValue ?? [:]
        for key in ["routeID", "request", "completed", "updated", "problem"] { values.removeValue(forKey: key) }
        let encoded = try ExtensionJSONValue.from(self)
        values.merge(encoded.objectValue ?? [:]) { _, new in new }
        settings.setExtensionValue(.object(values), for: "freeModels")
    }
}

/// 只有核心持有连接凭据。所有前端共享一份刷新计划，界面关闭后也能继续同步。
@MainActor final class FreeExtension {
    static let shared = FreeExtension()
    static let pane = ExtensionPaneEntry(id: "freeModels") { store, _ in AnyView(FreePane(store: store)) }
    typealias Fetch = @Sendable (RemoteModel, ExtensionSettings, ExtensionRegistry) async throws -> [String]
    private let fetch: Fetch
    private var observer: AnyCancellable?
    private var job: Task<Void, Never>?
    private var installed: AppConfig?
    private var generation = 0

    init(fetch: @escaping Fetch = { try await ProviderModelCatalog.fetch(for: $0, settings: $1, registry: $2) }) {
        self.fetch = fetch
    }

    deinit { job?.cancel() }

    func start(in store: ConfigStore) {
        job?.cancel()
        installed = nil
        observer = store.$config.receive(on: DispatchQueue.main).sink { [weak self, weak store] _ in
            guard let self, let store else { return }
            self.schedule(store)
        }
    }

    private func schedule(_ store: ConfigStore) {
        let config = store.config
        guard installed != config else { return }
        let previous = installed
        installed = config
        let state = FreeSettings.read(config.extensions)
        let was = previous.map { FreeSettings.read($0.extensions) }
        let changed = previous?.remotes != config.remotes || state.request != was?.request
            || state.enabled != was?.enabled || previous?.fakes.filter { $0.fakeModelID.lowercased() == "free" } != config.fakes.filter { $0.fakeModelID.lowercased() == "free" }
        guard changed else { return }
        generation &+= 1
        let ticket = generation
        job?.cancel()
        guard state.enabled else { return }
        job = Task { [weak self, weak store] in
            // 合并同一次批量添加中的连续配置变化。
            try? await Task.sleep(nanoseconds: 450_000_000)
            while !Task.isCancelled {
                guard self?.generation == ticket, store != nil else { return }
                if let store { await self?.run(store) }
                try? await Task.sleep(nanoseconds: 6 * 3600 * 1_000_000_000)
            }
        }
    }

    private func run(_ store: ConfigStore) async {
        do {
            try await synchronize(store)
        } catch {
            guard !Task.isCancelled else { return }
            var settings = store.config.extensions
            var state = FreeSettings.read(settings)
            guard state.enabled else { return }
            state.problem = error.localizedDescription
            state.completed = state.request
            do {
                try state.write(to: &settings)
                try store.saveOrganization(settings)
            } catch { Log.shared.log("Free 模型同步状态保存失败") }
        }
    }

    func synchronize(_ store: ConfigStore) async throws {
        let initial = store.config
        let settings = FreeSettings.read(initial.extensions)
        guard settings.enabled else { return }
        try FreeMerge.validateRoute(in: initial, state: settings)
        let providers = store.groupedRemotes()
        let registry = store.registry
        var catalogs: [String: [String]] = [:]
        let fetch = self.fetch
        await withTaskGroup(of: (String, [String]?).self) { group in
            var pending = 0
            for provider in providers {
                guard !Task.isCancelled, let first = provider.remotes.first,
                      provider.remotes.allSatisfy({ $0.source == first.source && $0.apiEndpoints == first.apiEndpoints
                          && $0.apiKey == first.apiKey && $0.extraHeaders == first.extraHeaders
                          && $0.homepage == first.homepage }) else { continue }
                if pending == 4, let (name, result) = await group.next() {
                    catalogs[name] = result
                    pending -= 1
                }
                if Task.isCancelled { break }
                let name = provider.provider
                group.addTask { (name, try? await fetch(first, initial.extensions, registry)) }
                pending += 1
            }
            for await (name, result) in group { catalogs[name] = result }
        }
        try Task.checkCancellation()
        var config = store.config
        var state = FreeSettings.read(config.extensions)
        guard state.enabled, state.request == settings.request, config.remotes == initial.remotes else { return }
        try FreeMerge.apply(to: &config, catalogs: catalogs, state: &state)
        state.unavailable = providers.map(\.provider).filter { catalogs[$0] == nil }.sorted()
        state.completed = state.request
        state.problem = nil
        state.updated = Int(Date().timeIntervalSince1970)
        try state.write(to: &config.extensions)
        // 与手动编辑共用校验、持久化和路由更新，整个目录只提交一次。
        let edit = CoreConfigEdit(baseRevision: store.coreRevision, config: config)
        _ = try store.applyCoreEdit(JSONEncoder().encode(edit))
        installed = store.config
    }
}

private final class FreeFeedback: ObservableObject {
    @Published var error: String?
}

private struct FreePane: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject private var session = CoreSession.shared
    @StateObject private var feedback = FreeFeedback()
    private var state: FreeSettings { FreeSettings.read(store.config.extensions) }
    private var supported: Bool { session.connected && session.version.compare("2.0.3", options: .numeric) != .orderedAscending }

    private func change(_ enabled: Bool) {
        do {
            var next = state
            if enabled {
                guard supported else { throw CoreConfigError.invalid("请先连接 2.0.3 或更高版本的核心。") }
                try FreeMerge.validateRoute(in: store.config, state: next)
                next.request = UUID()
            }
            next.enabled = enabled
            var settings = store.config.extensions
            try next.write(to: &settings)
            try store.saveOrganization(settings)
            feedback.error = nil
        } catch { feedback.error = error.localizedDescription }
    }

    var body: some View {
        let info = state
        let count = store.config.fakes.first { $0.id == info.routeID && $0.fakeModelID == "free" }?.orderedRemoteIDs.count ?? 0
        ExtensionCard(title: "Free 模型", systemImage: "sparkles",
                      summary: "汇总所有供应商中模型 ID 含 free 的模型，自动维护路由 free。",
                      isEnabled: Binding(get: { info.enabled }, set: change)) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("路由 ID").foregroundStyle(.secondary)
                    Text("free").monospaced().textSelection(.enabled)
                    CountBadge(count: count)
                    Spacer()
                    Button("立即更新") { change(true) }.disabled(!info.enabled || !supported)
                }
                if !supported {
                    Text("需要核心 2.0.3 或更高版本。请在「通用」中更新核心。").foregroundStyle(AppDesign.warning)
                } else if info.enabled && info.request != info.completed {
                    Text("正在更新模型目录…").foregroundStyle(.secondary)
                }
                if let updated = info.updated {
                    Text("上次更新 \(Date(timeIntervalSince1970: Double(updated)).formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !info.unavailable.isEmpty {
                    Text("以下供应商未能更新，已保留本地匹配项：\(info.unavailable.joined(separator: "、"))")
                        .font(.caption).foregroundStyle(AppDesign.warning).textSelection(.enabled)
                }
                if let error = feedback.error { Text(error).foregroundStyle(AppDesign.danger) }
                else if let error = info.problem, info.enabled && info.request == info.completed {
                    Text(error).foregroundStyle(AppDesign.danger)
                }
                Text("启用后立即拉取，每 6 小时更新。匹配不区分大小写，名称含 free 不保证免费。停用后保留路由和已导入的模型。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
