import Foundation

// 独立 Core 进程管理所用的值类型、策略、错误与配置。
// 入口类见 CoreSupervisor.swift；这里的类型都不触碰文件系统或进程。

// MARK: - 版本号

/// Core `--version` 输出的纯版本号，例如 `2.0.0`、`2.1.0-beta.1`。
/// 只接受 2~4 段数字加可选预发布标识；因此也可以安全地用作目录名（不会含 `/`、`..`、空白）。
struct CoreVersion: Hashable, Comparable, Codable, CustomStringConvertible, Sendable {
    let rawValue: String
    private let numbers: [Int]
    private let prerelease: [String]

    init?(_ text: String) {
        guard !text.isEmpty, text.utf8.count <= 64 else { return nil }
        let halves = text.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let parts = halves[0].split(separator: ".", omittingEmptySubsequences: false)
        guard (2...4).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.utf8.count <= 9,
                  part.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  let value = Int(part) else { return nil }
            numbers.append(value)
        }
        while numbers.count < 4 { numbers.append(0) }
        var prerelease: [String] = []
        if halves.count == 2 {
            for identifier in halves[1].split(separator: ".", omittingEmptySubsequences: false) {
                guard !identifier.isEmpty, identifier.utf8.allSatisfy({
                    ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A)
                        || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D
                }) else { return nil }
                prerelease.append(String(identifier))
            }
        }
        self.rawValue = text
        self.numbers = numbers
        self.prerelease = prerelease
    }

    init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let version = CoreVersion(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "无效的 Core 版本号：\(text)"))
        }
        self = version
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    var description: String { rawValue }

    static func == (lhs: CoreVersion, rhs: CoreVersion) -> Bool {
        lhs.numbers == rhs.numbers && lhs.prerelease == rhs.prerelease
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(numbers)
        hasher.combine(prerelease)
    }

    static func < (lhs: CoreVersion, rhs: CoreVersion) -> Bool {
        if lhs.numbers != rhs.numbers { return lhs.numbers.lexicographicallyPrecedes(rhs.numbers) }
        switch (lhs.prerelease.isEmpty, rhs.prerelease.isEmpty) {
        case (true, _): return false          // 正式版 >= 任何预发布
        case (false, true): return true
        case (false, false):
            for (left, right) in zip(lhs.prerelease, rhs.prerelease) where left != right {
                let leftNumeric = left.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
                let rightNumeric = right.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
                switch (leftNumeric, rightNumeric) {
                case (true, true):
                    return left.count != right.count ? left.count < right.count : left < right
                case (true, false): return true
                case (false, true): return false
                case (false, false): return left < right
                }
            }
            return lhs.prerelease.count < rhs.prerelease.count
        }
    }
}

// MARK: - 签名策略

/// 谁签的核心才可以被安装/启动。所有来源都必须通过，没有「跳过校验」的开关
/// （`developmentUnsignedBundled` 仅 DEBUG 构建且仅对随 App 内置的核心生效；
/// `bundledOnly` 不看签名者，但要求有效签名 + 只接受内置来源）。
enum CoreSigningPolicy: Sendable, Equatable {
    /// 任意 codesign requirement 文本，例如
    /// `identifier "ezswitch-core" and anchor apple generic and certificate leaf[subject.OU] = "ABCDE12345"`。
    case requirement(String)
    /// 与宿主 App 相同 Team ID（并可固定 codesign identifier）。宿主没有 Team ID（ad-hoc）时一律拒绝。
    case sameTeamAsHost(identifier: String? = "ezswitch-core")
    /// 开发期：接受未签名/ad-hoc 的随 App 内置核心。Release 构建中恒拒绝。
    case developmentUnsignedBundled
    /// Release（ad hoc 签名、没有 Team ID）使用：只信任「同一个 App 内置」的核心。
    /// - 来源：只接受 `.bundled`；`.localFile` / `.remote` 在复制、下载、执行之前就被拒绝，
    ///   已安装的非内置版本启动前同样被拒绝。
    /// - codesign：核心必须带有效签名（ad hoc 即可），做严格完整性校验（所有架构 + strict），
    ///   不比对签名者身份——ad hoc 没有可比对的身份，信任来自「它就在本 App 里」。
    /// - 哈希：复制进私有目录后重新计算 SHA-256，必须与内置源文件一致；
    ///   此后每次启动前再按 manifest 重验哈希与签名。
    case bundledOnly

    /// 该策略是否放行某个来源。`bundledOnly` 只放行内置核心，其余策略不限制来源（由签名校验把关）。
    func permits(_ kind: CoreSourceKind) -> Bool {
        if case .bundledOnly = self { return kind == .bundled }
        return true
    }

