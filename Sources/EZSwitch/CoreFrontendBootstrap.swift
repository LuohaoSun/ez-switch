import Foundation

// 前端启动桥：把 `CoreSession` / `CoreTransport` 与配置镜像、实时快照接起来。
// 偏好未确认模式时不自动连接，交给首次引导页；`connect` 模式永不创建控制器、永不启动核心。

/// 前端配置镜像的接收端（`ConfigStore` 的前端镜像模式）。
@MainActor
protocol CoreConfigMirroring: AnyObject {
    /// 核心的配置快照 JSON，`port` 为核心实际端口；乱序 / 过期由接收端按 revision 去重。
    func coreSessionDidReceiveConfigSnapshot(_ json: Data, port: Int)
    /// 核心连接断开：接收端应拒绝写入，直到下一次快照。
    func coreSessionDidDisconnect()
}

// MARK: - 事件路由

/// SSE 事件 → 具体快照。事件外层若是 `{"type": …, "data"|"snapshot"|"payload": {…}}` 会先解一层。
/// 核心 HTTP 层尚未固定事件信封；这里按载荷形状识别，信封一旦敲定再收紧。
enum CoreEventRouting {
    enum Route {
        case live(CoreLiveSnapshot)
        /// 配置快照 JSON（`{config, revision, activeRouteIDs}`）。
        case config(Data)
        case unknown
    }

    static func classify(_ event: CoreEvent) -> Route {
        let payload = unwrap(event)
        if payload["coreID"] != nil, payload["sequence"] != nil, payload["activity"] != nil,
           let snapshot = try? payload.decoded(CoreLiveSnapshot.self, using: CoreLiveSnapshot.makeDecoder()) {
            return .live(snapshot)
        }
        if payload["config"]?.objectValue != nil, payload["revision"] != nil, let data = try? payload.jsonData() {
            return .config(data)
        }
        return .unknown
    }

    private static func unwrap(_ event: CoreEvent) -> CoreEvent {
        for key in ["data", "snapshot", "payload"] {
            if let nested = event[key]?.objectValue { return nested }
        }
        return event
    }
}

// MARK: - Supervisor 适配

/// 把 `CoreSupervisor` 适配成会话的进程控制缝。只在 `local` 模式由会话惰性创建。
@MainActor
final class CoreSupervisorController: CoreProcessControlling {
    let supervisor: CoreSupervisor
    /// `update()` 使用的核心来源（默认 App 内置核心）。
    var updateSource: CoreInstallSource

    init(supervisor: CoreSupervisor, updateSource: CoreInstallSource = .bundled) {
        self.supervisor = supervisor
        self.updateSource = updateSource
    }

    func ensureRunning() async throws { _ = try await supervisor.ensureRunning() }
    func restart() async throws { _ = try await supervisor.restart() }
    func stop() async throws { try await supervisor.stop() }
    func detach() { supervisor.detach() }

    func update() async throws -> String {
        switch try await supervisor.updateCore(from: updateSource) {
        case .unchanged(let version):
            return "核心已是最新版本（\(version)）"
        case .updated(_, let to):
            return "核心已更新到 \(to)"
        case .rolledBack(let attempted, let restored, let reason):
            return "更新到 \(attempted) 失败，已回退到 \(restored)：\(reason)"
        }
    }
}

enum CoreFrontendSupervision {
    /// 随 App 内置的核心受代码完整性与 SHA-256 校验；开发环境也可使用临时核心。
    static var defaultSigningPolicy: CoreSigningPolicy {
        #if DEBUG
        return .developmentUnsignedBundled
        #else
        return .bundledOnly
        #endif
    }

    /// 管理器所需的健康检查 / 停机请求，走与前端相同的签名协议。
    ///
    /// 两者都只认「health 报告的版本与 pid 就是被管理的那个进程」；停机请求在确认之前不会发出，
    /// 因此端口上换成别的进程（别的实例 / 别的账户）时不会被误停，管理器之后只对已校验的 pid 发信号。
    /// 凭据每次调用都重新读取：核心首次启动前还没有 `local-credential.json`，此时检查返回 false。
    static func makeHooks(credentials: CoreCredentialProviding,
                          port: @escaping @Sendable () async -> Int,
                          httpClient: CoreHTTPClient = URLSessionCoreHTTPClient()) -> CoreSupervisorHooks {
        let makeTransport: @Sendable () async throws -> CoreTransport = {
            let port = await port()
            let credential = try credentials.credential(for: .local, port: port)
            return CoreTransport(port: port, credential: credential, serverID: credential.serverID,
                                 httpClient: httpClient)
        }
        let isManaged: @Sendable (CoreProcessContext) async -> Bool = { context in
            guard let transport = try? await makeTransport(),
                  let data = try? await transport.request(CoreAPI.healthPath, method: "GET", body: nil),
                  let health = try? CoreHealth(data: data), health.isHealthy,
                  let reported = CoreVersion(health.version), reported == context.version else { return false }
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            return object?["pid"] as? Int32 == context.pid
        }
        return CoreSupervisorHooks(
            healthCheck: isManaged,
            requestShutdown: { context in
                guard await isManaged(context) else { return }
                _ = try await makeTransport().request(CoreAPI.shutdownPath, method: "POST", body: nil)
            })
    }
}

