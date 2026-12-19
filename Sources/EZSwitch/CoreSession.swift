import Combine
import Foundation

// 前端 ↔ 核心的连接会话（无 UI）：按模式与端口连接，周期刷新 health / version，订阅 SSE，断线后指数退避重连。
//
// - `local`：由注入的 `CoreProcessControlling` 启动 / 重启 / 停止 / 更新核心。控制器按端口创建；
//   换端口或换模式时，先用绑定旧端口的旧控制器停掉自己托管的进程，成功后才切换并按新端口重建。
// - `connect`：从不创建控制器，也从不启动核心。

// MARK: - 健康 / 版本

private enum CoreJSONFields {
    static func string(_ object: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let value = object[key] as? String { return value }
        }
        return nil
    }

    /// 整数（排除布尔；数值上恰为整数的浮点也接受）。
    static func int(_ object: [String: Any], _ keys: [String]) -> Int? {
        for key in keys {
            guard let number = object[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { continue }
            if let value = Int(exactly: number.doubleValue) { return value }
        }
        return nil
    }

    static let versionKeys = ["version", "coreVersion", "core_version"]
    static let apiKeys = ["apiVersion", "api_version", "api"]
    static let minClientKeys = ["minClientAPIVersion", "minClientApiVersion", "min_client_api_version",
                                "minClientAPI", "minApiVersion", "min_api_version"]

    /// `api` 既可以是数字，也可以是 `{"version": 1, "minClient": 1}`。
    static func api(_ object: [String: Any]) -> (version: Int?, minClient: Int?) {
        var version = int(object, apiKeys)
        var minClient = int(object, minClientKeys)
        if let nested = object["api"] as? [String: Any] {
            version = version ?? int(nested, ["version", "current", "apiVersion"])
            minClient = minClient ?? int(nested, ["minClient", "minClientVersion", "min", "minClientAPIVersion"])
        }
        return (version, minClient)
    }
}

/// `GET /api/v1/health`：版本、API 兼容信息、活动请求数、监听端口。解析宽松（多种键名），缺失字段为 nil / 0。
struct CoreHealth: Equatable, Sendable {
    var status: String
    var version: String
    var apiVersion: Int?
    var minClientAPIVersion: Int?
    /// 进行中的请求数。
    var activeRequests: Int
    var port: Int?
    var supportsProviderCatalog: Bool
    var supportsImages: Bool

    init(status: String = "ok", version: String, apiVersion: Int? = nil, minClientAPIVersion: Int? = nil,
         activeRequests: Int = 0, port: Int? = nil, supportsProviderCatalog: Bool = false,
         supportsImages: Bool = false) {
        self.status = status
        self.version = version
        self.apiVersion = apiVersion
        self.minClientAPIVersion = minClientAPIVersion
        self.activeRequests = activeRequests
        self.port = port
        self.supportsProviderCatalog = supportsProviderCatalog
        self.supportsImages = supportsImages
    }

    init(data: Data) throws {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw CoreTransportError.invalidResponse("health")
        }
        let api = CoreJSONFields.api(object)
        let activityKeys = ["active", "activeRequests", "active_requests", "activeCount", "inFlight", "in_flight",
                            "concurrent"]
        var active = CoreJSONFields.int(object, activityKeys)
        if active == nil {
            if let nested = object["activity"] as? [String: Any] {
                active = CoreJSONFields.int(nested, activityKeys + ["count"])
            } else {
                active = CoreJSONFields.int(object, ["activity"])
            }
        }
        let capabilities = object["capabilities"] as? [String] ?? []
        self.init(status: CoreJSONFields.string(object, ["status"]) ?? "ok",
                  version: (CoreJSONFields.string(object, CoreJSONFields.versionKeys) ?? "")
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  apiVersion: api.version, minClientAPIVersion: api.minClient,
                  activeRequests: max(0, active ?? 0), port: CoreJSONFields.int(object, ["port"]),
                  supportsProviderCatalog: capabilities.contains(ProviderCatalogAPI.capability),
                  supportsImages: capabilities.contains(EndpointKind.images.rawValue))
    }

    /// 核心明确报告了非就绪状态（缺省视为就绪）。
    var isHealthy: Bool { ["", "ok", "healthy", "running", "ready"].contains(status.lowercased()) }

    /// 用 `/version` 的信息补全 health 缺失的版本 / API 字段（health 优先）。
    func merged(with info: CoreVersionInfo?) -> CoreHealth {
        guard let info else { return self }
        var merged = self
        if merged.version.isEmpty { merged.version = info.version }
        merged.apiVersion = merged.apiVersion ?? info.apiVersion
        merged.minClientAPIVersion = merged.minClientAPIVersion ?? info.minClientAPIVersion
        return merged
    }
}

