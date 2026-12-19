import CryptoKit
import Foundation

// EZ Switch 2.0 Core 管理面认证基础层（无 HTTP / GUI）。
//
// 模型：每个调用方（本机 UI = `local`，跨账户配对设备 = 随机 keyID）持有一个 32 字节随机 secret。
// secret 永不上线：
//   * 每个请求带 keyID + 时间戳 + 随机 nonce + HMAC-SHA256 签名（绑定 方法/目标/请求体摘要）。
//   * 服务端对每个已认证请求回 `X-EZS-Server-Proof`（HMAC，绑定该请求的 nonce+签名+状态码+响应体），
//     客户端校验通过才信任响应——占端口的假服务拿不到 secret，既拿不到旧 token，也伪造不了证明。

enum CoreAuthError: Error, Equatable {
    /// 请求头/字段缺失或格式非法。
    case malformed(String)
    case unknownKey
    case badSignature
    case timestampOutOfRange
    case replayed
    case replayCacheFull
    /// 配对未开启 / 已过期 / 已被使用 / 已取消。
    case pairingClosed
    case pairingRejected(remainingAttempts: Int)
    /// 失败次数过多，本次配对码已作废。
    case pairingLocked
    case rateLimited(retryAfter: TimeInterval)
    case deviceLimit
    case deviceNotFound
    /// 客户端侧：服务端证明/配对响应无法验证（可能是假服务）。
    case serverProofInvalid
    /// 符号链接、属主、权限等不安全的存储。
    case unsafeStorage(String)
    case storage(String)
}

/// 认证相关 HTTP 头名（HTTP 层原样使用；大小写不敏感）。
enum CoreAuthHeader {
    static let keyID = "X-EZS-Key"
    static let timestamp = "X-EZS-Timestamp"
    static let nonce = "X-EZS-Nonce"
    static let signature = "X-EZS-Signature"
    /// 响应头：服务端身份证明。
    static let serverProof = "X-EZS-Server-Proof"
}

// MARK: - 基础工具

enum CoreAuthRandom {
    /// CryptoKit 的安全随机源。
    static func bytes(_ count: Int) -> Data {
        precondition(count > 0)
        return SymmetricKey(size: SymmetricKeySize(bitCount: count * 8)).withUnsafeBytes { Data($0) }
    }

    static func identifier() -> String { CoreAuthEncoding.base64URL(bytes(16)) }
}

enum CoreAuthEncoding {
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func data(fromBase64URL string: String) -> Data? {
        guard string.utf8.count <= 8192, string.utf8.count % 4 != 1 else { return nil }
        var base64 = string.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        return Data(base64Encoded: base64)
    }

    /// keyID / serverID：仅 ASCII 字母数字、`-`、`_`，1...64。
    static func isValidIdentifier(_ value: String) -> Bool {
        guard (1...64).contains(value.utf8.count) else { return false }
        return value.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D || $0 == 0x5F
        }
    }
}

/// 长度前缀编码，避免字段拼接歧义。
struct CoreAuthTranscript {
    private(set) var data = Data()

    init(label: String) { append(label) }

    mutating func append(_ bytes: Data) {
        var length = UInt32(bytes.count).bigEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(bytes)
    }

    mutating func append(_ string: String) { append(Data(string.utf8)) }
}

/// 请求体/响应体摘要。`stream` 仅用于响应（SSE：只证明响应头，事件流本身不逐条签名）。
enum CoreAuthBody {
    case bytes(Data)
    /// 已计算好的 SHA-256 摘要（32 字节），用于流式收集请求体的 HTTP 层。
    case digest(Data)
    case stream

    static let empty = CoreAuthBody.bytes(Data())

    func append(to transcript: inout CoreAuthTranscript, allowStream: Bool) throws {
        switch self {
        case .bytes(let data):
            transcript.append("bytes")
            transcript.append(Data(SHA256.hash(data: data)))
        case .digest(let digest):
            guard digest.count == SHA256.byteCount else { throw CoreAuthError.malformed("body digest") }
            transcript.append("bytes")
            transcript.append(digest)
        case .stream:
            guard allowStream else { throw CoreAuthError.malformed("request body must be buffered") }
            transcript.append("stream")
            transcript.append(Data())
        }
    }
}

// MARK: - 线上格式

enum CoreAuthWire {
    static let secretByteCount = 32
    static let nonceByteCounts = 16...32

    static func normalizeMethod(_ method: String) throws -> String {
        let upper = method.uppercased()
        guard (1...16).contains(upper.utf8.count), upper.utf8.allSatisfy({ $0 >= 0x41 && $0 <= 0x5A }) else {
            throw CoreAuthError.malformed("method")
        }
        return upper
    }

