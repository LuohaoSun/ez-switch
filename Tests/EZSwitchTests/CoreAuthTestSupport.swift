import Darwin
import Foundation
import Testing
@testable import EZSwitch

/// 可手动推进的时钟，注入 `CoreAuthService` / `CoreAuthSigner`。
final class CoreAuthTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    var date: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

/// 每个测试独立的临时目录（仅在系统临时目录内读写，不触碰真实用户配置）。
final class CoreAuthFixture {
    let root: URL
    let clock = CoreAuthTestClock()

    init() {
        root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ezs-coreauth-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var hostDirectory: URL { root.appendingPathComponent("host/auth", isDirectory: true) }
    var clientDirectory: URL { root.appendingPathComponent("client/auth", isDirectory: true) }

    func makeService(configuration: CoreAuthConfiguration = CoreAuthConfiguration(),
                     directory: URL? = nil) throws -> CoreAuthService {
        try CoreAuthService(directory: directory ?? hostDirectory, configuration: configuration,
                            now: { [clock] in clock.date })
    }

    func makeSigner(_ credential: CoreAuthCredential) throws -> CoreAuthSigner {
        try CoreAuthSigner(credential: credential, now: { [clock] in clock.date })
    }

    func headers(_ signed: CoreAuthSignedRequest) throws -> CoreAuthRequestHeaders {
        try CoreAuthRequestHeaders.parse { signed.headers[$0] }
    }

    /// 签名并认证一次请求。
    @discardableResult
    func roundTrip(_ service: CoreAuthService, _ signer: CoreAuthSigner, method: String = "GET",
                   target: String = "/v2/status", body: CoreAuthBody = .empty)
        throws -> (signed: CoreAuthSignedRequest, authenticated: CoreAuthAuthenticated) {
        let signed = try signer.sign(method: method, target: target, body: body)
        let authenticated = try service.authenticate(method: method, target: target, body: body,
                                                     headers: try headers(signed))
        return (signed, authenticated)
    }

    /// 完整配对：A 开启 → B 输入展示码 → Core 返回 → B 解开。
    func pair(_ service: CoreAuthService, name: String = "Bob's Mac") throws -> CoreAuthCredential {
        let offer = try service.openPairing()
        let client = try CoreAuthPairingClient(code: offer.displayCode, deviceName: name)
        return try client.complete(try service.completePairing(client.request))
    }
}

func coreAuthPermissions(_ url: URL) -> Int? {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { return nil }
    return Int(info.st_mode & 0o777)
}
