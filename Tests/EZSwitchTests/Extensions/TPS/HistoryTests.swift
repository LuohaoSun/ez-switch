import Foundation
import Testing
@testable import EZSwitch

@MainActor struct HistoryTests {
    private func restore(_ store: UsageStore, minute: Int) async -> TPSMonitor {
        let model = TPSMonitor(meter: ActivityThroughput(startMinute: minute))
        await withCheckedContinuation { continuation in
            model.restore(from: store, now: Date(timeIntervalSince1970: Double(minute * 60 + 40))) {
                continuation.resume()
            }
        }
        return model
    }

    @Test func restoreAndContinue() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("usage.sqlite")
        let store = UsageStore(url: url)
        var record = UsageRecord(requestID: UUID(), timestamp: Date(timeIntervalSince1970: 98 * 60 + 48),
                                 routeID: "r", routeName: "r", remoteID: "m", provider: "p", model: "m",
                                 endpoint: "responses", attempt: 1, status: 200, outcome: "success",
                                 durationMS: 32_000, tokens: UsageTokens(input: 600, output: 90),
                                 performance: UsagePerformance(streaming: true, ttftMS: 2000, requestTTFTMS: 2000,
                                                               generationMS: 30_000, outputDeltaCount: 12))
        store.record(record)
        record.id = UUID()
        record.timestamp = Date(timeIntervalSince1970: 100 * 60 + 1)
        record.performance = nil
        store.record(record)
        record.id = UUID()
        record.timestamp = Date(timeIntervalSince1970: 39 * 60 + 45)
        record.performance = UsagePerformance(streaming: true, ttftMS: 0, requestTTFTMS: 0,
                                              generationMS: 30_000, outputDeltaCount: 10)
        store.record(record)
        let model = await restore(store, minute: 100)
        #expect(!model.historyError)
        #expect(model.samples.count == 60)
        #expect(model.samples.first?.output == 45)
        #expect(model.samples[58].input == 600)
        #expect(model.samples[58].output == 30)
        #expect(model.samples.last?.output == 60)
        #expect(model.rolling?.input == 600)
        #expect(model.rolling?.output == 90)
        let resumed = await restore(store, minute: 99)
        #expect(resumed.rolling?.input == 600)
        #expect(resumed.rolling?.output == 90)
        let shifted = resumed.meter.rolling(endingAt: 100 * 60)
        #expect(shifted.input == 0)
        #expect(shifted.output == 60)
        #expect(!model.samples.contains { $0.hasTraffic })
        model.meter.add(sent: 600, received: 180, input: 5, at: 100)
        model.tick(at: Date(timeIntervalSince1970: 6062))
        #expect(model.rolling?.input == 0)
        #expect(model.rolling?.output == 90)
        #expect(model.samples.last?.input == 605)
        #expect(model.samples.last?.output == 90)
        try await store.flush()
        let reopened = await restore(UsageStore(url: url), minute: 101)
        #expect(reopened.samples.last?.uploadRate == 10)
        #expect(reopened.samples.last?.downloadRate == 3)
        #expect(reopened.samples.filter(\.hasTraffic).count == 1)
        #expect(reopened.samples.last?.input == 600)
        try await store.clear()
        let cleared = await restore(store, minute: 101)
        #expect(!cleared.samples.contains { $0.hasTraffic || $0.input > 0 || $0.output > 0 })
    }
}
