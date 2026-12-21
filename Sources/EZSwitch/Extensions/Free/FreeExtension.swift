import SwiftUI
import Combine

struct FreeSettings: Codable, Equatable {
    var enabled = false
    static let intervals = [1440, 2880, 10080, 0]
    // 0 保持仅手动。旧版分钟、小时档迁移到一天。核心不依赖前端的菜单枚举。
    var intervalMinutes: Int?
    var interval: Int {
        guard let intervalMinutes, intervalMinutes == 0 || (1440...525600).contains(intervalMinutes) else { return 1440 }
        return intervalMinutes
    }

    func firstDelay(now: Int, justEnabled: Bool) -> Int? {
        if request != completed { return 0 }
        guard interval > 0 else { return nil }
        guard !justEnabled, let updated, updated > 0, updated <= now else { return 0 }
        return max(0, interval * 60 - (now - updated))
    }
    var routeID: UUID?
    var imported: [String: String] = [:]
    var request: UUID?
    var completed: UUID?
    // 用配置版本竞争本轮执行权。前端意外退出时，其它前端可在短暂等待后接管。
    var owner: UUID?
    var expires: Int?
    var retryAfter: Int?
    var updated: Int?
    var problem: String?
    var unavailable: [String] = []

    func remainingLease(now: Int) -> Int {
        guard owner != nil, let expires, expires > now, expires <= now + 15 else { return 0 }
        return expires - now
    }

    static func read(_ settings: ExtensionSettings) -> Self {
        (try? settings.extensionValue(for: "freeModels")?.decode(Self.self)) ?? Self()
    }

    func write(to settings: inout ExtensionSettings) throws {
        var values = settings.extensionValue(for: "freeModels")?.objectValue ?? [:]
        for key in ["routeID", "request", "completed", "updated", "problem", "intervalMinutes", "owner", "expires", "retryAfter"] { values.removeValue(forKey: key) }
        var normalized = self
        normalized.intervalMinutes = interval
        let encoded = try ExtensionJSONValue.from(normalized)
        values.merge(encoded.objectValue ?? [:]) { _, new in new }
        settings.setExtensionValue(.object(values), for: "freeModels")
    }
}

/// 仅在菜单栏前端调度。Core 只接收通用目录查询和带版本的配置写入。
@MainActor final class FreeExtension {
    static let shared = FreeExtension()
    static let pane = ExtensionPaneEntry(id: "freeModels") { store, _ in AnyView(FreePane(store: store)) }
    typealias Fetch = @Sendable (RemoteModel) async throws -> [String]
    private let fetch: Fetch?
    private var observers = Set<AnyCancellable>()
    private var job: Task<Void, Never>?
    private let owner = UUID()
    private var running = false
    private var available = false

    init(fetch: Fetch? = nil) {
        self.fetch = fetch
    }

    deinit { job?.cancel() }

    func start(in store: ConfigStore, session: CoreSession? = nil) {
        job?.cancel()
        observers.removeAll()
        let capability = session?.$health.map { $0?.supportsProviderCatalog == true }.removeDuplicates().eraseToAnyPublisher()
            ?? Just(fetch != nil).eraseToAnyPublisher()
        Publishers.CombineLatest3(store.$config, store.$isCoreConnected, capability)
            .receive(on: DispatchQueue.main).sink { [weak self, weak store] _, connected, supports in
                guard let self, let store else { return }
                self.available = connected && supports
                if !self.available || !FreeSettings.read(store.config.extensions).enabled { self.job?.cancel() }
                if !self.running { self.schedule(store) }
            }.store(in: &observers)
    }

    private var now: Int { Int(Date().timeIntervalSince1970) }

