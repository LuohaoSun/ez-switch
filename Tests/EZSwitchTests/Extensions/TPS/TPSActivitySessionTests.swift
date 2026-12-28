import Foundation
import Testing
@testable import EZSwitch

@MainActor
struct TPSActivitySessionTests {
    private let now = Date(timeIntervalSince1970: 1_780_000_000)

    private func request(_ route: String, age: Int, ended: Int? = nil) -> ActivityRequest {
        ActivityRequest(id: UUID(), route: route, routeName: "展示名", endpoint: "chat", method: "POST",
                        startedAt: now.addingTimeInterval(-Double(age)),
                        endedAt: ended.map { now.addingTimeInterval(-Double($0)) },
                        status: ended == nil ? .inFlight : .succeeded, elapsedMS: (age - (ended ?? 0)) * 1000,
                        attempts: [], fallbacks: [], tokens: UsageTokens())
    }

    private func push(_ requests: [ActivityRequest], into mirror: CoreLiveMirror, after: Double = 0) {
        let snapshot = ActivitySnapshot(generatedAt: now.addingTimeInterval(after),
                                        activeCount: requests.filter { $0.endedAt == nil }.count,
                                        capacity: 300, evictedCount: 0, requests: requests)
        CoreLive.accept(CoreLive.makeSnapshot(activity: snapshot, throughput: nil), into: mirror)
    }

    @Test func loadsLastMinuteWithActiveFirstAndNewestCompletionNext() throws {
        let mirror = CoreLiveMirror()
        push([request("recent", age: 75, ended: 1), request("older", age: 20, ended: 15),
              request("expired", age: 90, ended: 60), request("running", age: 120)], into: mirror)
        let session = TPSActivitySession(source: mirror)
        let lanes = session.model.lanes
        #expect(session.model.timeWindow == .minute)
        #expect(lanes.map { $0.request.routeName } == ["running", "recent", "older"])
        let lane = try #require(lanes.first)
        #expect(lane.bands.first?.start == 0)
        #expect(lane.bands.last?.end == 1)
        #expect(lane.help.contains("TTFT") && lane.help.contains("TPS"))
    }

    @Test func scrollableRowsExpireAndClosedPanelStopsObserving() {
        let mirror = CoreLiveMirror()
        let session = TPSActivitySession(source: mirror)
        let rows = (0..<12).map { request("sub", age: 20 + $0, ended: 1) }
        push(rows, into: mirror)
        #expect(session.model.lanes.count == 12)
        push(rows, into: mirror, after: 59)
        #expect(session.model.lanes.isEmpty)
        session.stop()
        push([request("later", age: 2)], into: mirror)
        #expect(session.model.lanes.isEmpty)
        #expect(TPSActivitySession(source: mirror).model.lanes.count == 1)
    }

    @Test func panelLeavesPausedPageAndOriginalRouteNamesAlone() {
        let mirror = CoreLiveMirror()
        push([request("sub", age: 5)], into: mirror)
        let page = ActivityViewModel { mirror.activity }
        page.refresh()
        page.paused = true
        let session = TPSActivitySession(source: mirror)
        #expect(session.model.lanes.first?.request.routeName == "sub")
        #expect(mirror.activity.requests.first?.routeName == "展示名")
        push([], into: mirror, after: 1)
        #expect(session.model.lanes.isEmpty)
        #expect(page.lanes.first?.request.routeName == "展示名")
    }

    /// 自动切换的请求在弹窗里按上游尝试拆成独立行（独立 UUID，共用 requestID），
    /// 不再把多次尝试合并进同一条时间条；请求总数与并发仍按请求计。
    @Test func fallbackRequestKeepsOneLanePerAttemptSharingRequestID() throws {
        let mirror = CoreLiveMirror()
        let id = UUID()
        let first = ActivityAttempt(id: 1, remoteID: "a", provider: "OpenAI", model: "gpt-5",
                                    label: "OpenAI · gpt-5", source: "api", endpoint: "chat",
                                    startedAt: now.addingTimeInterval(-30), endedAt: now.addingTimeInterval(-29),
                                    durationMS: 1000, outcome: .httpError, statusCode: 429, reason: "HTTP 429",
                                    tokens: UsageTokens(), performance: nil)
        let second = ActivityAttempt(id: 2, remoteID: "b", provider: "DeepSeek", model: "deepseek-chat",
                                     label: "DeepSeek · deepseek-chat", source: "api", endpoint: "chat",
                                     startedAt: now.addingTimeInterval(-29), endedAt: nil, durationMS: nil,
                                     outcome: .pending, statusCode: nil, reason: nil, tokens: UsageTokens(),
                                     performance: nil, firstOutputMS: 500, lastOutputMS: 28_500)
        let request = ActivityRequest(id: id, route: "route-id", routeName: "展示名", endpoint: "chat",
                                      method: "POST", startedAt: now.addingTimeInterval(-30), endedAt: nil,
                                      status: .receiving, elapsedMS: 30_000, attempts: [first, second],
                                      fallbacks: [], tokens: UsageTokens())
        push([request], into: mirror)
        let session = TPSActivitySession(source: mirror)
        let lanes = session.model.lanes

        #expect(lanes.count == 2)
        #expect(Set(lanes.map(\.id)).count == 2)
        #expect(lanes.allSatisfy { $0.request.requestID == id })
        #expect(Set(lanes.map(\.request.attemptIndex)) == [1, 2])
        // 弹窗只留一列：两行都显示路由 ID，并各自标出本次尝试的供应商与模型。
        #expect(lanes.allSatisfy { $0.request.routeName == "route-id" })
        let failed = try #require(lanes.first { $0.request.attemptIndex == 1 })
        #expect(failed.request.upstreamModel == "gpt-5")
        #expect(failed.bands.map(\.kind) == [.failed])
        let live = try #require(lanes.first { $0.request.attemptIndex == 2 })
        // 进行中的尝试条右端贴着"现在"；旧尝试的失败条只覆盖自己那一秒。
        #expect(live.bands.map(\.kind) == [.waiting, .output] && live.bands.last?.end == 1)
        #expect(live.request.upstreamModel == "deepseek-chat")
        #expect(live.help.contains("DeepSeek") && live.help.contains("TTFT"))
        // 拆行只影响时间线：请求行、并发与进行中统计仍按请求计一次。
        #expect(session.model.requestRows.count == 1)
        #expect(session.model.activeCount == 1)
        #expect(session.model.activeRows.count == 1)
    }
}