/// `GET /api/v1/version`。
struct CoreVersionInfo: Equatable, Sendable {
    var version: String
    var apiVersion: Int?
    var minClientAPIVersion: Int?

    init(version: String, apiVersion: Int? = nil, minClientAPIVersion: Int? = nil) {
        self.version = version
        self.apiVersion = apiVersion
        self.minClientAPIVersion = minClientAPIVersion
    }

    init(data: Data) throws {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let version = CoreJSONFields.string(object, CoreJSONFields.versionKeys)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !version.isEmpty else {
            throw CoreTransportError.invalidResponse("version")
        }
        let api = CoreJSONFields.api(object)
        self.init(version: version, apiVersion: api.version, minClientAPIVersion: api.minClient)
    }
}

/// 前端 API 版本与核心 API 版本是否可互通。
enum CoreAPICompatibility: Equatable, Sendable {
    case compatible(core: Int)
    /// 核心没有报告 API 版本。
    case unreported
    /// 核心的 API 低于前端支持的最低版本。
    case coreTooOld(core: Int, minimum: Int)
    /// 核心要求的最低前端 API 高于本前端。
    case clientTooOld(client: Int, coreRequires: Int)

    static func evaluate(apiVersion: Int?, minClientAPIVersion: Int?,
                         client: Int = CoreAPI.clientVersion,
                         minimumCore: Int = CoreAPI.minimumCoreVersion) -> CoreAPICompatibility {
        guard let apiVersion else { return .unreported }
        if apiVersion < minimumCore { return .coreTooOld(core: apiVersion, minimum: minimumCore) }
        if let required = minClientAPIVersion, required > client {
            return .clientTooOld(client: client, coreRequires: required)
        }
        return .compatible(core: apiVersion)
    }

    func isUsable(allowUnreported: Bool = false) -> Bool {
        switch self {
        case .compatible: return true
        case .unreported: return allowUnreported
        case .coreTooOld, .clientTooOld: return false
        }
    }

    var summary: String {
        switch self {
        case .compatible(let core): return "API v\(core) 兼容"
        case .unreported: return "核心未报告 API 版本，无法确认兼容性"
        case .coreTooOld(let core, let minimum): return "核心 API v\(core) 过旧（需要 v\(minimum) 及以上），请更新核心"
        case .clientTooOld(let client, let required): return "核心要求 API v\(required) 及以上，当前应用为 v\(client)，请更新应用"
        }
    }
}

// MARK: - 状态与事件

enum CoreConnectionState: Equatable, Sendable {
    /// 尚未选择目标，或核心已被用户停止 / 会话已关闭；不会自动重连。
    case idle
    case connecting(attempt: Int)
    case connected
    /// 未连接。`retryIn` 为距离下一次自动重连的秒数（nil = 不会自动重连）。
    case disconnected(reason: String, retryIn: TimeInterval?)
}

/// 会话向外（引导层 / 数据镜像）广播的事件。
enum CoreSessionEvent: Sendable {
    /// 每次（重新）连上并通过 health / 兼容性 / 端口校验后发出一次。
    case connected(CoreHealth)
    /// 核心经 SSE 推送的一条事件。
    case event(CoreEvent)
    /// 从已连接变为未连接（断线、切换目标、停止、关闭）。
    case disconnected(String)
}

