import Foundation
import Testing
@testable import EZSwitch

/// 核心 ↔ 前端实时数据面：线格式（Codable）、镜像的乱序/重放保护、通知、回环，
/// 以及“快照不含正文/凭据”的字段白名单契约。不依赖吞吐采样，禁用 TPS 扩展时同样编译。
@Suite("Core live", .serialized)
@MainActor
struct ActivityCoreLiveTests {

    // MARK: - 夹具

    private func at(_ seconds: Int) -> Date { Date(timeIntervalSince1970: Double(1_700_000_000 + seconds)) }

    /// 覆盖全部字段：回退、两次尝试、token、性能分段、请求形状。日期取整秒，编码往返可精确比较。
    private func sampleActivity() -> ActivitySnapshot {
        let id = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
        let breakdown = TTFTBreakdown(preparationMS: 10, connectionMS: 20, uploadMS: 30,
                                      responseWaitMS: 400, firstOutputMS: 40)
        let performance = UsagePerformance(streaming: true, ttftMS: 500, requestTTFTMS: 700,
                                           generationMS: 3_000, outputDeltaCount: 12, breakdown: breakdown)
        let tokens = UsageTokens(input: 1_000, output: 200, cachedInput: 900, cacheWrite: 10, reasoning: 20)
        let failed = ActivityAttempt(id: 1, remoteID: "r-1", provider: "OpenAI", model: "gpt-5",
                                     label: "OpenAI · gpt-5", source: "api", endpoint: "responses",
                                     startedAt: at(0), endedAt: at(1), durationMS: 1_000,
                                     outcome: .httpError, statusCode: 429, reason: "HTTP 429",
                                     tokens: UsageTokens(), performance: nil)
        let chosen = ActivityAttempt(id: 2, remoteID: "r-2", provider: "DeepSeek", model: "v4",
                                     label: "DeepSeek · v4", source: "api", endpoint: "chat",
                                     startedAt: at(1), endedAt: at(5), durationMS: 4_000,
                                     outcome: .success, statusCode: 200, reason: nil,
                                     tokens: tokens, performance: performance,
                                     firstOutputMS: 500, lastOutputMS: 3_500)
        let done = ActivityRequest(id: id, route: "main", routeName: "Main", endpoint: "responses",
                                   method: "POST", startedAt: at(0), endedAt: at(5), status: .succeeded,
                                   elapsedMS: 5_000, outcome: "success", statusCode: 200,
                                   failureReason: nil, firstResponseAt: at(2), selectedAttempt: 2,
                                   attempts: [failed, chosen],
                                   fallbacks: [ActivityFallback(id: 1, from: "OpenAI · gpt-5", to: "DeepSeek · v4",
                                                                reason: .httpStatus(429), at: at(1)),
                                               ActivityFallback(id: 2, from: "a", to: "b",
                                                                reason: .connectionFailure, at: at(2))],
                                   tokens: tokens, performance: performance,
                                   requestShape: RequestShape(bodyBytes: 4_096, messageCount: 7, reasoningBlocks: 2))
        var running = done
        running.id = UUID(uuidString: "AAAAAAAA-2222-4333-8444-555555555555")!
        running.endedAt = nil
        running.status = .inFlight
        running.outcome = nil
        running.statusCode = nil
        running.selectedAttempt = nil
        running.attempts = []
        running.fallbacks = []
        running.tokens = UsageTokens()
        running.performance = nil
        running.requestShape = nil
        running.firstResponseAt = nil
        return ActivitySnapshot(generatedAt: at(6), activeCount: 1, capacity: 300, evictedCount: 4,
                                requests: [running, done])
    }

    private func frame(core: UUID = UUID(), sequence: Int, activity: ActivitySnapshot? = nil,
                       throughput: CoreLiveThroughput? = nil) -> CoreLiveSnapshot {
        CoreLiveSnapshot(coreID: core, sequence: sequence, generatedAt: at(6),
                         activity: activity ?? sampleActivity(), throughput: throughput)
    }

    private func roundTrip(_ snapshot: CoreLiveSnapshot) throws -> CoreLiveSnapshot {
        let data = try CoreLiveSnapshot.makeEncoder().encode(snapshot)
        return try CoreLiveSnapshot.makeDecoder().decode(CoreLiveSnapshot.self, from: data)
    }

    // MARK: - 线格式

    @Test func snapshotRoundTripsThroughJSON() throws {
        let throughput = CoreLiveThroughput(concurrent: 3, rolling: .init(input: 120, output: 48.5),
                                            samples: [.init(minute: 100, input: 7, output: 1.5)],
                                            historyError: false)
        let original = frame(sequence: 9, throughput: throughput)
        let decoded = try roundTrip(original)
        #expect(decoded == original)
        #expect(decoded.activity.requests.count == 2)
        #expect(decoded.activity.requests[1].fallbacks.map(\.reason) == [.httpStatus(429), .connectionFailure])
    }

