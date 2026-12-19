import Darwin
import Foundation
import Testing
@testable import EZSwitch

// 真实宿主启动烟测：用「真实的」CoreSupervisor + CoreFrontendSupervision hooks + CoreTransport 认证，
// 拉起一个真实的内置 `ezswitch-core`，走完 启动 → UI 退出(detach) → UI 重开接管 → 重启 → 停止。
//
// 运行条件（缺失/无效时整条测试按条件跳过，不报错）：
//   环境变量 EZSWITCH_SMOKE_CORE = 内置 ezswitch-core 可执行文件的绝对路径，例如
//     swift build --product ezswitch-core
//     EZSWITCH_SMOKE_CORE="$(swift build --show-bin-path)/ezswitch-core" \
//       swift test --filter CoreProcessSmokeTests
//
// 隔离（全部落在一次性 mkdtemp 沙箱内，不触碰真实用户数据、真实 Core，更不会碰 8788）：
// - 临时配置：EZSWITCH_CONFIG=<沙箱>/c/config.json（预先写入随机端口的空配置）；
//   Core 的 auth 目录、usage.sqlite 都由它派生，因此与真实账户的数据完全分离。
// - 临时核心安装目录：CoreSupervisorConfiguration.rootDirectory=<沙箱>/core（versions/ staging/ logs/ state.json）。
// - 随机回环端口：30000..<49000 内随机、先试绑定确认空闲，且绝不等于 8788；Core 只绑定 127.0.0.1。
// - 隔离 CLI 路径：CLI 控制套接字位于 <配置目录>/ezs-control/control.sock，即 <沙箱>/c/ezs-control/…。
// - Core 启动环境是最小白名单（PATH/HOME/TMPDIR/LANG/EZSWITCH_CONFIG/EZSWITCH_PORT），不继承测试进程环境。
// - 凭据只从沙箱 auth 目录读取（CoreUserCredentialStore(directory:)）；从不使用任何 `.shared` 单例、
//   `CoreSupervisorConfiguration.standard()`、默认凭据目录或 CorePreferences。
//
// 只清理自己创建的进程：
// - 绝不按进程名查找/终止；只对「可执行路径位于本沙箱私有 versions/ 目录内、属主为当前用户」的进程发信号，
//   且每次发信号前重新核对完整身份（pid + 启动时间 + uid + 路径）。
// - 测试前后各记录一次沙箱之外的 `ezswitch-core` 进程（排除系统临时目录里的测试夹具），结束时断言它们原样存活。

// MARK: - 运行条件

private enum CoreSmokeEnvironment {
    static let variable = "EZSWITCH_SMOKE_CORE"

    /// 校验通过的内置 Core（规范化后的绝对路径）。缺失、非绝对路径、不存在或不可执行都返回 nil → 测试跳过。
    static let coreURL: URL? = {
        guard let raw = ProcessInfo.processInfo.environment[variable], !raw.isEmpty else { return nil }
        guard raw.hasPrefix("/") else {
            fputs("[core-smoke] \(variable) 必须是绝对路径，已跳过：\(raw)\n", stderr)
            return nil
        }
        let path = CorePath.canonical(raw)
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, access(path, X_OK) == 0 else {
            fputs("[core-smoke] \(variable) 指向的文件不存在或不可执行，已跳过：\(path)\n", stderr)
            return nil
        }
        return URL(fileURLWithPath: path)
    }()
}

private enum CoreSmokeError: Error, CustomStringConvertible {
    case sandbox(String)
    case unexpectedResponse(String)

    var description: String {
        switch self {
        case .sandbox(let detail): return "沙箱：\(detail)"
        case .unexpectedResponse(let detail): return "意外响应：\(detail)"
        }
    }
}

// MARK: - 记录器

private final class CoreSmokeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ line: String) { lock.lock(); storage.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}

