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
}
