import CryptoKit
import Foundation

struct CoreAuthConfiguration: Sendable {
    /// 请求时间戳允许的偏差（秒）。nonce 在此窗口内去重。
    var clockSkew: TimeInterval = 60
    /// 已认证 nonce 的缓存上限；满了 fail-closed（`.replayCacheFull`），绝不淘汰未过期的 nonce。
    var nonceCacheCapacity = 20_000
    var pairingDefaultTTL: TimeInterval = 120
    var pairingMaxTTL: TimeInterval = 600
    /// 单个配对码允许的错误次数，达到后该码作废。
    var pairingMaxFailures = 5
    /// 全局配对尝试限速（窗口内最多次数，含正确/错误）。
    var pairingRateLimit = 10
    var pairingRateWindow: TimeInterval = 60
    var maxDevices = 32
}

struct CoreAuthPairingOffer: Equatable, Sendable {
    /// 规范形式（10 位，无分隔符）。
    let code: String
    /// 给 A 的前端显示：`ABCDE-FGHJK`。
    let displayCode: String
    let expiresAt: Date
}

enum CoreAuthPairingEnd: Equatable, Sendable {
    case paired, expired, locked, cancelled, failed
}

enum CoreAuthPairingState: Equatable, Sendable {
    /// 默认关闭。`reason` 为上一次配对窗口的结束原因（从未开启过为 nil），供 UI 提示。
    case closed(CoreAuthPairingEnd?)
    case open(expiresAt: Date, remainingAttempts: Int)
}

struct CoreAuthDeviceInfo: Equatable, Sendable {
    let keyID: String
    let name: String
    let createdAt: Date
}

struct CoreAuthDeviceRecord: Codable, Equatable {
    var keyID: String
    var name: String
    var secret: Data
    var createdAt: Date
}

struct CoreAuthDeviceFile: Codable, Equatable {
    var version: Int
    var serverID: String
    var devices: [CoreAuthDeviceRecord]
}

/// Core 侧认证服务（宿主进程持有一个实例）。线程安全；HTTP/NIO 的任意线程可直接调用。
///
/// 存储（均在传入的私有目录内，0700/0600）：
///   `local-credential.json`  本机 UI 凭据 + 稳定 serverID（首次启动随机生成）
///   `paired-devices.json`    已配对设备（keyID、名称、secret）
final class CoreAuthService: @unchecked Sendable {
    static let localCredentialFile = "local-credential.json"
    static let devicesFile = "paired-devices.json"

    let configuration: CoreAuthConfiguration
    private let directory: CoreAuthPrivateDirectory
    private let now: @Sendable () -> Date
    private let lock = NSLock()

    private let local: CoreAuthCredential
    // One ephemeral identity per process. Local clients never receive the owner's key.
    let loopbackCredential: CoreAuthCredential
    private var records: [CoreAuthDeviceRecord]
    private var entries: [String: Entry]
    private var nonces: [String: Int64] = [:]
    private var lastNoncePrune: Int64 = 0
    private var pairing: PairingSession?
    private var lastPairingEnd: CoreAuthPairingEnd?
    private var limiter: CoreAuthRateLimiter

    private struct Entry {
        let principal: CoreAuthPrincipal
        let keys: CoreAuthKeys
    }

    private struct PairingSession {
        let code: String
        let expiresAt: Date
        var failures = 0
    }