/// 包在真实 hooks 外面的旁路记录：只记录，不改变真实 hooks 的行为与返回值。
private final class CoreSmokeRecorder: @unchecked Sendable {
    struct HealthCheck: Sendable, Equatable {
        let pid: Int32
        let version: String
        let healthy: Bool
    }

    private let lock = NSLock()
    private var checks: [HealthCheck] = []
    private var shutdowns: [Int32] = []
    private var failedShutdowns: [Int32] = []

    func recordHealth(pid: Int32, version: String, healthy: Bool) {
        lock.lock(); checks.append(HealthCheck(pid: pid, version: version, healthy: healthy)); lock.unlock()
    }
    func recordShutdownRequest(pid: Int32) { lock.lock(); shutdowns.append(pid); lock.unlock() }
    func recordShutdownFailure(pid: Int32) { lock.lock(); failedShutdowns.append(pid); lock.unlock() }

    var healthChecks: [HealthCheck] { lock.lock(); defer { lock.unlock() }; return checks }
    var shutdownRequests: [Int32] { lock.lock(); defer { lock.unlock() }; return shutdowns }
    var failedShutdownRequests: [Int32] { lock.lock(); defer { lock.unlock() }; return failedShutdowns }
}

/// 一次「UI 会话」：一个全新的 CoreSupervisor + 全新的 hooks（等价于前端进程重新打开）。
@MainActor
private struct CoreSmokeHost {
    let supervisor: CoreSupervisor
    let recorder: CoreSmokeRecorder
    let log: CoreSmokeLog
}

// MARK: - 沙箱

@MainActor
private final class CoreSmokeSandbox {
    static let forbiddenPort = 8788

    /// 一次性根目录（mkdtemp，0700，目录名以 `ezs-smk-` 开头）。
    let root: URL
    let core: URL
    let port: Int
    let configDirectory: URL
    let configURL: URL
    let authDirectory: URL
    let controlSocket: URL
    let coreRoot: URL
    let home: URL
    let tmp: URL

    private var hosts: [CoreSmokeHost] = []
    private var ownedPIDs = Set<Int32>()

    private init(root: URL, core: URL, port: Int) {
        self.root = root
        self.core = core
        self.port = port
        configDirectory = root.appendingPathComponent("c", isDirectory: true)
        configURL = configDirectory.appendingPathComponent("config.json")
        authDirectory = configDirectory.appendingPathComponent("auth", isDirectory: true)
        controlSocket = configDirectory.appendingPathComponent("ezs-control", isDirectory: true)
            .appendingPathComponent("control.sock")
        coreRoot = root.appendingPathComponent("core", isDirectory: true)
        home = root.appendingPathComponent("h", isDirectory: true)
        tmp = root.appendingPathComponent("t", isDirectory: true)
    }

    static func create(core: URL) throws -> CoreSmokeSandbox {
        let root = try makeRoot()
        do {
            let sandbox = CoreSmokeSandbox(root: root, core: core, port: try reserveLoopbackPort())
            try sandbox.prepare()
            return sandbox
        } catch {
            if root.lastPathComponent.hasPrefix("ezs-smk-") { try? FileManager.default.removeItem(at: root) }
            throw error
        }
    }

    /// Core 的完整启动环境（整体替换，不继承任何外部变量）。
    var environment: [String: String] {
        [
            "PATH": "/usr/bin:/bin",
            "HOME": home.path,
            "TMPDIR": tmp.path + "/",
            "LANG": "en_US.UTF-8",
            "EZSWITCH_CONFIG": configURL.path,
            "EZSWITCH_PORT": String(port),
        ]
    }

    /// Core 在私有目录里运行的副本所在位置（`proc_pidpath` 返回的是规范化后的真实路径）。
    var versionsPath: String { CorePath.canonical(coreRoot.path) + "/versions" }

    func executablePath(version: CoreVersion) -> String { versionsPath + "/\(version.rawValue)/ezswitch-core" }