    /// 来源不被策略放行时抛错。必须在触碰文件系统/网络之前调用。
    func requireSourceAllowed(_ kind: CoreSourceKind) throws {
        guard !permits(kind) else { return }
        switch kind {
        case .remote:
            throw CoreSupervisorError.remoteRejected("bundledOnly 策略禁止外部下载")
        case .local:
            throw CoreSupervisorError.unsafeSource("bundledOnly 策略禁止本地文件，只接受随 App 内置的核心")
        case .bundled:
            return
        }
    }

    /// 把 Team ID 与可选 identifier 拼成 requirement，输入不合法就拒绝（避免 requirement 注入）。
    static func requirementText(teamID: String, identifier: String?) throws -> String {
        guard teamID.utf8.count == 10,
              teamID.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) }) else {
            throw CoreSupervisorError.signatureRejected("Team ID 格式无效")
        }
        var clauses: [String] = []
        if let identifier {
            guard !identifier.isEmpty, identifier.utf8.count <= 128, identifier.utf8.allSatisfy({
                ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                    || $0 == 0x2E || $0 == 0x2D || $0 == 0x5F
            }) else {
                throw CoreSupervisorError.signatureRejected("codesign identifier 格式无效")
            }
            clauses.append("identifier \"\(identifier)\"")
        }
        clauses.append("anchor apple generic")
        clauses.append("certificate leaf[subject.OU] = \"\(teamID)\"")
        return clauses.joined(separator: " and ")
    }
}

// MARK: - 安装来源

enum CoreSourceKind: String, Codable, Sendable {
    case bundled
    case local
    case remote
}

/// 外部包：必须是 https、host 在白名单内，并附带来自可信渠道的 SHA-256 与预期版本。
struct CoreRemotePackage: Sendable, Equatable {
    let url: URL
    let version: String
    let sha256: String
}

enum CoreInstallSource: Sendable, Equatable {
    /// 同一个 App（或开发构建同级目录）内的 `ezswitch-core`。
    case bundled
    /// 本地已签名的核心可执行文件：只会被复制，通过签名/版本校验之前绝不执行。
    case localFile(URL)
    /// 外部下载：先过 https/白名单/SHA-256，再过与其它来源完全相同的签名校验。
    case remote(CoreRemotePackage)

    var kind: CoreSourceKind {
        switch self {
        case .bundled: return .bundled
        case .localFile: return .local
        case .remote: return .remote
        }
    }
}

/// 外部包 URL 的纯函数校验，下载器的重定向检查也复用它。
enum CoreRemotePolicy {
    static func isAllowed(_ url: URL, allowedHosts: Set<String>) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return false }
        return allowedHosts.contains(host)
    }

    static func validate(_ package: CoreRemotePackage, allowedHosts: Set<String>) throws {
        guard !allowedHosts.isEmpty else {
            throw CoreSupervisorError.remoteRejected("未配置允许下载的 host，外部包安装已禁用")
        }
        guard isAllowed(package.url, allowedHosts: allowedHosts) else {
            throw CoreSupervisorError.remoteRejected("下载地址必须是白名单 host 的 https 链接")
        }
        guard CoreVersion(package.version) != nil else {
            throw CoreSupervisorError.remoteRejected("外部包声明的版本号无效")
        }
        guard package.sha256.count == 64,
              package.sha256.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) else {
            throw CoreSupervisorError.remoteRejected("SHA-256 必须是 64 位小写十六进制")
        }
    }
}

// MARK: - 已安装版本 / 进程记录 / 状态文件

struct CoreSignerInfo: Codable, Equatable, Sendable {
    var identifier: String?
    var teamID: String?
    var cdHash: String?
}

struct CoreInstalledVersion: Codable, Equatable, Sendable {
    let version: CoreVersion
    let sha256: String
    let size: Int64
    let installedAt: Date
    let source: CoreSourceKind
    let signer: CoreSignerInfo
}

/// 判断「还是不是当初启动的那个进程」所需的全部凭据：pid + 启动时间 + 属主 + 真实可执行路径。
/// 只靠 pid 会被 pid 复用欺骗，只靠进程名则完全不可信，所以必须四项同时吻合。
struct CoreProcessIdentity: Codable, Equatable, Sendable {
    let pid: Int32
    let uid: UInt32
    let startSeconds: Int64
    let startMicroseconds: Int64
    let executablePath: String
}

struct CoreProcessRecord: Codable, Equatable, Sendable {
    let identity: CoreProcessIdentity
    let version: CoreVersion
    let sha256: String
    let launchedAt: Date
}