    /// - Throws: 目录不安全（符号链接/属主/权限）、文件损坏时抛错并拒绝启动认证——不会静默重置凭据。
    init(directory url: URL,
         configuration: CoreAuthConfiguration = CoreAuthConfiguration(),
         now: @escaping @Sendable () -> Date = { Date() }) throws {
        let directory = try CoreAuthPrivateDirectory.openOrCreate(url)
        let local: CoreAuthCredential
        if let existing = try directory.loadCredential(named: Self.localCredentialFile) {
            guard existing.keyID == CoreAuthCredential.localKeyID else { throw CoreAuthError.malformed("local credential") }
            local = existing
        } else {
            local = CoreAuthCredential.generate(serverID: CoreAuthRandom.identifier(),
                                                keyID: CoreAuthCredential.localKeyID, label: "Local", now: now())
            try directory.saveCredential(local, named: Self.localCredentialFile)
        }

        var records: [CoreAuthDeviceRecord] = []
        if let data = try directory.readFile(Self.devicesFile) {
            let file: CoreAuthDeviceFile
            do { file = try CoreAuthJSON.decode(CoreAuthDeviceFile.self, from: data) } catch {
                throw CoreAuthError.malformed(Self.devicesFile)
            }
            guard file.version == CoreAuthCredential.currentVersion else { throw CoreAuthError.malformed(Self.devicesFile) }
            // serverID 变了（local 凭据被重建）则旧设备凭据已不可用，丢弃。
            if file.serverID == local.serverID { records = file.devices }
        }
        var entries = [CoreAuthCredential.localKeyID: Entry(principal: .local, keys: CoreAuthKeys(secret: local.secret))]
        for record in records {
            guard CoreAuthEncoding.isValidIdentifier(record.keyID), record.keyID != CoreAuthCredential.localKeyID,
                  record.secret.count == CoreAuthWire.secretByteCount, entries[record.keyID] == nil else {
                throw CoreAuthError.malformed(Self.devicesFile)
            }
            entries[record.keyID] = Entry(principal: .device(id: record.keyID, name: record.name),
                                          keys: CoreAuthKeys(secret: record.secret))
        }

        let guest = CoreAuthCredential.generate(serverID: local.serverID, keyID: CoreAuthRandom.identifier(),
                                                label: "Loopback", now: now())
        entries[guest.keyID] = Entry(principal: .device(id: guest.keyID, name: guest.label),
                                     keys: CoreAuthKeys(secret: guest.secret))
        self.loopbackCredential = guest
        self.configuration = configuration
        self.directory = directory
        self.now = now
        self.local = local
        self.records = records
        self.entries = entries
        self.limiter = CoreAuthRateLimiter(limit: configuration.pairingRateLimit, window: configuration.pairingRateWindow)
    }

    /// 稳定的服务身份。
    var serverID: String { local.serverID }

    /// 同进程的本机 UI 直接取用；跨进程的本机客户端（如 CLI）用 `loadLocalCredential(directory:)`。
    var localCredential: CoreAuthCredential { local }

    /// 只读加载本机凭据（不创建任何文件）。目录/文件不存在返回 nil。
    static func loadLocalCredential(directory url: URL) throws -> CoreAuthCredential? {
        guard let directory = try CoreAuthPrivateDirectory.open(url) else { return nil }
        return try directory.loadCredential(named: localCredentialFile)
    }

    // MARK: 请求认证（REST + SSE 通用）

    /// 校验一个请求：时间窗 → keyID → HMAC（常量时间）→ nonce 去重。只有签名正确的请求才会写入 nonce 缓存。
    /// - Parameters:
    ///   - method/target: 原始请求行的方法与 path+query（未解码）。
    ///   - body: 已收完的请求体（`.bytes`）或其 SHA-256（`.digest`）。
    /// - Returns: 主体 + 用于给响应签发服务端证明的对象。SSE 连接只在建立时认证一次。
    func authenticate(method: String, target: String, body: CoreAuthBody = .empty,
                      headers: CoreAuthRequestHeaders) throws -> CoreAuthAuthenticated {
        guard CoreAuthEncoding.isValidIdentifier(headers.keyID),
              headers.timestamp.utf8.count <= 12, headers.timestamp.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let timestamp = Int64(headers.timestamp),
              let nonceData = CoreAuthEncoding.data(fromBase64URL: headers.nonce),
              CoreAuthWire.nonceByteCounts.contains(nonceData.count),
              let signature = CoreAuthEncoding.data(fromBase64URL: headers.signature),
              signature.count == SHA256.byteCount else {
            throw CoreAuthError.malformed("auth headers")
        }
        let message = try CoreAuthWire.requestMessage(
            serverID: local.serverID, keyID: headers.keyID, timestamp: headers.timestamp, nonce: headers.nonce,
            method: method, target: target, body: body)

        lock.lock()
        defer { lock.unlock() }
        let nowSeconds = Int64(now().timeIntervalSince1970.rounded(.down))
        let skew = Int64(configuration.clockSkew.rounded(.up))
        guard abs(nowSeconds - timestamp) <= skew else { throw CoreAuthError.timestampOutOfRange }
        guard let entry = entries[headers.keyID] else { throw CoreAuthError.unknownKey }
        guard HMAC<SHA256>.isValidAuthenticationCode(signature, authenticating: message, using: entry.keys.request) else {
            throw CoreAuthError.badSignature
        }
        try recordNonce("\(headers.keyID)|\(headers.nonce)", expiresAt: timestamp + skew, nowSeconds: nowSeconds)
        return CoreAuthAuthenticated(principal: entry.principal, serverID: local.serverID, keyID: headers.keyID,
                                     nonce: headers.nonce, signature: headers.signature,
                                     responseKey: entry.keys.response)
    }

