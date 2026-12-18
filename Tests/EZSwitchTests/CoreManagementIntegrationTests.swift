import Foundation
import Testing
@testable import EZSwitch

// 核心管理面 ↔ 前端会话的隔离集成测试。
//
// 被测链路：真实 `CoreManagement`（含真实 `CoreAuthService`、`ConfigStore`）← fake HTTP client →
// `CoreTransport` / `CoreSession`。
//
// 隔离边界（任何一条被破坏，夹具都会直接抛错而不是继续）：
// - 核心的 `ConfigStore`、CoreAuth 私有目录、各客户端的私有目录都在每个用例独占的 0700 临时目录里，
//   用例结束即删除；绝不读写 `~/Library/Application Support/EZSwitch`。
// - 唯一的真实监听口是 `ConfigStore.startServer` 绑定的 `127.0.0.1:0`（系统分配的临时端口），用来给
//   `/health` 提供真实的 `runningPort`；配置文件里的端口固定为 0。若环境里设置了 `EZSWITCH_PORT` /
//   `MODELROUTER_PORT`（会覆盖监听端口），夹具在启动任何服务之前就拒绝运行。永不使用 8788。
// - 会话与传输走 `CoreMgmtBridge`：进程内 `CoreHTTPClient` 替身，直接调用 `CoreManagement.handle`，
//   不开 socket；任何发往其它主机 / 端口的请求都会被拒绝并记入 `strayCalls`。
//   只有一个用例（`portZeroServerAnswersSignedHandshakeOverLoopback`）用真实 URLSession 访问该临时端口。
// - 本机托管的进程控制器全部是 `SpyProcessController` 替身：不会启动、停止、更新任何真实核心。

// MARK: - 夹具

enum CoreMgmtHarnessError: Error, CustomStringConvertible {
    case portOverrideInEnvironment(String)
    case configPortNotZero(Int)
    case serverNotOnEphemeralPort(Int?)

    var description: String {
        switch self {
        case .portOverrideInEnvironment(let key): return "环境变量 \(key) 会覆盖监听端口，拒绝启动测试服务"
        case .configPortNotZero(let port): return "测试配置端口应为 0，实际 \(port)"
        case .serverNotOnEphemeralPort(let port): return "测试服务没有绑定到系统分配的临时端口：\(String(describing: port))"
        }
    }
}

/// 一个独立的“核心”：真实 `CoreManagement` + `CoreAuthService` + `ConfigStore`，监听 `127.0.0.1:0`。
@MainActor
final class CoreMgmtHarness {
    let root: URL
    let configURL: URL
    /// 核心自己的 CoreAuth 私有目录（`local-credential.json` / `paired-devices.json`）。
    let authDirectory: URL
    let store: ConfigStore
    let auth: CoreAuthService
    let management: CoreManagement
    /// 系统分配的临时端口（`runningPort`），不是 8788。
    let port: Int
    /// `/api/v1/shutdown` 回调的触发记录；任何用例结束时都必须为空。
    let shutdownRequests: Recorder<String>

    init(catalogs: ProviderCatalogAPI? = nil) throws {
        let environment = ProcessInfo.processInfo.environment
        for key in ["EZSWITCH_PORT", "MODELROUTER_PORT"] where environment[key] != nil {
            throw CoreMgmtHarnessError.portOverrideInEnvironment(key)
        }
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("ezs-core-mgmt-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        do {
            let coreDirectory = root.appendingPathComponent("core", isDirectory: true)
            try fileManager.createDirectory(at: coreDirectory, withIntermediateDirectories: true)
            let configURL = coreDirectory.appendingPathComponent("config.json")
            var seed = AppConfig()
            seed.port = 0
            try JSONEncoder().encode(seed).write(to: configURL)

            let store = ConfigStore(configURL: configURL)
            guard store.config.port == 0 else { throw CoreMgmtHarnessError.configPortNotZero(store.config.port) }

            let authDirectory = coreDirectory.appendingPathComponent("auth", isDirectory: true)
            let auth = try CoreAuthService(directory: authDirectory)
            let shutdownRequests = Recorder<String>()
            let management = CoreManagement(store: store, auth: auth, catalogs: catalogs) { shutdownRequests.append("shutdown") }

            store.startServer(management: { await management.handle($0) })
            guard store.serverError == nil, let bound = store.runningPort,
                  bound > 0, bound != CorePort.defaultValue else {
                throw CoreMgmtHarnessError.serverNotOnEphemeralPort(store.runningPort)
            }

            self.root = root
            self.configURL = configURL
            self.authDirectory = authDirectory
            self.store = store
            self.auth = auth
            self.management = management
            self.port = bound
            self.shutdownRequests = shutdownRequests
        } catch {
            try? fileManager.removeItem(at: root)
            throw error
        }
    }

    /// 删除临时目录。`ConfigStore` 没有公开的停服入口，临时端口上的监听器会留到测试进程退出（空闲、无外部可达）。
    func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    var localCredential: CoreAuthCredential { auth.localCredential }

    /// 另一个“账户”的私有目录（尚不存在）。
    func clientDirectory(_ name: String) -> URL {
        root.appendingPathComponent("client-\(name)/auth", isDirectory: true)
    }

    func makeBridge() -> CoreMgmtBridge { CoreMgmtBridge(management: management, allowedPort: port) }

}

/// 进程内 fake HTTP client：把已签名请求原样交给 `CoreManagement.handle`，把响应还原成 URLSession 语义。
/// 可注入：核心不可达（同时切断全部 SSE）、SSE 响应证明缺失 / 伪造。
final class CoreMgmtBridge: CoreHTTPClient, @unchecked Sendable {
    struct Call: Sendable {
        let method: String
        let target: String
        let host: String?
        let port: Int?
        /// 请求带的 `X-EZS-Key`；首次连接请求为 nil。
        let keyID: String?
        var path: String { String(target.prefix(while: { $0 != "?" })) }
    }

