import Foundation
import Testing
@testable import EZSwitch

struct ActivityTimelineMotionTests {
    @Test func tinyPhasesRemainVisibleWithoutJoiningSeparateAttempts() throws {
        let bands = [ActivityBand(kind: .failed, start: 0.1, end: 0.2),
                     ActivityBand(kind: .network, start: 0.91, end: 0.911),
                     ActivityBand(kind: .output, start: 0.911, end: 1)]
        let strips = ActivityTimelineDrawing.strips(bands, width: 100)
        #expect(strips.count == 2)
        let last = try #require(strips.last)
        #expect(last.rect.minX > strips[0].rect.maxX)
        #expect(last.segments.first?.1.width == 2)
        #expect(last.segments.last?.1.maxX == last.rect.width)
        #expect(ActivityTimelineDrawing.strips(bands, width: 0).isEmpty)
    }

    @MainActor @Test func repeatedSnapshotsDoNotRestartMotionAndPauseFreezesTheClock() {
        let snapshot = Date(timeIntervalSince1970: 1_000)
        let model = ActivityViewModel(snapshotProvider: { .empty(generatedAt: snapshot) })
        model.refresh()
        let anchor = model.timelineAnchor
        model.refresh()
        #expect(model.timelineAnchor == anchor)
        model.togglePause()
        let frozen = model.timelineFreeze
        #expect(frozen != nil)
        model.refresh()
        #expect(model.timelineFreeze == frozen)
        model.togglePause()
        #expect(model.timelineFreeze == nil)
        #expect(model.timelineAnchor == anchor)
    }

    @Test func elapsedStopsAtPredictionLimitAndRejectsInvalidClocks() {
        #expect(ActivityTimelineMotion.elapsed(since: 10, now: 10.5) == 0.5)
        #expect(ActivityTimelineMotion.elapsed(since: 10, now: 20) == 1.25)
        #expect(ActivityTimelineMotion.elapsed(since: 10, now: 9) == 0)
        for invalid in [TimeInterval.nan, .infinity, -.infinity] {
            #expect(ActivityTimelineMotion.elapsed(since: invalid, now: 10) == 0)
            #expect(ActivityTimelineMotion.elapsed(since: 10, now: invalid) == 0)
        }
    }

    @Test func onlyTheLiveTailGrows() {
        let bands = [ActivityBand(kind: .waiting, start: 0.5, end: 0.75),
                     ActivityBand(kind: .output, start: 0.75, end: 1)]
        let shiftedWait = ActivityBand(kind: .waiting, start: 0.375, end: 0.625)
        let active = ActivityTimelineMotion.shifted(bands, elapsed: 7.5, window: .minute, active: true)
        #expect(active == [shiftedWait, ActivityBand(kind: .output, start: 0.625, end: 1)])
        let finished = ActivityTimelineMotion.shifted(bands, elapsed: 15, window: .twoMinutes, active: false)
        #expect(finished == [shiftedWait, ActivityBand(kind: .output, start: 0.625, end: 0.875)])
    }

    @Test func disappearingBandsAreRemovedAndPartialBandsAreClipped() {
        let bands = [ActivityBand(kind: .failed, start: 0, end: 0.125),
                     ActivityBand(kind: .output, start: 0.125, end: 0.5)]
        let clipped = ActivityTimelineMotion.shifted(bands, elapsed: 15, window: .minute, active: false)
        #expect(clipped == [ActivityBand(kind: .output, start: 0, end: 0.25)])
        #expect(ActivityTimelineMotion.shifted(bands, elapsed: 30, window: .minute, active: false).isEmpty)
        #expect(ActivityTimelineMotion.shifted([], elapsed: 1, window: .minute, active: true).isEmpty)
    }

    @Test func invalidDeltasLeaveBandsInPlace() {
        let bands = [ActivityBand(kind: .network, start: 0.25, end: 0.5)]
        for delta in [TimeInterval.nan, .infinity, -.infinity, -1, 0] {
            #expect(ActivityTimelineMotion.shifted(bands, elapsed: delta, window: .five, active: false) == bands)
        }
    }
}
