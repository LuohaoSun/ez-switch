import Foundation
import SQLite3
import Testing
@testable import EZSwitch

/// 用量远程化：前端 `UsageStore(remote:)` 经 `POST /api/v1/usage/...` 转发，核心 `CoreUsageAPI.handle` 独占 SQLite。
/// 这里用环回闭包代替真实传输，不碰真实数据与端口。
@Suite("Core usage remote")
struct CoreUsageTests {

    // MARK: - 夹具

    /// 把前端请求直接交给核心 handler 的环回传输，并记录每次调用。
    private final class Loopback: @unchecked Sendable {
        let core: UsageStore
        private let lock = NSLock()
        private var log: [(path: String, method: String)] = []
        /// true：错误体以 200 返回（传输层不按状态码抛错）；false：以 `TransportFailure` 抛出。
        let returnsErrorBodies: Bool

        init(core: UsageStore, returnsErrorBodies: Bool = true) {
            self.core = core
            self.returnsErrorBodies = returnsErrorBodies
        }

        struct TransportFailure: Error, Equatable { var status: Int }

        var calls: [(path: String, method: String)] {
            lock.lock(); defer { lock.unlock() }
            return log
        }

        private func note(_ path: String, _ method: String) {
            lock.lock(); defer { lock.unlock() }
            log.append((path, method))
        }

        var request: UsageStore.RemoteRequest {
            { [self] path, method, body in
                note(path, method)
                do {
                    return try await CoreUsageAPI.handle(path: path, body: body ?? Data(), store: core)
                } catch {
                    let response = CoreUsageAPI.errorResponse(for: error)
                    if returnsErrorBodies { return response.body }
                    throw TransportFailure(status: response.status)
                }
            }
        }

