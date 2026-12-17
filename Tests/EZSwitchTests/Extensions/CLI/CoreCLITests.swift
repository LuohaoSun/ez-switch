import Combine
import Darwin
import Foundation
import Testing
@testable import EZSwitch

private let secretKey = "sk-core-secret-key"

/// 替身核心：记录收到的请求并返回预设结果。不接触真实配置、服务或网络。
private final class FakeCore: @unchecked Sendable {
    struct Call { let path: String; let method: String; let body: Data? }

    private let lock = NSLock()
    private var recorded: [Call] = []
    private var result: Result<Data, Error>

    init(_ result: Result<Data, Error>) { self.result = result }

    var calls: [Call] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    func set(_ result: Result<Data, Error>) {
        lock.lock(); defer { lock.unlock() }
        self.result = result
    }

    func record(_ path: String, _ method: String, _ body: Data?) throws -> Data {
        lock.lock()
        recorded.append(Call(path: path, method: method, body: body))
        let result = self.result
        lock.unlock()
        return try result.get()
    }
}

private struct SecretFailure: Error, LocalizedError {
    var errorDescription: String? { "token sk-secret-123 refused by https://core.example" }
}

private struct Fixture {
    let directory: URL
    let url: URL
    let store: ConfigStore
    let one: RemoteModel
    let two: RemoteModel

    var socketPath: String { CLIControlPath.socket(for: url).path }
}

/// 阻塞式单次套接字往返；在后台队列运行，避免占住主线程而卡死需要主线程的服务端。
private func exchange(socketPath: String, line: String) async -> String? {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(returning: blockingExchange(socketPath: socketPath, line: line))
        }
    }
}

private func blockingExchange(socketPath: String, line: String) -> String? {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { Darwin.close(fd) }
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(socketPath.utf8CString)
    guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else { return nil }
    let request = Array((line + "\n").utf8)
    guard Darwin.write(fd, request, request.count) == request.count else { return nil }
    var reply = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while !reply.contains(10) {
        let count = Darwin.read(fd, &buffer, buffer.count)
        if count <= 0 { break }
        reply.append(contentsOf: buffer.prefix(count))
    }
    guard let newline = reply.firstIndex(of: 10) else { return nil }
    return String(decoding: reply[..<newline], as: UTF8.self)
}

@MainActor
@Suite("Core CLI")
struct CoreCLITests {
    /// 路径需足够短以满足 sockaddr_un.sun_path。
    private func fixture() throws -> Fixture {
        let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("ezs-core-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let one = RemoteModel(id: UUID(), name: "Alpha · one", apiKey: secretKey, model: "one",
                              extraHeaders: [:], apiEndpoints: .all(baseURL: "https://example.test/v1"))
        let two = RemoteModel(id: UUID(), name: "Alpha · two", apiKey: secretKey, model: "two",
                              extraHeaders: [:], apiEndpoints: one.apiEndpoints)
        let fake = FakeModel(id: UUID(), fakeModelID: "main", displayName: "main", remoteID: one.id)
        let url = directory.appendingPathComponent("config.json")
        try JSONEncoder().encode(AppConfig(port: 0, remotes: [one, two], fakes: [fake])).write(to: url)
        return Fixture(directory: directory, url: url, store: ConfigStore(configURL: url), one: one, two: two)
    }

