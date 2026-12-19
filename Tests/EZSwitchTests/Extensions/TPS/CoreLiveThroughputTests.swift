import Combine
import Foundation
import Testing
@testable import EZSwitch

/// 核心无界面采样、前端镜像与每账户显示偏好的分离。
@Suite("TPS core / frontend split", .serialized)
@MainActor
struct CoreLiveThroughputTests {

    private func temporaryUsage() throws -> (UsageStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return (UsageStore(url: directory.appendingPathComponent("usage.sqlite")), directory)
    }

    private func startedCore(_ usage: UsageStore, now: Date) async -> TPSCore {
        let core = TPSCore(installsGlobalMeter: false)
        await withCheckedContinuation { continuation in
            core.start(usage: usage, now: now) { continuation.resume() }
        }
        return core
    }

    private func date(_ seconds: Int) -> Date { Date(timeIntervalSince1970: Double(seconds)) }

    private func suite() -> (UserDefaults, String) {
        let name = "EZSwitchTests.tps.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    // MARK: - 核心采样（无 GUI）

    @Test func coreSamplesWithoutAnyFrontendObject() async throws {
        let (usage, directory) = try temporaryUsage()
        defer { try? FileManager.default.removeItem(at: directory) }
        let core = await startedCore(usage, now: date(6_000))
        let monitor = try #require(core.monitor)

        // 前端从未创建（没有 TPSExtension / TPSMirror / 状态栏项），流式输出照常入账。
        var stream = ActivityThroughput.Stream(monitor: monitor.meter)
        stream.observe(cumulative: 30, second: 6_001)
        stream.observe(cumulative: 50, second: 6_005)

        let activity = ActivityStore(notificationCenter: NotificationCenter())
        activity.start(ActivityRequestStart(requestID: UUID(), route: "a", routeName: "a", endpoint: "chat",
                                            method: "POST", startedAt: date(6_000)))
        let live = core.snapshot(usage: usage, activity: activity, now: date(6_010))
        #expect(live.rolling?.output == 50)
        #expect(live.concurrent == 1)
        #expect(!live.historyError)
        #expect(live.samples.count == 60)
    }

    @Test func rollingReadingRefreshesEveryTwoSecondsEvenWhenSnapshotsAreEverySecond() async throws {
        let (usage, directory) = try temporaryUsage()
        defer { try? FileManager.default.removeItem(at: directory) }
        let core = await startedCore(usage, now: date(6_000))
        let monitor = try #require(core.monitor)
        let activity = ActivityStore(notificationCenter: NotificationCenter())

        _ = core.snapshot(usage: usage, activity: activity, now: date(6_010))
        monitor.meter.addSecond(6_010, output: 7)
        // 6011 与 6010 同属一个 2 秒档，读数不变；6012 才把 6010 秒的事件计入。
        #expect(core.snapshot(usage: usage, activity: activity, now: Date(timeIntervalSince1970: 6_011.4)).rolling?.output == 0)
        #expect(core.snapshot(usage: usage, activity: activity, now: date(6_012)).rolling?.output == 7)
    }

    @Test func snapshotBeforeHistoryIsRestoredReportsNoReadingInsteadOfZero() throws {
        let (usage, directory) = try temporaryUsage()
        defer { try? FileManager.default.removeItem(at: directory) }
        let core = TPSCore(installsGlobalMeter: false)
        let live = core.snapshot(usage: usage, activity: ActivityStore(notificationCenter: NotificationCenter()),
                                 now: date(6_000))
        #expect(core.isRunning)
        #expect(live.rolling == nil)
        #expect(live.samples.isEmpty)
    }

    @Test func startIsIdempotentAndStopReleasesTheGlobalMeter() async throws {
        let (usage, directory) = try temporaryUsage()
        defer { try? FileManager.default.removeItem(at: directory) }
        let core = TPSCore(installsGlobalMeter: true)
        let first = core.start(usage: usage, now: date(6_000))
        #expect(core.start(usage: usage, now: date(6_000)) === first)
        #expect(ActivityThroughput.current === first.meter)
        core.stop()
        #expect(!core.isRunning)
        #expect(ActivityThroughput.current !== first.meter)
    }

    // MARK: - 前端镜像

    @Test func mirrorTracksCoreFramesAndNotifiesOnlyOnChange() {
        let source = CoreLiveMirror()
        let mirror = TPSMirror(source: source)
        #expect(!mirror.isConnected && mirror.rolling == nil && mirror.samples.isEmpty)
        var changes = 0
        let subscription = mirror.changes.sink { changes += 1 }
        defer { subscription.cancel() }

        let live = CoreLiveThroughput(concurrent: 2, rolling: .init(input: 10, output: 20),
                                      samples: [.init(minute: 99, input: 3, output: 4)], historyError: false)
        let core = UUID()
        func frame(_ sequence: Int, _ throughput: CoreLiveThroughput?) -> CoreLiveSnapshot {
            CoreLiveSnapshot(coreID: core, sequence: sequence, generatedAt: Date(),
                             activity: .empty(), throughput: throughput)
        }
        CoreLive.accept(frame(1, live), into: source)
        #expect(mirror.isConnected && mirror.concurrent == 2)
        #expect(mirror.rolling == UsageStore.SecondTotals(input: 10, output: 20))
        #expect(mirror.samples == [ActivityThroughput.Sample(minute: 99, input: 3, output: 4)])
        #expect(changes == 1)

        CoreLive.accept(frame(2, live), into: source)   // 内容相同：不触发界面刷新
        #expect(changes == 1)

        var busier = live
        busier.concurrent = 5
        CoreLive.accept(frame(3, busier), into: source)
        #expect(mirror.concurrent == 5 && changes == 2)

        CoreLive.accept(frame(4, nil), into: source)    // 核心没有吞吐数据
        #expect(!mirror.isConnected && mirror.rolling == nil && mirror.samples.isEmpty)
    }

    @Test func mirrorStartsFromTheFrameAlreadyHeld() {
        let source = CoreLiveMirror()
        source.accept(CoreLiveSnapshot(coreID: UUID(), sequence: 1, activity: .empty(),
                                       throughput: .init(concurrent: 4, rolling: nil, samples: [], historyError: true)))
        let mirror = TPSMirror(source: source)
        #expect(mirror.isConnected && mirror.concurrent == 4 && mirror.historyError)
    }

    @Test func coreSnapshotCrossesTheWireIntoTheFrontendMirror() async throws {
        let (usage, directory) = try temporaryUsage()
        defer { try? FileManager.default.removeItem(at: directory) }
        let core = await startedCore(usage, now: date(6_000))
        let monitor = try #require(core.monitor)
        monitor.meter.recordUsage(UsageTokens(input: 900, output: 90), started: date(6_001),
                                  performance: nil, ended: date(6_005))
        let throughput = core.snapshot(usage: usage, activity: ActivityStore(notificationCenter: NotificationCenter()),
                                       now: date(6_010))
        let sent = CoreLive.makeSnapshot(activity: .empty(), throughput: throughput)
        let data = try CoreLiveSnapshot.makeEncoder().encode(sent)
        let received = try CoreLiveSnapshot.makeDecoder().decode(CoreLiveSnapshot.self, from: data)

        let source = CoreLiveMirror()
        let mirror = TPSMirror(source: source)
        CoreLive.accept(received, into: source)
        #expect(mirror.rolling == UsageStore.SecondTotals(input: 900, output: 90))
        #expect(mirror.samples.count == 60)
    }

    // MARK: - 每账户显示偏好

    @Test func displayPreferenceDefaultsOffAndPersistsPerUserDefaults() {
        let (defaults, name) = suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let preference = TPSDisplayPreference(defaults: defaults)
        #expect(!preference.isShown)
        preference.setShown(true)
        #expect(preference.isShown)
        #expect(defaults.bool(forKey: TPSDisplayPreference.defaultsKey))
        #expect(TPSDisplayPreference(defaults: defaults).isShown)

        let (other, otherName) = suite()
        defer { other.removePersistentDomain(forName: otherName) }
        #expect(!TPSDisplayPreference(defaults: other).isShown)
    }

    @Test func legacyConfigFlagMigratesOnceAndNeverOverridesAChoice() {
        let (defaults, name) = suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let fresh = TPSDisplayPreference(defaults: defaults)
        fresh.migrateLegacy(false)
        #expect(!fresh.isShown && defaults.object(forKey: TPSDisplayPreference.defaultsKey) == nil)
        fresh.migrateLegacy(true)
        #expect(fresh.isShown)

        fresh.setShown(false)
        fresh.migrateLegacy(true)
        #expect(!fresh.isShown)
    }

    private func frontendMirror() -> ConfigStore {
        ConfigStore(remoteRequest: { _, _, _ in Data() },
                    usageStore: UsageStore(remoteRequest: { _, _, _ in Data() }))
    }

    @Test func legacyMigrationUsesFirstValidSnapshotBeforeOrAfterStartup() {
        let store = frontendMirror()
        let (defaults, name) = suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let early = TPSDisplayPreference(defaults: defaults)
        early.migrateLegacyWhenReady(in: store)
        var config = AppConfig()
        config.extensions.tpsEnabled = true
        config.port = 0
        store.acceptCoreSnapshot(.init(config: config, revision: 1), port: 8788)
        #expect(store.configLoadError != nil)
        #expect(defaults.object(forKey: TPSDisplayPreference.defaultsKey) == nil)
        config.port = 8788
        store.acceptCoreSnapshot(.init(config: config, revision: 2), port: 8788)
        #expect(early.isShown)
        let (other, otherName) = suite()
        defer { other.removePersistentDomain(forName: otherName) }
        let late = TPSDisplayPreference(defaults: other)
        late.migrateLegacyWhenReady(in: store)
        #expect(late.isShown)
    }

    @Test func legacyMigrationDoesNotOverrideChoiceMadeBeforeSnapshot() {
        let store = frontendMirror()
        let (defaults, name) = suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let preference = TPSDisplayPreference(defaults: defaults)
        preference.migrateLegacyWhenReady(in: store)
        preference.setShown(false)
        var config = AppConfig()
        config.extensions.tpsEnabled = true
        store.acceptCoreSnapshot(.init(config: config, revision: 1), port: 8788)
        #expect(!preference.isShown)
    }

    @Test func legacyMigrationIgnoresLaterUpdatesAndReconnects() {
        let store = frontendMirror()
        let (defaults, name) = suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let preference = TPSDisplayPreference(defaults: defaults)
        preference.migrateLegacyWhenReady(in: store)
        var config = AppConfig()
        store.acceptCoreSnapshot(.init(config: config, revision: 1), port: 8788)
        config.extensions.tpsEnabled = true
        store.acceptCoreSnapshot(.init(config: config, revision: 2), port: 8788)
        store.disconnectCore()
        store.acceptCoreSnapshot(.init(config: config, revision: 3), port: 8788)
        #expect(!preference.isShown)
        #expect(defaults.object(forKey: TPSDisplayPreference.defaultsKey) == nil)
    }

    @Test func displayPreferenceDoesNotTouchSharedConfigOrCoreSampling() async throws {
        let (defaults, name) = suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = ExtensionSettings()
        let before = settings
        let preference = TPSDisplayPreference(defaults: defaults)
        preference.setShown(true)
        preference.setShown(false)
        #expect(settings == before)

        // 偏好为关闭时核心照常采样。
        let (usage, directory) = try temporaryUsage()
        defer { try? FileManager.default.removeItem(at: directory) }
        let core = await startedCore(usage, now: date(6_000))
        let monitor = try #require(core.monitor)
        monitor.meter.addSecond(6_005, output: 12)
        let live = core.snapshot(usage: usage, activity: ActivityStore(notificationCenter: NotificationCenter()),
                                 now: date(6_010))
        #expect(!preference.isShown)
        #expect(live.rolling?.output == 12)
    }

    @Test func externalDefaultsChangesReachThePreference() async throws {
        let (defaults, name) = suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let preference = TPSDisplayPreference(defaults: defaults)
        defaults.set(true, forKey: TPSDisplayPreference.defaultsKey)
        for _ in 0..<50 where !preference.isShown { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(preference.isShown)
    }

    // MARK: - 组合点

    @Test func coreEntryPointsStartSamplingAndProduceAFullSnapshot() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        defer { TPSCore.shared.stop() }
        let store = ConfigStore(configURL: directory.appendingPathComponent("config.json"))

        #expect(!TPSCore.shared.isRunning)
        CoreLive.start(store: store)
        #expect(TPSCore.shared.isRunning)
        let monitor = TPSCore.shared.monitor
        CoreLive.start(store: store)                      // 幂等
        #expect(TPSCore.shared.monitor === monitor)

        let snapshot = CoreLive.snapshot(store: store)
        #expect(snapshot.throughput != nil)
        #expect(snapshot.activity.capacity == ActivityStore.defaultCapacity)
        #expect(snapshot.schemaVersion == CoreLiveSnapshot.currentSchemaVersion)
        let next = CoreLive.snapshot(store: store)
        #expect(next.sequence == snapshot.sequence + 1 && next.coreID == snapshot.coreID)
    }
}
