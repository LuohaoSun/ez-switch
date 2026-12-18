import AppKit
import SwiftUI
import Testing
@testable import EZSwitch

@MainActor struct PerformanceColumnsTests {
    @Test func sixEvenMetricsFitNarrowAndWideWindows() {
        let layout = TableRowLayout.performanceDetail
        for width: CGFloat in [610, 624, 640, 668, 832, 1140, 1600] {
            let columns = layout.resolvedWidths(total: width, count: 7)
            #expect(columns[0] >= 112)
            #expect(columns[1] >= 75)
            #expect(Set(columns.dropFirst()).count == 1)
            #expect(abs(columns.reduce(0, +) + layout.spacing * 6 - width) < 0.01)
        }
    }

    @Test func renderPerformanceRows() async throws {
        guard let path = ProcessInfo.processInfo.environment["EZS_LAYOUT_OUTPUT"] else { return }
        _ = NSApplication.shared
        let model = UsageViewModel(section: .performance)
        let store = UsageStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let sample = PerformanceSummary(attempts: 1000, requests: 987, failedAttempts: 12,
            ttftSamples: 980, tpsSamples: 953, ttftMeanMS: 568.4, tpsIncludingTTFT: 78.6, tpsExcludingTTFT: 145.7)
        let rows = [PerformanceGroupRow(id: "a", title: "Atlas-Pro-Long-Context-2026-12", subtitle: "Northwind", summary: sample),
                    PerformanceGroupRow(id: "b", title: "Orion", subtitle: "River", summary: .init(attempts: 2, requests: 2, failedAttempts: 2)),
                    PerformanceGroupRow(id: "c", title: "Nova", subtitle: "", summary: .init(attempts: 500, requests: 500, ttftMeanMS: 12352, tpsIncludingTTFT: 9.4, tpsExcludingTTFT: 1234.5))]
        await model.refreshPerformance { _, _, _ in PerformanceSnapshot(summary: sample, groups: rows) }
        for width in [672, 872, 1200] {
            let card = PerformanceView(model: model, store: store).comparisonCard.frame(width: CGFloat(width))
            let host = NSHostingView(rootView: card)
            host.frame.size = host.fittingSize
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path).appendingPathComponent("columns-\(width).png"))
        }
    }
}