    private func prepare() throws {
        for directory in [configDirectory, home, tmp] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        // 预先写入临时配置：随机端口 + 空供应商/路由。若 EZSWITCH_CONFIG 被无视，快照里就会出现示例/真实配置。
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(AppConfig(port: port, remotes: [], fakes: [])).write(to: configURL, options: .atomic)
        guard chmod(configURL.path, 0o600) == 0 else {
            throw CoreSmokeError.sandbox("无法设置临时配置权限")
        }
    }

    private static func makeRoot() throws -> URL {
        // Unix 套接字路径上限 104 字节：系统临时目录过长时退回 /tmp。
        for base in [NSTemporaryDirectory(), "/tmp"] {
            var template = Array((base as NSString).appendingPathComponent("ezs-smk-XXXXXX").utf8CString)
            guard mkdtemp(&template) != nil else { continue }
            let path = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if (path + "/c/ezs-control/control.sock").utf8.count < 100 {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
            rmdir(path)
        }
        throw CoreSmokeError.sandbox("无法创建足够短的临时目录（CLI 套接字路径上限 104 字节）")
    }

    private static func reserveLoopbackPort() throws -> Int {
        for _ in 0..<200 {
            let candidate = Int.random(in: 30_000..<49_000)
            if candidate != forbiddenPort, coreSmokeCanBind(port: candidate) { return candidate }
        }
        throw CoreSmokeError.sandbox("找不到空闲的随机回环端口")
    }

    // MARK: 宿主

    func makeConfiguration() -> CoreSupervisorConfiguration {
        var configuration = CoreSupervisorConfiguration(
            rootDirectory: coreRoot,
            signingPolicy: CoreFrontendSupervision.defaultSigningPolicy,
            bundledCoreURL: core)
        configuration.launchEnvironment = environment
        configuration.startupTimeout = 30
        configuration.pollInterval = 0.1
        configuration.healthCheckTimeout = 3
        configuration.shutdownRequestTimeout = 5
        configuration.shutdownTimeout = 10
        configuration.forceTerminateGrace = 3
        configuration.versionProbeTimeout = 10
        configuration.lockTimeout = 10
        // 保留健康监控（detach 必须真的停掉它），但不自动重启：失败要暴露出来，而不是悄悄再起一个 Core。
        configuration.monitorInterval = 0.5
        configuration.unhealthyThreshold = 6
        configuration.autoRestart = false
        return configuration
    }

    /// 新建一个「UI 会话」：真实的 `CoreFrontendSupervision.makeHooks`（沙箱凭据 + 沙箱端口），外加只读旁路记录。
    func makeHost() -> CoreSmokeHost {
        let recorder = CoreSmokeRecorder()
        let log = CoreSmokeLog()
        let port = self.port
        let real = CoreFrontendSupervision.makeHooks(
            credentials: CoreUserCredentialStore(directory: authDirectory),
            port: { port })
        let hooks = CoreSupervisorHooks(
            healthCheck: { context in
                let healthy = await real.healthCheck(context)
                recorder.recordHealth(pid: context.pid, version: context.version.rawValue, healthy: healthy)
                return healthy
            },
            requestShutdown: { context in
                recorder.recordShutdownRequest(pid: context.pid)
                do { try await real.requestShutdown(context) } catch {
                    recorder.recordShutdownFailure(pid: context.pid)
                    throw error
                }
            })
        let supervisor = CoreSupervisor(configuration: makeConfiguration(), hooks: hooks, log: { log.append($0) })
        let host = CoreSmokeHost(supervisor: supervisor, recorder: recorder, log: log)
        hosts.append(host)
        return host
    }

    func localCredential() throws -> CoreAuthCredential {
        try CoreUserCredentialStore(directory: authDirectory).credential(for: .local, port: port)
    }

    func makeTransport() throws -> CoreTransport {
        let credential = try localCredential()
        return CoreTransport(port: port, credential: credential, serverID: credential.serverID)
    }

    func loadState() -> CoreSupervisorState {
        CoreSupervisorStore(configuration: makeConfiguration(), verifier: SecurityCoreCodeVerifier()).loadState()
    }

    // MARK: 进程观察 / 清理

    func track(_ pid: Int32?) { if let pid { ownedPIDs.insert(pid) } }

    /// 本沙箱私有 versions 目录内的全部进程（路径前缀 + 属主校验由 inspector 完成）。
    func coreProcesses() -> [CoreProcessIdentity] {
        LibprocInspector().processes(executableUnder: versionsPath)
    }

    func isAlive(_ identity: CoreProcessIdentity) -> Bool {
        LibprocInspector().identity(pid: identity.pid) == identity
    }

    /// 同步清理：先停监控，再只对本沙箱 versions 目录内的进程发 SIGTERM → SIGKILL，回收子进程，最后删沙箱。
    func teardown(dumpDiagnostics: Bool) {
        for host in hosts { host.supervisor.detach() }
        if dumpDiagnostics { printDiagnostics() }

        let inspector = LibprocInspector()
        for identity in coreProcesses() {
            for (signalNumber, grace) in [(SIGTERM, 3.0), (SIGKILL, 2.0)] {
                guard inspector.identity(pid: identity.pid) == identity else { break }
                kill(identity.pid, signalNumber)
                let deadline = Date().addingTimeInterval(grace)
                while inspector.identity(pid: identity.pid) == identity, Date() < deadline { usleep(50_000) }
            }
        }
        // 回收本测试自己启动、已退出（僵尸）的子进程。只处理记录过的 pid，且身份已不存在时才回收。
        for pid in ownedPIDs where inspector.identity(pid: pid) == nil {
            var status: Int32 = 0
            _ = waitpid(pid, &status, WNOHANG)
        }

        let remaining = coreProcesses()
        guard remaining.isEmpty else {
            fputs("[core-smoke] 仍有进程未退出，保留沙箱以便排查：\(root.path)  pids=\(remaining.map(\.pid))\n", stderr)
            return
        }
        if root.lastPathComponent.hasPrefix("ezs-smk-") { try? FileManager.default.removeItem(at: root) }
    }

    private func printDiagnostics() {
        var text = "[core-smoke] 诊断，沙箱：\(root.path)\n"
        for (index, host) in hosts.enumerated() {
            text += "-- supervisor #\(index) 日志 --\n\(host.log.lines.joined(separator: "\n"))\n"
        }
        let logURL = coreRoot.appendingPathComponent("logs/core.log")
        if let content = try? String(contentsOf: logURL, encoding: .utf8) {
            text += "-- core.log（末 60 行）--\n"
                + content.split(separator: "\n", omittingEmptySubsequences: false).suffix(60).joined(separator: "\n")
                + "\n"
        }
        fputs(text, stderr)
    }
}

// MARK: - 小工具（均不依赖其它测试文件）

private struct CoreSmokeHealth {
    let status: String
    let version: String
    let pid: Int32
    let port: Int
}

private func coreSmokeHealth(_ transport: CoreTransport) async throws -> CoreSmokeHealth {
    let data = try await transport.request(CoreAPI.healthPath, method: "GET", body: nil)
    let health = try CoreHealth(data: data)
    guard health.isHealthy,
          let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let pid = object["pid"] as? Int, let port = health.port else {
        throw CoreSmokeError.unexpectedResponse("health 不健康或缺少 pid/port")
    }
    return CoreSmokeHealth(status: health.status, version: health.version,
                           pid: Int32(truncatingIfNeeded: pid), port: port)
}

/// SSE：取到第一条事件即返回；超时返回 nil。完成后取消事件流，不留后台任务。
private func coreSmokeFirstEvent(from transport: CoreTransport, timeout: TimeInterval) async -> CoreEvent? {
    await withTaskGroup(of: CoreEvent?.self) { group in
        group.addTask {
            do { for try await event in transport.events { return event } } catch {}
            return nil
        }
        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            return nil
        }
        var result: CoreEvent?
        for await candidate in group {
            if let candidate { result = candidate; break }
        }
        group.cancelAll()
        return result
    }
}

