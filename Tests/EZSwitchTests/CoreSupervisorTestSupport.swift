import CryptoKit
import Darwin
import Foundation
@testable import EZSwitch

// CoreSupervisor 的隔离测试夹具。
//
// - 「Core」是 clang 现编的真 Mach-O（ad hoc 签名），只读写测试自己的临时目录，不监听任何端口。
// - 所有私有根目录、控制目录、「App 内置目录」都在系统临时目录内；不触碰真实用户数据、真实服务及 8788。
// - 行为由编译期宏决定（版本号 / 模式），运行期控制目录由启动环境变量 FC_CONTROL 传入，
//   因此同一份产物可在多个测试间复用（按 版本+模式+盐 缓存）。

// MARK: - 伪 Core 源码

private let coreSupFakeCoreSource = #"""
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

extern char **environ;

#ifndef FC_VERSION
#error FC_VERSION is required
#endif
#ifndef FC_MODE
#define FC_MODE "normal"
#endif
#ifndef FC_SALT
#define FC_SALT ""
#endif

/* 盐写进产物，让「同版本、不同内容」的核心真的字节不同。 */
static const char fc_salt[] = "salt:" FC_SALT;

static void control_path(char *out, size_t size, const char *name) {
    const char *dir = getenv("FC_CONTROL");
    snprintf(out, size, "%s/%s", dir ? dir : "/nonexistent-fc-control", name);
}

static int control_has(const char *name) {
    char path[1024];
    struct stat info;
    control_path(path, sizeof path, name);
    return stat(path, &info) == 0;
}

/* 第一行 pid，其余是收到的环境变量；先写临时文件再 rename，读取方不会读到半截。 */
static void publish(const char *name) {
    char final_path[1024], temp_path[1100];
    control_path(final_path, sizeof final_path, name);
    snprintf(temp_path, sizeof temp_path, "%s.tmp", final_path);
    FILE *file = fopen(temp_path, "w");
    if (!file) return;
    fprintf(file, "%d\n", (int)getpid());
    for (char **entry = environ; *entry; entry++) fprintf(file, "%s\n", *entry);
    fclose(file);
    rename(temp_path, final_path);
}