    /// 目标 = 请求行里的原始 path+query（已百分号编码），必须以 `/` 开头，且只含可见 ASCII。
    static func validateTarget(_ target: String) throws {
        guard target.hasPrefix("/"), target.utf8.count <= 8192,
              target.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else {
            throw CoreAuthError.malformed("target")
        }
    }

    /// 客户端用 URL 生成与服务端请求行一致的目标（percent-encoded path + query，空 path 视为 `/`）。
    static func target(for url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        return components.percentEncodedQuery.map { "\(path)?\($0)" } ?? path
    }

    static func requestMessage(serverID: String, keyID: String, timestamp: String, nonce: String,
                               method: String, target: String, body: CoreAuthBody) throws -> Data {
        var transcript = CoreAuthTranscript(label: "EZS2-REQ")
        transcript.append(serverID)
        transcript.append(keyID)
        transcript.append(timestamp)
        transcript.append(nonce)
        transcript.append(try normalizeMethod(method))
        try validateTarget(target)
        transcript.append(target)
        try body.append(to: &transcript, allowStream: false)
        return transcript.data
    }

    static func responseMessage(serverID: String, keyID: String, nonce: String, requestSignature: String,
                                status: Int, body: CoreAuthBody) throws -> Data {
        guard (100...599).contains(status) else { throw CoreAuthError.malformed("status") }
        var transcript = CoreAuthTranscript(label: "EZS2-RESP")
        transcript.append(serverID)
        transcript.append(keyID)
        transcript.append(nonce)
        transcript.append(requestSignature)
        transcript.append(String(status))
        try body.append(to: &transcript, allowStream: true)
        return transcript.data
    }
}

/// 从 secret 派生的子密钥：请求签名与服务端证明使用不同密钥，secret 本身不直接作 MAC 密钥。
struct CoreAuthKeys: Sendable {
    let request: SymmetricKey
    let response: SymmetricKey

    init(secret: Data) {
        let ikm = SymmetricKey(data: secret)
        func derive(_ info: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: Data("EZS2".utf8),
                                   info: Data(info.utf8), outputByteCount: 32)
        }
        request = derive("request")
        response = derive("response")
    }
}

// MARK: - 凭据

/// 一个调用方持有的凭据（本机 UI 的 `local`，或配对设备的 token）。secret 不进入日志/描述。
struct CoreAuthCredential: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    static let currentVersion = 1
    static let localKeyID = "local"

    var version: Int
    /// 服务稳定身份（首次启动随机生成并持久化）；纳入所有 MAC，客户端据此“钉住”服务。
    var serverID: String
    var keyID: String
    var secret: Data
    var label: String
    var createdAt: Date

    var description: String { "CoreAuthCredential(keyID: \(keyID), serverID: \(serverID), secret: <redacted>)" }
    var debugDescription: String { description }

    static func generate(serverID: String, keyID: String, label: String, now: Date) -> CoreAuthCredential {
        CoreAuthCredential(version: currentVersion, serverID: serverID, keyID: keyID,
                           secret: CoreAuthRandom.bytes(CoreAuthWire.secretByteCount), label: label,
                           createdAt: Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down)))
    }

    func validate() throws {
        guard version == Self.currentVersion,
              CoreAuthEncoding.isValidIdentifier(serverID),
              CoreAuthEncoding.isValidIdentifier(keyID),
              secret.count == CoreAuthWire.secretByteCount,
              label.utf8.count <= 256 else {
            throw CoreAuthError.malformed("credential")
        }
    }
}

enum CoreAuthJSON {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(type, from: data)
    }
}

// MARK: - 客户端：请求签名 / 服务端证明校验

/// 客户端（B 或本机 UI）签名器。无状态，线程安全；每个请求（含每次 SSE 连接）调用一次 `sign`。
struct CoreAuthSigner: Sendable {
    let credential: CoreAuthCredential
    private let keys: CoreAuthKeys
    private let now: @Sendable () -> Date

    init(credential: CoreAuthCredential, now: @escaping @Sendable () -> Date = { Date() }) throws {
        try credential.validate()
        self.credential = credential
        self.keys = CoreAuthKeys(secret: credential.secret)
        self.now = now
    }

