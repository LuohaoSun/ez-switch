import Foundation
import Testing
@testable import EZSwitch

// 会话切换目标的行为测试：全部使用替身（MockCoreServer / 记录型控制器），不开 socket、不启动进程、
// 不读写真实用户配置；端口只是数字，从不监听，也不使用 8788。

@MainActor
private final class PortBoundController: CoreProcessControlling {
    let port: Int
    private let log: Recorder<String>
    var stopError: Error?
    var onStop: (() -> Void)?

    init(port: Int, log: Recorder<String>) {
        self.port = port
        self.log = log
    }

    func ensureRunning() async throws { log.append("ensure:\(port)") }
    func restart() async throws { log.append("restart:\(port)") }

    func stop() async throws {
        log.append("stop:\(port)")
        onStop?()
        if let stopError { throw stopError }
    }

    func update() async throws -> String {
        log.append("update:\(port)")
        return ""
    }

    func detach() { log.append("detach:\(port)") }
}

private struct StopFailure: LocalizedError {
    var errorDescription: String? { "进程没有退出" }
}

@MainActor
private final class SwitchHarness {
    let fixture: CoreAuthFixture
    let server: MockCoreServer
    let session: CoreSession
    let log = Recorder<String>()
    private(set) var controllers: [Int: PortBoundController] = [:]
    private(set) var createdPorts: [Int] = []

    init(credentials: CoreCredentialProviding? = nil) throws {
        let fixture = CoreAuthFixture()
        let server = MockCoreServer(service: try CoreAuthService(directory: fixture.hostDirectory))
        server.setHealth(MockCoreServer.healthJSON(port: 39001))
        var configuration = CoreSessionConfiguration()
        configuration.healthInterval = 3600
        self.fixture = fixture
        self.server = server
        self.session = CoreSession(
            transport: CoreTransport(httpClient: server),
            credentials: credentials ?? StubCredentials(server.credential),
            configuration: configuration,
            sleep: { _ in try await Task.sleep(nanoseconds: 3_600_000_000_000) })
    }

    func installControllers() {
        session.installProcessController { [self] (port: Int) -> CoreProcessControlling? in
            createdPorts.append(port)
            let controller = PortBoundController(port: port, log: log)
            controllers[port] = controller
            return controller
        }
    }

    func announce(port: Int) { server.setHealth(MockCoreServer.healthJSON(port: port)) }

    func waitConnected(port: Int) async -> Bool {
        await eventually { session.connected && session.port == port && session.state == .connected }
    }
}

@MainActor
private func withPreferences(_ body: (CorePreferences) async throws -> Void) async throws {
    let suite = "ezs-core-switch-test-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    try await body(CorePreferences(defaults: defaults))
}

@Suite("Core session target switching")
struct CoreSessionSwitchTests {
    @MainActor @Test func changingLocalPortStopsOldControllerFirstThenRebuildsOnNewPort() async throws {
        let h = try SwitchHarness()
        defer { h.session.shutdown() }
        h.installControllers()
        try await withPreferences { prefs in
            prefs.choose(mode: .local, port: 39001)
            h.session.select(mode: .local, port: 39001)
            #expect(await h.waitConnected(port: 39001))
            h.controllers[39001]?.onStop = { [server = h.server] in
                server.setHealth(MockCoreServer.healthJSON(port: 39002))
            }

            let applied = await CoreSettingsCommands.apply(mode: .local, port: 39002, preferences: prefs,
                                                           session: h.session)

            #expect(applied)
            #expect(prefs.mode == .local && prefs.port == 39002)
            #expect(await h.waitConnected(port: 39002))
            #expect(h.log.values == ["ensure:39001", "stop:39001", "ensure:39002"])
            #expect(h.createdPorts == [39001, 39002])
            #expect(h.server.seen(path: CoreAPI.healthPath).last?.port == 39002)
        }
    }

