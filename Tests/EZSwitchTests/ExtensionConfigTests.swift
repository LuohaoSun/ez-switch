import Foundation
import NIOHTTP1
import Testing
@testable import EZSwitch

/// Chat → Responses 转换已整体移除。旧配置里的 `responsesTransport` 与
/// `extensions.chatToResponses` 必须仍能安全读取，但不再产生任何路由、URL 或可用性效果。
@MainActor
@Suite("Retired Chat to Responses conversion")
struct ExtensionConfigTests {
    private let retiredExtension = #"{"chatToResponses":{"enabled":true,"providerNames":["Alpha"]}}"#

    private func chatOnly(_ provider: String, _ model: String,
                          chatURL: String = "https://chat.test/v1") -> RemoteModel {
        var settings = APIEndpointSettings.all(baseURL: chatURL)
        settings.responses = .disabled
        return RemoteModel(id: UUID(), name: "\(provider) · \(model)", apiKey: "key", model: model,
                           extraHeaders: [:], apiEndpoints: settings)
    }

    private func dual(_ provider: String, _ model: String,
                      chatURL: String = "https://chat.test/v1",
                      responsesURL: String = "https://responses.test/v1") -> RemoteModel {
        RemoteModel(id: UUID(), name: "\(provider) · \(model)", apiKey: "key", model: model,
                    extraHeaders: [:],
                    apiEndpoints: APIEndpointSettings(chat: EndpointSetting(enabled: true, baseURL: chatURL),
                                                      responses: EndpointSetting(enabled: true, baseURL: responsesURL),
                                                      messages: .disabled))
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 带旧转换键的配置：`P` 仅 Chat（旧 responsesTransport=chatCompletions），`Q` 同时有 native Responses。
    private func legacyConfigJSON(p: UUID, q: UUID, extensions: String?) -> String {
        """
        {"port":8788,"remotes":[
          {"id":"\(p.uuidString)","name":"P · a","apiKey":"k","model":"a","extraHeaders":{},
           "apiEndpoints":{"chat":{"enabled":true,"baseURL":"https://p.test/v1"},
                           "responses":{"enabled":false,"baseURL":""},
                           "messages":{"enabled":false,"baseURL":""},
                           "responsesTransport":"chatCompletions"}},
          {"id":"\(q.uuidString)","name":"Q · b","apiKey":"k","model":"b","extraHeaders":{},
           "apiEndpoints":{"chat":{"enabled":true,"baseURL":"https://q.test/v1"},
                           "responses":{"enabled":true,"baseURL":"https://q.test/v1"},
                           "messages":{"enabled":false,"baseURL":""},
                           "responsesTransport":"native"}}
        ],"fakes":[]\(extensions.map { ",\"extensions\":\($0)" } ?? "")}
        """
    }

    // MARK: 旧配置安全读取

    @Test
    func defaultsHaveNoExtensionEntries() throws {
        #expect(AppConfig().extensions.extensionKeys.isEmpty)
        let legacy = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"port":8788,"remotes":[],"fakes":[]}"#.utf8))
        #expect(legacy.extensions.extensionKeys.isEmpty)
    }

    /// 旧 responsesTransport 不再迁移成任何扩展设置；native 开关与地址原样保留。
    @Test
    func legacyResponsesTransportNoLongerMigrates() throws {
        let p = UUID(), q = UUID()
        let config = try JSONDecoder().decode(
            AppConfig.self, from: Data(legacyConfigJSON(p: p, q: q, extensions: nil).utf8))
        #expect(config.extensions.extensionKeys.isEmpty)
        #expect(config.remotes[0].apiEndpoints.responses.enabled == false)
        #expect(config.remotes[1].apiEndpoints.responses.enabled == true)
        #expect(config.remotes[1].apiEndpoints.responses.baseURL == "https://q.test/v1")

        // 旧「转 Chat」的供应商现在只按 native 判定：Responses 不可用，绝不改走 Chat。
        #expect(config.adapter(for: config.remotes[0], endpoint: .responses) == .passthrough)
        #expect(!config.supports(.responses, remote: config.remotes[0]))
        #expect(config.supports(.chat, remote: config.remotes[0]))
        #expect(config.adapter(for: config.remotes[1], endpoint: .responses) == .passthrough)
        #expect(config.supports(.responses, remote: config.remotes[1]))

        // 编码不再输出旧字段，也不凭空生成扩展条目。
        let root = try #require(try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(config)) as? [String: Any])
        let endpoints = try #require((root["remotes"] as? [[String: Any]])?.first?["apiEndpoints"] as? [String: Any])
        #expect(endpoints["responsesTransport"] == nil)
        #expect((root["extensions"] as? [String: Any])?.isEmpty == true)
    }