    /// - Parameters:
    ///   - method: HTTP 方法。
    ///   - target: 原始 path+query，见 `CoreAuthWire.target(for:)`。
    ///   - body: 请求体（必须是已缓冲的 `.bytes` / `.digest`）。
    func sign(method: String, target: String, body: CoreAuthBody = .empty) throws -> CoreAuthSignedRequest {
        let timestamp = String(Int64(now().timeIntervalSince1970.rounded(.down)))
        let nonce = CoreAuthEncoding.base64URL(CoreAuthRandom.bytes(16))
        let message = try CoreAuthWire.requestMessage(
            serverID: credential.serverID, keyID: credential.keyID, timestamp: timestamp, nonce: nonce,
            method: method, target: target, body: body)
        let signature = CoreAuthEncoding.base64URL(Data(HMAC<SHA256>.authenticationCode(for: message, using: keys.request)))
        return CoreAuthSignedRequest(
            headers: [CoreAuthHeader.keyID: credential.keyID, CoreAuthHeader.timestamp: timestamp,
                      CoreAuthHeader.nonce: nonce, CoreAuthHeader.signature: signature],
            serverID: credential.serverID, keyID: credential.keyID, nonce: nonce, signature: signature,
            responseKey: keys.response)
    }
}

/// 一次已签名请求：`headers` 加到请求上；收到响应后用同一对象校验服务端证明。
struct CoreAuthSignedRequest: Sendable {
    let headers: [String: String]
    fileprivate let serverID: String
    fileprivate let keyID: String
    fileprivate let nonce: String
    fileprivate let signature: String
    fileprivate let responseKey: SymmetricKey

    /// 校验响应的 `X-EZS-Server-Proof`。失败抛 `.serverProofInvalid`，调用方必须丢弃该响应并视服务为不可信。
    /// SSE 响应传 `.stream`（只证明响应头）；REST 响应传完整 `.bytes`。
    func verifyResponse(status: Int, proof: String?, body: CoreAuthBody) throws {
        guard let proof, let proofData = CoreAuthEncoding.data(fromBase64URL: proof),
              proofData.count == SHA256.byteCount else { throw CoreAuthError.serverProofInvalid }
        let message = try CoreAuthWire.responseMessage(
            serverID: serverID, keyID: keyID, nonce: nonce, requestSignature: signature, status: status, body: body)
        guard HMAC<SHA256>.isValidAuthenticationCode(proofData, authenticating: message, using: responseKey) else {
            throw CoreAuthError.serverProofInvalid
        }
    }
}

// MARK: - 服务端：已解析的请求头 / 已认证结果

struct CoreAuthRequestHeaders: Equatable, Sendable {
    var keyID: String
    var timestamp: String
    var nonce: String
    var signature: String

    /// 从 HTTP 层的头查找函数解析；缺任何一个头即 `.malformed`。HTTP 层应拒绝重复头。
    static func parse(_ header: (String) -> String?) throws -> CoreAuthRequestHeaders {
        guard let keyID = header(CoreAuthHeader.keyID), let timestamp = header(CoreAuthHeader.timestamp),
              let nonce = header(CoreAuthHeader.nonce), let signature = header(CoreAuthHeader.signature) else {
            throw CoreAuthError.malformed("missing auth headers")
        }
        return CoreAuthRequestHeaders(keyID: keyID, timestamp: timestamp, nonce: nonce, signature: signature)
    }
}

/// 无用户/角色系统，只区分“本机（可管理配对）”与“已配对设备”。管理类端点应要求 `isLocal`。
enum CoreAuthPrincipal: Equatable, Sendable {
    case local
    case device(id: String, name: String)

    var isLocal: Bool { self == .local }
}

/// `CoreAuthService.authenticate` 的成功结果；用它给响应生成服务端证明。
struct CoreAuthAuthenticated: Sendable {
    let principal: CoreAuthPrincipal
    fileprivate let serverID: String
    fileprivate let keyID: String
    fileprivate let nonce: String
    fileprivate let signature: String
    fileprivate let responseKey: SymmetricKey

    init(principal: CoreAuthPrincipal, serverID: String, keyID: String, nonce: String, signature: String,
         responseKey: SymmetricKey) {
        self.principal = principal
        self.serverID = serverID
        self.keyID = keyID
        self.nonce = nonce
        self.signature = signature
        self.responseKey = responseKey
    }

    /// `X-EZS-Server-Proof` 的值。每个响应（含 4xx/5xx、SSE 起始头）都应附带。
    func serverProof(status: Int, body: CoreAuthBody) throws -> String {
        let message = try CoreAuthWire.responseMessage(
            serverID: serverID, keyID: keyID, nonce: nonce, requestSignature: signature, status: status, body: body)
        return CoreAuthEncoding.base64URL(Data(HMAC<SHA256>.authenticationCode(for: message, using: responseKey)))
    }

    func responseHeaders(status: Int, body: CoreAuthBody) throws -> [String: String] {
        [CoreAuthHeader.serverProof: try serverProof(status: status, body: body)]
    }
}
