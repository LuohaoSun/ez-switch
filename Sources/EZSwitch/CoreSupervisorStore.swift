import Foundation

// 私有目录布局、状态文件与安装流水线。全部是阻塞式文件/进程操作，
// 由 CoreSupervisor 放到后台线程执行，不占用主线程。
//
//   <root>/                       0700，属主必须是当前用户，不得是符号链接
//     versions/<ver>/ezswitch-core  0500，旁边有 manifest.json（SHA-256、来源、签名者）
//     staging/<uuid>/               安装中的临时目录，持有锁时才会清理
//     logs/core.log                 Core 的 stdout/stderr
//     state.json                    当前进程记录 + active / lastKnownGood / 隔离表
//     supervisor.lock               跨前端实例的 flock 互斥

struct CoreSupervisorPaths: Sendable {
    let root: URL
    let versions: URL
    let staging: URL
    let logs: URL
    let state: URL
    let lock: URL
    let log: URL

    init(root: URL) {
        let canonical = URL(fileURLWithPath: CorePath.canonical(root.path), isDirectory: true)
        self.root = canonical
        versions = canonical.appendingPathComponent("versions", isDirectory: true)
        staging = canonical.appendingPathComponent("staging", isDirectory: true)
        logs = canonical.appendingPathComponent("logs", isDirectory: true)
        state = canonical.appendingPathComponent("state.json")
        lock = canonical.appendingPathComponent("supervisor.lock")
        log = logs.appendingPathComponent("core.log")
    }

    func directory(for version: CoreVersion) -> URL {
        versions.appendingPathComponent(version.rawValue, isDirectory: true)
    }

    func executable(for version: CoreVersion, name: String) -> URL {
        directory(for: version).appendingPathComponent(name)
    }

    func manifest(for version: CoreVersion) -> URL {
        directory(for: version).appendingPathComponent("manifest.json")
    }
}

struct CoreStagedCore: Sendable {
    let directory: URL
    let executable: URL
}

struct CoreLaunchPlan: Sendable {
    let version: CoreVersion
    let executable: URL
    let sha256: String
}

private final class CoreFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

final class CoreSupervisorStore: Sendable {
    let paths: CoreSupervisorPaths
    let executableName: String
    private let rawRoot: URL
    private let verifier: CoreCodeVerifying
    private let policy: CoreSigningPolicy
    private let probeTimeout: TimeInterval
    private let maxBytes: Int64
    private let copier: @Sendable (URL, URL) throws -> Void

    private static let maxLogBytes = 5 * 1024 * 1024

