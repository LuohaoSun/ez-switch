import AppKit
import Testing
@testable import EZSwitch

struct ActivityThroughputTests {
    @MainActor @Test func mouseOpeningClearsOnlyInitialFocus() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 384, height: 44),
                              styleMask: .titled, backing: .buffered, defer: false)
        let control = NSButton(title: "今日用量", target: nil, action: nil)
        window.contentView = control
        #expect(window.makeFirstResponder(control))
        TPSExtension.prepareInitialFocus(in: window, event: .leftMouseDown)
        #expect(window.firstResponder === window)
        #expect(window.makeFirstResponder(control))
        TPSExtension.prepareInitialFocus(in: window, event: .keyDown)
        #expect(window.firstResponder === control)
    }

    @MainActor @Test func concurrentRequestsCountOnceAcrossFallbackAndCancellation() {
        let activity = ActivityStore()
        let monitor = TPSMonitor()
        let first = ActivityRequestStart(requestID: UUID(), route: "a", routeName: "a", endpoint: "chat", method: "POST", startedAt: Date())
        var other = first
        other.requestID = UUID()
        activity.start(first)
        activity.start(first)
        activity.fallback(requestID: first.requestID, from: "a", to: "b", reason: .connectionFailure, at: Date())
        activity.start(other)
        monitor.updateConcurrency(from: activity)
        #expect(monitor.concurrent == 2)
        for request in [first, other] {
            activity.finish(requestID: request.requestID, status: .cancelled, outcome: nil, statusCode: nil,
                            reason: nil, selectedAttempt: nil, tokens: UsageTokens(), performance: nil, at: Date())
            monitor.updateConcurrency(from: activity)
            #expect(monitor.concurrent == activity.snapshot().activeCount)
        }
        #expect(monitor.concurrent == 0)
    }

    @MainActor @Test func rollingWindowCrossesMinuteAndExpiresBySecond() {
        let model = TPSMonitor()
        func date(_ t: Int) -> Date { Date(timeIntervalSince1970: Double(t)) }
        model.meter.recordUsage(UsageTokens(input: 100000, output: 1000), started: date(6050),
                                performance: nil, ended: date(6070))
        model.meter.recordUsage(UsageTokens(input: 50000, output: 1000), started: date(6060),
                                performance: nil, ended: date(6080))
        model.tick(at: date(6082))
        #expect(model.rolling?.input == 150000)
        #expect(model.rolling?.output == 2000)
        #expect(model.samples.last?.input == 100000)
        let history = model.samples
        model.tick(at: date(6110))
        #expect(model.rolling?.input == 150000)
        model.tick(at: date(6112))
        #expect(model.rolling?.input == 50000)
        #expect(model.samples == history)
        model.tick(at: date(6122))
        #expect(model.rolling?.input == 0)
        #expect(model.rolling?.output == 2000)
        #expect(model.samples.last?.input == 50000)
        model.tick(at: date(6142))
        #expect(model.rolling?.output == 0)
    }

    @Test func calibrationOnlyCorrectsEventsStillInWindow() {
        let meter = ActivityThroughput()
        var stream = ActivityThroughput.Stream(monitor: meter)
        stream.observe(cumulative: 2, second: 6000)
        stream.observe(cumulative: 5, second: 6059)
        stream.observe(cumulative: 10, second: 6061)
        #expect(meter.rolling(endingAt: 6062).output == 8)
        stream.calibrate(output: 100, second: 6062)
        #expect(meter.rolling(endingAt: 6062).output == 80)
        #expect(meter.rolling(endingAt: 6120).output == 50)
        #expect(meter.rolling(endingAt: 6122).output == 0)
        #expect(meter.snapshot(at: 102).suffix(2).map(\.output) == [50, 50])
    }

    @Test func onlyCompletedMinutesAndNoStaleTokens() {
        let meter = ActivityThroughput()
        meter.add(input: 250, output: 200, at: 1)
        meter.add(input: 14, output: 99, at: 1)
        meter.add(input: 76, at: 2)
        let history = meter.snapshot(at: 2)
        #expect(history.count == 60)
        #expect(history.last?.input == 264)
        #expect(history.last?.output == 299)
        #expect(meter.snapshot(at: 61).first?.input == 264)
        #expect(meter.snapshot(at: 62).first?.input == 76)
        meter.add(output: 111, at: 62)
        meter.add(input: 100, at: 1)
        #expect(meter.snapshot(at: 63).last?.output == 111)
        #expect(meter.snapshot(at: 63).last?.input == 0)
        #expect(meter.snapshot(at: 200).allSatisfy { $0.input == 0 && $0.output == 0 })
    }

    @Test func concurrentStreamsCorrectOnlyTheirOwnMinutes() {
        let meter = ActivityThroughput()
        var a = ActivityThroughput.Stream(monitor: meter)
        var b = ActivityThroughput.Stream(monitor: meter)
        a.observe(cumulative: 2, second: 21 * 60)
        a.observe(cumulative: 2, second: 22 * 60)
        b.observe(cumulative: 4, second: 21 * 60)
        a.observe(cumulative: 3, second: 23 * 60)
        #expect(meter.snapshot(at: 24).suffix(3).map(\.output) == [6, 0, 1])
        a.calibrate(output: 12, second: 24 * 60)
        b.calibrate(output: nil, second: 24 * 60)
        #expect(meter.snapshot(at: 24).suffix(3).map(\.output) == [12, 0, 4])
        b.calibrate(output: 2, second: 24 * 60)
        #expect(meter.snapshot(at: 24).suffix(3).map(\.output) == [10, 0, 4])
    }

    @Test func longStreamUsesWholeStreamTotalAndIgnoresHeartbeats() {
        let meter = ActivityThroughput()
        var stream = ActivityThroughput.Stream(monitor: meter)
        let parser = PerformanceAccumulator(source: .chat, streaming: true)
        for i in 0..<130 {
            let payload = ": heartbeat\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"hello\"}}]}\n\n"
            stream.observe(cumulative: parser.ingest(Data(payload.utf8)), second: i * 60)
        }
        #expect(meter.snapshot(at: 130).allSatisfy { $0.output == 1 })
        stream.calibrate(output: 260, second: 130 * 60)
        #expect(meter.snapshot(at: 130).allSatisfy { $0.output == 2 })
    }

    @Test func delayedUsageRespectsCalendarBoundaryAndIndependentScales() throws {
        let meter = ActivityThroughput()
        let start = Date(timeIntervalSince1970: 6059.99)
        let end = Date(timeIntervalSince1970: 6060)
        meter.recordUsage(UsageTokens(input: 60000, output: 600), started: start, performance: nil, ended: end)
        let streaming = UsagePerformance(streaming: true, outputDeltaCount: 3)
        meter.recordUsage(UsageTokens(input: 60000, output: 1200), started: start, performance: streaming, ended: end)
        let history = meter.snapshot(at: 102)
        let previous = try #require(history.dropLast().last)
        #expect(previous.input == 120000)
        #expect(previous.output == 0)
        #expect(history.last?.output == 600)
        #expect(history.last?.input == 0)
        let tokens = ActivityRateScale(history)
        #expect(tokens.leftPeak == 120000 && tokens.rightPeak == 600)
        #expect(tokens.leftMax >= 120000 && tokens.rightMax < 1200)
    }

    @MainActor @Test func snapshotsOnlyChangeAtMinuteBoundaries() {
        let meter = ActivityThroughput()
        let model = TPSMonitor(meter: meter)
        model.refresh(at: 100)
        meter.add(input: 120, at: 99)
        model.refresh(at: 100)
        #expect(model.samples.last?.input == 0)
        model.refresh(at: 101)
        #expect(model.samples.dropLast().last?.input == 120)
        #expect(model.samples.last?.minute == 100)
    }

    @Test func compactLabel() {
        #expect(TPSFormat.compact(0) == "0")
        #expect(TPSFormat.compact(81.4) == "81.4")
        #expect(TPSFormat.compact(28422) == "28.4k")
        #expect(TPSFormat.compact(1_800_000) == "1.8M")
        #expect(TPSFormat.compact(.nan) == "—")
    }

    @Test func optionalSettingsPreserveOtherKeys() {
        var settings = ExtensionSettings()
        #expect(!settings.tpsEnabled)
        settings.setExtensionValue(.object(["future": .int(7)]), for: "tps")
        settings.tpsEnabled = true
        #expect(settings.tpsEnabled)
        settings.tpsEnabled = false
        #expect(!settings.tpsEnabled)
        #expect(settings.extensionValue(for: "tps")?.objectValue?["future"] == .int(7))
        settings.setExtensionValue(.string("unknown"), for: "tps")
        settings.tpsEnabled = true
        #expect(!settings.tpsEnabled)
        #expect(settings.extensionValue(for: "tps") == .string("unknown"))
    }

    @MainActor @Test func firstMenuImageDoesNotDependOnButtonLayoutOrCoreData() throws {
        _ = NSApplication.shared
        let button = NSButton(frame: .zero)
        TPSExtension.applyIndicator(concurrent: 0, output: "—", to: button)
        let initial = try #require(button.image)
        #expect(initial.isTemplate)
        #expect(initial.size == NSSize(width: 64, height: 22))
        #expect(button.imagePosition == .imageOnly)
        button.frame.size = NSSize(width: 78, height: 24)
        TPSExtension.applyIndicator(concurrent: 0, output: "—", to: button)
        #expect(button.image === initial)
        TPSExtension.applyIndicator(concurrent: 2, output: TPSFormat.approximateTPS(8_300), to: button)
        #expect(button.image !== initial)
        #expect(button.image?.size == initial.size)
        #expect(button.toolTip?.contains("并发请求 2 个") == true)
        #expect(button.toolTip?.contains("≈8.3k TPS") == true)
        #expect(button.toolTip?.contains("TPM") == false)
    }

    @MainActor @Test func menuIndicatorKeepsStableSizeAndContrast() {
        let idle = TPSExtension.indicator(concurrency: "0", output: TPSFormat.approximateTPS(0))
        let busy = TPSExtension.indicator(concurrency: "999+", output: TPSFormat.approximateTPS(99_900_000_000))
        #expect(idle.size == busy.size)
        #expect(idle.size == NSSize(width: 64, height: 22))
        #expect(idle.isTemplate && busy.isTemplate)
        #expect(BuiltinExtensions.panes.contains { $0.id == "tps" })
    }

    /// 常见读数共用同一字号：数字位数变化不会让字号跳动；只有极端读数才缩小。
    @MainActor @Test func menuIndicatorFontSizeStaysFixedForCommonReadings() {
        let common = [(0, "0 TPS"), (3, "≈8.3k TPS"), (12, "≈81.4 TPS"),
                      (999, "≈999 TPS"), (1000, "<0.1 TPS"), (5, "—")]
        let sizes = Set(common.map { TPSExtension.indicatorFontSize(concurrent: $0.0, output: $0.1) })
        #expect(sizes == [9])
        #expect(TPSExtension.indicatorFontSize(concurrent: 0, output: "≈99.9M TPS") < 9)
    }
}