        func makeRemote(center: NotificationCenter = NotificationCenter()) -> UsageStore {
            UsageStore(remoteRequest: request, notificationCenter: center)
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func makeDatabaseURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("core-usage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("usage.sqlite")
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private var dayStart: Date { Calendar.current.startOfDay(for: Date()) }

    private func record(at timestamp: Date, route: String = "route-1", provider: String = "OpenAI",
                        model: String = "gpt-4o", outcome: String = "success", input: Int? = 100,
                        output: Int? = 40, cachedInput: Int? = nil,
                        performance: UsagePerformance? = nil) -> UsageRecord {
        UsageRecord(requestID: UUID(), timestamp: timestamp, routeID: route, routeName: "Name \(route)",
                    remoteID: "remote-1", provider: provider, model: model, endpoint: "chat",
                    attempt: 1, status: outcome == "success" ? 200 : 500, outcome: outcome, durationMS: 2500,
                    tokens: UsageTokens(input: input, output: output, cachedInput: cachedInput),
                    performance: performance,
                    request: RequestShape(bodyBytes: 512, messageCount: 3, reasoningBlocks: 0))
    }

    private var streamingPerformance: UsagePerformance {
        UsagePerformance(streaming: true, ttftMS: 300, requestTTFTMS: 500, generationMS: 2000,
                         outputDeltaCount: 40,
                         breakdown: TTFTBreakdown(preparationMS: 10, connectionMS: 40, uploadMS: 20,
                                                  responseWaitMS: 200, firstOutputMS: 30))
    }

    /// 核心侧写入的一组覆盖多路由/多供应商/失败/缓存/流式性能的记录。
    private func seed(_ core: UsageStore, at base: Date) async throws {
        core.record(record(at: base.addingTimeInterval(60), cachedInput: 30, performance: streamingPerformance))
        core.record(record(at: base.addingTimeInterval(120), route: "route-2", provider: "Anthropic",
                           model: "claude", input: 200, output: 80, cachedInput: 0,
                           performance: streamingPerformance))
        core.record(record(at: base.addingTimeInterval(7200), route: "route-2", provider: "Anthropic",
                           model: "claude", outcome: "failed", input: nil, output: nil))
        core.record(record(at: base.addingTimeInterval(7300), input: 10, output: 5))
        try await core.flush()
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    private func recentMinutes(_ store: UsageStore, now: Date) async throws -> [Int: UsageStore.MinuteTotals] {
        try await withCheckedThrowingContinuation { continuation in
            store.loadRecentMinutes(endingAt: now) { continuation.resume(with: $0) }
        }
    }

    // MARK: - 路由

    @Test
    func routesAreNamespacedAndParsedLeniently() {
        #expect(CoreUsageRoute.method == "POST")
        #expect(CoreUsageRoute.allCases.allSatisfy { $0.path.hasPrefix("/api/v1/usage/") })
        #expect(Set(CoreUsageAPI.paths).count == CoreUsageRoute.allCases.count)
        #expect(CoreUsageRoute(path: "/api/v1/usage/snapshot") == .snapshot)
        #expect(CoreUsageRoute(path: "/api/v1/usage/snapshot/") == .snapshot)
        #expect(CoreUsageRoute(path: "/api/v1/usage/export-csv?x=1") == .exportCSV)
        #expect(CoreUsageRoute(path: "/api/v1/usage/") == nil)
        #expect(CoreUsageRoute(path: "/api/v1/usage/nope") == nil)
        #expect(CoreUsageRoute(path: "/api/v2/usage/snapshot") == nil)
        #expect(CoreUsageRoute(path: "/api/v1/usage/snapshot/extra") == nil)
        #expect(CoreUsageAPI.handles(path: "/api/v1/usage/clear"))
        #expect(!CoreUsageAPI.handles(path: "/api/v1/config"))
    }

    // MARK: - 查询转发（与本地结果逐项一致）

    @Test
    func snapshotMatchesLocalForEveryGroupingAndHourlyFlag() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let core = UsageStore(url: url)
        let base = dayStart
        try await seed(core, at: base)
        let loopback = Loopback(core: core)
        let remote = loopback.makeRemote()

        for grouping in UsageGrouping.allCases {
            for hourly in [false, true] {
                let expected = try await core.snapshot(from: base, to: base.addingTimeInterval(86_400),
                                                       grouping: grouping, includeHourly: hourly)
                let actual = try await remote.snapshot(from: base, to: base.addingTimeInterval(86_400),
                                                       grouping: grouping, includeHourly: hourly)
                #expect(actual == expected)
                #expect(actual.totals.attempts == 4)
                #expect(hourly ? !actual.hours.isEmpty : actual.hours.isEmpty)
            }
        }
        #expect(loopback.calls.allSatisfy { $0.method == "POST" && $0.path == "/api/v1/usage/snapshot" })
    }

    @Test
    func performanceSnapshotMatchesLocal() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let core = UsageStore(url: url)
        let base = dayStart
        try await seed(core, at: base)
        let remote = Loopback(core: core).makeRemote()

        for grouping in UsageGrouping.allCases {
            let expected = try await core.performanceSnapshot(from: base, to: base.addingTimeInterval(86_400),
                                                              grouping: grouping)
            let actual = try await remote.performanceSnapshot(from: base, to: base.addingTimeInterval(86_400),
                                                              grouping: grouping)
            #expect(actual == expected)
            #expect(actual.summary.attempts == 4)
            #expect(actual.summary.tpsSamples == 2)
            #expect(actual.summary.breakdown != nil)
        }
    }

    @Test
    func totalsMatchSnapshotTotalsLocallyAndRemotely() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let core = UsageStore(url: url)
        let base = dayStart
        try await seed(core, at: base)
        let remote = Loopback(core: core).makeRemote()

        let ranges: [(Date, Date)] = [
            (base, base.addingTimeInterval(86_400)),
            (base, base.addingTimeInterval(3600)),
            (base.addingTimeInterval(86_400), base),       // 倒置：空
            (base.addingTimeInterval(-86_400), base),      // 无数据
        ]
        for (from, to) in ranges {
            let viaSnapshot = try await core.snapshot(from: from, to: to, grouping: .route).totals
            let localTotals = try await core.totals(from: from, to: to)
            let remoteTotals = try await remote.totals(from: from, to: to)
            #expect(localTotals == viaSnapshot)
            #expect(remoteTotals == viaSnapshot)
        }
        let full = try await remote.totals(from: base, to: base.addingTimeInterval(86_400))
        #expect(full.attempts == 4)
        #expect(full.input == 310)
        #expect(full.failedAttempts == 1)
    }

    @Test
    func exportCSVMatchesLocal() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let core = UsageStore(url: url)
        let base = dayStart
        try await seed(core, at: base)
        let remote = Loopback(core: core).makeRemote()

        let expected = try await core.exportCSV(from: base, to: base.addingTimeInterval(86_400))
        let actual = try await remote.exportCSV(from: base, to: base.addingTimeInterval(86_400))
        #expect(actual == expected)
        #expect(actual.hasSuffix("\r\n"))
        #expect(actual.components(separatedBy: "\r\n").count == 4 + 2)
    }

