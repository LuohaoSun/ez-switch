import Foundation
import NIOCore
import NIOHTTP1

// MARK: - 管理传输层公共类型

/// 管理面处理器：由上层实现路由与鉴权，传输层只负责 HTTP/SSE 帧与入站防护。
/// 返回 404 表示「未注册」；传输层不解释路径，也不做鉴权。
typealias ManagementHandler = @Sendable (ManagementRequest) async -> ManagementResponse

/// 一次管理请求。`headers` 的 key 全部小写（重复头以 ", " 合并）；`path` 含 query（原样，未解码）。
struct ManagementRequest: Sendable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
}

/// 管理响应。`.events` 的每个 `Data` 是一条单行 JSON，传输层包装为 SSE `data: ...\n\n`。
///
/// `.signedJSON` / `.signedEvents` 与前两者语义相同，另带一组附加响应头 `[String: String]`。
/// 传输层只放行白名单头 `X-EZS-Server-Proof`（名字大小写不敏感，按规范大小写输出；见
/// `ManagementTransport.sanitizedExtraHeaders`）：其他名字、非法/超长的值、同名多写法歧义一律丢弃，
/// 因此 handler 无法借此覆盖 `content-length`/`transfer-encoding`/`connection` 等帧头或注入换行。
/// 签名头在响应头阶段一次性写出，`.signedEvents` 的签名因此只能覆盖请求上下文而非后续事件。
enum ManagementResponse: Sendable {
    case json(Int, Data)
    case events(AsyncStream<Data>)
    case signedJSON(Int, Data, [String: String])
    case signedEvents(AsyncStream<Data>, [String: String])
}

/// 传输层限额。默认值即生产值；测试通过 `RouterServer.managementLimits` 在 start 前覆盖。
struct ManagementLimits: Sendable {
    /// 请求 body 上限（字节）。超限回 413 并关闭连接。
    var maxBodyBytes: Int = 1 << 20
    /// 单次写出（含 SSE 单帧）允许的最长停滞时间；超时视为慢客户端，关闭连接并终止事件流。
    var writeStallTimeout: TimeAmount = .seconds(30)
    /// 超限 413 写出后，继续丢弃客户端剩余上传的宽限时间，避免关闭时 RST 吞掉响应。
    var oversizeLinger: TimeAmount = .seconds(2)

    static let standard = ManagementLimits()
}

// MARK: - 传输层

/// `/api/v1/` 命名空间的 HTTP 传输：与模型入口（`RequestProcessor`）完全隔离。
///
/// 隔离与防护：
/// - 命名空间只按「路径（不含 query）== /api/v1 或以 /api/v1/ 开头」精确判定，区分大小写；
///   `/api/v10`、`/x/api/v1` 等都不是管理路径。命中后绝不进入模型入口，后缀规则（/models、
///   /responses…）对其无效；未注入 handler 时一律 404。
/// - Host 必须是本机回环（127.0.0.0/8、localhost、[::1]，可带端口）且只能出现一次（防 DNS rebinding）。
/// - 任何 `Origin` 头（含 `null`）或非 `none` 的 `Sec-Fetch-Site` 一律 403（防浏览器跨域/CSRF）。
/// - body 上限 `limits.maxBodyBytes`，超限不缓冲、回 413。
/// - 每个管理请求一条连接、响应后关闭（`connection: close`），互不影响；仍走连接内的串行队列，
///   所以不会与同连接上的模型响应交错。
/// - SSE：逐帧等待写完成再拉取下一条（背压）；单次写停滞超时即关连接；客户端断开/写失败时
///   取消消费，`AsyncStream` 的 `onTermination` 随之触发，由生产方清理订阅。
/// - 签名头：`.signedJSON` / `.signedEvents` 只允许附加 `X-EZS-Server-Proof`（白名单），见
///   `sanitizedExtraHeaders`；传输层自己生成的 403/404/413 不带签名头。
/// - 鉴权不在此处，由 handler 自行实现。
struct ManagementTransport: Sendable {
    static let namespace = "/api/v1"

    /// 唯一允许附加的响应头（输出时使用此规范大小写）。
    static let serverProofHeaderName = "X-EZS-Server-Proof"
    /// 附加头值的字节上限（足够容纳 base64 签名 + 时间戳/密钥 ID）。
    static let maxExtraHeaderValueBytes = 1024