    @MainActor @Test func failedStopKeepsOriginalTargetAndPreferences() async throws {
        let h = try SwitchHarness()
        defer { h.session.shutdown() }
        h.installControllers()
        try await withPreferences { prefs in
            prefs.choose(mode: .local, port: 39001)
            h.session.select(mode: .local, port: 39001)
            #expect(await h.waitConnected(port: 39001))
            h.controllers[39001]?.stopError = StopFailure()

            let applied = await CoreSettingsCommands.apply(mode: .connect, port: 39002, preferences: prefs,
                                                           session: h.session)

            #expect(!applied)
            #expect(prefs.mode == .local && prefs.port == 39001)
            #expect(h.session.mode == .local && h.session.port == 39001)
            #expect(h.createdPorts == [39001])
            #expect(await eventually {
                h.log.values.count == 3 && h.session.state == .connected && h.session.message.contains("进程没有退出")
            })
            #expect(h.log.values == ["ensure:39001", "stop:39001", "ensure:39001"])
        }
    }

    @MainActor @Test func leavingLocalForConnectStopsHostedCoreAndNeverStartsAnother() async throws {
        let h = try SwitchHarness()
        defer { h.session.shutdown() }
        h.installControllers()
        h.session.select(mode: .local, port: 39001)
        #expect(await h.waitConnected(port: 39001))
        h.controllers[39001]?.onStop = { [server = h.server] in
            server.setHealth(MockCoreServer.healthJSON(port: 39002))
        }

        #expect(await h.session.switchTarget(mode: .connect, port: 39002))
        #expect(await h.waitConnected(port: 39002))
        h.session.restart()
        h.session.update()
        h.session.stop()
        h.session.retry()
        #expect(await h.waitConnected(port: 39002))

        #expect(h.session.mode == .connect)
        #expect(h.createdPorts == [39001])
        #expect(h.log.values == ["ensure:39001", "stop:39001"])
    }

    @MainActor @Test func selectAlsoStopsHostedCoreBeforeSwitching() async throws {
        let h = try SwitchHarness()
        defer { h.session.shutdown() }
        h.installControllers()
        h.session.select(mode: .local, port: 39001)
        #expect(await h.waitConnected(port: 39001))
        h.controllers[39001]?.onStop = { [server = h.server] in
            server.setHealth(MockCoreServer.healthJSON(port: 39002))
        }

        h.session.select(mode: .local, port: 39002)

        #expect(await h.waitConnected(port: 39002))
        #expect(h.log.values == ["ensure:39001", "stop:39001", "ensure:39002"])
    }

    @MainActor @Test func connectModeNeverCreatesOrStartsAController() async throws {
        let h = try SwitchHarness()
        defer { h.session.shutdown() }
        h.installControllers()

        h.session.select(mode: .connect, port: 39001)
        #expect(await h.waitConnected(port: 39001))
        h.session.restart()
        h.session.update()
        h.session.stop()

        #expect(h.createdPorts.isEmpty)
        #expect(h.log.values.isEmpty)
    }

    @MainActor @Test func choosingLocalAfterProbeDoesNotStopAnythingAndBindsNewPort() async throws {
        let h = try SwitchHarness()
        defer { h.session.shutdown() }
        h.installControllers()
        h.session.select(mode: .connect, port: 39001)
        #expect(await h.waitConnected(port: 39001))
        h.announce(port: 39002)

        #expect(await h.session.switchTarget(mode: .local, port: 39002))

        #expect(await h.waitConnected(port: 39002))
        #expect(h.log.values == ["ensure:39002"])
        #expect(h.createdPorts == [39002])
    }

    @MainActor @Test func missingCredentialsAreReportedSeparatelyFromNoCoreFound() async throws {
        let missing = StubCredentials { _, _ in throw CoreCredentialError.missing("认证目录尚不存在") }
        let h = try SwitchHarness(credentials: missing)
        defer { h.session.shutdown() }
        h.installControllers()

        h.session.select(mode: .connect, port: 39001)

        #expect(await eventually { h.session.credentialsMissing && !h.session.busy })
        // 自动重连用语统一，并且会话处于“失败”而非已停止。
        #expect(h.session.message.contains("秒后自动重连"))
        #expect(CoreStatusPresentation.failed(in: h.session.state))
        let stage = CoreFirstRunGuide.stage(
            hasChosenMode: false, probeStarted: true, connected: false, busy: false, version: "",
            credentialsMissing: h.session.credentialsMissing)
        #expect(stage == .credentialsMissing)
        #expect(CoreFirstRunGuide.stage(
            hasChosenMode: false, probeStarted: true, connected: false, busy: false, version: "") == .notFound)
        #expect(h.createdPorts.isEmpty)
    }

    @MainActor @Test func managedHooksStayOnTheirPortAndOnlyShutDownTheVerifiedProcess() async throws {
        let fixture = CoreAuthFixture()
        let server = MockCoreServer(service: try CoreAuthService(directory: fixture.hostDirectory))
        let context = CoreProcessContext(version: try #require(CoreVersion("2.0.0")), pid: 4242)
        let hooks = CoreFrontendSupervision.makeHooks(
            credentials: StubCredentials(server.credential), port: { 39001 }, httpClient: server)

        server.setHealth(#"{"status":"ok","version":"2.0.0","pid":7,"port":39001}"#)
        try await hooks.requestShutdown(context)
        #expect(server.seen(path: CoreAPI.shutdownPath).isEmpty)
        #expect(await hooks.healthCheck(context) == false)

        server.setHealth(#"{"status":"ok","version":"2.0.0","pid":4242,"port":39001}"#)
        #expect(await hooks.healthCheck(context))
        try? await hooks.requestShutdown(context)
        #expect(server.seen(path: CoreAPI.shutdownPath).count == 1)
        #expect(Set(server.seen.compactMap(\.port)) == [39001])
    }

    @MainActor @Test func defaultControllerLaunchesOnTheGivenPort() async throws {
        let credentials = StubCredentials { _, _ in throw CoreCredentialError.missing("test") }
        try await withPreferences { prefs in
            let session = CoreSession(transport: CoreTransport(), credentials: credentials)
            let made = CoreFrontendBootstrap.makeDefaultController(
                session: session, preferences: prefs, credentials: credentials, port: 39003)
            let controller = try #require(made as? CoreSupervisorController)
            #expect(controller.supervisor.configuration.launchEnvironment["EZSWITCH_PORT"] == "39003")
        }
    }
}