    /// 便捷重载：直接传 HTTP 层的头查找函数。
    func authenticate(method: String, target: String, body: CoreAuthBody = .empty,
                      header: (String) -> String?) throws -> CoreAuthAuthenticated {
        try authenticate(method: method, target: target, body: body, headers: try CoreAuthRequestHeaders.parse(header))
    }

    // MARK: 配对（仅显式开启）

    /// 开启一个配对窗口并返回一次性配对码给 A 的前端显示。再次调用会作废上一个码。
    /// 默认关闭；HTTP 层应仅允许 `principal.isLocal` 调用。
    @discardableResult
    func openPairing(ttl: TimeInterval? = nil) throws -> CoreAuthPairingOffer {
        lock.lock()
        defer { lock.unlock() }
        guard records.count < configuration.maxDevices else { throw CoreAuthError.deviceLimit }
        let interval = min(max(ttl ?? configuration.pairingDefaultTTL, 1), configuration.pairingMaxTTL)
        let code = CoreAuthPairingCode.generate()
        let expiresAt = now().addingTimeInterval(interval)
        pairing = PairingSession(code: code, expiresAt: expiresAt)
        lastPairingEnd = nil
        return CoreAuthPairingOffer(code: code, displayCode: CoreAuthPairingCode.display(code), expiresAt: expiresAt)
    }

    func closePairing() {
        lock.lock()
        defer { lock.unlock() }
        if pairing != nil { endPairing(.cancelled) }
    }

    func pairingState() -> CoreAuthPairingState {
        lock.lock()
        defer { lock.unlock() }
        expirePairingIfNeeded()
        guard let session = pairing else { return .closed(lastPairingEnd) }
        return .open(expiresAt: session.expiresAt, remainingAttempts: configuration.pairingMaxFailures - session.failures)
    }

    /// 处理 B 的配对请求：验证 proof（常量时间）→ 一次性消费 → 生成独立随机 token 并 AEAD 加密返回。
    /// 公开端点（B 此时没有任何凭据），因此内置：必须已开启、过期、限速、失败次数上限、一次性。
    func completePairing(_ request: CoreAuthPairRequest) throws -> CoreAuthPairResponse {
        lock.lock()
        defer { lock.unlock() }
        expirePairingIfNeeded()
        guard var session = pairing else { throw CoreAuthError.pairingClosed }
        let current = now()
        if let retryAfter = limiter.hit(now: current) { throw CoreAuthError.rateLimited(retryAfter: retryAfter) }

        guard request.version == CoreAuthPairingCrypto.version,
              let clientNonce = CoreAuthEncoding.data(fromBase64URL: request.clientNonce), clientNonce.count == 32,
              let proof = CoreAuthEncoding.data(fromBase64URL: request.proof), proof.count == SHA256.byteCount,
              request.deviceName.utf8.count <= 256 else {
            throw CoreAuthError.malformed("pair request")
        }
        let message = CoreAuthPairingCrypto.requestMessage(clientNonce: clientNonce, deviceName: request.deviceName)
        guard HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: message,
                                                     using: CoreAuthPairingCrypto.proofKey(code: session.code)) else {
            session.failures += 1
            if session.failures >= configuration.pairingMaxFailures {
                endPairing(.locked)
                throw CoreAuthError.pairingLocked
            }
            pairing = session
            throw CoreAuthError.pairingRejected(remainingAttempts: configuration.pairingMaxFailures - session.failures)
        }
        guard records.count < configuration.maxDevices else { throw CoreAuthError.deviceLimit }

