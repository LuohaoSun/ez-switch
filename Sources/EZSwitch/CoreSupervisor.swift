import Combine
import Foundation

/// 独立宿主账户 Core（`ezswitch-core`）的进程管理与核心单独更新。
///
/// 设计要点
/// - **独立存活**：核心按版本复制到私有目录后，用新会话（setsid）启动，UI 退出/崩溃都不会停止它。
///   前端退出时只调用 `detach()`；只有用户明确要求才调用 `stop()`。
/// - **只管已校验进程**：身份 = pid + 启动时间 + 属主 uid + 真实可执行路径（必须位于私有 `versions/` 内）。
///   身份不符（pid 复用、被替换）一律视为「不是我们的进程」，既不接管也不会被信号触及。
///   全程没有按进程名查找或终止。
/// - **防重复**：跨前端实例的 `flock` + 状态文件 + 私有目录扫描接管；前端重开会接管仍在运行的核心。
/// - **先验证后执行**：任何来源的核心先复制到 staging，依次通过 Mach-O、SHA-256、代码签名策略，
///   之后才执行 `--version`；每次启动前再重验一次哈希与签名。
/// - **失败回退**：新版本启动失败/健康检查不过 → 隔离该版本并重启上一个好版本。
///
/// 接入点（详见回复说明）
/// 1. 仅在「本机模式」创建并调用；「连接已有」模式完全不要实例化。`init` 不触碰文件系统、进程或注入闭包。
/// 2. 构造：`CoreSupervisor(configuration: .standard(), hooks: .init(healthCheck:requestShutdown:))`。
///    Release（ad hoc 签名）用默认的 `.bundledOnly`：只信任同 App 内置核心，拒绝本地文件与外部下载。
///    要给 Core 指定端口等环境：`config.launchEnvironment["EZSWITCH_PORT"] = "…"`（整体替换 Core 的启动环境，
///    默认是 `ProcessInfo.processInfo.environment`；`--version` 探测不使用它）。
/// 3. 启动：`try await ensureRunning()`；退出：`detach()`；用户点「停止」：`stop()`；「重启」：`restart()`。
/// 4. 更新：`updateCore(from: .bundled / .localFile(url) / .remote(package))`，返回 `CoreUpdateResult`。
/// 5. UI 绑定：`status`（`@Published`）。
@MainActor
final class CoreSupervisor: ObservableObject {
    @Published private(set) var status = CoreSupervisorStatus()

    /// 可在得知 Core 端口/协议之后再赋值；每次使用时读取最新值。
    var hooks: CoreSupervisorHooks
    let configuration: CoreSupervisorConfiguration

    private let store: CoreSupervisorStore
    private let inspector: CoreProcessInspecting
    private let downloader: CoreDownloading
    private let log: @Sendable (String) -> Void
    private let gate = CoreAsyncGate()

    private var state = CoreSupervisorState()
    private var currentRecord: CoreProcessRecord?
    private var spawnedPIDs = Set<Int32>()
    private var lastExitDescription: String?

    private var monitorTask: Task<Void, Never>?
    private var desiredRunning = false
    private var consecutiveUnhealthy = 0
    private var autoRestartAttempts = 0
    private var runningSince: Date?

    init(configuration: CoreSupervisorConfiguration,
         hooks: CoreSupervisorHooks,
         verifier: CoreCodeVerifying = SecurityCoreCodeVerifier(),
         inspector: CoreProcessInspecting = LibprocInspector(),
         downloader: CoreDownloading = URLSessionCoreDownloader(),
         log: @escaping @Sendable (String) -> Void = { Log.shared.log($0) }) {
        self.configuration = configuration
        self.hooks = hooks
        self.store = CoreSupervisorStore(configuration: configuration, verifier: verifier)
        self.inspector = inspector
        self.downloader = downloader
        self.log = log
    }

    // MARK: - 公开 API

