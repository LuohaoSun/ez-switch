import Foundation
import Testing
@testable import EZSwitch

struct ProviderIconCacheTests {
    actor Recorder {
        var calls: [URL] = []
        func load(_ url: URL) -> Data? {
            calls.append(url)
            return url.host == "api.example.org" ? Data([1, 2]) : nil
        }
    }

    @Test func fallbackAndSharedDiskCache() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = Recorder()
        let cache = ProviderIconCache(directory: folder) { await recorder.load($0) }
        let urls = [URL(string: "https://example.org")!, URL(string: "https://api.example.org")!]
        for _ in 0..<10 { _ = await cache.lookup(urls) }
        for _ in 0..<100 {
            if !(await cache.lookup(urls)).pending { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let second = ProviderIconCache(directory: folder) { await recorder.load($0) }
        let reply = await second.lookup(urls)
        #expect(reply.png == Data([1, 2]))
        #expect(await recorder.calls == urls)
        let expired = await second.lookup(urls, now: Date().addingTimeInterval(86401))
        #expect(expired.pending)
        for _ in 0..<100 {
            if !(await second.lookup(urls)).pending { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(await recorder.calls == urls + [urls[0]])
    }

    @Test func originsContainNoSecrets() {
        let model = RemoteModel(id: UUID(), name: "Example · test", apiKey: "demo", model: "test", extraHeaders: [:],
                                apiEndpoints: .all(baseURL: "https://api.example.org/private?key=secret"),
                                homepage: "https://example.org/console")
        #expect(ProviderHomepage.origins(for: model).map(\.absoluteString) == ["https://example.org", "https://api.example.org"])
        for bad in ["https://a:b@example.org", "example.org?key=secret", "example.org#token", "file:///tmp/test"] {
            #expect(ProviderHomepage.normalized(bad) == nil)
        }
    }
}
