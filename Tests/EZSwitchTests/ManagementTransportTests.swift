import Darwin
import Dispatch
import Foundation
import NIOCore
import NIOHTTP1
import Testing
@testable import EZSwitch

// MARK: - 夹具（全部 file-private，避免与其他 suite 冲突）

/// 上游探针：任何经 `Forwarder` 发往上游的请求都会被计数并立即回 200。
/// 管理命名空间的测试以「计数为 0」证明它从不进入模型转发路径；绝不触网。
private final class ManagementUpstreamProbe: URLProtocol {
    private static let lock = NSLock()
    private static var count = 0

    static func reset() { lock.lock(); count = 0; lock.unlock() }
    static var requestCount: Int { lock.lock(); defer { lock.unlock() }; return count }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock(); Self.count += 1; Self.lock.unlock()
        guard let url = request.url else { return }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(
            #"{"id":"c","choices":[],"usage":{"prompt_tokens":1,"completion_tokens":1}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ManagementRequest] = []
    func append(_ request: ManagementRequest) { lock.lock(); storage.append(request); lock.unlock() }
    var items: [ManagementRequest] { lock.lock(); defer { lock.unlock() }; return storage }
}

private func waitUntil(timeout: TimeInterval = 5, _ condition: @Sendable () -> Bool) async -> Bool {
    let deadline = DispatchTime.now() + .milliseconds(Int(timeout * 1000))
    while DispatchTime.now() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

/// 阻塞式 socket 读写放到全局队列，避免占住协作线程池而饿死 handler 任务。
private func blocking<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(returning: work()) }
    }
}

private struct RawResponse: Sendable {
    var status: Int
    var headerLines: [String]
    var body: Data

    var bodyText: String { String(decoding: body, as: UTF8.self) }

    /// 大小写不敏感地取某个头的全部取值（每行一个）。
    func values(_ name: String) -> [String] {
        headerLines.compactMap { line in
            guard let colon = line.firstIndex(of: ":"),
                  line[..<colon].lowercased() == name.lowercased() else { return nil }
            return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
    }

    static func parse(_ data: Data) -> RawResponse? {
        guard let split = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<split.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let statusParts = lines.removeFirst().split(separator: " ")
        guard statusParts.count >= 2, let status = Int(statusParts[1]) else { return nil }
        var body = Data(data[split.upperBound...])
        let chunked = lines.contains { $0.lowercased().hasPrefix("transfer-encoding:") && $0.lowercased().contains("chunked") }
        if chunked { body = decodeChunked(body) }
        return RawResponse(status: status, headerLines: lines, body: body)
    }

    private static func decodeChunked(_ data: Data) -> Data {
        var out = Data()
        var index = data.startIndex
        let crlf = Data("\r\n".utf8)
        while let lineEnd = data.range(of: crlf, in: index..<data.endIndex) {
            let sizeText = String(decoding: data[index..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map(String.init) ?? ""
            guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16), size > 0 else { break }
            let start = lineEnd.upperBound
            guard let end = data.index(start, offsetBy: size, limitedBy: data.endIndex) else {
                out.append(data[start...]) // 截断：保留已到达部分
                break
            }
            out.append(data[start..<end])
            index = data.index(end, offsetBy: 2, limitedBy: data.endIndex) ?? data.endIndex
        }
        return out
    }
}

/// 最小原始 TCP 客户端：能精确控制 Host / Origin / 分块，并产生真实 FIN（触发服务端 channelInactive）。
private final class RawSocketClient: @unchecked Sendable {
    private var fd: Int32 = -1
    private(set) var received = Data()

    private enum Chunk { case data, eof, timeout }

    /// `receiveBuffer` 在 connect 前设置，用小接收窗口让「客户端不读」更快地反压到服务端。
    init?(port: Int, receiveBuffer: Int32? = nil) {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        if var size = receiveBuffer {
            setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        }
        var noSigPipe: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { Darwin.close(descriptor); return nil }
        var timeout = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var sendTimeout = timeval(tv_sec: 10, tv_usec: 0)   // 上传大 body 时防止永久阻塞
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
        fd = descriptor
    }

    deinit { close() }

    func send(_ data: Data) {
        guard fd >= 0 else { return }
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if written > 0 { offset += written } else if written < 0, errno == EINTR { continue } else { return }
            }
        }
    }