    /// 前端启动/重开时调用：核心已在运行且健康则直接接管；否则启动最合适的版本（带失败回退）。
    @discardableResult
    func ensureRunning() async throws -> CoreSupervisorStatus {
        desiredRunning = true
        autoRestartAttempts = 0
        do {
            try await transition(launching: true) { try await reconcile() }
        } catch {
            syncStatus(error: error)
            throw error
        }
        startMonitoring()
        return status
    }

    /// 独立重启：优雅停止当前核心（失败才对已校验 pid 补信号），再启动。
    @discardableResult
    func restart() async throws -> CoreSupervisorStatus {
        desiredRunning = true
        autoRestartAttempts = 0
        do {
            try await transition(launching: true) {
                if let record = await findRunningCore() { try await stopVerified(record, requestGracefully: true) }
                try await startBestVersion()
            }
        } catch {
            syncStatus(error: error)
            throw error
        }
        startMonitoring()
        return status
    }

    /// 用户明确要求停止核心。前端退出请用 `detach()`，不要用这个。
    func stop() async throws {
        desiredRunning = false
        stopMonitoring()
        do {
            try await transition {
                if let record = await findRunningCore() { try await stopVerified(record, requestGracefully: true) }
                publish(.stopped, record: nil)
            }
        } catch {
            syncStatus(error: error)
            throw error
        }
    }

    /// 前端退出时调用：只停止监控，核心继续运行。
    func detach() {
        desiredRunning = false
        stopMonitoring()
    }

    /// 只安装（复制+校验+入库），不切换、不重启。已安装同内容版本时幂等。
    @discardableResult
    func installCore(from source: CoreInstallSource) async throws -> CoreInstalledVersion {
        do {
            return try await transition { try await installLocked(source) }
        } catch {
            syncStatus(error: error)
            throw error
        }
    }

    /// 安装并切换到新版本。新版本起不来时回退到旧版本并返回 `.rolledBack`。
    /// 默认不接受不比当前新的版本；`allowDowngrade` 用于明确的降级。
    @discardableResult
    func updateCore(from source: CoreInstallSource, allowDowngrade: Bool = false) async throws -> CoreUpdateResult {
        do {
            let result = try await transition(launching: true) { () async throws -> CoreUpdateResult in
                publish(.updating, record: currentRecord)
                let installed = try await installLocked(source)
                let running = await findRunningCore()
                if let current = running?.version ?? state.activeVersion {
                    if let running, running.version == installed.version, installed.version == current {
                        syncStatus()
                        return .unchanged(version: current)
                    }
                    if !allowDowngrade, installed.version < current {
                        throw CoreSupervisorError.notNewer(candidate: installed.version.rawValue,
                                                           current: current.rawValue)
                    }
                }
                let result = try await switchLocked(to: installed.version)
                _ = try? await cleanupLocked()
                return result
            }
            syncStatus()
            if desiredRunning { startMonitoring() }
            return result
        } catch {
            syncStatus(error: error)
            throw error
        }
    }

    /// 切换到已安装的指定版本（包括手动回退到旧版本），失败同样自动回退。
    @discardableResult
    func switchCore(to version: CoreVersion) async throws -> CoreUpdateResult {
        desiredRunning = true
        autoRestartAttempts = 0
        do {
            let result = try await transition(launching: true) { () async throws -> CoreUpdateResult in
                publish(.updating, record: currentRecord)
                return try await switchLocked(to: version)
            }
            syncStatus()
            startMonitoring()
            return result
        } catch {
            syncStatus(error: error)
            throw error
        }
    }

    /// 清理闲置版本：保留运行中 / active / lastKnownGood，其余按新旧保留到 `retainedVersionCount`。
    @discardableResult
    func cleanupIdleVersions() async throws -> [CoreVersion] {
        try await transition { try await cleanupLocked() }
    }

    /// 已安装版本（只读磁盘清单，不触发任何进程操作）。
    func installedVersions() -> [CoreInstalledVersion] {
        store.installedVersions().sorted { $0.version > $1.version }
    }

    // MARK: - 串行化：进程内闸门 + 跨实例文件锁

