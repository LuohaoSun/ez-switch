import Foundation
import Testing
@testable import EZSwitch

struct ProviderBrowserTests {
    let first = OrganizationGroup(id: "one", name: "官方订阅")
    let second = OrganizationGroup(id: "two", name: "中转站")

    private func model(_ provider: String, _ name: String, domain: String = "example.com") -> RemoteModel {
        RemoteModel(id: UUID(), name: "\(provider) · \(name)", apiKey: "", model: name, extraHeaders: [:],
                    apiEndpoints: .enabled([.chat], baseURL: "https://\(domain)/v1"))
    }

    @Test func flatWhenNoGroupsAndMissingMembershipDoesNotDropItems() {
        let flat = WorkspaceSection.partition([3, 1, 2], groups: []) { _ in "stale" }
        #expect(flat.count == 1)
        #expect(flat.first?.items == [3, 1, 2])
        let grouped = WorkspaceSection.partition([3, 1, 2], groups: [second, first]) { $0 == 1 ? "two" : "stale" }
        #expect(grouped.map(\.id) == ["two", "one", nil])
        #expect(grouped.map(\.items) == [[1], [], [3, 2]])
        #expect(Set(grouped.map(\.collapseKey)).count == 3)
    }

    @Test func searchAcrossGroupsUsesModelsDomainsAndGroupNames() {
        let providers = [
            RemoteGroup(provider: "West", remotes: [model("West", "claude-fast"), model("West", "other")]),
            RemoteGroup(provider: "East", remotes: [model("East", "Claude", domain: "fast.test")]),
            RemoteGroup(provider: "Local", remotes: [model("Local", "local")])
        ]
        func find(_ query: String) -> [[String]] {
            ProviderBrowser(query: query).providers(providers, groups: [first, second], membership: {
                ["West": "one", "East": "two"][$0]
            }, incomplete: { _ in false }).map { $0.items.flatMap { $0.remotes.map(\.model) } }
        }
        #expect(find(" CLAUDE ") == [["claude-fast"], ["Claude"]])
        #expect(find("官方") == [["claude-fast", "other"]])
        #expect(find("FAST.TEST") == [["Claude"]])
        #expect(find("未分组") == [["local"]])
        #expect(find("wEsT") == [["claude-fast", "other"]])
        #expect(find("missing").isEmpty)
        #expect(providers[0].remotes.count == 2)
    }

    @Test func filtersAreProviderScopedAndCombineWithSearch() {
        let active = model("A", "first")
        let providers = [RemoteGroup(provider: "A", remotes: [active, model("A", "second")]),
                         RemoteGroup(provider: "B", remotes: [model("B", "")])]
        func find(_ filter: ProviderFilter, query: String = "") -> [String] {
            ProviderBrowser(query: query, filter: filter, favorites: ["B"], active: [active.id])
                .providers(providers, groups: [], membership: { _ in nil }, incomplete: { $0.modelRemotes.isEmpty })
                .flatMap { $0.items.map(\.provider) }
        }
        #expect(find(.all) == ["A", "B"])
        #expect(find(.favorites) == ["B"])
        #expect(find(.active, query: "second") == ["A"])
        #expect(find(.favorites, query: "second").isEmpty)
        #expect(find(.incomplete) == ["B"])
    }

    @Test func routeSearchKeepsRouteIdentityAndCandidateOrder() {
        let modelA = model("West", "first"), modelB = model("East", "second")
        let route = FakeModel(id: UUID(), fakeModelID: "public", displayName: "测试", remoteID: modelA.id,
                              fallbackRemoteIDs: [modelB.id])
        for term in ["官方", "PUBLIC", "测试", "second", "West"] {
            let result = ProviderBrowser.routes([route], groups: [first, second], query: term,
                                                models: [modelA.id: modelA, modelB.id: modelB]) {
                $0 == route.id.uuidString ? "one" : nil
            }
            #expect(result.count == 1)
            #expect(result.first?.group == first)
            #expect(result.first?.items == [route])
        }
    }

    @Test func favoritesAndCollapseFollowRenamesButNotDeletions() {
        let id = UUID(), other = UUID()
        let updated = ProviderBrowser.reconciled(["A", "B"], previous: [id: "A", other: "B"], current: [id: "new"])
        #expect(updated == ["new"])
        #expect(ProviderBrowser.reconciled(["A"], previous: [:], current: [id: "A"]) == ["A"])
    }

    @Test func preferencesAreIsolatedBetweenAccountsAndColumns() throws {
        let suite = "ProviderBrowserTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let firstAccount = WorkspacePreferences(defaults: defaults)
        firstAccount[.favorites] = ["West"]
        firstAccount[.collapsedRouteGroups] = ["group:one"]
        let reloaded = WorkspacePreferences(defaults: defaults)
        #expect(reloaded[.favorites] == ["West"])
        #expect(reloaded[.collapsedRouteGroups] == ["group:one"])
        #expect(reloaded[.collapsedProviderGroups].isEmpty)
        let other = try #require(UserDefaults(suiteName: suite + ".other"))
        #expect(WorkspacePreferences(defaults: other)[.favorites].isEmpty)
        reloaded[.favorites] = []
        #expect(firstAccount[.favorites].isEmpty)
    }
}
