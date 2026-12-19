import AppKit
import Testing
@testable import EZSwitch

@MainActor struct CardGroupDropTests {
    @Test func actualDragProvidersLoadOnlyInTheirOwnColumn() async throws {
        for card in [CardDragSource.provider("测试 · 供应商"), .route(UUID())] {
            let item = card.itemProvider()
            #expect(!ModelDragPayload.accepts(item))
            #expect(!CardDragSource.load(item, kind: card.kind == .route ? .provider : .route) { _ in
                Issue.record("不应跨栏接收卡片")
            })
            var received: CardDragSource?
            try #require(CardDragSource.load(item, kind: card.kind) { received = $0 })
            #expect(await eventually { received == card })
        }
    }

    @Test func independentCardPayloadsCannotBeMistakenForModels() throws {
        let id = UUID()
        let route = try JSONEncoder().encode(RouteCardDrag(id))
        let supplier = try JSONEncoder().encode(ProviderCardDrag(provider: id.uuidString))
        #expect(try JSONDecoder().decode(RouteCardDrag.self, from: route).id.value == id)
        #expect(try JSONDecoder().decode(ProviderCardDrag.self, from: supplier).provider == id.uuidString)
        #expect(throws: DecodingError.self) { _ = try JSONDecoder().decode(ProviderCardDrag.self, from: route) }
        #expect(throws: DecodingError.self) { _ = try JSONDecoder().decode(RouteCardDrag.self, from: supplier) }
        for data in [route, supplier] {
            #expect(throws: DecodingError.self) { _ = try JSONDecoder().decode(ModelDragItem.self, from: data) }
        }
    }

    @Test func crossGroupDropCommitsOrderAndMembershipTogether() throws {
        let temp = try TempConfigDirectory(name: "CardDrop")
        defer { withExtendedLifetime(temp) {} }
        let routes = ["a", "b", "c", "d"].map { FakeModel(id: UUID(), fakeModelID: $0, displayName: $0, remoteID: nil) }
        try JSONEncoder().encode(AppConfig(fakes: routes)).write(to: temp.url)
        let store = ConfigStore(configURL: temp.url)
        try store.createGroup(.route, name: "G1")
        try store.createGroup(.route, name: "G2")
        let groups = store.groups(.route)
        let one = try #require(groups.first?.id)
        let two = try #require(groups.last?.id)
        let ids = routes.map(\.id)
        try store.moveToGroup(.route, member: ids[0].uuidString, id: one)
        try store.moveToGroup(.route, member: ids[2].uuidString, id: one)
        try store.dropRoutes([ids[1]], in: two, before: nil)
        #expect(store.groupID(.route, member: ids[1].uuidString) == two)
        let revision = store.coreRevision
        try store.dropRoutes([ids[1]], in: one, before: ids[0])
        #expect(store.coreRevision == revision + 1)
        #expect(store.groupID(.route, member: ids[1].uuidString) == one)
        #expect(store.config.fakes.map(\.fakeModelID) == ["b", "a", "c", "d"])
        let before = store.config
        #expect(throws: CoreConfigError.self) { try store.dropRoutes([ids[1]], in: two, before: ids[2]) }
        #expect(throws: CoreConfigError.self) { try store.dropRoutes([ids[1]], in: "deleted", before: nil) }
        #expect(throws: CoreConfigError.self) { try store.dropRoutes([UUID()], in: one, before: nil) }
        #expect(store.config == before)
        try store.dropRoutes([ids[1]], in: nil, before: nil)
        #expect(store.groupID(.route, member: ids[1].uuidString) == nil)
        #expect(store.config.fakes.last?.id == ids[1])
        #expect(try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: temp.url)) == store.config)
    }
}