    enum EventsProofFault: Sendable {
        case valid
        case missing
        case forged
    }

    private let management: CoreManagement
    private let allowedPort: Int
    private let lock = NSLock()
    private var recorded: [Call] = []
    private var reachable = true
    private var eventsProof = EventsProofFault.valid
    private var streams: [UUID: AsyncThrowingStream<Data, Error>.Continuation] = [:]

    init(management: CoreManagement, allowedPort: Int) {
        self.management = management
        self.allowedPort = allowedPort
    }

    // MARK: 观察 / 注入

    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return recorded }
    func calls(path: String) -> [Call] { calls.filter { $0.path == path } }
    /// 不是发往 `127.0.0.1:<测试端口>` 的请求（应恒为空）。
    var strayCalls: [Call] { calls.filter { $0.host != "127.0.0.1" || $0.port != allowedPort } }
    var openStreamCount: Int { lock.lock(); defer { lock.unlock() }; return streams.count }

    /// `false`：所有后续请求以“连接被拒绝”失败，并立即切断在途 SSE（模拟核心掉线）。
    func setReachable(_ value: Bool) {
        lock.lock()
        reachable = value
        lock.unlock()
        if !value { severStreams() }
    }

    func setEventsProof(_ fault: EventsProofFault) {
        lock.lock()
        eventsProof = fault
        lock.unlock()
    }

    func severStreams() {
        lock.lock()
        let active = Array(streams.values)
        streams.removeAll()
        lock.unlock()
        for continuation in active { continuation.finish(throwing: URLError(.networkConnectionLost)) }
    }

    // MARK: CoreHTTPClient

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try admit(request)
        switch await management.handle(try managementRequest(from: request)) {
        case .json(let status, let data):
            return (data, try response(for: request, status: status, headers: ["Content-Type": "application/json"]))
        case .signedJSON(let status, let data, let proof):
            var headers = proof
            headers["Content-Type"] = "application/json"
            return (data, try response(for: request, status: status, headers: headers))
        case .events, .signedEvents:
            throw URLError(.badServerResponse)
        }
    }

    func stream(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        try admit(request)
        switch await management.handle(try managementRequest(from: request)) {
        case .signedEvents(let events, let proof):
            var headers = tampered(proof)
            headers["Content-Type"] = "text/event-stream; charset=utf-8"
            return (try response(for: request, status: 200, headers: headers), frames(from: events))
        case .events(let events):
            return (try response(for: request, status: 200, headers: ["Content-Type": "text/event-stream"]),
                    frames(from: events))
        case .json(let status, let data):
            return (try response(for: request, status: status, headers: ["Content-Type": "application/json"]),
                    Self.single(data))
        case .signedJSON(let status, let data, let proof):
            var headers = proof
            headers["Content-Type"] = "application/json"
            return (try response(for: request, status: status, headers: headers), Self.single(data))
        }
    }

    // MARK: 内部

    private func admit(_ request: URLRequest) throws {
        let url = request.url
        let call = Call(method: request.httpMethod ?? "GET",
                        target: url.flatMap { CoreAuthWire.target(for: $0) } ?? "",
                        host: url?.host, port: url?.port,
                        keyID: request.value(forHTTPHeaderField: CoreAuthHeader.keyID))
        lock.lock()
        recorded.append(call)
        let up = reachable
        lock.unlock()
        guard call.host == "127.0.0.1", call.port == allowedPort, up else {
            throw URLError(.cannotConnectToHost)
        }
    }

    private func managementRequest(from request: URLRequest) throws -> ManagementRequest {
        guard let url = request.url, let target = CoreAuthWire.target(for: url) else { throw URLError(.badURL) }
        var headers: [String: String] = [:]
        for (name, value) in request.allHTTPHeaderFields ?? [:] { headers[name.lowercased()] = value }
        return ManagementRequest(method: request.httpMethod ?? "GET", path: target, headers: headers,
                                 body: request.httpBody ?? Data())
    }

    private func response(for request: URLRequest, status: Int, headers: [String: String]) throws -> HTTPURLResponse {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: headers) else { throw URLError(.badServerResponse) }
        return response
    }

    private func tampered(_ headers: [String: String]) -> [String: String] {
        lock.lock()
        let fault = eventsProof
        lock.unlock()
        var result = headers
        switch fault {
        case .valid: break
        case .missing: result[CoreAuthHeader.serverProof] = nil
        case .forged:
            result[CoreAuthHeader.serverProof] = CoreAuthEncoding.base64URL(Data(repeating: 0x42, count: 32))
        }
        return result
    }

    private static func single(_ data: Data) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(data)
            continuation.finish()
        }
    }

    /// 与真实传输层一致：每条事件载荷包装成 `data: <json>\n\n`。
    private func frames(from events: AsyncStream<Data>) -> AsyncThrowingStream<Data, Error> {
        let id = UUID()
        return AsyncThrowingStream<Data, Error> { continuation in
            let pump = Task {
                for await payload in events {
                    var frame = Data("data: ".utf8)
                    frame.append(payload)
                    frame.append(Data("\n\n".utf8))
                    continuation.yield(frame)
                }
                continuation.finish()
            }
            lock.lock()
            streams[id] = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                pump.cancel()
                self?.forget(id)
            }
        }
    }

    private func forget(_ id: UUID) {
        lock.lock()
        streams[id] = nil
        lock.unlock()
    }
}

/// 占住端口的假服务：对任何请求回同一个 200，且从不带服务端证明。
private struct CoreMgmtImpostor: CoreHTTPClient {
    let body: String

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        (Data(body.utf8), try reply(to: request))
    }

    func stream(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        let data = Data(body.utf8)
        return (try reply(to: request), AsyncThrowingStream { continuation in
            continuation.yield(data)
            continuation.finish()
        })
    }

    private func reply(to request: URLRequest) throws -> HTTPURLResponse {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else {
            throw URLError(.badServerResponse)
        }
        return response
    }
}