enum CoreSessionError: Error, LocalizedError, Equatable, Sendable {
    case unhealthy(String)
    case portMismatch(expected: Int, reported: Int)
    case incompatible(CoreAPICompatibility)
    case eventStreamEnded

    var errorDescription: String? {
        switch self {
        case .unhealthy(let status): return "核心报告状态异常（\(status)）"
        case .portMismatch(let expected, let reported):
            return "核心报告的端口 \(reported) 与所选端口 \(expected) 不一致"
        case .incompatible(let compatibility): return compatibility.summary
        case .eventStreamEnded: return "事件流已被核心关闭"
        }
    }
}

struct CoreSessionConfiguration: Sendable {
    /// 已连接期间 health 刷新周期。
    var healthInterval: TimeInterval = 3
    /// 连续多少次 health 刷新失败才判定断线（SSE 结束则立即判定）。
    var healthFailureTolerance = 2
    var reconnectBase: TimeInterval = 0.5
    var reconnectFactor = 2.0
    var reconnectCap: TimeInterval = 30
    /// 退避抖动幅度（±比例），避免多个前端同时重连。
    var jitterFraction = 0.2
    /// true：核心不报告 API 版本即视为不兼容（fail-closed）。
    var requireAPIVersion = true
    var clientAPIVersion = CoreAPI.clientVersion
    var minimumCoreAPIVersion = CoreAPI.minimumCoreVersion
}

/// 本机核心的进程控制缝，只在 `local` 模式使用。一个实例只对应创建它时的端口。
@MainActor
protocol CoreProcessControlling: AnyObject {
    /// 核心已在运行且健康则接管，否则启动。
    func ensureRunning() async throws
    func restart() async throws
    func stop() async throws
    func update() async throws -> String
    /// 前端不再管理核心（核心继续运行）。
    func detach()
}

// MARK: - 会话

@MainActor
final class CoreSession: ObservableObject {
    static let shared = CoreSession()

    @Published private(set) var connected = false
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    @Published private(set) var version = ""
    @Published private(set) var activeCount = 0

    @Published private(set) var state: CoreConnectionState = .idle
    @Published private(set) var health: CoreHealth?
    @Published private(set) var compatibility: CoreAPICompatibility?
    @Published private(set) var mode: CoreMode?
    @Published private(set) var port: Int?
    /// 最近一次失败是否因为缺少认证凭据（而不是核心不存在）。
    @Published private(set) var credentialsMissing = false
    /// 每次成功（重新）连接递增；异步结果据此丢弃过期连接的数据。
    @Published private(set) var connectionEpoch = 0

    let transport: CoreTransport
    private let credentials: CoreCredentialProviding
    private let configuration: CoreSessionConfiguration
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private let random: @Sendable () -> Double
    private struct Observer {
        let token: UUID
        let live: (@MainActor (CoreLiveSnapshot) -> Void)?
        let handler: @MainActor (CoreSessionEvent) -> Void
    }
    private var observers: [Observer] = []

    private var controllerFactory: (@MainActor (Int) -> CoreProcessControlling?)?
    private var controller: CoreProcessControlling?
    private var controllerPort: Int?
    private var runner: Task<Void, Never>?
    private var generation = 0
    private var controlInFlight = false
    private var notice: String?
    private var versionInfo: CoreVersionInfo?

