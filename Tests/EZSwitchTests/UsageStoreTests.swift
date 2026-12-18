import Foundation
import SQLite3
import Testing
@testable import EZSwitch

@Suite("Usage store")
struct UsageStoreTests {

    // MARK: - 夹具

    private func makeDatabaseURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("usage-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("usage.sqlite")
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private func record(
        id: UUID = UUID(),
        requestID: UUID = UUID(),
        timestamp: Date,
        routeID: String = "route-1",
        routeName: String = "Route One",
        remoteID: String = "remote-1",
        provider: String = "OpenAI",
        model: String = "gpt-4o",
        endpoint: String = "chat",
        attempt: Int = 1,
        status: Int? = 200,
        outcome: String = "success",
        durationMS: Int = 100,
        input: Int? = 10,
        output: Int? = 5,
        cachedInput: Int? = nil,
        cacheWrite: Int? = nil,
        reasoning: Int? = nil,
        performance: UsagePerformance? = nil,
        request: RequestShape? = nil
    ) -> UsageRecord {
        UsageRecord(id: id, requestID: requestID, timestamp: timestamp, routeID: routeID,
                    routeName: routeName, remoteID: remoteID, provider: provider, model: model,
                    endpoint: endpoint, attempt: attempt, status: status, outcome: outcome,
                    durationMS: durationMS,
                    tokens: UsageTokens(input: input, output: output, cachedInput: cachedInput,
                                        cacheWrite: cacheWrite, reasoning: reasoning),
                    performance: performance, request: request)
    }

    private func day(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12, minute: Int = 0) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        return Calendar.current.date(from: components)!
    }

    // MARK: - 位置与持久化

    @Test
    func databaseURLIsSiblingOfConfig() {
        let config = URL(fileURLWithPath: "/tmp/ezswitch/config.json")
        #expect(UsageStore.databaseURL(for: config) == URL(fileURLWithPath: "/tmp/ezswitch/usage.sqlite"))
    }

