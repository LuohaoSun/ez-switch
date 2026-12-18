import Foundation
import Testing
@testable import EZSwitch

@MainActor
struct OrganizationTests {
    private func fixture() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("config.json")
        try JSONEncoder().encode(AppConfig.example()).write(to: url)
        return url
    }

    @Test func emptyGroupsAndOrderSurviveReloadWithoutChangingRouting() throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ConfigStore(configURL: url)
        let original = store.config
        #expect(store.groups(.provider).isEmpty && store.groups(.route).isEmpty)
        try store.createGroup(.provider, name: "  官方订阅 ")
        try store.createGroup(.provider, name: "官方API")
        try store.createGroup(.route, name: "官方API")
        let id = try #require(store.groups(.provider).last?.id)
        try store.reorderGroup(.provider, id: id, by: -1)
        try store.renameGroup(.provider, id: id, name: "中转站")
        let fresh = ConfigStore(configURL: url)
        #expect(fresh.groups(.provider).map(\.name) == ["中转站", "官方订阅"])
        #expect(fresh.groups(.provider).first?.id == id)
        #expect(fresh.groups(.route).map(\.name) == ["官方API"])
        #expect(fresh.config.remotes == original.remotes)
        #expect(fresh.config.fakes == original.fakes)
        #expect(throws: CoreConfigError.self) { try fresh.createGroup(.route, name: " 官方api ") }
        #expect(throws: CoreConfigError.self) { try fresh.renameGroup(.provider, id: id, name: "  ") }
        #expect(throws: CoreConfigError.self) { try fresh.moveToGroup(.provider, member: "不存在", id: id) }
        #expect(throws: CoreConfigError.self) { try fresh.deleteGroup(.route, id: id) }
    }

    @Test func membershipFollowsRenamesAndIsRemovedWithLastModel() throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ConfigStore(configURL: url)
        let route = try #require(store.config.fakes.first)
        let provider = try #require(store.config.remotes.first.map { splitProviderModel($0.name).provider })
        try store.createGroup(.provider, name: "A")
        try store.createGroup(.route, name: "B")
        let a = try #require(store.groups(.provider).first?.id)
        let b = try #require(store.groups(.route).first?.id)
        try store.moveToGroup(.provider, member: provider, id: a)
        try store.moveToGroup(.route, member: route.id.uuidString, id: b)
        #expect(store.updateProvider(provider, name: "新名称", apiEndpoints: nil, apiKey: nil, extraHeaders: nil) == nil)
        #expect(store.updateFake(id: route.id, fakeModelID: "new-route", remoteID: route.remoteID) == nil)
        #expect(store.groupID(.provider, member: provider) == nil)
        #expect(store.groupID(.provider, member: "新名称") == a)
        #expect(store.groupID(.route, member: route.id.uuidString) == b)
        #expect(store.addModel(provider: "新名称", model: "second") == nil)
        store.removeFake(id: route.id)
        #expect(store.groupID(.route, member: route.id.uuidString) == nil)
        let ids = store.config.remotes.map(\.id)
        try #require(ids.count == 2)
        store.removeRemote(id: ids[0])
        #expect(store.groupID(.provider, member: "新名称") == a)
        store.removeRemote(id: ids[1])
        #expect(store.groupID(.provider, member: "新名称") == nil)
        #expect(store.groups(.provider).first?.id == a)
    }

    @Test func mirrorRoundTripAndDeletionOnlyUngroups() async throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let host = ConfigStore(configURL: url)
        let request: CoreConfigRequest = { _, _, data in
            guard let data else { throw CoreConfigError.malformedBody }
            return try await MainActor.run { try JSONEncoder().encode(host.applyCoreEdit(data)) }
        }
        let mirror = ConfigStore(remoteRequest: request, usageStore: UsageStore(remoteRequest: { _, _, _ in Data() }),
                                 configURL: url.appendingPathExtension("client"))
        #expect(throws: CoreConfigError.self) { try mirror.createGroup(.provider, name: "离线") }
        mirror.acceptCoreSnapshot(host.coreSnapshot(), port: 39999)
        let provider = try #require(mirror.config.remotes.first.map { splitProviderModel($0.name).provider })
        try mirror.createGroup(.provider, name: "测试")
        let id = try #require(mirror.groups(.provider).first?.id)
        try mirror.moveToGroup(.provider, member: provider, id: id)
        await mirror.coreSync?.waitUntilIdle()
        #expect(host.groupID(.provider, member: provider) == id)
        #expect(ConfigStore(configURL: url).groupID(.provider, member: provider) == id)
        let before = host.config
        try mirror.deleteGroup(.provider, id: id)
        await mirror.coreSync?.waitUntilIdle()
        #expect(host.groups(.provider).isEmpty)
        #expect(host.groupID(.provider, member: provider) == nil)
        #expect(host.config.remotes == before.remotes && host.config.fakes == before.fakes)
    }

    @Test func unknownFieldsSurviveAndInvalidNodesAreNotOverwritten() throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ConfigStore(configURL: url)
        store.updateExtensions {
            $0.setExtensionValue(.object([
                "provider": .array([.object(["id": .string("a"), "name": .string("A"), "custom": .bool(true),
                                             "members": .array([.string("已删除")])])]),
                "route": .string("future-format"), "extra": .int(123)
            ]), for: "organization")
        }
        let fresh = ConfigStore(configURL: url)
        #expect(fresh.groupID(.provider, member: "已删除") == nil)
        try fresh.renameGroup(.provider, id: "a", name: "B")
        #expect(throws: CoreConfigError.self) { try fresh.createGroup(.route, name: "C") }
        let fields = try #require(fresh.config.extensions.extensionValue(for: "organization")?.objectValue)
        #expect(fields["route"] == .string("future-format"))
        #expect(fields["extra"] == .int(123))
        #expect(fields["provider"] == .array([.object(["id": .string("a"), "name": .string("B"),
                                                     "members": .array([]), "custom": .bool(true)])]))
    }
}
