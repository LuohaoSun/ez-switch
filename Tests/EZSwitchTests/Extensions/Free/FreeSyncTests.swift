import Foundation
import Testing
@testable import EZSwitch

@MainActor struct FreeSyncTests {
    private actor Calls {
        var count = 0
        func increment() { count += 1 }
    }

    private func fixture(_ dir: URL) throws -> ConfigStore {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("test.json")
        let remotes = ["A · paid", "A · other", "B · my-Free", "C · "].map {
            RemoteModel(id: UUID(), name: $0, apiKey: "fixture", model: splitProviderModel($0).model,
                        extraHeaders: [:], apiEndpoints: .all(baseURL: "https://example.org"))
        }
        try JSONEncoder().encode(AppConfig(remotes: remotes)).write(to: url)
        return ConfigStore(configURL: url)
    }

    @Test func syncCommitsOnceAndPersistsWithPartialFailure() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try fixture(dir)
        let calls = Calls()
        let service = FreeExtension { remote, _, _ in
            await calls.increment()
            if remote.name.hasPrefix("B ·") { throw URLError(.timedOut) }
            return ["vendor:FREE", "other", "vendor:FREE"]
        }
        try await service.synchronize(store)
        #expect(await calls.count == 0)
        var settings = store.config.extensions
        try FreeSettings(enabled: true, request: UUID()).write(to: &settings)
        try store.saveOrganization(settings)
        let before = store.coreRevision
        try await service.synchronize(store)
        #expect(await calls.count == 3)
        #expect(store.coreRevision == before + 1)
        let route = try #require(store.config.fakes.first)
        #expect(route.fakeModelID == "free" && route.orderedRemoteIDs.count == 3)
        let state = FreeSettings.read(store.config.extensions)
        #expect(state.unavailable == ["B"] && state.request == state.completed)
        #expect(FreeSettings.read(store.coreSnapshot().config.extensions) == state)
        #expect(state.imported.count == 2)
        let disk = try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: store.configURL))
        #expect(disk == store.config)
        #expect(disk.remotes.allSatisfy { $0.apiKey == "fixture" })
        #expect(!store.coreSnapshot().config.remotes.contains { $0.apiKey == "fixture" })
    }

    @Test func startupManualTriggerAndDisable() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try fixture(dir)
        let calls = Calls()
        let service = FreeExtension { _, _, _ in await calls.increment(); return ["free-1"] }
        func change(_ enabled: Bool) throws {
            var settings = store.config.extensions
            var info = FreeSettings.read(settings)
            info.enabled = enabled
            info.request = UUID()
            try info.write(to: &settings)
            try store.saveOrganization(settings)
        }
        try change(true)
        service.start(in: store)
        for n in 1...2 {
            if n == 2 { try change(true) }
            for _ in 0..<100 {
                let info = FreeSettings.read(store.config.extensions)
                if info.completed == info.request { break }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            #expect(await calls.count == n * 3)
            #expect(store.config.fakes.count == 1)
        }
        try change(false)
        try await Task.sleep(nanoseconds: 650_000_000)
        #expect(await calls.count == 6)
        #expect(store.config.fakes.first?.orderedRemoteIDs.count == 3)
    }
}
