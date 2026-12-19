import Foundation

/// 前端向核心发一次管理 API 请求（生产实现是 `CoreTransport.request(_:method:body:)`，测试可注入替身）。
typealias CoreConfigRequest = @Sendable (_ path: String, _ method: String, _ body: Data?) async throws -> Data

/// 前端的配置同步状态机，由 `ConfigStore(remote:)` 持有。
///
/// 前端的 `ConfigStore.config` 是核心配置的**内存镜像**：核心经 `acceptCoreSnapshot` 推送快照；
/// 用户编辑先乐观地改镜像，再由这里把**完整的脱敏配置**异步串行地 `PUT /api/v1/config` 给核心。
///
/// - 串行 + 合并：任何时刻最多一个请求在途；在途期间的后续编辑只置脏位，当前请求结束后用最新镜像
///   与新的 revision 再发一次（多次编辑合并为一次写入）。
/// - 不被 SSE 覆盖：有在途 / 待发写入时到达的快照只暂存（保留 revision 最大者），写入全部结束后
///   与服务端响应比较，取更新者安装；绝不覆盖用户尚未提交的编辑。
/// - 冲突 / 失败：回滚乐观修改（安装核心最新已知快照），丢弃排队中的编辑，经 `configSaveError` 报告。
///   409 时正文即最新快照，直接采用。
/// - 不离线写：未连接（含断开后）拒绝一切写入，不发请求，镜像还原到最后确认的状态。
@MainActor
final class CoreConfigSync {
    static let path = "/api/v1/config"
    static let offlineMessage = "核心未连接，修改未保存；连接恢复后再试"