int main(int argc, char **argv) {
    if (argc > 4096) puts(fc_salt);
    if (argc >= 2 && strcmp(argv[1], "--version") == 0) {
        /* 无 GUI、无服务：只写探测痕迹然后立刻输出版本号并退出。 */
#ifdef FC_PROBE_MARK
        FILE *mark = fopen(FC_PROBE_MARK, "w");
        if (mark) fclose(mark);
#endif
        const char *home = getenv("HOME");
        if (home) {
            char path[1024];
            snprintf(path, sizeof path, "%s/probe-env.txt", home);
            FILE *file = fopen(path, "w");
            if (file) {
                for (char **entry = environ; *entry; entry++) fprintf(file, "%s\n", *entry);
                fclose(file);
            }
        }
        if (strcmp(FC_MODE, "hang_version") == 0) for (;;) sleep(1);
        if (strcmp(FC_MODE, "bad_version") == 0) { puts("not a version"); return 0; }
        puts(FC_VERSION);
        return 0;
    }

    char name[160];
    snprintf(name, sizeof name, "started-%s-%d", FC_VERSION, (int)getpid());
    publish(name);
    if (strcmp(FC_MODE, "crash_on_start") == 0) return 3;
    if (strcmp(FC_MODE, "stubborn") == 0) signal(SIGTERM, SIG_IGN);

    snprintf(name, sizeof name, "ready-%s", FC_VERSION);
    if (strcmp(FC_MODE, "never_ready") != 0) publish(name);

    for (int tick = 0; tick < 6000; tick++) {          /* 20ms * 6000 = 120s 兜底自退出 */
        char stop[160];
        snprintf(stop, sizeof stop, "stop-%d", (int)getpid());
        if (!control_has(".")) return 0;               /* 控制目录没了：测试已经结束 */
        if (control_has(stop) && strcmp(FC_MODE, "stubborn") != 0) return 0;
        if (strcmp(FC_MODE, "crash_after_ready") == 0 && tick >= 25) return 7;
        usleep(20000);
    }
    return 0;
}
"""#

// MARK: - 构建 / 签名

enum CoreSupToolError: Error, CustomStringConvertible {
    case failed(String)
    var description: String {
        if case .failed(let detail) = self { return detail }
        return "?"
    }
}

enum CoreSupTools {
    @discardableResult
    static func run(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw CoreSupToolError.failed("\(tool) \(arguments.joined(separator: " ")) 失败：\(output)")
        }
        return output
    }

    static func sign(_ executable: URL) throws {
        try run("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", "ezswitch-core", executable.path])
    }

    static func removeSignature(_ executable: URL) throws {
        try run("/usr/bin/codesign", ["--remove-signature", executable.path])
    }

    /// 翻转文件中间一个字节（落在被页哈希覆盖的区域内），用于模拟被篡改。
    static func flipByte(in url: URL) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let offset = size / 4
        try handle.seek(toOffset: offset)
        let byte = try handle.read(upToCount: 1) ?? Data([0])
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: Data([(byte.first ?? 0) ^ 0xFF]))
    }
}

/// 伪 Core 的编译缓存：同样的 (版本, 模式, 盐, 探测标记) 只编译一次。
enum CoreSupBuilder {
    private static let lock = NSLock()
    private static let cacheDirectory: URL = {
        let temporary = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        // 清掉已经退出的测试进程遗留的缓存目录。
        let names = (try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? []
        for name in names where name.hasPrefix("ezs-coresup-bin-") {
            if let pid = Int32(name.dropFirst("ezs-coresup-bin-".count)), kill(pid, 0) != 0 {
                try? FileManager.default.removeItem(at: temporary.appendingPathComponent(name))
            }
        }
        let url = temporary.appendingPathComponent("ezs-coresup-bin-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return url
    }()

    /// 返回已编译并 ad hoc 签名的 `ezswitch-core`。`probeMark`：`--version` 被执行时创建该文件（证明「执行过」）。
    static func core(version: String, mode: String = "normal", salt: String = "",
                     probeMark: URL? = nil) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        let key = [version, mode, salt, probeMark?.path ?? ""].joined(separator: "|")
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let directory = cacheDirectory.appendingPathComponent("\(digest)-\(version)-\(mode)", isDirectory: true)
        let binary = directory.appendingPathComponent("ezswitch-core")
        let marker = directory.appendingPathComponent("key.txt")
        if let cached = try? String(contentsOf: marker, encoding: .utf8), cached == key,
           FileManager.default.isExecutableFile(atPath: binary.path) {
            return binary
        }
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("core.c")
        try coreSupFakeCoreSource.write(to: source, atomically: true, encoding: .utf8)
        var arguments = ["-w", "-O0", "-o", binary.path, source.path,
                         "-DFC_VERSION=\"\(version)\"", "-DFC_MODE=\"\(mode)\"",
                         "-DFC_SALT=\"\(salt)\""]
        if let probeMark { arguments.append("-DFC_PROBE_MARK=\"\(probeMark.path)\"") }
        try CoreSupTools.run("/usr/bin/clang", arguments)
        try CoreSupTools.sign(binary)
        try key.write(to: marker, atomically: true, encoding: .utf8)
        return binary
    }
}

// MARK: - 注入的假件

final class CoreSupLogSink: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ line: String) { lock.lock(); storage.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}

/// 不做任何校验、只记录被问到的来源（用于「策略放宽」场景）。
final class CoreSupPermissiveVerifier: CoreCodeVerifying, @unchecked Sendable {
    private let lock = NSLock()
    private var kinds: [CoreSourceKind] = []
    var verifiedKinds: [CoreSourceKind] { lock.lock(); defer { lock.unlock() }; return kinds }

    func verify(executableAt url: URL, kind: CoreSourceKind, policy: CoreSigningPolicy) throws -> CoreSignerInfo {
        lock.lock(); kinds.append(kind); lock.unlock()
        return CoreSignerInfo(identifier: "permissive-test", teamID: nil, cdHash: nil)
    }
}

/// 记录调用次数；任何调用都视为失败（测试里它绝不应被调用）。
final class CoreSupCountingDownloader: CoreDownloading, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }

    func download(from url: URL, allowedHosts: Set<String>, to destination: URL, maxBytes: Int64) async throws {
        record()
        throw CoreSupervisorError.downloadFailed("测试下载器：不应被调用")
    }

    private func record() { lock.lock(); count += 1; lock.unlock() }
}

// MARK: - 夹具

@MainActor
final class CoreSupFixture {
    /// 只写进启动环境、从不监听的端口；与真实服务（含 8788）无关。
    static let testPort = "49321"

    let base: URL
    let root: URL
    let control: URL
    let bundleDirectory: URL
    let logs = CoreSupLogSink()
    private var extraPIDs: [Int32] = []

    var bundledCore: URL { bundleDirectory.appendingPathComponent("ezswitch-core") }
    var canonicalRoot: String { CorePath.canonical(root.path) }
    var versionsPath: String { canonicalRoot + "/versions" }
    var stagingPath: String { canonicalRoot + "/staging" }

    init() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ezs-coresup-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("core-root", isDirectory: true)
        control = base.appendingPathComponent("control", isDirectory: true)
        bundleDirectory = base.appendingPathComponent("App/Contents/MacOS", isDirectory: true)
        for directory in [base, control, bundleDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
    }

    /// 杀掉本夹具私有目录里残留的核心（只匹配本夹具的临时目录前缀），再删除整个临时目录。
    func cleanup() {
        let inspector = LibprocInspector()
        let leftovers = inspector.processes(executableUnder: versionsPath).map(\.pid) + extraPIDs
        for pid in leftovers { kill(pid, SIGKILL) }
        for pid in leftovers {
            var status: Int32 = 0
            for _ in 0..<40 where waitpid(pid, &status, WNOHANG) == 0 { usleep(25_000) }
        }
        try? FileManager.default.removeItem(at: base)
    }

    func track(_ pid: Int32) { extraPIDs.append(pid) }

    // MARK: 内置核心

    /// 把指定版本/模式的伪 Core 原子地放到「App 内置目录」。返回其 SHA-256。
    @discardableResult
    func publishBundled(version: String, mode: String = "normal", salt: String = "",
                        probeMark: URL? = nil, tamper: Bool = false, unsigned: Bool = false) throws -> String {
        let built = try CoreSupBuilder.core(version: version, mode: mode, salt: salt, probeMark: probeMark)
        let staged = bundleDirectory.appendingPathComponent(".incoming-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: built, to: staged)
        if unsigned { try CoreSupTools.removeSignature(staged) }
        if tamper { try CoreSupTools.flipByte(in: staged) }
        guard rename(staged.path, bundledCore.path) == 0 else {
            throw CoreSupToolError.failed("无法放置内置核心：\(String(cString: strerror(errno)))")
        }
        return try CoreFileChecks.sha256(of: bundledCore)
    }

    // MARK: 配置 / 实例

    func makeConfiguration(policy: CoreSigningPolicy = .bundledOnly) -> CoreSupervisorConfiguration {
        var configuration = CoreSupervisorConfiguration(rootDirectory: root, signingPolicy: policy,
                                                        bundledCoreURL: bundledCore)
        configuration.launchEnvironment = ["EZSWITCH_PORT": Self.testPort, "FC_CONTROL": control.path]
        configuration.startupTimeout = 4
        configuration.pollInterval = 0.05
        configuration.healthCheckTimeout = 1
        configuration.shutdownRequestTimeout = 1
        configuration.shutdownTimeout = 3
        configuration.forceTerminateGrace = 0.5
        configuration.versionProbeTimeout = 3
        configuration.lockTimeout = 5
        configuration.monitorInterval = 0
        return configuration
    }

    func hooks() -> CoreSupervisorHooks {
        let control = self.control
        return CoreSupervisorHooks(
            healthCheck: { context in
                guard let text = try? String(contentsOf: control.appendingPathComponent("ready-\(context.version)"),
                                             encoding: .utf8),
                      let pid = Int32(text.split(separator: "\n").first ?? "") else { return false }
                return pid == context.pid
            },
            requestShutdown: { context in
                FileManager.default.createFile(atPath: control.appendingPathComponent("stop-\(context.pid)").path,
                                               contents: Data())
            })
    }

    func makeSupervisor(policy: CoreSigningPolicy = .bundledOnly,
                        verifier: CoreCodeVerifying = SecurityCoreCodeVerifier(),
                        downloader: CoreDownloading = CoreSupCountingDownloader(),
                        configure: (inout CoreSupervisorConfiguration) -> Void = { _ in }) -> CoreSupervisor {
        var configuration = makeConfiguration(policy: policy)
        configure(&configuration)
        let sink = logs
        return CoreSupervisor(configuration: configuration, hooks: hooks(), verifier: verifier,
                              downloader: downloader, log: { sink.append($0) })
    }

    // MARK: 观察

    func versionProcesses() -> [CoreProcessIdentity] {
        LibprocInspector().processes(executableUnder: versionsPath)
    }

    func isAlive(_ pid: Int32) -> Bool { LibprocInspector().identity(pid: pid) != nil }

    func loadState() -> CoreSupervisorState {
        CoreSupervisorStore(configuration: makeConfiguration(), verifier: CoreSupPermissiveVerifier()).loadState()
    }

    func controlFiles(prefix: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: control.path)) ?? [])
            .filter { $0.hasPrefix(prefix) && !$0.hasSuffix(".tmp") }.sorted()
    }

    /// 核心 `ready-<version>` 文件：pid 与它收到的环境变量。
    func readyInfo(version: String) -> (pid: Int32, environment: [String: String])? {
        guard let text = try? String(contentsOf: control.appendingPathComponent("ready-\(version)"),
                                     encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard let first = lines.first, let pid = Int32(first) else { return nil }
        var environment: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: "=") else { continue }
            environment[String(line[..<separator])] = String(line[line.index(after: separator)...])
        }
        return (pid, environment)
    }

    func directoryEntries(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
    }
}

// MARK: - 小工具

/// 枚举 case 名（忽略关联值），便于断言错误类别而不绑死文案。
func coreSupCaseName(_ error: Error?) -> String {
    guard let error else { return "nil" }
    return String(String(describing: error).prefix { $0 != "(" })
}

@MainActor
func coreSupEventually(timeout: TimeInterval = 6, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    return condition()
}

@MainActor
func coreSupCapture(_ operation: () async throws -> Void) async -> Error? {
    do { try await operation(); return nil } catch { return error }
}
