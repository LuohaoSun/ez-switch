import Foundation
import Combine

/// Core owns all durable application state. HTTP commands execute on the same actor as the CLI and file watcher.
@MainActor final class CoreManagement {
    // 安装目录按版本隔离。发布包含核心变更的构建时递增，保留旧版本用于回滚。
    static let version = "2.0.13"
    let store: ConfigStore
    let auth: CoreAuthService
    private let shutdown: () -> Void
    private var usageRevision = 0
    private var usageObserver: AnyCancellable?
    private var fallbacks: [(Int, AutoFallbackEvent)] = []
    private var serial = 0
    private lazy var icons = ProviderIconCache(directory: store.configURL.deletingLastPathComponent()
        .appendingPathComponent("ProviderIcons", isDirectory: true))

    private let catalogs: ProviderCatalogAPI

    init(store: ConfigStore, auth: CoreAuthService, catalogs: ProviderCatalogAPI? = nil, shutdown: @escaping () -> Void) {
        self.catalogs = catalogs ?? ProviderCatalogAPI()
        self.store = store
        self.auth = auth
        self.shutdown = shutdown
        usageObserver = NotificationCenter.default.publisher(for: UsageStore.didChangeNotification)
            .sink { [weak self] _ in Task { @MainActor in self?.usageRevision &+= 1 } }
    }

    func fallback(_ event: AutoFallbackEvent) {
        serial &+= 1
        fallbacks.append((serial, event))
        if fallbacks.count > 32 { fallbacks.removeFirst() }
    }

