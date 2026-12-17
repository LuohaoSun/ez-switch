import CryptoKit
import Foundation
import Testing
@testable import EZSwitch

@Suite("CoreAuth pairing")
final class CoreAuthPairingTests {
    private let fixture = CoreAuthFixture()

    // MARK: 配对码

    @Test func pairingCodeFormatAndNormalization() throws {
        var seen = Set<String>()
        for _ in 0..<200 {
            let code = CoreAuthPairingCode.generate()
            #expect(code.count == 10)
            #expect(code.allSatisfy { CoreAuthPairingCode.alphabet.contains($0) })
            #expect(!code.contains("0") && !code.contains("1") && !code.contains("O") && !code.contains("I"))
            seen.insert(code)
        }
        #expect(seen.count == 200)
        #expect(CoreAuthPairingCode.alphabet.count == 32)

        #expect(CoreAuthPairingCode.display("ABCDEFGHJK") == "ABCDE-FGHJK")
        #expect(CoreAuthPairingCode.normalize(" abcde-fghjk ") == "ABCDEFGHJK")
        #expect(CoreAuthPairingCode.normalize("ABCDE FGHJK") == "ABCDEFGHJK")
        #expect(CoreAuthPairingCode.normalize("ABCDE-FGHJ") == nil)
        #expect(CoreAuthPairingCode.normalize("ABCDE-FGHJ0") == nil)
        #expect(CoreAuthPairingCode.normalize("ABCDE-FGHJKL") == nil)
        #expect(CoreAuthPairingCode.normalize("") == nil)
        #expect(throws: CoreAuthError.malformed("pairing code")) {
            try CoreAuthPairingClient(code: "12345", deviceName: "B")
        }
    }

    // MARK: 显式开启 / 一次性 / 过期

    @Test func pairingIsClosedByDefault() throws {
        let service = try fixture.makeService()
        #expect(service.pairingState() == .closed(nil))
        let client = try CoreAuthPairingClient(code: "ABCDE-FGHJK", deviceName: "B")
        #expect(throws: CoreAuthError.pairingClosed) { try service.completePairing(client.request) }
        #expect(service.pairedDevices().isEmpty)
    }

    @Test func successfulPairingIssuesIndependentTokenAndPersists() throws {
        let service = try fixture.makeService()
        let offer = try service.openPairing()
        #expect(offer.displayCode.count == 11)
        #expect(service.pairingState() == .open(expiresAt: offer.expiresAt, remainingAttempts: 5))

        let client = try CoreAuthPairingClient(code: offer.displayCode.lowercased(), deviceName: "  Bob's\u{0007} Mac\n")
        let response = try service.completePairing(client.request)
        let token = try client.complete(response)

        // 码不上线、token 不以明文出现在响应里。
        let wire = String(decoding: try JSONEncoder().encode(client.request), as: UTF8.self)
            + String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
        #expect(!wire.contains(offer.code))
        #expect(!wire.contains(token.secret.base64EncodedString()))
        #expect(!wire.contains(CoreAuthEncoding.base64URL(token.secret)))

        // token 独立于本机凭据，serverID 一致，设备名已清洗。
        #expect(token.keyID != CoreAuthCredential.localKeyID)
        #expect(token.secret != service.localCredential.secret)
        #expect(token.serverID == service.serverID)
        #expect(token.label == "Bob's Mac")
        #expect(service.pairingState() == .closed(.paired))
        #expect(service.pairedDevices().map(\.name) == ["Bob's Mac"])

        let signer = try fixture.makeSigner(token)
        let (signed, authenticated) = try fixture.roundTrip(service, signer, target: "/v2/events")
        #expect(authenticated.principal == .device(id: token.keyID, name: "Bob's Mac"))
        #expect(!authenticated.principal.isLocal)
        try signed.verifyResponse(status: 200, proof: authenticated.serverProof(status: 200, body: .stream), body: .stream)

        // B 把 token 存入自己的私有目录；重启后 Core 仍认识该设备。
        let clientDirectory = try CoreAuthPrivateDirectory.openOrCreate(fixture.clientDirectory)
        try clientDirectory.saveCredential(token)
        #expect(coreAuthPermissions(fixture.clientDirectory) == 0o700)
        #expect(coreAuthPermissions(fixture.clientDirectory.appendingPathComponent(CoreAuthPrivateDirectory.clientCredentialName)) == 0o600)
        let loaded = try #require(try clientDirectory.loadCredential())
        #expect(loaded == token)

        let restarted = try fixture.makeService()
        #expect(restarted.serverID == service.serverID)
        #expect(restarted.pairedDevices().map(\.keyID) == [token.keyID])
        #expect(try fixture.roundTrip(restarted, try fixture.makeSigner(loaded)).authenticated.principal
            == .device(id: token.keyID, name: "Bob's Mac"))
    }

    @Test func eachPairingYieldsADistinctToken() throws {
        let service = try fixture.makeService()
        let first = try fixture.pair(service, name: "B1")
        let second = try fixture.pair(service, name: "B2")
        #expect(first.keyID != second.keyID)
        #expect(first.secret != second.secret)
        // 设备 1 的 token 不能冒充设备 2。
        let signed = try fixture.makeSigner(first).sign(method: "GET", target: "/v2/status")
        var headers = try fixture.headers(signed)
        headers.keyID = second.keyID
        #expect(throws: CoreAuthError.badSignature) {
            try service.authenticate(method: "GET", target: "/v2/status", headers: headers)
        }
    }

    @Test func pairingRequestCannotBeReplayedAndCodeIsOneTime() throws {
        let service = try fixture.makeService()
        let offer = try service.openPairing()
        let client = try CoreAuthPairingClient(code: offer.code, deviceName: "B")
        _ = try service.completePairing(client.request)
        #expect(throws: CoreAuthError.pairingClosed) { try service.completePairing(client.request) }
        let again = try CoreAuthPairingClient(code: offer.code, deviceName: "B")
        #expect(throws: CoreAuthError.pairingClosed) { try service.completePairing(again.request) }
        #expect(service.pairedDevices().count == 1)
    }

    @Test func pairingExpires() throws {
        let service = try fixture.makeService()
        let offer = try service.openPairing(ttl: 120)
        let client = try CoreAuthPairingClient(code: offer.code, deviceName: "B")
        fixture.clock.advance(119)
        #expect(service.pairingState() == .open(expiresAt: offer.expiresAt, remainingAttempts: 5))
        fixture.clock.advance(1)
        #expect(throws: CoreAuthError.pairingClosed) { try service.completePairing(client.request) }
        #expect(service.pairingState() == .closed(.expired))
        #expect(service.pairedDevices().isEmpty)
    }

    @Test func ttlIsClamped() throws {
        let service = try fixture.makeService()
        let offer = try service.openPairing(ttl: 86_400)
        #expect(offer.expiresAt.timeIntervalSince(fixture.clock.date) == 600)
        let short = try service.openPairing(ttl: 0)
        #expect(short.expiresAt.timeIntervalSince(fixture.clock.date) == 1)
    }

    @Test func reopeningInvalidatesThePreviousCodeAndCloseCancels() throws {
        let service = try fixture.makeService()
        let old = try service.openPairing()
        let new = try service.openPairing()
        #expect(old.code != new.code)
        let oldClient = try CoreAuthPairingClient(code: old.code, deviceName: "B")
        #expect(throws: CoreAuthError.pairingRejected(remainingAttempts: 4)) { try service.completePairing(oldClient.request) }
        service.closePairing()
        #expect(service.pairingState() == .closed(.cancelled))
        let newClient = try CoreAuthPairingClient(code: new.code, deviceName: "B")
        #expect(throws: CoreAuthError.pairingClosed) { try service.completePairing(newClient.request) }
    }

    // MARK: 限速 / 失败锁定

    @Test func wrongCodesLockThePairingSession() throws {
        let service = try fixture.makeService()
        let offer = try service.openPairing()
        let wrong = offer.code == "ABCDEFGHJK" ? "KJHGFEDCBA" : "ABCDEFGHJK"
        for remaining in stride(from: 4, through: 1, by: -1) {
            let client = try CoreAuthPairingClient(code: wrong, deviceName: "Eve")
            #expect(throws: CoreAuthError.pairingRejected(remainingAttempts: remaining)) { try service.completePairing(client.request) }
        }
        #expect(service.pairingState() == .open(expiresAt: offer.expiresAt, remainingAttempts: 1))
        let last = try CoreAuthPairingClient(code: wrong, deviceName: "Eve")
        #expect(throws: CoreAuthError.pairingLocked) { try service.completePairing(last.request) }
        #expect(service.pairingState() == .closed(.locked))
        // 锁定之后即使码正确也不能再用。
        let right = try CoreAuthPairingClient(code: offer.code, deviceName: "B")
        #expect(throws: CoreAuthError.pairingClosed) { try service.completePairing(right.request) }
        #expect(service.pairedDevices().isEmpty)
    }

    @Test func attemptsAreRateLimitedGlobally() throws {
        var configuration = CoreAuthConfiguration()
        configuration.pairingMaxFailures = 100
        configuration.pairingRateLimit = 3
        configuration.pairingRateWindow = 60
        let service = try fixture.makeService(configuration: configuration)
        let offer = try service.openPairing()
        let wrong = try CoreAuthPairingClient(code: offer.code == "ABCDEFGHJK" ? "KJHGFEDCBA" : "ABCDEFGHJK", deviceName: "Eve")
        for _ in 0..<3 {
            #expect(throws: (any Error).self) { try service.completePairing(wrong.request) }
        }
        let right = try CoreAuthPairingClient(code: offer.code, deviceName: "B")
        do {
            _ = try service.completePairing(right.request)
            Issue.record("expected rate limit")
        } catch let CoreAuthError.rateLimited(retryAfter) {
            #expect(retryAfter > 0 && retryAfter <= 60)
        }
        // 被限速的请求不消耗配对码；窗口过后正确的码仍可使用。
        fixture.clock.advance(61)
        #expect(service.pairingState() != .closed(.locked))
        _ = try right.complete(try service.completePairing(right.request))
        #expect(service.pairedDevices().count == 1)
    }

    @Test func malformedPairRequestsDoNotConsumeTheCode() throws {
        let service = try fixture.makeService()
        let offer = try service.openPairing()
        let client = try CoreAuthPairingClient(code: offer.code, deviceName: "B")
        var bad = client.request
        bad.clientNonce = "AAAA"
        #expect(throws: CoreAuthError.malformed("pair request")) { try service.completePairing(bad) }
        bad = client.request
        bad.version = 2
        #expect(throws: CoreAuthError.malformed("pair request")) { try service.completePairing(bad) }
        bad = client.request
        bad.deviceName = String(repeating: "x", count: 300)
        #expect(throws: CoreAuthError.malformed("pair request")) { try service.completePairing(bad) }
        _ = try client.complete(try service.completePairing(client.request))
    }

    @Test func tamperedDeviceNameInvalidatesProof() throws {
        let service = try fixture.makeService()
        let offer = try service.openPairing()
        var request = try CoreAuthPairingClient(code: offer.code, deviceName: "B").request
        request.deviceName = "Mallory"
        #expect(throws: CoreAuthError.pairingRejected(remainingAttempts: 4)) { try service.completePairing(request) }
    }

    @Test func concurrentPairingWithSameCodeSucceedsOnce() throws {
        let service = try fixture.makeService()
        let offer = try service.openPairing()
        let requests = try (0..<16).map { _ in try CoreAuthPairingClient(code: offer.code, deviceName: "B").request }
        let lock = NSLock()
        var successes = 0
        DispatchQueue.concurrentPerform(iterations: requests.count) { index in
            if (try? service.completePairing(requests[index])) != nil {
                lock.lock()
                successes += 1
                lock.unlock()
            }
        }
        #expect(successes == 1)
        #expect(service.pairedDevices().count == 1)
    }

    // MARK: 假服务 / 响应篡改

    @Test func clientRejectsResponsesFromServicesThatDoNotKnowTheCode() throws {
        let real = try fixture.makeService()
        let fake = try fixture.makeService(directory: fixture.root.appendingPathComponent("fake/auth"))
        let offer = try real.openPairing()
        let client = try CoreAuthPairingClient(code: offer.code, deviceName: "B")

        // 1) 假服务无法验证 B 的 proof（它不知道码），也就生成不出可用响应。
        _ = try fake.openPairing()
        #expect(throws: CoreAuthError.pairingRejected(remainingAttempts: 4)) { try fake.completePairing(client.request) }

        // 2) 假服务随便编一个响应。
        let garbage = CoreAuthPairResponse(version: 1,
                                           serverNonce: CoreAuthEncoding.base64URL(CoreAuthRandom.bytes(32)),
                                           sealed: CoreAuthEncoding.base64URL(CoreAuthRandom.bytes(120)))
        #expect(throws: CoreAuthError.serverProofInvalid) { try client.complete(garbage) }

        // 3) 假服务用它自己的另一个码/B' 的会话回应。
        let fakeOffer = try fake.openPairing()
        let otherClient = try CoreAuthPairingClient(code: fakeOffer.code, deviceName: "B")
        let foreign = try fake.completePairing(otherClient.request)
        #expect(throws: CoreAuthError.serverProofInvalid) { try client.complete(foreign) }

        // 4) 真响应被篡改一个字节。
        var real1 = try real.completePairing(client.request)
        var sealed = try #require(CoreAuthEncoding.data(fromBase64URL: real1.sealed))
        sealed[sealed.count / 2] ^= 0x01
        let tampered = CoreAuthPairResponse(version: real1.version, serverNonce: real1.serverNonce,
                                            sealed: CoreAuthEncoding.base64URL(sealed))
        #expect(throws: CoreAuthError.serverProofInvalid) { try client.complete(tampered) }
        // 5) serverNonce 被替换（响应与会话不匹配）。
        real1.serverNonce = CoreAuthEncoding.base64URL(CoreAuthRandom.bytes(32))
        #expect(throws: CoreAuthError.serverProofInvalid) { try client.complete(real1) }
    }

    // MARK: 设备管理

    @Test func deviceLimitBlocksNewPairingsWithoutConsumingTheCode() throws {
        var configuration = CoreAuthConfiguration()
        configuration.maxDevices = 1
        let service = try fixture.makeService(configuration: configuration)
        let first = try fixture.pair(service, name: "B1")
        #expect(throws: CoreAuthError.deviceLimit) { try service.openPairing() }
        try service.revokeDevice(keyID: first.keyID)
        _ = try fixture.pair(service, name: "B2")
        #expect(service.pairedDevices().map(\.name) == ["B2"])
    }

    @Test func revocationPersistsAcrossRestart() throws {
        let service = try fixture.makeService()
        let token = try fixture.pair(service)
        try service.revokeDevice(keyID: token.keyID)
        let restarted = try fixture.makeService()
        #expect(restarted.pairedDevices().isEmpty)
        #expect(throws: CoreAuthError.unknownKey) { try fixture.roundTrip(restarted, try fixture.makeSigner(token)) }
    }

    @Test func deviceNamesAreSanitized() throws {
        #expect(CoreAuthPairingCrypto.sanitizeDeviceName("") == "Device")
        #expect(CoreAuthPairingCrypto.sanitizeDeviceName(" \n\t ") == "Device")
        #expect(CoreAuthPairingCrypto.sanitizeDeviceName("A\u{202E}B\u{0000}C") == "ABC")
        #expect(CoreAuthPairingCrypto.sanitizeDeviceName(String(repeating: "界", count: 100)).count == 64)
    }

    @Test func clientRefusesToStoreALocalOrInvalidCredentialEvenIfCorrectlySealed() throws {
        let service = try fixture.makeService()
        let token = try fixture.pair(service)
        #expect(token.keyID != CoreAuthCredential.localKeyID)

        let code = "ABCDEFGHJK"
        let client = try CoreAuthPairingClient(code: code, deviceName: "B")
        let clientNonce = try #require(CoreAuthEncoding.data(fromBase64URL: client.request.clientNonce))
        let serverNonce = CoreAuthRandom.bytes(32)
        func respond(with credential: CoreAuthCredential) throws -> CoreAuthPairResponse {
            let box = try ChaChaPoly.seal(
                try CoreAuthJSON.encode(credential),
                using: CoreAuthPairingCrypto.sealKey(code: code, clientNonce: clientNonce, serverNonce: serverNonce),
                authenticating: CoreAuthPairingCrypto.sealAssociatedData(clientNonce: clientNonce, serverNonce: serverNonce))
            return CoreAuthPairResponse(version: 1, serverNonce: CoreAuthEncoding.base64URL(serverNonce),
                                        sealed: CoreAuthEncoding.base64URL(box.combined))
        }
        var hostile = service.localCredential
        #expect(throws: CoreAuthError.serverProofInvalid) { try client.complete(try respond(with: hostile)) }
        hostile = token
        hostile.secret = Data(repeating: 1, count: 8)
        #expect(throws: CoreAuthError.serverProofInvalid) { try client.complete(try respond(with: hostile)) }
        // 对照：形状正确的凭据可以被接受。
        #expect(try client.complete(try respond(with: token)) == token)
    }
}