    @Test
    func persistsAcrossReopen() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)

        let first = UsageStore(url: url)
        first.record(record(timestamp: start, input: 10, output: 5))
        first.record(record(timestamp: start.addingTimeInterval(60), input: 20, output: 8))
        try await first.flush()

        let reopened = UsageStore(url: url)
        let snapshot = try await reopened.snapshot(from: start.addingTimeInterval(-1),
                                                   to: start.addingTimeInterval(3600),
                                                   grouping: .route)
        #expect(snapshot.totals.attempts == 2)
        #expect(snapshot.totals.requests == 2)
        #expect(snapshot.totals.input == 30)
        #expect(snapshot.totals.output == 13)
        #expect(snapshot.totals.total == 43)
    }

    // MARK: - 回退语义

    @Test func imageTotalsUseSuccessfulOutputsAndLeaveTextSamplesUntouched() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let store = UsageStore(url: url)
        let start = day(2026, 5, 10)
        let end = start.addingTimeInterval(60)
        let id = UUID()
        var failed = record(requestID: id, timestamp: start, endpoint: "images", status: 502,
                            outcome: "failed", durationMS: 8000, input: nil, output: nil)
        failed.imageCount = 0
        store.record(failed)
        var retry = record(requestID: id, timestamp: start.addingTimeInterval(1), endpoint: "images", attempt: 2,
                           durationMS: 1000, performance: UsagePerformance(streaming: true, ttftMS: 800,
                               requestTTFTMS: 900, generationMS: 300, outputDeltaCount: 4))
        retry.imageCount = 2
        store.record(retry)
        store.record(retry) // 同一尝试重复上报。
        var second = record(timestamp: start.addingTimeInterval(2), endpoint: "gemini", durationMS: 2001)
        second.imageCount = 1
        store.record(second)
        store.record(record(timestamp: start.addingTimeInterval(3), performance: UsagePerformance(
            streaming: true, ttftMS: 120, requestTTFTMS: 120, generationMS: 400, outputDeltaCount: 3)))
        var cancelled = record(timestamp: end, endpoint: "images", outcome: "cancelled")
        cancelled.imageCount = 5
        store.record(cancelled)
        try await store.flush()

        let reopened = UsageStore(url: url)
        let mirror = UsageStore(remoteRequest: { path, _, body in
            try await CoreUsageAPI.handle(path: path, body: body ?? Data(), store: reopened)
        })
        let snapshot = try await mirror.snapshot(from: start, to: end, grouping: .model, includeHourly: true)
        #expect(snapshot.images == ImageUsage(requests: 2, attempts: 3, failures: 1, count: 3, meanDurationMS: 1500.5))
        for grouping in UsageGrouping.allCases {
            let slice = try await mirror.snapshot(from: start, to: end, grouping: grouping)
            #expect(slice.groups.compactMap(\.images).map(\.count).reduce(0, +) == 3)
        }
        #expect(snapshot.totals.requests == 3 && snapshot.totals.attempts == 4)
        #expect(snapshot.totals.total == 45 && snapshot.totals.failedAttempts == 1)
        #expect(snapshot.hours.map(\.requests) == [3])
        let performance = try await mirror.performanceSnapshot(from: start, to: end, grouping: .model)
        #expect(performance.summary.requests == 3 && performance.summary.ttftSamples == 1)
        #expect(performance.summary.ttftMeanMS == 120 && performance.summary.tpsSamples == 1)
        let failedOnly = try await mirror.snapshot(from: end, to: end.addingTimeInterval(1), grouping: .route)
        #expect(failedOnly.images == ImageUsage(requests: 1, attempts: 1, failures: 1, count: 0, meanDurationMS: nil))
    }

    @Test
    func fallbackCountsTwoAttemptsOneRequest() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)
        let requestID = UUID()
        let store = UsageStore(url: url)

        // 第一次尝试失败且没有 token 统计；第二次尝试成功。
        store.record(record(requestID: requestID, timestamp: start, provider: "OpenAI", model: "gpt-4o",
                            attempt: 1, status: 502, outcome: "failure", input: nil, output: nil))
        store.record(record(requestID: requestID, timestamp: start.addingTimeInterval(2), provider: "Azure",
                            model: "gpt-4o", attempt: 2, status: 200, outcome: "success",
                            input: 100, output: 40))
        try await store.flush()

        let snapshot = try await store.snapshot(from: start.addingTimeInterval(-1),
                                                to: start.addingTimeInterval(3600), grouping: .route)
        #expect(snapshot.totals.requests == 1)
        #expect(snapshot.totals.attempts == 2)
        #expect(snapshot.totals.knownAttempts == 1)
        #expect(snapshot.totals.failedAttempts == 1)
        #expect(abs(snapshot.totals.coverage - 0.5) < 0.0001)
        #expect(snapshot.totals.input == 100)
        #expect(snapshot.groups.count == 1)
        #expect(snapshot.groups[0].totals.attempts == 2)
    }

    @Test
    func http200DoesNotMaskTransportFailure() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)
        let store = UsageStore(url: url)
        // 200 已写出头，但流中断 / 用户取消：最终 outcome 决定成败。
        store.record(record(timestamp: start, status: 200, outcome: "transport_error", input: 5, output: 5))
        store.record(record(timestamp: start.addingTimeInterval(1), status: 200, outcome: "cancelled",
                            input: 6, output: 6))
        store.record(record(timestamp: start.addingTimeInterval(2), status: 200, outcome: "success",
                            input: 7, output: 7))
        try await store.flush()

        let snapshot = try await store.snapshot(from: start.addingTimeInterval(-1),
                                                to: start.addingTimeInterval(3600), grouping: .route)
        #expect(snapshot.totals.attempts == 3)
        #expect(snapshot.totals.failedAttempts == 2)
        #expect(snapshot.groups[0].totals.failedAttempts == 2)
    }

    // MARK: - 区间

    @Test
    func rangeIsHalfOpen() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)
        let store = UsageStore(url: url)
        store.record(record(timestamp: start.addingTimeInterval(-1)))   // 越界前，排除
        store.record(record(timestamp: start))                          // 起点，包含
        store.record(record(timestamp: start.addingTimeInterval(3599))) // 上界前，包含
        store.record(record(timestamp: start.addingTimeInterval(3600))) // 上界，排除
        try await store.flush()

        let snapshot = try await store.snapshot(from: start, to: start.addingTimeInterval(3600),
                                                grouping: .route)
        #expect(snapshot.totals.attempts == 2)

        let empty = try await store.snapshot(from: start, to: start, grouping: .route)
        #expect(empty.totals.attempts == 0)
        #expect(empty.days.isEmpty)
        #expect(empty.groups.isEmpty)
    }

    // MARK: - 分组

    @Test
    func groupsByRouteProviderAndModel() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)
        let store = UsageStore(url: url)
        store.record(record(timestamp: start, routeID: "route-1", routeName: "Route One",
                            provider: "OpenAI", model: "gpt-4o", input: 100, output: 50))
        store.record(record(timestamp: start.addingTimeInterval(1), routeID: "route-1", routeName: "Route One",
                            provider: "OpenAI", model: "gpt-4o", attempt: 2, input: 10, output: 5))
        store.record(record(timestamp: start.addingTimeInterval(2), routeID: "route-2", routeName: "Route Two",
                            provider: "Anthropic", model: "claude-4", input: 20, output: 10))
        store.record(record(timestamp: start.addingTimeInterval(3), routeID: "route-3", routeName: "Route Three",
                            provider: "Azure", model: "gpt-4o", input: 1, output: 1))
        try await store.flush()

        let from = start.addingTimeInterval(-1), to = start.addingTimeInterval(3600)

        let byRoute = try await store.snapshot(from: from, to: to, grouping: .route)
        #expect(byRoute.groups.map(\.id) == ["route-1", "route-2", "route-3"])
        #expect(byRoute.groups.map(\.title) == ["Route One", "Route Two", "Route Three"])
        #expect(byRoute.groups[0].totals.total == 165)
        #expect(byRoute.groups[0].totals.attempts == 2)

        let byProvider = try await store.snapshot(from: from, to: to, grouping: .provider)
        #expect(byProvider.groups.map(\.title) == ["OpenAI", "Anthropic", "Azure"])
        #expect(byProvider.groups.map(\.totals.total) == [165, 30, 2])

        let byModel = try await store.snapshot(from: from, to: to, grouping: .model)
        #expect(byModel.groups.count == 3)
        #expect(byModel.groups[0].title == "gpt-4o")
        #expect(byModel.groups[0].subtitle == "OpenAI")
        #expect(byModel.groups[0].totals.total == 165)
        let gptRows = byModel.groups.filter { $0.title == "gpt-4o" }
        #expect(gptRows.count == 2)
        #expect(Set(gptRows.map(\.subtitle)) == ["OpenAI", "Azure"])
    }

    @Test
    func routeRenameKeepsSingleGroupWithLatestName() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)
        let store = UsageStore(url: url)
        store.record(record(timestamp: start, routeID: "r1", routeName: "Alpha", input: 1, output: 1))
        store.record(record(timestamp: start.addingTimeInterval(60), routeID: "r1", routeName: "Beta",
                            input: 2, output: 2))
        try await store.flush()

        let snapshot = try await store.snapshot(from: start.addingTimeInterval(-1),
                                                to: start.addingTimeInterval(3600), grouping: .route)
        #expect(snapshot.groups.count == 1)
        #expect(snapshot.groups[0].id == "r1")
        #expect(snapshot.groups[0].title == "Beta")
        #expect(snapshot.groups[0].totals.attempts == 2)
    }

    // MARK: - null / 零值

    @Test
    func nullAndZeroUsageAggregateAccurately() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)
        let store = UsageStore(url: url)
        store.record(record(timestamp: start, input: 10, output: 20, cachedInput: 5, reasoning: 3))
        store.record(record(timestamp: start.addingTimeInterval(1), input: nil, output: nil,
                            cachedInput: 7, reasoning: nil))
        store.record(record(timestamp: start.addingTimeInterval(2), input: 0, output: 0))
        try await store.flush()

        let snapshot = try await store.snapshot(from: start.addingTimeInterval(-1),
                                                to: start.addingTimeInterval(3600), grouping: .route)
        #expect(snapshot.totals.input == 10)
        #expect(snapshot.totals.output == 20)
        #expect(snapshot.totals.cachedInput == 12)
        #expect(snapshot.totals.cacheWrite == 0)
        #expect(snapshot.totals.reasoning == 3)
        // 缓存/推理是子集，不重复计入 total。
        #expect(snapshot.totals.total == 30)
        #expect(snapshot.totals.attempts == 3)
        #expect(snapshot.totals.knownAttempts == 2)
        #expect(snapshot.totals.failedAttempts == 0)
        // 非 NULL 字段计数：记录 1、3 有 input/output；记录 1、2 有 cachedInput。
        #expect(snapshot.totals.inputAttempts == 2)
        #expect(snapshot.totals.outputAttempts == 2)
        #expect(snapshot.totals.cachedInputAttempts == 2)
    }

    @Test
    func fieldCountsDistinguishUnknownFromZero() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)
        let store = UsageStore(url: url)
        // 明确写 0：计入字段计数。
        store.record(record(timestamp: start, routeID: "known", routeName: "Known",
                            input: 0, output: 0, cachedInput: 0))
        // 字段缺失（未知）：不计入，UI 应显示 “—”。
        store.record(record(timestamp: start.addingTimeInterval(1), routeID: "unknown", routeName: "Unknown",
                            input: nil, output: nil, cachedInput: nil))
        try await store.flush()

        let snapshot = try await store.snapshot(from: start.addingTimeInterval(-1),
                                                to: start.addingTimeInterval(3600), grouping: .route)
        #expect(snapshot.totals.input == 0)
        #expect(snapshot.totals.inputAttempts == 1)
        #expect(snapshot.totals.outputAttempts == 1)
        #expect(snapshot.totals.cachedInputAttempts == 1)
        #expect(snapshot.totals.knownAttempts == 1)

        let known = snapshot.groups.first { $0.id == "known" }
        let unknown = snapshot.groups.first { $0.id == "unknown" }
        #expect(known?.totals.input == 0)
        #expect(known?.totals.inputAttempts == 1)
        #expect(unknown?.totals.input == 0)
        #expect(unknown?.totals.inputAttempts == 0)
    }

    @Test
    func duplicateIdentifierIsIgnored() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)
        let id = UUID()
        let store = UsageStore(url: url)
        store.record(record(id: id, timestamp: start, input: 1, output: 1))
        store.record(record(id: id, timestamp: start.addingTimeInterval(1), input: 9, output: 9))
        try await store.flush()

        let snapshot = try await store.snapshot(from: start.addingTimeInterval(-1),
                                                to: start.addingTimeInterval(3600), grouping: .route)
        #expect(snapshot.totals.attempts == 1)
        #expect(snapshot.totals.input == 1)
    }

    // MARK: - 日历分桶

    @Test
    func dayBucketsFollowLocalCalendar() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let calendar = Calendar.current
        let first = day(2026, 5, 10, hour: 15)
        let second = calendar.date(byAdding: .day, value: 1, to: first)!
        let third = calendar.date(byAdding: .day, value: 2, to: first)!
        let from = calendar.startOfDay(for: first)
        let to = calendar.date(byAdding: .day, value: 3, to: from)!

        let store = UsageStore(url: url)
        // 第二天的两条记录属于同一请求的两次回退尝试（一次请求、两条尝试）。
        let fallbackRequest = UUID()
        store.record(record(timestamp: first, input: 100, output: 10))
        store.record(record(requestID: fallbackRequest, timestamp: second, input: 200, output: 20))
        store.record(record(requestID: fallbackRequest, timestamp: second.addingTimeInterval(120),
                            attempt: 2, input: 50, output: 5))
        store.record(record(timestamp: third, input: 0, output: 0))
        try await store.flush()

        let snapshot = try await store.snapshot(from: from, to: to, grouping: .route)
        #expect(snapshot.days.count == 3)
        #expect(snapshot.days.map(\.date) == [calendar.startOfDay(for: first),
                                              calendar.startOfDay(for: second),
                                              calendar.startOfDay(for: third)])
        #expect(snapshot.days.map(\.input) == [100, 250, 0])
        #expect(snapshot.days.map(\.output) == [10, 25, 0])
        // 每天去重后的请求数：第二天两次回退尝试合并为一个请求。
        #expect(snapshot.days.map(\.requests) == [1, 1, 1])
    }

    @Test
    func dayBucketsRespectDaylightSavingWhenAvailable() async throws {
        // 本机时区若无下一次 DST 切换（例如 UTC），则跳过。
        guard let transition = TimeZone.autoupdatingCurrent.nextDaylightSavingTimeTransition(after: Date())
        else { return }
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let calendar = Calendar.current
        let before = transition.addingTimeInterval(-3 * 3600)
        let after = transition.addingTimeInterval(3 * 3600)
        let from = calendar.startOfDay(for: before)
        let to = calendar.date(byAdding: .day, value: 3, to: from)!

        let store = UsageStore(url: url)
        store.record(record(timestamp: before, input: 11, output: 1))
        store.record(record(timestamp: after, input: 22, output: 2))
        try await store.flush()

        let snapshot = try await store.snapshot(from: from, to: to, grouping: .route)
        let expected = Set([calendar.startOfDay(for: before), calendar.startOfDay(for: after)])
        #expect(Set(snapshot.days.map(\.date)) == expected)
        #expect(snapshot.days.reduce(0) { $0 + $1.input } == 33)
        #expect(snapshot.days.reduce(0) { $0 + $1.output } == 3)
    }

    // MARK: - CSV

    @Test
    func csvEscapesAndNeutralizesFormulaCells() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)
        let store = UsageStore(url: url)
        store.record(record(timestamp: start, routeName: "A,B", model: "@SUM(A1)", outcome: "=1+1"))
        store.record(record(timestamp: start.addingTimeInterval(1), routeName: "He said \"hi\", ok",
                            model: "gpt-4o", outcome: "success"))
        try await store.flush()

        let csv = try await store.exportCSV(from: start.addingTimeInterval(-1),
                                            to: start.addingTimeInterval(3600))
        let lines = csv.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        #expect(lines.count == 3) // header + 2 rows
        #expect(lines[0].hasPrefix("timestamp,requestID,routeID"))
        #expect(csv.contains("\"A,B\""))
        #expect(csv.contains("\"He said \"\"hi\"\", ok\""))
        #expect(csv.contains("'@SUM(A1)"))
        #expect(csv.contains("'=1+1"))
        #expect(!csv.contains(",@SUM(A1),"))
    }

    @Test
    func exportEmptyRangeReturnsHeaderOnly() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)
        let store = UsageStore(url: url)
        let csv = try await store.exportCSV(from: start, to: start.addingTimeInterval(3600))
        let lines = csv.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        #expect(lines.count == 1)
        #expect(lines[0].hasPrefix("timestamp,requestID"))
    }

    @Test
    func csvAppendsPerformanceColumnsWithBlanksForLegacyRows() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)
        let store = UsageStore(url: url)
        // 旧记录：无性能数据 → 新列留空（不写成 0）。
        store.record(record(timestamp: start))
        // 流式记录：带性能原始观测列。
        store.record(record(timestamp: start.addingTimeInterval(1), output: 20,
                            performance: UsagePerformance(streaming: true, ttftMS: 120.5,
                                                          requestTTFTMS: 40.25, generationMS: 2000,
                                                          outputDeltaCount: 8)))
        try await store.flush()

        let csv = try await store.exportCSV(from: start.addingTimeInterval(-1),
                                            to: start.addingTimeInterval(3600))
        let lines = csv.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        #expect(lines.count == 3) // header + 2 rows
        #expect(lines[0].hasSuffix("reasoningTokens,streaming,ttftMS,requestTTFTMS,generationMS,outputDeltaCount,bodyBytes,messageCount,reasoningBlocks,preparationMS,connectionMS,uploadMS,responseWaitMS,firstOutputMS"))

        let legacy = lines[1].components(separatedBy: ",")
        #expect(legacy.count == 29)
        #expect(legacy.suffix(13).allSatisfy { $0.isEmpty })

        let streaming = lines[2].components(separatedBy: ",")
        #expect(streaming.count == 29)
        #expect(Array(streaming[16..<21]) == ["true", "120.500", "40.250", "2000.000", "8"])
        #expect(streaming.suffix(8).allSatisfy { $0.isEmpty })
    }

    @Test
    func csvKeepsRequestShapeColumnsAndAppendsBreakdown() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)
        let store = UsageStore(url: url)
        let phases = TTFTBreakdown(preparationMS: 1.25, connectionMS: 0, uploadMS: 22.5,
                                   responseWaitMS: 70, firstOutputMS: 6.25)
        store.record(record(timestamp: start,
                            performance: UsagePerformance(streaming: true, ttftMS: 100,
                                                          requestTTFTMS: 500, breakdown: phases),
                            request: RequestShape(bodyBytes: 2048, messageCount: 3, reasoningBlocks: 1)))
        // 无形状数据 → 三列留空（不写成 0）。
        store.record(record(timestamp: start.addingTimeInterval(1)))
        try await store.flush()

        let csv = try await store.exportCSV(from: start.addingTimeInterval(-1),
                                            to: start.addingTimeInterval(3600))
        let lines = csv.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        #expect(lines.count == 3)
        #expect(lines[0].hasSuffix("bodyBytes,messageCount,reasoningBlocks,preparationMS,connectionMS,uploadMS,responseWaitMS,firstOutputMS"))

        let withShape = lines[1].components(separatedBy: ",")
        #expect(withShape.count == 29)
        #expect(Array(withShape[21..<24]) == ["2048", "3", "1"])
        #expect(Array(withShape.suffix(5)) == ["1.250", "0.000", "22.500", "70.000", "6.250"])

        let withoutShape = lines[2].components(separatedBy: ",")
        #expect(withoutShape.count == 29)
        #expect(withoutShape.suffix(8).allSatisfy { $0.isEmpty })
    }

    // MARK: - 清理

    @Test
    func clearRemovesAllRows() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)
        let store = UsageStore(url: url)
        store.record(record(timestamp: start))
        store.record(record(timestamp: start.addingTimeInterval(1)))
        try await store.flush()
        try await store.clear()

        let snapshot = try await store.snapshot(from: start.addingTimeInterval(-1),
                                                to: start.addingTimeInterval(3600), grouping: .route)
        #expect(snapshot.totals.attempts == 0)
        #expect(try rawCount(url) == 0)
    }

    // MARK: - 失败隔离

    @Test
    func futureSchemaIsRejectedWithoutReset() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)

        let store = UsageStore(url: url)
        store.record(record(timestamp: start))
        try await store.flush()

        try rawExec(url, "PRAGMA user_version = 3;")
        #expect(try rawUserVersion(url) == 3)

        let reopened = UsageStore(url: url)
        await #expect(throws: UsageStoreError.futureSchema(found: 3, supported: 2)) {
            _ = try await reopened.snapshot(from: start.addingTimeInterval(-1),
                                            to: start.addingTimeInterval(3600), grouping: .route)
        }
        // 数据与版本均未被破坏性重置。
        #expect(try rawUserVersion(url) == 3)
        #expect(try rawCount(url) == 1)
    }

    @Test
    func migratesV1DatabasePreservingRowsAndAddingNullPerformanceColumns() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)

        // 构造一个货真价实的 v1 库：v1 表结构 + user_version=1 + 一条旧记录。
        try rawExec(url, Self.v1SchemaSQL)
        try rawExec(url, """
        INSERT INTO usage_records
          (id, request_id, ts, route_id, route_name, remote_id, provider, model, endpoint,
           attempt, status, outcome, duration_ms, input_tokens, output_tokens)
        VALUES ('legacy', 'req', \(start.timeIntervalSince1970), 'r1', 'R1', 'm1', 'OpenAI',
                'gpt-4o', 'chat', 1, 200, 'success', 100, 10, 5);
        """)
        try rawExec(url, "PRAGMA user_version = 1;")
        #expect(try rawUserVersion(url) == 1)
        #expect(try rawHasColumn(url, "streaming") == false)

        // 打开即迁移到 v2（事务内 ALTER ADD），旧行保留、性能列为 NULL。
        let store = UsageStore(url: url)
        let snapshot = try await store.snapshot(from: start.addingTimeInterval(-1),
                                                to: start.addingTimeInterval(3600), grouping: .route)
        #expect(snapshot.totals.attempts == 1)
        #expect(snapshot.totals.input == 10)
        #expect(snapshot.totals.output == 5)

        // 迁移后可见新的 nullable 列，且未重建（旧行仍在）。
        try await store.flush()
        #expect(try rawUserVersion(url) == 2)
        #expect(try rawCount(url) == 1)
        #expect(try rawHasColumn(url, "streaming"))
        #expect(try rawHasColumn(url, "ttft_ms"))
        #expect(try rawHasColumn(url, "request_ttft_ms"))
        #expect(try rawHasColumn(url, "generation_ms"))
        #expect(try rawHasColumn(url, "output_delta_count"))
        // 请求形状列同样按需补齐。
        #expect(try rawHasColumn(url, "body_bytes"))
        #expect(try rawHasColumn(url, "message_count"))
        #expect(try rawHasColumn(url, "reasoning_blocks"))
        #expect(try rawIsNull(url, "legacy", "streaming"))
        #expect(try rawIsNull(url, "legacy", "ttft_ms"))
    }

    @Test
    func addsNullableBreakdownToExistingV2WithoutLosingTTFT() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)
        try rawExec(url, Self.v1SchemaSQL)
        try rawExec(url, """
        ALTER TABLE usage_records ADD COLUMN streaming INTEGER;
        ALTER TABLE usage_records ADD COLUMN ttft_ms REAL;
        ALTER TABLE usage_records ADD COLUMN request_ttft_ms REAL;
        ALTER TABLE usage_records ADD COLUMN generation_ms REAL;
        ALTER TABLE usage_records ADD COLUMN output_delta_count INTEGER;
        ALTER TABLE usage_records ADD COLUMN body_bytes INTEGER;
        ALTER TABLE usage_records ADD COLUMN message_count INTEGER;
        ALTER TABLE usage_records ADD COLUMN reasoning_blocks INTEGER;
        INSERT INTO usage_records
          (id, request_id, ts, route_id, route_name, remote_id, provider, model, endpoint,
           attempt, status, outcome, duration_ms, streaming, ttft_ms, request_ttft_ms, body_bytes)
        VALUES ('v2', 'req', \(start.timeIntervalSince1970), 'r1', 'R1', 'm1', 'P', 'M', 'chat',
                1, 200, 'success', 350, 1, 100, 150, 4096);
        PRAGMA user_version = 2;
        """)
        let store = UsageStore(url: url)
        let end = start.addingTimeInterval(60)
        let summary = try await store.performanceSnapshot(from: start, to: end, grouping: .model).summary
        #expect(summary.ttftMeanMS == 100)
        #expect(summary.requestTTFTMeanMS == 150)
        #expect(summary.breakdown == nil)
        #expect(summary.requestBreakdown == nil)
        #expect(try rawUserVersion(url) == 2)
        let columns = ["preparation_ms", "connection_ms", "upload_ms", "response_wait_ms", "first_output_ms", "image_count"]
        for column in columns {
            #expect(try rawIsNull(url, "v2", column))
        }
        let reopened = UsageStore(url: url)
        let old = try await reopened.snapshot(from: start, to: end, grouping: .route)
        #expect(old.images == nil)
        let encoded = try JSONEncoder().encode(old)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("\"images\""))
        #expect(try JSONDecoder().decode(UsageSnapshot.self, from: encoded) == old)
        let csv = try await reopened.exportCSV(from: start, to: end)
        #expect(csv.hasSuffix(",4096,,,,,,,\r\n"))
    }

    @Test
    func invalidOrPartialBreakdownsAreDroppedAsAUnit() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let start = day(2026, 5, 10)
        let end = start.addingTimeInterval(60)
        let store = UsageStore(url: url)
        let phases = TTFTBreakdown(preparationMS: 1, connectionMS: 0, uploadMS: 10,
                                   responseWaitMS: 80, firstOutputMS: 9)
        let valid = UsagePerformance(streaming: true, ttftMS: 100, requestTTFTMS: 120, breakdown: phases)
        let invalidID = UUID()
        var mismatched = valid
        mismatched.ttftMS = 50
        store.record(record(id: invalidID, timestamp: start, performance: mismatched))
        let changes = ["connection_ms = NULL", "connection_ms = 'invalid'", "upload_ms = 99",
                       "preparation_ms = -1, upload_ms = 12"]
        for index in changes.indices {
            store.record(record(timestamp: start, model: "m\(index)", performance: valid))
        }
        try await store.flush()
        #expect(try rawIsNull(url, invalidID.uuidString, "upload_ms"))
        for (index, change) in changes.enumerated() {
            try rawExec(url, "UPDATE usage_records SET \(change) WHERE model = 'm\(index)';")
        }
        let summary = try await store.performanceSnapshot(from: start, to: end, grouping: .model).summary
        #expect(summary.ttftSamples == 5)
        #expect(summary.breakdown == nil)
        #expect(summary.requestBreakdown == nil)
        let csv = try await store.exportCSV(from: start, to: end)
        let lines = csv.components(separatedBy: "\r\n").filter { !$0.isEmpty }.dropFirst()
        #expect(lines.count == 5)
        #expect(lines.allSatisfy { $0.hasSuffix(",,,,,") })
    }

    @Test
    func invalidPathFailsWithoutCrashingRecord() async throws {
        let url = URL(fileURLWithPath: "/dev/null/usage.sqlite")
        let store = UsageStore(url: url)
        // record 不应抛错、不应崩溃。
        store.record(record(timestamp: day(2026, 5, 10)))
        // 排空队列：flush 暴露缓存的打开错误。
        await #expect(throws: UsageStoreError.self) {
            try await store.flush()
        }

        await #expect(throws: UsageStoreError.self) {
            _ = try await store.snapshot(from: day(2026, 5, 9), to: day(2026, 5, 11), grouping: .route)
        }
        await #expect(throws: UsageStoreError.self) {
            _ = try await store.exportCSV(from: day(2026, 5, 9), to: day(2026, 5, 11))
        }
    }

    @Test
    func recoversAfterRepairingPath() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("usage-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 用普通文件顶替父目录，首次打开即失败。
        let blockedParent = root.appendingPathComponent("blocked")
        try Data().write(to: blockedParent)
        let url = blockedParent.appendingPathComponent("usage.sqlite")
        let store = UsageStore(url: url)
        let start = day(2026, 5, 10)

        await #expect(throws: UsageStoreError.self) {
            _ = try await store.snapshot(from: start, to: start.addingTimeInterval(3600), grouping: .route)
        }

        // 修复路径后，snapshot 强制重试应恢复，无需重启。
        try FileManager.default.removeItem(at: blockedParent)
        try FileManager.default.createDirectory(at: blockedParent, withIntermediateDirectories: true)
        let recovered = try await store.snapshot(from: start, to: start.addingTimeInterval(3600),
                                                 grouping: .route)
        #expect(recovered.totals.attempts == 0)

        store.record(record(timestamp: start))
        try await store.flush()
        let after = try await store.snapshot(from: start, to: start.addingTimeInterval(3600), grouping: .route)
        #expect(after.totals.attempts == 1)
    }

    // MARK: - 原始 sqlite 辅助（仅测试）

    /// v1 表结构（无性能列），用于构造真实的旧库以验证迁移。
    private static let v1SchemaSQL = """
    CREATE TABLE IF NOT EXISTS usage_records (
        id TEXT PRIMARY KEY NOT NULL,
        request_id TEXT NOT NULL,
        ts REAL NOT NULL,
        route_id TEXT NOT NULL,
        route_name TEXT NOT NULL,
        remote_id TEXT NOT NULL,
        provider TEXT NOT NULL,
        model TEXT NOT NULL,
        endpoint TEXT NOT NULL,
        attempt INTEGER NOT NULL,
        status INTEGER,
        outcome TEXT NOT NULL,
        duration_ms INTEGER NOT NULL,
        input_tokens INTEGER,
        output_tokens INTEGER,
        cached_input_tokens INTEGER,
        cache_write_tokens INTEGER,
        reasoning_tokens INTEGER
    );
    """

    private func rawExec(_ url: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let handle else {
            throw NSError(domain: "test", code: 0, userInfo: [NSLocalizedDescriptionKey: "open failed"])
        }
        defer { sqlite3_close_v2(handle) }
        var errorPointer: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &errorPointer) == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? "exec failed"
            sqlite3_free(errorPointer)
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private func rawUserVersion(_ url: URL) throws -> Int32 {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let handle else {
            throw NSError(domain: "test", code: 0, userInfo: [NSLocalizedDescriptionKey: "open failed"])
        }
        defer { sqlite3_close_v2(handle) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA user_version;", -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "prepare failed"])
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "test", code: 2, userInfo: [NSLocalizedDescriptionKey: "step failed"])
        }
        return sqlite3_column_int(statement, 0)
    }

    private func rawCount(_ url: URL) throws -> Int {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let handle else {
            throw NSError(domain: "test", code: 0, userInfo: [NSLocalizedDescriptionKey: "open failed"])
        }
        defer { sqlite3_close_v2(handle) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM usage_records;", -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "prepare failed"])
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "test", code: 2, userInfo: [NSLocalizedDescriptionKey: "step failed"])
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func rawHasColumn(_ url: URL, _ column: String) throws -> Bool {
        for columnName in try rawColumns(url) where columnName == column { return true }
        return false
    }

    private func rawColumns(_ url: URL) throws -> [String] {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let handle else {
            throw NSError(domain: "test", code: 0, userInfo: [NSLocalizedDescriptionKey: "open failed"])
        }
        defer { sqlite3_close_v2(handle) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA table_info(usage_records);", -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "prepare failed"])
        }
        defer { sqlite3_finalize(statement) }
        var columns: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let pointer = sqlite3_column_text(statement, 1) { columns.append(String(cString: pointer)) }
        }
        return columns
    }

    private func rawIsNull(_ url: URL, _ id: String, _ column: String) throws -> Bool {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let handle else {
            throw NSError(domain: "test", code: 0, userInfo: [NSLocalizedDescriptionKey: "open failed"])
        }
        defer { sqlite3_close_v2(handle) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT \(column) FROM usage_records WHERE id = ?;", -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "prepare failed"])
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "test", code: 2, userInfo: [NSLocalizedDescriptionKey: "step failed"])
        }
        return sqlite3_column_type(statement, 0) == SQLITE_NULL
    }
}
