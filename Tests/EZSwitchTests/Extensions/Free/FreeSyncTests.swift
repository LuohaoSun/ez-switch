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
        let host = try fixture(dir)
        let store = client(host)
        let calls = Calls()
        let service = FreeExtension { _ in await calls.increment(); return ["free"] }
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
        let host = try fixture(dir)
        var config = host.config
        for i in 1...6 {
            var remote = config.remotes[0]
            remote.id = UUID()
            remote.name = "P\(i) · paid"
            config.remotes.append(remote)
        }
        try FreeSettings(enabled: true).write(to: &config.extensions)
        _ = try host.applyCoreEdit(JSONEncoder().encode(CoreConfigEdit(baseRevision: host.coreRevision, config: config)))
        let store = client(host)
        let calls = Calls()
        let service = FreeExtension { remote in
            await calls.increment()
            if remote.name.hasPrefix("P6 ·") { return ["new:FREE"] }
            try await Task.sleep(for: .seconds(10))
            return ["late-free"]
        }
        let start = ContinuousClock.now
        service.start(in: store)
        try await waitForSync(store)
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

    private func client(_ host: ConfigStore) -> ConfigStore {
        let mirror = ConfigStore(remoteRequest: { path, method, body in
            guard path == CoreConfigSync.path, method == "PUT", let body else { throw URLError(.badURL) }
            return try await MainActor.run {
                do { return try JSONEncoder().encode(host.applyCoreEdit(body)) }
                catch let error as CoreConfigError {
                    throw CoreTransportError.http(status: error.httpStatus, body: error.responseBody)
                }
            }
        }, usageStore: host.usageStore)
        mirror.acceptCoreSnapshot(host.coreSnapshot(), port: 8788)
        return mirror
    }

    private func waitForSync(_ store: ConfigStore) async throws {
        for _ in 0..<200 {
            if FreeSettings.read(store.config.extensions).updated != nil { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("前端未完成同步")
    }

    @Test func syncCommitsOnceAndPersistsWithPartialFailure() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try fixture(dir)
        let calls = Calls()
        let service = FreeExtension { remote in
            await calls.increment()
            if remote.name.hasPrefix("B ·") { throw URLError(.timedOut) }
            return ["vendor:FREE", "other", "vendor:FREE"]
        }
        let mirror = client(store)
        service.start(in: mirror)
        #expect(await calls.count == 0)
        var settings = store.config.extensions
        try FreeSettings(enabled: true, request: UUID()).write(to: &settings)
        try store.saveOrganization(settings)
        let before = store.coreRevision
        mirror.acceptCoreSnapshot(store.coreSnapshot(), port: 8788)
        try await waitForSync(mirror)
        #expect(await calls.count == 3)
        #expect(store.coreRevision == before + 2) // 先取得执行权，再原子提交模型与路由。
        #expect(mirror.config == store.coreSnapshot().config)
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
        let host = try fixture(dir)
        let store = client(host)
        let calls = Calls()
        let service = FreeExtension { _ in await calls.increment(); return ["free-1"] }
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

    @Test func twoFrontendsOnlyFetchOnceAndExpiredWorkCanBeTakenOver() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try fixture(dir)
        var settings = host.config.extensions
        var info = FreeSettings(enabled: true, intervalMinutes: 2880)
        info.owner = UUID()
        info.expires = Int(Date().timeIntervalSince1970) - 1
        try info.write(to: &settings)
        try host.saveOrganization(settings)
        let a = client(host), b = client(host), calls = Calls()
        let fetch: FreeExtension.Fetch = { remote in
            #expect(CoreConfigRedaction.containsPlaceholder(remote))
            await calls.increment()
            try await Task.sleep(for: .milliseconds(80))
            return ["alpha-free"]
        }
        let first = FreeExtension(fetch: fetch), second = FreeExtension(fetch: fetch)
        first.start(in: a)
        second.start(in: b)
        try await waitForSync(host)
        a.acceptCoreSnapshot(host.coreSnapshot(), port: 8788)
        b.acceptCoreSnapshot(host.coreSnapshot(), port: 8788)
        try await Task.sleep(for: .milliseconds(450))
        #expect(await calls.count == 3)
        #expect(FreeSettings.read(host.config.extensions).owner == nil)
        #expect(host.config.fakes.count == 1)
        #expect(host.config.fakes.first?.orderedRemoteIDs.count == 3)
        #expect(a.configSaveError == nil && b.configSaveError == nil)
        withExtendedLifetime((first, second)) {}
    }
}