private func coreSmokeCapture(_ body: () async throws -> Void) async -> Error? {
    do { try await body(); return nil } catch { return error }
}

@MainActor
private func coreSmokeEventually(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    return condition()
}

private func coreSmokeLoopbackAddress(port: Int) -> sockaddr_in {
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(port).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    return address
}

/// 127.0.0.1:port 当前没有任何监听/占用（试绑定后立刻释放）。
private func coreSmokeCanBind(port: Int) -> Bool {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { Darwin.close(fd) }
    var address = coreSmokeLoopbackAddress(port: port)
    return withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
}

/// 127.0.0.1:port 上是否有监听者接受连接。
private func coreSmokeAcceptsConnections(port: Int) -> Bool {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { Darwin.close(fd) }
    var address = coreSmokeLoopbackAddress(port: port)
    return withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
}

private func coreSmokeUnixSocketAccepts(path: String) -> Bool {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { Darwin.close(fd) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8CString)
    guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return false }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
    return withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
        }
    }
}

/// 沙箱之外、属于当前用户的 `ezswitch-core` 进程（只读观察，不发任何信号）。
/// 排除系统临时目录：并行的其它测试会在那里编译并启动自己的伪 Core，它们随时会自行退出。
private func coreSmokeForeignCores() -> [CoreProcessIdentity] {
    let temporary = [NSTemporaryDirectory(), "/tmp"].map { CorePath.canonical($0) + "/" }
    return LibprocInspector().processes(executableUnder: "/")
        .filter { ($0.executablePath as NSString).lastPathComponent == "ezswitch-core" }
        .filter { identity in !temporary.contains { identity.executablePath.hasPrefix($0) } }
}