    private func readChunk(keep: Bool = true) -> Chunk {
        guard fd >= 0 else { return .eof }
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        let count = Darwin.read(fd, &buffer, buffer.count)
        if count > 0 {
            if keep { received.append(contentsOf: buffer[0..<count]) }
            return .data
        }
        if count == 0 { return .eof }
        if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return .timeout }
        return .eof // ECONNRESET 等：连接已断
    }

    /// 读到 `marker`（含此前已收到的字节）为止；超时或对端先关闭则返回 false。
    func readUntil(_ marker: String, timeout: TimeInterval) -> Bool {
        let needle = Data(marker.utf8)
        let deadline = DispatchTime.now() + .milliseconds(Int(timeout * 1000))
        while true {
            if received.range(of: needle) != nil { return true }
            guard DispatchTime.now() < deadline else { return false }
            if readChunk() == .eof { return received.range(of: needle) != nil }
        }
    }

    /// 读到对端关闭或超时。返回是否观察到关闭（EOF / RST）。
    @discardableResult
    func readToEnd(timeout: TimeInterval) -> Bool {
        let deadline = DispatchTime.now() + .milliseconds(Int(timeout * 1000))
        while DispatchTime.now() < deadline {
            if readChunk() == .eof { return true }
        }
        return false
    }

    /// 丢弃式读取至少 `bytes` 字节（用于释放反压）。返回实际读取量。
    func drain(atLeast bytes: Int, timeout: TimeInterval) -> Int {
        var total = 0
        let deadline = DispatchTime.now() + .milliseconds(Int(timeout * 1000))
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while total < bytes, DispatchTime.now() < deadline, fd >= 0 {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 { total += count } else if count == 0 { break }
            else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { break }
        }
        return total
    }

    func close() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }
}

private func httpRequest(_ method: String = "GET", _ path: String, host: String? = "127.0.0.1",
                         headers: [String] = [], body: Data? = nil) -> Data {
    var lines = ["\(method) \(path) HTTP/1.1"]
    if let host { lines.append("Host: \(host)") }
    lines.append("Connection: close")
    lines += headers
    if let body { lines.append("Content-Length: \(body.count)") }
    var data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    if let body { data.append(body) }
    return data
}

private func exchange(port: Int, _ request: Data, timeout: TimeInterval = 5) async -> RawResponse? {
    await blocking {
        guard let client = RawSocketClient(port: port) else { return nil }
        client.send(request)
        client.readToEnd(timeout: timeout)
        return RawResponse.parse(client.received)
    }
}

private func jsonObject(_ data: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

private func startServer(management: ManagementHandler?, limits: ManagementLimits = .standard,
                         withModel: Bool = false) throws -> (server: RouterServer, port: Int) {
    ManagementUpstreamProbe.reset()
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ManagementUpstreamProbe.self]
    configuration.connectionProxyDictionary = [:]
    let router = Router()
    if withModel {
        let remote = RemoteModel(id: UUID(), name: "Probe · model-a", apiKey: "test-key", model: "model-a",
                                 extraHeaders: [:], apiEndpoints: .all(baseURL: "https://probe.invalid/v1"))
        let fake = FakeModel(id: UUID(), fakeModelID: "main", displayName: "main", remoteID: remote.id)
        router.update(AppConfig(port: 0, remotes: [remote], fakes: [fake]))
    }
    let server = RouterServer(router: router, activityStore: nil,
                              session: URLSession(configuration: configuration), management: management)
    server.managementLimits = limits
    try server.start(port: 0)
    guard let port = server.boundPort, port > 0 else {
        server.stop()
        throw NSError(domain: "ManagementTransportTests", code: 1)
    }
    return (server, port)
}

private func okJSON(_ text: String = #"{"ok":true}"#) -> ManagementResponse {
    .json(200, Data(text.utf8))
}

// MARK: - 测试

@Suite("Management transport", .serialized)
struct ManagementTransportTests {

    // MARK: 纯函数

    @Test func namespaceMatchesExactPathOnly() {
        for uri in ["/api/v1", "/api/v1/", "/api/v1/usage", "/api/v1?x=1", "/api/v1/a/b?y=/api/v1"] {
            #expect(ManagementTransport.isManagementURI(uri), "\(uri)")
        }
        for uri in ["/api/v10", "/api/v1x/models", "/api/v", "/x/api/v1/models", "/API/V1/models",
                    "//api/v1/models", "/v1/models", "/models?next=/api/v1/x", "/"] {
            #expect(!ManagementTransport.isManagementURI(uri), "\(uri)")
        }
    }

