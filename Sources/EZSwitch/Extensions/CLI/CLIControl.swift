import Foundation
import Darwin
import NIOCore
import NIOPosix

/// The control socket lives in a private directory, separate from the public model API.
enum CLIControlPath {
    static func directory(for configURL: URL) -> URL {
        configURL.deletingLastPathComponent().appendingPathComponent("ezs-control", isDirectory: true)
    }

    static func socket(for configURL: URL) -> URL {
        directory(for: configURL).appendingPathComponent("control.sock")
    }
}

/// 控制协议的响应编码。非主线程隔离，事件循环线程可直接调用。
/// 响应永远是单行紧凑 JSON；超过 1 MiB（含结尾换行）改为明确错误，绝不截断 JSON。
enum CLIReplyEncoding {
    static func failure(_ message: String) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["ok": false, "message": message]))
            ?? Data(#"{"ok":false,"message":"serialization failed"}"#.utf8)
    }

    static func encode(_ reply: [String: Any]) -> Data {
        guard let data = try? JSONSerialization.data(withJSONObject: reply) else {
            return failure("serialization failed")
        }
        return capped(data)
    }

    static func capped(_ data: Data) -> Data {
        data.count + 1 > CLIUsage.maxResponseBytes
            ? failure("response too large; reduce limit or narrow the date range")
            : data
    }
}

@MainActor
final class CLIControlServer {
    /// 单行请求（不含换行）→ 单个 JSON 响应（不含换行）。本机处理与转发给核心共用同一个套接字实现。
    typealias Respond = @MainActor @Sendable (Data) async -> Data

    private var group: MultiThreadedEventLoopGroup?
    private let socketURL: URL
    private var channel: Channel?

    init(configURL: URL) {
        socketURL = CLIControlPath.socket(for: configURL)
    }

    /// 本机处理：命令在 `store` 上执行（核心宿主，无需 GUI）。
    func start(store: ConfigStore) throws {
        try start(respond: { [store] line in await CoreCLI.dispatch(line, store: store) })
    }

    func start(respond: @escaping Respond) throws {
        guard channel == nil else { return }
        let directory = socketURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard chmod(directory.path, 0o700) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        // A stale socket may remain after a crash. Never remove an active listener.
        if FileManager.default.fileExists(atPath: socketURL.path) {
            var statBuffer = stat()
            guard lstat(socketURL.path, &statBuffer) == 0,
                  (statBuffer.st_mode & mode_t(S_IFMT)) == mode_t(S_IFSOCK) else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EEXIST))
            }
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            if fd >= 0 {
                var address = sockaddr_un()
                address.sun_family = sa_family_t(AF_UNIX)
                let bytes = Array(socketURL.path.utf8CString)
                guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
                    Darwin.close(fd)
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG))
                }
                withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
                let connected = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
                    }
                }
                let connectionError = errno
                Darwin.close(fd)
                if connected { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EADDRINUSE)) }
                guard connectionError == ECONNREFUSED || connectionError == ENOENT else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(connectionError))
                }
            } else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            try FileManager.default.removeItem(at: socketURL)
        }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.group = group
        let bootstrap = ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(CLIControlHandler(respond: respond))
            }
        do {
            channel = try bootstrap.bind(unixDomainSocketPath: socketURL.path).wait()
            guard chmod(socketURL.path, 0o600) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            stop()
            throw error
        }
    }

    /// NIO ServerSocket 关闭时清理自己绑定的 Unix 套接字，禁止随后再按路径删除。
    /// 先关闭监听再停掉独立的 CLI 事件循环，确保下次启用可立即重新绑定。
    func stop() {
        try? channel?.close().wait()
        channel = nil
        try? group?.syncShutdownGracefully()
        group = nil
    }
}