    /// `launching`：这次流程会（重新）启动 Core。启动环境不合法时在拿锁、停旧核心之前就失败，
    /// 避免「已经停掉正在运行的核心、却因为配置错误起不来」。
    private func transition<T>(launching: Bool = false, _ body: () async throws -> T) async throws -> T {
        if launching { _ = try CoreProcessLauncher.encodeEnvironment(configuration.launchEnvironment) }
        await gate.acquire()
        defer { gate.release() }
        try store.prepareDirectories()
        let lock = try await store.acquireLock(timeout: configuration.lockTimeout)
        defer { lock.unlock() }
        store.purgeStaging()
        state = store.loadState()
        return try await body()
    }

    // MARK: - 对账：接管或启动

    private func reconcile() async throws {
        if let record = await findRunningCore() {
            let age = Date().timeIntervalSince(record.launchedAt)
            let grace = max(0, configuration.startupTimeout - age)
            if try await waitUntilHealthy(record, within: grace) {
                adopt(record)
                return
            }
            log("core: pid \(record.identity.pid) 仍在运行但健康检查失败，重启")
            try await stopVerified(record, requestGracefully: true)
        }
        try await startBestVersion()
    }

    /// 找到「身份已校验」的运行中核心：先看状态文件记录，再扫描私有 versions 目录兜底
    /// （状态文件丢失/损坏时仍能接管，避免启动出第二个实例）。
    private func findRunningCore() async -> CoreProcessRecord? {
        var found: CoreProcessRecord?
        if let record = state.current {
            if identityAlive(record.identity) {
                found = record
            } else {
                log("core: 记录中的进程 \(record.identity.pid) 已退出或身份不符，忽略")
                state.current = nil
                persist()
            }
        }
        let uid = getuid()
        let candidates = inspector.processes(executableUnder: store.paths.versions.path)
            .filter { $0.uid == uid }
            .sorted { ($0.startSeconds, $0.startMicroseconds) < ($1.startSeconds, $1.startMicroseconds) }
        for candidate in candidates where candidate.pid != found?.identity.pid {
            guard let version = store.version(forExecutablePath: candidate.executablePath),
                  let manifest = store.manifest(for: version) else { continue }
            if found == nil {
                let record = CoreProcessRecord(
                    identity: candidate, version: version, sha256: manifest.sha256,
                    launchedAt: Date(timeIntervalSince1970: TimeInterval(candidate.startSeconds)))
                log("core: 接管私有目录内已运行的核心 \(version) pid=\(candidate.pid)")
                state.current = record
                persist()
                found = record
            } else {
                log("core: 发现重复的核心进程 pid=\(candidate.pid)，终止多余实例")
                _ = await terminateVerified(candidate)
            }
        }
        currentRecord = found
        return found
    }

    private func adopt(_ record: CoreProcessRecord) {
        currentRecord = record
        state.current = record
        state.activeVersion = record.version
        state.lastKnownGood = record.version
        persist()
        runningSince = runningSince ?? Date()
        consecutiveUnhealthy = 0
        publish(.running, record: record)
        log("core: 接管运行中的核心 \(record.version) pid=\(record.identity.pid)")
    }

    // MARK: - 启动（带回退）

    private func launchOrder() -> [CoreVersion] {
        let installed = store.installedVersions().map(\.version)
        var ordered: [CoreVersion] = []
        func add(_ version: CoreVersion?) {
            if let version, installed.contains(version), !ordered.contains(version) { ordered.append(version) }
        }
        add(state.activeVersion)
        add(state.lastKnownGood)
        installed.sorted(by: >).forEach(add)
        // 被隔离的版本只作为最后手段。
        return ordered.filter { !isQuarantined($0) } + ordered.filter(isQuarantined)
    }

    private func quarantineKey(_ version: CoreVersion) -> String? {
        store.manifest(for: version).map { "\(version.rawValue)@\($0.sha256)" }
    }

    private func isQuarantined(_ version: CoreVersion) -> Bool {
        quarantineKey(version).map { state.quarantined[$0] != nil } ?? false
    }