    private func events() -> AsyncStream<Data> {
        AsyncStream(bufferingPolicy: .bufferingNewest(8)) { continuation in
            let task = Task { @MainActor [weak self] in
                var config: CoreConfigSnapshot?
                var lastUsage = -1
                var lastFallback = self?.serial ?? 0
                defer { continuation.finish() }
                while !Task.isCancelled, let self {
                    let current = store.coreSnapshot()
                    if config != current, let data = try? JSONEncoder().encode(current) {
                        if case .dropped = continuation.yield(data) { break }
                        config = current
                    }
                    if lastUsage != usageRevision {
                        lastUsage = usageRevision
                        if case .dropped = continuation.yield(Data(#"{"type":"usage"}"#.utf8)) { break }
                    }
                    for (index, event) in fallbacks where index > lastFallback {
                        if let data = try? JSONEncoder().encode(["fallback":event]) { continuation.yield(data) }
                        lastFallback = index
                    }
                    let snapshot = CoreLive.snapshot(store: store)
                    guard let data = try? CoreLiveSnapshot.makeEncoder().encode(snapshot) else { break }
                    if case .dropped = continuation.yield(data) { break }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func handle(_ req: ManagementRequest) async -> ManagementResponse {
        let rejected = ManagementResponse.json(401, Data("{}".utf8))
        // ManagementTransport already enforces loopback, Host and browser-origin checks.
        if req.path == CoreAPI.connectPath, req.method == "POST" {
            guard req.headers["x-ezs-connect"] == "1", req.body.isEmpty,
                  let data = try? CoreAuthJSON.encode(auth.loopbackCredential) else { return rejected }
            return .json(200, data)
        }
        guard let user = try? auth.authenticate(method: req.method, target: req.path, body: .bytes(req.body),
                                                header: { req.headers[$0.lowercased()] }) else { return rejected }
        func response(_ status: Int, _ data: Data = Data("{}".utf8)) -> ManagementResponse {
            guard let headers = try? user.responseHeaders(status: status, body: .bytes(data)) else { return rejected }
            return .signedJSON(status, data, headers)
        }
        do {
            switch (req.method, req.path) {
            case ("GET", "/api/v1/version"), ("GET", "/api/v1/health"):
                return response(200, try JSONSerialization.data(withJSONObject: [
                    "status":"ok", "version":Self.version, "apiVersion":1, "minApiVersion":1,
                    "capabilities": [ProviderCatalogAPI.capability, EndpointKind.images.rawValue],
                    "pid":getpid(), "port":store.runningPort ?? 0, "activeRequests":ActivityStore.shared.activeCount
                ]))
            case ("POST", ProviderCatalogAPI.path):
                return response(200, try await catalogs.handle(body: req.body, store: store))
            case ("POST", ProviderCopy.path):
                let copy = try JSONDecoder().decode(ProviderCopy.self, from: req.body)
                return response(200, try JSONEncoder().encode(copy.apply(in: store)))
            case ("POST", "/api/v1/provider-icon"):
                guard let id = try? JSONDecoder().decode(UUID.self, from: req.body),
                      let model = store.config.remotes.first(where: { $0.id == id }) else { return response(404) }
                let result = await icons.lookup(ProviderHomepage.origins(for: model))
                return response(200, try JSONEncoder().encode(result))
            case ("GET", "/api/v1/config"):
                return response(200, try JSONEncoder().encode(store.coreSnapshot()))
            case ("PUT", "/api/v1/config"):
                return response(200, try JSONEncoder().encode(store.applyCoreEdit(req.body)))
            case ("GET", "/api/v1/events"):
                return .signedEvents(events(), try user.responseHeaders(status: 200, body: .stream))
            case ("POST", "/api/v1/shutdown") where user.principal.isLocal:
                shutdown()
                return response(200)
            case ("POST", let path) where CoreUsageAPI.handles(path: path):
                do { return response(200, try await CoreUsageAPI.handle(path: path, body: req.body, store: store.usageStore)) }
                catch { let result = CoreUsageAPI.errorResponse(for: error); return response(result.status, result.body) }
            case ("POST", "/api/v1/subscription-usage"):
                guard req.body.count <= 256 else { return response(413) }
                guard let data = try await BuiltinExtensions.subscriptionReply(body: req.body, store: store) else { return response(404) }
                return response(200, data)
            case ("POST", "/api/v1/cli"):
                guard req.body.count <= 65536 else { return response(413) }
                guard let data = try await BuiltinExtensions.cliReply(body: req.body, store: store) else { return response(404) }
                return response(200, data)
            default: return response(404)
            }
        } catch let error as CoreConfigError { return response(error.httpStatus, error.responseBody) }
        catch { return response(400) }
    }
}

@MainActor public func runCore() async {
    if CommandLine.arguments.dropFirst().first == "--version" { print(CoreManagement.version); return }
    umask(0o077)
    let url = ConfigStore.resolveConfigURL()
    let directory = url.deletingLastPathComponent().appendingPathComponent("auth", isDirectory: true)
    do {
        _ = try CoreAuthPrivateDirectory.openOrCreate(directory)
        let fd = open(directory.appendingPathComponent("owner.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { exit(75) }
        defer { close(fd) }
        let auth = try CoreAuthService(directory: directory)
        let store = ConfigStore(configURL: url, startsWatching: true)
        let (stopping, stop) = AsyncStream<Void>.makeStream()
        let management = CoreManagement(store: store, auth: auth) { stop.finish() }
        store.startServer(management: { await management.handle($0) }, fallback: { event in
            Task { @MainActor in management.fallback(event) }
        })
        guard store.runningPort != nil else { exit(69) }
        BuiltinExtensions.startCore(in: store)
        let sources = [SIGTERM, SIGINT].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { stop.finish() }
            source.resume()
            return source
        }
        for await _ in stopping {}
        try? await Task.sleep(nanoseconds: 150_000_000)
        store.flushPendingConfigWrites()
        try? await store.usageStore.flush()
        sources.forEach { $0.cancel() }
    } catch {
        FileHandle.standardError.write(Data("EZ Switch Core 初始化失败：请检查当前账户的数据目录和权限。\n".utf8))
        exit(78)
    }
}
