import Foundation
import Testing
@testable import EZSwitch

@MainActor struct ActivityTimelineTests {
    private let now = Date(timeIntervalSince1970: 100000)

    private func row(_ phase: ActivityPhase, ms: Int, age: TimeInterval) -> ActivityRowModel {
        let start = now.addingTimeInterval(-age)
        return ActivityRowModel(id: UUID(), startedAt: start,
                                endedAt: phase.isActive ? nil : start.addingTimeInterval(Double(ms) / 1000),
                                protocolKind: .chat, routeName: "main", phase: phase,
                                elapsedMS: ms, currentAttemptMS: ms)
    }

    @Test func timelineIdentifiesSlowAttemptEvenWhenProvidersShareAModel() throws {
        var live = row(.inFlight, ms: 21_000, age: 21)
        live.upstreamProvider = "Provider B"
        live.upstreamModel = "same-model"
        live.currentAttemptMS = 1000
        live.attempts = [
            ActivityAttemptModel(attempt: 1, provider: "Provider A", model: "same-model", label: "A",
                                 statusCode: 504, outcome: .httpError, durationMS: 20_000),
            ActivityAttemptModel(attempt: 2, provider: "Provider B", model: "same-model", label: "B",
                                 statusCode: nil, outcome: .pending, durationMS: 1000)
        ]
        let model = ActivityViewModel()
        model.ingest(rows: [live], activeCount: 1, generatedAt: now)
        let lane = try #require(model.lanes.first)
        #expect(lane.provider == "Provider B")
        #expect(lane.model == "same-model")
        #expect(lane.help.contains("Provider A · same-model · 网关超时（504） · \(ActivityFormat.elapsed(ms: 20_000))"))
        #expect(lane.help.contains("Provider B · same-model · 进行中 · \(ActivityFormat.elapsed(ms: 1000))"))
    }

    @Test func timelineLeavesUnknownUpstreamBlank() {
        var unbound = row(.failed, ms: 10, age: 1)
        unbound.upstreamProvider = ""
        let lane = ActivityLane(request: unbound, bands: [])
        #expect(lane.provider == "—")
        #expect(lane.model == "—")
    }

    @Test func silenceAndResume() {
        var live = row(.receiving, ms: 15_000, age: 15)
        #expect(live.statusText == "等待首字")
        #expect(!ActivityFilter.stalled.includes(live))
        #expect(ActivityFilter.slow.includes(live))
        live.firstOutputMS = 1000
        live.lastOutputMS = 5001
        #expect(!ActivityFilter.slow.includes(live))
        #expect(live.statusText == "生成中")
        live.lastOutputMS = 5000
        #expect(live.statusText == "输出停顿")
        #expect(live.outputSilenceMS == 10000)
        let bars = ActivityBand.make(live, now: now, window: .minute)
        #expect(bars.map(\.kind) == [.waiting, .output, .stalled])
        #expect(bars.first?.start == 0.75)
        #expect(bars.last?.end == 1)
        live.lastOutputMS = 14999
        #expect(!live.isStalled)
        #expect(live.statusText == "生成中")
        live.phase = .cancelled
        #expect(!ActivityFilter.failed.includes(live))
        #expect(ActivityBand.make(live, now: now, window: .minute).map(\.kind) == [.neutral])
    }

    @Test func timelineClipsAtLeftAndKeepsRealNetworkMeasurements() throws {
        var done = row(.succeeded, ms: 25_000, age: 70)
        done.requestID = UUID()
        done.performance = UsagePerformance(streaming: true, ttftMS: 12000,
            breakdown: TTFTBreakdown(preparationMS: 100, connectionMS: 100, uploadMS: 800,
                                     responseWaitMS: 10000, firstOutputMS: 1000))
        let clipped = ActivityBand.make(done, now: now, window: .minute)
        #expect(clipped.map(\.kind) == [.waiting, .output])
        #expect(clipped.first?.start == 0)
        #expect(clipped.last?.end == 0.25)
        let full = ActivityBand.make(done, now: now, window: .five)
        try #require(full.map(\.kind) == [.network, .waiting, .output])
        #expect(full[0].end == full[1].start)
        #expect(full[1].end == full[2].start)
    }

    @Test func filterSearchFallbackAndFreeze() {
        var request = row(.succeeded, ms: 16000, age: 30)
        request.didFallback = true
        request.attempts = [
            ActivityAttemptModel(attempt: 1, provider: "Provider A", model: "first-model",
                                 label: "Provider A · first-model", statusCode: 429,
                                 outcome: .httpError, durationMS: 4000),
            ActivityAttemptModel(attempt: 2, provider: "Provider B", model: "deepseek-chat",
                                 label: "Provider B · deepseek-chat", statusCode: 200,
                                 outcome: .success, durationMS: 12000),
        ]
        var failed = row(.fallenBack, ms: 4000, age: 30)
        failed.requestID = request.id
        failed.upstreamModel = "first-model"
        var success = row(.succeeded, ms: 12000, age: 26)
        success.requestID = request.id
        success.attemptIndex = 2
        success.requestStartedAt = request.startedAt
        let slow = row(.inFlight, ms: 70000, age: 70)
        let older = row(.failed, ms: 1000, age: 120)
        let model = ActivityViewModel()
        model.ingest(rows: [success, slow, failed, older], requestRows: [request, slow, older], activeCount: 1, generatedAt: now)
        #expect(model.visibleRows.first?.id == slow.id)
        #expect(model.timeWindow.rawValue == 120)
        #expect(model.timeWindow.tick(1) == "−30s")
        #expect(model.lanes.count == 3)
        model.timeWindow = .minute
        #expect(model.lanes.count == 2)
        model.filter = .fallback
        #expect(model.lanes.count == 1)
        #expect(model.lanes.first?.bands.map(\.kind) == [.failed, .neutral])
        #expect(model.visibleRows.map(\.id) == [success.id, failed.id])
        model.query = "first-model"
        #expect(model.visibleRows.map(\.id) == [failed.id])
        #expect(model.lanes.first?.id == request.id)
        model.query = ""
        model.filter = .failed
        #expect(model.filterCount(for: .failed) == 2)
        #expect(model.lanes.map(\.id) == [request.id])
        #expect(model.visibleRows.map(\.id) == [success.id, failed.id, older.id])
        model.timeWindow = .five
        #expect(model.lanes.map(\.id) == [request.id, older.id])
        model.togglePause()
        model.refresh()
        #expect(model.generatedAt == now)
    }
}