    let handler: ManagementHandler?
    let limits: ManagementLimits

    init(handler: ManagementHandler? = nil, limits: ManagementLimits = .standard) {
        self.handler = handler
        self.limits = limits
    }

    // MARK: 判定

    /// 请求目标是否属于管理命名空间。只看 query 之前的原始路径。
    static func isManagementURI(_ uri: String) -> Bool {
        let path = uri.prefix(while: { $0 != "?" })
        return path == namespace || path.hasPrefix(namespace + "/")
    }

    enum Rejection: Equatable {
        case host
        case origin

        var code: String {
            switch self {
            case .host: return "forbidden_host"
            case .origin: return "forbidden_origin"
            }
        }

        var message: String {
            switch self {
            case .host: return "Host must be a loopback address"
            case .origin: return "cross-origin or browser requests are not allowed"
            }
        }
    }

    /// 入站准入：Host 回环 + 拒绝浏览器 Origin / 跨站。
    static func admission(_ headers: HTTPHeaders) -> Rejection? {
        let hosts = headers["host"]
        guard hosts.count == 1, isLoopbackHost(hosts[0]) else { return .host }
        if headers.contains(name: "origin") { return .origin }
        for value in headers["sec-fetch-site"]
        where value.trimmingCharacters(in: .whitespaces).lowercased() != "none" {
            return .origin
        }
        return nil
    }

    /// `Host` 头是否本机回环：127.0.0.0/8、localhost、[::1]，可带 1...65535 端口。
    static func isLoopbackHost(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !value.isEmpty else { return false }
        let hostPart: Substring
        let portPart: Substring?
        if value.hasPrefix("[") {
            guard let close = value.firstIndex(of: "]") else { return false }
            hostPart = value[value.index(after: value.startIndex)..<close]
            let rest = value[value.index(after: close)...]
            if rest.isEmpty {
                portPart = nil
            } else if rest.hasPrefix(":") {
                portPart = rest.dropFirst()
            } else {
                return false
            }
            return (hostPart == "::1" || hostPart == "0:0:0:0:0:0:0:1") && isValidPort(portPart)
        }
        let pieces = value.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        switch pieces.count {
        case 1: hostPart = pieces[0]; portPart = nil
        case 2: hostPart = pieces[0]; portPart = pieces[1]
        default: return false
        }
        guard isValidPort(portPart) else { return false }
        return hostPart == "localhost" || isLoopbackIPv4(hostPart)
    }

    private static func isValidPort(_ port: Substring?) -> Bool {
        guard let port else { return true }
        guard (1...5).contains(port.count), port.allSatisfy({ $0.isASCII && $0.isNumber }),
              let number = Int(port) else { return false }
        return (1...65535).contains(number)
    }

    private static func isLoopbackIPv4(_ host: Substring) -> Bool {
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        var values: [Int] = []
        for octet in octets {
            guard (1...3).contains(octet.count), octet.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let n = Int(octet), n <= 255 else { return false }
            values.append(n)
        }
        return values[0] == 127
    }

    /// 重复头以 ", " 合并，key 小写。
    static func lowercasedHeaders(_ headers: HTTPHeaders) -> [String: String] {
        var result: [String: String] = [:]
        for (name, value) in headers {
            let key = name.lowercased()
            if let existing = result[key] {
                result[key] = existing + ", " + value
            } else {
                result[key] = value
            }
        }
        return result
    }

