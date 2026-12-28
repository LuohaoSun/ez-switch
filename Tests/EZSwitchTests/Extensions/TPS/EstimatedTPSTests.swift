import Foundation
import Testing
@testable import EZSwitch

struct EstimatedTPSTests {
    private let now = Date(timeIntervalSince1970: 200_000)
    private func sample(_ output: Int, ms: Double = 1000, age: Double = 0,
                        provider: String = "A", model: String = "X") -> UsageStore.GenerationSample {
        .init(provider: provider, model: model, completedAt: now.addingTimeInterval(-age),
              output: output, generationMS: ms)
    }

    private func request(_ provider: String = "A", model: String = "X", first: Int? = 20,
                         silence: Int = 50, completed: Bool = false) -> ActivityRequest {
        let start = now.addingTimeInterval(-20)
        let attempt = ActivityAttempt(id: 1, remoteID: "id", provider: provider, model: model, label: model,
            source: "api", endpoint: "chat", startedAt: start, endedAt: completed ? now : nil,
            durationMS: silence + 100, outcome: completed ? .success : .pending, statusCode: completed ? 200 : nil,
            reason: nil, tokens: .init(output: completed ? 120 : nil),
            performance: completed ? .init(streaming: true, ttftMS: 20, requestTTFTMS: 20,
                                           generationMS: 2000, outputDeltaCount: 5) : nil,
            firstOutputMS: first, lastOutputMS: first == nil ? nil : 100)
        return ActivityRequest(id: UUID(), route: "r", routeName: "r", endpoint: "chat", method: "POST",
            startedAt: start, endedAt: attempt.endedAt, status: completed ? .succeeded : .receiving,
            elapsedMS: 20_000, outcome: nil, statusCode: attempt.statusCode, failureReason: nil,
            firstResponseAt: start, selectedAttempt: 1, attempts: [attempt], fallbacks: [],
            tokens: attempt.tokens, performance: attempt.performance)
    }

    private func frame(_ requests: [ActivityRequest]) -> ActivitySnapshot {
        .init(generatedAt: now, activeCount: requests.filter { $0.endedAt == nil }.count,
              capacity: 300, evictedCount: 0, requests: requests)
    }