    @Test
    func recentMinutesMatchLocal() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let core = UsageStore(url: url)
        let now = Date().addingTimeInterval(-5)
        core.record(record(at: now.addingTimeInterval(-40), performance: streamingPerformance))
        core.record(record(at: now.addingTimeInterval(-300), input: 7, output: 3))
        try await core.flush()
        let remote = Loopback(core: core).makeRemote()

        let expected = try await recentMinutes(core, now: now)
        let actual = try await recentMinutes(remote, now: now)
        #expect(actual == expected)
        #expect(!actual.isEmpty)
        #expect(actual.values.contains { !$0.seconds.isEmpty })
    }

    // MARK: - 清空、写入与通知

    @Test
    func clearForwardsToCoreAndNotifiesFrontend() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let coreCenter = NotificationCenter()
        let core = UsageStore(url: url, notificationCenter: coreCenter)
        let base = dayStart
        try await seed(core, at: base)

        let frontCenter = NotificationCenter()
        let remote = Loopback(core: core).makeRemote(center: frontCenter)
        let notified = Counter()
        let token = frontCenter.addObserver(forName: UsageStore.didChangeNotification, object: remote,
                                            queue: nil) { _ in notified.increment() }
        defer { frontCenter.removeObserver(token) }

        try await remote.clear()

        let afterClear = try await core.snapshot(from: base, to: base.addingTimeInterval(86_400), grouping: .route)
        #expect(afterClear.totals.attempts == 0)
        #expect(notified.count == 1)
    }

    @Test
    func recordIsIgnoredInRemoteModeButFlushForwards() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let core = UsageStore(url: url)
        let loopback = Loopback(core: core)
        let remote = loopback.makeRemote()
        #expect(remote.isRemote)
        #expect(!core.isRemote)

        remote.record(record(at: dayStart.addingTimeInterval(60)))
        remote.record(record(at: dayStart.addingTimeInterval(61)))
        try await remote.flush()

        let totals = try await core.totals(from: dayStart, to: dayStart.addingTimeInterval(86_400))
        #expect(totals.attempts == 0)
        #expect(loopback.calls.map(\.path) == ["/api/v1/usage/flush"])
    }

    @Test
    func notifyRemoteChangePostsStoreScopedNotification() async {
        let center = NotificationCenter()
        let remote = UsageStore(remoteRequest: { _, _, _ in Data() }, notificationCenter: center)
        let other = UsageStore(remoteRequest: { _, _, _ in Data() }, notificationCenter: center)
        let mine = Counter()
        let token = center.addObserver(forName: UsageStore.didChangeNotification, object: remote,
                                       queue: nil) { _ in mine.increment() }
        defer { center.removeObserver(token) }

        remote.notifyRemoteChange()
        other.notifyRemoteChange()
        #expect(mine.count == 1)
    }

    @Test
    @MainActor
    func menuSummaryFollowsRemoteStoreAfterChangeNotification() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let core = UsageStore(url: url)
        let center = NotificationCenter()
        let remote = Loopback(core: core).makeRemote(center: center)
        let summary = MenuUsageSummary(store: remote, coalesceInterval: 0, notificationCenter: center)

        summary.invalidate()
        await summary.waitForIdle()
        #expect(summary.todayTokens == 0)

        core.record(record(at: dayStart.addingTimeInterval(60), input: 10, output: 5))
        try await core.flush()
        remote.notifyRemoteChange()
        #expect(await waitUntil { summary.todayTokens == 15 })

        try await remote.clear()
        #expect(await waitUntil { summary.todayTokens == 0 })
    }

    // MARK: - 界面状态经远程 store

    @Test
    @MainActor
    func viewModelLoadsAndClearsThroughRemoteStore() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let core = UsageStore(url: url)
        try await seed(core, at: dayStart)
        let remote = Loopback(core: core).makeRemote()

        let usage = UsageViewModel(section: .usage)
        await usage.refresh(store: remote)
        #expect(usage.phase == .loaded)
        #expect(usage.snapshot.totals.attempts == 4)
        #expect(!usage.snapshot.hours.isEmpty)

        let performance = UsageViewModel(section: .performance)
        await performance.refresh(store: remote)
        #expect(performance.performancePhase == .loaded)
        #expect(performance.performanceSnapshot.summary.attempts == 4)

        await usage.clearHistory(store: remote)
        #expect(usage.actionError == nil)
        #expect(usage.isEmpty)
    }

    // MARK: - 错误

    @Test
    func unknownPathAndBadBodyAreRejectedWithStatus() async throws {
        let core = UsageStore(url: URL(fileURLWithPath: "/dev/null/unused.sqlite"))
        await #expect(throws: CoreUsageAPIError.notFound(path: "/api/v1/usage/nope")) {
            _ = try await CoreUsageAPI.handle(path: "/api/v1/usage/nope", body: Data(), store: core)
        }
        await #expect(throws: CoreUsageAPIError.badRequest("无法解析请求体")) {
            _ = try await CoreUsageAPI.handle(path: "/api/v1/usage/snapshot", body: Data("{".utf8), store: core)
        }
        await #expect(throws: CoreUsageAPIError.badRequest("时间必须是有限数值")) {
            _ = try await CoreUsageAPI.handle(path: "/api/v1/usage/totals",
                                              body: Data(#"{"from":"nan","to":1}"#.utf8), store: core)
        }
        #expect(CoreUsageAPI.errorResponse(for: CoreUsageAPIError.notFound(path: "/x")).status == 404)
        #expect(CoreUsageAPI.errorResponse(for: CoreUsageAPIError.badRequest("x")).status == 400)
    }

    @Test
    func snapshotRequestAcceptsMinimalHandWrittenBody() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let core = UsageStore(url: url)
        let base = dayStart
        try await seed(core, at: base)

        let body = Data(#"{"from":\#(base.timeIntervalSince1970),"to":\#(base.addingTimeInterval(86_400).timeIntervalSince1970)}"#.utf8)
        let data = try await CoreUsageAPI.handle(path: "/api/v1/usage/snapshot", body: body, store: core)
        let snapshot = try CoreUsageCodec.makeDecoder().decode(UsageSnapshot.self, from: data)
        #expect(snapshot.totals.attempts == 4)
        #expect(snapshot.hours.isEmpty)
        #expect(!snapshot.groups.isEmpty)
    }

    @Test
    func storeErrorsRoundTripWithoutLosingTheirType() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let seeded = UsageStore(url: url)
        seeded.record(record(at: dayStart.addingTimeInterval(60)))
        try await seeded.flush()

        var handle: OpaquePointer?
        #expect(sqlite3_open(url.path, &handle) == SQLITE_OK)
        sqlite3_exec(handle, "PRAGMA user_version = 3;", nil, nil, nil)
        sqlite3_close(handle)

        let core = UsageStore(url: url)
        for returnsBodies in [true, false] {
            let loopback = Loopback(core: core, returnsErrorBodies: returnsBodies)
            let remote = loopback.makeRemote()
            if returnsBodies {
                await #expect(throws: UsageStoreError.futureSchema(found: 3, supported: 2)) {
                    _ = try await remote.totals(from: dayStart, to: dayStart.addingTimeInterval(86_400))
                }
            } else {
                // 传输层按状态码抛错时原样透传，不被改写。
                await #expect(throws: Loopback.TransportFailure(status: 503)) {
                    _ = try await remote.totals(from: dayStart, to: dayStart.addingTimeInterval(86_400))
                }
            }
        }

        let envelope = CoreUsageAPI.errorResponse(for: UsageStoreError.sqlite(message: "boom", code: 5))
        #expect(envelope.status == 500)
        let decoded = try CoreUsageCodec.makeDecoder().decode(CoreUsageErrorBody.self, from: envelope.body)
        #expect(decoded.asError as? UsageStoreError == .sqlite(message: "boom", code: 5))
    }

    @Test
    func garbageResponseBecomesRemoteError() async {
        let remote = UsageStore(remoteRequest: { _, _, _ in Data("not json".utf8) })
        await #expect(throws: UsageStoreError.remote(message: "核心返回了无法解析的用量响应")) {
            _ = try await remote.totals(from: Date(), to: Date().addingTimeInterval(1))
        }
        // clear 的成功确认必须带 ok；错误体不会被当成成功。
        let failing = UsageStore(remoteRequest: { _, _, _ in
            CoreUsageAPI.errorResponse(for: UsageStoreError.sqlite(message: "x", code: 1)).body
        })
        await #expect(throws: UsageStoreError.sqlite(message: "x", code: 1)) {
            try await failing.clear()
        }
    }

    // MARK: - 本地路径保持原样

    @Test
    func localStoreStillOwnsDatabaseAndIgnoresRemotePlumbing() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let store = UsageStore(url: url)
        let base = dayStart
        try await seed(store, at: base)
        #expect(!store.isRemote)
        #expect(FileManager.default.fileExists(atPath: url.path))
        let snapshot = try await store.snapshot(from: base, to: base.addingTimeInterval(86_400), grouping: .model)
        #expect(snapshot.totals.attempts == 4)
    }
}