    /// 把一条事件载荷包装为 SSE 帧。载荷按 `\n` / `\r\n` / `\r` 拆成多行 `data:`，杜绝换行注入
    /// 伪造 `event:`/`id:` 字段；客户端按规范以 `\n` 重新拼接，内容无损。空载荷返回 nil。
    static func sseFrame(_ payload: Data) -> Data? {
        var bytes = Array(payload)
        while let last = bytes.last, last == 0x0A || last == 0x0D { bytes.removeLast() }
        guard !bytes.isEmpty else { return nil }
        let prefix = Array("data: ".utf8)
        var out = Data()
        out.reserveCapacity(bytes.count + prefix.count + 4)
        var lineStart = 0
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x0A || byte == 0x0D {
                out.append(contentsOf: prefix)
                out.append(contentsOf: bytes[lineStart..<index])
                out.append(0x0A)
                if byte == 0x0D, index + 1 < bytes.count, bytes[index + 1] == 0x0A { index += 1 }
                lineStart = index + 1
            }
            index += 1
        }
        out.append(contentsOf: prefix)
        out.append(contentsOf: bytes[lineStart..<bytes.count])
        out.append(0x0A)
        out.append(0x0A)
        return out
    }

    // MARK: 附加响应头（白名单）

    /// 过滤 handler 提供的附加响应头，只返回可安全写出的部分：
    /// - 名字（仅 ASCII，大小写不敏感）必须是 `X-EZS-Server-Proof`，输出时使用规范大小写；
    /// - 值必须非空、≤ `maxExtraHeaderValueBytes`、仅可见 ASCII 与内部空格（无 CR/LF/NUL/TAB/非 ASCII），
    ///   首尾不得为空格；
    /// - 同一头出现多种大小写写法视为歧义，全部丢弃（字典遍历顺序不确定，不能择一）。
    /// 被丢弃的头只记录数量，不记录名字与值，避免日志注入或泄漏签名材料。
    static func sanitizedExtraHeaders(_ extra: [String: String]) -> [(name: String, value: String)] {
        guard !extra.isEmpty else { return [] }
        let allowed = serverProofHeaderName.lowercased()
        var candidates: [String] = []
        var dropped = 0
        for (name, value) in extra {
            if name.utf8.allSatisfy({ $0 < 0x80 }), name.lowercased() == allowed {
                candidates.append(value)
            } else {
                dropped += 1
            }
        }
        var result: [(name: String, value: String)] = []
        if candidates.count == 1, isValidExtraHeaderValue(candidates[0]) {
            result.append((serverProofHeaderName, candidates[0]))
        } else {
            dropped += candidates.count
        }
        if dropped > 0 {
            Log.shared.log("management: dropped \(dropped) disallowed response header(s)")
        }
        return result
    }

    static func isValidExtraHeaderValue(_ value: String) -> Bool {
        let bytes = value.utf8
        guard !bytes.isEmpty, bytes.count <= maxExtraHeaderValueBytes,
              bytes.first != 0x20, bytes.last != 0x20 else { return false }
        return bytes.allSatisfy { $0 >= 0x20 && $0 <= 0x7E }
    }

    // MARK: 处理（在 ProxyHandler 的单连接任务中运行）

    /// 处理一个管理请求并关闭连接。`oversize` 表示 body 已超限（调用方不再缓冲，只回 413）。
    func serve(channel: Channel, head: HTTPRequestHead, body: ByteBuffer, oversize: Bool) async {
        if let rejection = Self.admission(head.headers) {
            Log.shared.log("management: 403 \(rejection.code)")
            // 超限上传仍在进行时同样要宽限，否则关闭连接的 RST 会吞掉 403。
            await respond(channel: channel, head: head, status: 403,
                          data: Self.errorBody(rejection.code, rejection.message),
                          linger: oversize)
            return
        }
        if oversize {
            Log.shared.log("management: 413 body exceeds \(limits.maxBodyBytes) bytes")
            await respond(channel: channel, head: head, status: 413,
                          data: Self.errorBody("payload_too_large",
                                               "request body exceeds \(limits.maxBodyBytes) bytes"),
                          linger: true)
            return
        }
        guard let handler else {
            await respond(channel: channel, head: head, status: 404,
                          data: Self.errorBody("not_found", "no management route"))
            return
        }
        let request = ManagementRequest(method: head.method.rawValue, path: head.uri,
                                        headers: Self.lowercasedHeaders(head.headers),
                                        body: Data(body.readableBytesView))
        let response = await handler(request)
        // handler 期间客户端已断开：不再写出（事件流在此被丢弃即触发 onTermination）。
        guard !Task.isCancelled, channel.isActive else {
            channel.close(promise: nil)
            return
        }
        switch response {
        case .json(let status, let data):
            await respond(channel: channel, head: head, status: status, data: data)
        case .signedJSON(let status, let data, let extra):
            await respond(channel: channel, head: head, status: status, data: data,
                          extraHeaders: Self.sanitizedExtraHeaders(extra))
        case .events(let events):
            await writeEvents(channel: channel, head: head, events: events)
        case .signedEvents(let events, let extra):
            await writeEvents(channel: channel, head: head, events: events,
                              extraHeaders: Self.sanitizedExtraHeaders(extra))
        }
    }

    // MARK: 写出

    private static func errorBody(_ code: String, _ message: String) -> Data {
        let object: [String: Any] = ["error": ["code": code, "message": message]]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    }

    private static func baseHeaders(contentType: String) -> HTTPHeaders {
        var headers = HTTPHeaders()
        headers.add(name: "content-type", value: contentType)
        headers.add(name: "cache-control", value: "no-store")
        headers.add(name: "x-content-type-options", value: "nosniff")
        headers.add(name: "connection", value: "close")
        return headers
    }

    /// 写出 JSON 响应并关闭连接。`linger` 用于 413：先半关闭写端，宽限期内继续丢弃客户端上传。
    private func respond(channel: Channel, head: HTTPRequestHead, status: Int, data: Data,
                         linger: Bool = false,
                         extraHeaders: [(name: String, value: String)] = []) async {
        let code = (200...599).contains(status) ? status : 500
        let bodyless = code == 204 || code == 205 || code == 304
        var headers = Self.baseHeaders(contentType: "application/json")
        if !bodyless { headers.add(name: "content-length", value: "\(data.count)") }
        for (name, value) in extraHeaders { headers.add(name: name, value: value) }
        var parts: [HTTPServerResponsePart] = [
            .head(HTTPResponseHead(version: .http1_1, status: HTTPResponseStatus(statusCode: code),
                                   headers: headers))
        ]
        if !bodyless, head.method != .HEAD, !data.isEmpty {
            var buffer = channel.allocator.buffer(capacity: data.count)
            buffer.writeBytes(data)
            parts.append(.body(.byteBuffer(buffer)))
        }
        parts.append(.end(nil))
        do {
            try await send(channel, parts)
            if linger {
                try? await channel.close(mode: .output).get()
                try? await Task.sleep(nanoseconds: UInt64(max(0, limits.oversizeLinger.nanoseconds)))
            }
        } catch {
            // 客户端已走或被看门狗关闭。
        }
        channel.close(promise: nil)
    }

    /// SSE 响应：逐帧写、等写完成再拉下一条（背压）；任何写失败/取消都停止消费并关连接。
    private func writeEvents(channel: Channel, head: HTTPRequestHead, events: AsyncStream<Data>,
                             extraHeaders: [(name: String, value: String)] = []) async {
        var headers = Self.baseHeaders(contentType: "text/event-stream; charset=utf-8")
        for (name, value) in extraHeaders { headers.add(name: name, value: value) }
        if head.method == .HEAD {
            try? await send(channel, [
                .head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers)),
                .end(nil),
            ])
            channel.close(promise: nil)
            return
        }
        headers.add(name: "transfer-encoding", value: "chunked")
        do {
            try await send(channel, [
                .head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))
            ])
            var iterator = events.makeAsyncIterator()
            // 迭代器在任务取消（客户端断开 → ProxyHandler.tearDown）时返回 nil。
            while !Task.isCancelled, let payload = await iterator.next() {
                guard let frame = Self.sseFrame(payload) else { continue }
                var buffer = channel.allocator.buffer(capacity: frame.count)
                buffer.writeBytes(frame)
                try await send(channel, [.body(.byteBuffer(buffer))])
            }
            if !Task.isCancelled { try await send(channel, [.end(nil)]) }
        } catch {
            // 写失败：客户端断开或慢客户端被看门狗关闭。退出后 events/iterator 释放，
            // AsyncStream 触发 onTermination，生产方据此清理。
        }
        channel.close(promise: nil)
    }

    /// 写出若干片段并等最后一个 flush 完成。看门狗在 `writeStallTimeout` 内未完成即关闭连接，
    /// 使等待中的写失败（慢客户端 / 对端不读）。
    private func send(_ channel: Channel, _ parts: [HTTPServerResponsePart]) async throws {
        let done = channel.eventLoop.makePromise(of: Void.self)
        let watchdog = channel.eventLoop.scheduleTask(in: limits.writeStallTimeout) {
            channel.close(promise: nil)
        }
        defer { watchdog.cancel() }
        for (index, part) in parts.enumerated() {
            if index == parts.count - 1 {
                channel.writeAndFlush(part, promise: done)
            } else {
                channel.write(part, promise: nil)
            }
        }
        try await done.futureResult.get()
    }
}
