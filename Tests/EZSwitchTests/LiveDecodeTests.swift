import Foundation
import Testing
@testable import EZSwitch

struct LiveDecodeTests {
    private func frame() -> CoreLiveSnapshot {
        let time = Date(timeIntervalSince1970: 1_800_000_000.125)
        return CoreLiveSnapshot(coreID: UUID(), sequence: 8, generatedAt: time,
                                activity: .empty(generatedAt: time),
                                throughput: .init(concurrent: 3, rolling: .init(input: 23, output: 5.25),
                                                  samples: [.init(minute: 7, input: 21, output: 4)], historyError: false))
    }

    @Test func directAndWrappedFramesUseMillisecondDates() throws {
        let snapshot = frame()
        let json = String(decoding: try CoreLiveSnapshot.makeEncoder().encode(snapshot), as: UTF8.self)
        let envelopes = [json] + ["data", "snapshot", "payload"].map { "{\"type\":\"live\",\"\($0)\":\(json)}" }
        for envelope in envelopes {
            let decoded = try CoreLiveSnapshot.makeDecoder().decode(CoreStreamFrame.self, from: Data(envelope.utf8))
            guard case .live(let result) = decoded else {
                Issue.record("实时帧被降级为通用字典")
                continue
            }
            #expect(result == snapshot)
        }
    }

    @Test func otherEventsKeepTheirOriginalEnvelope() throws {
        for json in [#"{"type":"usage"}"#, #"{"data":{"config":{},"revision":7}}"#,
                     #"{"fallback":{"route":"r"}}"#, #"{"sequence":1,"coreID":"unknown","activity":{}}"#] {
            let bytes = Data(json.utf8)
            let decoded = try CoreLiveSnapshot.makeDecoder().decode(CoreStreamFrame.self, from: bytes)
            guard case .event(let result) = decoded else {
                Issue.record("普通事件被识别为实时帧")
                continue
            }
            let expected = try JSONDecoder().decode(CoreEvent.self, from: bytes)
            #expect(result == expected)
        }
        #expect(throws: DecodingError.self) {
            _ = try CoreLiveSnapshot.makeDecoder().decode(CoreStreamFrame.self, from: Data("[]".utf8))
        }
    }

    @MainActor @Test func typedObserverAndLegacyObserverShareOneOrderedStream() async throws {
        let fixture = CoreAuthFixture()
        let server = MockCoreServer(service: try CoreAuthService(directory: fixture.hostDirectory))
        let session = CoreSession(transport: CoreTransport(httpClient: server), credentials: StubCredentials(server.credential))
        defer { session.shutdown() }
        var received: [String] = []
        let token = session.addObserver(live: { received.append("live-\($0.sequence)") }) { event in
            if case .event(let object) = event { received.append(object["type"]?.stringValue ?? "unknown") }
        }
        session.select(mode: .connect, port: 39001)
        try #require(await eventually { !server.eventSources.isEmpty })
        let source = try #require(server.eventSources.first)
        let json = String(decoding: try CoreLiveSnapshot.makeEncoder().encode(frame()), as: UTF8.self)
        source.send(json: json)
        source.send(json: #"{"type":"usage"}"#)
        try #require(await eventually { received.count == 2 })
        #expect(received == ["live-8", "usage"])

        var raw: [CoreEvent] = []
        session.addObserver { event in
            if case .event(let object) = event { raw.append(object) }
        }
        source.send(json: "{\"data\":\(json),\"extra\":42}")
        try #require(await eventually { raw.count == 1 })
        #expect(raw.first?["extra"]?.intValue == 42)
        #expect(raw.first?["data"]?.objectValue?["sequence"]?.intValue == 8)
        #expect(received == ["live-8", "usage", "live-8"])
        session.removeObserver(token)
        source.send(json: json)
        try #require(await eventually { raw.count == 2 })
        #expect(received.count == 3)
        #expect(server.eventSources.count == 1)
    }
}