    private func quarantine(_ version: CoreVersion, reason: String) {
        guard let key = quarantineKey(version) else { return }
        state.quarantined[key] = reason
        persist()
    }

    private func startBestVersion() async throws {
        var attempted: [CoreVersion] = []
        var failures: [String] = []
        var lastError: Error?
        /// 因完整性校验失败（哈希/签名/目录异常）而没能启动的版本：内置核心重装后可以再试一次。
        var integrityFailed = Set<CoreVersion>()

        func attempt(_ version: CoreVersion) async throws -> Bool {
            attempted.append(version)
            do {
                try await launchAndWait(version)
                return true
            } catch {
                if error is CancellationError { throw error }
                lastError = error
                failures.append("\(version): \(describe(error))")
                if case .startFailed = error as? CoreSupervisorError {
                    quarantine(version, reason: describe(error))
                }
                if case .integrityFailure = error as? CoreSupervisorError { integrityFailed.insert(version) }
                log("core: \(version) 启动失败，尝试回退：\(describe(error))")
                return false
            }
        }

        for version in launchOrder().prefix(max(1, configuration.maxLaunchAttempts)) {
            if try await attempt(version) { return }
        }
        // 最后手段：随 App 内置的核心（可修复被改动/损坏的已安装副本）。
        if configuration.bundledCoreURL != nil {
            do {
                let installed = try await installLocked(.bundled)
                let untried = !attempted.contains(installed.version) || integrityFailed.contains(installed.version)
                if untried, try await attempt(installed.version) { return }
            } catch {
                if error is CancellationError { throw error }
                lastError = lastError ?? error
            }
        }
        if let last = attempted.last, !failures.isEmpty {
            throw CoreSupervisorError.startFailed(version: last.rawValue, reason: failures.joined(separator: "；"))
        }
        throw lastError ?? CoreSupervisorError.noInstalledCore
    }

    private func launchAndWait(_ version: CoreVersion) async throws {
        publish(.starting, record: nil, version: version)
        let store = self.store
        let plan = try await offMain { try store.verifyForLaunch(version) }

        let pid: Int32
        do {
            pid = try CoreProcessLauncher.spawn(executable: plan.executable, logURL: store.prepareLogFile(),
                                                environment: configuration.launchEnvironment)
        } catch {
            throw CoreSupervisorError.startFailed(version: version.rawValue, reason: describe(error))
        }
        spawnedPIDs.insert(pid)
        lastExitDescription = nil

        guard let identity = inspector.identity(pid: pid),
              identity.executablePath == CorePath.canonical(plan.executable.path) else {
            reap(pid)
            if lastExitDescription == nil {
                // 自己刚启动、却无法确认身份的子进程：只杀这个 pid 并回收。
                kill(pid, SIGKILL)
                var status: Int32 = 0
                waitpid(pid, &status, 0)
                spawnedPIDs.remove(pid)
            }
            throw CoreSupervisorError.startFailed(
                version: version.rawValue,
                reason: "进程启动后立即退出（\(lastExitDescription ?? "无法确认身份")）")
        }

        let record = CoreProcessRecord(identity: identity, version: version,
                                       sha256: plan.sha256, launchedAt: Date())
        currentRecord = record
        state.current = record
        persist()
        publish(.starting, record: record)

        let deadline = Date().addingTimeInterval(configuration.startupTimeout)
        var failure: String?
        while true {
            reap(pid)
            guard identityAlive(identity) else {
                failure = "进程在启动期间退出（\(lastExitDescription ?? "未知原因")）"
                break
            }
            if await checkHealth(record) {
                reap(pid)
                if !identityAlive(identity) { failure = "进程在健康检查通过的同时退出" }
                break
            }
            if Date() >= deadline {
                failure = "\(Int(configuration.startupTimeout)) 秒内健康检查未通过"
                break
            }
            try await Task.sleep(nanoseconds: pollNanoseconds)
        }

        if let failure {
            // 启动失败的清理只对已校验 pid 发信号，不走注入的停机请求：
            // 此时端口上应答的未必是这个进程，不能让停机请求误伤别的实例。
            _ = await terminateVerified(identity)
            clearCurrent(identity)
            throw CoreSupervisorError.startFailed(version: version.rawValue, reason: failure)
        }

        state.activeVersion = version
        state.lastKnownGood = version
        state.quarantined = state.quarantined.filter { !$0.key.hasPrefix(version.rawValue + "@") }
        persist()
        consecutiveUnhealthy = 0
        runningSince = Date()
        publish(.running, record: record)
        log("core: \(version) 已启动 pid=\(pid)")
    }

