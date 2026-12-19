import CryptoKit
import Foundation
import Testing
@testable import EZSwitch

@Suite("CoreAuth request signing & server proof")
final class CoreAuthRequestTests {
    private let fixture = CoreAuthFixture()

    @Test func localCredentialAuthenticatesAndServerProofVerifies() throws {
        let service = try fixture.makeService()
        let signer = try fixture.makeSigner(service.localCredential)
        let body = Data(#"{"route":"a"}"#.utf8)
        let (signed, authenticated) = try fixture.roundTrip(service, signer, method: "post",
                                                            target: "/v2/routes?x=1&y=%20", body: .bytes(body))
        #expect(authenticated.principal == .local)
        #expect(authenticated.principal.isLocal)

        let reply = Data(#"{"ok":true}"#.utf8)
        let proof = try authenticated.serverProof(status: 200, body: .bytes(reply))
        try signed.verifyResponse(status: 200, proof: proof, body: .bytes(reply))
        // 便捷头 + digest 形式与 bytes 等价（HTTP 层流式收集响应体时使用）
        let digest = Data(SHA256.hash(data: reply))
        try signed.verifyResponse(status: 200, proof: authenticated.responseHeaders(status: 200, body: .digest(digest))[CoreAuthHeader.serverProof],
                                  body: .bytes(reply))
    }

    @Test func signatureBindsMethodTargetBodyAndKey() throws {
        let service = try fixture.makeService()
        let paired = try fixture.pair(service)
        let signer = try fixture.makeSigner(service.localCredential)
        let body = Data("payload".utf8)
        let signed = try signer.sign(method: "POST", target: "/v2/a?q=1", body: .bytes(body))
        let good = try fixture.headers(signed)

        #expect(throws: CoreAuthError.badSignature) {
            try service.authenticate(method: "PUT", target: "/v2/a?q=1", body: .bytes(body), headers: good)
        }
        #expect(throws: CoreAuthError.badSignature) {
            try service.authenticate(method: "POST", target: "/v2/a?q=2", body: .bytes(body), headers: good)
        }
        #expect(throws: CoreAuthError.badSignature) {
            try service.authenticate(method: "POST", target: "/v2/a?q=1", body: .bytes(Data("payload!".utf8)), headers: good)
        }
        #expect(throws: CoreAuthError.badSignature) {
            try service.authenticate(method: "POST", target: "/v2/a?q=1", body: .bytes(body),
                                     headers: CoreAuthRequestHeaders(keyID: paired.keyID, timestamp: good.timestamp,
                                                                     nonce: good.nonce, signature: good.signature))
        }
        #expect(throws: CoreAuthError.badSignature) {
            try service.authenticate(method: "POST", target: "/v2/a?q=1", body: .bytes(body),
                                     headers: CoreAuthRequestHeaders(keyID: good.keyID, timestamp: String(Int(good.timestamp)! + 1),
                                                                     nonce: good.nonce, signature: good.signature))
        }
        // 失败的签名不会污染 nonce 缓存：原请求仍可一次通过。
        #expect(try service.authenticate(method: "POST", target: "/v2/a?q=1", body: .bytes(body), headers: good).principal == .local)
    }

    @Test func signaturesDoNotCrossServers() throws {
        let service = try fixture.makeService()
        let other = try fixture.makeService(directory: fixture.root.appendingPathComponent("other/auth"))
        #expect(service.serverID != other.serverID)
        let signer = try fixture.makeSigner(service.localCredential)
        #expect(throws: CoreAuthError.badSignature) { try fixture.roundTrip(other, signer) }
    }

    @Test func timestampWindowIsEnforced() throws {
        let service = try fixture.makeService()
        let signer = try fixture.makeSigner(service.localCredential)
        let edge = try signer.sign(method: "GET", target: "/v2/status")
        fixture.clock.advance(60)
        #expect(try service.authenticate(method: "GET", target: "/v2/status", headers: fixture.headers(edge)).principal == .local)

        let stale = try signer.sign(method: "GET", target: "/v2/status")
        fixture.clock.advance(61)
        #expect(throws: CoreAuthError.timestampOutOfRange) {
            try service.authenticate(method: "GET", target: "/v2/status", headers: fixture.headers(stale))
        }
        // 未来时间戳同样拒绝（客户端时钟快）。
        let futureSigner = try CoreAuthSigner(credential: service.localCredential,
                                              now: { [clock = fixture.clock] in clock.date.addingTimeInterval(120) })
        let future = try futureSigner.sign(method: "GET", target: "/v2/status")
        #expect(throws: CoreAuthError.timestampOutOfRange) {
            try service.authenticate(method: "GET", target: "/v2/status", headers: fixture.headers(future))
        }
    }

    @Test func replayedRequestIsRejectedAndExpiredReplayStaysRejected() throws {
        let service = try fixture.makeService()
        let signer = try fixture.makeSigner(service.localCredential)
        let signed = try signer.sign(method: "GET", target: "/v2/events")
        let headers = try fixture.headers(signed)
        _ = try service.authenticate(method: "GET", target: "/v2/events", headers: headers)
        #expect(throws: CoreAuthError.replayed) {
            try service.authenticate(method: "GET", target: "/v2/events", headers: headers)
        }
        fixture.clock.advance(30)
        #expect(throws: CoreAuthError.replayed) {
            try service.authenticate(method: "GET", target: "/v2/events", headers: headers)
        }
        // nonce 过期出缓存之后，时间戳窗口仍然拒绝重放。
        fixture.clock.advance(120)
        #expect(throws: CoreAuthError.timestampOutOfRange) {
            try service.authenticate(method: "GET", target: "/v2/events", headers: headers)
        }
    }

    @Test func concurrentReplayOfSameRequestSucceedsExactlyOnce() throws {
        let service = try fixture.makeService()
        let signer = try fixture.makeSigner(service.localCredential)
        let headers = try fixture.headers(try signer.sign(method: "GET", target: "/v2/events"))
        let lock = NSLock()
        var successes = 0
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            if (try? service.authenticate(method: "GET", target: "/v2/events", headers: headers)) != nil {
                lock.lock()
                successes += 1
                lock.unlock()
            }
        }
        #expect(successes == 1)
    }

    @Test func nonceCacheFailsClosedAndRecoversAfterWindow() throws {
        var configuration = CoreAuthConfiguration()
        configuration.nonceCacheCapacity = 2
        let service = try fixture.makeService(configuration: configuration)
        let signer = try fixture.makeSigner(service.localCredential)
        try fixture.roundTrip(service, signer)
        try fixture.roundTrip(service, signer)
        #expect(throws: CoreAuthError.replayCacheFull) { try fixture.roundTrip(service, signer) }
        fixture.clock.advance(125)
        #expect(try fixture.roundTrip(service, signer).authenticated.principal == .local)
    }

    @Test func malformedHeadersAndUnknownKeysAreRejected() throws {
        let service = try fixture.makeService()
        let signer = try fixture.makeSigner(service.localCredential)
        let good = try fixture.headers(try signer.sign(method: "GET", target: "/v2/status"))

        #expect(throws: CoreAuthError.malformed("missing auth headers")) {
            try service.authenticate(method: "GET", target: "/v2/status") { _ in nil }
        }
        var bad = good
        bad.nonce = "AAAA"
        #expect(throws: CoreAuthError.malformed("auth headers")) {
            try service.authenticate(method: "GET", target: "/v2/status", headers: bad)
        }
        bad = good
        bad.timestamp = "12abc"
        #expect(throws: CoreAuthError.malformed("auth headers")) {
            try service.authenticate(method: "GET", target: "/v2/status", headers: bad)
        }
        bad = good
        bad.signature = "!!!!"
        #expect(throws: CoreAuthError.malformed("auth headers")) {
            try service.authenticate(method: "GET", target: "/v2/status", headers: bad)
        }
        bad = good
        bad.keyID = "nobody"
        #expect(throws: CoreAuthError.unknownKey) {
            try service.authenticate(method: "GET", target: "/v2/status", headers: bad)
        }
        #expect(throws: CoreAuthError.malformed("target")) {
            try service.authenticate(method: "GET", target: "v2/status", headers: good)
        }
        #expect(throws: CoreAuthError.malformed("target")) {
            try service.authenticate(method: "GET", target: "/v2/status\r\nX: y", headers: good)
        }
        #expect(throws: CoreAuthError.malformed("request body must be buffered")) {
            try service.authenticate(method: "GET", target: "/v2/status", body: .stream, headers: good)
        }
        #expect(throws: CoreAuthError.malformed("target")) { try signer.sign(method: "GET", target: "/a b") }
        #expect(throws: CoreAuthError.malformed("method")) { try signer.sign(method: "G T", target: "/a") }
    }

    @Test func serverProofRejectsImpostorsAndTampering() throws {
        let service = try fixture.makeService()
        let paired = try fixture.pair(service)
        let signer = try fixture.makeSigner(paired)
        let (signed, authenticated) = try fixture.roundTrip(service, signer, method: "POST", target: "/v2/x",
                                                            body: .bytes(Data("a".utf8)))
        let reply = Data("reply".utf8)
        let proof = try authenticated.serverProof(status: 200, body: .bytes(reply))
        try signed.verifyResponse(status: 200, proof: proof, body: .bytes(reply))

        // 篡改状态码 / 响应体 / 缺失 / 乱码。
        #expect(throws: CoreAuthError.serverProofInvalid) { try signed.verifyResponse(status: 201, proof: proof, body: .bytes(reply)) }
        #expect(throws: CoreAuthError.serverProofInvalid) { try signed.verifyResponse(status: 200, proof: proof, body: .bytes(Data("reply!".utf8))) }
        #expect(throws: CoreAuthError.serverProofInvalid) { try signed.verifyResponse(status: 200, proof: proof, body: .stream) }
        #expect(throws: CoreAuthError.serverProofInvalid) { try signed.verifyResponse(status: 200, proof: nil, body: .bytes(reply)) }
        #expect(throws: CoreAuthError.serverProofInvalid) { try signed.verifyResponse(status: 200, proof: "garbage", body: .bytes(reply)) }

        // 把请求签名当作服务端证明回放（反射）不被接受。
        #expect(throws: CoreAuthError.serverProofInvalid) {
            try signed.verifyResponse(status: 200, proof: signed.headers[CoreAuthHeader.signature], body: .bytes(reply))
        }

        // 同一服务的另一次请求的证明不能用于本次请求。
        let (_, other) = try fixture.roundTrip(service, signer, method: "POST", target: "/v2/x", body: .bytes(Data("a".utf8)))
        let otherProof = try other.serverProof(status: 200, body: .bytes(reply))
        #expect(throws: CoreAuthError.serverProofInvalid) { try signed.verifyResponse(status: 200, proof: otherProof, body: .bytes(reply)) }
    }

    @Test func impostorServiceOnSamePortCannotProveIdentityOrLearnSecret() throws {
        let real = try fixture.makeService()
        let token = try fixture.pair(real)
        let signer = try fixture.makeSigner(token)

        // 占端口的假服务：有自己的 serverID / secret，但没有 B 的 token。
        let impostor = try fixture.makeService(directory: fixture.root.appendingPathComponent("impostor/auth"))
        let signed = try signer.sign(method: "GET", target: "/v2/status")
        #expect(throws: CoreAuthError.unknownKey) {
            try impostor.authenticate(method: "GET", target: "/v2/status", headers: fixture.headers(signed))
        }
        // 假服务无论回什么都过不了校验：无证明 / 用自己的密钥算证明 / 回放请求签名。
        let impostorProof = try CoreAuthSigner(credential: impostor.localCredential, now: { [c = fixture.clock] in c.date })
            .sign(method: "GET", target: "/v2/status")
        #expect(throws: CoreAuthError.serverProofInvalid) { try signed.verifyResponse(status: 200, proof: nil, body: .empty) }
        #expect(throws: CoreAuthError.serverProofInvalid) {
            try signed.verifyResponse(status: 200, proof: impostorProof.headers[CoreAuthHeader.signature], body: .empty)
        }

        // 线上从不出现 secret（任何编码）。
        let secretStandard = token.secret.base64EncodedString()
        let secretURL = CoreAuthEncoding.base64URL(token.secret)
        for value in signed.headers.values {
            #expect(!value.contains(secretStandard))
            #expect(!value.contains(secretURL))
        }
    }

    @Test func sseStreamProofCoversHeadersOnlyAndIsDistinctFromBodyProof() throws {
        let service = try fixture.makeService()
        let signer = try fixture.makeSigner(service.localCredential)
        let (signed, authenticated) = try fixture.roundTrip(service, signer, target: "/v2/events")
        let streamProof = try authenticated.serverProof(status: 200, body: .stream)
        try signed.verifyResponse(status: 200, proof: streamProof, body: .stream)
        #expect(throws: CoreAuthError.serverProofInvalid) { try signed.verifyResponse(status: 200, proof: streamProof, body: .empty) }
    }

    @Test func revokedDeviceStopsWorkingImmediately() throws {
        let service = try fixture.makeService()
        let paired = try fixture.pair(service)
        let signer = try fixture.makeSigner(paired)
        #expect(try fixture.roundTrip(service, signer).authenticated.principal == .device(id: paired.keyID, name: "Bob's Mac"))
        try service.revokeDevice(keyID: paired.keyID)
        #expect(throws: CoreAuthError.unknownKey) { try fixture.roundTrip(service, signer) }
        #expect(throws: CoreAuthError.deviceNotFound) { try service.revokeDevice(keyID: paired.keyID) }
    }

    @Test func targetHelperMatchesRequestLineForm() throws {
        #expect(CoreAuthWire.target(for: URL(string: "http://127.0.0.1:8080")!) == "/")
        #expect(CoreAuthWire.target(for: URL(string: "http://127.0.0.1:8080/v2/a%20b?x=1&y=%2F#frag")!) == "/v2/a%20b?x=1&y=%2F")
    }

    @Test func credentialDescriptionNeverPrintsSecret() throws {
        let service = try fixture.makeService()
        let credential = service.localCredential
        let text = "\(credential) \(String(reflecting: credential))"
        #expect(!text.contains(credential.secret.base64EncodedString()))
        #expect(text.contains("<redacted>"))
    }
}
