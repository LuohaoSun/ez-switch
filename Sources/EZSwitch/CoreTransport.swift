import Foundation

// EZ Switch 2.0 前端 → 核心的管理面传输（REST + SSE），无 UI。
//
// 线路：`http://127.0.0.1:<port>/api/v1/…`。每个请求（含每次 SSE 连接）都用 `CoreAuthManager`
// 按 `CoreAuthSigner` 的协议签名（与核心侧 `CoreAuthService.authenticate` 一一对应），并校验响应头
// `X-EZS-Server-Proof`：校验不过的响应一律丢弃，视服务为不可信。REST 与 SSE 共用同一个
// `CoreAuthManager`，因此同一条凭据、同一套证明校验。
//
// 本文件不读写任何用户配置，不启动任何进程；凭据由调用方（`CoreSession`）从私有目录读取后注入。

// MARK: - API 常量

enum CoreAPI {
    /// 本前端实现的管理 API 版本。
    static let clientVersion = 1
    /// 本前端能与之协作的最低核心 API 版本。
    static let minimumCoreVersion = 1

    static let namespace = "/api/v1"
    static let healthPath = "/api/v1/health"
    static let connectPath = "/api/v1/connect"
    static let versionPath = "/api/v1/version"
    static let eventsPath = "/api/v1/events"
    static let configPath = "/api/v1/config"
    static let shutdownPath = "/api/v1/shutdown"

    /// 请求目标（path + 可选 query）是否严格落在管理命名空间内，且不含能逃出命名空间的片段。
    static func isManagementTarget(_ target: String) -> Bool {
        let path = target.prefix(while: { $0 != "?" })
        guard path == namespace || path.hasPrefix(namespace + "/") else { return false }
        guard !target.contains("#"), !target.contains("\\") else { return false }
        let lowered = path.lowercased()
        guard !lowered.contains("%2e"), !lowered.contains("%2f"), !lowered.contains("%5c"), !lowered.contains("%00")
        else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0 == "." || $0 == ".." }
    }
}

// MARK: - 事件：宽松的 JSON 值