    // MARK: - 停止

    /// `requestGracefully`：先调用注入的停机请求。仅用于「确认这个进程就是服务方」的场景。
    private func stopVerified(_ record: CoreProcessRecord, requestGracefully: Bool) async throws {
        publish(.stopping, record: record)
        let identity = record.identity
        if identityAlive(identity) {
            if requestGracefully {
                let request = hooks.requestShutdown
                let context = CoreProcessContext(version: record.version, pid: identity.pid)
                _ = await coreAwait(timeout: configuration.shutdownRequestTimeout) {
                    do { try await request(context) } catch {}
                }
            }
            if !(await waitForExit(identity, timeout: configuration.shutdownTimeout)) {
                guard configuration.forceTerminateOnTimeout else {
                    throw CoreSupervisorError.stopFailed("核心在 \(Int(configuration.shutdownTimeout)) 秒内没有退出")
                }
                log("core: 优雅停机超时，对已校验的 pid \(identity.pid) 补发信号")
                guard await terminateVerified(identity) else {
                    throw CoreSupervisorError.stopFailed("无法终止核心进程 pid \(identity.pid)")
                }
            }
        }
        clearCurrent(identity)
    }

    /// SIGTERM → SIGKILL。每次发信号前都重新校验身份，pid 被复用时绝不动手。
    private func terminateVerified(_ identity: CoreProcessIdentity) async -> Bool {
        let steps: [(Int32, TimeInterval)] = [(SIGTERM, configuration.forceTerminateGrace), (SIGKILL, 2)]
        for (signal, wait) in steps {
            guard identityAlive(identity) else { return true }
            kill(identity.pid, signal)
            if await waitForExit(identity, timeout: wait) { return true }
        }
        return !identityAlive(identity)
    }