// MARK: - 烟测

@Suite("Core process smoke (real host + real ezswitch-core)", .serialized)
@MainActor
struct CoreProcessSmokeTests {
    @Test("真实 Core：启动 → UI detach → 重开接管 → 重启 → 停止",
          .enabled(if: CoreSmokeEnvironment.coreURL != nil,
                   "未设置 EZSWITCH_SMOKE_CORE（内置 ezswitch-core 的绝对路径）或路径无效，跳过真实 Core 烟测"),
          .timeLimit(.minutes(3)))
    func hostLifecycleAgainstBundledCore() async throws {
        let core = try #require(CoreSmokeEnvironment.coreURL)
        let inspector = LibprocInspector()
        let foreignBefore = coreSmokeForeignCores()

        let sandbox = try CoreSmokeSandbox.create(core: core)
        var completed = false
        defer { sandbox.teardown(dumpDiagnostics: !completed) }

        // MARK: 0. 隔离自检（任何一项不成立都说明可能碰到真实环境，先于一切启动）

        #expect(sandbox.port != 8788 && CorePort.isValid(sandbox.port), "端口必须是随机端口且绝不是 8788")
        #expect(sandbox.environment["EZSWITCH_PORT"] == String(sandbox.port))
        #expect(sandbox.environment["EZSWITCH_CONFIG"] == sandbox.configURL.path)
        #expect(Set(sandbox.environment.keys)
                    == ["PATH", "HOME", "TMPDIR", "LANG", "EZSWITCH_CONFIG", "EZSWITCH_PORT"],
                "Core 启动环境必须是最小白名单")
        let isolatedPaths = [sandbox.configURL, sandbox.authDirectory, sandbox.controlSocket,
                             sandbox.coreRoot, sandbox.home, sandbox.tmp].map(\.path)
        for path in isolatedPaths {
            #expect(path.hasPrefix(sandbox.root.path + "/"), "\(path) 必须位于沙箱内")
        }
        #expect(sandbox.controlSocket.path.utf8.count < 104, "CLI 套接字路径不能超过 sun_path 上限")
        #expect(!core.path.hasPrefix(sandbox.root.path + "/"))
        #expect(sandbox.coreProcesses().isEmpty)
        #expect(!coreSmokeAcceptsConnections(port: sandbox.port), "随机端口在启动前必须没有监听者")

