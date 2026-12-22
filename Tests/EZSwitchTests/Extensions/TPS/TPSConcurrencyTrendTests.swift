import Foundation
import Testing
@testable import EZSwitch

@Suite("TPS concurrency trend")
@MainActor
struct TPSConcurrencyTrendTests {
    private func estimate(_ generating: Int, _ waiting: Int, _ stalled: Int) -> CoreLiveThroughput.Estimate {
        .init(outputTPS: 0, generating: generating, waiting: waiting, stalled: stalled, unrated: 0)
    }

    @Test func recordsPointAndComputesTotal() throws {
        var trend = TPSConcurrencyTrend()
        trend.record(second: 1_000, coreID: UUID(), concurrent: 4, estimate: estimate(2, 1, 1))
        let point = try #require(trend.points.first)
        #expect(trend.points.count == 1)
        #expect(point.second == 1_000)
        #expect(point.generating == 2 && point.waiting == 1 && point.stalled == 1)
        #expect(point.total == 4)
    }

    @Test func keepsGapsEmptyAndReplacesDuplicateSeconds() {
        var trend = TPSConcurrencyTrend()
        let core = UUID()
        trend.record(second: 100, coreID: core, concurrent: 1, estimate: estimate(1, 0, 0))
        trend.record(second: 103, coreID: core, concurrent: 2, estimate: estimate(1, 1, 0))
        #expect(trend.points.map(\.second) == [100, 103])

        trend.record(second: 103, coreID: core, concurrent: 3, estimate: estimate(0, 1, 2))
        #expect(trend.points.map(\.second) == [100, 103])
        #expect(trend.points.last?.generating == 0)
        #expect(trend.points.last?.waiting == 1)
        #expect(trend.points.last?.stalled == 2)
        #expect(trend.points.last?.total == 3)
    }

    @Test func retainsOnlyTheLatestSixtySecondsByTimestamp() {
        var trend = TPSConcurrencyTrend()
        let core = UUID()
        for second in 100..<160 {
            trend.record(second: second, coreID: core, concurrent: 1, estimate: estimate(1, 0, 0))
        }
        #expect(trend.points.count == 60)
        #expect(trend.points.first?.second == 100)

        trend.record(second: 160, coreID: core, concurrent: 1, estimate: estimate(1, 0, 0))
        #expect(trend.points.count == 60)
        #expect(trend.points.first?.second == 101)
        #expect(trend.points.last?.second == 160)

        // 跨越缺失的秒位：旧点按时间戳过期，而不是按点数保留。
        trend.record(second: 221, coreID: core, concurrent: 1, estimate: estimate(1, 0, 0))
        #expect(trend.points.map(\.second) == [221])
    }

    @Test func earlierSecondOrCoreChangeClearsHistoryBeforeRecording() {
        let core = UUID()
        var trend = TPSConcurrencyTrend()
        for second in 100...102 {
            trend.record(second: second, coreID: core, concurrent: 1, estimate: estimate(1, 0, 0))
        }

        trend.record(second: 90, coreID: core, concurrent: 1, estimate: estimate(0, 1, 0))
        #expect(trend.points.map(\.second) == [90])
        trend.record(second: 91, coreID: core, concurrent: 2, estimate: estimate(2, 0, 0))
        #expect(trend.points.map(\.second) == [90, 91])

        trend.record(second: 95, coreID: UUID(), concurrent: 3, estimate: estimate(1, 1, 1))
        #expect(trend.points.map(\.second) == [95])
        #expect(trend.points.first?.total == 3)
    }

    @Test func skipsMissingNegativeOrMismatchedEstimates() {
        var trend = TPSConcurrencyTrend()
        let core = UUID()
        trend.record(second: 100, coreID: core, concurrent: 1, estimate: estimate(1, 0, 0))
        trend.record(second: 101, coreID: core, concurrent: 1, estimate: nil)
        trend.record(second: 102, coreID: core, concurrent: 1, estimate: estimate(-1, 2, 0))
        trend.record(second: 103, coreID: core, concurrent: 2, estimate: estimate(3, -1, 0))
        trend.record(second: 104, coreID: core, concurrent: 2, estimate: estimate(2, 1, -1))
        trend.record(second: 105, coreID: core, concurrent: 4, estimate: estimate(1, 1, 1))
        #expect(trend.points.map(\.second) == [100])

        trend.record(second: 106, coreID: core, concurrent: 1, estimate: estimate(0, 0, 1))
        #expect(trend.points.map(\.second) == [100, 106])
    }

    @Test func recordsValidIdleZeros() throws {
        var trend = TPSConcurrencyTrend()
        trend.record(second: 50, coreID: UUID(), concurrent: 0, estimate: estimate(0, 0, 0))
        let point = try #require(trend.points.first)
        #expect(trend.points.count == 1)
        #expect(point.second == 50)
        #expect(point.generating == 0 && point.waiting == 0 && point.stalled == 0)
        #expect(point.total == 0)
    }
}