    /// 等待已校验的进程退出。刻意不响应取消：停止流程一旦开始就要走完，避免留下半停状态。
    private func waitForExit(_ identity: CoreProcessIdentity, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            reap(identity.pid)
            if !identityAlive(identity) { return true }
            if Date() >= deadline { return false }
            await Task.detached { try? await Task.sleep(nanoseconds: 50_000_000) }.value
        }
    }

    private func clearCurrent(_ identity: CoreProcessIdentity) {
        if state.current?.identity == identity { state.current = nil }
        if currentRecord?.identity == identity { currentRecord = nil }
        spawnedPIDs.remove(identity.pid)
        runningSince = nil
        persist()
    }

    // MARK: - 安装 / 切换 / 清理

    private func installLocked(_ source: CoreInstallSource) async throws -> CoreInstalledVersion {
        // 策略闸门：不被放行的来源（bundledOnly 下的本地文件/外部包）在碰文件、网络、执行之前就拒绝。
        try configuration.signingPolicy.requireSourceAllowed(source.kind)
        let inUse = Set([currentRecord?.version, state.current?.version].compactMap { $0 })
        let store = self.store
        switch source {
        case .bundled:
            guard let url = configuration.bundledCoreURL else {
                throw CoreSupervisorError.sourceNotFound("未找到随 App 内置的 \(configuration.executableName)")
            }
            return try await offMain {
                try store.commit(try store.stage(copying: url), kind: .bundled,
                                 expectedSHA256: nil, expectedVersion: nil, inUse: inUse)
            }
        case .localFile(let url):
            return try await offMain {
                try store.commit(try store.stage(copying: url), kind: .local,
                                 expectedSHA256: nil, expectedVersion: nil, inUse: inUse)
            }
        case .remote(let package):
            try CoreRemotePolicy.validate(package, allowedHosts: configuration.allowedRemoteHosts)
            let slot = try store.makeStagingSlot()
            do {
                try await downloader.download(from: package.url, allowedHosts: configuration.allowedRemoteHosts,
                                              to: slot.executable, maxBytes: configuration.maxExecutableBytes)
            } catch {
                store.discard(slot)
                if error is CancellationError || error is CoreSupervisorError { throw error }
                throw CoreSupervisorError.downloadFailed(error.localizedDescription)
            }
            return try await offMain {
                try store.commit(slot, kind: .remote, expectedSHA256: package.sha256,
                                 expectedVersion: package.version, inUse: inUse)
            }
        }
    }

    private func switchLocked(to target: CoreVersion) async throws -> CoreUpdateResult {
        guard store.manifest(for: target) != nil else {
            throw CoreSupervisorError.notInstalled(target.rawValue)
        }
        // 先验证目标，再停旧版本：验证不过时不打扰正在运行的服务。
        let store = self.store
        _ = try await offMain { try store.verifyForLaunch(target) }

        let running = await findRunningCore()
        let previous = running?.version
        if let running {
            if running.version == target, await checkHealth(running) {
                adopt(running)
                return .unchanged(version: target)
            }
            try await stopVerified(running, requestGracefully: true)
        }
        do {
            try await launchAndWait(target)
            return .updated(from: previous, to: target)
        } catch {
            if error is CancellationError { throw error }
            let reason = describe(error)
            if case .startFailed = error as? CoreSupervisorError { quarantine(target, reason: reason) }
            guard let previous, previous != target, store.manifest(for: previous) != nil else { throw error }
            log("core: \(target) 启动失败，回退到 \(previous)：\(reason)")
            do {
                try await launchAndWait(previous)
                return .rolledBack(attempted: target, restored: previous, reason: reason)
            } catch {
                if error is CancellationError { throw error }
                throw CoreSupervisorError.rollbackFailed(attempted: target.rawValue, restored: previous.rawValue,
                                                         reason: "\(reason)；回退失败：\(describe(error))")
            }
        }
    }

    private func cleanupLocked() async throws -> [CoreVersion] {
        _ = await findRunningCore()
        let protected = Set([currentRecord?.version, state.current?.version,
                             state.activeVersion, state.lastKnownGood].compactMap { $0 })
        let installed = store.installedVersions().map(\.version).sorted(by: >)
        var keep = protected
        for version in installed where keep.count < max(configuration.retainedVersionCount, protected.count) {
            keep.insert(version)
        }
        var removed: [CoreVersion] = []
        for version in installed where !keep.contains(version) {
            try store.removeVersion(version)
            removed.append(version)
        }
        store.removeInvalidVersionDirectories(except: protected)
        let remaining = Set(store.installedVersions().compactMap { installed -> String? in
            "\(installed.version.rawValue)@\(installed.sha256)"
        })
        state.quarantined = state.quarantined.filter { remaining.contains($0.key) }
        persist()
        if !removed.isEmpty { log("core: 已清理闲置版本 \(removed.map(\.rawValue).joined(separator: ", "))") }
        return removed
    }

    // MARK: - 健康监控与自动重启

    private func startMonitoring() {
        guard monitorTask == nil, configuration.monitorInterval > 0 else { return }
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.configuration.monitorInterval else { return }
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                await self.monitorTick()
            }
        }
    }

    private func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
    }

    private func monitorTick() async {
        guard desiredRunning, status.phase == .running, !gate.isBusy, let record = currentRecord else { return }
        reap(record.identity.pid)
        if !identityAlive(record.identity) {
            let exit = lastExitDescription.map { "（\($0)）" } ?? ""
            await handleMonitorFailure("核心进程意外退出\(exit)")
            return
        }
        let healthy = await checkHealth(record)
        // 检查期间若有重启/更新介入，这次结果作废。
        guard desiredRunning, status.phase == .running, !gate.isBusy,
              currentRecord?.identity == record.identity else { return }
        if healthy {
            consecutiveUnhealthy = 0
            if let since = runningSince, Date().timeIntervalSince(since) >= configuration.stableAfter {
                autoRestartAttempts = 0
            }
            return
        }
        consecutiveUnhealthy += 1
        if consecutiveUnhealthy >= configuration.unhealthyThreshold {
            await handleMonitorFailure("连续 \(consecutiveUnhealthy) 次健康检查失败")
        }
    }

    private func handleMonitorFailure(_ reason: String) async {
        log("core: \(reason)")
        guard configuration.autoRestart else {
            publish(.failed, record: nil, error: reason)
            return
        }
        guard autoRestartAttempts < configuration.maxAutoRestarts else {
            publish(.failed, record: nil, error: "\(reason)；已连续自动重启 \(autoRestartAttempts) 次，停止重试")
            return
        }
        autoRestartAttempts += 1
        consecutiveUnhealthy = 0
        let delay = configuration.autoRestartBackoff * Double(autoRestartAttempts)
        try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
        guard desiredRunning, !Task.isCancelled else { return }
        do {
            // 重新对账：若别的前端实例已经重启了核心，这里会直接接管而不是再起一个。
            try await transition(launching: true) { try await reconcile() }
        } catch {
            syncStatus(error: error)
        }
    }

    // MARK: - 小工具

    private var pollNanoseconds: UInt64 { UInt64(max(0.01, configuration.pollInterval) * 1_000_000_000) }

    private func identityAlive(_ identity: CoreProcessIdentity) -> Bool {
        inspector.identity(pid: identity.pid) == identity
    }

    private func reap(_ pid: Int32) {
        guard spawnedPIDs.contains(pid), let description = CoreProcessSignals.reapIfChild(pid: pid) else { return }
        lastExitDescription = description
        spawnedPIDs.remove(pid)
    }

    private func checkHealth(_ record: CoreProcessRecord) async -> Bool {
        let check = hooks.healthCheck
        let context = CoreProcessContext(version: record.version, pid: record.identity.pid)
        return await coreAwait(timeout: configuration.healthCheckTimeout) { await check(context) } ?? false
    }

    /// 至少检查一次；`grace` 内持续轮询（核心可能刚被另一个前端实例启动、仍在预热）。
    private func waitUntilHealthy(_ record: CoreProcessRecord, within grace: TimeInterval) async throws -> Bool {
        let deadline = Date().addingTimeInterval(grace)
        while true {
            reap(record.identity.pid)
            guard identityAlive(record.identity) else { return false }
            if await checkHealth(record) { return true }
            if Date() >= deadline { return false }
            try await Task.sleep(nanoseconds: pollNanoseconds)
        }
    }

    private func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: work).value
    }

    private func persist() {
        do { try store.saveState(state) } catch { log("core: 保存状态文件失败：\(describe(error))") }
        status.activeVersion = state.activeVersion
        status.lastKnownGoodVersion = state.lastKnownGood
    }

    private func publish(_ phase: CoreSupervisorStatus.Phase, record: CoreProcessRecord?,
                         version: CoreVersion? = nil, error: String? = nil) {
        status.phase = phase
        status.version = record?.version ?? version ?? (phase == .stopped ? nil : status.version)
        status.pid = record?.identity.pid
        status.launchedAt = record?.launchedAt
        status.adopted = record.map { !spawnedPIDs.contains($0.identity.pid) } ?? false
        status.lastError = error
    }

    /// 流程结束或失败后，按真实进程状态刷新对外状态。取消不算错误。
    private func syncStatus(error: Error? = nil) {
        let message = (error is CancellationError) ? nil : error.map(describe)
        if let record = currentRecord, identityAlive(record.identity) {
            publish(.running, record: record, error: message)
        } else {
            currentRecord = nil
            publish(message == nil ? .stopped : .failed, record: nil, error: message)
        }
    }

    private func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