        // MARK: 1. 首次启动（UI #1）

        let uiOne = sandbox.makeHost()
        #expect(uiOne.supervisor.configuration.rootDirectory.path.hasPrefix(sandbox.root.path + "/"))
        #expect(uiOne.supervisor.configuration.launchEnvironment == sandbox.environment)

        let started = try await uiOne.supervisor.ensureRunning()
        sandbox.track(started.pid)
        let pidOne = try #require(started.pid)
        #expect(started.phase == .running)
        #expect(!started.adopted, "首次启动是自己拉起的，不是接管")

        // 安装：只复制进临时核心目录，来源是 bundled，字节与源文件一致。
        let installedVersions = uiOne.supervisor.installedVersions()
        #expect(installedVersions.count == 1)
        let installed = try #require(installedVersions.first)
        let sourceDigest = try CoreFileChecks.sha256(of: core)
        #expect(installed.source == .bundled)
        #expect(installed.sha256 == sourceDigest)
        #expect(started.version == installed.version)

        // 进程：运行的是私有目录里的副本（不是源文件），属主为当前用户，位于独立会话/进程组。
        let identityOne = try #require(inspector.identity(pid: pidOne))
        #expect(identityOne.executablePath == sandbox.executablePath(version: installed.version))
        #expect(identityOne.executablePath != core.path)
        #expect(identityOne.uid == getuid())
        #expect(getpgid(pidOne) == pidOne && getpgrp() != pidOne, "Core 必须在独立会话中，不随前端退出")
        #expect(sandbox.coreProcesses().map(\.pid) == [pidOne])

