import Foundation
import Testing
@testable import EZSwitch

@MainActor struct FreeFrontendIntegrationTests {
    @Test func onlyConnectedMenuAppRunsDueWorkAndCredentialsStayInCore() async throws {
        let calls = Recorder<String>()
        let catalogs = ProviderCatalogAPI { remote, _, _ in
            calls.append(remote.name)
            guard remote.apiKey == "fixture-only" else { throw URLError(.userAuthenticationRequired) }
            return ["paid", "atlas:FREE"]
        }
        let core = try CoreMgmtHarness(catalogs: catalogs)
        defer { core.tearDown() }
        let host = core.store
        host.setPort(core.port)
        #expect(host.addProvider(name: "A", modelIDs: [], apiKey: "fixture-only", extraHeaders: [:],
                                 apiEndpoints: .all(baseURL: "https://example.org/v1")) == nil)
        var settings = host.config.extensions
        try FreeSettings(enabled: true, intervalMinutes: 1440, updated: 1000).write(to: &settings)
        try host.saveOrganization(settings)
        let session = CoreSession(transport: CoreTransport(httpClient: core.makeBridge()),
                                  credentials: CoreUserCredentialStore(directory: core.authDirectory))
        defer { session.shutdown() }
        let mirror = ConfigStore(remote: session.transport)
        let service = FreeExtension()
        service.start(in: mirror, session: session)
        session.select(mode: .local, port: core.port)
        try #require(await eventually { session.health?.supportsProviderCatalog == true })
        try await Task.sleep(for: .milliseconds(400))
        #expect(calls.values.isEmpty)
        mirror.acceptCoreSnapshot(host.coreSnapshot(), port: core.port)
        try #require(await eventually { host.config.fakes.first?.fakeModelID == "free" })
        #expect(calls.values.count == 1)
        #expect(host.config.remotes.first?.model == "atlas:FREE")
        #expect(host.config.remotes.first?.apiKey == "fixture-only")
        try #require(await eventually { mirror.config == host.coreSnapshot().config })
        #expect(mirror.config.remotes.first?.apiKey != "fixture-only")
        mirror.disconnectCore()
        mirror.acceptCoreSnapshot(host.coreSnapshot(), port: core.port)
        try await Task.sleep(for: .milliseconds(450))
        #expect(calls.values.count == 1)
        withExtendedLifetime(service) {}
    }
}