    private func parse(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func send(_ fixture: Fixture, _ line: String) async throws -> String {
        let reply = await exchange(socketPath: fixture.socketPath, line: line)
        return try #require(reply)
    }

    private func setCommand(_ remote: RemoteModel) -> String {
        #"{"command":"set","fakeID":"main","remoteID":"\#(remote.id.uuidString)"}"#
    }

    // MARK: 核心侧 handle

    @Test func handleRunsOnTheCoreStoreAndNeverReturnsKeys() async throws {
        let core = try fixture()
        defer { try? FileManager.default.removeItem(at: core.directory) }

        let listed = try await CoreCLI.handle(Data(#"{"command":"list"}"#.utf8), store: core.store)
        #expect(try parse(listed)["ok"] as? Bool == true)
        #expect(!String(decoding: listed, as: UTF8.self).contains(secretKey))
        #expect(!listed.contains(10))

        let changed = try await CoreCLI.handle(Data(setCommand(core.two).utf8), store: core.store)
        #expect(try parse(changed)["ok"] as? Bool == true)
        #expect(!String(decoding: changed, as: UTF8.self).contains(secretKey))
        #expect(core.store.router.route(fakeModelID: "main")?.remote.id == core.two.id)
        let persisted = try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: core.url))
        #expect(persisted.fakes.first?.remoteID == core.two.id)

        let invalid = try await CoreCLI.handle(Data("not json".utf8), store: core.store)
        #expect(try parse(invalid)["ok"] as? Bool == false)
    }

    @Test func handleRejectsOversizedBodiesAndHonorsDisabledCLI() async throws {
        let core = try fixture()
        defer { try? FileManager.default.removeItem(at: core.directory) }

        let oversized = Data(repeating: 0x20, count: CoreCLI.maxRequestBytes + 1)
        do {
            _ = try await CoreCLI.handle(oversized, store: core.store)
            Issue.record("expected requestTooLarge")
        } catch {
            #expect(error as? CoreCLIError == .requestTooLarge)
        }

        core.store.updateExtensions { $0.setCLIEnabled(false) }
        let refused = try await CoreCLI.handle(Data(setCommand(core.two).utf8), store: core.store)
        #expect(try parse(refused)["ok"] as? Bool == false)
        #expect(core.store.router.route(fakeModelID: "main")?.remote.id == core.one.id)
    }

    // MARK: 连接者前端转发

    @Test func frontendForwardsToCoreHandleAndLeavesLocalStoreUntouched() async throws {
        let core = try fixture()
        let frontend = try fixture()
        defer {
            try? FileManager.default.removeItem(at: core.directory)
            try? FileManager.default.removeItem(at: frontend.directory)
        }
        let service = CLIService()
        defer { service.detach() }
        let coreStore = core.store
        service.attach(store: frontend.store) { _, _, body in
            try await CoreCLI.handle(body ?? Data(), store: coreStore)
        }
        #expect(service.errorMessage == nil)
        var info = stat()
        #expect(lstat(frontend.socketPath, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFSOCK)
        #expect(info.st_mode & 0o777 == 0o600)

        let raw = try await send(frontend, setCommand(core.two))
        #expect(try parse(Data(raw.utf8))["ok"] as? Bool == true)
        #expect(!raw.contains(secretKey))
        #expect(core.store.router.route(fakeModelID: "main")?.remote.id == core.two.id)
        // 前端本机路由与落盘配置都没有变化。
        #expect(frontend.store.router.route(fakeModelID: "main")?.remote.id == frontend.one.id)
        let local = try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: frontend.url))
        #expect(local.fakes.first?.remoteID == frontend.one.id)