    @Test func loopbackHostParsing() {
        for host in ["127.0.0.1", "127.0.0.1:8080", "127.8.9.10:1", "localhost", "LOCALHOST:65535",
                     "[::1]", "[::1]:3000", " localhost "] {
            #expect(ManagementTransport.isLoopbackHost(host), "\(host)")
        }
        for host in ["", "localhost:", "localhost:0", "localhost:65536", "localhost:80:90", "::1", "[::1]x",
                     "128.0.0.1", "127.0.0.1.evil.com", "evil.com", "a@localhost", "127.0.0.256",
                     "0.0.0.0", "[::2]", "localhost.", "localhost:port"] {
            #expect(!ManagementTransport.isLoopbackHost(host), "\(host)")
        }
    }

    @Test func admissionRejectsRebindingAndBrowserTraffic() {
        func headers(_ pairs: [(String, String)]) -> HTTPHeaders {
            var result = HTTPHeaders()
            for (name, value) in pairs { result.add(name: name, value: value) }
            return result
        }
        #expect(ManagementTransport.admission(headers([("Host", "127.0.0.1:1")])) == nil)
        #expect(ManagementTransport.admission(headers([("Host", "127.0.0.1"), ("Sec-Fetch-Site", "none")])) == nil)
        #expect(ManagementTransport.admission(headers([])) == .host)
        #expect(ManagementTransport.admission(headers([("Host", "evil.example")])) == .host)
        #expect(ManagementTransport.admission(headers([("Host", "127.0.0.1"), ("Host", "127.0.0.1")])) == .host)
        #expect(ManagementTransport.admission(headers([("Host", "127.0.0.1"), ("Origin", "null")])) == .origin)
        #expect(ManagementTransport.admission(headers([("Host", "127.0.0.1"), ("Origin", "http://a.b")])) == .origin)
        #expect(ManagementTransport.admission(headers([("Host", "127.0.0.1"), ("Sec-Fetch-Site", "same-origin")])) == .origin)
        #expect(ManagementTransport.admission(headers([("Host", "127.0.0.1"), ("Sec-Fetch-Site", "cross-site")])) == .origin)
    }

    @Test func sseFrameSplitsEveryLineBreakIntoDataFields() throws {
        func frame(_ text: String) -> String? {
            ManagementTransport.sseFrame(Data(text.utf8)).map { String(decoding: $0, as: UTF8.self) }
        }
        #expect(frame(#"{"a":1}"#) == "data: {\"a\":1}\n\n")
        #expect(frame("{\"a\":1}\n") == "data: {\"a\":1}\n\n")           // 尾部换行被裁掉
        #expect(frame("x\nevent: pwn\nid: 9") == "data: x\ndata: event: pwn\ndata: id: 9\n\n")
        #expect(frame("a\r\nb\rc") == "data: a\ndata: b\ndata: c\n\n")
        #expect(frame("a\n\nb") == "data: a\ndata: \ndata: b\n\n")
        #expect(frame("") == nil)
        #expect(frame("\n\r\n") == nil)
    }

    @Test func extraHeadersAreRestrictedToServerProof() {
        let proof = ManagementTransport.serverProofHeaderName
        #expect(proof == "X-EZS-Server-Proof")

        // 名字大小写不敏感，输出使用规范大小写；其余头一律丢弃。
        let mixed = ManagementTransport.sanitizedExtraHeaders([
            "x-ezs-server-proof": "abc.DEF-123=",
            "Set-Cookie": "a=b", "Content-Length": "1", "Transfer-Encoding": "chunked",
            "Connection": "keep-alive", "X-Other": "1",
        ])
        #expect(mixed.count == 1)
        #expect(mixed.first?.name == proof)
        #expect(mixed.first?.value == "abc.DEF-123=")

        #expect(ManagementTransport.sanitizedExtraHeaders([:]).isEmpty)
        #expect(ManagementTransport.sanitizedExtraHeaders(["Set-Cookie": "a=b"]).isEmpty)

        // 名字伪装：不匹配即丢弃。
        for name in ["X-EZS-Server-Proof ", " X-EZS-Server-Proof", "X-EZS-Server-Proof\r\nX-Evil", "X-EZS-Server-Proof:",
                     "X-EZS-Server-Proofs", "EZS-Server-Proof"] {
            #expect(ManagementTransport.sanitizedExtraHeaders([name: "v"]).isEmpty, "\(name.debugDescription)")
        }

        // 值非法：换行注入、NUL、控制字符、首尾空白、非 ASCII、空、超长。
        for value in ["", "ok\r\nSet-Cookie: pwn=1", "a\nb", "a\rb", "a\u{0}b", "a\tb", " lead", "trail ", "é", "a\u{7F}b",
                      String(repeating: "x", count: ManagementTransport.maxExtraHeaderValueBytes + 1)] {
            #expect(ManagementTransport.sanitizedExtraHeaders([proof: value]).isEmpty, "\(value.debugDescription)")
        }
        let longest = String(repeating: "x", count: ManagementTransport.maxExtraHeaderValueBytes)
        #expect(ManagementTransport.sanitizedExtraHeaders([proof: longest]).first?.value == longest)
        #expect(ManagementTransport.sanitizedExtraHeaders([proof: "v1; kid=k 1; sig=AbC+/="]).count == 1) // 内部空格合法

        // 同一头多种大小写 → 歧义，全部丢弃（字典顺序不确定，不能择一）。
        #expect(ManagementTransport.sanitizedExtraHeaders(["X-EZS-Server-Proof": "a", "x-ezs-server-proof": "b"]).isEmpty)
    }

