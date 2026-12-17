import Darwin
import Foundation
import Testing
@testable import EZSwitch

private func v(_ text: String) -> CoreVersion { CoreVersion(text)! }

/// 核心进程生命周期 / 回退 / bundledOnly / launchEnvironment / `--version` 探测的隔离测试。
/// 全部使用临时目录里的伪 Core（真 Mach-O + ad hoc 签名），不读写真实用户数据，不监听任何端口。
@Suite("Core supervisor", .serialized)
@MainActor
struct CoreSupervisorTests {
    private func withFixture(_ body: (CoreSupFixture) async throws -> Void) async throws {
        let fixture = try CoreSupFixture()
        defer { fixture.cleanup() }
        try await body(fixture)
    }

    // MARK: - 纯逻辑：策略 / 环境变量

    @Test func launchEnvironmentDefaultsToProcessEnvironment() {
        let configuration = CoreSupervisorConfiguration(
            rootDirectory: URL(fileURLWithPath: "/nonexistent/ez2-never-created"), signingPolicy: .bundledOnly)
        #expect(configuration.launchEnvironment == ProcessInfo.processInfo.environment)
    }

    @Test func environmentEncodingIsSortedAndRejectsUnsafeEntries() throws {
        #expect(try CoreProcessLauncher.encodeEnvironment(["B": "2", "A": "1"]) == ["A=1", "B=2"])
        #expect(try CoreProcessLauncher.encodeEnvironment([:]).isEmpty)
        for bad in [["A=B": "x"], ["": "x"], ["K": "v\u{0}w"], ["K\u{0}": "v"]] {
            #expect(throws: CoreSupervisorError.self) { try CoreProcessLauncher.encodeEnvironment(bad) }
        }
    }