    init(transport: CoreTransport = .shared,
         credentials: CoreCredentialProviding = CoreUserCredentialStore(),
         configuration: CoreSessionConfiguration = CoreSessionConfiguration(),
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
             try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
         },
         random: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }) {
        self.transport = transport
        self.credentials = credentials
        self.configuration = configuration
        self.sleeper = sleep
        self.random = random
    }

    /// 订阅会话事件（连接 / SSE 事件 / 断开）。回调在主线程同步触发，按注册顺序。返回的令牌用于取消。
    @discardableResult
    func addObserver(live: (@MainActor (CoreLiveSnapshot) -> Void)? = nil,
                     _ handler: @escaping @MainActor (CoreSessionEvent) -> Void) -> UUID {
        let token = UUID()
        observers.append(Observer(token: token, live: live, handler: handler))
        return token
    }

    func removeObserver(_ token: UUID) {
        observers.removeAll { $0.token == token }
    }

    private func emit(_ event: CoreSessionEvent) {
        for observer in observers { observer.handler(event) }
    }

    /// 注册本机核心管理器的工厂，参数是控制器要绑定的端口。仅 `local` 模式调用；换端口后会用新端口重新调用。
    func installProcessController(_ factory: @escaping @MainActor (Int) -> CoreProcessControlling?) {
        controllerFactory = factory
        controller = nil
        controllerPort = nil
    }

    func installProcessController(_ factory: @escaping @MainActor () -> CoreProcessControlling?) {
        installProcessController { (_: Int) -> CoreProcessControlling? in factory() }
    }

    // MARK: 界面动作

    private enum SwitchStart {
        case rejected
        case done
        case pending(Task<Bool, Never>)
    }

    /// 选择连接目标并（重新）开始连接，不持久化偏好。相同目标且已在运行时是空操作。
    /// 离开本机托管的旧端口 / 模式时会先停掉旧进程，因此可能异步完成；需要结果请用 `switchTarget`。
    func select(mode: CoreMode, port: Int) {
        _ = beginSwitch(mode: mode, port: port)
    }

    /// 切换连接目标。返回 `true` 表示目标已切换（含空操作）；返回 `false` 表示被拒绝或旧的托管核心没能停掉，
    /// 此时模式与端口保持不变并恢复原连接，调用方不应写入偏好。
    @discardableResult
    func switchTarget(mode: CoreMode, port: Int) async -> Bool {
        switch beginSwitch(mode: mode, port: port) {
        case .rejected: return false
        case .done: return true
        case .pending(let task): return await task.value
        }
    }

    private func beginSwitch(mode: CoreMode, port: Int) -> SwitchStart {
        guard CorePort.isValid(port), !controlInFlight else { return .rejected }
        if runner != nil, self.mode == mode, self.port == port { return .done }
        guard let old = controllerToRetire(forMode: mode, port: port) else {
            commitTarget(mode: mode, port: port)
            return .done
        }
        cancelLoop()
        controlInFlight = true
        busy = true
        message = "正在停止本机托管的旧核心…"
        let gen = generation
        return .pending(Task { [weak self] in
            guard let self else { return false }
            return await self.retire(old, thenSwitchTo: mode, port: port, generation: gen)
        })
    }

    /// 目标改变且当前是本机托管时，返回绑定当前端口的控制器；否则无需停任何进程。
    private func controllerToRetire(forMode mode: CoreMode, port: Int) -> CoreProcessControlling? {
        guard self.mode == .local, let current = self.port, self.mode != mode || current != port else { return nil }
        return hostedController(port: current)
    }

    private func retire(_ old: CoreProcessControlling, thenSwitchTo mode: CoreMode, port: Int,
                        generation gen: Int) async -> Bool {
        do {
            try await old.stop()
        } catch {
            guard gen == generation else { return false }
            let reason = Self.describe(error)
            Log.shared.log("core session: switch aborted, stop failed — \(reason)")
            controlInFlight = false
            busy = false
            notice = "未切换，旧核心没能停止：\(reason)"
            message = notice ?? ""
            startLoop(userInitiated: false, preamble: nil)
            return false
        }
        guard gen == generation else { return false }
        controlInFlight = false
        controller = nil
        controllerPort = nil
        commitTarget(mode: mode, port: port)
        return true
    }

    private func commitTarget(mode: CoreMode, port: Int) {
        let previousMode = self.mode
        let targetChanged = previousMode != mode || self.port != port
        cancelLoop()
        dropConnection(reason: "已切换连接目标")
        if previousMode == .local, mode != .local { controller?.detach() }
        if targetChanged { resetObservations() }
        self.mode = mode
        self.port = port
        transport.invalidate()
        startLoop(userInitiated: true, preamble: nil)
    }

    /// 重新连接（`connect` 模式只重连；`local` 模式会在需要时重新拉起核心）。
    func retry() {
        guard mode != nil, port != nil, !controlInFlight else { return }
        cancelLoop()
        dropConnection(reason: "正在重新连接")
        startLoop(userInitiated: true, preamble: nil)
    }

    /// 重启本机核心。仅 `local`。
    func restart() {
        guard let controller = localController() else { return }
        runControl(resume: true) { try await controller.restart(); return nil }
    }

    /// 更新本机核心。仅 `local`。
    func update() {
        guard let controller = localController() else { return }
        runControl(resume: true) { try await controller.update() }
    }

    /// 停止本机核心并保持停止（不自动重连）；`retry()` 可再次启动。仅 `local`。
    func stop() {
        guard let controller = localController() else { return }
        runControl(resume: false) { try await controller.stop(); return nil }
    }

    /// 前端退出：停止会话与监控，核心继续运行（不调用 `stop`）。
    func shutdown() {
        cancelLoop()
        controlInFlight = false
        dropConnection(reason: "前端已断开")
        if mode == .local { controller?.detach() }
        transport.invalidate()
        busy = false
        state = .idle
    }

    // MARK: 控制动作

    private func localController() -> CoreProcessControlling? {
        guard mode == .local, let port, !controlInFlight else { return nil }
        guard let controller = hostedController(port: port) else {
            message = "本机核心管理器未就绪，无法执行该操作"
            return nil
        }
        return controller
    }

    /// 绑定 `port` 的控制器；已有的控制器只在端口一致时复用，否则按该端口重新创建。
    private func hostedController(port: Int) -> CoreProcessControlling? {
        if let controller, controllerPort == port { return controller }
        guard let created = controllerFactory?(port) else { return nil }
        let stale = controller
        controller = created
        controllerPort = port
        if let stale, stale !== created { stale.detach() }
        return created
    }

    private func runControl(resume: Bool, _ operation: @escaping @MainActor () async throws -> String?) {
        cancelLoop()
        controlInFlight = true
        busy = true
        let gen = generation
        runner = Task { [weak self] in
            guard let self else { return }
            if resume {
                await self.runLoop(generation: gen, userInitiated: true, preamble: operation)
            } else {
                await self.runStop(generation: gen, operation)
            }
        }
    }

    private func runStop(generation gen: Int, _ operation: @MainActor () async throws -> String?) async {
        do {
            _ = try await operation()
            controlInFlight = false
            guard isCurrent(gen) else { return }
            let wasConnected = connected
            connected = false
            busy = false
            health = nil
            activeCount = 0
            transport.invalidate()
            state = .idle
            message = "核心已停止"
            runner = nil
            if wasConnected { emit(.disconnected("核心已停止")) }
        } catch {
            controlInFlight = false
            guard isCurrent(gen), !(error is CancellationError) else { return }
            let reason = Self.describe(error)
            Log.shared.log("core session: stop failed — \(reason)")
            // 核心是否还在运行未知：恢复监视 / 重连，并把失败原因留给界面。
            busy = false
            notice = "停止核心失败：\(reason)"
            message = notice ?? ""
            startLoop(userInitiated: false, preamble: nil)
        }
    }

    // MARK: 连接循环

    private func isCurrent(_ gen: Int) -> Bool { gen == generation && !Task.isCancelled }

    private func cancelLoop() {
        generation += 1
        runner?.cancel()
        runner = nil
    }

    private func startLoop(userInitiated: Bool, preamble: (@MainActor () async throws -> String?)?) {
        generation += 1
        let gen = generation
        runner = Task { [weak self] in
            await self?.runLoop(generation: gen, userInitiated: userInitiated, preamble: preamble)
        }
    }

    private func runLoop(generation gen: Int, userInitiated: Bool,
                         preamble: (@MainActor () async throws -> String?)?) async {
        guard let mode, let port else { return }
        var failures = 0
        var showBusy = userInitiated
        var pendingPreamble = preamble
        while isCurrent(gen) {
            beginAttempt(failures + 1, busy: showBusy)
            let failure: Error
            do {
                if let preamble = pendingPreamble {
                    pendingPreamble = nil
                    do { notice = try await preamble() } catch { controlInFlight = false; throw error }
                    controlInFlight = false
                }
                let observed = try await establish(mode: mode, port: port, generation: gen)
                guard isCurrent(gen) else { return }
                markConnected(observed)
                failures = 0
                showBusy = false
                try await serve(generation: gen, port: port)
                throw CoreSessionError.eventStreamEnded
            } catch {
                if error is CancellationError || !isCurrent(gen) { return }
                failure = error
            }
            failures += 1
            let delay = backoff(failures: failures)
            markFailure(failure, retryIn: delay)
            showBusy = false
            do { try await sleeper(delay) } catch { return }
        }
    }

    /// 指数退避：`base × factor^(n-1)`，封顶，带 ±jitter。
    func backoff(failures: Int) -> TimeInterval {
        let exponent = Double(max(0, failures - 1))
        let raw = min(configuration.reconnectCap, configuration.reconnectBase * pow(configuration.reconnectFactor, exponent))
        let spread = configuration.jitterFraction * (2 * min(1, max(0, random())) - 1)
        return min(configuration.reconnectCap, max(0, raw * (1 + spread)))
    }

    private func beginAttempt(_ attempt: Int, busy showBusy: Bool) {
        state = .connecting(attempt: attempt)
        if showBusy { busy = true }
        if !connected {
            message = mode == .local ? "正在启动并连接本机核心…" : "正在连接核心…"
        }
    }

    // MARK: 建立连接

    private func establish(mode: CoreMode, port: Int, generation gen: Int) async throws -> CoreHealth {
        if mode == .local, let controller = hostedController(port: port) {
            try await controller.ensureRunning()
        }
        guard isCurrent(gen) else { throw CancellationError() }

        let credential = try await credentials.sessionCredential(for: mode, port: port, transport: transport)
        guard isCurrent(gen) else { throw CancellationError() }
        try transport.configure(port: port, credential: credential, serverID: credential.serverID)

        let health = try CoreHealth(data: try await transport.request(CoreAPI.healthPath, method: "GET", body: nil))
        guard isCurrent(gen) else { throw CancellationError() }
        let info = try await fetchVersion()
        guard isCurrent(gen) else { throw CancellationError() }
        versionInfo = info
        let merged = health.merged(with: info)
        record(merged)
        try validate(merged, expectedPort: port)
        return merged
    }

    /// `/version` 不存在（404）时容忍——health 已带版本信息的核心不需要它；其它失败照常抛出。
    private func fetchVersion() async throws -> CoreVersionInfo? {
        do {
            return try CoreVersionInfo(data: try await transport.request(CoreAPI.versionPath, method: "GET", body: nil))
        } catch let error as CoreTransportError {
            if case .http(404, _) = error { return nil }
            throw error
        }
    }

    private func validate(_ health: CoreHealth, expectedPort: Int) throws {
        guard health.isHealthy else { throw CoreSessionError.unhealthy(health.status) }
        if let reported = health.port, reported != expectedPort {
            throw CoreSessionError.portMismatch(expected: expectedPort, reported: reported)
        }
        let compatibility = CoreAPICompatibility.evaluate(
            apiVersion: health.apiVersion, minClientAPIVersion: health.minClientAPIVersion,
            client: configuration.clientAPIVersion, minimumCore: configuration.minimumCoreAPIVersion)
        if self.compatibility != compatibility { self.compatibility = compatibility }
        guard compatibility.isUsable(allowUnreported: !configuration.requireAPIVersion) else {
            throw CoreSessionError.incompatible(compatibility)
        }
    }

    /// 记录观察到的核心信息（只在值变化时发布，避免心跳让界面每次都刷新）。
    private func record(_ health: CoreHealth) {
        if !health.version.isEmpty, version != health.version { version = health.version }
        if activeCount != health.activeRequests { activeCount = health.activeRequests }
        if self.health != health { self.health = health }
    }

    private func markConnected(_ health: CoreHealth) {
        connected = true
        credentialsMissing = false
        busy = false
        state = .connected
        message = notice ?? ""
        notice = nil
        connectionEpoch += 1
        emit(.connected(health))
    }

    private func markFailure(_ error: Error, retryIn delay: TimeInterval) {
        var reason = Self.describe(error)
        if mode == .local, let port, hostedController(port: port) == nil {
            reason += "（本机核心管理器未就绪，不会自动启动核心）"
        }
        credentialsMissing = Self.isMissingCredential(error)
        let wasConnected = connected
        connected = false
        busy = false
        state = .disconnected(reason: reason, retryIn: delay)
        let seconds = max(1, Int(delay.rounded(.up)))
        message = "\(wasConnected ? "连接已断开" : "无法连接核心")：\(reason)；约 \(seconds) 秒后自动重连"
        Log.shared.log("core session: \(wasConnected ? "disconnected" : "connect failed") — \(reason)")
        if wasConnected { emit(.disconnected(reason)) }
    }

    // MARK: 已连接期间

    /// SSE 与 health 心跳并行运行；任何一个结束 / 失败都视为断线。
    private func serve(generation gen: Int, port: Int) async throws {
        let transport = self.transport
        let interval = configuration.healthInterval
        let tolerance = max(1, configuration.healthFailureTolerance)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                for try await (frame, data) in transport.frames {
                    guard let self else { return }
                    switch frame {
                    case .event(let event):
                        await self.deliver(event, generation: gen)
                    case .live(let snapshot):
                        // 旧接口的订阅者可能需要未知字段，直接在后台解析原始帧，不做重编码。
                        if await self.hasRawObservers {
                            let raw = try JSONDecoder().decode(CoreEvent.self, from: data)
                            await self.deliverLive(snapshot, raw: raw, generation: gen)
                        } else {
                            await self.deliverLive(snapshot, raw: nil, generation: gen)
                        }
                    }
                }
            }
            group.addTask { [weak self] in
                var failures = 0
                while true {
                    try await Task.sleep(nanoseconds: UInt64(max(0.001, interval) * 1_000_000_000))
                    guard let self else { return }
                    do {
                        try await self.refreshHealth(generation: gen, port: port)
                        failures = 0
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        failures += 1
                        if failures >= tolerance { throw error }
                    }
                }
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    private func deliver(_ event: CoreEvent, generation gen: Int) {
        guard isCurrent(gen), connected else { return }
        emit(.event(event))
    }

    private var hasRawObservers: Bool { observers.contains { $0.live == nil } }

    private func deliverLive(_ snapshot: CoreLiveSnapshot, raw: CoreEvent?, generation gen: Int) {
        guard isCurrent(gen), connected else { return }
        for observer in observers {
            if let live = observer.live { live(snapshot) }
            else if let raw { observer.handler(.event(raw)) }
        }
    }

    private func refreshHealth(generation gen: Int, port: Int) async throws {
        let fresh = try CoreHealth(data: try await transport.request(CoreAPI.healthPath, method: "GET", body: nil))
        guard isCurrent(gen) else { throw CancellationError() }
        if !fresh.version.isEmpty, fresh.version != version {
            // 版本变了（核心被替换 / 升级）：重新取 /version。
            let info = try await fetchVersion()
            guard isCurrent(gen) else { throw CancellationError() }
            versionInfo = info
        }
        let merged = fresh.merged(with: versionInfo)
        record(merged)
        try validate(merged, expectedPort: port)
    }

    // MARK: 状态收尾

    /// 从已连接变为未连接时的统一出口（切换 / 重试）；未连接则什么也不发。
    private func dropConnection(reason: String) {
        guard connected else { return }
        connected = false
        state = .idle
        emit(.disconnected(reason))
    }

    private func resetObservations() {
        version = ""
        activeCount = 0
        health = nil
        compatibility = nil
        versionInfo = nil
        credentialsMissing = false
        message = ""
    }

    nonisolated static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let text = localized.errorDescription { return text }
        return "未知错误（\(type(of: error))）"
    }

    private static func isMissingCredential(_ error: Error) -> Bool {
        guard let error = error as? CoreCredentialError, case .missing = error else { return false }
        return true
    }
}