    private enum SyncFailure: LocalizedError {
        case encoding
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .encoding: return "配置无法编码"
            case .invalidResponse: return "核心返回了无法识别的配置响应；请稍后确认修改是否已生效"
            }
        }
    }

    private let request: CoreConfigRequest
    private weak var store: ConfigStore?
    private(set) var isConnected = false
    /// 每次连接 / 断开递增；过期代的请求完成后一律丢弃，不碰镜像。
    private var generation = 0
    /// 最后一次由核心确认的快照：回滚目标，也是下一次写入的 baseRevision。
    private var confirmed: CoreConfigSnapshot?
    /// 写入在途 / 待发期间到达的最新快照。
    private var stash: CoreConfigSnapshot?
    private var installedActive: [UUID: UUID] = [:]
    private var port: Int?
    private var pendingSelections: [UUID: UUID] = [:]
    private var dirty = false
    private var worker: Task<Void, Never>?

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    init(request: @escaping CoreConfigRequest) {
        self.request = request
    }

    func bind(_ store: ConfigStore) {
        self.store = store
    }

    /// 有在途或待发的写入。
    var hasPendingWrites: Bool { dirty || worker != nil }
    /// 未连接时的拒绝原因；已连接为 nil。
    var refusal: String? { isConnected ? nil : Self.offlineMessage }
    /// 最后确认的 revision（测试与诊断用）。
    var confirmedRevision: UInt64? { confirmed?.revision }

    // MARK: 核心 → 前端

    /// 接收核心快照（调用方已校验快照合法）。首个快照（或断开后的首个快照）无条件替换镜像；
    /// 之后过期的（revision 更小）直接忽略；有写入未结束时暂存。
    func accept(_ snapshot: CoreConfigSnapshot, port: Int) {
        self.port = port
        guard isConnected else {
            isConnected = true
            generation += 1
            dirty = false
            stash = nil
            pendingSelections = [:]
            confirmed = snapshot
            install(snapshot)
            return
        }
        if hasPendingWrites {
            if snapshot.revision >= (stash?.revision ?? 0) { stash = snapshot }
            return
        }
        guard snapshot.revision >= (confirmed?.revision ?? 0) else { return }
        confirmed = snapshot
        install(snapshot)
    }

    /// 断开：作废所有在途写入，丢弃排队修改，镜像还原到最后确认的状态（保留只读显示）。
    func disconnect() {
        let hadPendingWrites = hasPendingWrites
        generation += 1
        worker?.cancel()
        worker = nil
        dirty = false
        stash = nil
        pendingSelections = [:]
        isConnected = false
        revertMirror()
        if hadPendingWrites {
            store?.configSaveError = "与核心的连接已断开，尚未确认的修改可能未保存"
        }
    }

    // MARK: 前端 → 核心

    var catalogRequest: CoreConfigRequest { request }

    /// 后台任务只对读取时的版本提交一次，不乐观覆盖前端正在编辑的镜像。
    /// 其它客户端已先提交时采用最新快照，调用者重新计算，无须弹出手动保存错误。
    func commitIfCurrent(_ edit: CoreConfigEdit) async throws -> Bool {
        guard isConnected, let port, !hasPendingWrites, confirmed?.revision == edit.baseRevision else { return false }
        let gen = generation
        do {
            let data = try await request(Self.path, "PUT", Self.encoder.encode(edit))
            guard gen == generation else { return false }
            let result = try JSONDecoder().decode(CoreConfigSnapshot.self, from: data)
            guard CoreConfigValidator.validate(result.config) == nil else { throw SyncFailure.invalidResponse }
            accept(result, port: port)
            return !hasPendingWrites && confirmed?.revision == result.revision
        } catch let error as CoreRequestFailure where error.statusCode == 409 {
            if gen == generation, let data = error.responseBody,
               let latest = try? JSONDecoder().decode(CoreConfigSnapshot.self, from: data),
               CoreConfigValidator.validate(latest.config) == nil { accept(latest, port: port) }
            return false
        }
    }

    func copyProvider(_ copy: ProviderCopy) async throws {
        let gen = generation
        await waitUntilIdle()
        guard gen == generation, isConnected, let port else { throw CoreConfigError.invalid(Self.offlineMessage) }
        guard confirmed?.revision == copy.baseRevision else { throw CoreConfigError.invalid("配置已更新，请重新打开复制窗口。") }
        do {
            let data = try await request(ProviderCopy.path, "POST", Self.encoder.encode(copy))
            guard gen == generation else { throw CoreConfigError.invalid(Self.offlineMessage) }
            let snapshot = try JSONDecoder().decode(CoreConfigSnapshot.self, from: data)
            guard CoreConfigValidator.validate(snapshot.config) == nil else { throw SyncFailure.invalidResponse }
            accept(snapshot, port: port)
        } catch let error as CoreRequestFailure where error.statusCode == 404 {
            throw CoreConfigError.invalid("请在「通用」中更新核心至 2.0.5 或更高版本后再复制。")
        } catch let error as CoreRequestFailure where error.statusCode == 409 {
            throw CoreConfigError.invalid("配置已更新，请重新打开复制窗口。")
        }
    }

    /// 记录一次手动切换意图，随下一次写入一起发给核心。
    func noteSelection(fakeID: UUID, remoteID: UUID) {
        pendingSelections[fakeID] = remoteID
    }

    /// 镜像已被改动（乐观更新）后调用：校验后排入异步串行写入。
    /// 未连接或校验失败：不发请求，镜像还原，错误经返回值与 `configSaveError` 报告。
    func submit() -> ConfigSaveOutcome {
        guard let store else { return .failed(Self.offlineMessage) }
        guard isConnected, let base = confirmed else {
            return reject(Self.offlineMessage, store: store)
        }
        let changed = CoreConfigValidator.changedRemoteIDs(store.config, versus: base.config)
        if let problem = CoreConfigValidator.validate(store.config, endpointsOf: changed) {
            return reject("配置未保存：\(problem)", store: store)
        }
        dirty = true
        if worker == nil { startWorker() }
        return .submitted
    }

    /// 等待所有在途 / 待发写入结束（退出前冲刷、测试用）。
    func waitUntilIdle() async {
        while let current = worker {
            await current.value
        }
    }

    // MARK: 内部

    private func reject(_ message: String, store: ConfigStore) -> ConfigSaveOutcome {
        pendingSelections = [:]
        revertMirror()
        store.configSaveError = message
        return .failed(message)
    }

    private func startWorker() {
        let gen = generation
        worker = Task { [weak self] in
            await self?.drain(generation: gen)
        }
    }

    private func drain(generation gen: Int) async {
        defer { if gen == generation { worker = nil } }
        while dirty {
            guard gen == generation, let store, let base = confirmed else { return }
            dirty = false
            let selections = prunedSelections(for: store.config)
            pendingSelections = [:]
            // 镜像与已确认状态一致且没有切换意图：无事可发。
            guard store.config != base.config || !selections.isEmpty else { continue }

            let edit = CoreConfigEdit(baseRevision: base.revision, config: store.config,
                                      selections: selections)
            let body: Data
            do {
                body = try Self.encoder.encode(edit)
            } catch {
                handleFailure(SyncFailure.encoding)
                return
            }
            do {
                let data = try await request(Self.path, "PUT", body)
                guard gen == generation else { return }
                let response = try JSONDecoder().decode(CoreConfigSnapshot.self, from: data)
                guard CoreConfigValidator.validate(response.config) == nil else {
                    throw SyncFailure.invalidResponse
                }
                confirmed = response
            } catch {
                guard gen == generation else { return }
                handleFailure(error)
                return
            }
        }
        if gen == generation { settle() }
    }

    /// 写入全部结束：在服务端响应与期间暂存的快照里取更新者安装到镜像；清除旧的保存错误。
    private func settle() {
        adoptNewest([stash, confirmed])
        stash = nil
        if let store, store.configSaveError != nil { store.configSaveError = nil }
    }

    private func handleFailure(_ error: Error) {
        guard let store else { return }
        var message = "配置未保存：" + Self.describe(error)
        var latest: CoreConfigSnapshot?
        if let failure = error as? CoreRequestFailure {
            if failure.statusCode == 409,
               let body = failure.responseBody,
               let snapshot = try? JSONDecoder().decode(CoreConfigSnapshot.self, from: body),
               CoreConfigValidator.validate(snapshot.config) == nil {
                latest = snapshot
                message = "配置已在其他位置被修改，本次修改未保存；已同步为最新配置，请确认后重试"
            } else if let body = failure.responseBody,
                      let detail = CoreConfigErrorBody.message(from: body) {
                message = "配置未保存：\(detail)"
            }
        }
        dirty = false
        pendingSelections = [:]
        adoptNewest([confirmed, stash, latest])
        stash = nil
        store.configSaveError = message
        // 只记录错误类型，不记录请求 / 响应内容（含凭据）。
        Log.shared.log("core config: save failed (\(type(of: error)))")
    }

    private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    /// 在候选里取 revision 最大者；revision 相同取列表中靠后者（时间上更新）。
    private func adoptNewest(_ candidates: [CoreConfigSnapshot?]) {
        let ordered = candidates.compactMap { $0 }
        let newest = ordered.enumerated().max { lhs, rhs in
            (lhs.element.revision, lhs.offset) < (rhs.element.revision, rhs.offset)
        }
        guard let snapshot = newest?.element else { return }
        confirmed = snapshot
        install(snapshot)
    }

    /// 镜像还原到最后确认的快照；从未连接过则还原为空配置，保证离线时的任何改动都不会残留。
    private func revertMirror() {
        install(confirmed ?? CoreConfigSnapshot(config: AppConfig(), revision: 0))
    }

    private func install(_ snapshot: CoreConfigSnapshot) {
        guard let store else { return }
        let activeChanged = installedActive != snapshot.activeRouteIDs
        let configChanged = store.config != snapshot.config
        installedActive = snapshot.activeRouteIDs
        // 只有活动路由变化时 `config` 不发布，需要显式通知视图刷新。
        if activeChanged && !configChanged { store.objectWillChange.send() }
        store.applyCoreMirror(snapshot)
    }

    /// 丢弃已不存在（路由被删 / 目标被移除）的切换意图，避免核心因此拒绝整次编辑。
    private func prunedSelections(for config: AppConfig) -> [UUID: UUID] {
        pendingSelections.filter { fakeID, remoteID in
            config.fakes.first(where: { $0.id == fakeID })?.orderedRemoteIDs.contains(remoteID) == true
        }
    }
}
