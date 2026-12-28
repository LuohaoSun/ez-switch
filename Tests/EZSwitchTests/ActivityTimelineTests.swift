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

    /// 逐次尝试行夹具：同一请求的尝试共享 requestID / requestStartedAt，各自独立耗时与结局。
    private func attemptRow(_ requestID: UUID, startedAt: Date, index: Int, count: Int,
                            phase: ActivityPhase, provider: String, model: String,
                            elapsed: Int, statusCode: Int? = nil,
                            result: ActivityAttemptResult? = nil) -> ActivityRowModel {
        var row = ActivityRowModel(id: ActivityRowModel.attemptRowID(requestID: requestID, attempt: index),
                                   shortID: ActivityRowModel.shortID(for: requestID), startedAt: startedAt,
                                   endedAt: phase.isActive ? nil : startedAt.addingTimeInterval(Double(elapsed) / 1000),
                                   protocolKind: .chat, routeName: "main", phase: phase,
                                   upstreamProvider: provider, upstreamModel: model,
                                   attempts: [], didFallback: count > 1,
                                   statusCode: statusCode, elapsedMS: elapsed,
                                   requestID: requestID, requestStartedAt: startedAt,
                                   attemptIndex: index, attemptCount: count, attemptResult: result)
        row.currentAttemptMS = phase.isActive ? nil : elapsed
        return row
    }

    @Test func timelineShowsOneLanePerAttemptWithItsOwnStatusDurationAndNoChain() throws {
        let requestID = UUID()
        let requestStart = now.addingTimeInterval(-21)
        var request = row(.inFlight, ms: 21_000, age: 21)
        request.id = requestID
        request.shortID = ActivityRowModel.shortID(for: requestID)
        request.didFallback = true
        request.attempts = [
            ActivityAttemptModel(attempt: 1, provider: "Provider A", model: "same-model", label: "A",
                                 statusCode: 504, outcome: .httpError, durationMS: 20_000),
            ActivityAttemptModel(attempt: 2, provider: "Provider B", model: "same-model", label: "B",
                                 statusCode: nil, outcome: .pending, durationMS: 1000),
        ]
        let live = attemptRow(requestID, startedAt: requestStart.addingTimeInterval(20), index: 2, count: 2,
                              phase: .inFlight, provider: "Provider B", model: "same-model", elapsed: 1000)
        let old = attemptRow(requestID, startedAt: requestStart, index: 1, count: 2,
                             phase: .fallenBack, provider: "Provider A", model: "same-model",
                             elapsed: 20_000, statusCode: 504, result: .httpError)
        let model = ActivityViewModel()
        model.ingest(rows: [old, live], requestRows: [request], activeCount: 1, generatedAt: now)

        // 每次尝试一条 lane，各自独立的供应商、状态与耗时；ID 是稳定的尝试行 ID，归属同一请求。
        #expect(model.lanes.count == 2)
        #expect(model.lanes.map(\.request.id) == [live.id, old.id])
        #expect(model.lanes.allSatisfy { $0.request.groupID == requestID })
        let liveLane = try #require(model.lanes.first)
        #expect(liveLane.provider == "Provider B")
        #expect(liveLane.model == "same-model")
        // 仍在途的尝试没有 durationMS：与真实快照一致，显示「等待响应」。
        #expect(liveLane.request.statusText == "等待响应")
        #expect(liveLane.request.durationText == "1.0 s")
        #expect(liveLane.bands.map(\.kind) == [.waiting])
        let oldLane = try #require(model.lanes.last)
        #expect(oldLane.provider == "Provider A")
        #expect(oldLane.request.statusText == "! 失败 504")
        #expect(oldLane.request.graphStatusText == "失败 504")
        #expect(oldLane.request.durationText == "20.0 s")
        #expect(oldLane.bands.map(\.kind) == [.failed])

        // 悬停只描述本行这一次尝试，不把同一请求的其它尝试拼接进来。
        #expect(!liveLane.help.contains("Provider A"))
        #expect(!oldLane.help.contains("Provider B"))
        #expect(oldLane.help.contains("第 1/2 次尝试"))
        #expect(oldLane.help.contains("失败 504"))

        // 点击任意一次尝试的 lane 都按请求高亮：同请求的各行一起被选中。
        model.toggle(request: oldLane.request.groupID)
        #expect(model.isRowHighlighted(liveLane.request))
        #expect(model.isRowHighlighted(oldLane.request))
        #expect(model.highlightLabel == "· 已高亮 请求 #\(ActivityRowModel.shortID(for: requestID))")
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
        let requestID = UUID()
        let requestStart = now.addingTimeInterval(-30)
        var request = row(.succeeded, ms: 16000, age: 30)
        request.id = requestID
        request.didFallback = true
        request.attempts = [
            ActivityAttemptModel(attempt: 1, provider: "Provider A", model: "first-model",
                                 label: "Provider A · first-model", statusCode: 429,
                                 outcome: .httpError, durationMS: 4000),
            ActivityAttemptModel(attempt: 2, provider: "Provider B", model: "deepseek-chat",
                                 label: "Provider B · deepseek-chat", statusCode: 200,
                                 outcome: .success, durationMS: 12000),
        ]
        let failed = attemptRow(requestID, startedAt: requestStart, index: 1, count: 2,
                                phase: .fallenBack, provider: "Provider A", model: "first-model",
                                elapsed: 4000, statusCode: 429, result: .httpError)
        let success = attemptRow(requestID, startedAt: requestStart.addingTimeInterval(4), index: 2, count: 2,
                                 phase: .succeeded, provider: "Provider B", model: "deepseek-chat", elapsed: 12_000)
        let slow = row(.inFlight, ms: 70000, age: 70)
        let older = row(.failed, ms: 1000, age: 120)
        let model = ActivityViewModel()
        model.ingest(rows: [success, slow, failed, older], requestRows: [request, slow, older],
                     activeCount: 1, generatedAt: now)
        // 进行中的请求组仍排在最前；筛选计数按行。
        #expect(model.visibleRows.first?.id == slow.id)
        #expect(model.filterCount(for: .all) == 4)
        #expect(model.timeWindow.rawValue == 120)
        #expect(model.timeWindow.tick(1) == "−30s")
        // 时间线按尝试行绘制：进行中 1 行 + 该请求 2 行 + 更早失败请求 1 行。
        #expect(model.lanes.count == 4)
        #expect(model.lanes.map(\.request.id) == [slow.id, success.id, failed.id, older.id])
        model.timeWindow = .minute
        // 超出时间范围的行按各自结束时刻退出（older 结束于 119 秒前）。
        #expect(model.lanes.count == 3)
        model.filter = .fallback
        // 自动切换筛选保留关联的各行：成功重试行与失败旧尝试各自成行，计数 2。
        #expect(model.lanes.count == 2)
        #expect(model.lanes.map(\.request.id) == [success.id, failed.id])
        #expect(model.lanes.first?.bands.map(\.kind) == [.neutral])
        #expect(model.lanes.last?.bands.map(\.kind) == [.failed])
        #expect(model.visibleRows.map(\.id) == [success.id, failed.id])
        #expect(model.filterCount(for: .fallback) == 2)
        model.query = "first-model"
        #expect(model.visibleRows.map(\.id) == [failed.id])
        #expect(model.filterCount(for: .all) == 1)
        #expect(model.lanes.first?.request.groupID == requestID)
        model.query = ""
        model.filter = .failed
        // 失败筛选只保留失败行：旧尝试行与更早的失败请求，最终成功的重试行不出现（计数不随时间范围变）。
        #expect(model.filterCount(for: .failed) == 2)
        #expect(model.visibleRows.map(\.id) == [failed.id, older.id])
        // 时间范围仍是 60 秒：更早的失败请求结束于 119 秒前，已退出时间线，只剩这条失败行。
        #expect(model.lanes.map(\.request.id) == [failed.id])
        model.timeWindow = .five
        #expect(model.lanes.map(\.request.id) == [failed.id, older.id])
        model.togglePause()
        model.refresh()
        #expect(model.generatedAt == now)
    }
}