// MARK: - 连接句柄

/// `bootstrap` 的结果：持有会话订阅，把核心数据送进既有镜像。
@MainActor
final class CoreFrontendConnection {
    let session: CoreSession
    private let mirror: CoreConfigMirroring?
    private var token: UUID?
    private var pull: Task<Void, Never>?

    init(session: CoreSession, mirror: CoreConfigMirroring?) {
        self.session = session
        self.mirror = mirror
    }

    func start() {
        guard token == nil else { return }
        token = session.addObserver(live: { [weak self] snapshot in
            guard self != nil else { return }
            CoreLive.accept(snapshot)
        }) { [weak self] event in self?.handle(event) }
    }

    /// 取消订阅并关闭会话（核心继续运行，不会被停止）。用于应用退出。
    func shutdown() {
        stopObserving()
        session.shutdown()
    }

    func stopObserving() {
        if let token { session.removeObserver(token) }
        token = nil
        pull?.cancel()
        pull = nil
    }

    private func handle(_ event: CoreSessionEvent) {
        switch event {
        case .connected:
            pullInitialConfig(epoch: session.connectionEpoch)
        case .event(let event):
            switch CoreEventRouting.classify(event) {
            case .live(let snapshot):
                CoreLive.accept(snapshot)
            case .config(let json):
                if let port = session.port { mirror?.coreSessionDidReceiveConfigSnapshot(json, port: port) }
            case .unknown:
                break
            }
        case .disconnected:
            pull?.cancel()
            pull = nil
            mirror?.coreSessionDidDisconnect()
            // 实时镜像不再可信：清空并通知观察者刷新。
            CoreLiveMirror.shared.reset()
            NotificationCenter.default.post(name: CoreLive.mirrorDidChangeNotification, object: CoreLiveMirror.shared)
        }
    }

    /// 连上后主动拉一次配置快照，不依赖核心在 SSE 开头推送；过期连接的结果丢弃。
    private func pullInitialConfig(epoch: Int) {
        guard let mirror else { return }
        pull?.cancel()
        let session = self.session
        pull = Task { [weak self] in
            do {
                let json = try await session.transport.request(CoreAPI.configPath, method: "GET", body: nil)
                guard !Task.isCancelled, session.connected, session.connectionEpoch == epoch,
                      let port = session.port else { return }
                mirror.coreSessionDidReceiveConfigSnapshot(json, port: port)
            } catch is CancellationError {
                return
            } catch {
                Log.shared.log("core frontend: initial config fetch failed — \(CoreSession.describe(error))")
            }
            self?.pull = nil
        }
    }
}

// MARK: - 入口

@MainActor
enum CoreFrontendBootstrap {
    /// 最近一次 `bootstrap` 的结果（强引用，保证订阅存活）。
    private(set) static var current: CoreFrontendConnection?

    /// 把前端会话接起来。可重复调用：新的调用会先拆掉上一次的订阅。
    /// `processController` 为 nil 时用默认的 `CoreSupervisor`，每次换端口都会按新端口重建；`connect` 模式永不调用。
    @discardableResult
    static func bootstrap(
        preferences: CorePreferences? = nil,
        session: CoreSession? = nil,
        credentials: CoreCredentialProviding = CoreUserCredentialStore(),
        configMirror: CoreConfigMirroring? = nil,
        processController: (@MainActor () -> CoreProcessControlling?)? = nil,
        autostart: Bool = true
    ) -> CoreFrontendConnection {
        let preferences = preferences ?? CorePreferences.shared
        let session = session ?? CoreSession.shared
        current?.stopObserving()

        session.installProcessController { (port: Int) -> CoreProcessControlling? in
            if let processController { return processController() }
            return makeDefaultController(session: session, preferences: preferences,
                                         credentials: credentials, port: port)
        }

        let connection = CoreFrontendConnection(session: session, mirror: configMirror)
        connection.start()
        current = connection

        if autostart, preferences.hasChosenMode {
            session.select(mode: preferences.mode, port: preferences.port)
        }
        return connection
    }

    /// 控制器的健康检查、停机请求与启动环境都固定在创建时的端口，之后会话改端口也不会改变它们。
    static func makeDefaultController(
        session: CoreSession,
        preferences: CorePreferences,
        credentials: CoreCredentialProviding,
        port: Int? = nil,
        signingPolicy: CoreSigningPolicy = CoreFrontendSupervision.defaultSigningPolicy
    ) -> CoreProcessControlling {
        let port = port ?? session.port ?? preferences.port
        let hooks = CoreFrontendSupervision.makeHooks(credentials: credentials, port: { port })
        var configuration = CoreSupervisorConfiguration.standard(signingPolicy: signingPolicy)
        configuration.launchEnvironment["EZSWITCH_PORT"] = String(port)
        let supervisor = CoreSupervisor(configuration: configuration, hooks: hooks)
        return CoreSupervisorController(supervisor: supervisor)
    }
}
