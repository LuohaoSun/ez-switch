import Darwin
import Foundation

// 进程层：身份校验、独立启动、信号、超时与互斥小工具。
// 这里没有任何「按进程名」的查找或终止：一切都以已校验的 (pid, 启动时间, uid, 真实路径) 为准。

// MARK: - 路径规范化

enum CorePath {
    /// 解析已存在部分的符号链接（`/var` → `/private/var`），不存在的尾部原样拼回。
    /// 不使用 `resolvingSymlinksInPath`：它会把 `/private` 前缀去掉，与 `proc_pidpath` 的结果不一致。
    static func canonical(_ path: String) -> String {
        var existing = path
        var tail: [String] = []
        while existing != "/", !existing.isEmpty, access(existing, F_OK) != 0 {
            tail.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        guard !existing.isEmpty, let resolved = realpath(existing, nil) else { return path }
        defer { free(resolved) }
        var result = String(cString: resolved)
        for component in tail { result = (result as NSString).appendingPathComponent(component) }
        return result
    }
}

// MARK: - 进程检查（libproc）

protocol CoreProcessInspecting: Sendable {
    /// 进程存在、属于当前用户且不是僵尸时返回其身份；否则 nil。
    func identity(pid: Int32) -> CoreProcessIdentity?
    /// 当前用户名下、可执行文件位于 `directory` 之内的全部进程（用于状态文件丢失后的接管）。
    func processes(executableUnder directory: String) -> [CoreProcessIdentity]
}

struct LibprocInspector: CoreProcessInspecting {
    func identity(pid: Int32) -> CoreProcessIdentity? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        guard info.pbi_status != UInt32(SZOMB) else { return nil }
        guard info.pbi_uid == getuid() else { return nil }
        guard let path = Self.executablePath(pid: pid) else { return nil }
        return CoreProcessIdentity(pid: pid, uid: info.pbi_uid,
                                   startSeconds: Int64(info.pbi_start_tvsec),
                                   startMicroseconds: Int64(info.pbi_start_tvusec),
                                   executablePath: CorePath.canonical(path))
    }

    func processes(executableUnder directory: String) -> [CoreProcessIdentity] {
        let prefix = directory.hasSuffix("/") ? directory : directory + "/"
        let capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: capacity + 64)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        guard count > 0 else { return [] }
        var result: [CoreProcessIdentity] = []
        for pid in pids.prefix(count) where pid > 0 {
            guard let path = Self.executablePath(pid: pid),
                  CorePath.canonical(path).hasPrefix(prefix),
                  let identity = identity(pid: pid) else { continue }
            result.append(identity)
        }
        return result
    }

    private static func executablePath(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

extension CoreProcessIdentity {
    /// pid、属主、启动时间、真实路径全部一致才算「同一个进程」。
    func matches(_ other: CoreProcessIdentity) -> Bool { self == other }
}

// MARK: - 独立启动

enum CoreProcessLauncher {
    /// 以新会话（setsid）启动，不继承除 0/1/2 之外的任何文件描述符：
    /// 前端退出、终端关闭、Ctrl-C 都不会波及 Core。stdin=/dev/null，stdout/stderr 追加到日志文件。
    /// 环境变量**整体**取自 `environment`（默认 = 当前进程环境，即原样继承），不与当前环境合并；
    /// 信号处置恢复默认（避免继承前端的 SIGPIPE 忽略等设置）。
    static func spawn(executable: URL, logURL: URL,
                      environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Int32 {
        // 先校验再碰任何系统资源：环境变量不合法时不会启动进程。
        let entries = try encodeEnvironment(environment)
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw spawnError("posix_spawnattr_init", errno) }
        defer { posix_spawnattr_destroy(&attributes) }
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw spawnError("file_actions_init", errno) }
        defer { posix_spawn_file_actions_destroy(&actions) }

        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigdefault(&attributes, &defaultSignals)
        posix_spawnattr_setsigmask(&attributes, &emptyMask)
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
            | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        guard posix_spawnattr_setflags(&attributes, Int16(flags)) == 0 else {
            throw spawnError("posix_spawnattr_setflags", errno)
        }

        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, logURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)

        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(executable.path), nil]
        let envp: [UnsafeMutablePointer<CChar>?] = entries.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable.path, &actions, &attributes, argv, envp)
        guard result == 0 else { throw spawnError("posix_spawn", result) }
        return pid
    }

    /// 变量名不能为空或含 `=`，名称与值都不能含 NUL（否则 `strdup` 会截断/注入出别的变量）。
    /// 按名称排序，结果稳定。错误信息只带变量名，不带值（值里可能有密钥）。
    static func encodeEnvironment(_ environment: [String: String]) throws -> [String] {
        try environment.keys.sorted().map { key in
            let value = environment[key] ?? ""
            guard !key.isEmpty, !key.utf8.contains(UInt8(ascii: "=")),
                  !key.utf8.contains(0), !value.utf8.contains(0) else {
                throw CoreSupervisorError.invalidLaunchEnvironment(
                    "变量名不能为空或含 \"=\"，名称和值都不能含 NUL：\(key.debugDescription)")
            }
            return "\(key)=\(value)"
        }
    }

    private static func spawnError(_ what: String, _ code: Int32) -> CoreSupervisorError {
        .io("\(what) 失败：\(String(cString: strerror(code)))")
    }
}