        // 状态文件 / 私有凭据 / 临时配置没有被忽略。
        let stateOne = sandbox.loadState()
        #expect(stateOne.current?.identity == identityOne)
        #expect(stateOne.activeVersion == installed.version)
        #expect(FileManager.default.fileExists(
            atPath: sandbox.authDirectory.appendingPathComponent(CoreAuthService.localCredentialFile).path))

        // CoreTransport 认证：真实凭据能访问；health 报告的 pid/version/port 与被管理进程一致。
        let credentialOne = try sandbox.localCredential()
        let transport = try sandbox.makeTransport()
        let healthOne = try await coreSmokeHealth(transport)
        #expect(healthOne.pid == pidOne)
        #expect(healthOne.version == installed.version.rawValue)
        #expect(healthOne.port == sandbox.port)
        let guest = CoreTransport()
        let temporary = try await guest.connectCredential(port: sandbox.port)
        #expect(temporary.keyID != CoreAuthCredential.localKeyID)
        try guest.configure(port: sandbox.port, credential: temporary, serverID: temporary.serverID)
        let guestHealth = try await coreSmokeHealth(guest)
        #expect(guestHealth.pid == pidOne)
        let denied = await coreSmokeCapture {
            _ = try await guest.request(CoreAPI.shutdownPath, method: "POST", body: nil)
        }
        #expect((denied as? CoreTransportError)?.statusCode == 404)
        let versionInfo = try CoreVersionInfo(
            data: try await transport.request(CoreAPI.versionPath, method: "GET", body: nil))
        #expect(versionInfo.version == installed.version.rawValue)

        // 配置快照来自临时配置（随机端口、空路由），而不是示例配置或真实账户配置；磁盘文件也没被改写。
        let snapshot = try JSONDecoder().decode(
            CoreConfigSnapshot.self, from: try await transport.request(CoreAPI.configPath, method: "GET", body: nil))
        #expect(snapshot.config.port == sandbox.port)
        #expect(snapshot.config.remotes.isEmpty && snapshot.config.fakes.isEmpty)
        let onDisk = try JSONDecoder().decode(AppConfig.self, from: try Data(contentsOf: sandbox.configURL))
        #expect(onDisk.port == sandbox.port && onDisk.remotes.isEmpty && onDisk.fakes.isEmpty)

        // 认证确实被强制：错误密钥被拒绝；不带任何认证头的请求得到 401 且没有服务端证明。
        var forged = credentialOne
        forged.secret = CoreAuthRandom.bytes(CoreAuthWire.secretByteCount)
        let imposter = CoreTransport(port: sandbox.port, credential: forged, serverID: forged.serverID)
        let rejection = await coreSmokeCapture {
            _ = try await imposter.request(CoreAPI.healthPath, method: "GET", body: nil)
        }
        #expect((rejection as? CoreTransportError) == .rejected(status: 401), "错误密钥必须被拒绝：\(String(describing: rejection))")
        let anonymous = URLRequest(url: URL(string: "http://127.0.0.1:\(sandbox.port)\(CoreAPI.healthPath)")!)
        let (_, anonymousResponse) = try await URLSessionCoreHTTPClient(requestTimeout: 5).send(anonymous)
        #expect(anonymousResponse.statusCode == 401)
        #expect(anonymousResponse.value(forHTTPHeaderField: CoreAuthHeader.serverProof) == nil)

        // SSE 也走同一套认证：能收到第一条可识别的事件。
        let firstEvent = await coreSmokeFirstEvent(from: transport, timeout: 10)
        #expect(firstEvent != nil, "已认证的 SSE 事件流应在 10 秒内推送第一条事件")
        if let firstEvent {
            if case .unknown = CoreEventRouting.classify(firstEvent) {
                Issue.record("第一条 SSE 事件无法识别为配置/实时快照")
            }
        }

        #if EZSWITCH_CLI_EXTENSION
        // 隔离的 CLI 路径：Core 在沙箱配置目录下监听控制套接字（真实账户的套接字完全没被使用）。
        let socketPath = sandbox.controlSocket.path
        let listening = await coreSmokeEventually { coreSmokeUnixSocketAccepts(path: socketPath) }
        #expect(listening, "CLI 控制套接字应在沙箱内监听：\(socketPath)")
        #endif

        // 真实 hooks 已被使用：健康检查对这个 pid 返回过 true。
        #expect(uiOne.recorder.healthChecks.contains { $0.pid == pidOne && $0.healthy })
        #expect(uiOne.recorder.shutdownRequests.isEmpty)

        // MARK: 2. 模拟 UI 退出：detach（核心必须继续运行，监控必须停止）

        uiOne.supervisor.detach()
        try await Task.sleep(nanoseconds: 600_000_000)
        let checksAfterDetach = uiOne.recorder.healthChecks.count
        try await Task.sleep(nanoseconds: 1_500_000_000)
        #expect(uiOne.recorder.healthChecks.count == checksAfterDetach, "detach 之后监控不应再做健康检查")
        #expect(uiOne.recorder.shutdownRequests.isEmpty, "detach 绝不能请求停机")
        #expect(sandbox.isAlive(identityOne), "UI 退出（detach）后 Core 必须仍在运行")
        let healthAfterDetach = try await coreSmokeHealth(transport)
        #expect(healthAfterDetach.pid == pidOne)
        #expect(sandbox.loadState().current?.identity == identityOne)

        // MARK: 3. 模拟 UI 重开：全新的 supervisor/hooks 接管仍在运行的 Core（不启动第二个）

        let uiTwo = sandbox.makeHost()
        let adopted = try await uiTwo.supervisor.ensureRunning()
        #expect(adopted.phase == .running)
        #expect(adopted.adopted, "重开后应接管遗留的 Core，而不是新启动")
        #expect(adopted.pid == pidOne)
        #expect(adopted.version == installed.version)
        #expect(sandbox.coreProcesses().map(\.pid) == [pidOne], "接管不能产生第二个 Core 进程")
        #expect(sandbox.isAlive(identityOne))
        #expect(uiTwo.supervisor.installedVersions().count == 1)
        #expect(uiTwo.recorder.healthChecks.contains { $0.pid == pidOne && $0.healthy })
        #expect(uiTwo.recorder.shutdownRequests.isEmpty)

        // MARK: 4. 重启：优雅停掉旧进程（经 hooks 的认证停机请求），再启动新进程

        let restarted = try await uiTwo.supervisor.restart()
        sandbox.track(restarted.pid)
        let pidTwo = try #require(restarted.pid)
        #expect(restarted.phase == .running)
        #expect(!restarted.adopted)
        #expect(pidTwo != pidOne)
        #expect(!sandbox.isAlive(identityOne), "旧进程必须已经退出")
        #expect(uiTwo.recorder.shutdownRequests == [pidOne], "只能对旧的、已校验的 pid 发过一次停机请求")
        #expect(uiTwo.recorder.failedShutdownRequests.isEmpty, "认证的停机请求应当成功")
        #expect(!uiTwo.log.lines.contains { $0.contains("优雅停机超时") }, "重启应走优雅停机，而不是补发信号")

        let identityTwo = try #require(inspector.identity(pid: pidTwo))
        #expect(identityTwo.executablePath == identityOne.executablePath)
        #expect(sandbox.coreProcesses().map(\.pid) == [pidTwo])
        #expect(sandbox.loadState().current?.identity == identityTwo)

        // 同一个已认证的 transport（凭据稳定、serverID 不变）无需重建即可继续使用新进程。
        let credentialTwo = try sandbox.localCredential()
        #expect(credentialTwo.serverID == credentialOne.serverID)
        let healthTwo = try await coreSmokeHealth(transport)
        #expect(healthTwo.pid == pidTwo)
        #expect(healthTwo.port == sandbox.port)
        #expect(healthTwo.version == installed.version.rawValue)
        #expect(uiTwo.recorder.healthChecks.contains { $0.pid == pidTwo && $0.healthy })
        #if EZSWITCH_CLI_EXTENSION
        let socketPathAfterRestart = sandbox.controlSocket.path
        let relistening = await coreSmokeEventually { coreSmokeUnixSocketAccepts(path: socketPathAfterRestart) }
        #expect(relistening, "重启后的 Core 应重新接管沙箱内的 CLI 套接字")
        #endif

        // MARK: 5. 停止：用户明确要求才会停

        try await uiTwo.supervisor.stop()
        let stopped = uiTwo.supervisor.status
        #expect(stopped.phase == .stopped)
        #expect(stopped.pid == nil)
        #expect(!sandbox.isAlive(identityTwo))
        #expect(sandbox.coreProcesses().isEmpty)
        #expect(uiTwo.recorder.shutdownRequests == [pidOne, pidTwo])
        #expect(uiTwo.recorder.failedShutdownRequests.isEmpty)
        #expect(!uiTwo.log.lines.contains { $0.contains("优雅停机超时") })
        #expect(sandbox.loadState().current == nil)
        let portClosed = await coreSmokeEventually(timeout: 3) { !coreSmokeAcceptsConnections(port: sandbox.port) }
        #expect(portClosed, "停止后随机端口必须不再监听")
        let unreachable = await coreSmokeCapture {
            _ = try await transport.request(CoreAPI.healthPath, method: "GET", body: nil)
        }
        var isUnreachable = false
        if case .unreachable? = unreachable as? CoreTransportError { isUnreachable = true }
        #expect(isUnreachable, "停止后请求应为 unreachable，实际：\(String(describing: unreachable))")
        #if EZSWITCH_CLI_EXTENSION
        #expect(!coreSmokeUnixSocketAccepts(path: sandbox.controlSocket.path), "停止后 CLI 套接字不应再有监听者")
        #endif

        // MARK: 6. 没有误伤：沙箱之外的 ezswitch-core 进程必须原样存活

        for survivor in foreignBefore {
            #expect(inspector.identity(pid: survivor.pid) == survivor,
                    "不属于本测试的 ezswitch-core（pid \(survivor.pid)，\(survivor.executablePath)）必须保持原样")
        }

        completed = true
    }
}
