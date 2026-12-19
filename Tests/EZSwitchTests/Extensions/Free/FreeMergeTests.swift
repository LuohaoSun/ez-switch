#if EZSWITCH_FREE_EXTENSION
import Foundation
import Testing
@testable import EZSwitch

@MainActor struct FreeMergeTests {
    private func remote(_ provider: String, _ model: String) -> RemoteModel {
        RemoteModel(id: UUID(), name: "\(provider) · \(model)", apiKey: "placeholder", model: model,
                    extraHeaders: ["X-Test": provider], apiEndpoints: .all(baseURL: "https://example.org"),
                    homepage: "https://example.org")
    }

    @Test func importFromShellNaturalOrderAndRepeatedSync() throws {
        let shell = remote("P2", "")
        let local = remote("P10", "xFREE")
        var config = AppConfig(remotes: [local, shell])
        var state = FreeSettings()
        let catalogs = ["P2": ["free10", " free2 ", "paid", "free2"], "P10": ["xFREE", "free2"]]
        try FreeMerge.apply(to: &config, catalogs: catalogs, state: &state)
        let route = try #require(config.fakes.first)
        #expect(route.fakeModelID == "free" && route.autoFallback)
        #expect(route.id == state.routeID)
        let byID = Dictionary(uniqueKeysWithValues: config.remotes.map { ($0.id, $0.name) })
        #expect(route.orderedRemoteIDs.compactMap { byID[$0] } == ["P2 · free2", "P2 · free10", "P10 · free2", "P10 · xFREE"])
        #expect(config.remotes.contains(local))
        #expect(!config.remotes.contains(shell))
        #expect(state.imported.count == 3 && state.imported[local.id.uuidString] == nil)
        var expected = shell
        expected.model = "free2"
        expected.name = "P2 · free2"
        expected.id = try #require(route.remoteID)
        #expect(config.remotes.contains(expected))
        let before = config
        try FreeMerge.apply(to: &config, catalogs: catalogs, state: &state)
        #expect(config == before)
    }

    @Test func missingCatalogUsesLocalModelsAndEmptyCatalogLeavesShell() throws {
        let manual = remote("A", "xxFreeZ")
        var config = AppConfig(remotes: [manual, remote("B", "")])
        var state = FreeSettings()
        try FreeMerge.apply(to: &config, catalogs: ["B": ["free"]], state: &state)
        let before = config
        try FreeMerge.apply(to: &config, catalogs: [:], state: &state)
        #expect(config == before)
        #expect(config.fakes.first?.orderedRemoteIDs.count == 2)
        try FreeMerge.apply(to: &config, catalogs: ["A": [], "B": []], state: &state)
        #expect(config.remotes.count == 2 && config.remotes.first == manual)
        #expect(config.remotes.last?.isProviderShell == true)
        #expect(config.remotes.last?.extraHeaders == ["X-Test": "B"])
        #expect(config.fakes.count == 1 && config.fakes.first?.orderedRemoteIDs == [])
        #expect(state.imported.isEmpty)
    }

    @Test func retainUserOrderingAndChoiceThenClearObsoleteChoice() throws {
        let a = remote("P", "free2"), b = remote("P", "free3")
        var config = AppConfig(remotes: [a, b])
        var state = FreeSettings()
        try FreeMerge.apply(to: &config, catalogs: [:], state: &state)
        config.fakes[0].remoteID = b.id
        config.fakes[0].fallbackRemoteIDs = [a.id, b.id]
        config.fakes[0].selectedRemoteID = a.id
        config.fakes[0].autoFallback = false
        try FreeMerge.apply(to: &config, catalogs: ["P": ["free1", "free2", "free3"]], state: &state)
        let added = try #require(config.remotes.first { $0.model == "free1" })
        #expect(config.fakes[0].orderedRemoteIDs == [b.id, a.id, added.id])
        #expect(config.fakes[0].selectedRemoteID == a.id)
        #expect(!config.fakes[0].autoFallback)
        try FreeMerge.apply(to: &config, catalogs: ["P": ["free3"]], state: &state)
        #expect(config.fakes[0].selectedRemoteID == nil)
        #expect(config.remotes == [a, b])
    }

    @Test func manualConflictIsAtomic() throws {
        let manual = FakeModel(id: UUID(), fakeModelID: "FREE", displayName: "Manual", remoteID: nil)
        var config = AppConfig(remotes: [remote("A", "")], fakes: [manual])
        let before = config
        var state = FreeSettings()
        #expect(throws: (any Error).self) {
            try FreeMerge.apply(to: &config, catalogs: ["A": ["free"]], state: &state)
        }
        #expect(config == before)
        #expect(state.routeID == nil && state.imported.isEmpty)
    }

    @Test func renamedRouteProtectsReferencesAndEditedImportBecomesManual() throws {
        var config = AppConfig(remotes: [remote("A", "")])
        var state = FreeSettings()
        try FreeMerge.apply(to: &config, catalogs: ["A": ["free1", "free2", "free3", "free4"]], state: &state)
        config.fakes[0].fakeModelID = "user-route"
        config.fakes[0].fallbackRemoteIDs = [config.remotes[1].id]
        let userRoute = config.fakes[0]
        config.remotes[2].model = "manual"
        let keep = Array(config.remotes.prefix(3))
        try FreeMerge.apply(to: &config, catalogs: ["A": []], state: &state)
        #expect(config.fakes.count == 2 && config.fakes.first == userRoute)
        #expect(config.fakes.last?.id == state.routeID && state.routeID != userRoute.id)
        #expect(config.remotes == keep)
        #expect(state.imported[keep[2].id.uuidString] == nil)
    }
}
#endif