        let listed = try parse(Data(try await send(frontend, #"{"command":"list"}"#).utf8))
        #expect(listed["ok"] as? Bool == true)
        #expect(listed["routes"] != nil)
    }

    @Test func forwardedRequestIsRawBodyPostToTheCoreAPI() async throws {
        let frontend = try fixture()
        defer { try? FileManager.default.removeItem(at: frontend.directory) }
        let core = FakeCore(.success(Data(#"{"ok":true,"message":"forwarded"}"#.utf8)))
        let service = CLIService()
        defer { service.detach() }
        service.attach(store: frontend.store) { path, method, body in try core.record(path, method, body) }

        let line = setCommand(frontend.two)
        let reply = try parse(Data(try await send(frontend, line).utf8))
        #expect(reply["message"] as? String == "forwarded")
        let call = try #require(core.calls.first)
        #expect(core.calls.count == 1)
        #expect(call.path == "/api/v1/cli")
        #expect(call.method == "POST")
        #expect(call.body == Data(line.utf8))
        #expect(frontend.store.router.route(fakeModelID: "main")?.remote.id == frontend.one.id)
    }

    @Test func invalidCommandsAreRejectedWithoutContactingTheCore() async throws {
        let frontend = try fixture()
        defer { try? FileManager.default.removeItem(at: frontend.directory) }
        let core = FakeCore(.success(Data(#"{"ok":true}"#.utf8)))
        let service = CLIService()
        defer { service.detach() }
        service.attach(store: frontend.store) { path, method, body in try core.record(path, method, body) }

        for line in ["garbage", #"{"foo":1}"#, #"{"command":7}"#, "[]"] {
            let reply = try parse(Data(try await send(frontend, line).utf8))
            #expect(reply["ok"] as? Bool == false)
            #expect(reply["message"] as? String == "invalid command")
        }
        #expect(core.calls.isEmpty)
    }

    @Test func transportFailureReturnsAFixedMessageWithoutSecrets() async throws {
        let frontend = try fixture()
        defer { try? FileManager.default.removeItem(at: frontend.directory) }
        let core = FakeCore(.failure(SecretFailure()))
        let service = CLIService()
        defer { service.detach() }
        service.attach(store: frontend.store) { path, method, body in try core.record(path, method, body) }

        let raw = try await send(frontend, #"{"command":"list"}"#)
        let reply = try parse(Data(raw.utf8))
        #expect(reply["ok"] as? Bool == false)
        #expect(!raw.contains("sk-secret-123"))
        #expect(!raw.contains("core.example"))
        #expect(frontend.store.router.route(fakeModelID: "main")?.remote.id == frontend.one.id)
    }

    @Test func malformedCoreRepliesAreRejectedAndMultilineRepliesCompacted() async throws {
        let frontend = try fixture()
        defer { try? FileManager.default.removeItem(at: frontend.directory) }
        let core = FakeCore(.success(Data("not json".utf8)))
        let service = CLIService()
        defer { service.detach() }
        service.attach(store: frontend.store) { path, method, body in try core.record(path, method, body) }
        let list = #"{"command":"list"}"#

        for bad in ["not json", #"{"ok":1}"#, #"{"message":"x"}"#, "[]"] {
            core.set(.success(Data(bad.utf8)))
            let reply = try parse(Data(try await send(frontend, list).utf8))
            #expect(reply["ok"] as? Bool == false)
            #expect(reply["message"] as? String == "invalid response from core")
        }

        core.set(.success(Data("{\n  \"ok\": true,\n  \"message\": \"a\"\n}".utf8)))
        let reply = try parse(Data(try await send(frontend, list).utf8))
        #expect(reply["ok"] as? Bool == true)
        #expect(reply["message"] as? String == "a")

        let huge = String(repeating: "x", count: CLIUsage.maxResponseBytes)
        core.set(.success(Data(#"{"ok":true,"message":"\#(huge)"}"#.utf8)))
        let tooLarge = try parse(Data(try await send(frontend, list).utf8))
        #expect(tooLarge["ok"] as? Bool == false)
    }

    // MARK: 生命周期

    @Test func attachReplacesLocalServiceAndDetachRemovesTheSocket() async throws {
        let frontend = try fixture()
        defer { try? FileManager.default.removeItem(at: frontend.directory) }
        let core = FakeCore(.success(Data(#"{"ok":true,"message":"forwarded"}"#.utf8)))
        let service = CLIService()
        defer { service.detach() }

        // 本机服务先启动，attach 之后必须被转发取代。
        service.observe(frontend.store, running: Just(true).eraseToAnyPublisher())
        #expect(FileManager.default.fileExists(atPath: frontend.socketPath))
        service.attach(store: frontend.store) { path, method, body in try core.record(path, method, body) }
        #expect(service.isForwarding)
        #expect(service.errorMessage == nil)
        #expect(FileManager.default.fileExists(atPath: frontend.socketPath))

        let first = try parse(Data(try await send(frontend, setCommand(frontend.two)).utf8))
        #expect(first["message"] as? String == "forwarded")
        #expect(frontend.store.router.route(fakeModelID: "main")?.remote.id == frontend.one.id)

        // 之后的本机 start 不能让本机 store 重新执行命令；本机代理没运行也照常转发。
        service.start(in: frontend.store)
        let second = try parse(Data(try await send(frontend, #"{"command":"list"}"#).utf8))
        #expect(second["message"] as? String == "forwarded")
        #expect(core.calls.count == 2)

        // 本机开关仍然生效。
        frontend.store.updateExtensions { $0.setCLIEnabled(false) }
        #expect(!FileManager.default.fileExists(atPath: frontend.socketPath))
        frontend.store.updateExtensions { $0.setCLIEnabled(true) }
        #expect(FileManager.default.fileExists(atPath: frontend.socketPath))

        service.detach()
        #expect(!service.isForwarding)
        #expect(!FileManager.default.fileExists(atPath: frontend.socketPath))
    }

    @Test func forwardingFailsWithoutRemovingAnUnrelatedFile() throws {
        let frontend = try fixture()
        defer { try? FileManager.default.removeItem(at: frontend.directory) }
        let socket = CLIControlPath.socket(for: frontend.url)
        try FileManager.default.createDirectory(at: socket.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let original = Data("keep".utf8)
        try original.write(to: socket)
        let service = CLIService()
        defer { service.detach() }
        service.attach(store: frontend.store) { _, _, _ in Data() }
        #expect(service.errorMessage != nil)
        #expect(try Data(contentsOf: socket) == original)
    }
}
