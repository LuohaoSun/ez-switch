import AppKit
import Testing
@testable import EZSwitch

@MainActor struct CardGroupDropTests {
    @Test func nativeDestinationsOnlyAcceptCardsFromTheirOwnColumn() throws {
        _ = NSApplication.shared
        let supplier = CardDragSource.provider("测试 · 供应商")
        let route = CardDragSource.route(UUID())
        for source in [supplier, route] {
            let view = CardDestinationView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
            let other = source.kind == .provider ? route : supplier
            view.target = CardDropTarget(kind: source.kind, enabled: true) { _, _ in }
            #expect(view.registeredDraggedTypes == [source.pasteboardType])
            #expect(view.accepts(source))
            #expect(!view.accepts(other))
            #expect(view.hitTest(NSPoint(x: 10, y: 10)) == nil)
            view.target = CardDropTarget(kind: source.kind, enabled: true, card: source) { _, _ in }
            #expect(!view.accepts(source))
            view.target = CardDropTarget(kind: source.kind, enabled: false) { _, _ in }
            #expect(!view.accepts(source))
        }
    }

    @Test func nativeDropDeliversCardAndInsertionPosition() {
        let view = CardDestinationView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        let route = CardDragSource.route(UUID())
        var received: [Bool] = []
        view.target = CardDropTarget(kind: .route, enabled: true, card: .route(UUID()), inserting: true) { value, before in
            #expect(value == route)
            received.append(before)
        }
        #expect(view.receiveCard(route, at: NSPoint(x: 50, y: 10)))
        #expect(view.receiveCard(route, at: NSPoint(x: 50, y: 80)))
        #expect(!view.receiveCard(.provider("Alpha"), at: NSPoint(x: 50, y: 10)))
        #expect(!view.receiveCard(route, at: NSPoint(x: 50, y: -5)))
        #expect(received == [true, false])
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