    @Test func missingThroughputRoundTripsAsNil() throws {
        let decoded = try roundTrip(frame(sequence: 1, throughput: nil))
        #expect(decoded.throughput == nil)
    }

    @Test func fallbackReasonUsesStableWireShape() throws {
        let encoder = CoreLiveSnapshot.makeEncoder()
        let http = String(decoding: try encoder.encode(ActivityFallbackReason.httpStatus(503)), as: UTF8.self)
        let connection = String(decoding: try encoder.encode(ActivityFallbackReason.connectionFailure), as: UTF8.self)
        #expect(http == #"{"kind":"httpStatus","status":503}"#)
        #expect(connection == #"{"kind":"connectionFailure"}"#)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(ActivityFallbackReason.self, from: Data(#"{"kind":"mystery"}"#.utf8))
        }
    }

    @Test func datesAreUnixMilliseconds() throws {
        let data = try CoreLiveSnapshot.makeEncoder().encode(frame(sequence: 1))
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["generatedAt"] as? Double == Double(1_700_000_006) * 1000)
    }

    @Test func storeSnapshotSurvivesTheWire() throws {
        let store = ActivityStore(notificationCenter: NotificationCenter())
        let id = UUID()
        store.start(ActivityRequestStart(requestID: id, route: "main", routeName: "Main", endpoint: "chat",
                                         method: "POST", startedAt: at(0),
                                         shape: RequestShape(bodyBytes: 10, messageCount: 1, reasoningBlocks: 0)))
        store.startAttempt(ActivityAttemptStart(requestID: id, attempt: 1, remoteID: "r", provider: "p",
                                                model: "m", label: "p · m", source: "api", endpoint: "chat",
                                                startedAt: at(0)))
        store.finishAttempt(requestID: id, attempt: 1, outcome: .success, statusCode: 200, reason: nil,
                            tokens: UsageTokens(input: 5, output: 6), performance: nil, at: at(1))
        store.finish(requestID: id, status: .succeeded, outcome: "success", statusCode: 200, reason: nil,
                     selectedAttempt: 1, tokens: UsageTokens(input: 5, output: 6), performance: nil, at: at(1))
        var snapshot = store.snapshot()
        snapshot.generatedAt = at(2)
        let decoded = try roundTrip(frame(sequence: 1, activity: snapshot))
        #expect(decoded.activity == snapshot)
    }

    /// 字段白名单：线格式新增任何键（例如 apiKey / body / baseURL）都会让本测试失败，
    /// 迫使评审确认不泄露正文或凭据。
    @Test func wireKeysAreAnAllowlistWithNoBodiesOrCredentials() throws {
        let throughput = CoreLiveThroughput(concurrent: 1, rolling: .init(input: 1, output: 2),
                                            samples: [.init(minute: 1, input: 2, output: 3)],
                                            historyError: false)
        let data = try CoreLiveSnapshot.makeEncoder().encode(frame(sequence: 1, throughput: throughput))
        let json = try JSONSerialization.jsonObject(with: data)
        var keys = Set<String>()
        func collect(_ node: Any) {
            if let object = node as? [String: Any] {
                for (key, value) in object { keys.insert(key); collect(value) }
            } else if let array = node as? [Any] {
                array.forEach(collect)
            }
        }
        collect(json)
        let allowed: Set<String> = [
            // CoreLiveSnapshot / CoreLiveThroughput
            "schemaVersion", "coreID", "sequence", "generatedAt", "activity", "throughput",
            "concurrent", "rolling", "samples", "historyError", "minute", "input", "output",
            // ActivitySnapshot / ActivityRequest / ActivityAttempt / ActivityFallback
            "activeCount", "capacity", "evictedCount", "requests",
            "id", "route", "routeName", "endpoint", "method", "startedAt", "endedAt", "status",
            "elapsedMS", "outcome", "statusCode", "failureReason", "firstResponseAt", "selectedAttempt",
            "attempts", "fallbacks", "tokens", "performance", "requestShape",
            "remoteID", "provider", "model", "label", "source", "durationMS", "reason",
            "firstOutputMS", "lastOutputMS", "from", "to", "at", "kind",
            // UsageTokens / UsagePerformance / TTFTBreakdown / RequestShape
            "cachedInput", "cacheWrite", "reasoning",
            "streaming", "ttftMS", "requestTTFTMS", "generationMS", "outputDeltaCount", "breakdown",
            "preparationMS", "connectionMS", "uploadMS", "responseWaitMS", "priorWaitMS",
            "bodyBytes", "messageCount", "reasoningBlocks",
        ]
        #expect(keys.subtracting(allowed).isEmpty, "未登记的线格式字段：\(keys.subtracting(allowed).sorted())")
        let text = String(decoding: data, as: UTF8.self).lowercased()
        for forbidden in ["apikey", "api_key", "authorization", "bearer", "baseurl", "http://", "https://"] {
            #expect(!text.contains(forbidden), "快照不应出现 \(forbidden)")
        }
    }

    // MARK: - 镜像

    @Test func emptyMirrorServesAnEmptyActivityPlaceholder() {
        let mirror = CoreLiveMirror()
        #expect(mirror.snapshot == nil && mirror.receivedAt == nil)
        #expect(mirror.activity.requests.isEmpty && mirror.activity.activeCount == 0)
        #expect(mirror.throughput == nil)
    }

    @Test func mirrorDropsStaleAndDuplicateFramesFromTheSameCore() {
        let mirror = CoreLiveMirror()
        let core = UUID()
        #expect(mirror.accept(frame(core: core, sequence: 5)))
        #expect(!mirror.accept(frame(core: core, sequence: 5)))
        #expect(!mirror.accept(frame(core: core, sequence: 4)))
        #expect(mirror.accept(frame(core: core, sequence: 6)))
        #expect(mirror.snapshot?.sequence == 6)
    }

    @Test func mirrorAcceptsAFreshCoreEvenWithASmallerSequence() {
        let mirror = CoreLiveMirror()
        #expect(mirror.accept(frame(sequence: 500)))
        let restarted = UUID()
        #expect(mirror.accept(frame(core: restarted, sequence: 1)))
        #expect(mirror.snapshot?.coreID == restarted)
    }

    @Test func mirrorRecordsReceiveTimeAndResets() {
        let mirror = CoreLiveMirror()
        let now = Date(timeIntervalSince1970: 42)
        mirror.accept(frame(sequence: 1), at: now)
        #expect(mirror.receivedAt == now)
        mirror.reset()
        #expect(mirror.snapshot == nil && mirror.receivedAt == nil)
    }

    @Test func acceptPostsOneChangeNotificationPerAdoptedFrame() {
        let mirror = CoreLiveMirror()
        var count = 0
        let token = NotificationCenter.default.addObserver(forName: CoreLive.mirrorDidChangeNotification,
                                                           object: mirror, queue: nil) { _ in count += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        let core = UUID()
        CoreLive.accept(frame(core: core, sequence: 1), into: mirror)
        CoreLive.accept(frame(core: core, sequence: 1), into: mirror)
        CoreLive.accept(frame(core: core, sequence: 2), into: mirror)
        #expect(count == 2)
    }

    // MARK: - 核心

    @Test func makeSnapshotKeepsCoreIdentityAndIncreasesSequence() {
        let first = CoreLive.makeSnapshot(activity: .empty(), throughput: nil)
        let second = CoreLive.makeSnapshot(activity: .empty(), throughput: nil)
        #expect(first.coreID == second.coreID)
        #expect(second.sequence == first.sequence + 1)
        #expect(first.schemaVersion == CoreLiveSnapshot.currentSchemaVersion)
    }

    // MARK: - 前端读取

    @Test func activityViewModelReadsTheMirrorByDefault() {
        let shared = CoreLiveMirror.shared
        defer { shared.reset(); CoreLive.stopLoopback() }
        shared.reset()
        let model = ActivityViewModel()
        model.refresh()
        #expect(model.requestRows.isEmpty)

        CoreLive.accept(frame(sequence: 1))
        model.refresh()
        #expect(model.requestRows.count == 2)
        #expect(model.activeCount == 1)
        #expect(model.capacity == 300)
        #expect(model.evictedCount == 4)
    }

    @Test func externalFramesStopTheLocalLoopback() async throws {
        let shared = CoreLiveMirror.shared
        defer { shared.reset(); CoreLive.stopLoopback() }
        shared.reset()
        var produced = 0
        let core = UUID()
        CoreLive.startLoopback(interval: 0.02) {
            produced += 1
            return CoreLiveSnapshot(coreID: core, sequence: produced, generatedAt: Date(),
                                    activity: .empty(), throughput: nil)
        }
        #expect(produced == 1)
        #expect(shared.snapshot?.sequence == 1)
        try await Task.sleep(nanoseconds: 120_000_000)
        #expect(produced > 1)

        CoreLive.accept(frame(sequence: 1))
        let frozen = produced
        try await Task.sleep(nanoseconds: 120_000_000)
        #expect(produced == frozen)
        #expect(shared.snapshot?.activity.requests.count == 2)
    }
}