    private func schedule(_ store: ConfigStore, backoff: Int = 0) {
        job?.cancel()
        let state = FreeSettings.read(store.config.extensions)
        guard available, store.isCoreConnected, state.enabled,
              let seconds = state.firstDelay(now: now, justEnabled: false) else { return }
        let lease = state.owner == owner ? 0 : state.remainingLease(now: now)
        let wait = max(seconds, lease, backoff, max(0, min(state.retryAfter ?? 0, now + 300)) - now)
        job = Task { [weak self, weak store] in
            // ContinuousClock 包含睡眠时间，唤醒后到期的任务只补一次。
            do { try await Task.sleep(for: wait > 0 ? .seconds(wait) : .milliseconds(250), clock: .continuous) }
            catch { return }
            guard let self, let store, !Task.isCancelled else { return }
            self.running = true
            let retry = await self.run(store)
            self.running = false
            self.schedule(store, backoff: retry)
        }
    }

    private func run(_ store: ConfigStore) async -> Int {
        guard let sync = store.coreSync else { return 30 }
        await sync.waitUntilIdle()
        var state = FreeSettings.read(store.config.extensions)
        guard !Task.isCancelled, available, state.enabled, state.firstDelay(now: now, justEnabled: false) == 0,
              state.owner == owner || state.remainingLease(now: now) == 0 else { return 0 }
        do {
            var config = store.config
            state.owner = owner
            state.expires = now + 15
            try state.write(to: &config.extensions)
            guard try await sync.commitIfCurrent(CoreConfigEdit(baseRevision: store.coreRevision, config: config)) else { return 1 }
            try Task.checkCancellation()
            try await synchronize(store)
            return 0
        } catch {
            guard !Task.isCancelled else { return 0 }
            var config = store.config
            var current = FreeSettings.read(config.extensions)
            guard current.owner == owner, current.request == state.request else { return 5 }
            current.problem = error.localizedDescription
            current.completed = state.request
            current.owner = nil
            current.expires = nil
            current.retryAfter = now + 300
            try? current.write(to: &config.extensions)
            _ = try? await sync.commitIfCurrent(CoreConfigEdit(baseRevision: store.coreRevision, config: config))
            return 5
        }
    }

    func synchronize(_ store: ConfigStore) async throws {
        let initial = store.config
        let settings = FreeSettings.read(initial.extensions)
        guard settings.enabled, let sync = store.coreSync, settings.owner == owner else { return }
        try FreeMerge.validateRoute(in: initial, state: settings)
        let providers = store.groupedRemotes()
        var catalogs: [String: [String]] = [:]
        let request = sync.catalogRequest
        let fetch: Fetch = self.fetch ?? { try await ProviderCatalogAPI.fetch(id: $0.id, request: request) }
        // 每个供应商一个并发任务。所有任务共用本轮截止时间，分页也不能重置计时。
        let deadline = ContinuousClock.now + .seconds(3)
        await withTaskGroup(of: (String, [String]?)?.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                try? await Task.sleep(until: deadline, clock: .continuous)
                return nil
            }
            var pending = 0
            for provider in providers {
                guard !Task.isCancelled, let first = provider.remotes.first,
                      provider.remotes.allSatisfy({ $0.source == first.source && $0.apiEndpoints == first.apiEndpoints
                          && $0.apiKey == first.apiKey && $0.extraHeaders == first.extraHeaders
                          && $0.homepage == first.homepage }) else { continue }
                let name = provider.provider
                group.addTask {
                    guard !Task.isCancelled else { return nil }
                    let models = try? await fetch(first)
                    return ContinuousClock.now < deadline ? (name, models) : nil
                }
                pending += 1
            }
            while pending > 0, let event = await group.next(), let (name, result) = event {
                catalogs[name] = result
                pending -= 1
            }
        }
        try Task.checkCancellation()
        var config = store.config
        var state = FreeSettings.read(config.extensions)
        guard state.enabled, state.owner == owner, state.request == settings.request, state.interval == settings.interval,
              config.remotes == initial.remotes, !sync.hasPendingWrites else { return }
        let templates = try FreeMerge.apply(to: &config, catalogs: catalogs, state: &state)
        state.owner = nil
        state.expires = nil
        state.retryAfter = nil
        state.unavailable = providers.map(\.provider).filter { catalogs[$0] == nil }.sorted()
        state.completed = state.request
        state.problem = nil
        state.updated = Int(Date().timeIntervalSince1970)
        try state.write(to: &config.extensions)
        // 与手动编辑共用校验、持久化和路由更新，整个目录只提交一次。
        let edit = CoreConfigEdit(baseRevision: store.coreRevision, config: config, templates: templates)
        _ = try await sync.commitIfCurrent(edit)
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
    private var supportsManual: Bool { session.connected && session.version.compare("2.0.4", options: .numeric) != .orderedAscending }
    private var supported: Bool { session.connected && session.health?.supportsProviderCatalog == true }
    private let updateHint = "当前核心不支持获取模型列表。请在「通用」中更新核心。"

