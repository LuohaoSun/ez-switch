import CryptoKit
import Foundation
@testable import EZSwitch

// 前端传输 / 会话测试的共用替身：不开 socket、不连真实核心、不读写真实用户配置；
// 所有文件都在系统临时目录，端口只是个数字（从不监听，也绝不使用 8788）。

/// 一条受测试控制的 SSE 连接（核心侧）。
final class MockCoreEvents: @unchecked Sendable {
    let stream: AsyncThrowingStream<Data, Error>
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation!

    init() {
        var captured: AsyncThrowingStream<Data, Error>.Continuation!
        stream = AsyncThrowingStream<Data, Error> { captured = $0 }
        continuation = captured
    }

    /// 原样写入字节（可任意分块）。
    func send(raw text: String) { continuation.yield(Data(text.utf8)) }

    /// 一条完整事件：`data: <json>\n\n`。
    func send(json: String) { send(raw: "data: \(json)\n\n") }

    func finish() { continuation.finish() }
    func fail(_ error: Error) { continuation.finish(throwing: error) }
}

/// 以真实 `CoreAuthService` 实现的“核心”：按线协议认证每个请求并给出有效的服务端证明。
final class MockCoreServer: CoreHTTPClient, @unchecked Sendable {
    struct Seen: Sendable {
        let method: String
        let target: String
        let host: String?
        let port: Int?
        let headers: [String: String]
        let body: Data
        var path: String { String(target.prefix(while: { $0 != "?" })) }
    }

    enum Reply {
        /// 状态码 + JSON 文本，带有效证明。
        case json(Int, String)
        /// 没有任何证明头（假服务 / 认证失败）。
        case unsigned(Int, String)
        /// 带错误密钥算出的证明。
        case forged(Int, String)
        /// 200 事件流，带只证明响应头的有效证明。
        case events(MockCoreEvents)
        /// 200 事件流但没有证明。
        case unsignedEvents(MockCoreEvents)
        case transportFailure(URLError.Code)
    }

    let service: CoreAuthService
    let credential: CoreAuthCredential

    private let lock = NSLock()
    private var recorded: [Seen] = []
    private var routeHandler: @Sendable (Seen) -> Reply
    private var sources: [MockCoreEvents] = []