    @Test func weightedMedianUsesDurationAndFifteenMinuteHalfLife() {
        let older = sample(80, ms: 2000, age: 900)
        #expect(TPSHistory.median([older, sample(90)], now: now) == 40)
        #expect(TPSHistory.median([sample(80, ms: 2000, age: 901), sample(90)], now: now) == 90)
        #expect(TPSHistory.median([sample(180, ms: 3000), sample(350), sample(480)], now: now) == 60)
        #expect(TPSHistory.median([sample(90, age: 86_401), sample(10, age: -20),
                                  sample(50, ms: .nan), sample(1)], now: now) == nil)
    }

    @Test func aggregatesOnlyGeneratingRequestsAndNeverShowsPartialSum() {
        let history = TPSHistory()
        history.update(sample(60))
        history.update(sample(100, provider: "B"))
        history.update(sample(50, model: "Y"))
        let active = [request(), request(silence: 9999), request("B"), request(model: "Y"),
                      request(first: nil), request(silence: 10000), request(completed: true)]
        #expect(history.estimate(frame(active), now: now) == .init(outputTPS: 270, generating: 4,
                                                                 waiting: 1, stalled: 1, unrated: 0))
        let mixed = history.estimate(frame(active + [request("C")]), now: now)
        #expect(mixed.outputTPS == nil && mixed.unrated == 1 && mixed.generating == 5)
        history.update(nil)
        #expect(history.estimate(frame(active), now: now).unrated == 4)
        #expect(history.estimate(frame([request(first: nil), request(silence: 12000)]), now: now).outputTPS == 0)
        #expect(history.estimate(frame([]), now: now).outputTPS == 0)
    }

    @Test func lateArrivalCannotDisplaceNewerSamples() {
        let history = TPSHistory()
        for age in 1...100 { history.update(sample(60, age: Double(age))) }
        history.update(sample(300_000, ms: 500_000, age: 101))
        #expect(history.estimate(frame([request()]), now: now).outputTPS == 60)
        #expect(history.estimate(frame([request()]), now: now.addingTimeInterval(86_400)).outputTPS == nil)
    }

    /// 自动切换中的请求只按最新一次尝试估算，并只计一个并发；
    /// 旧尝试的供应商缺少历史样本也不会让合计变成残缺。
    @Test func fallbackRequestCountsOnceByItsLatestAttempt() {
        let history = TPSHistory()
        history.update(sample(60, provider: "B", model: "Y"))
        var entry = request("B", model: "Y")
        let failed = ActivityAttempt(id: 1, remoteID: "id", provider: "A", model: "X", label: "X",
            source: "api", endpoint: "chat", startedAt: entry.startedAt, endedAt: now.addingTimeInterval(-10),
            durationMS: 10_000, outcome: .httpError, statusCode: 429, reason: nil, tokens: .init(),
            performance: nil)
        entry.attempts.insert(failed, at: 0)
        entry.attempts[1].id = 2
        let snapshot = frame([entry])
        #expect(snapshot.activeCount == 1)
        #expect(history.estimate(snapshot, now: now)
                == .init(outputTPS: 60, generating: 1, waiting: 0, stalled: 0, unrated: 0))
    }

    @MainActor @Test func coreRestoresHistoryLearnsAfterWritesAndForgetsClearedUsage() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let usage = UsageStore(url: directory.appendingPathComponent("usage.sqlite"))
        let core = TPSCore(installsGlobalMeter: false)
        var record = UsageRecord(requestID: UUID(), timestamp: now.addingTimeInterval(-3600),
            routeID: "r", routeName: "r", remoteID: "id", provider: "A", model: "X", endpoint: "chat",
            attempt: 1, status: 200, outcome: "success", durationMS: 1020, tokens: .init(output: 50),
            performance: .init(streaming: true, ttftMS: 20, requestTTFTMS: 20, generationMS: 1000, outputDeltaCount: 5))
        usage.record(record)
        await withCheckedContinuation { continuation in
            core.start(usage: usage, now: now) { continuation.resume() }
        }
        let liveFrame = frame([request(), request()])
        let initial = core.snapshot(usage: usage, frame: liveFrame, now: now)
        #expect(initial.estimate?.outputTPS == 100)
        #expect(initial.concurrent == 2)
        record.id = UUID()
        record.requestID = UUID()
        record.timestamp = now.addingTimeInterval(-5)
        record.tokens.output = 120
        usage.record(record)
        try await usage.flush()
        let next = core.snapshot(usage: usage, frame: liveFrame, now: now)
        #expect(next.estimate?.outputTPS == 240)
        #expect(next.rolling == initial.rolling)
        try await usage.clear()
        let cleared = core.snapshot(usage: usage, frame: liveFrame, now: now)
        #expect(cleared.estimate?.unrated == 2 && cleared.estimate?.outputTPS == nil)
    }

    @MainActor @Test func oldCoreUsesOnlyCurrentAttemptAndNewFramesRoundTrip() throws {
        var switched = request("B")
        var first = request().attempts[0]
        first.outcome = .httpError
        switched.attempts[0].id = 2
        switched.attempts.insert(first, at: 0)
        let activity = frame([switched, request("B", completed: true)])
        var snapshot = CoreLiveSnapshot(coreID: UUID(), sequence: 1, generatedAt: now, activity: activity,
            throughput: .init(concurrent: 1, rolling: .init(input: 10, output: 999), samples: [], historyError: false))
        func decode(_ value: CoreLiveSnapshot) throws -> CoreLiveSnapshot {
            try CoreLiveSnapshot.makeDecoder().decode(CoreLiveSnapshot.self, from: CoreLiveSnapshot.makeEncoder().encode(value))
        }
        let estimate = try #require(TPSFallback.estimate(from: try decode(snapshot)))
        #expect(estimate.outputTPS == 60 && estimate.generating == 1)
        let source = CoreLiveMirror()
        source.accept(snapshot)
        let mirror = TPSMirror(source: source)
        #expect(mirror.usesFallbackEstimate && mirror.estimatedTPSIndicator == "60")
        snapshot.throughput?.estimate = estimate
        #expect(try decode(snapshot).throughput?.estimate == estimate)
        #expect(TPSFallback.estimate(from: snapshot) == nil)
        snapshot.sequence += 1
        snapshot.throughput?.estimate?.outputTPS = 75
        CoreLive.accept(snapshot, into: source)
        #expect(!mirror.usesFallbackEstimate && mirror.estimatedTPSIndicator == "75")
        mirror.apply(nil)
        #expect(mirror.estimatedTPSIndicator == "—" && mirror.concurrencyText == "—")
        snapshot.throughput?.estimate = nil
        snapshot.activity.requests[1].attempts[0].performance = nil
        #expect(TPSFallback.estimate(from: snapshot)?.outputTPS == nil)
    }
}
