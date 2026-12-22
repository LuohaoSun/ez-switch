import Foundation
import Testing
@testable import EZSwitch

@Suite("Recent generation history")
struct RecentGenerationHistoryTests {

    // MARK: - 夹具

    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeDatabaseURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("generation-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("usage.sqlite")
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private func performance(
        streaming: Bool = true,
        ttft: Double? = 120,
        requestTTFT: Double? = 250,
        generation: Double? = 1000,
        deltas: Int = 3
    ) -> UsagePerformance {
        UsagePerformance(streaming: streaming, ttftMS: ttft, requestTTFTMS: requestTTFT,
                         generationMS: generation, outputDeltaCount: deltas)
    }

    private func makeRecord(
        id: UUID = UUID(),
        timestamp: Date,
        provider: String = "OpenAI",
        model: String = "gpt-test",
        output: Int? = 10,
        status: Int? = 200,
        outcome: String = "success",
        performance: UsagePerformance? = UsagePerformance(
            streaming: true, ttftMS: 100, requestTTFTMS: 200,
            generationMS: 1000, outputDeltaCount: 3)
    ) -> UsageRecord {
        UsageRecord(id: id, requestID: UUID(), timestamp: timestamp,
                    routeID: "route", routeName: "Route", remoteID: "remote",
                    provider: provider, model: model, endpoint: "chat",
                    attempt: 1, status: status, outcome: outcome,
                    durationMS: 1500, tokens: UsageTokens(input: 10, output: output),
                    performance: performance)
    }

    private func load(_ store: UsageStore, endingAt now: Date,
                      onChange: (@Sendable (UsageStore.GenerationSample?) -> Void)? = nil)
        async throws -> [UsageStore.GenerationSample] {
        try await withCheckedThrowingContinuation { continuation in
            store.loadGenerationHistory(endingAt: now, onChange: onChange) {
                continuation.resume(with: $0)
            }
        }
    }

    private func completedAt(timestamp: Date, requestTTFT: Double, generation: Double) -> Date {
        Date(timeIntervalSince1970:
                timestamp.timeIntervalSince1970 + (requestTTFT + generation) / 1000)
    }

    private final class HistoryEvents: @unchecked Sendable {
        enum Event: Equatable {
            case loaded([UsageStore.GenerationSample])
            case changed(UsageStore.GenerationSample?)
            case failed
        }

        private let lock = NSLock()
        private var storage: [Event] = []

        func addLoaded(_ result: Result<[UsageStore.GenerationSample], Error>) {
            lock.lock()
            defer { lock.unlock() }
            switch result {
            case .success(let samples): storage.append(.loaded(samples))
            case .failure: storage.append(.failed)
            }
        }

        func addChanged(_ sample: UsageStore.GenerationSample?) {
            lock.lock()
            defer { lock.unlock() }
            storage.append(.changed(sample))
        }

        var events: [Event] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    // MARK: - 样本口径

    @Test
    func failableInitializerUsesPerformanceSampleRules() {
        let completedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let base = performance()

        // 双 TTFT 允许为 0，输出/增量下限取 2。
        let boundary = performance(ttft: 0, requestTTFT: 0, generation: 0.5, deltas: 2)
        #expect(UsageStore.GenerationSample(provider: "P", model: "M", completedAt: completedAt,
                                            output: 2, performance: boundary) != nil)
        #expect(UsageStore.GenerationSample(provider: "P", model: "M", completedAt: completedAt,
                                            output: 10, performance: base) != nil)

        var variant = base
        variant.streaming = false
        #expect(UsageStore.GenerationSample(provider: "P", model: "M", completedAt: completedAt,
                                            output: 10, performance: variant) == nil)

        variant = base
        variant.ttftMS = nil
        #expect(UsageStore.GenerationSample(provider: "P", model: "M", completedAt: completedAt,
                                            output: 10, performance: variant) == nil)
        variant.ttftMS = -1
        #expect(UsageStore.GenerationSample(provider: "P", model: "M", completedAt: completedAt,
                                            output: 10, performance: variant) == nil)

        variant = base
        variant.requestTTFTMS = nil
        #expect(UsageStore.GenerationSample(provider: "P", model: "M", completedAt: completedAt,
                                            output: 10, performance: variant) == nil)
        variant.requestTTFTMS = -1
        #expect(UsageStore.GenerationSample(provider: "P", model: "M", completedAt: completedAt,
                                            output: 10, performance: variant) == nil)

        variant = base
        variant.generationMS = nil
        #expect(UsageStore.GenerationSample(provider: "P", model: "M", completedAt: completedAt,
                                            output: 10, performance: variant) == nil)
        variant.generationMS = 0
        #expect(UsageStore.GenerationSample(provider: "P", model: "M", completedAt: completedAt,
                                            output: 10, performance: variant) == nil)
        variant.generationMS = -1
        #expect(UsageStore.GenerationSample(provider: "P", model: "M", completedAt: completedAt,
                                            output: 10, performance: variant) == nil)

        variant = base
        variant.outputDeltaCount = 1
        #expect(UsageStore.GenerationSample(provider: "P", model: "M", completedAt: completedAt,
                                            output: 10, performance: variant) == nil)

        #expect(UsageStore.GenerationSample(provider: "P", model: "M", completedAt: completedAt,
                                            output: nil, performance: base) == nil)
        #expect(UsageStore.GenerationSample(provider: "P", model: "M", completedAt: completedAt,
                                            output: 1, performance: base) == nil)
        #expect(UsageStore.GenerationSample(provider: "P", model: "M", completedAt: completedAt,
                                            output: 10, performance: nil) == nil)

        // 总时长上溢或无法表示的完成时间也不能成为样本。
        var overflowing = base
        overflowing.ttftMS = 1e308
        overflowing.requestTTFTMS = 1e308
        overflowing.generationMS = 1e308
        #expect(UsageStore.GenerationSample(provider: "P", model: "M", completedAt: completedAt,
                                            output: 10, performance: overflowing) == nil)
        #expect(UsageStore.GenerationSample(
            provider: "P", model: "M", completedAt: Date(timeIntervalSince1970: .infinity),
            output: 10, performance: base) == nil)
    }

    // MARK: - 读取

    @Test
    func loadsOnlyValidSuccessfulStreamingGenerations() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let store = UsageStore(url: url)
        let base = fixedNow.addingTimeInterval(-3600)

        // 2xx 两端、大小写 success、双 TTFT 为 0 都沿用性能页口径。
        store.record(makeRecord(timestamp: base, provider: "OpenAI", model: "gpt-a", output: 7,
                                status: 200, outcome: "success",
                                performance: performance(ttft: 0, requestTTFT: 0,
                                                        generation: 1000, deltas: 2)))
        store.record(makeRecord(timestamp: base.addingTimeInterval(60),
                                provider: "OpenAI", model: "gpt-a", output: 2,
                                status: 299, outcome: "SUCCESS",
                                performance: performance(ttft: 10, requestTTFT: 20,
                                                        generation: 500, deltas: 2)))

        var invalid: [UsageRecord] = []
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(1), outcome: "failure"))
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(2), outcome: "cancelled"))
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(3), status: 199))
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(4), status: 300))
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(5), status: nil))
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(6),
                                  performance: performance(streaming: false)))
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(7),
                                  performance: performance(ttft: nil)))
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(8),
                                  performance: performance(ttft: -1)))
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(9),
                                  performance: performance(requestTTFT: nil)))
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(10),
                                  performance: performance(requestTTFT: -1)))
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(11),
                                  performance: performance(generation: nil)))
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(12),
                                  performance: performance(generation: 0)))
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(13),
                                  performance: performance(generation: -1)))
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(14),
                                  performance: performance(deltas: 1)))
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(15), output: 1))
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(16), output: nil))
        invalid.append(makeRecord(timestamp: base.addingTimeInterval(17), performance: nil))
        for record in invalid { store.record(record) }
        try await store.flush()

        let samples = try await load(store, endingAt: fixedNow)
        #expect(samples.count == 2)
        #expect(samples.map(\.provider) == ["OpenAI", "OpenAI"])
        #expect(samples.map(\.model) == ["gpt-a", "gpt-a"])
        #expect(samples.map(\.output) == [7, 2])
        #expect(samples.map(\.generationMS) == [1000, 500])
        #expect(samples[0].completedAt == completedAt(timestamp: base, requestTTFT: 0,
                                                      generation: 1000))
        #expect(samples[1].completedAt == completedAt(
            timestamp: base.addingTimeInterval(60), requestTTFT: 20, generation: 500))
    }

    @Test
    func returnsLatest100PerProviderModelInCompletionOrder() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let store = UsageStore(url: url)

        // 同一个供应商+模型写 105 条有效生成；最近完成的 100 条应是 i = 0...99。
        for i in 0..<105 {
            store.record(makeRecord(
                timestamp: fixedNow.addingTimeInterval(-Double(i + 1) * 60),
                provider: "P1", model: "M1", output: 5000 + i,
                performance: performance(ttft: 100, requestTTFT: 100,
                                         generation: 1000, deltas: 2)))
        }
        store.record(makeRecord(timestamp: fixedNow.addingTimeInterval(-30),
                                provider: "P1", model: "M2", output: 901))
        store.record(makeRecord(timestamp: fixedNow.addingTimeInterval(-40),
                                provider: "P2", model: "M1", output: 902))
        store.record(makeRecord(timestamp: fixedNow.addingTimeInterval(-20),
                                provider: "P2", model: "M1", output: 903))
        try await store.flush()

        let samples = try await load(store, endingAt: fixedNow)
        #expect(samples.count == 103)
        let grouped = Dictionary(grouping: samples) { "\($0.provider)|\($0.model)" }
        let first = try #require(grouped["P1|M1"])
        #expect(first.count == 100)
        #expect(first.map(\.output) == Array((0..<100).reversed()).map { 5000 + $0 })
        #expect(zip(first, first.dropFirst()).allSatisfy {
            $0.0.completedAt < $0.1.completedAt
        })
        #expect(grouped["P1|M2"]?.map(\.output) == [901])
        #expect(grouped["P2|M1"]?.map(\.output) == [902, 903])
        #expect(zip(samples, samples.dropFirst()).allSatisfy {
            $0.0.completedAt < $0.1.completedAt
        })
    }

    @Test
    func filtersByCompletionTimeAndExcludesFutureCompletions() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let store = UsageStore(url: url)
        let windowStart = fixedNow.addingTimeInterval(-24 * 60 * 60)

        func add(_ output: Int, at timestamp: Date,
                 requestTTFT: Double, generation: Double) {
            store.record(makeRecord(
                timestamp: timestamp, provider: "P", model: "M", output: output,
                performance: performance(ttft: 0, requestTTFT: requestTTFT,
                                         generation: generation, deltas: 2)))
        }

        // 完成时间恰为窗口起点：开始于窗口之前，仍应纳入。
        add(10, at: windowStart.addingTimeInterval(-120),
            requestTTFT: 60_000, generation: 60_000)
        // 完成时间在窗口起点前 1 秒：排除。
        add(11, at: windowStart.addingTimeInterval(-120),
            requestTTFT: 59_000, generation: 60_000)
        // 完成时间恰为 now：包含。
        add(12, at: fixedNow.addingTimeInterval(-2),
            requestTTFT: 1000, generation: 1000)
        // 完成时间在未来半秒：排除。
        add(13, at: fixedNow.addingTimeInterval(-1),
            requestTTFT: 500, generation: 1000)
        // 请求开始就在未来：排除。
        add(14, at: fixedNow.addingTimeInterval(60), requestTTFT: 0, generation: 1000)
        // 开始早于窗口 24 小时且持续 24 小时以上，超出向前回看的合理边界：排除。
        add(15, at: windowStart.addingTimeInterval(-24 * 60 * 60),
            requestTTFT: 1000, generation: 86_405_000)
        // 开始早于窗口 5 小时，仍落在回看边界内：包含。
        add(16, at: windowStart.addingTimeInterval(-5 * 60 * 60),
            requestTTFT: 1000, generation: 18_000_000)
        try await store.flush()

        let samples = try await load(store, endingAt: fixedNow)
        #expect(samples.map(\.output) == [10, 16, 12])
        #expect(samples.first?.completedAt == windowStart)
        #expect(samples.last?.completedAt == fixedNow)
    }

    @Test
    func limitsByCompletionTimeInsteadOfRequestStart() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let store = UsageStore(url: url)

        // 100 条短请求的开始时间都晚于长请求，但长请求最后完成。
        for i in 0..<100 {
            store.record(makeRecord(
                timestamp: fixedNow.addingTimeInterval(-10_000 + Double(i) * 100),
                provider: "P", model: "M", output: 7000 + i,
                performance: performance(ttft: 100, requestTTFT: 500,
                                         generation: 500, deltas: 2)))
        }
        // 最早开始、完成最晚；生成时长在向前回看边界内，仍是有效样本。
        store.record(makeRecord(
            timestamp: fixedNow.addingTimeInterval(-20_000),
            provider: "P", model: "M", output: 9999,
            performance: performance(ttft: 100, requestTTFT: 5000,
                                     generation: 19_994_000, deltas: 2)))
        try await store.flush()

        let samples = try await load(store, endingAt: fixedNow)
        // 按 ts 取最近 100 条会漏掉长请求；按实际完成时间则纳入长请求并淘汰最早完成的短请求。
        #expect(samples.count == 100)
        #expect(samples.map(\.output) == Array(7001...7099) + [9999])
        #expect(samples.last?.output == 9999)
        #expect(samples.last?.completedAt == fixedNow.addingTimeInterval(-1))
    }

    // MARK: - 增量推送

    @Test
    func completionAndSubsequentChangesRunInQueueOrder() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let store = UsageStore(url: url)
        let recorder = HistoryEvents()
        let first = makeRecord(timestamp: fixedNow.addingTimeInterval(-300),
                               provider: "P", model: "M", output: 10,
                               performance: performance(requestTTFT: 200, generation: 1000))
        let expected = UsageStore.GenerationSample(
            provider: "P", model: "M",
            completedAt: completedAt(timestamp: first.timestamp,
                                     requestTTFT: 200, generation: 1000),
            output: 10, generationMS: 1000)

        // 加载完成回调先入队；紧跟着 record 在同一队列之后追加。
        let loaded = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<[UsageStore.GenerationSample], Error>) in
            store.loadGenerationHistory(endingAt: fixedNow, onChange: {
                recorder.addChanged($0)
            }) { result in
                recorder.addLoaded(result)
                continuation.resume(with: result)
            }
            store.record(first)
        }
        #expect(loaded.isEmpty)
        try await store.flush()
        #expect(recorder.events == [.loaded([]), .changed(expected)])

        try await store.clear()
        #expect(recorder.events == [.loaded([]), .changed(expected), .changed(nil)])

        // clear 后观察者仍有效，后续有效生成继续推送。
        let second = makeRecord(timestamp: fixedNow.addingTimeInterval(-100),
                                provider: "P", model: "M", output: 11)
        store.record(second)
        try await store.flush()
        let secondSample = UsageStore.GenerationSample(
            provider: "P", model: "M",
            completedAt: completedAt(timestamp: second.timestamp,
                                     requestTTFT: 200, generation: 1000),
            output: 11, generationMS: 1000)
        #expect(recorder.events == [
            .loaded([]), .changed(expected), .changed(nil), .changed(secondSample)
        ])
    }

    @Test
    func recordPushesOnlyInsertedValidGenerations() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let store = UsageStore(url: url)
        let recorder = HistoryEvents()
        let initial = try await load(store, endingAt: fixedNow, onChange: {
            recorder.addChanged($0)
        })
        #expect(initial.isEmpty)

        var missingTTFT = performance()
        missingTTFT.requestTTFTMS = nil
        store.record(makeRecord(timestamp: fixedNow.addingTimeInterval(-50), status: 500))
        store.record(makeRecord(timestamp: fixedNow.addingTimeInterval(-49), outcome: "cancelled"))
        store.record(makeRecord(timestamp: fixedNow.addingTimeInterval(-48), output: 1))
        store.record(makeRecord(timestamp: fixedNow.addingTimeInterval(-47),
                                performance: missingTTFT))
        store.record(makeRecord(timestamp: fixedNow.addingTimeInterval(-46),
                                performance: performance(deltas: 1)))
        try await store.flush()
        #expect(recorder.events.isEmpty)

        let valid = makeRecord(id: UUID(), timestamp: fixedNow.addingTimeInterval(-10),
                               provider: "P", model: "M", output: 12, status: 201,
                               outcome: "SUCCESS")
        store.record(valid)
        store.record(valid) // 相同 id 被 INSERT OR IGNORE 忽略，不能重复推送。
        try await store.flush()
        let expected = UsageStore.GenerationSample(
            provider: "P", model: "M",
            completedAt: completedAt(timestamp: valid.timestamp,
                                     requestTTFT: 200, generation: 1000),
            output: 12, generationMS: 1000)
        #expect(recorder.events == [.changed(expected)])
    }

    @Test
    func loadingAgainReplacesObserverAndNilUnregisters() async throws {
        let url = try makeDatabaseURL()
        defer { cleanup(url) }
        let store = UsageStore(url: url)
        let firstRecorder = HistoryEvents()
        let secondRecorder = HistoryEvents()

        _ = try await load(store, endingAt: fixedNow, onChange: {
            firstRecorder.addChanged($0)
        })
        _ = try await load(store, endingAt: fixedNow, onChange: {
            secondRecorder.addChanged($0)
        })

        let first = makeRecord(timestamp: fixedNow.addingTimeInterval(-30), output: 20)
        store.record(first)
        try await store.flush()
        let firstSample = UsageStore.GenerationSample(
            provider: first.provider, model: first.model,
            completedAt: completedAt(timestamp: first.timestamp,
                                     requestTTFT: 200, generation: 1000),
            output: 20, generationMS: 1000)
        #expect(firstRecorder.events.isEmpty)
        #expect(secondRecorder.events == [.changed(firstSample)])

        _ = try await load(store, endingAt: fixedNow, onChange: nil)
        store.record(makeRecord(timestamp: fixedNow.addingTimeInterval(-20), output: 21))
        try await store.flush()
        #expect(secondRecorder.events == [.changed(firstSample)])
        #expect(firstRecorder.events.isEmpty)
    }
}