private final class CLIControlHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let respond: CLIControlServer.Respond
    private var input = Data()
    private var submitted = false
    /// 仅在本连接的事件循环线程读写。连接提前断开时取消，避免转发请求悬挂。
    private var pending: Task<Void, Never>?

    init(respond: @escaping CLIControlServer.Respond) { self.respond = respond }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !submitted else { return }
        var buffer = unwrapInboundIn(data)
        guard let bytes = buffer.readBytes(length: buffer.readableBytes) else { return }
        input.append(contentsOf: bytes)
        guard input.count <= 64 * 1024 else {
            submitted = true
            Self.write(CLIReplyEncoding.failure("command too large"), to: context.channel)
            return
        }
        guard let newline = input.firstIndex(of: 10) else { return }
        submitted = true
        let line = Data(input.prefix(upTo: newline))
        let channel = context.channel
        pending = Task { @MainActor [respond] in
            guard channel.isActive, !Task.isCancelled else { return }
            // `usage` 的 snapshot 查询或转发都在非阻塞的 await 路径上完成，不占用主线程。
            let reply = await respond(line)
            guard channel.isActive, !Task.isCancelled else { return }
            channel.eventLoop.execute {
                Self.write(reply, to: channel)
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        pending?.cancel()
        pending = nil
        context.fireChannelInactive()
    }

    private static func write(_ reply: Data, to channel: Channel) {
        // 守住 1 MiB 上限（含结尾换行）：过大的完整响应改为明确错误，绝不截断 JSON。
        var data = CLIReplyEncoding.capped(reply)
        data.append(10)
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        channel.writeAndFlush(buffer).whenComplete { _ in channel.close(promise: nil) }
    }
}

extension ConfigStore {
    func handleCLICommand(_ data: Data) -> [String: Any] {
        guard let request = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let command = request["command"] as? String else {
            return ["ok": false, "message": "invalid command"]
        }
        switch command {
        case "list":
            let remotes = Dictionary(uniqueKeysWithValues: config.remotes.map { ($0.id, $0) })
            let routes: [[String: String]] = config.fakes.map { fake in
                let remote = router.activeRemoteID(fakeID: fake.id).flatMap { remotes[$0] }
                return ["modelID": fake.fakeModelID,
                        "provider": remote.map { splitProviderModel($0.name).provider } ?? "",
                        "model": remote?.model ?? ""]
            }
            let providers: [[String: Any]] = groupedRemotes().map { group in
                ["name": group.provider,
                 "models": group.remotes.map { ["id": $0.id.uuidString, "model": $0.model] }]
            }
            return ["ok": true, "routes": routes, "providers": providers]
        case "set":
            guard let fakeID = request["fakeID"] as? String,
                  let fake = config.fakes.first(where: { $0.fakeModelID == fakeID }) else {
                return ["ok": false, "message": "route not found"]
            }
            let matches: [RemoteModel]
            if let idString = request["remoteID"] as? String {
                guard let id = UUID(uuidString: idString) else {
                    return ["ok": false, "message": "invalid remote UUID"]
                }
                matches = config.remotes.filter { $0.id == id }
            } else if let provider = request["provider"] as? String,
                      let model = request["model"] as? String {
                matches = config.remotes.filter {
                    splitProviderModel($0.name).provider == provider && $0.model == model
                }
            } else {
                return ["ok": false, "message": "provide --provider and --model, or --remote-id"]
            }
            guard matches.count == 1, let remote = matches.first else {
                return ["ok": false, "message": matches.isEmpty ? "upstream model not found" : "ambiguous upstream model; use --remote-id"]
            }
            // 每个分支内部各保存一次，不额外再 save；写盘失败必须如实回传。
            let outcome = fake.orderedRemoteIDs.contains(remote.id)
                ? selectRouteModelOutcome(fakeID: fake.id, remoteID: remote.id)
                : setRoute(fakeID: fake.id, remoteID: remote.id)
            guard let outcome else {
                return ["ok": false, "message": "route not found"]
            }
            guard outcome.succeeded else {
                return ["ok": false, "message": outcome.failureMessage
                    ?? "route changed in memory but not saved; the change may not survive a restart"]
            }
            return ["ok": true, "message": "\(fakeID) → \(splitProviderModel(remote.name).provider) / \(remote.model)"]
        default:
            return ["ok": false, "message": "unknown command"]
        }
    }
}