    @Test func bundledOnlyPermitsOnlyBundledSource() {
        #expect(CoreSigningPolicy.bundledOnly.permits(.bundled))
        #expect(!CoreSigningPolicy.bundledOnly.permits(.local))
        #expect(!CoreSigningPolicy.bundledOnly.permits(.remote))
        #expect(coreSupCaseName(captureThrown { try CoreSigningPolicy.bundledOnly.requireSourceAllowed(.local) })
                == "unsafeSource")
        #expect(coreSupCaseName(captureThrown { try CoreSigningPolicy.bundledOnly.requireSourceAllowed(.remote) })
                == "remoteRejected")
        for policy in [CoreSigningPolicy.requirement("anchor apple"), .sameTeamAsHost(), .developmentUnsignedBundled] {
            for kind in [CoreSourceKind.bundled, .local, .remote] { #expect(policy.permits(kind)) }
        }
    }

    private func captureThrown(_ body: () throws -> Void) -> Error? {
        do { try body(); return nil } catch { return error }
    }

    // MARK: - bundledOnly：来源闸门

    @Test func bundledOnlyRejectsLocalFileAndRemotePackageBeforeTouchingThem() async throws {
        try await withFixture { f in
            let mark = f.base.appendingPathComponent("local-probe-ran")
            try f.publishBundled(version: "2.0.0")
            // 一个合法、已签名的「本地文件」：被拒绝说明是策略拦的，不是文件有问题；
            // 它的 --version 一旦被执行就会留下标记。
            let outside = f.base.appendingPathComponent("outside", isDirectory: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            let local = outside.appendingPathComponent("ezswitch-core")
            try FileManager.default.copyItem(
                at: try CoreSupBuilder.core(version: "9.9.9", probeMark: mark), to: local)

            let downloader = CoreSupCountingDownloader()
            let supervisor = f.makeSupervisor(downloader: downloader) { $0.allowedRemoteHosts = ["example.invalid"] }
            let package = CoreRemotePackage(url: URL(string: "https://example.invalid/ezswitch-core")!,
                                            version: "9.9.9", sha256: String(repeating: "a", count: 64))

            let localError = await coreSupCapture { _ = try await supervisor.installCore(from: .localFile(local)) }
            let remoteError = await coreSupCapture { _ = try await supervisor.installCore(from: .remote(package)) }
            let updateError = await coreSupCapture { _ = try await supervisor.updateCore(from: .localFile(local)) }

            #expect(coreSupCaseName(localError) == "unsafeSource")
            #expect(coreSupCaseName(remoteError) == "remoteRejected")
            #expect(coreSupCaseName(updateError) == "unsafeSource")
            #expect(downloader.calls == 0)
            #expect(!FileManager.default.fileExists(atPath: mark.path), "被拒绝的本地核心不能被执行")
            #expect(f.directoryEntries(f.versionsPath).isEmpty)
            #expect(f.directoryEntries(f.stagingPath).isEmpty)
            #expect(f.versionProcesses().isEmpty)
        }
    }

    // MARK: - bundledOnly：codesign 完整性 + 复制哈希

    @Test func bundledOnlyInstallsVerifiedCopyAndProbesWithMinimalEnvironment() async throws {
        try await withFixture { f in
            let mark = f.base.appendingPathComponent("probe-ran")
            let sourceHash = try f.publishBundled(version: "2.0.0", probeMark: mark)
            let supervisor = f.makeSupervisor()

            let installed = try await supervisor.installCore(from: .bundled)
            #expect(installed.version == v("2.0.0"))
            #expect(installed.source == .bundled)
            #expect(installed.sha256 == sourceHash)
            #expect(installed.signer.cdHash != nil)
            #expect(installed.signer.identifier == "ezswitch-core")

            let copy = f.root.appendingPathComponent("versions/2.0.0/ezswitch-core")
            #expect(try CoreFileChecks.sha256(of: copy) == sourceHash, "私有目录副本与内置源逐字节一致")
            var info = stat()
            #expect(lstat(copy.path, &info) == 0 && (info.st_mode & 0o777) == 0o500)
            #expect(FileManager.default.fileExists(atPath: mark.path), "通过校验后才会执行 --version")

            // --version：无服务、无 GUI 副作用，且只拿到最小环境（不是前端环境，更不是 launchEnvironment）。
            #expect(f.controlFiles(prefix: "started-").isEmpty)
            #expect(f.controlFiles(prefix: "ready-").isEmpty)
            let probeText = try String(contentsOf: f.root.appendingPathComponent("versions/2.0.0/probe-env.txt"),
                                       encoding: .utf8)
            let probeKeys = Set(probeText.split(separator: "\n").compactMap { $0.split(separator: "=", maxSplits: 1).first.map(String.init) })
            #expect(probeKeys.isSuperset(of: ["PATH", "HOME"]))
            #expect(!probeKeys.contains("EZSWITCH_PORT"))
            #expect(!probeKeys.contains("FC_CONTROL"))
            #expect(probeKeys.filter { $0.hasPrefix("EZSWITCH_") || $0.hasPrefix("__CF") || $0.hasPrefix("XPC_") }.isEmpty)
            #expect(probeText.contains("HOME=\(f.stagingPath)/"))

            // 幂等：同内容再装一次不改动记录。
            let again = try await supervisor.installCore(from: .bundled)
            #expect(again.sha256 == installed.sha256 && again.version == installed.version)
            #expect(abs(again.installedAt.timeIntervalSince(installed.installedAt)) < 2, "没有重新安装")
        }
    }

    @Test func bundledOnlyRejectsTamperedOrUnsignedCoreBeforeExecutingIt() async throws {
        try await withFixture { f in
            let supervisor = f.makeSupervisor()
            for (label, tamper, unsigned) in [("tampered", true, false), ("unsigned", false, true)] {
                let mark = f.base.appendingPathComponent("probe-ran-\(label)")
                try f.publishBundled(version: "2.0.0", salt: label, probeMark: mark, tamper: tamper, unsigned: unsigned)
                let error = await coreSupCapture { _ = try await supervisor.installCore(from: .bundled) }
                #expect(coreSupCaseName(error) == "signatureRejected", "\(label)")
                #expect(!FileManager.default.fileExists(atPath: mark.path), "\(label)：签名不过就不能被执行")
                #expect(f.directoryEntries(f.versionsPath).isEmpty, "\(label)")
                #expect(f.directoryEntries(f.stagingPath).isEmpty, "\(label)")
            }
            // 对照：同一份核心不加破坏时可以安装（说明上面确实是签名校验在起作用）。
            try f.publishBundled(version: "2.0.0", salt: "ok")
            _ = try await supervisor.installCore(from: .bundled)
        }
    }

    @Test func copyToPrivateDirectoryMustMatchSourceHash() async throws {
        try await withFixture { f in
            try f.publishBundled(version: "2.0.0")
            let store = CoreSupervisorStore(
                configuration: f.makeConfiguration(), verifier: CoreSupPermissiveVerifier(),
                copier: { source, destination in
                    try FileManager.default.copyItem(at: source, to: destination)
                    try CoreSupTools.flipByte(in: destination)     // 复制后副本被改动
                })
            try store.prepareDirectories()
            let error = captureThrown { _ = try store.stage(copying: f.bundledCore) }
            #expect(coreSupCaseName(error) == "integrityFailure")
            #expect(f.directoryEntries(f.stagingPath).isEmpty)
        }
    }

    // MARK: - launchEnvironment / 生命周期

    @Test func launchEnvironmentReplacesTheCoreEnvironment() async throws {
        try await withFixture { f in
            try f.publishBundled(version: "2.0.0")
            let supervisor = f.makeSupervisor()
            try await supervisor.ensureRunning()

            let ready = try #require(f.readyInfo(version: "2.0.0"))
            #expect(ready.environment == ["EZSWITCH_PORT": CoreSupFixture.testPort, "FC_CONTROL": f.control.path],
                    "整体替换：既有注入的变量，也不夹带当前进程的 HOME/PATH 等")
            #expect(ready.pid == supervisor.status.pid)
            supervisor.detach()
            try await supervisor.stop()
        }
    }

    @Test func invalidLaunchEnvironmentFailsBeforeStartingOrStoppingAnything() async throws {
        try await withFixture { f in
            try f.publishBundled(version: "2.0.0")
            let good = f.makeSupervisor()
            try await good.ensureRunning()
            let pid = try #require(good.status.pid)
            good.detach()

            let bad = f.makeSupervisor { $0.launchEnvironment = ["BAD=KEY": "x"] }
            #expect(coreSupCaseName(await coreSupCapture { _ = try await bad.restart() }) == "invalidLaunchEnvironment")
            #expect(coreSupCaseName(await coreSupCapture { _ = try await bad.updateCore(from: .bundled) })
                    == "invalidLaunchEnvironment")
            #expect(f.isAlive(pid), "配置错误不能把正在运行的核心停掉")
            #expect(f.versionProcesses().map(\.pid) == [pid])

            try await good.stop()
            #expect(!f.isAlive(pid))
        }
    }

    @Test func versionProbeIsBoundedAndRejectsNonVersionOutput() async throws {
        try await withFixture { f in
            let supervisor = f.makeSupervisor { $0.versionProbeTimeout = 0.6 }

            try f.publishBundled(version: "2.0.0", mode: "hang_version")       // 模拟 --version 起了事件循环 / GUI
            let started = Date()
            let hung = await coreSupCapture { _ = try await supervisor.installCore(from: .bundled) }
            #expect(coreSupCaseName(hung) == "versionProbeFailed")
            #expect(Date().timeIntervalSince(started) < 3, "超时必须强杀探测进程")

            try f.publishBundled(version: "2.0.0", mode: "bad_version")
            let bad = await coreSupCapture { _ = try await supervisor.installCore(from: .bundled) }
            #expect(coreSupCaseName(bad) == "versionProbeFailed")

            #expect(f.directoryEntries(f.versionsPath).isEmpty)
            #expect(f.directoryEntries(f.stagingPath).isEmpty)
            #expect(f.controlFiles(prefix: "started-").isEmpty, "--version 不会启动服务")
        }
    }

    @Test func lifecycleStartDetachAdoptRestartStop() async throws {
        try await withFixture { f in
            try f.publishBundled(version: "2.0.0")

            // 启动：首次运行自动安装内置核心；进程来自私有目录，且是独立会话。
            let first = f.makeSupervisor()
            try await first.ensureRunning()
            let pid1 = try #require(first.status.pid)
            #expect(first.status.phase == .running)
            #expect(first.status.adopted == false)
            #expect(first.status.version == v("2.0.0"))
            let identity = try #require(LibprocInspector().identity(pid: pid1))
            #expect(identity.executablePath.hasPrefix(f.versionsPath + "/2.0.0/"))
            #expect(getsid(pid1) == pid1 && getsid(pid1) != getsid(0), "setsid：不随前端会话退出")
            #expect(f.loadState().current?.identity.pid == pid1)

            // 前端退出：只 detach，核心继续运行。
            first.detach()
            try await Task.sleep(nanoseconds: 300_000_000)
            #expect(f.isAlive(pid1))

            // 前端重开：新实例接管，不会再起第二个核心。
            let second = f.makeSupervisor()
            try await second.ensureRunning()
            #expect(second.status.pid == pid1)
            #expect(second.status.adopted == true)
            #expect(f.versionProcesses().map(\.pid) == [pid1])

            // 重启：优雅停止（发了停机请求）后换新进程。
            try await second.restart()
            let pid2 = try #require(second.status.pid)
            #expect(pid2 != pid1)
            #expect(await coreSupEventually { !f.isAlive(pid1) })
            #expect(f.isAlive(pid2))
            #expect(FileManager.default.fileExists(atPath: f.control.appendingPathComponent("stop-\(pid1)").path),
                    "走的是优雅停机而不是信号")

            // 用户停止：进程退出，状态文件清空。
            try await second.stop()
            #expect(second.status.phase == .stopped)
            #expect(!f.isAlive(pid2))
            #expect(f.loadState().current == nil)
            #expect(f.versionProcesses().isEmpty)
        }
    }

    @Test func staleRecordPointingAtForeignProcessIsNeverSignaled() async throws {
        try await withFixture { f in
            try f.publishBundled(version: "2.0.0")

            let sleeper = Process()
            sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
            sleeper.arguments = ["600"]
            try sleeper.run()
            let sleeperPID = sleeper.processIdentifier
            f.track(sleeperPID)

            // 状态文件声称「核心 = 这个 pid」，但它真实的可执行路径不在私有 versions 目录内。
            let real = try #require(LibprocInspector().identity(pid: sleeperPID))
            let forged = CoreProcessIdentity(pid: sleeperPID, uid: real.uid, startSeconds: real.startSeconds,
                                             startMicroseconds: real.startMicroseconds,
                                             executablePath: f.versionsPath + "/9.9.9/ezswitch-core")
            let store = CoreSupervisorStore(configuration: f.makeConfiguration(), verifier: CoreSupPermissiveVerifier())
            try store.prepareDirectories()
            var state = CoreSupervisorState()
            state.current = CoreProcessRecord(identity: forged, version: v("9.9.9"),
                                              sha256: String(repeating: "0", count: 64), launchedAt: Date())
            try store.saveState(state)

            let supervisor = f.makeSupervisor()
            try await supervisor.ensureRunning()
            let pid = try #require(supervisor.status.pid)
            #expect(pid != sleeperPID)
            try await supervisor.restart()
            try await supervisor.stop()

            #expect(f.isAlive(sleeperPID), "身份不符的 pid 不接管、不发任何信号")
            #expect(f.loadState().current == nil)
            sleeper.terminate()
        }
    }

    @Test func concurrentFrontendsEndUpWithExactlyOneCore() async throws {
        try await withFixture { f in
            try f.publishBundled(version: "2.0.0")
            let a = f.makeSupervisor()
            let b = f.makeSupervisor()
            async let ra: CoreSupervisorStatus = a.ensureRunning()
            async let rb: CoreSupervisorStatus = b.ensureRunning()
            let (statusA, statusB) = try await (ra, rb)

            #expect(statusA.pid != nil && statusA.pid == statusB.pid)
            #expect(f.versionProcesses().count == 1)
            #expect(f.controlFiles(prefix: "started-2.0.0-").count == 1)
            a.detach(); b.detach()
            try await a.stop()
        }
    }

    @Test func forcedTerminationEscalatesOnlyWhenAllowed() async throws {
        try await withFixture { f in
            try f.publishBundled(version: "2.0.0", mode: "stubborn")     // 无视停机请求与 SIGTERM
            let cautious = f.makeSupervisor {
                $0.shutdownTimeout = 0.4
                $0.forceTerminateOnTimeout = false
            }
            try await cautious.ensureRunning()
            let pid = try #require(cautious.status.pid)

            let refused = await coreSupCapture { try await cautious.stop() }
            #expect(coreSupCaseName(refused) == "stopFailed")
            #expect(f.isAlive(pid), "不允许强杀时不发信号")
            cautious.detach()

            let forceful = f.makeSupervisor {
                $0.shutdownTimeout = 0.4
                $0.forceTerminateGrace = 0.3
            }
            try await forceful.ensureRunning()
            #expect(forceful.status.pid == pid && forceful.status.adopted)
            let started = Date()
            try await forceful.stop()
            #expect(!f.isAlive(pid))
            #expect(Date().timeIntervalSince(started) < 4)
        }
    }

    // MARK: - 更新与回退

    @Test(arguments: ["never_ready", "crash_on_start"])
    func failedUpdateRollsBackToThePreviousVersionAndQuarantinesTheNewOne(mode: String) async throws {
        try await withFixture { f in
            try f.publishBundled(version: "2.0.0")
            let supervisor = f.makeSupervisor { $0.startupTimeout = 1.5 }
            try await supervisor.ensureRunning()
            let oldPID = try #require(supervisor.status.pid)

            let badHash = try f.publishBundled(version: "2.1.0", mode: mode)
            let result = try await supervisor.updateCore(from: .bundled)
            guard case .rolledBack(let attempted, let restored, let reason) = result else {
                Issue.record("期望 rolledBack，实际 \(result)")
                return
            }
            #expect(attempted == v("2.1.0"))
            #expect(restored == v("2.0.0"))
            #expect(!reason.isEmpty)

            #expect(supervisor.status.phase == .running)
            #expect(supervisor.status.version == v("2.0.0"))
            #expect(supervisor.status.activeVersion == v("2.0.0"))
            let newPID = try #require(supervisor.status.pid)
            #expect(newPID != oldPID, "旧版本是被重新启动的")
            #expect(await coreSupEventually { !f.isAlive(oldPID) })
            #expect(f.versionProcesses().map(\.pid) == [newPID], "失败的 2.1.0 没有残留进程")
            #expect(f.versionProcesses().first?.executablePath.hasPrefix(f.versionsPath + "/2.0.0/") == true)
            #expect(f.controlFiles(prefix: "started-2.1.0-").count == 1)

            let state = f.loadState()
            #expect(state.quarantined.keys.contains("2.1.0@\(badHash)"))
            #expect(state.lastKnownGood == v("2.0.0"))
            #expect(supervisor.installedVersions().map(\.version.rawValue) == ["2.1.0", "2.0.0"])

            // 之后的冷启动直接用好版本，不会再碰被隔离的 2.1.0。
            supervisor.detach()
            try await supervisor.stop()
            let next = f.makeSupervisor { $0.startupTimeout = 1.5 }
            try await next.ensureRunning()
            #expect(next.status.version == v("2.0.0"))
            #expect(f.controlFiles(prefix: "started-2.1.0-").count == 1)
            try await next.stop()
        }
    }

    @Test func successfulUpdateSwitchesVersionAndCleanupKeepsProtectedOnes() async throws {
        try await withFixture { f in
            try f.publishBundled(version: "2.0.0")
            let supervisor = f.makeSupervisor { $0.retainedVersionCount = 1 }
            try await supervisor.ensureRunning()
            let oldPID = try #require(supervisor.status.pid)

            try f.publishBundled(version: "2.1.0")
            #expect(try await supervisor.updateCore(from: .bundled)
                    == .updated(from: v("2.0.0"), to: v("2.1.0")))
            #expect(supervisor.status.version == v("2.1.0"))
            #expect(supervisor.status.pid != oldPID)
            #expect(await coreSupEventually { !f.isAlive(oldPID) })
            #expect(supervisor.status.lastKnownGoodVersion == v("2.1.0"))
            // updateCore 末尾已清理闲置版本：运行中的 2.1.0 保留，2.0.0 被清掉。
            #expect(supervisor.installedVersions().map(\.version.rawValue) == ["2.1.0"])

            // 再装同一份：unchanged；更老的版本需要显式允许降级。
            #expect(try await supervisor.updateCore(from: .bundled) == .unchanged(version: v("2.1.0")))
            try f.publishBundled(version: "1.9.0")
            let refused = await coreSupCapture { _ = try await supervisor.updateCore(from: .bundled) }
            #expect(coreSupCaseName(refused) == "notNewer")
            #expect(supervisor.status.version == v("2.1.0"))
            #expect(try await supervisor.updateCore(from: .bundled, allowDowngrade: true)
                    == .updated(from: v("2.1.0"), to: v("1.9.0")))
            supervisor.detach()
            try await supervisor.stop()
        }
    }

    @Test func updateWithUnprobeableVersionLeavesTheRunningCoreUntouched() async throws {
        try await withFixture { f in
            try f.publishBundled(version: "2.0.0")
            let supervisor = f.makeSupervisor()
            try await supervisor.ensureRunning()
            let pid = try #require(supervisor.status.pid)

            try f.publishBundled(version: "2.1.0", mode: "bad_version")
            let error = await coreSupCapture { _ = try await supervisor.updateCore(from: .bundled) }
            #expect(coreSupCaseName(error) == "versionProbeFailed")
            #expect(f.isAlive(pid))
            #expect(supervisor.status.pid == pid)
            #expect(supervisor.installedVersions().map(\.version.rawValue) == ["2.0.0"])
            supervisor.detach()
            try await supervisor.stop()
        }
    }

    @Test func coldStartFallsBackFromABrokenNewestVersion() async throws {
        try await withFixture { f in
            let installer = f.makeSupervisor()
            try f.publishBundled(version: "2.0.0")
            _ = try await installer.installCore(from: .bundled)
            let brokenHash = try f.publishBundled(version: "2.1.0", mode: "crash_on_start")
            _ = try await installer.installCore(from: .bundled)

            let supervisor = f.makeSupervisor()
            try await supervisor.ensureRunning()                 // 版本号最高的 2.1.0 先试，失败后回退
            #expect(supervisor.status.version == v("2.0.0"))
            #expect(f.loadState().quarantined.keys.contains("2.1.0@\(brokenHash)"))
            #expect(f.controlFiles(prefix: "started-2.1.0-").count == 1)

            // 被隔离的版本只作为最后手段：下次冷启动不再优先尝试它。
            supervisor.detach()
            try await supervisor.stop()
            let next = f.makeSupervisor()
            try await next.ensureRunning()
            #expect(next.status.version == v("2.0.0"))
            #expect(f.controlFiles(prefix: "started-2.1.0-").count == 1)
            try await next.stop()
        }
    }

    // MARK: - 篡改 / 策略收紧 → 回退到内置核心

    @Test func tamperedPrivateCopyIsDetectedAndRepairedFromTheBundledCore() async throws {
        try await withFixture { f in
            let sourceHash = try f.publishBundled(version: "2.0.0")
            let supervisor = f.makeSupervisor()
            try await supervisor.ensureRunning()
            supervisor.detach()
            try await supervisor.stop()

            // 私有目录里的副本被改动（manifest 未动）。
            let copy = f.root.appendingPathComponent("versions/2.0.0/ezswitch-core")
            #expect(chmod(copy.path, 0o700) == 0)
            try CoreSupTools.flipByte(in: copy)
            #expect(chmod(copy.path, 0o500) == 0)
            #expect(try CoreFileChecks.sha256(of: copy) != sourceHash)

            let next = f.makeSupervisor()
            try await next.ensureRunning()                        // 完整性失败 → 用内置核心重装 → 再启动
            #expect(next.status.phase == .running)
            #expect(try CoreFileChecks.sha256(of: copy) == sourceHash, "副本已按内置核心修复")
            #expect(f.logs.lines.contains { $0.contains("启动失败，尝试回退") })
            try await next.stop()
        }
    }

    @Test func tighteningToBundledOnlyRefusesPreviouslyInstalledLocalCore() async throws {
        try await withFixture { f in
            // 放宽的策略 + 假校验器：先把一个「本地文件」装进私有目录（版本号更高，优先级最高）。
            let outside = f.base.appendingPathComponent("outside", isDirectory: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            let local = outside.appendingPathComponent("ezswitch-core")
            try FileManager.default.copyItem(at: try CoreSupBuilder.core(version: "9.0.0"), to: local)
            let permissive = f.makeSupervisor(policy: .requirement("anchor apple"),
                                              verifier: CoreSupPermissiveVerifier())
            let installed = try await permissive.installCore(from: .localFile(local))
            #expect(installed.source == .local)

            // 改用 bundledOnly：9.0.0 不再允许启动，且从未被执行；回退到内置的 2.0.0。
            try f.publishBundled(version: "2.0.0")
            let strict = f.makeSupervisor()
            try await strict.ensureRunning()
            #expect(strict.status.version == v("2.0.0"))
            #expect(f.controlFiles(prefix: "started-9.0.0-").isEmpty)
            #expect(f.versionProcesses().count == 1)
            try await strict.stop()
        }
    }

    // MARK: - 健康监控

    @Test func monitorRestartsACrashedCoreThenGivesUpAfterTheLimit() async throws {
        try await withFixture { f in
            try f.publishBundled(version: "2.0.0", mode: "crash_after_ready")   // 就绪 0.5s 后崩溃
            let supervisor = f.makeSupervisor {
                $0.monitorInterval = 0.1
                $0.autoRestartBackoff = 0.05
                $0.maxAutoRestarts = 1
                $0.stableAfter = 600
            }
            try await supervisor.ensureRunning()
            #expect(supervisor.status.phase == .running)

            #expect(await coreSupEventually(timeout: 15) { supervisor.status.phase == .failed })
            #expect(supervisor.status.lastError?.contains("停止重试") == true)
            #expect(f.controlFiles(prefix: "started-2.0.0-").count == 2, "崩溃后自动重启了 1 次，然后放弃")
            supervisor.detach()
            #expect(f.versionProcesses().isEmpty)
        }
    }
}