    init(service: CoreAuthService) {
        self.service = service
        self.credential = service.localCredential
        self.routeHandler = { _ in .json(404, #"{"error":"not_found"}"#) }
        self.routeHandler = { [unowned self] seen in self.defaultRoute(seen) }
    }

    // MARK: 配置

    var health = MockCoreServer.healthJSON()
    var version = MockCoreServer.versionJSON()
    var configBody = #"{"config":{},"revision":1,"activeRouteIDs":{}}"#

    func setHandler(_ handler: @escaping @Sendable (Seen) -> Reply) {
        lock.lock()
        routeHandler = handler
        lock.unlock()
    }

    func setHealth(_ json: String) { lock.lock(); health = json; lock.unlock() }
    func setVersion(_ json: String) { lock.lock(); version = json; lock.unlock() }

    static func healthJSON(version: String = "2.0.0", api: Int? = 1, minClient: Int? = 1, active: Int = 0,
                           port: Int? = 39001, status: String = "ok") -> String {
        var fields = [#""status":"\#(status)""#, #""version":"\#(version)""#, #""active":\#(active)"#]
        if let api { fields.append(#""apiVersion":\#(api)"#) }
        if let minClient { fields.append(#""minClientApiVersion":\#(minClient)"#) }
        if let port { fields.append(#""port":\#(port)"#) }
        return "{" + fields.joined(separator: ",") + "}"
    }

    static func versionJSON(version: String = "2.0.0", api: Int? = 1, minClient: Int? = 1) -> String {
        var fields = [#""version":"\#(version)""#]
        if let api { fields.append(#""apiVersion":\#(api)"#) }
        if let minClient { fields.append(#""minClientApiVersion":\#(minClient)"#) }
        return "{" + fields.joined(separator: ",") + "}"
    }

    private func defaultRoute(_ seen: Seen) -> Reply {
        lock.lock()
        let health = self.health, version = self.version, config = self.configBody
        lock.unlock()
        switch seen.path {
        case CoreAPI.healthPath: return .json(200, health)
        case CoreAPI.versionPath: return .json(200, version)
        case CoreAPI.configPath: return .json(200, config)
        case CoreAPI.eventsPath: return .events(newEventSource())
        default: return .json(404, #"{"error":"not_found"}"#)
        }
    }

    // MARK: 观察

    var seen: [Seen] { lock.lock(); defer { lock.unlock() }; return recorded }
    func seen(path: String) -> [Seen] { seen.filter { $0.path == path } }
    var eventSources: [MockCoreEvents] { lock.lock(); defer { lock.unlock() }; return sources }

    @discardableResult
    func newEventSource() -> MockCoreEvents {
        let source = MockCoreEvents()
        lock.lock()
        sources.append(source)
        lock.unlock()
        return source
    }

    // MARK: CoreHTTPClient

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (seen, reply, principal) = process(request)
        return try renderREST(reply, principal, seen)
    }

    func stream(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        let (seen, reply, principal) = process(request)
        switch reply {
        case .transportFailure(let code):
            throw URLError(code)
        case .events(let source):
            var headers = try principal?.responseHeaders(status: 200, body: .stream) ?? [:]
            headers["Content-Type"] = "text/event-stream; charset=utf-8"
            return (try response(request, 200, headers), source.stream)
        case .unsignedEvents(let source):
            return (try response(request, 200, ["Content-Type": "text/event-stream"]), source.stream)
        case .json, .unsigned, .forged:
            let (data, http) = try renderREST(reply, principal, seen)
            return (http, AsyncThrowingStream { continuation in
                continuation.yield(data)
                continuation.finish()
            })
        }
    }

    private func renderREST(_ reply: Reply, _ principal: CoreAuthAuthenticated?, _ seen: Seen) throws -> (Data, HTTPURLResponse) {
        let request = URLRequest(url: URL(string: "http://127.0.0.1:\(seen.port ?? 0)\(seen.target)")!)
        switch reply {
        case .transportFailure(let code):
            throw URLError(code)
        case .events, .unsignedEvents:
            // REST 路径不应得到事件流；返回空 200，让断言暴露误用。
            return (Data(), try response(request, 200, [:]))
        case .json(let status, let text):
            let data = Data(text.utf8)
            let headers = try principal?.responseHeaders(status: status, body: .bytes(data)) ?? [:]
            return (data, try response(request, status, headers))
        case .unsigned(let status, let text):
            return (Data(text.utf8), try response(request, status, [:]))
        case .forged(let status, let text):
            let data = Data(text.utf8)
            return (data, try response(request, status, try forgedHeaders(seen, status: status, body: .bytes(data))))
        }
    }

    // MARK: 内部

    private func process(_ request: URLRequest) -> (Seen, Reply, CoreAuthAuthenticated?) {
        let url = request.url!
        let seen = Seen(method: request.httpMethod ?? "", target: CoreAuthWire.target(for: url) ?? "",
                        host: url.host, port: url.port, headers: request.allHTTPHeaderFields ?? [:],
                        body: request.httpBody ?? Data())
        lock.lock()
        recorded.append(seen)
        let handler = routeHandler
        lock.unlock()
        // 与真实核心一致：认证失败 → 401 且没有证明。
        guard let principal = try? authenticate(request, seen) else {
            return (seen, .unsigned(401, #"{"error":"unauthorized"}"#), nil)
        }
        return (seen, handler(seen), principal)
    }

    private func authenticate(_ request: URLRequest, _ seen: Seen) throws -> CoreAuthAuthenticated {
        try service.authenticate(method: seen.method, target: seen.target, body: .bytes(seen.body),
                                 header: { request.value(forHTTPHeaderField: $0) })
    }

    private func proofHeaders(_ request: URLRequest, _ seen: Seen, status: Int,
                              body: CoreAuthBody) throws -> [String: String] {
        try authenticate(request, seen).responseHeaders(status: status, body: body)
    }

    private func signed(_ request: URLRequest, _ seen: Seen, status: Int,
                        body: Data) throws -> (Data, HTTPURLResponse) {
        let headers = try proofHeaders(request, seen, status: status, body: .bytes(body))
        return (body, try response(request, status, headers))
    }

    private func forgedHeaders(_ seen: Seen, status: Int, body: CoreAuthBody) throws -> [String: String] {
        let headers = try CoreAuthRequestHeaders.parse { name in
            seen.headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        let fake = CoreAuthAuthenticated(principal: .local, serverID: credential.serverID, keyID: headers.keyID,
                                         nonce: headers.nonce, signature: headers.signature,
                                         responseKey: SymmetricKey(size: .bits256))
        return try fake.responseHeaders(status: status, body: body)
    }

    private func response(_ request: URLRequest, _ status: Int, _ headers: [String: String]) throws -> HTTPURLResponse {
        guard let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: headers) else { throw URLError(.badServerResponse) }
        return response
    }
}

/// 固定返回一条凭据（或抛错）的来源。
struct StubCredentials: CoreCredentialProviding {
    let provide: @Sendable (CoreMode, Int) throws -> CoreAuthCredential

    init(_ credential: CoreAuthCredential) { provide = { _, _ in credential } }
    init(_ provide: @escaping @Sendable (CoreMode, Int) throws -> CoreAuthCredential) { self.provide = provide }

    func credential(for mode: CoreMode, port: Int) throws -> CoreAuthCredential { try provide(mode, port) }
}

/// 记录调用的本机核心管理器替身。
@MainActor
final class SpyProcessController: CoreProcessControlling {
    private(set) var calls: [String] = []
    var ensureError: Error?
    var onEnsureRunning: (() -> Void)?

    func ensureRunning() async throws {
        calls.append("ensureRunning")
        onEnsureRunning?()
        if let ensureError { throw ensureError }
    }

    func restart() async throws { calls.append("restart") }
    func stop() async throws { calls.append("stop") }
    func update() async throws -> String { calls.append("update"); return "已是最新" }
    func detach() { calls.append("detach") }
}

/// 轮询直到条件成立或超时（真实时间，但替身都是即时的，通常几毫秒）。
@MainActor
func eventually(timeout: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    return condition()
}

/// 线程安全的计数 / 记录盒。
final class Recorder<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    func append(_ item: Element) { lock.lock(); items.append(item); lock.unlock() }
    var values: [Element] { lock.lock(); defer { lock.unlock() }; return items }
}