enum CoreProcessSignals {
    /// 非阻塞回收自己启动的子进程（避免僵尸）。返回退出描述；不是子进程或仍在运行时返回 nil。
    static func reapIfChild(pid: Int32) -> String? {
        var status: Int32 = 0
        guard waitpid(pid, &status, WNOHANG) == pid else { return nil }
        if status & 0x7f == 0 { return "退出码 \((status >> 8) & 0xff)" }
        return "被信号 \(status & 0x7f) 终止"
    }
}

// MARK: - 超时与互斥

/// 把「可能永不返回、也不响应取消」的注入闭包包一层超时。超时返回 nil。
func coreAwait<T: Sendable>(timeout: TimeInterval,
                            _ operation: @escaping @Sendable () async -> T) async -> T? {
    await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
        let gate = CoreContinuationGate<T>(continuation)
        gate.attach(
            work: Task { gate.complete(await operation(), cancelWork: false) },
            timer: Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                gate.complete(nil, cancelWork: true)
            })
    }
}

private final class CoreContinuationGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?
    private var work: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<T?, Never>) { self.continuation = continuation }

    func attach(work: Task<Void, Never>, timer: Task<Void, Never>) {
        lock.lock()
        self.work = work
        self.timer = timer
        let finished = continuation == nil
        lock.unlock()
        if finished { work.cancel(); timer.cancel() }
    }

    func complete(_ value: T?, cancelWork: Bool) {
        lock.lock()
        guard let continuation else { lock.unlock(); return }
        self.continuation = nil
        let work = self.work, timer = self.timer
        lock.unlock()
        continuation.resume(returning: value)
        timer?.cancel()
        if cancelWork { work?.cancel() }
    }
}

/// MainActor 上的串行化：同一时刻只允许一个「会改变进程/文件」的流程。
@MainActor
final class CoreAsyncGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isBusy: Bool { busy }

    func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

// MARK: - 跨前端实例的文件锁

/// `flock` 互斥：多个前端实例（或前端重开瞬间）不会同时启动/停止/安装。进程崩溃时由内核自动释放。
final class CoreFileLock: @unchecked Sendable {
    private var descriptor: Int32

    init?(path: String) {
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        descriptor = fd
    }

    func tryLock() -> Bool { descriptor >= 0 && flock(descriptor, LOCK_EX | LOCK_NB) == 0 }

    func unlock() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit { unlock() }
}
