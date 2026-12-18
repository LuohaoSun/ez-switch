import Foundation
import Testing
@testable import EZSwitch

@MainActor struct FreeSyncTests {
    private actor Calls {
        var count = 0
        func increment() { count += 1 }
    }

    @Test func dailyIntervalsMigrateAndResumeFromLastUpdate() throws {
        #expect(FreeSettings.intervals == [1440, 2880, 10080, 0])
        var info = FreeSettings(enabled: true)
        info.updated = 1000
        for old in [15, 30, 60, 180, 360, 720] {
            info.intervalMinutes = old
            #expect(info.interval == 1440)
        }
        for days in [1, 2, 7] {
            info.intervalMinutes = days * 1440
            #expect(info.firstDelay(now: 1120, justEnabled: false) == days * 86400 - 120)
            #expect(info.firstDelay(now: 1120, justEnabled: true) == 0)
            #expect(info.firstDelay(now: 1000 + days * 86400, justEnabled: false) == 0)
        }
        info.intervalMinutes = 0
        #expect(info.firstDelay(now: 1120, justEnabled: true) == nil)
        info.request = UUID()
        #expect(info.firstDelay(now: 1120, justEnabled: false) == 0)
    }

    @Test func manualOnlyPersistsAndDoesNotRunOnStartupOrConfigChanges() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try fixture(dir)
        let calls = Calls()
        let service = FreeExtension { _, _, _ in await calls.increment(); return ["free"] }
        var settings = store.config.extensions
        var info = FreeSettings(enabled: true)
        try info.write(to: &settings)
        #expect(FreeSettings.read(settings).interval == 1440)
        for interval in FreeSettings.intervals {
            info.intervalMinutes = interval
            try info.write(to: &settings)
            #expect(FreeSettings.read(settings).interval == interval)
        }
        try store.saveOrganization(settings)
        service.start(in: store)
        try await Task.sleep(for: .milliseconds(450))
        #expect(await calls.count == 0)
        #expect(store.addModel(provider: "A", model: "new") == nil)
        try await Task.sleep(for: .milliseconds(450))
        #expect(await calls.count == 0)
        info.request = UUID()
        try info.write(to: &settings)
        try store.saveOrganization(settings)
        for _ in 0..<80 {
            if FreeSettings.read(store.config.extensions).completed == info.request { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(FreeSettings.read(store.config.extensions).completed == info.request)
        #expect(await calls.count == 3)
        service.start(in: store)
        try await Task.sleep(for: .milliseconds(450))
        #expect(await calls.count == 3)
    }

    @Test func concurrentCatalogsHaveOneThreeSecondDeadline() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try fixture(dir)
        var config = store.config
        for i in 1...6 {
            var remote = config.remotes[0]
            remote.id = UUID()
            remote.name = "P\(i) · paid"
            config.remotes.append(remote)
        }
        try FreeSettings(enabled: true).write(to: &config.extensions)
        _ = try store.applyCoreEdit(JSONEncoder().encode(CoreConfigEdit(baseRevision: store.coreRevision, config: config)))
        let calls = Calls()
        let service = FreeExtension { remote, _, _ in
            await calls.increment()
            if remote.name.hasPrefix("P6 ·") { return ["new:FREE"] }
            try await Task.sleep(for: .seconds(10))
            return ["late-free"]
        }
        let start = ContinuousClock.now
        try await service.synchronize(store)
        let elapsed = start.duration(to: .now)
        #expect(elapsed >= .milliseconds(2900) && elapsed < .seconds(5))
        #expect(await calls.count == 9)
        #expect(FreeSettings.read(store.config.extensions).unavailable.count == 8)
        #expect(store.config.fakes.first?.orderedRemoteIDs.count == 2)
        #expect(store.config.remotes.contains { $0.model == "new:FREE" })
        #expect(!store.config.remotes.contains { $0.model == "late-free" })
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
