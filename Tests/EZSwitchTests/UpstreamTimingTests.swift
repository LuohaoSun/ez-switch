import Foundation
import Testing
@testable import EZSwitch

struct UpstreamTimingTests {
    @Test func cacheLookupsBeforeOneNetworkLoadDoNotDiscardItsTiming() {
        typealias Fetch = URLSessionTaskMetrics.ResourceFetchType
        func selected(_ types: [Fetch], redirects: Int = 0) -> Int? {
            UpstreamTiming.singleNetworkLoad(Array(types.indices), redirects: redirects) { types[$0] }
        }
        #expect(selected([.networkLoad]) == 0)
        #expect(selected([.localCache, .networkLoad]) == 1)
        #expect(selected([.localCache, .localCache, .networkLoad]) == 2)
        #expect(selected([]) == nil)
        #expect(selected([.localCache]) == nil)
        #expect(selected([.networkLoad, .localCache]) == nil)
        #expect(selected([.networkLoad, .networkLoad]) == nil)
        #expect(selected([.networkLoad, .localCache, .networkLoad]) == nil)
        #expect(selected([.unknown, .networkLoad]) == nil)
        #expect(selected([.serverPush, .networkLoad]) == nil)
        #expect(selected([.localCache, .networkLoad], redirects: 1) == nil)
    }

    private let start = Date(timeIntervalSinceReferenceDate: 0)

    private func timing(reused: Bool = false, end: Double? = 4, first: Double? = 7,
                        dnsStart: Double? = 0.25, dnsEnd: Double? = 0.75,
                        connect: Double? = 0.5, connected: Double? = 1.5) -> HTTPTransactionTiming? {
        HTTPTransactionTiming(requestStart: start.addingTimeInterval(2), requestEnd: end.map(start.addingTimeInterval),
                              responseStart: first.map(start.addingTimeInterval), reused: reused,
                              dnsStart: dnsStart.map(start.addingTimeInterval), dnsEnd: dnsEnd.map(start.addingTimeInterval),
                              connectStart: connect.map(start.addingTimeInterval), connectEnd: connected.map(start.addingTimeInterval))
    }

    @Test func overlappingDNSAndConnectionAreCountedOnce() throws {
        let result = try #require(timing()?.breakdown(attemptStart: start, ttftMS: 8000))
        #expect(result == TTFTBreakdown(preparationMS: 750, connectionMS: 1250, uploadMS: 2000,
                                       responseWaitMS: 3000, firstOutputMS: 1000))
        #expect(result.networkShare == 3250.0 / 8000)
        let perf = UsagePerformance(streaming: true, ttftMS: 8000, requestTTFTMS: 10000, breakdown: result)
        #expect(perf.requestBreakdown?.priorWaitMS == 2000)
        #expect(perf.requestBreakdown?.networkShare == 0.325)
    }

    @Test func reusedConnectionDoesNotAttributeQueueingToNetwork() throws {
        let t = timing(reused: true, dnsStart: nil, dnsEnd: nil, connect: nil, connected: nil)
        let result = try #require(t?.breakdown(attemptStart: start, ttftMS: 8000))
        #expect(result.connectionMS == 0)
        #expect(result.preparationMS == 2000)
        #expect(result.networkShare == 0.25)
    }

    @Test func incompleteOverlappingOrInconsistentTimesStayUnknown() {
        #expect(timing(end: nil) == nil)
        #expect(timing(end: 8) == nil)
        #expect(timing(first: nil) == nil)
        #expect(timing(dnsStart: nil) == nil)
        #expect(timing(connect: nil, connected: nil) == nil)
        #expect(timing(connected: 3) == nil)
        #expect(timing()?.breakdown(attemptStart: start, ttftMS: 6999) == nil)
        #expect(timing()?.breakdown(attemptStart: start, ttftMS: .infinity) == nil)
        let zero = TTFTBreakdown(preparationMS: 0, connectionMS: 0, uploadMS: 0, responseWaitMS: 0, firstOutputMS: 0)
        #expect(zero.networkShare == nil)
        #expect(zero.validated(for: 0) == nil)
    }
}