/// SSE 事件载荷的无损 JSON 表示（`Codable & Sendable`），避免跨并发域传递 `[String: Any]`。
enum CoreJSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([CoreJSONValue])
    case object([String: CoreJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([CoreJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: CoreJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// 整数（含数值上恰为整数的浮点）。
    var intValue: Int? {
        switch self {
        case .int(let value): return Int(exactly: value)
        case .double(let value): return Int(exactly: value)
        default: return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var objectValue: [String: CoreJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

/// 一条 SSE 事件：核心推送的一个 JSON 对象（配置快照、实时快照、变更提示等）。
typealias CoreEvent = [String: CoreJSONValue]

/// 直接从 SSE 帧解码，避免为高频快照构建通用 JSON 树。兼容旧的带外层对象的帧。
enum CoreStreamFrame: Decodable, Sendable {
    case live(CoreLiveSnapshot)
    case event(CoreEvent)

    private enum Key: String, CodingKey { case data, snapshot, payload, coreID, sequence, activity }

    init(from decoder: Decoder) throws {
        let outer = try decoder.container(keyedBy: Key.self)
        var body = decoder
        for key in [Key.data, .snapshot, .payload] where outer.contains(key) {
            if let nested = try? outer.superDecoder(forKey: key),
               (try? nested.container(keyedBy: Key.self)) != nil {
                body = nested
                break
            }
        }
        let keys = try body.container(keyedBy: Key.self)
        if keys.contains(.coreID), keys.contains(.sequence), keys.contains(.activity),
           let snapshot = try? CoreLiveSnapshot(from: body) {
            self = .live(snapshot)
        } else {
            self = .event(try CoreEvent(from: decoder))
        }
    }
}

extension Dictionary where Key == String, Value == CoreJSONValue {
    /// 重新编码为 JSON 数据，交给既有的 `Codable` 快照类型解码。
    func jsonData() throws -> Data {
        try JSONEncoder().encode(self)
    }

    /// 解码为具体快照类型。不同快照的日期策略不同（例如 `CoreLiveSnapshot.makeDecoder()`），因此解码器由调用方给。
    func decoded<T: Decodable>(_ type: T.Type = T.self, using decoder: JSONDecoder = JSONDecoder()) throws -> T {
        try decoder.decode(type, from: try jsonData())
    }
}

// MARK: - 错误

enum CoreTransportError: Error, LocalizedError, Equatable, Sendable {
    /// 尚未配置（没有端口/凭据）；`CoreTransport.shared` 在会话连上之前处于此状态。
    case notConfigured
    case invalidPath(String)
    case invalidMethod
    case requestTooLarge(limit: Int)
    /// 凭据本身不合法（版本/标识/secret 长度）。
    case credentialInvalid
    /// 传入的 serverID 与凭据绑定的 serverID 不一致。
    case serverMismatch
    /// 响应没有有效的服务端证明：可能是占端口的假服务，响应已丢弃。
    case untrusted
    /// 核心拒绝了认证（无法给出证明的 4xx，例如时间偏差、未知密钥、重放）。
    case rejected(status: Int)
    /// 已通过证明校验的非 2xx 响应。
    case http(status: Int, body: Data)
    case unreachable(String)
    case invalidResponse(String)
    case invalidEvent

    /// 与 `CoreRequestFailure`（ez2-mirror）同名同型：非 HTTP 错误为 0。
    var statusCode: Int {
        switch self {
        case .http(let status, _), .rejected(let status): return status
        default: return 0
        }
    }

    var responseBody: Data? {
        if case .http(_, let body) = self { return body }
        return nil
    }

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "尚未配置核心连接"
        case .invalidPath: return "请求路径不在核心管理接口范围内"
        case .invalidMethod: return "请求方法无效"
        case .requestTooLarge(let limit): return "请求体超过 \(limit) 字节上限"
        case .credentialInvalid: return "核心认证凭据无效"
        case .serverMismatch: return "凭据所属的核心与连接目标不一致"
        case .untrusted: return "无法验证核心身份（响应签名无效），已拒绝该响应"
        case .rejected(let status): return "核心拒绝了认证（HTTP \(status)）；请检查凭据与系统时间"
        case .http(let status, let body):
            if let detail = Self.detail(in: body) { return "核心返回 HTTP \(status)：\(detail)" }
            return "核心返回 HTTP \(status)"
        case .unreachable(let reason): return "无法连接核心：\(reason)"
        case .invalidResponse: return "核心返回了无法识别的响应"
        case .invalidEvent: return "核心事件流数据无效"
        }
    }

    /// 来自已验证服务端的 `{"message": …}`；限长，避免把整段响应塞进界面。
    private static func detail(in body: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let message = object["message"] as? String else { return nil }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(200))
    }
}

// MARK: - 认证管理（REST 与 SSE 共享）

/// 客户端侧的认证管理：持有一条凭据，给每个请求签名、校验每个响应的服务端证明。
/// 不可变且线程安全；`CoreTransport` 的 REST 与 SSE 路径都经由同一个实例。
final class CoreAuthManager: Sendable {
    /// 一次已签名的请求；`request` 已带齐 `X-EZS-*` 头，响应回来后交还给 `verify`。
    struct Authorized: Sendable {
        let request: URLRequest
        fileprivate let signed: CoreAuthSignedRequest
    }

    let serverID: String
    let keyID: String
    private let signer: CoreAuthSigner

    /// - Throws: `.serverMismatch`（serverID 与凭据不符）、`.credentialInvalid`（凭据不合法）。
    init(credential: CoreAuthCredential, serverID: String,
         now: @escaping @Sendable () -> Date = { Date() }) throws {
        guard credential.serverID == serverID else { throw CoreTransportError.serverMismatch }
        do {
            self.signer = try CoreAuthSigner(credential: credential, now: now)
        } catch {
            throw CoreTransportError.credentialInvalid
        }
        self.serverID = serverID
        self.keyID = credential.keyID
    }

    /// 给请求签名。`body` 必须是将要发送的完整请求体（无体传 nil）；目标取自 `request.url`，
    /// 与请求行逐字节一致。
    func authorize(_ request: URLRequest, body: Data?) throws -> Authorized {
        guard let url = request.url, let method = request.httpMethod,
              let target = CoreAuthWire.target(for: url) else {
            throw CoreTransportError.invalidPath(request.url?.path ?? "")
        }
        let signed: CoreAuthSignedRequest
        do {
            signed = try signer.sign(method: method, target: target, body: .bytes(body ?? Data()))
        } catch {
            throw CoreTransportError.invalidPath(String(target.prefix(120)))
        }
        var request = request
        for (name, value) in signed.headers { request.setValue(value, forHTTPHeaderField: name) }
        return Authorized(request: request, signed: signed)
    }

    /// 校验响应的服务端证明。REST 传完整响应体；SSE 的 200 响应传 nil（只证明响应头，事件不逐条签名）。
    /// 失败不会返回数据：缺证明的 400/401/403/429 视为“核心拒绝认证”，其余视为“不可信”。
    func verify(_ authorized: Authorized, response: HTTPURLResponse, body: Data?) throws {
        let proof = response.value(forHTTPHeaderField: CoreAuthHeader.serverProof)
        do {
            try authorized.signed.verifyResponse(status: response.statusCode, proof: proof,
                                                 body: body.map { CoreAuthBody.bytes($0) } ?? .stream)
        } catch {
            if proof == nil, [400, 401, 403, 429].contains(response.statusCode) {
                throw CoreTransportError.rejected(status: response.statusCode)
            }
            throw CoreTransportError.untrusted
        }
    }
}

// MARK: - HTTP 客户端缝

/// 传输层只依赖这两个动作；生产实现是 `URLSessionCoreHTTPClient`，测试注入不开 socket 的替身。
protocol CoreHTTPClient: Sendable {
    /// 完整收完响应体。
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// 收到响应头即返回，响应体以任意分块的 `Data` 流式给出。
    func stream(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>)
}

/// 不跟随重定向（已签名的请求绝不转发到别处）。
private final class CoreRedirectBlocker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// 生产用 `URLSession` 客户端：临时会话、无 cookie / 缓存 / 代理、不跟随重定向。
final class URLSessionCoreHTTPClient: CoreHTTPClient, @unchecked Sendable {
    private let session: URLSession

    init(requestTimeout: TimeInterval = 30) {
        let configuration = URLSessionConfiguration.ephemeral
        // 所有管理请求都走同一个回环地址。目录并发查询时给事件流、心跳和配置写入留出连接。
        configuration.httpMaximumConnectionsPerHost = 64
        configuration.connectionProxyDictionary = [:]
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = requestTimeout
        session = URLSession(configuration: configuration, delegate: CoreRedirectBlocker(), delegateQueue: nil)
    }

    deinit { session.finishTasksAndInvalidate() }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CoreTransportError.invalidResponse("non-HTTP response")
        }
        return (data, http)
    }

    func stream(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CoreTransportError.invalidResponse("non-HTTP response")
        }
        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                var buffer = Data()
                do {
                    for try await byte in bytes {
                        buffer.append(byte)
                        if byte == 0x0A || buffer.count >= 16 * 1024 {
                            continuation.yield(buffer)
                            buffer.removeAll(keepingCapacity: true)
                        }
                    }
                    if !buffer.isEmpty { continuation.yield(buffer) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (http, chunks)
    }
}

// MARK: - SSE 解析

/// 增量 SSE 解析器（WHATWG 规则的子集）：任意分块；`\n` / `\r\n` / `\r` 行尾；`:` 注释忽略；
/// 多行 `data:` 以 `\n` 连接；空行派发；流结束时未派发的半个事件丢弃。只关心 `data`。
struct CoreSSEParser {
    enum ParseError: Error, Equatable {
        case eventTooLarge
    }

    private let maxEventBytes: Int
    private var line: [UInt8] = []
    private var data: [UInt8] = []
    private var hasData = false
    private var pendingCR = false
    private var atStart = true

    init(maxEventBytes: Int = CoreTransport.maxEventBytes) {
        self.maxEventBytes = maxEventBytes
    }

    /// 喂入一块数据，返回其中完成的事件载荷（已去掉末尾换行）。
    mutating func feed(_ chunk: Data) throws -> [Data] {
        var events: [Data] = []
        for byte in chunk {
            if atStart {
                // 跳过 UTF-8 BOM（EF BB BF）。
                line.append(byte)
                let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
                if bom.starts(with: line) {
                    if line.count == bom.count { line.removeAll(); atStart = false }
                    continue
                }
                atStart = false
                let carried = line
                line.removeAll()
                for carriedByte in carried { try consume(carriedByte, into: &events) }
                continue
            }
            try consume(byte, into: &events)
        }
        return events
    }

    private mutating func consume(_ byte: UInt8, into events: inout [Data]) throws {
        if pendingCR {
            pendingCR = false
            if byte == 0x0A { return }
        }
        switch byte {
        case 0x0A, 0x0D:
            pendingCR = byte == 0x0D
            if let event = try finishLine() { events.append(event) }
        default:
            line.append(byte)
            guard line.count <= maxEventBytes else { throw ParseError.eventTooLarge }
        }
    }

    private mutating func finishLine() throws -> Data? {
        defer { line.removeAll(keepingCapacity: true) }
        if line.isEmpty {
            guard hasData else { return nil }
            if data.last == 0x0A { data.removeLast() }
            let payload = Data(data)
            data.removeAll(keepingCapacity: true)
            hasData = false
            return payload
        }
        if line[0] == 0x3A { return nil }   // 注释
        var field = line[...]
        var value: ArraySlice<UInt8> = []
        if let colon = line.firstIndex(of: 0x3A) {
            field = line[..<colon]
            value = line[(colon + 1)...]
            if value.first == 0x20 { value = value.dropFirst() }
        }
        guard field.elementsEqual("data".utf8) else { return nil }
        data.append(contentsOf: value)
        data.append(0x0A)
        hasData = true
        guard data.count <= maxEventBytes else { throw ParseError.eventTooLarge }
        return nil
    }
}

// MARK: - 传输

/// 前端 → 核心的管理面传输。
///
/// - `request`：REST，签名 + 证明校验；非 2xx 抛 `CoreTransportError.http`（含 `statusCode` / `responseBody`）。
/// - `events`：SSE，每次迭代开一条新的签名连接，事件为 JSON 对象；流结束即核心断开，重连由 `CoreSession` 负责。
/// - 只会连接 `127.0.0.1:<port>`，且路径必须在 `/api/v1` 内。
/// - 线程安全：端点（端口 + `CoreAuthManager`）用锁保护，`configure` / `invalidate` 之后新请求才使用新端点，
///   在途请求继续使用发起时的端点。
final class CoreTransport: @unchecked Sendable {
    /// 前端全局实例：未配置时任何请求都抛 `.notConfigured`；`CoreSession` 在凭据就绪后 `configure`。
    static let shared = CoreTransport()

    /// 与核心 `ManagementLimits.maxBodyBytes` 一致。
    static let maxRequestBytes = 1 << 20
    static let maxEventBytes = 8 << 20
    static let maxErrorBodyBytes = 64 << 10

    private struct Endpoint {
        let port: Int
        let auth: CoreAuthManager
    }

    private enum Slot {
        case unconfigured
        case ready(Endpoint)
        case failed(CoreTransportError)
    }

    private let lock = NSLock()
    private var slot: Slot = .unconfigured
    private let http: CoreHTTPClient

    func connectCredential(port: Int) async throws -> CoreAuthCredential {
        guard CorePort.isValid(port), let url = URL(string: "http://127.0.0.1:\(port)\(CoreAPI.connectPath)") else {
            throw CoreTransportError.invalidResponse("端口无效")
        }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("1", forHTTPHeaderField: "X-EZS-Connect")
        let (data, response) = try await http.send(request)
        guard response.statusCode == 200, data.count <= 4096,
              let credential = try? CoreAuthJSON.decode(CoreAuthCredential.self, from: data),
              credential.keyID != CoreAuthCredential.localKeyID else {
            throw CoreTransportError.invalidResponse("请确认端口和核心版本支持本机连接")
        }
        try credential.validate()
        return credential
    }
    private let now: @Sendable () -> Date
    private let requestTimeout: TimeInterval
    private let eventIdleTimeout: TimeInterval

    /// - Parameters:
    ///   - serverID: 期望连接的核心身份；必须与 `credential.serverID` 一致，否则请求抛 `.serverMismatch`。
    init(port: Int, credential: CoreAuthCredential, serverID: String,
         httpClient: CoreHTTPClient = URLSessionCoreHTTPClient(),
         now: @escaping @Sendable () -> Date = { Date() },
         requestTimeout: TimeInterval = 15, eventIdleTimeout: TimeInterval = 45) {
        self.http = httpClient
        self.now = now
        self.requestTimeout = requestTimeout
        self.eventIdleTimeout = eventIdleTimeout
        do {
            slot = .ready(try Self.makeEndpoint(port: port, credential: credential, serverID: serverID, now: now))
        } catch let error as CoreTransportError {
            slot = .failed(error)
        } catch {
            slot = .failed(.credentialInvalid)
        }
    }

    /// 未配置实例（`shared` 与会话使用）。
    init(httpClient: CoreHTTPClient = URLSessionCoreHTTPClient(),
         now: @escaping @Sendable () -> Date = { Date() },
         requestTimeout: TimeInterval = 15, eventIdleTimeout: TimeInterval = 45) {
        self.http = httpClient
        self.now = now
        self.requestTimeout = requestTimeout
        self.eventIdleTimeout = eventIdleTimeout
    }

    // MARK: 端点

    /// 切换连接目标。失败时旧端点也被清除（绝不继续向旧目标发已签名请求）。
    func configure(port: Int, credential: CoreAuthCredential, serverID: String) throws {
        do {
            let endpoint = try Self.makeEndpoint(port: port, credential: credential, serverID: serverID, now: now)
            lock.lock()
            slot = .ready(endpoint)
            lock.unlock()
        } catch {
            lock.lock()
            slot = .failed((error as? CoreTransportError) ?? .credentialInvalid)
            lock.unlock()
            throw error
        }
    }

    /// 清除端点：此后请求抛 `.notConfigured`。
    func invalidate() {
        lock.lock()
        slot = .unconfigured
        lock.unlock()
    }

    var port: Int? {
        lock.lock()
        defer { lock.unlock() }
        if case .ready(let endpoint) = slot { return endpoint.port }
        return nil
    }

    var isConfigured: Bool { port != nil }

    private func endpoint() throws -> Endpoint {
        lock.lock()
        defer { lock.unlock() }
        switch slot {
        case .ready(let endpoint): return endpoint
        case .unconfigured: throw CoreTransportError.notConfigured
        case .failed(let error): throw error
        }
    }

    private static func makeEndpoint(port: Int, credential: CoreAuthCredential, serverID: String,
                                     now: @escaping @Sendable () -> Date) throws -> Endpoint {
        guard CorePort.isValid(port) else { throw CoreTransportError.invalidPath("port \(port)") }
        return Endpoint(port: port, auth: try CoreAuthManager(credential: credential, serverID: serverID, now: now))
    }

    // MARK: REST

    func request(_ path: String, method: String, body: Data?) async throws -> Data {
        let endpoint = try endpoint()
        let method = try Self.normalize(method)
        if let body, body.count > Self.maxRequestBytes {
            throw CoreTransportError.requestTooLarge(limit: Self.maxRequestBytes)
        }
        var request = URLRequest(url: try Self.url(port: endpoint.port, path: path),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body, !body.isEmpty {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let authorized = try endpoint.auth.authorize(request, body: body)
        try Task.checkCancellation()

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await http.send(authorized.request)
        } catch {
            throw Self.map(error)
        }
        try endpoint.auth.verify(authorized, response: response, body: data)
        guard (200...299).contains(response.statusCode) else {
            throw CoreTransportError.http(status: response.statusCode, body: data)
        }
        return data
    }

    // MARK: SSE

    /// 核心事件流（`CoreAPI.eventsPath`）。迭代结束 = 连接已断开；错误经抛出。
    var events: AsyncThrowingStream<CoreEvent, Error> { events(path: CoreAPI.eventsPath) }

    func events(path: String) -> AsyncThrowingStream<CoreEvent, Error> {
        stream(path: path) { try JSONDecoder().decode(CoreEvent.self, from: $0) }
    }

    /// 原始帧只用于兼容仍需要无损字典的观察者，常规前端只用类型化快照。
    var frames: AsyncThrowingStream<(CoreStreamFrame, Data), Error> {
        stream(path: CoreAPI.eventsPath) { data in
            (try CoreLiveSnapshot.makeDecoder().decode(CoreStreamFrame.self, from: data), data)
        }
    }

    private func stream<Element: Sendable>(path: String, decode: @escaping @Sendable (Data) throws -> Element)
        -> AsyncThrowingStream<Element, Error> {
        AsyncThrowingStream(Element.self, bufferingPolicy: .bufferingNewest(512)) { continuation in
            let task = Task.detached { [self] in
                do {
                    try await pump(path: path) { payload in
                        guard let event = try? decode(payload) else { throw CoreTransportError.invalidEvent }
                        if case .terminated = continuation.yield(event) { return false }
                        return true
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func pump(path: String, deliver: (Data) throws -> Bool) async throws {
        let endpoint = try endpoint()
        var request = URLRequest(url: try Self.url(port: endpoint.port, path: path),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: eventIdleTimeout)
        request.httpMethod = "GET"
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let authorized = try endpoint.auth.authorize(request, body: nil)
        try Task.checkCancellation()

        let response: HTTPURLResponse
        let chunks: AsyncThrowingStream<Data, Error>
        do {
            (response, chunks) = try await http.stream(authorized.request)
        } catch {
            throw Self.map(error)
        }

        guard response.statusCode == 200 else {
            // 非 200 是普通 JSON 错误响应：读完（限长）后按 REST 规则校验证明。
            var body = Data()
            do {
                for try await chunk in chunks {
                    body.append(chunk)
                    if body.count > Self.maxErrorBodyBytes { throw CoreTransportError.invalidResponse("body too large") }
                }
            } catch {
                throw Self.map(error)
            }
            try endpoint.auth.verify(authorized, response: response, body: body)
            throw CoreTransportError.http(status: response.statusCode, body: body)
        }
        try endpoint.auth.verify(authorized, response: response, body: nil)
        guard response.value(forHTTPHeaderField: "Content-Type")?.lowercased().hasPrefix("text/event-stream") == true else {
            throw CoreTransportError.invalidResponse("not an event stream")
        }

        var parser = CoreSSEParser()
        do {
            for try await chunk in chunks {
                for payload in try parser.feed(chunk) {
                    guard try deliver(payload) else { throw CancellationError() }
                }
            }
        } catch {
            throw Self.map(error)
        }
    }

    // MARK: 辅助

    private static func normalize(_ method: String) throws -> String {
        do { return try CoreAuthWire.normalizeMethod(method) } catch { throw CoreTransportError.invalidMethod }
    }

    /// 固定 `http://127.0.0.1:<port>` + 已校验的管理路径；`CoreAuthWire.target(for:)` 必须与原路径逐字相同，
    /// 保证签名的目标就是请求行里的目标。
    private static func url(port: Int, path: String) throws -> URL {
        guard CoreAPI.isManagementTarget(path),
              (try? CoreAuthWire.validateTarget(path)) != nil,
              let url = URL(string: "http://127.0.0.1:\(port)\(path)"),
              url.host == "127.0.0.1", url.port == port,
              CoreAuthWire.target(for: url) == path else {
            throw CoreTransportError.invalidPath(String(path.prefix(120)))
        }
        return url
    }

    private static func map(_ error: Error) -> Error {
        if error is CancellationError || error is CoreTransportError { return error }
        if let parse = error as? CoreSSEParser.ParseError, parse == .eventTooLarge {
            return CoreTransportError.invalidResponse("event too large")
        }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled { return CancellationError() }
            return CoreTransportError.unreachable(describe(urlError))
        }
        return CoreTransportError.unreachable(String(describing: type(of: error)))
    }

    private static func describe(_ error: URLError) -> String {
        switch error.code {
        case .cannotConnectToHost: return "连接被拒绝（核心未运行或端口不对）"
        case .timedOut: return "连接超时"
        case .networkConnectionLost: return "连接中断"
        case .cannotFindHost, .dnsLookupFailed: return "无法解析本机地址"
        case .notConnectedToInternet: return "网络不可用"
        default: return "网络错误（\(error.code.rawValue)）"
        }
    }
}

// MARK: - 凭据来源

enum CoreCredentialError: Error, LocalizedError, Equatable, Sendable {
    /// 私有目录或凭据文件不存在。
    case missing(String)
    /// 目录/文件的属主、权限、符号链接等不安全。
    case unsafe(String)
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .missing(let what): return "未找到核心认证凭据（\(what)）"
        case .unsafe(let detail): return "核心认证凭据存放位置不安全：\(detail)"
        case .invalid(let detail): return "核心认证凭据无效：\(detail)"
        }
    }
}

protocol CoreCredentialProviding: Sendable {
    func credential(for mode: CoreMode, port: Int) throws -> CoreAuthCredential
    func sessionCredential(for mode: CoreMode, port: Int, transport: CoreTransport) async throws -> CoreAuthCredential
}

extension CoreCredentialProviding {
    func sessionCredential(for mode: CoreMode, port: Int, transport: CoreTransport) async throws -> CoreAuthCredential {
        try credential(for: mode, port: port)
    }
}

/// 仅托管模式可读本账户的私有凭据。连接模式每次从回环端口取得临时凭据，不读写磁盘。
struct CoreUserCredentialStore: CoreCredentialProviding {
    let directory: URL

    func sessionCredential(for mode: CoreMode, port: Int, transport: CoreTransport) async throws -> CoreAuthCredential {
        if mode == .connect { return try await transport.connectCredential(port: port) }
        return try credential(for: .local, port: port)
    }

    init(directory: URL = CoreUserCredentialStore.defaultDirectory()) {
        self.directory = directory
    }

    /// `~/Library/Application Support/EZSwitch/auth`。纯路径计算。
    static func defaultDirectory() -> URL {
        ConfigStore.clientAnchorURL().deletingLastPathComponent().appendingPathComponent("auth", isDirectory: true)
    }

    func credential(for mode: CoreMode, port: Int) throws -> CoreAuthCredential {
        do {
            guard mode == .local, let store = try CoreAuthPrivateDirectory.open(directory) else {
                throw CoreCredentialError.missing("认证目录尚不存在")
            }
            return try Self.local(in: store)
        } catch let error as CoreCredentialError {
            throw error
        } catch let error as CoreAuthError {
            switch error {
            case .unsafeStorage(let detail): throw CoreCredentialError.unsafe(detail)
            case .malformed: throw CoreCredentialError.invalid("文件格式不正确")
            default: throw CoreCredentialError.invalid("无法读取凭据")
            }
        }
    }

    private static func local(in store: CoreAuthPrivateDirectory) throws -> CoreAuthCredential {
        guard let credential = try store.loadCredential(named: CoreAuthService.localCredentialFile) else {
            throw CoreCredentialError.missing("核心尚未生成本机凭据")
        }
        guard credential.keyID == CoreAuthCredential.localKeyID else {
            throw CoreCredentialError.invalid("本机凭据的密钥标识不是 local")
        }
        return credential
    }
}