struct CoreSupervisorState: Codable, Equatable, Sendable {
    var schema = 1
    /// 最近一次由本机某个前端实例启动/接管的 Core 进程。
    var current: CoreProcessRecord?
    /// 下次需要启动时优先使用的版本。
    var activeVersion: CoreVersion?
    /// 最近一次通过健康检查的版本，回退目标。
    var lastKnownGood: CoreVersion?
    /// 「版本@sha256」→ 失败原因；自动选择版本时排到最后。
    var quarantined: [String: String] = [:]
}

// MARK: - 运行时对外类型

/// 注入的健康检查/停机请求拿到的上下文：让你能确认回应的确实是被管理的那个实例。
struct CoreProcessContext: Sendable, Equatable {
    let version: CoreVersion
    let pid: Int32
}

/// 由接入方注入。管理器本身不知道 Core 的端口与协议。
struct CoreSupervisorHooks: Sendable {
    /// 返回 true 表示 Core 已可服务。只在「身份已校验的进程仍存活」时才被调用。
    var healthCheck: @Sendable (CoreProcessContext) async -> Bool
    /// 向 Core 发优雅停机请求（例如 HTTP/Unix socket 上的 shutdown 接口）。
    /// 抛错会被忽略；之后管理器只等待已校验的那个 pid 退出。
    var requestShutdown: @Sendable (CoreProcessContext) async throws -> Void

    init(healthCheck: @escaping @Sendable (CoreProcessContext) async -> Bool,
         requestShutdown: @escaping @Sendable (CoreProcessContext) async throws -> Void) {
        self.healthCheck = healthCheck
        self.requestShutdown = requestShutdown
    }
}

struct CoreSupervisorStatus: Equatable, Sendable {
    enum Phase: String, Sendable {
        case stopped, starting, running, stopping, updating, failed
    }

    var phase: Phase = .stopped
    var version: CoreVersion?
    var pid: Int32?
    var launchedAt: Date?
    /// true：这个进程不是本次前端会话启动的（前端重开后接管了遗留的 Core）。
    var adopted = false
    var activeVersion: CoreVersion?
    var lastKnownGoodVersion: CoreVersion?
    var lastError: String?
}

enum CoreUpdateResult: Equatable, Sendable {
    case unchanged(version: CoreVersion)
    case updated(from: CoreVersion?, to: CoreVersion)
    /// 新版本没能启动，已回退并重新启动旧版本。
    case rolledBack(attempted: CoreVersion, restored: CoreVersion, reason: String)
}

// MARK: - 错误

enum CoreSupervisorError: LocalizedError, Equatable, Sendable {
    case busy
    case insecureDirectory(String)
    case sourceNotFound(String)
    case unsafeSource(String)
    case notExecutableMachO(String)
    case signatureRejected(String)
    case versionProbeFailed(String)
    case versionMismatch(expected: String, actual: String)
    case versionConflict(String)
    case notInstalled(String)
    case integrityFailure(String)
    case remoteRejected(String)
    case downloadFailed(String)
    case checksumMismatch
    case startFailed(version: String, reason: String)
    case stopFailed(String)
    case notNewer(candidate: String, current: String)
    case rollbackFailed(attempted: String, restored: String, reason: String)
    case noInstalledCore
    case invalidLaunchEnvironment(String)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .busy: return "另一个 EZ Switch 实例正在管理 Core，请稍后重试。"
        case .insecureDirectory(let detail): return "Core 私有目录不安全：\(detail)"
        case .sourceNotFound(let detail): return "找不到 Core 可执行文件：\(detail)"
        case .unsafeSource(let detail): return "Core 来源不安全：\(detail)"
        case .notExecutableMachO(let detail): return "不是有效的 Mach-O 可执行文件：\(detail)"
        case .signatureRejected(let detail): return "Core 代码签名校验失败：\(detail)"
        case .versionProbeFailed(let detail): return "无法读取 Core 版本：\(detail)"
        case .versionMismatch(let expected, let actual): return "Core 版本不符：声明 \(expected)，实际 \(actual)。"
        case .versionConflict(let version): return "Core \(version) 已安装且内容不同；请先停止并移除旧版本，或提升版本号。"
        case .notInstalled(let version): return "Core \(version) 尚未安装。"
        case .integrityFailure(let detail): return "已安装的 Core 完整性校验失败：\(detail)"
        case .remoteRejected(let detail): return "外部 Core 包被拒绝：\(detail)"
        case .downloadFailed(let detail): return "下载 Core 失败：\(detail)"
        case .checksumMismatch: return "Core 包 SHA-256 校验不一致。"
        case .startFailed(let version, let reason): return "Core \(version) 启动失败：\(reason)"
        case .stopFailed(let detail): return "无法停止 Core：\(detail)"
        case .notNewer(let candidate, let current): return "Core \(candidate) 不比当前的 \(current) 新。"
        case .rollbackFailed(let attempted, let restored, let reason):
            return "Core \(attempted) 启动失败，回退到 \(restored) 也失败：\(reason)"
        case .noInstalledCore: return "没有可用的 Core 版本。"
        case .invalidLaunchEnvironment(let detail): return "Core 启动环境变量无效：\(detail)"
        case .io(let detail): return "Core 文件操作失败：\(detail)"
        }
    }
}