        // 先在内存里完成全部可能失败的步骤，再落盘，最后提交状态；任何失败都不会留下半个设备。
        let name = CoreAuthPairingCrypto.sanitizeDeviceName(request.deviceName)
        let credential = CoreAuthCredential.generate(serverID: local.serverID, keyID: CoreAuthRandom.identifier(),
                                                     label: name, now: current)
        let serverNonce = CoreAuthRandom.bytes(32)
        let sealed: Data
        do {
            let key = CoreAuthPairingCrypto.sealKey(code: session.code, clientNonce: clientNonce, serverNonce: serverNonce)
            let box = try ChaChaPoly.seal(
                try CoreAuthJSON.encode(credential), using: key,
                authenticating: CoreAuthPairingCrypto.sealAssociatedData(clientNonce: clientNonce, serverNonce: serverNonce))
            sealed = box.combined
        } catch {
            endPairing(.failed)
            throw CoreAuthError.storage("seal credential")
        }
        let record = CoreAuthDeviceRecord(keyID: credential.keyID, name: name, secret: credential.secret,
                                          createdAt: credential.createdAt)
        do {
            try persistDevices(records + [record])
        } catch {
            endPairing(.failed)
            throw error
        }
        records.append(record)
        entries[record.keyID] = Entry(principal: .device(id: record.keyID, name: name),
                                      keys: CoreAuthKeys(secret: record.secret))
        endPairing(.paired)
        return CoreAuthPairResponse(version: CoreAuthPairingCrypto.version,
                                    serverNonce: CoreAuthEncoding.base64URL(serverNonce),
                                    sealed: CoreAuthEncoding.base64URL(sealed))
    }

    // MARK: 设备管理

    func pairedDevices() -> [CoreAuthDeviceInfo] {
        lock.lock()
        defer { lock.unlock() }
        return records.map { CoreAuthDeviceInfo(keyID: $0.keyID, name: $0.name, createdAt: $0.createdAt) }
    }

    /// 撤销设备：立即失效（先落盘，成功后才改内存）。
    func revokeDevice(keyID: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard records.contains(where: { $0.keyID == keyID }) else { throw CoreAuthError.deviceNotFound }
        let remaining = records.filter { $0.keyID != keyID }
        try persistDevices(remaining)
        records = remaining
        entries[keyID] = nil
    }

    // MARK: 内部（调用时已持锁）

    private func persistDevices(_ devices: [CoreAuthDeviceRecord]) throws {
        let file = CoreAuthDeviceFile(version: CoreAuthCredential.currentVersion, serverID: local.serverID, devices: devices)
        try directory.writeFile(Self.devicesFile, try CoreAuthJSON.encode(file))
    }

    private func expirePairingIfNeeded() {
        if let session = pairing, now() >= session.expiresAt { endPairing(.expired) }
    }

    private func endPairing(_ reason: CoreAuthPairingEnd) {
        pairing = nil
        lastPairingEnd = reason
    }

    private func recordNonce(_ key: String, expiresAt: Int64, nowSeconds: Int64) throws {
        if nonces.count >= configuration.nonceCacheCapacity || nowSeconds - lastNoncePrune >= 10 {
            nonces = nonces.filter { $0.value >= nowSeconds }
            lastNoncePrune = nowSeconds
        }
        if let existing = nonces[key], existing >= nowSeconds { throw CoreAuthError.replayed }
        guard nonces.count < configuration.nonceCacheCapacity else { throw CoreAuthError.replayCacheFull }
        nonces[key] = expiresAt
    }
}