/// 会话事件的记录器（按到达顺序）。
@MainActor
private final class CoreMgmtSessionEvents {
    enum Entry: Equatable { case connected, event, disconnected }

    private(set) var timeline: [Entry] = []
    private(set) var connected: [CoreHealth] = []
    private(set) var events: [CoreEvent] = []
    private(set) var disconnectReasons: [String] = []
    private let session: CoreSession
    private var token: UUID?

    init(session: CoreSession) {
        self.session = session
        token = session.addObserver { [unowned self] event in self.record(event) }
    }

    func stop() {
        if let token { session.removeObserver(token) }
        token = nil
    }

    private func record(_ event: CoreSessionEvent) {
        switch event {
        case .connected(let health):
            connected.append(health)
            timeline.append(.connected)
        case .event(let event):
            events.append(event)
            timeline.append(.event)
        case .disconnected(let reason):
            disconnectReasons.append(reason)
            timeline.append(.disconnected)
        }
    }

    var configSnapshots: [CoreConfigSnapshot] {
        events.compactMap { event in
            guard case .config(let data) = CoreEventRouting.classify(event) else { return nil }
            return try? JSONDecoder().decode(CoreConfigSnapshot.self, from: data)
        }
    }

    var liveSnapshots: [CoreLiveSnapshot] {
        events.compactMap { event in
            guard case .live(let snapshot) = CoreEventRouting.classify(event) else { return nil }
            return snapshot
        }
    }

    var usageEventCount: Int { events.filter { $0["type"]?.stringValue == "usage" }.count }

    func fallbackRoutes() -> [String] {
        events.compactMap { $0["fallback"]?.objectValue?["route"]?.stringValue }
    }
}

private extension CoreSessionConfiguration {
    /// 心跳 50 ms、一次失败即判定断线、退避抖动关闭（delay 序列可精确断言）。
    static var mgmtFast: CoreSessionConfiguration {
        var configuration = CoreSessionConfiguration()
        configuration.healthInterval = 0.05
        configuration.healthFailureTolerance = 1
        configuration.jitterFraction = 0
        return configuration
    }
}

/// 一个前端：独立的 `CoreSession` + `CoreTransport`（走 fake client），控制器是替身。
@MainActor
private final class CoreMgmtClient {
    let bridge: CoreMgmtBridge
    let session: CoreSession
    let events: CoreMgmtSessionEvents
    /// 本机托管替身控制器；`connect` 模式下必须从未被创建 / 调用。
    let spy = SpyProcessController()
    /// 退避睡眠被请求的时长（每次失败一条；睡眠本身只等 20 ms）。
    let delays: Recorder<TimeInterval>
    private(set) var factoryCalls = 0

    init(bridge: CoreMgmtBridge, credentials: CoreCredentialProviding,
         configuration: CoreSessionConfiguration = .mgmtFast) {
        let delays = Recorder<TimeInterval>()
        let session = CoreSession(
            transport: CoreTransport(httpClient: bridge), credentials: credentials, configuration: configuration,
            sleep: { seconds in
                delays.append(seconds)
                try await Task.sleep(nanoseconds: 20_000_000)
            },
            random: { 0.5 })
        self.bridge = bridge
        self.delays = delays
        self.session = session
        self.events = CoreMgmtSessionEvents(session: session)
        session.installProcessController { [unowned self] in
            self.factoryCalls += 1
            return self.spy
        }
    }

    func close() {
        events.stop()
        session.shutdown()
    }
}

// MARK: - 辅助

/// 执行并返回抛出的错误（成功返回 nil）。
@MainActor
private func failure<T>(of operation: () async throws -> T) async -> Error? {
    do {
        _ = try await operation()
        return nil
    } catch {
        return error
    }
}

/// 经传输层（已签名）给核心新增一个供应商，返回核心确认的快照。
private func appendRemote(via transport: CoreTransport, name: String, apiKey: String) async throws -> CoreConfigSnapshot {
    let current = try JSONDecoder().decode(
        CoreConfigSnapshot.self, from: try await transport.request(CoreAPI.configPath, method: "GET", body: nil))
    var config = current.config
    // 编辑校验要求端口在 1–65535；仅写入临时配置文件，不会重绑已在监听的服务。
    config.port = 39001
    config.remotes.append(RemoteModel(
        id: UUID(), name: name, apiKey: apiKey, model: "probe-model", extraHeaders: [:],
        apiEndpoints: .all(baseURL: "https://probe.invalid/v1")))
    let edit = CoreConfigEdit(baseRevision: current.revision, config: config)
    let data = try await transport.request(CoreAPI.configPath, method: "PUT", body: try JSONEncoder().encode(edit))
    return try JSONDecoder().decode(CoreConfigSnapshot.self, from: data)
}

enum CoreMgmtCredentialMismatch: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// 另一个核心（不同 serverID / secret）的本机凭据。
    case otherCore
    /// serverID 与 keyID 都对，secret 不对。
    case wrongSecret
    /// serverID 对，但这个设备从未配对 / 已被撤销。
    case unpairedDevice

    var testDescription: String { rawValue }
}

enum CoreMgmtEventsProofFault: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case missing
    case forged

    var testDescription: String { rawValue }
    var bridgeFault: CoreMgmtBridge.EventsProofFault { self == .missing ? .missing : .forged }
}

// MARK: - 测试

