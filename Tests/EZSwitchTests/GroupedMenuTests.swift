import Foundation
import Testing
@testable import EZSwitch

struct GroupedMenuTests {
    private func route(_ name: String) -> FakeModel {
        FakeModel(id: UUID(), fakeModelID: name, displayName: name, remoteID: nil)
    }

    @Test func emptyAndLegacyMenusKeepTheirOriginalStructure() {
        let routes = [route("Z"), route("A")]
        let sections = MenuPresentation.routeSections(routes, groups: []) { _ in nil }
        #expect(sections.map(\.title) == ["路由"])
        #expect(sections.first?.routes == routes)
        let empty = MenuPresentation.routeSections([], groups: [.init(id: "a", name: "测试")]) { _ in nil }
        #expect(empty.isEmpty)
    }

    @Test func hidesEmptyGroupsAndPreservesRouteAndCandidateOrder() {
        var routes = [route("Z"), route("B"), route("A"), route("X"), route("C")]
        routes[0].remoteID = UUID()
        routes[0].fallbackRemoteIDs = [UUID(), UUID()]
        let groups = [OrganizationGroup(id: "b", name: "乙"), .init(id: "empty", name: "空"),
                      .init(id: "a", name: "甲")]
        let membership = [routes[0].id.uuidString: "a", routes[1].id.uuidString: "b",
                          routes[2].id.uuidString: "a", routes[3].id.uuidString: "removed"]
        let sections = MenuPresentation.routeSections(routes, groups: groups) { membership[$0] }
        #expect(sections.map(\.title) == ["乙", "甲", "未分组"])
        #expect(sections.flatMap(\.routes) == [routes[1], routes[0], routes[2], routes[3], routes[4]])
    }

    @MainActor @Test func popoverRouteSectionsTrackGroupChanges() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.json")
        let routes = [route("Alpha"), route("Beta")]
        try JSONEncoder().encode(AppConfig(port: 8788, remotes: [], fakes: routes)).write(to: url)
        let store = ConfigStore(configURL: url)
        try store.createGroup(.route, name: "工作")
        let id = try #require(store.groups(.route).first?.id)
        try store.moveToGroup(.route, member: routes[1].id.uuidString, id: id)
        @MainActor func labels() -> [String] {
            MainMenuRouting.sections(for: store).flatMap { section in
                [section.title] + section.routes.map(\.fakeModelID)
            }
        }
        #expect(labels() == ["工作", "Beta", "未分组", "Alpha"])
        #expect(MainMenuRouting.sections(for: store).map(\.id) == [id, nil])
        try store.renameGroup(.route, id: id, name: "项目")
        try store.moveToGroup(.route, member: routes[0].id.uuidString, id: id)
        #expect(labels() == ["项目", "Alpha", "Beta"])
        try store.deleteGroup(.route, id: id)
        #expect(labels() == ["路由", "Alpha", "Beta"])
    }
}