    private func change(_ enabled: Bool, interval: Int? = nil, refresh: Bool = false) {
        do {
            var next = state
            if enabled {
                guard supported || (supportsManual && refresh && next.enabled) else {
                    throw CoreConfigError.invalid(updateHint)
                }
                try FreeMerge.validateRoute(in: store.config, state: next)
            }
            if let interval { next.intervalMinutes = interval }
            if refresh || (enabled && !next.enabled && next.interval > 0) { next.request = UUID() }
            if !enabled || interval == 0 { next.request = next.completed }
            next.owner = nil
            next.expires = nil
            next.retryAfter = nil
            next.enabled = enabled
            var settings = store.config.extensions
            try next.write(to: &settings)
            if !supported, var fields = settings.extensionValue(for: "freeModels")?.objectValue {
                // 手动更新或停用旧核心时，不顺带改写旧版调度配置。
                fields["intervalMinutes"] = store.config.extensions.extensionValue(for: "freeModels")?.objectValue?["intervalMinutes"]
                settings.setExtensionValue(.object(fields), for: "freeModels")
            }
            try store.saveOrganization(settings)
            feedback.error = nil
        } catch { feedback.error = error.localizedDescription }
    }

    var body: some View {
        let info = state
        let count = store.config.fakes.first { $0.id == info.routeID && $0.fakeModelID == "free" }?.orderedRemoteIDs.count ?? 0
        ExtensionCard(title: "Free 模型", systemImage: "sparkles",
                      summary: "将各供应商中模型 ID 含 free 的模型加入 free 路由。",
                      isEnabled: Binding(get: { info.enabled }, set: { change($0) })) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(RouteCopy.fieldTitle).foregroundStyle(.secondary)
                    Text("free").monospaced().textSelection(.enabled)
                    CountBadge(count: count)
                    Spacer()
                    if supported {
                        Picker("自动更新", selection: Binding(get: { info.interval }, set: { change(info.enabled, interval: $0) })) {
                            ForEach(FreeSettings.intervals, id: \.self) { minutes in
                                Text(minutes == 0 ? "不自动更新" : "\(minutes / 1440) 天").tag(minutes)
                            }
                        }.fixedSize()
                    }
                    Button("立即更新") { change(true, refresh: true) }.disabled(!info.enabled || !supportsManual)
                }
                if !supported {
                    Text(updateHint).foregroundStyle(AppDesign.warning)
                } else if info.enabled && (info.request != info.completed || info.remainingLease(now: Int(Date().timeIntervalSince1970)) > 0) {
                    Text(ProviderCatalogCopy.fetching).foregroundStyle(.secondary)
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
                Text((info.interval == 0 ? "请点击「立即更新」手动刷新。" : "菜单栏应用运行时自动更新，退出后暂停，下次启动时补齐到期更新。")
                     + "并发获取各供应商的模型列表，3 秒超时。匹配不区分大小写，模型 ID 含 free 不保证免费。停用后保留路由和已导入的模型。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
