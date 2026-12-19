import CryptoKit
import Foundation

// 跨账户配对：A 在前端显示一次性配对码，B 输入；码本身不上线。
//
//   B → Core  CoreAuthPairRequest   { clientNonce, deviceName, proof = HMAC(codeKey, clientNonce‖deviceName) }
//   Core → B  CoreAuthPairResponse  { serverNonce, sealed = ChaChaPoly(CoreAuthCredential) }
//
// * Core 只凭 proof 判断 B 是否知道配对码；传输里没有明文码，假服务拿不到可直接使用的码。
// * 凭据（B 的独立随机 token）用由配对码+双方 nonce 派生的密钥 AEAD 加密返回：窃听者看不到 token，
//   且只有知道配对码的真服务才能生成能被 B 解开的响应（B 同时完成了对服务端的验证）。
// * 配对码 10 位 / 32 字符表 = 50 bit；一次性、短时、有限失败次数、全局限速，离线暴力破解在有效期内不可行。

enum CoreAuthPairingCode {
    /// 去掉 0/1/I/O 等易混字符的 32 字符表（32 整除 256，取模无偏）。
    static let alphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
    static let length = 10

    /// 规范形式（无分隔符，10 位大写）。
    static func generate() -> String {
        String(CoreAuthRandom.bytes(length).map { alphabet[Int($0) & 31] })
    }

    /// 展示形式 `ABCDE-FGHJK`。
    static func display(_ canonical: String) -> String {
        guard canonical.count == length else { return canonical }
        return "\(canonical.prefix(length / 2))-\(canonical.suffix(length / 2))"
    }

    /// 用户输入 → 规范形式；忽略大小写、空格、连字符。非法返回 nil。
    static func normalize(_ input: String) -> String? {
        let cleaned = input.uppercased().filter { $0 != "-" && $0 != " " && $0 != "\t" }
        guard cleaned.count == length, cleaned.allSatisfy({ alphabet.contains($0) }) else { return nil }
        return cleaned
    }
}

struct CoreAuthPairRequest: Codable, Equatable, Sendable {
    var version: Int
    /// base64url，32 字节。
    var clientNonce: String
    var deviceName: String
    /// base64url，HMAC-SHA256。
    var proof: String
}

struct CoreAuthPairResponse: Codable, Equatable, Sendable {
    var version: Int
    /// base64url，32 字节。
    var serverNonce: String
    /// base64url，ChaChaPoly combined（nonce‖密文‖tag）。
    var sealed: String
}

enum CoreAuthPairingCrypto {
    static let version = 1

    static func proofKey(code: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(code.utf8)),
                               salt: Data("EZS2-PAIR".utf8), info: Data("proof".utf8), outputByteCount: 32)
    }

    static func sealKey(code: String, clientNonce: Data, serverNonce: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(code.utf8)),
                               salt: Data("EZS2-PAIR".utf8) + clientNonce + serverNonce,
                               info: Data("seal".utf8), outputByteCount: 32)
    }

    static func requestMessage(clientNonce: Data, deviceName: String) -> Data {
        var transcript = CoreAuthTranscript(label: "EZS2-PAIR-REQ")
        transcript.append(clientNonce)
        transcript.append(deviceName)
        return transcript.data
    }

    /// B 配对前不知道 serverID（它在密文里，之后由所有 MAC 绑定），所以 AAD 只含双方 nonce。
    static func sealAssociatedData(clientNonce: Data, serverNonce: Data) -> Data {
        var transcript = CoreAuthTranscript(label: "EZS2-PAIR-SEAL")
        transcript.append(clientNonce)
        transcript.append(serverNonce)
        return transcript.data
    }

    static func sanitizeDeviceName(_ raw: String) -> String {
        let blocked: Set<Unicode.GeneralCategory> =
            [.control, .format, .lineSeparator, .paragraphSeparator, .unassigned, .privateUse, .surrogate]
        let scalars = raw.unicodeScalars.filter { !blocked.contains($0.properties.generalCategory) }
        var name = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        if name.count > 64 { name = String(name.prefix(64)) }
        return name.isEmpty ? "Device" : name
    }
}

/// B 端配对客户端：`request` 发给 Core，拿到响应后 `complete` 得到 B 的私有凭据并存入私有目录。
struct CoreAuthPairingClient: Sendable {
    let request: CoreAuthPairRequest
    private let code: String
    private let clientNonce: Data

    /// - Throws: `.malformed` 配对码格式不对（不会发送任何请求）。
    init(code input: String, deviceName: String) throws {
        guard let code = CoreAuthPairingCode.normalize(input) else { throw CoreAuthError.malformed("pairing code") }
        let nonce = CoreAuthRandom.bytes(32)
        let proof = HMAC<SHA256>.authenticationCode(
            for: CoreAuthPairingCrypto.requestMessage(clientNonce: nonce, deviceName: deviceName),
            using: CoreAuthPairingCrypto.proofKey(code: code))
        self.code = code
        self.clientNonce = nonce
        self.request = CoreAuthPairRequest(version: CoreAuthPairingCrypto.version,
                                           clientNonce: CoreAuthEncoding.base64URL(nonce),
                                           deviceName: deviceName,
                                           proof: CoreAuthEncoding.base64URL(Data(proof)))
    }

    /// 解开并校验响应。失败（含假服务/被篡改）抛 `.serverProofInvalid`，不得保存任何内容。
    func complete(_ response: CoreAuthPairResponse) throws -> CoreAuthCredential {
        guard response.version == CoreAuthPairingCrypto.version,
              let serverNonce = CoreAuthEncoding.data(fromBase64URL: response.serverNonce), serverNonce.count == 32,
              let combined = CoreAuthEncoding.data(fromBase64URL: response.sealed),
              let box = try? ChaChaPoly.SealedBox(combined: combined) else {
            throw CoreAuthError.serverProofInvalid
        }
        let key = CoreAuthPairingCrypto.sealKey(code: code, clientNonce: clientNonce, serverNonce: serverNonce)
        let plaintext: Data
        do {
            plaintext = try ChaChaPoly.open(box, using: key,
                                            authenticating: CoreAuthPairingCrypto.sealAssociatedData(
                                                clientNonce: clientNonce, serverNonce: serverNonce))
        } catch {
            throw CoreAuthError.serverProofInvalid
        }
        guard let credential = try? CoreAuthJSON.decode(CoreAuthCredential.self, from: plaintext),
              (try? credential.validate()) != nil,
              credential.keyID != CoreAuthCredential.localKeyID else {
            throw CoreAuthError.serverProofInvalid
        }
        return credential
    }
}

/// 全局限速：窗口内最多 `limit` 次尝试，超出返回 retryAfter；被拒绝的尝试不计入。
struct CoreAuthRateLimiter {
    let limit: Int
    let window: TimeInterval
    private var hits: [Date] = []

    init(limit: Int, window: TimeInterval) {
        self.limit = limit
        self.window = window
    }

    /// 允许返回 nil；超限返回需要等待的秒数。
    mutating func hit(now: Date) -> TimeInterval? {
        hits.removeAll { now.timeIntervalSince($0) >= window || $0 > now }
        if hits.count >= limit, let oldest = hits.min() {
            return max(0.001, window - now.timeIntervalSince(oldest))
        }
        hits.append(now)
        return nil
    }
}
