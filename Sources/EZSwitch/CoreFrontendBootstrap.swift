import Foundation

// EZ Switch 2.0 前端启动桥：把 `CoreSession` / `CoreTransport` 与各既有部件接起来，不改任何既有入口。
//
// 调用方（以后由 RouterApp 之类的入口决定何时调用；本文件不自启动）：
//
//     CoreFrontendBootstrap.bootstrap(configMirror: ConfigStore.shared)   // ConfigStore 需实现 CoreConfigMirroring
//
// 接线：
// - `CoreSession.shared` 与 `CoreTransport.shared`：同一个传输 / 同一个 `CoreAuthManager`；
//   `ConfigStore(remote: CoreTransport.shared)`、`UsageStore(remote:)`、`CoreCLI.attach(transport:)` 直接复用它。
// - 核心推送的实时快照（活动 / 吞吐）→ `CoreLive.accept`；配置快照 → `CoreConfigMirroring`。
// - `local` 模式下才会（惰性）创建 `CoreSupervisor`；`connect` 模式永不创建、永不启动核心。
// - 偏好未确认模式（`hasChosenMode == false`）时不自动连接，交给首次引导页（`CoreWaitingView`）。
//
// `ConfigStore` 一侧的胶水（ez2-mirror 工作树合入后，在合并处加一个小扩展；这里无法编译因为
// 本工作树的 `ConfigStore` 还没有镜像 API）：
//
//     extension ConfigStore: CoreConfigMirroring {
//         func coreSessionDidReceiveConfigSnapshot(_ json: Data, port: Int) {
//             guard let snapshot = try? JSONDecoder().decode(CoreConfigSnapshot.self, from: json) else { return }
//             acceptCoreSnapshot(snapshot, port: port)
//         }
//         func coreSessionDidDisconnect() { disconnectCore() }
//     }
//     extension CoreTransportError: CoreRequestFailure {}   // statusCode / responseBody 已同名同型

/// 前端配置镜像的接收端。`ConfigStore`（前端镜像模式）实现它。
@MainActor
protocol CoreConfigMirroring: AnyObject {
    /// 核心的配置快照 JSON（`{config, revision, activeRouteIDs}`），`port` 为核心实际端口。
    /// 首次连接（`GET /api/v1/config`）与每条 SSE 配置事件都会调用；乱序 / 过期由接收端按 revision 去重。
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
    /// Release 只接受与宿主同 Team 的签名；仅 DEBUG 构建放行随 App 内置的未签名核心。
    static var defaultSigningPolicy: CoreSigningPolicy {
        #if DEBUG
        return .developmentUnsignedBundled
        #else
        return .bundledOnly
        #endif
    }

    /// 管理器所需的健康检查 / 停机请求，走与前端相同的签名协议。
    ///
    /// - 健康检查：已认证的 `GET /api/v1/health` 必须就绪，且报告的版本与被管理进程一致（确认回应的是那个实例）。
    /// - 停机：`POST /api/v1/shutdown`（失败会被管理器忽略，之后只等待已校验的 pid 退出）。
    /// - 凭据每次调用都重新读取：核心首次启动前还没有 `local-credential.json`，此时检查返回 false。
    static func makeHooks(credentials: CoreCredentialProviding,
                          port: @escaping @Sendable () async -> Int,
                          httpClient: CoreHTTPClient = URLSessionCoreHTTPClient()) -> CoreSupervisorHooks {
        let makeTransport: @Sendable () async throws -> CoreTransport = {
            let port = await port()
            let credential = try credentials.credential(for: .local, port: port)
            return CoreTransport(port: port, credential: credential, serverID: credential.serverID,
                                 httpClient: httpClient)
        }
        return CoreSupervisorHooks(
            healthCheck: { context in
                guard let transport = try? await makeTransport(),
                      let data = try? await transport.request(CoreAPI.healthPath, method: "GET", body: nil),
                      let health = try? CoreHealth(data: data), health.isHealthy,
                      let reported = CoreVersion(health.version), reported == context.version else { return false }
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                return object?["pid"] as? Int32 == context.pid
            },
            requestShutdown: { _ in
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
        token = session.addObserver { [weak self] event in self?.handle(event) }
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
    ///
    /// - Parameters:
    ///   - preferences / session: 默认 `.shared`。
    ///   - credentials: 供应给 Supervisor 健康检查的凭据来源（会话自己的凭据来源在 `CoreSession.init`）。
    ///   - configMirror: 前端配置镜像（以后传 `ConfigStore.shared`；nil 则不同步配置）。
    ///   - processController: 本机核心管理器工厂；nil 用默认的 `CoreSupervisor`。`connect` 模式永不调用。
    ///   - autostart: 偏好已确认过模式时是否立刻连接。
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

        session.installProcessController(processController ?? {
            makeDefaultController(session: session, preferences: preferences, credentials: credentials)
        })

        let connection = CoreFrontendConnection(session: session, mirror: configMirror)
        connection.start()
        current = connection

        if autostart, preferences.hasChosenMode {
            session.select(mode: preferences.mode, port: preferences.port)
        }
        return connection
    }

    static func makeDefaultController(
        session: CoreSession,
        preferences: CorePreferences,
        credentials: CoreCredentialProviding,
        signingPolicy: CoreSigningPolicy = CoreFrontendSupervision.defaultSigningPolicy
    ) -> CoreProcessControlling {
        let hooks = CoreFrontendSupervision.makeHooks(
            credentials: credentials,
            port: { await MainActor.run { session.port ?? preferences.port } })
        var configuration = CoreSupervisorConfiguration.standard(signingPolicy: signingPolicy)
        configuration.launchEnvironment["EZSWITCH_PORT"] = String(session.port ?? preferences.port)
        let supervisor = CoreSupervisor(configuration: configuration, hooks: hooks)
        return CoreSupervisorController(supervisor: supervisor)
    }
}