    /// `copier` 只给测试注入「复制出错/被篡改」用；生产永远是 `FileManager.copyItem`。
    init(configuration: CoreSupervisorConfiguration, verifier: CoreCodeVerifying,
         copier: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }) {
        rawRoot = configuration.rootDirectory
        paths = CoreSupervisorPaths(root: configuration.rootDirectory)
        executableName = configuration.executableName
        policy = configuration.signingPolicy
        probeTimeout = configuration.versionProbeTimeout
        maxBytes = configuration.maxExecutableBytes
        self.verifier = verifier
        self.copier = copier
    }

    // MARK: 目录与锁

    func prepareDirectories() throws {
        var info = stat()
        if lstat(rawRoot.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK {
            throw CoreSupervisorError.insecureDirectory("根目录不能是符号链接")
        }
        for directory in [paths.root, paths.versions, paths.staging, paths.logs] {
            try ensurePrivateDirectory(directory)
        }
    }

    private func ensurePrivateDirectory(_ url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR else {
                throw CoreSupervisorError.insecureDirectory("\(url.lastPathComponent) 不是普通目录")
            }
            guard info.st_uid == getuid() else {
                throw CoreSupervisorError.insecureDirectory("\(url.lastPathComponent) 的属主不是当前用户")
            }
            if info.st_mode & 0o077 != 0, chmod(url.path, 0o700) != 0 {
                throw CoreSupervisorError.insecureDirectory("无法收紧 \(url.lastPathComponent) 的权限")
            }
            return
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw CoreSupervisorError.io("创建目录失败：\(error.localizedDescription)")
        }
    }

    func acquireLock(timeout: TimeInterval) async throws -> CoreFileLock {
        guard let lock = CoreFileLock(path: paths.lock.path) else {
            throw CoreSupervisorError.io("无法打开锁文件")
        }
        let deadline = Date().addingTimeInterval(timeout)
        while !lock.tryLock() {
            if Date() >= deadline { lock.unlock(); throw CoreSupervisorError.busy }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return lock
    }

    // MARK: 状态文件

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// 缺失或损坏都当作空状态；仍在运行的核心会由路径校验重新接管。
    func loadState() -> CoreSupervisorState {
        guard let data = try? Data(contentsOf: paths.state),
              let state = try? Self.decoder.decode(CoreSupervisorState.self, from: data),
              state.schema == 1 else { return CoreSupervisorState() }
        return state
    }

    func saveState(_ state: CoreSupervisorState) throws {
        try atomicWrite(try Self.encoder.encode(state), to: paths.state, mode: 0o600)
    }

    private func atomicWrite(_ data: Data, to url: URL, mode: mode_t) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode)
        guard fd >= 0 else { throw CoreSupervisorError.io("无法写入 \(url.lastPathComponent)") }
        var written = 0
        let ok = data.withUnsafeBytes { buffer -> Bool in
            while written < buffer.count {
                let n = write(fd, buffer.baseAddress! + written, buffer.count - written)
                if n <= 0 { return false }
                written += n
            }
            return true
        }
        fsync(fd)
        close(fd)
        guard ok, rename(temporary.path, url.path) == 0 else {
            unlink(temporary.path)
            throw CoreSupervisorError.io("无法写入 \(url.lastPathComponent)")
        }
    }

    // MARK: 已安装版本

    func manifest(for version: CoreVersion) -> CoreInstalledVersion? {
        guard let data = try? Data(contentsOf: paths.manifest(for: version)),
              let installed = try? Self.decoder.decode(CoreInstalledVersion.self, from: data),
              installed.version == version else { return nil }
        return installed
    }

    func installedVersions() -> [CoreInstalledVersion] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.versions.path)) ?? []
        return names.compactMap { name -> CoreInstalledVersion? in
            guard let version = CoreVersion(name), version.rawValue == name else { return nil }
            return manifest(for: version)
        }
    }

    /// `<root>/versions/<ver>/<name>` 且 manifest 存在时返回 `<ver>`，否则 nil。
    func version(forExecutablePath path: String) -> CoreVersion? {
        let prefix = paths.versions.path + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let components = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 2, components[1] == executableName,
              let version = CoreVersion(String(components[0])), version.rawValue == components[0],
              manifest(for: version) != nil else { return nil }
        return version
    }

    func removeVersion(_ version: CoreVersion) throws {
        do { try FileManager.default.removeItem(at: paths.directory(for: version)) }
        catch { throw CoreSupervisorError.io("删除 \(version) 失败：\(error.localizedDescription)") }
    }

    /// 清掉没有有效 manifest 的残留目录（安装中断、手工改动）。受保护的版本不动。
    func removeInvalidVersionDirectories(except protected: Set<CoreVersion>) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.versions.path)) ?? []
        for name in names {
            if let version = CoreVersion(name), version.rawValue == name,
               manifest(for: version) != nil || protected.contains(version) { continue }
            try? FileManager.default.removeItem(at: paths.versions.appendingPathComponent(name))
        }
    }

    // MARK: staging

    func makeStagingSlot() throws -> CoreStagedCore {
        let directory = paths.staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw CoreSupervisorError.io("创建 staging 目录失败：\(error.localizedDescription)")
        }
        return CoreStagedCore(directory: directory, executable: directory.appendingPathComponent(executableName))
    }

    func discard(_ staged: CoreStagedCore) {
        try? FileManager.default.removeItem(at: staged.directory)
    }

    /// 只在持有锁时调用：此时 staging 里的任何内容都是上次中断遗留的。
    func purgeStaging() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.staging.path)) ?? []
        for name in names { try? FileManager.default.removeItem(at: paths.staging.appendingPathComponent(name)) }
    }

    /// 把源文件复制进 staging。源只会被读取，不会被执行。
    /// 复制前后各算一次 SHA-256：私有目录里的副本必须与源文件逐字节一致，
    /// 否则（复制出错、源在复制途中被改动）整个 staging 丢弃。
    func stage(copying source: URL) throws -> CoreStagedCore {
        _ = try CoreFileChecks.requireRegularFile(source, maxBytes: maxBytes)
        let sourceDigest = try CoreFileChecks.sha256(of: source)
        let slot = try makeStagingSlot()
        do {
            try copier(source, slot.executable)
        } catch {
            discard(slot)
            throw CoreSupervisorError.io("复制 Core 失败：\(error.localizedDescription)")
        }
        guard (try? CoreFileChecks.sha256(of: slot.executable)) == sourceDigest else {
            discard(slot)
            throw CoreSupervisorError.integrityFailure("复制到私有目录后的 SHA-256 与来源文件不一致")
        }
        return slot
    }

    // MARK: 安装

    /// 校验顺序固定：权限/Mach-O → SHA-256 → 代码签名 → 才执行 `--version` → 原子 rename 入库。
    /// 任一步失败，staging 副本都会被删除，`versions/` 不会出现半成品。
    func commit(_ staged: CoreStagedCore, kind: CoreSourceKind, expectedSHA256: String?,
                expectedVersion: String?, inUse: Set<CoreVersion>) throws -> CoreInstalledVersion {
        var committed = false
        defer { if !committed { discard(staged) } }

        // 策略闸门（纵深防御：Supervisor 入口已经拦过一次）。必须早于任何执行。
        try policy.requireSourceAllowed(kind)
        guard chmod(staged.executable.path, 0o700) == 0 else {
            throw CoreSupervisorError.io("无法设置 Core 权限")
        }
        let size = try CoreFileChecks.requireRegularFile(staged.executable, maxBytes: maxBytes)
        try CoreFileChecks.requireMachO(staged.executable)
        let digest = try CoreFileChecks.sha256(of: staged.executable)
        if let expectedSHA256, digest != expectedSHA256 { throw CoreSupervisorError.checksumMismatch }
        let signer = try verifier.verify(executableAt: staged.executable, kind: kind, policy: policy)
        let version = try probeVersion(of: staged.executable, workingDirectory: staged.directory)
        if let expectedVersion, CoreVersion(expectedVersion) != version {
            throw CoreSupervisorError.versionMismatch(expected: expectedVersion, actual: version.rawValue)
        }

        let installed = CoreInstalledVersion(version: version, sha256: digest, size: size,
                                             installedAt: Date(), source: kind, signer: signer)
        try atomicWrite(try Self.encoder.encode(installed),
                        to: staged.directory.appendingPathComponent("manifest.json"), mode: 0o600)
        guard chmod(staged.executable.path, 0o500) == 0 else {
            throw CoreSupervisorError.io("无法设置 Core 权限")
        }

        let target = paths.directory(for: version)
        var existing = stat()
        if lstat(target.path, &existing) == 0 {
            // 幂等：manifest 与磁盘上的真实文件都吻合才算「已安装」。
            // 只看 manifest 会放过「manifest 没动、可执行文件被改/损坏」的副本，导致无法用内置核心修复。
            // 来源标记不同（例如旧版本以 local 装过同一份字节）时，内置来源可以把它纠正为 bundled。
            if let current = manifest(for: version), current.sha256 == digest,
               (try? CoreFileChecks.sha256(of: paths.executable(for: version, name: executableName))) == digest,
               current.source == kind || kind != .bundled || inUse.contains(version) {
                return current
            }
            // 同版本号、不同内容（或副本已损坏）：只允许用 App 内置核心修复/覆盖，且该版本不能正在运行。
            guard kind == .bundled, !inUse.contains(version) else {
                throw CoreSupervisorError.versionConflict(version.rawValue)
            }
            let trash = paths.staging.appendingPathComponent("trash-\(UUID().uuidString)")
            guard rename(target.path, trash.path) == 0 else {
                throw CoreSupervisorError.io("无法替换已安装的 \(version)")
            }
            try? FileManager.default.removeItem(at: trash)
        }
        guard rename(staged.directory.path, target.path) == 0 else {
            throw CoreSupervisorError.io("无法安装 \(version)：\(String(cString: strerror(errno)))")
        }
        committed = true
        return installed
    }

    /// `--version` 探测专用的最小环境：不继承前端环境，更不带 `launchEnvironment`。
    /// - 没有 `EZSWITCH_PORT` / `EZSWITCH_CONFIG` 等变量，即使被探测的程序错误地起了服务也不会碰到用户的端口与数据；
    /// - 没有 `__CFBundleIdentifier`、`XPC_SERVICE_NAME` 等把子进程伪装成前端 App 的变量；
    /// - HOME / TMPDIR 指向一次性 staging 目录。
    static func probeEnvironment(scratch: URL) -> [String: String] {
        [
            "PATH": "/usr/bin:/bin",
            "HOME": scratch.path,
            "TMPDIR": scratch.path + "/",
            "LANG": "C",
        ]
    }

    /// `--version` 必须以 0 退出，且 stdout 只有版本号（允许一个结尾换行）。
    /// 契约：Core 必须在初始化任何 UI / 服务之前处理 `--version` 并立即退出；
    /// 这里用最小环境 + 超时强杀兜底——如果它起了 GUI/服务，事件循环不会退出，探测超时即失败。
    private func probeVersion(of executable: URL, workingDirectory: URL) throws -> CoreVersion {
        let outputURL = workingDirectory.appendingPathComponent("probe.out")
        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]),
              let output = try? FileHandle(forWritingTo: outputURL) else {
            throw CoreSupervisorError.io("无法创建版本探测输出文件")
        }
        defer {
            try? output.close()
            try? FileManager.default.removeItem(at: outputURL)
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = ["--version"]
        process.environment = Self.probeEnvironment(scratch: workingDirectory)
        process.currentDirectoryURL = workingDirectory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            throw CoreSupervisorError.versionProbeFailed("无法执行：\(error.localizedDescription)")
        }

        // 只会杀这个刚启动的探测子进程。
        let pid = process.processIdentifier
        let timedOut = CoreFlag()
        let watchdog = DispatchWorkItem {
            if process.isRunning { timedOut.set(); kill(pid, SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + probeTimeout, execute: watchdog)
        process.waitUntilExit()
        watchdog.cancel()

        if timedOut.isSet { throw CoreSupervisorError.versionProbeFailed("--version 超时") }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw CoreSupervisorError.versionProbeFailed("--version 退出码 \(process.terminationStatus)")
        }
        guard let data = try? Data(contentsOf: outputURL), data.count <= 128,
              var text = String(data: data, encoding: .utf8) else {
            throw CoreSupervisorError.versionProbeFailed("输出为空或过长")
        }
        if text.hasSuffix("\n") { text.removeLast() }
        guard let version = CoreVersion(text) else {
            throw CoreSupervisorError.versionProbeFailed("输出不是纯版本号")
        }
        return version
    }

    // MARK: 启动前校验

    /// 每次启动前都重做：目录属主、Mach-O、SHA-256 与安装时一致、代码签名仍满足策略。
    func verifyForLaunch(_ version: CoreVersion) throws -> CoreLaunchPlan {
        guard let installed = manifest(for: version) else {
            throw CoreSupervisorError.notInstalled(version.rawValue)
        }
        // 策略收紧后（例如改用 bundledOnly），此前以 local/remote 装进来的版本不再允许启动。
        guard policy.permits(installed.source) else {
            throw CoreSupervisorError.integrityFailure(
                "\(version) 来自 \(installed.source.rawValue)，当前签名策略只允许启动随 App 内置的核心")
        }
        var info = stat()
        guard lstat(paths.directory(for: version).path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            throw CoreSupervisorError.integrityFailure("版本目录异常")
        }
        let executable = paths.executable(for: version, name: executableName)
        do {
            _ = try CoreFileChecks.requireRegularFile(executable, maxBytes: maxBytes)
            try CoreFileChecks.requireMachO(executable)
        } catch let error as CoreSupervisorError {
            throw CoreSupervisorError.integrityFailure(error.errorDescription ?? "\(error)")
        }
        guard try CoreFileChecks.sha256(of: executable) == installed.sha256 else {
            throw CoreSupervisorError.integrityFailure("SHA-256 与安装时记录不符，文件可能被改动")
        }
        _ = try verifier.verify(executableAt: executable, kind: installed.source, policy: policy)
        return CoreLaunchPlan(version: version, executable: executable, sha256: installed.sha256)
    }

    // MARK: 日志

    func prepareLogFile() -> URL {
        let size = (try? FileManager.default.attributesOfItem(atPath: paths.log.path)[.size] as? Int) ?? 0
        if size > Self.maxLogBytes {
            let archived = paths.logs.appendingPathComponent("core.log.1")
            try? FileManager.default.removeItem(at: archived)
            try? FileManager.default.moveItem(at: paths.log, to: archived)
        }
        return paths.log
    }
}
