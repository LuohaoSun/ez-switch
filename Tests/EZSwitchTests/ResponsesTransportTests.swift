import Foundation
import NIOHTTP1
import Testing
@testable import EZSwitch

@MainActor
@Suite("Responses transport")
struct ResponsesTransportTests {
    private func remote(provider: String, chat: EndpointSetting, responses: EndpointSetting) -> RemoteModel {
        RemoteModel(id: UUID(), name: "\(provider) · model", apiKey: "test-secret", model: "real-model",
                    extraHeaders: [:], apiEndpoints: APIEndpointSettings(chat: chat, responses: responses,
                                                                        messages: .disabled))
    }

    /// 旧的 responsesTransport 字段已退役：解码时被忽略（不报错、不改变 native 开关），也不再编码。
    @Test
    func legacyTransportFieldIsIgnoredAndNotEncoded() throws {
        let json = #"{"chat":{"enabled":true,"baseURL":"https://chat.test/v1"},"responses":{"enabled":false,"baseURL":""},"messages":{"enabled":false,"baseURL":""},"responsesTransport":"chatCompletions"}"#
        let settings = try JSONDecoder().decode(APIEndpointSettings.self, from: Data(json.utf8))
        #expect(settings.chat.enabled)
        #expect(!settings.responses.enabled)
        let encoded = try JSONEncoder().encode(settings)
        #expect(String(data: encoded, encoding: .utf8)?.contains("responsesTransport") == false)
    }

    /// Responses 请求只走 native Responses 地址与 Bearer 鉴权，不受 Chat 配置影响。
    @Test
    func responsesUsesNativeResponsesURL() throws {
        let remote = remote(provider: "Alpha",
                            chat: EndpointSetting(enabled: true, baseURL: "https://chat.test/v1"),
                            responses: EndpointSetting(enabled: true, baseURL: "https://responses.test/v1"))
        let head = HTTPRequestHead(version: .http1_1, method: .POST, uri: "/v1/responses")
        let request = try Forwarder.buildRequest(clientHead: head, body: Data(#"{"model":"main","input":"Hello"}"#.utf8),
                                                 endpoint: .responses, remote: remote, query: "x=1")
        #expect(request.url?.absoluteString == "https://responses.test/v1/responses?x=1")
        #expect(request.value(forHTTPHeaderField: "authorization") == "Bearer test-secret")
    }

    /// native Responses 未启用时，即便 Chat 可用也不会改走 Chat：请求在发出前就被拒绝。
    @Test
    func disabledResponsesIsRejectedEvenWhenChatIsUsable() {
        let remote = remote(provider: "Alpha",
                            chat: EndpointSetting(enabled: true, baseURL: "https://chat.test/v1"),
                            responses: .disabled)
        let head = HTTPRequestHead(version: .http1_1, method: .POST, uri: "/v1/responses")
        #expect(throws: ForwarderError.self) {
            try Forwarder.buildRequest(clientHead: head, body: Data(#"{"model":"main","input":"Hello"}"#.utf8),
                                       endpoint: .responses, remote: remote, query: "")
        }
    }
}