@Suite("Core management integration", .serialized)
@MainActor
struct CoreManagementIntegrationTests {
    @Test func catalogOverLoopbackSharesInflightLookupWithoutExposingProviderSecrets() async throws {
        let calls = Recorder<Bool>()
        let catalogs = ProviderCatalogAPI { remote, _, _ in
            calls.append(remote.apiKey == "fixture-secret" && remote.extraHeaders["X-API-Key"] == "fixture-header")
            if remote.name.hasPrefix("Failure ·") {
                throw NSError(domain: "fixture-secret", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "fixture-header"])
            }
            try await Task.sleep(for: .milliseconds(250))
            return ["alpha", "beta"]
        }
        let core = try CoreMgmtHarness(catalogs: catalogs)
        defer { core.tearDown() }
        let transport = CoreTransport(port: core.port, credential: core.localCredential, serverID: core.auth.serverID)
        let health = try CoreHealth(data: try await transport.request(CoreAPI.healthPath, method: "GET", body: nil))
        #expect(health.supportsProviderCatalog)
        #expect(try !CoreHealth(data: Data(#"{"version":"3.0.0"}"#.utf8)).supportsProviderCatalog)
        for name in ["Sample", "Failure"] {
            #expect(core.store.addProvider(name: name, modelIDs: ["a", "b"], apiKey: "fixture-secret",
                                           extraHeaders: ["X-API-Key": "fixture-header"],
                                           apiEndpoints: .all(baseURL: "https://example.invalid/v1")) == nil)
        }
        let config = core.store.coreSnapshot().config
        let wire = Recorder<String>()
        let request: CoreConfigRequest = { path, method, body in
            wire.append(String(decoding: body ?? Data(), as: UTF8.self))
            let data = try await transport.request(path, method: method, body: body)
            wire.append(String(decoding: data, as: UTF8.self))
            return data
        }
        async let a = ProviderCatalogAPI.fetch(id: config.remotes[0].id, request: request)
        async let b = ProviderCatalogAPI.fetch(id: config.remotes[1].id, request: request)
        let results = try await [a, b]
        #expect(results == [["alpha", "beta"], ["alpha", "beta"]])
        #expect(calls.values == [true])
        #expect(!wire.values.joined().contains("fixture-"))
        for id in [UUID(), config.remotes[2].id] {
            do {
                _ = try await ProviderCatalogAPI.fetch(id: id, request: request)
                Issue.record("失效 ID 和上游失败不能返回空目录")
            } catch let error as CoreTransportError {
                #expect(error.statusCode >= 400)
                #expect(!String(decoding: error.responseBody ?? Data(), as: UTF8.self).contains("fixture-"))
            }
        }
        #expect(calls.values == [true, true])
        #expect(core.store.coreSnapshot().config == config)
    }


    @Test func duplicateProviderOverLoopbackKeepsOriginalRoutesAndRedactsResponse() async throws {
        let core = try CoreMgmtHarness()
        defer { core.tearDown() }
        let store = core.store
        store.setPort(core.port)
        let transport = CoreTransport(port: core.port, credential: core.localCredential, serverID: core.auth.serverID)
        #expect(store.addProvider(name: "Atlas", modelIDs: ["large", "mini"], apiKey: "fixture-secret",
                                  extraHeaders: ["X-API-Key": "fixture-header"], apiEndpoints: .all(baseURL: "https://example.org/v1"),
                                  homepage: "https://example.org") == nil)
        let original = try #require(store.groupedRemotes().first { $0.provider == "Atlas" })
        #expect(store.addFake(fakeModelID: "atlas-main", remoteID: original.remotes.first?.id))
        try store.createGroup(.provider, name: "Favorites")
        let groupID = try #require(store.groups(.provider).first?.id)
        try store.moveToGroup(.provider, member: "Atlas", id: groupID)
        let before = store.config
        let mirror = ConfigStore(remote: transport)
        mirror.acceptCoreSnapshot(store.coreSnapshot(), port: core.port)
        let copy = ProviderCopy(source: "Atlas", name: " Atlas 副本 ", baseRevision: mirror.coreRevision)
        let sync = try #require(mirror.coreSync)
        try await sync.copyProvider(copy)
        let copies = try #require(store.groupedRemotes().first { $0.provider == "Atlas 副本" })
        #expect(copies.remotes.count == 2)
        for (a, b) in zip(original.remotes, copies.remotes) {
            #expect(a.id != b.id)
            var expected = a
            expected.id = b.id
            expected.name = "Atlas 副本 · \(a.model)"
            #expect(expected == b)
        }
        #expect(store.config.fakes == before.fakes)
        #expect(store.groupID(.provider, member: "Atlas 副本") == groupID)
        #expect(ProviderCopy.suggestedName(for: "Atlas", in: store.config) == "Atlas 副本 2")
        #expect(mirror.config == store.coreSnapshot().config)
        #expect(!String(decoding: try JSONEncoder().encode(mirror.config), as: UTF8.self).contains("fixture-secret"))
        #expect(store.coreRevision == copy.baseRevision + 1)
        let saved = store.config
        for name in ["Atlas", "Atlas 副本", " ", "bad · id"] {
            #expect(throws: CoreConfigError.self) {
                _ = try ProviderCopy(source: "Atlas", name: name, baseRevision: store.coreRevision).apply(in: store)
            }
        }
        #expect(throws: CoreConfigError.self) { _ = try copy.apply(in: store) }
        #expect(store.config == saved)
    }

    // MARK: 端口 0 服务 · 真实回环

    @Test func portZeroServerAnswersSignedHandshakeOverLoopback() async throws {
        let core = try CoreMgmtHarness()
        defer { core.tearDown() }
        #expect(core.port > 0 && core.port != CorePort.defaultValue)

        let transport = CoreTransport(port: core.port, credential: core.localCredential,
                                      serverID: core.auth.serverID)
        let health = try CoreHealth(data: try await transport.request(CoreAPI.healthPath, method: "GET", body: nil))
        #expect(health.isHealthy)
        #expect(health.port == core.port)
        #expect(health.version == CoreManagement.version)
        #expect(CoreAPICompatibility.evaluate(apiVersion: health.apiVersion,
                                              minClientAPIVersion: health.minClientAPIVersion).isUsable())

        // 错误的 secret：核心回 401 且不带证明，客户端只看到“被拒绝”。
        var forged = core.localCredential
        forged.secret = CoreAuthRandom.bytes(CoreAuthWire.secretByteCount)
        let wrong = CoreTransport(port: core.port, credential: forged, serverID: forged.serverID)
        let rejected = await failure { try await wrong.request(CoreAPI.healthPath, method: "GET", body: nil) }
        #expect(rejected as? CoreTransportError == .rejected(status: 401))

        // SSE：响应头带证明，首条事件是配置快照。
        var iterator = transport.events.makeAsyncIterator()
        let first = try #require(try await iterator.next())
        guard case .config(let json) = CoreEventRouting.classify(first) else {
            Issue.record("首条 SSE 事件不是配置快照")
            return
        }
        let snapshot = try JSONDecoder().decode(CoreConfigSnapshot.self, from: json)
        #expect(snapshot.revision == core.store.coreSnapshot().revision)
        #expect(core.shutdownRequests.values.isEmpty)
    }

    // MARK: 双客户端 · 同一个核心

    @Test func twoClientsShareOneCoreAndSeeEachOthersChanges() async throws {
        let core = try CoreMgmtHarness()
        defer { core.tearDown() }

        // B：另一个账户——自己的私有目录，自动取得临时凭据。
        let bDirectory = core.clientDirectory("b")
        let bridgeB = core.makeBridge()
        let paired = core.auth.loopbackCredential
        let a = CoreMgmtClient(bridge: core.makeBridge(),
                               credentials: CoreUserCredentialStore(directory: core.authDirectory))
        let b = CoreMgmtClient(bridge: bridgeB, credentials: CoreUserCredentialStore(directory: bDirectory))
        defer { a.close(); b.close() }

        a.session.select(mode: .local, port: core.port)
        b.session.select(mode: .connect, port: core.port)
        #expect(await eventually { a.session.connected && b.session.connected })

        // 同一个核心：端口 / 版本一致；两个不同的身份（local 与本机连接账户）绑定同一个 serverID。
        #expect(a.session.health?.port == core.port)
        #expect(b.session.health?.port == core.port)
        #expect(a.session.version == CoreManagement.version)
        #expect(b.session.version == CoreManagement.version)
        #expect(paired.serverID == core.auth.serverID)
        #expect(paired.keyID != CoreAuthCredential.localKeyID)
        #expect(!a.bridge.calls.isEmpty && a.bridge.calls.allSatisfy { $0.keyID == CoreAuthCredential.localKeyID })
        let bAuthenticated = b.bridge.calls.filter { $0.path != CoreAPI.connectPath }
        #expect(!bAuthenticated.isEmpty && bAuthenticated.allSatisfy { $0.keyID == paired.keyID })
        #expect(core.auth.pairedDevices().isEmpty)

        // 两端都收到同一份配置快照（revision 与核心一致）。
        #expect(await eventually { !a.events.configSnapshots.isEmpty && !b.events.configSnapshots.isEmpty })
        let revision = core.store.coreSnapshot().revision
        #expect(a.events.configSnapshots.first?.revision == revision)
        #expect(b.events.configSnapshots.first?.revision == revision)

        // 旧的配对接口已关闭。
        let denied = await failure {
            try await b.session.transport.request("/api/v1/pair/open", method: "POST", body: nil)
        }
        #expect((denied as? CoreTransportError)?.statusCode == 404)

        // A 改配置 → 同一个核心把新快照同时推给 A 和 B；凭据不出核心。
        let secret = "sk-live-secret-\(UUID().uuidString)"
        let edited = try await appendRemote(via: a.session.transport, name: "Probe", apiKey: secret)
        #expect(edited.revision > revision)
        #expect(await eventually { b.events.configSnapshots.contains { $0.revision == edited.revision } })
        #expect(await eventually { a.events.configSnapshots.contains { $0.revision == edited.revision } })
        let seenByB = try #require(b.events.configSnapshots.last { $0.revision == edited.revision })
        #expect(seenByB.config.remotes.map(\.name) == ["Probe"])
        #expect(seenByB.config.remotes.first?.apiKey == CoreConfigRedaction.placeholder)
        let onDisk = try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: core.configURL))
        #expect(onDisk.remotes.first?.apiKey == secret)

        // 隔离：只访问过测试端口；connect 模式没有创建控制器；核心从未被要求停机。
        for client in [a, b] {
            #expect(client.bridge.strayCalls.isEmpty)
            #expect(client.bridge.calls.allSatisfy { $0.host == "127.0.0.1" && $0.port == core.port })
            #expect(client.bridge.calls(path: CoreAPI.shutdownPath).isEmpty)
        }
        #expect(a.spy.calls.allSatisfy { $0 == "ensureRunning" })
        #expect(b.factoryCalls == 0 && b.spy.calls.isEmpty)
        #expect(core.shutdownRequests.values.isEmpty)
    }

    // MARK: 凭据错配 · 不连

    @Test(arguments: CoreMgmtCredentialMismatch.allCases)
    func mismatchedCredentialsNeverConnect(_ mismatch: CoreMgmtCredentialMismatch) async throws {
        let core = try CoreMgmtHarness()
        defer { core.tearDown() }

        let credential: CoreAuthCredential
        switch mismatch {
        case .otherCore:
            let other = try CoreAuthService(directory: core.root.appendingPathComponent("other-core/auth",
                                                                                          isDirectory: true))
            #expect(other.serverID != core.auth.serverID)
            credential = other.localCredential
        case .wrongSecret:
            var forged = core.localCredential
            forged.secret = CoreAuthRandom.bytes(CoreAuthWire.secretByteCount)
            credential = forged
        case .unpairedDevice:
            credential = CoreAuthCredential.generate(serverID: core.auth.serverID, keyID: CoreAuthRandom.identifier(),
                                                     label: "ghost", now: Date())
        }

        let client = CoreMgmtClient(bridge: core.makeBridge(), credentials: StubCredentials(credential))
        defer { client.close() }
        client.session.select(mode: .connect, port: core.port)

        // 一直在重试，但始终没连上；退避按 0.5 → 1 → 2 增长。
        #expect(await eventually { client.delays.values.count >= 3 })
        #expect(await eventually { client.session.message.contains("核心拒绝了认证") })
        #expect(Array(client.delays.values.prefix(3)) == [0.5, 1, 2])
        #expect(!client.session.connected)
        #expect(client.events.connected.isEmpty)
        #expect(client.events.events.isEmpty)
        // 认证没过就不会再访问 version / config / events。
        #expect(client.bridge.calls.allSatisfy { $0.path == CoreAPI.healthPath })
        #expect(client.bridge.openStreamCount == 0)
        #expect(client.factoryCalls == 0 && client.spy.calls.isEmpty)

        // 同一份凭据直接开 SSE 也一样被拒绝（401 且没有证明）。
        let direct = CoreTransport(port: core.port, credential: credential, serverID: credential.serverID,
                                   httpClient: core.makeBridge())
        let eventsFailure = await failure { for try await _ in direct.events {} }
        #expect(eventsFailure as? CoreTransportError == .rejected(status: 401))
        #expect(core.auth.pairedDevices().isEmpty)
        #expect(core.shutdownRequests.values.isEmpty)
    }

    @Test func transportPinsServerIdentityAndRefusesImpostors() async throws {
        let core = try CoreMgmtHarness()
        defer { core.tearDown() }

        // 凭据绑定的 serverID 与连接目标不一致：配置即失败，之后请求也不会发出。
        let bridge = core.makeBridge()
        let pinned = CoreTransport(httpClient: bridge)
        let configureFailure = await failure {
            try pinned.configure(port: core.port, credential: core.localCredential, serverID: "someone-else")
        }
        #expect(configureFailure as? CoreTransportError == .serverMismatch)
        let afterMismatch = await failure { try await pinned.request(CoreAPI.healthPath, method: "GET", body: nil) }
        #expect(afterMismatch as? CoreTransportError == .serverMismatch)
        #expect(bridge.calls.isEmpty)

        // 占端口的假服务：凭据没错，但回了没有服务端证明的 200 → 不信任，不连接。
        let impostor = CoreSession(
            transport: CoreTransport(httpClient: CoreMgmtImpostor(body: MockCoreServer.healthJSON(port: core.port))),
            credentials: StubCredentials(core.localCredential), configuration: .mgmtFast,
            sleep: { _ in try await Task.sleep(nanoseconds: 20_000_000) }, random: { 0.5 })
        let impostorEvents = CoreMgmtSessionEvents(session: impostor)
        defer { impostorEvents.stop(); impostor.shutdown() }
        impostor.select(mode: .connect, port: core.port)
        #expect(await eventually { impostor.message.contains("无法验证核心身份") })
        #expect(!impostor.connected)
        #expect(impostorEvents.connected.isEmpty)

        // 对照：同一份凭据在真实核心上可以连接。
        let genuine = CoreMgmtClient(bridge: core.makeBridge(), credentials: StubCredentials(core.localCredential))
        defer { genuine.close() }
        genuine.session.select(mode: .connect, port: core.port)
        #expect(await eventually { genuine.session.connected })
        #expect(genuine.bridge.strayCalls.isEmpty)
    }

    @Test func firstRunConnectsWithoutHostUIOrLocalFiles() async throws {
        let core = try CoreMgmtHarness()
        defer { core.tearDown() }
        let directory = core.clientDirectory("b")
        let client = CoreMgmtClient(bridge: core.makeBridge(), credentials: CoreUserCredentialStore(directory: directory))
        defer { client.close() }
        let suite = "welcome-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = CorePreferences(defaults: defaults)
        let welcome = CoreWelcomeModel()
        #expect(!preferences.hasChosenMode && client.bridge.calls.isEmpty)
        #expect(await welcome.begin(.local, preferences: preferences, session: client.session,
                                    requestedPort: core.port, portIsAvailable: false) == false)
        #expect(welcome.manual && !preferences.hasChosenMode && client.factoryCalls == 0)
        welcome.portText = "65536"
        #expect(await welcome.begin(.connect, preferences: preferences, session: client.session,
                                    requestedPort: nil, portIsAvailable: false) == false)
        welcome.portText = String(core.port)
        client.bridge.setReachable(false)
        #expect(await welcome.begin(.connect, preferences: preferences, session: client.session,
                                    requestedPort: nil, portIsAvailable: false))
        #expect(await eventually { !client.delays.values.isEmpty })
        let saved = CorePreferences(defaults: defaults)
        #expect(saved.hasChosenMode && saved.mode == .connect && saved.port == core.port)
        client.bridge.setReachable(true)
        #expect(await eventually { client.session.connected })
        #expect(client.factoryCalls == 0 && client.spy.calls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        let denied = await failure {
            try await client.session.transport.request(CoreAPI.shutdownPath, method: "POST", body: nil)
        }
        #expect((denied as? CoreTransportError)?.statusCode == 404)
        #expect(core.shutdownRequests.values.isEmpty)
    }

    @Test func startButtonIsRequiredToLaunchOwner() async throws {
        let core = try CoreMgmtHarness()
        defer { core.tearDown() }
        let client = CoreMgmtClient(bridge: core.makeBridge(), credentials: CoreUserCredentialStore(directory: core.authDirectory))
        defer { client.close() }
        let suite = "welcome-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = CorePreferences(defaults: defaults)
        let model = CoreWelcomeModel()
        #expect(client.spy.calls.isEmpty && !prefs.hasChosenMode)
        #expect(await model.begin(.local, preferences: prefs, session: client.session,
                                  requestedPort: core.port, portIsAvailable: true))
        #expect(await eventually { client.session.connected })
        #expect(client.spy.calls == ["ensureRunning"])
        #expect(prefs.hasChosenMode && prefs.mode == .local && prefs.port == core.port)
    }

    @Test func connectModeNeverUsesOwnerKeyEvenForSameAccount() async throws {
        let core = try CoreMgmtHarness()
        defer { core.tearDown() }

        // 与核心同一账户：连接模式也只使用临时凭据。
        let client = CoreMgmtClient(bridge: core.makeBridge(),
                                    credentials: CoreUserCredentialStore(directory: core.authDirectory))
        defer { client.close() }
        client.session.select(mode: .connect, port: core.port)
        #expect(await eventually { client.session.connected })
        #expect(client.bridge.calls.compactMap(\.keyID).allSatisfy { $0 == core.auth.loopbackCredential.keyID })
        #expect(core.auth.pairedDevices().isEmpty)
        #expect(client.factoryCalls == 0 && client.spy.calls.isEmpty)
    }

    // MARK: 连接模式不会启动核心

    @Test func connectModeNeverStartsStopsOrUpdatesTheCore() async throws {
        let core = try CoreMgmtHarness()
        defer { core.tearDown() }
        let client = CoreMgmtClient(bridge: core.makeBridge(),
                                    credentials: CoreUserCredentialStore(directory: core.authDirectory))
        defer { client.close() }

        // 核心不可达：连接模式只重试，不拉起核心，提示里也没有“管理器未就绪”。
        client.bridge.setReachable(false)
        client.session.select(mode: .connect, port: core.port)
        #expect(await eventually { client.delays.values.count >= 3 })
        #expect(!client.session.connected)
        #expect(client.factoryCalls == 0 && client.spy.calls.isEmpty)
        #expect(!client.session.message.contains("管理器未就绪"))

        // 核心回来：自动连上，仍然没有任何控制器调用。
        client.bridge.setReachable(true)
        #expect(await eventually { client.session.connected })

        // 重启 / 更新 / 停止在连接模式下都是空操作：不忙、不断开、不调用控制器、不向核心请求停机。
        client.session.restart()
        client.session.update()
        client.session.stop()
        #expect(!client.session.busy)
        #expect(client.session.connected)
        #expect(client.factoryCalls == 0 && client.spy.calls.isEmpty)
        #expect(client.bridge.calls(path: CoreAPI.shutdownPath).isEmpty)
        #expect(core.shutdownRequests.values.isEmpty)

        // 切回连接模式前停止自己启动的核心，连接模式下不再控制该进程。
        client.session.select(mode: .local, port: core.port)
        #expect(await eventually { client.session.connected && client.spy.calls.contains("ensureRunning") })
        #expect(client.factoryCalls == 1)
        client.session.select(mode: .connect, port: core.port)
        #expect(await eventually { client.session.connected && client.spy.calls.contains("stop") })
        #expect(client.spy.calls == ["ensureRunning", "stop"])
        #expect(client.factoryCalls == 1)
        #expect(core.shutdownRequests.values.isEmpty)
        #expect(client.bridge.strayCalls.isEmpty)
    }

    // MARK: 断线后自动恢复

    @Test func clientsRecoverAutomaticallyAfterCoreDisconnect() async throws {
        let core = try CoreMgmtHarness()
        defer { core.tearDown() }

        let bDirectory = core.clientDirectory("b")
        let bridgeB = core.makeBridge()
        let a = CoreMgmtClient(bridge: core.makeBridge(),
                               credentials: CoreUserCredentialStore(directory: core.authDirectory))
        let b = CoreMgmtClient(bridge: bridgeB, credentials: CoreUserCredentialStore(directory: bDirectory))
        defer { a.close(); b.close() }
        a.session.select(mode: .local, port: core.port)
        b.session.select(mode: .connect, port: core.port)
        #expect(await eventually { a.session.connected && b.session.connected })
        #expect(await eventually { !a.events.configSnapshots.isEmpty && !b.events.configSnapshots.isEmpty })
        let epochs = (a: a.session.connectionEpoch, b: b.session.connectionEpoch)

        // 核心掉线：REST 不可达，SSE 被切断。
        a.bridge.setReachable(false)
        b.bridge.setReachable(false)
        #expect(await eventually { !a.session.connected && !b.session.connected })
        #expect(await eventually { a.delays.values.count >= 3 && b.delays.values.count >= 3 })
        for client in [a, b] {
            #expect(Array(client.delays.values.prefix(3)) == [0.5, 1, 2])
            #expect(client.events.disconnectReasons.count == 1)
            #expect(client.events.disconnectReasons.first?.contains("无法连接核心") == true)
        }
        // 本机托管每次重试都会先确认核心在运行；连接模式一次都不会。
        #expect(a.spy.calls.filter { $0 == "ensureRunning" }.count >= 3)
        #expect(b.factoryCalls == 0 && b.spy.calls.isEmpty)

        // 核心回来：无需任何用户操作，两端自动重新连上，事件重新流动。
        let configEventsBefore = (a: a.events.configSnapshots.count, b: b.events.configSnapshots.count)
        a.bridge.setReachable(true)
        b.bridge.setReachable(true)
        #expect(await eventually { a.session.connected && b.session.connected })
        #expect(a.session.connectionEpoch > epochs.a && b.session.connectionEpoch > epochs.b)
        #expect(await eventually {
            a.events.configSnapshots.count > configEventsBefore.a && b.events.configSnapshots.count > configEventsBefore.b
        })
        for client in [a, b] {
            #expect(client.events.connected.count == 2)
            let timeline = client.events.timeline
            let firstDisconnect = try #require(timeline.firstIndex(of: .disconnected))
            let lastConnect = try #require(timeline.lastIndex(of: .connected))
            #expect(lastConnect > firstDisconnect)
            #expect(timeline[(lastConnect + 1)...].contains(.event))
            #expect(client.session.state == .connected)
            #expect(client.bridge.strayCalls.isEmpty)
        }

        // 再次掉线：成功连接后失败计数已清零，退避从头开始。
        let mark = a.delays.values.count
        a.bridge.setReachable(false)
        #expect(await eventually { a.delays.values.count > mark })
        #expect(a.delays.values[mark] == 0.5)
        a.bridge.setReachable(true)
        #expect(await eventually { a.session.connected })
        #expect(core.shutdownRequests.values.isEmpty)
    }

    @Test func temporaryIdentityRotatesWhenCoreRestarts() throws {
        let core = try CoreMgmtHarness()
        defer { core.tearDown() }
        let previous = core.auth.loopbackCredential
        let next = try CoreAuthService(directory: core.authDirectory)
        #expect(previous.keyID != next.loopbackCredential.keyID)
        #expect(previous.secret != next.loopbackCredential.secret)
        #expect(next.localCredential == core.auth.localCredential)
        let signed = try CoreAuthSigner(credential: previous).sign(method: "GET", target: CoreAPI.healthPath)
        #expect(throws: CoreAuthError.self) {
            _ = try next.authenticate(method: "GET", target: CoreAPI.healthPath, body: .empty, header: { signed.headers[$0] })
        }
    }

    // MARK: SSE · 签名拒绝

    @Test(arguments: CoreMgmtEventsProofFault.allCases)
    func sseResponseWithoutValidProofIsRejectedAndNothingIsForwarded(_ fault: CoreMgmtEventsProofFault) async throws {
        let core = try CoreMgmtHarness()
        defer { core.tearDown() }
        let bridge = core.makeBridge()
        bridge.setEventsProof(fault.bridgeFault)

        // 传输层：响应头证明缺失 / 伪造 → `.untrusted`，一条事件都不交付（即使核心确实推了数据）。
        let direct = CoreTransport(port: core.port, credential: core.localCredential,
                                   serverID: core.auth.serverID, httpClient: bridge)
        var delivered = 0
        var streamError: Error?
        do {
            for try await _ in direct.events { delivered += 1 }
        } catch {
            streamError = error
        }
        #expect(streamError as? CoreTransportError == .untrusted)
        #expect(delivered == 0)
        #expect(bridge.calls(path: CoreAPI.eventsPath).count == 1)

        // 会话层：REST 证明有效所以能握手，但 SSE 不可信 → 断开并反复重试，没有任何事件被转发。
        let client = CoreMgmtClient(bridge: bridge, credentials: StubCredentials(core.localCredential))
        defer { client.close() }
        client.session.select(mode: .connect, port: core.port)
        #expect(await eventually { client.events.disconnectReasons.contains { $0.contains("签名无效") } })
        #expect(await eventually { client.bridge.calls(path: CoreAPI.eventsPath).count >= 3 })
        #expect(client.events.events.isEmpty)

        // 对照：换回有效证明，同一个核心的事件才开始被转发。
        bridge.setEventsProof(.valid)
        #expect(await eventually { client.session.connected && !client.events.configSnapshots.isEmpty })
        #expect(client.events.configSnapshots.first?.revision == core.store.coreSnapshot().revision)
        #expect(core.shutdownRequests.values.isEmpty)
    }

    // MARK: SSE · 事件转发

    @Test func coreEventsAreForwardedToEveryObserverInOrder() async throws {
        let core = try CoreMgmtHarness()
        defer { core.tearDown() }
        let client = CoreMgmtClient(bridge: core.makeBridge(),
                                    credentials: CoreUserCredentialStore(directory: core.authDirectory))
        let second = CoreMgmtSessionEvents(session: client.session)
        defer { second.stop(); client.close() }
        client.session.select(mode: .connect, port: core.port)

        // 连上后依次收到：connected → 配置快照 / usage / 实时快照。
        #expect(await eventually { client.session.connected && !client.events.liveSnapshots.isEmpty })
        #expect(client.events.timeline.first == .connected)
        #expect(second.timeline.first == .connected)
        #expect(client.events.configSnapshots.first?.revision == core.store.coreSnapshot().revision)
        #expect(client.events.usageEventCount >= 1)

        // 实时快照：schema 版本正确，序号严格递增（核心每秒一帧）。
        #expect(await eventually(timeout: 8) { client.events.liveSnapshots.count >= 2 })
        let sequences = client.events.liveSnapshots.map(\.sequence)
        #expect(client.events.liveSnapshots.allSatisfy { $0.schemaVersion == CoreLiveSnapshot.currentSchemaVersion })
        #expect(sequences == sequences.sorted() && Set(sequences).count == sequences.count)

        // usage 变化通知 → 核心推送 usage 事件。
        let usageBefore = client.events.usageEventCount
        NotificationCenter.default.post(name: UsageStore.didChangeNotification, object: nil)
        #expect(await eventually { client.events.usageEventCount > usageBefore })

        // 自动回退事件：核心 → SSE → 会话，字段原样到达。
        core.management.fallback(AutoFallbackEvent(requestID: UUID(), route: "main", from: "Alpha · m1",
                                                   to: "Beta · m2", reason: .httpStatus(503)))
        #expect(await eventually { client.events.fallbackRoutes() == ["main"] })
        #expect(await eventually { second.fallbackRoutes() == ["main"] })

        // 观察者按注册顺序同步收到同一串事件；取消订阅后不再收到。
        #expect(second.timeline == client.events.timeline)
        #expect(second.events.count == client.events.events.count)
        second.stop()
        let frozen = second.events.count
        let usageAfter = client.events.usageEventCount
        NotificationCenter.default.post(name: UsageStore.didChangeNotification, object: nil)
        #expect(await eventually { client.events.usageEventCount > usageAfter })
        #expect(second.events.count == frozen)
        #expect(core.shutdownRequests.values.isEmpty)
    }
}