    /// 旧 `extensions.chatToResponses` 解码不报错，但与未知扩展键一样只原样往返，不生效。
    @Test
    func legacyExtensionKeyIsInertAndRoundTripsOpaquely() throws {
        let remote = chatOnly("Alpha", "a")
        var config = try JSONDecoder().decode(
            AppConfig.self, from: Data(#"{"port":0,"remotes":[],"fakes":[],"extensions":\#(retiredExtension)}"#.utf8))
        config.remotes = [remote]

        #expect(config.extensions.extensionKeys == ["chatToResponses"])
        #expect(config.adapter(for: remote, endpoint: .responses) == .passthrough)
        #expect(!config.supports(.responses, remote: remote))
        #expect(config.supports(.chat, remote: remote))

        let reencoded = try JSONDecoder().decode([String: ExtensionJSONValue].self,
                                                 from: JSONEncoder().encode(config.extensions))
        #expect(reencoded["chatToResponses"] == .object([
            "enabled": .bool(true),
            "providerNames": .array([.string("Alpha")]),
        ]))
    }

    // MARK: 路由与转发

    /// 即便旧配置仍标记了转换，只有 Chat 的供应商也不会被选为 Responses 候选。
    @Test
    func routerNeverBridgesResponsesToChat() throws {
        let chatOnlyRemote = chatOnly("Alpha", "a")
        let nativeRemote = dual("Beta", "b")
        let chatFake = FakeModel(id: UUID(), fakeModelID: "chat-only", displayName: "chat-only",
                                 remoteID: chatOnlyRemote.id)
        let nativeFake = FakeModel(id: UUID(), fakeModelID: "native", displayName: "native",
                                   remoteID: nativeRemote.id)
        var config = AppConfig(port: 0, remotes: [chatOnlyRemote, nativeRemote], fakes: [chatFake, nativeFake])
        config.extensions = try JSONDecoder().decode(
            ExtensionSettings.self, from: Data(retiredExtension.utf8))

        let router = Router()
        router.update(config)
        #expect(router.routedCandidates(fakeModelID: "chat-only", endpoint: .responses)?.candidates.isEmpty == true)
        #expect(router.routedCandidates(fakeModelID: "chat-only", endpoint: .chat)?.candidates.map(\.remote.id)
                == [chatOnlyRemote.id])
        #expect(router.fakes(supporting: .responses).map(\.fakeModelID) == ["native"])

        let routed = try #require(router.routedCandidates(fakeModelID: "native", endpoint: .responses))
        #expect(routed.candidates.first?.adapter == .passthrough)
        let head = HTTPRequestHead(version: .http1_1, method: .POST, uri: "/v1/responses")
        let request = try Forwarder.buildRequest(clientHead: head,
                                                 body: Data(#"{"model":"native","input":"Hi"}"#.utf8),
                                                 endpoint: .responses, remote: nativeRemote,
                                                 adapter: try #require(routed.candidates.first?.adapter), query: "")
        #expect(request.url?.absoluteString == "https://responses.test/v1/responses")
    }

    // MARK: ConfigStore 生命周期

    /// 加载旧配置不再强制写回；之后任何保存都会丢弃旧 responsesTransport，
    /// 但旧扩展键原样保留且不随供应商改名/删除被改写。
    @Test
    func storeLeavesLegacyKeysInertAcrossLifecycle() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.json")
        let p = UUID(), q = UUID()
        let original = Data(legacyConfigJSON(
            p: p, q: q,
            extensions: #"{"chatToResponses":{"enabled":true,"providerNames":["P"]},"opaque":[1,"two"]}"#).utf8)
        try original.write(to: url)

        let store = ConfigStore(configURL: url)
        #expect(try Data(contentsOf: url) == original) // 旧字段不再触发迁移写回
        let pRemote = try #require(store.config.remotes.first { $0.id == p })
        #expect(store.config.adapter(for: pRemote, endpoint: .responses) == .passthrough)
        #expect(!store.config.supports(.responses, remote: pRemote))
        #expect(store.router.fakes(supporting: .responses).isEmpty)

        // 改名后旧键不被迁移；保存时 responsesTransport 被丢弃。
        #expect(store.updateProvider("P", name: "Gamma", apiEndpoints: nil, apiKey: nil, extraHeaders: nil) == nil)
        let reloaded = try #require(try JSONSerialization.jsonObject(
            with: Data(contentsOf: url)) as? [String: Any])
        let remotes = try #require(reloaded["remotes"] as? [[String: Any]])
        for remote in remotes {
            let endpoints = try #require(remote["apiEndpoints"] as? [String: Any])
            #expect(endpoints["responsesTransport"] == nil)
        }
        let extensions = try #require(reloaded["extensions"] as? [String: Any])
        let retired = try #require(extensions["chatToResponses"] as? [String: Any])
        #expect(retired["enabled"] as? Bool == true)
        #expect(retired["providerNames"] as? [String] == ["P"])
        #expect((extensions["opaque"] as? [Any])?.count == 2)

        // 删除供应商同样不触碰旧键。
        _ = store.removeProvider("Gamma")
        let afterRemove = try #require(try JSONSerialization.jsonObject(
            with: Data(contentsOf: url)) as? [String: Any])
        let afterExtensions = try #require(afterRemove["extensions"] as? [String: Any])
        let stillRetired = try #require(afterExtensions["chatToResponses"] as? [String: Any])
        #expect(stillRetired["providerNames"] as? [String] == ["P"])
    }
}