    // MARK: 管理 / 模型隔离

    @Test func managementAndModelNamespacesNeverCross() async throws {
        let log = RequestLog()
        let (server, port) = try startServer(management: { request in
            log.append(request)
            return okJSON(#"{"management":true}"#)
        }, withModel: true)
        defer { server.stop() }

        // 模型入口：本地伪造的 /v1/models，不进管理 handler，也不触上游。
        let modelsResult = await exchange(port: port, httpRequest("GET", "/v1/models"))
        let models = try #require(modelsResult)
        #expect(models.status == 200)
        #expect(models.bodyText.contains("\"main\""))
        #expect(log.items.isEmpty)

        // 管理入口：`/models` 后缀规则对管理路径无效；handler 收到原样路径（含 query）。
        let mgmtResult = await exchange(port: port, httpRequest("GET", "/api/v1/models?x=1"))
        let mgmt = try #require(mgmtResult)
        #expect(mgmt.status == 200)
        #expect(mgmt.bodyText == #"{"management":true}"#)
        #expect(log.items.map(\.path) == ["/api/v1/models?x=1"])

        // 管理路径下即使形如模型转发（/chat/completions + 已存在的 fake model）也绝不进模型入口。
        let chatBody = Data(#"{"model":"main","stream":false}"#.utf8)
        let mgmtChatResult = await exchange(port: port, httpRequest(
            "POST", "/api/v1/chat/completions", headers: ["Content-Type: application/json"], body: chatBody))
        let mgmtChat = try #require(mgmtChatResult)
        #expect(mgmtChat.bodyText == #"{"management":true}"#)
        #expect(log.items.count == 2)
        #expect(ManagementUpstreamProbe.requestCount == 0)

        // 前缀相近但不是管理命名空间：走模型入口，不触 handler。
        let lookalikeResult = await exchange(port: port, httpRequest("GET", "/api/v10/models"))
        let lookalike = try #require(lookalikeResult)
        #expect(lookalike.bodyText.contains("\"main\""))
        #expect(log.items.count == 2)

        // 模型转发照常：只触上游探针，不触 handler。
        let chatResult = await exchange(port: port, httpRequest(
            "POST", "/v1/chat/completions", headers: ["Content-Type: application/json"], body: chatBody))
        let chat = try #require(chatResult)
        #expect(chat.status == 200)
        #expect(ManagementUpstreamProbe.requestCount == 1)
        #expect(log.items.count == 2)
    }

    @Test func missingHandlerAnswers404WithoutFallingBackToModels() async throws {
        let (server, port) = try startServer(management: nil, withModel: true)
        defer { server.stop() }

        let missingResult = await exchange(port: port, httpRequest("GET", "/api/v1/models"))
        let missing = try #require(missingResult)
        #expect(missing.status == 404)
        let error = jsonObject(missing.body)?["error"] as? [String: Any]
        #expect(error?["code"] as? String == "not_found")
        #expect(!missing.bodyText.contains("\"main\""))
        #expect(ManagementUpstreamProbe.requestCount == 0)

        let modelsResult = await exchange(port: port, httpRequest("GET", "/v1/models"))
        let models = try #require(modelsResult)
        #expect(models.status == 200)
        #expect(models.bodyText.contains("\"main\""))
    }

    @Test func rejectsNonLoopbackHostAndBrowserOriginsBeforeHandler() async throws {
        let log = RequestLog()
        let (server, port) = try startServer(management: { log.append($0); return okJSON() })
        defer { server.stop() }

        func code(of response: RawResponse) -> String? {
            (jsonObject(response.body)?["error"] as? [String: Any])?["code"] as? String
        }
        let cases: [(Data, String)] = [
            (httpRequest("GET", "/api/v1/x", host: "evil.example"), "forbidden_host"),
            (httpRequest("GET", "/api/v1/x", host: nil), "forbidden_host"),
            (httpRequest("GET", "/api/v1/x", host: "127.0.0.1", headers: ["Host: 127.0.0.1"]), "forbidden_host"),
            (httpRequest("GET", "/api/v1/x", headers: ["Origin: http://evil.example"]), "forbidden_origin"),
            (httpRequest("GET", "/api/v1/x", headers: ["Origin: null"]), "forbidden_origin"),
            (httpRequest("GET", "/api/v1/x", headers: ["Sec-Fetch-Site: cross-site"]), "forbidden_origin"),
        ]
        for (request, expected) in cases {
            let result = await exchange(port: port, request)
            let response = try #require(result)
            #expect(response.status == 403)
            #expect(code(of: response) == expected)
        }
        #expect(log.items.isEmpty)

        // 合法：带端口的 localhost、Sec-Fetch-Site: none。
        let okResult = await exchange(port: port, httpRequest("GET", "/api/v1/x", host: "localhost:1234",
                                                              headers: ["Sec-Fetch-Site: none"]))
        let ok = try #require(okResult)
        #expect(ok.status == 200)
        #expect(log.items.count == 1)
    }

    // MARK: 基本响应与签名头

    @Test func jsonResponseCarriesFramingHeadersButNoProof() async throws {
        let log = RequestLog()
        let (server, port) = try startServer(management: { request in
            log.append(request)
            return .json(201, Data(#"{"created":true}"#.utf8))
        })
        defer { server.stop() }

        let body = Data(#"{"k":"v"}"#.utf8)
        let result = await exchange(port: port, httpRequest(
            "POST", "/api/v1/things?a=%20b", headers: ["X-Dup: 1", "X-Dup: 2", "Content-Type: application/json"], body: body))
        let response = try #require(result)
        #expect(response.status == 201)
        #expect(response.bodyText == #"{"created":true}"#)
        #expect(response.values("content-type") == ["application/json"])
        #expect(response.values("content-length") == ["\(response.body.count)"])
        #expect(response.values("connection") == ["close"])
        #expect(response.values("cache-control") == ["no-store"])
        #expect(response.values("x-content-type-options") == ["nosniff"])
        #expect(response.values("x-ezs-server-proof").isEmpty)

        let seen = try #require(log.items.first)
        #expect(seen.method == "POST")
        #expect(seen.path == "/api/v1/things?a=%20b")      // query 原样保留，未解码
        #expect(seen.body == body)
        #expect(seen.headers["content-type"] == "application/json")
        #expect(seen.headers["x-dup"] == "1, 2")             // 重复头合并，key 小写
    }

    @Test func signedJSONEmitsOnlyTheWhitelistedProofHeader() async throws {
        let (server, port) = try startServer(management: { request in
            switch request.path {
            case "/api/v1/signed":
                return .signedJSON(200, Data(#"{"signed":true}"#.utf8), [
                    "x-ezs-server-proof": "sig-123",
                    "Set-Cookie": "session=pwn", "Content-Length": "999", "Transfer-Encoding": "chunked",
                    "Connection": "keep-alive", "X-Other": "1",
                ])
            case "/api/v1/injected":
                return .signedJSON(200, Data(#"{"signed":true}"#.utf8), [
                    "X-EZS-Server-Proof": "ok\r\nSet-Cookie: pwn=1",
                ])
            case "/api/v1/empty":
                return .signedJSON(204, Data(), ["X-EZS-Server-Proof": "sig-204"])
            default:
                return .signedJSON(200, Data(#"{"signed":true}"#.utf8), [:])
            }
        })
        defer { server.stop() }

        let signedResult = await exchange(port: port, httpRequest("GET", "/api/v1/signed"))
        let signed = try #require(signedResult)
        #expect(signed.status == 200)
        #expect(signed.bodyText == #"{"signed":true}"#)
        #expect(signed.headerLines.contains("X-EZS-Server-Proof: sig-123"))    // 规范大小写原样上线
        #expect(signed.values("x-ezs-server-proof") == ["sig-123"])            // 且只出现一次
        #expect(signed.values("set-cookie").isEmpty)
        #expect(signed.values("x-other").isEmpty)
        #expect(signed.values("content-length") == ["\(signed.body.count)"])   // 未被覆盖
        #expect(signed.values("transfer-encoding").isEmpty)
        #expect(signed.values("connection") == ["close"])

        // CRLF 注入：该头被整体丢弃，既无签名头也无注入头，正文照常。
        let injectedResult = await exchange(port: port, httpRequest("GET", "/api/v1/injected"))
        let injected = try #require(injectedResult)
        #expect(injected.status == 200)
        #expect(injected.bodyText == #"{"signed":true}"#)
        #expect(injected.values("x-ezs-server-proof").isEmpty)
        #expect(injected.values("set-cookie").isEmpty)

        // 无附加头：与 .json 等价。
        let plainResult = await exchange(port: port, httpRequest("GET", "/api/v1/plain"))
        let plain = try #require(plainResult)
        #expect(plain.status == 200)
        #expect(plain.values("x-ezs-server-proof").isEmpty)

        // 204 无 body 仍带签名头；HEAD 带签名头与 content-length 但无 body。
        let emptyResult = await exchange(port: port, httpRequest("GET", "/api/v1/empty"))
        let empty = try #require(emptyResult)
        #expect(empty.status == 204)
        #expect(empty.values("x-ezs-server-proof") == ["sig-204"])
        #expect(empty.values("content-length").isEmpty)
        let headResult = await exchange(port: port, httpRequest("HEAD", "/api/v1/signed"))
        let head = try #require(headResult)
        #expect(head.status == 200)
        #expect(head.values("x-ezs-server-proof") == ["sig-123"])
        #expect(head.values("content-length") == ["\(Data(#"{"signed":true}"#.utf8).count)"])
        #expect(head.body.isEmpty)
    }

    @Test func eventsAreFramedAsSSEAndSignedEventsCarryProof() async throws {
        let (server, port) = try startServer(management: { request in
            let stream = AsyncStream<Data> { continuation in
                continuation.yield(Data(#"{"n":1}"#.utf8))
                continuation.yield(Data("{\"n\":2}\nevent: pwn".utf8))   // 换行不得伪造 SSE 字段
                continuation.yield(Data())                                 // 空载荷被跳过
                continuation.yield(Data(#"{"n":3}"#.utf8))
                continuation.finish()
            }
            if request.path == "/api/v1/signed-events" {
                return .signedEvents(stream, ["X-EZS-Server-Proof": "evt-sig", "X-Forwarded-For": "1.2.3.4"])
            }
            return .events(stream)
        })
        defer { server.stop() }

        let expectedBody = "data: {\"n\":1}\n\ndata: {\"n\":2}\ndata: event: pwn\n\ndata: {\"n\":3}\n\n"

        let plainResult = await exchange(port: port, httpRequest("GET", "/api/v1/events"))
        let plain = try #require(plainResult)
        #expect(plain.status == 200)
        #expect(plain.values("content-type") == ["text/event-stream; charset=utf-8"])
        #expect(plain.values("transfer-encoding") == ["chunked"])
        #expect(plain.values("content-length").isEmpty)
        #expect(plain.values("x-ezs-server-proof").isEmpty)
        #expect(plain.bodyText == expectedBody)

        let signedResult = await exchange(port: port, httpRequest("GET", "/api/v1/signed-events"))
        let signed = try #require(signedResult)
        #expect(signed.status == 200)
        #expect(signed.headerLines.contains("X-EZS-Server-Proof: evt-sig"))
        #expect(signed.values("x-ezs-server-proof") == ["evt-sig"])
        #expect(signed.values("x-forwarded-for").isEmpty)
        #expect(signed.values("content-type") == ["text/event-stream; charset=utf-8"])
        #expect(signed.bodyText == expectedBody)

        let headResult = await exchange(port: port, httpRequest("HEAD", "/api/v1/signed-events"))
        let head = try #require(headResult)
        #expect(head.status == 200)
        #expect(head.values("x-ezs-server-proof") == ["evt-sig"])
        #expect(head.body.isEmpty)
    }

    // MARK: body 上限

    @Test func oversizeBodiesGet413WithoutReachingTheHandler() async throws {
        var limits = ManagementLimits.standard
        limits.maxBodyBytes = 64
        limits.oversizeLinger = .seconds(2)
        let log = RequestLog()
        let (server, port) = try startServer(management: { log.append($0); return okJSON() }, limits: limits)
        defer { server.stop() }

        func code(of response: RawResponse) -> String? {
            (jsonObject(response.body)?["error"] as? [String: Any])?["code"] as? String
        }

        // 声明长度超限：不缓冲、不等 body 收完就 413；客户端仍在上传 4MiB 时宽限期保证 413 可读（不被 RST 吞掉）。
        let upload = Data(repeating: 0x61, count: 4 * 1024 * 1024)
        let declaredResult = await exchange(port: port, httpRequest("POST", "/api/v1/x", body: upload))
        let declared = try #require(declaredResult)
        #expect(declared.status == 413)
        #expect(code(of: declared) == "payload_too_large")

        // 分块上传累计超限（无 Content-Length）：同样 413。
        let chunkedResult: RawResponse? = await blocking {
            guard let client = RawSocketClient(port: port) else { return nil }
            client.send(httpRequest("POST", "/api/v1/x", headers: ["Transfer-Encoding: chunked"]))
            var chunk = Data("80\r\n".utf8)                       // 128 > 64
            chunk.append(Data(repeating: 0x61, count: 128))
            chunk.append(Data("\r\n0\r\n\r\n".utf8))
            client.send(chunk)
            client.readToEnd(timeout: 5)
            return RawResponse.parse(client.received)
        }
        let chunked = try #require(chunkedResult)
        #expect(chunked.status == 413)

        // 超限且 Host 非法：先 403（宽限期保证响应可读），handler 同样不被调用。
        let forbiddenResult = await exchange(port: port, httpRequest(
            "POST", "/api/v1/x", host: "evil.example", body: upload))
        let forbidden = try #require(forbiddenResult)
        #expect(forbidden.status == 403)
        #expect(log.items.isEmpty)

        // 恰好等于上限：放行。
        let exact = Data(repeating: 0x62, count: 64)
        let exactResult = await exchange(port: port, httpRequest("POST", "/api/v1/x", body: exact))
        let accepted = try #require(exactResult)
        #expect(accepted.status == 200)
        #expect(log.items.first?.body == exact)
    }

    // MARK: SSE 背压 / 慢客户端 / 断开

    @Test func eventStreamIsPulledOnlyAsFastAsTheClientReads() async throws {
        let pulls = Counter()
        let frame = Data(repeating: 0x61, count: 64 * 1024)
        let (server, port) = try startServer(management: { request in
            if request.path == "/api/v1/ping" { return okJSON(#"{"pong":true}"#) }
            // 拉模式流：每次下游 next() 才取一帧，因此 pulls 精确反映服务端的消费速度。
            return .events(AsyncStream<Data>(unfolding: { pulls.increment(); return frame }))
        }, withModel: true)
        defer { server.stop() }

        let client = try #require(RawSocketClient(port: port, receiveBuffer: 4096))
        defer { client.close() }
        client.send(httpRequest("GET", "/api/v1/stream"))
        let gotHead = await blocking { client.readUntil("\r\n\r\n", timeout: 5) }
        #expect(gotHead)

        // 客户端停止读取：服务端的拉取在内核缓冲写满后停住（有界且稳定），而不是无限缓冲。
        try await Task.sleep(nanoseconds: 700_000_000)
        let first = pulls.count
        try await Task.sleep(nanoseconds: 700_000_000)
        let second = pulls.count
        #expect(first >= 1)
        #expect(second == first, "client not reading: pulls must stall (\(first) -> \(second))")
        #expect(second < 400, "bounded by kernel buffers, got \(second) frames of 64KiB")

        // 一个被反压的 SSE 连接不影响别的管理请求或模型请求（每请求一连接）。
        let pingResult = await exchange(port: port, httpRequest("GET", "/api/v1/ping"))
        let ping = try #require(pingResult)
        #expect(ping.status == 200)
        let modelsResult = await exchange(port: port, httpRequest("GET", "/v1/models"))
        let models = try #require(modelsResult)
        #expect(models.status == 200)

        // 客户端恢复读取：反压解除，拉取继续推进。
        let drained = await blocking { client.drain(atLeast: 2 * 1024 * 1024, timeout: 5) }
        #expect(drained >= 2 * 1024 * 1024)
        let resumed = await waitUntil { pulls.count > second }
        #expect(resumed)

        // 客户端断开：服务端停止拉取。
        client.close()
        try await Task.sleep(nanoseconds: 500_000_000)
        let settled = pulls.count
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(pulls.count == settled, "no more pulls after disconnect")
    }

    @Test func stalledClientIsDroppedByWriteWatchdogAndProducerIsNotified() async throws {
        var limits = ManagementLimits.standard
        limits.writeStallTimeout = .milliseconds(300)
        let terminated = Flag()
        let (server, port) = try startServer(management: { _ in
            let stream = AsyncStream<Data> { continuation in
                let producer = Task {
                    let frame = Data(repeating: 0x61, count: 64 * 1024)
                    while !Task.isCancelled, !terminated.isSet {
                        continuation.yield(frame)
                        try? await Task.sleep(nanoseconds: 5_000_000)
                    }
                }
                continuation.onTermination = { _ in terminated.set(); producer.cancel() }
            }
            return .events(stream)
        }, limits: limits)
        defer { server.stop() }

        let client = try #require(RawSocketClient(port: port, receiveBuffer: 4096))
        defer { client.close() }
        client.send(httpRequest("GET", "/api/v1/stream"))
        let gotHead = await blocking { client.readUntil("\r\n\r\n", timeout: 5) }
        #expect(gotHead)

        // 客户端不再读取 → 写停滞超过 300ms → 服务端关连接并终止事件流（生产方清理订阅）。
        let cleaned = await waitUntil(timeout: 8) { terminated.isSet }
        #expect(cleaned, "slow client must trigger onTermination")
        // 连接确实被服务端关闭：排空缓冲后读到 EOF/RST。
        let closed = await blocking { client.readToEnd(timeout: 8) }
        #expect(closed)
    }

    @Test func clientDisconnectTerminatesTheEventStream() async throws {
        let terminated = Flag()
        let (server, port) = try startServer(management: { _ in
            .events(AsyncStream<Data> { continuation in
                continuation.onTermination = { _ in terminated.set() }
                continuation.yield(Data(#"{"n":1}"#.utf8))
            })
        })
        defer { server.stop() }

        let client = try #require(RawSocketClient(port: port))
        client.send(httpRequest("GET", "/api/v1/stream"))
        let gotFrame = await blocking { client.readUntil("data: {\"n\":1}", timeout: 5) }
        #expect(gotFrame)
        #expect(!terminated.isSet)

        client.close()   // 真实 FIN
        let cleaned = await waitUntil { terminated.isSet }
        #expect(cleaned, "disconnect must cancel consumption so the producer's onTermination fires")
    }

    @Test func disconnectWhileHandlerRunsCancelsItAndDropsTheResponse() async throws {
        let started = Flag()
        let handlerCancelled = Flag()
        let streamTerminated = Flag()
        let (server, port) = try startServer(management: { _ in
            started.set()
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 10_000_000) }
            handlerCancelled.set()
            return .events(AsyncStream<Data> { continuation in
                continuation.onTermination = { _ in streamTerminated.set() }
                continuation.yield(Data(#"{"late":true}"#.utf8))
            })
        })
        defer { server.stop() }

        let client = try #require(RawSocketClient(port: port))
        client.send(httpRequest("GET", "/api/v1/slow"))
        #expect(await waitUntil { started.isSet })

        client.close()
        #expect(await waitUntil { handlerCancelled.isSet }, "handler task must be cancelled on disconnect")
        #expect(await waitUntil { streamTerminated.isSet }, "late response must be dropped, not written")
    }

    @Test func stoppingTheServerTerminatesOpenEventStreams() async throws {
        let terminated = Flag()
        let (server, port) = try startServer(management: { _ in
            .events(AsyncStream<Data> { continuation in
                continuation.onTermination = { _ in terminated.set() }
                continuation.yield(Data(#"{"n":1}"#.utf8))
            })
        })
        var stopped = false
        defer { if !stopped { server.stop() } }

        let client = try #require(RawSocketClient(port: port))
        defer { client.close() }
        client.send(httpRequest("GET", "/api/v1/stream"))
        let gotFrame = await blocking { client.readUntil("data: {\"n\":1}", timeout: 5) }
        #expect(gotFrame)

        stopped = true
        await blocking { server.stop() }
        #expect(await waitUntil { terminated.isSet })
    }
}