// MARK: - 配置

struct CoreSupervisorConfiguration: Sendable {
    /// 私有根目录（0700）：`versions/`、`staging/`、`logs/`、`state.json`、`supervisor.lock`。
    var rootDirectory: URL
    var executableName = "ezswitch-core"
    var signingPolicy: CoreSigningPolicy
    /// 同 App 内置核心的位置；nil 表示不提供内置来源。
    var bundledCoreURL: URL?
    /// 允许下载外部包的 host（小写）。空集合 = 禁用外部包。
    var allowedRemoteHosts: Set<String> = []
    var maxExecutableBytes: Int64 = 256 * 1024 * 1024

    /// Core 进程的完整启动环境（整体替换，不与当前进程环境合并）。
    /// 默认是创建配置时 `ProcessInfo.processInfo.environment` 的快照，行为与以往的「原样继承」一致；
    /// 想改端口等就在默认值上改，例如 `config.launchEnvironment["EZSWITCH_PORT"] = "9001"`，
    /// 或整体替换成最小环境。只作用于 Core 常驻进程；`--version` 探测永远使用独立的最小环境。
    var launchEnvironment: [String: String] = ProcessInfo.processInfo.environment

    var startupTimeout: TimeInterval = 20
    var pollInterval: TimeInterval = 0.2
    var healthCheckTimeout: TimeInterval = 3
    var shutdownRequestTimeout: TimeInterval = 5
    /// 发出停机请求后等待进程退出的时间。
    var shutdownTimeout: TimeInterval = 10
    /// 超时后是否允许对「已校验 pid」补发 SIGTERM/SIGKILL。
    var forceTerminateOnTimeout = true
    var forceTerminateGrace: TimeInterval = 3
    var versionProbeTimeout: TimeInterval = 5
    var lockTimeout: TimeInterval = 10

    /// 健康监控周期；<= 0 则不启动监控。
    var monitorInterval: TimeInterval = 5
    var unhealthyThreshold = 3
    var autoRestart = true
    var maxAutoRestarts = 3
    var autoRestartBackoff: TimeInterval = 1
    /// 稳定运行超过该时长后，自动重启计数清零。
    var stableAfter: TimeInterval = 60

    /// 版本目录总保留数（运行中/active/lastKnownGood 一定保留）。
    var retainedVersionCount = 2
    var maxLaunchAttempts = 3

    init(rootDirectory: URL, signingPolicy: CoreSigningPolicy, bundledCoreURL: URL? = nil) {
        self.rootDirectory = rootDirectory
        self.signingPolicy = signingPolicy
        self.bundledCoreURL = bundledCoreURL
    }

    /// 生产默认值：`~/Library/Application Support/EZSwitch/Core`，内置核心取自 `Bundle.main`。
    /// 默认策略 `.bundledOnly`（Release 是 ad hoc 签名，只信任同 App 内置核心）。
    /// 只做路径计算，不创建任何目录。
    static func standard(signingPolicy: CoreSigningPolicy = .bundledOnly,
                         bundle: Bundle = .main) -> CoreSupervisorConfiguration {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return CoreSupervisorConfiguration(
            rootDirectory: base.appendingPathComponent("EZSwitch/Core", isDirectory: true),
            signingPolicy: signingPolicy,
            bundledCoreURL: locateBundledCore(bundle: bundle))
    }

    /// `Bundle.main` 的 `Contents/MacOS/`，或开发构建时与前端可执行文件同级的目录。
    static func locateBundledCore(bundle: Bundle = .main, name: String = "ezswitch-core") -> URL? {
        var directories: [URL] = []
        if bundle.bundleURL.pathExtension == "app" {
            directories.append(bundle.bundleURL.appendingPathComponent("Contents/MacOS", isDirectory: true))
        }
        if let executable = bundle.executableURL {
            directories.append(executable.deletingLastPathComponent())
        }
        for directory in directories {
            let candidate = directory.appendingPathComponent(name)
            var info = stat()
            if lstat(candidate.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
               access(candidate.path, X_OK) == 0 {
                return candidate
            }
        }
        return nil
    }
}
