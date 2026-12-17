import Foundation
import Testing
@testable import EZSwitch

// 核心 ⇄ 前端镜像的配置快照（`CoreConfigSnapshot` / `CoreConfigEdit` / `CoreConfigRedaction` /
// `CoreConfigSync`）测试。
//
// 只用合成数据：配置文件都在系统临时目录；“核心”是进程内的 `ConfigStore(configURL:)`，
// “镜像”是 `ConfigStore(remoteRequest:)`，两者之间用闭包环回（不开 socket、不发真实 HTTP、
// 不读写用户配置，端口只是个数字，从不监听）。

// MARK: - 夹具

/// 全部是虚构的 secret；每个都足够独特，泄露时一眼能看出来源。
private enum Secrets {
    static let alphaKey = "sk-alpha-LIVE-0f3c9a71"
    static let betaKey = "sk-beta-LIVE-7d21b8e4"
    static let alphaHeader = "Bearer alpha-header-SECRET-31"
    static let alphaOrgHeader = "org-alpha-SECRET-52"
    static let betaHeader = "beta-header-SECRET-77"
    static let urlUser = "urluser-ZQ"
    static let urlPass = "urlpass-SECRET-93"
    static let urlQueryKey = "qk-SECRET-5150"
    static let proxyUser = "proxyuser-ZQ"
    static let proxyPass = "proxypass-SECRET-64"
    static let proxyPassword = "proxy-field-SECRET-18"
    static let tpsToken = "tps-token-SECRET-4410"
    static let tpsClientSecret = "tps-client-SECRET-905"
    static let tpsWebhook = "hook-SECRET-228"
    static let tpsBackup1 = "tps-backup-SECRET-1"
    static let tpsBackup2 = "tps-backup-SECRET-2"
    static let tpsNumeric = 918_273_645

    static let all: [String] = [
        alphaKey, betaKey, alphaHeader, alphaOrgHeader, betaHeader, urlUser, urlPass, urlQueryKey,
        proxyUser, proxyPass, proxyPassword, tpsToken, tpsClientSecret, tpsWebhook,
        tpsBackup1, tpsBackup2, String(tpsNumeric),
    ]
}

private enum IDs {
    static let alpha1 = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    static let alpha2 = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    static let beta = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    static let main = UUID(uuidString: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")!
    static let fast = UUID(uuidString: "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB")!
}

private let placeholder = CoreConfigRedaction.placeholder

/// Alpha 两个模型共用一份带 URL 凭据的连接配置；Beta 只有 key + 请求头。
/// 扩展里放了代理凭据（含历史 `address`）和 TPS 的各种 secret（字符串 / 嵌套 / 数组 / 数字）。
private func makeSecretConfig() -> AppConfig {
    let alphaURL = "https://\(Secrets.urlUser):\(Secrets.urlPass)@api.alpha.example/v1"
        + "?api_key=\(Secrets.urlQueryKey)&region=eu"
    let alphaEndpoints = APIEndpointSettings.all(baseURL: alphaURL)
    let alphaHeaders = ["X-Api-Key": Secrets.alphaHeader, "X-Org": Secrets.alphaOrgHeader]
    let alpha1 = RemoteModel(id: IDs.alpha1, name: "Alpha · m1", apiKey: Secrets.alphaKey, model: "m1",
                             extraHeaders: alphaHeaders, apiEndpoints: alphaEndpoints)
    let alpha2 = RemoteModel(id: IDs.alpha2, name: "Alpha · m2", apiKey: Secrets.alphaKey, model: "m2",
                             extraHeaders: alphaHeaders, apiEndpoints: alphaEndpoints)
    let beta = RemoteModel(id: IDs.beta, name: "Beta · b1", apiKey: Secrets.betaKey, model: "b1",
                           extraHeaders: ["Authorization": Secrets.betaHeader],
                           apiEndpoints: .all(baseURL: "https://api.beta.example/v1"))
    let main = FakeModel(id: IDs.main, fakeModelID: "main", displayName: "main",
                         remoteID: IDs.alpha1, fallbackRemoteIDs: [IDs.beta])
    let fast = FakeModel(id: IDs.fast, fakeModelID: "fast", displayName: "fast",
                         remoteID: IDs.beta, fallbackRemoteIDs: [IDs.alpha2])

    var extensions = ExtensionSettings()
    extensions.setExtensionValue(.object([
        "enabled": .bool(true),
        "providerNames": .array([.string("Alpha")]),
        "connectorSources": .array([]),
        "address": .string("http://\(Secrets.proxyUser):\(Secrets.proxyPass)@127.0.0.1:7890"),
        "password": .string(Secrets.proxyPassword),
    ]), for: "outboundProxy")
    extensions.setExtensionValue(.object([
        "enabled": .bool(true),
        "apiToken": .string(Secrets.tpsToken),
        "webhook": .string("https://hooks.tps.example/in?id=7&secret=\(Secrets.tpsWebhook)"),
        "nested": .object([
            "clientSecret": .string(Secrets.tpsClientSecret),
            "labels": .array([.string("public-label")]),
        ]),
        "numericToken": .int(Secrets.tpsNumeric),
        "backupTokens": .array([.string(Secrets.tpsBackup1), .string(Secrets.tpsBackup2)]),
        "unrelated": .string("hello"),
    ]), for: "tps")

    var config = AppConfig(port: 8788, remotes: [alpha1, alpha2, beta], fakes: [main, fast])
    config.extensions = extensions
    return config
}

/// 核心宿主夹具：临时目录里的真实 `config.json` + 磁盘模式 `ConfigStore`。
@MainActor
private final class CoreHarness {
    let directory: URL
    let url: URL
    let store: ConfigStore

    init(config: AppConfig = makeSecretConfig()) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EZSwitchTests-core-config-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("config.json")
        try JSONEncoder().encode(config).write(to: url)
        store = ConfigStore(configURL: url)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    var diskData: Data { (try? Data(contentsOf: url)) ?? Data() }
    var diskText: String { String(decoding: diskData, as: UTF8.self) }

    var modificationDate: Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// 把配置文件的 mtime 拨回很久以前：之后任何写盘都会让它变新。
    func backdateFile() throws -> Date {
        let old = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        return old
    }
}

private func remote(_ id: UUID, in config: AppConfig) -> RemoteModel? {
    config.remotes.first { $0.id == id }
}

/// 以 `base`（脱敏快照）为基础编码一次前端编辑。
private func encodeEdit(_ base: CoreConfigSnapshot, revision: UInt64? = nil,
                        selections: [UUID: UUID] = [:],
                        _ mutate: (inout AppConfig) -> Void = { _ in }) throws -> Data {
    var config = base.config
    mutate(&config)
    return try JSONEncoder().encode(CoreConfigEdit(baseRevision: revision ?? base.revision,
                                                   config: config, selections: selections))
}

/// 返回 `data` 里出现的 secret（空 = 没泄露）。
private func leaks(in data: Data, _ secrets: [String] = Secrets.all) -> [String] {
    let text = String(decoding: data, as: UTF8.self)
    return secrets.filter { text.contains($0) }
}

private func encoded<T: Encodable>(_ value: T) throws -> Data { try JSONEncoder().encode(value) }

/// 断言核心拒绝了这次编辑：状态码 / 错误码正确，配置 / revision / 磁盘文件逐字节不变，
/// 且错误正文既不含核心已有的 secret，也不回显请求里带来的 `echo`。
@MainActor
@discardableResult
private func expectRejected(_ core: CoreHarness, _ body: Data, status: Int, code: String,
                            echo: [String] = [],
                            sourceLocation: SourceLocation = #_sourceLocation) -> CoreConfigError? {
    let config = core.store.config
    let revision = core.store.coreRevision
    let disk = core.diskData
    do {
        _ = try core.store.applyCoreEdit(body)
        Issue.record("edit was unexpectedly accepted", sourceLocation: sourceLocation)
        return nil
    } catch let error as CoreConfigError {
        #expect(error.httpStatus == status, sourceLocation: sourceLocation)
        #expect(error.code == code, sourceLocation: sourceLocation)
        #expect(core.store.config == config, "core config changed", sourceLocation: sourceLocation)
        #expect(core.store.coreRevision == revision, "revision changed", sourceLocation: sourceLocation)
        #expect(core.diskData == disk, "config file changed", sourceLocation: sourceLocation)
        let response = error.responseBody
        #expect(leaks(in: response, Secrets.all + echo).isEmpty, "error body leaks a secret",
                sourceLocation: sourceLocation)
        if status != 409 {
            #expect(String(decoding: response, as: UTF8.self).contains("\"error\":\"\(code)\""),
                    sourceLocation: sourceLocation)
            #expect(CoreConfigErrorBody.message(from: response) != nil, sourceLocation: sourceLocation)
        }
        return error
    } catch {
        Issue.record("unexpected error: \(error)", sourceLocation: sourceLocation)
        return nil
    }
}

// MARK: 环回：镜像 ⇄ 核心（无 HTTP）

/// 与真实传输错误同型：状态码 + 响应正文（`CoreConfigSync` 据此识别 409 / 读取错误原因）。
private struct LoopbackFailure: CoreRequestFailure {
    let statusCode: Int
    let responseBody: Data?
}

@MainActor
private final class WireLog {
    /// 镜像发来的每个 PUT 正文（原样）。
    var puts: [Data] = []
    /// 核心应用某次 PUT 之前执行：模拟另一个写入者抢先改了核心。
    var beforeApply: (() -> Void)?
}

/// 一个核心 + 一个前端镜像，PUT 直接交给核心的 `applyCoreEdit`，错误按 HTTP 层同样的状态码 / 正文映射。
@MainActor
private final class MirrorPair {
    let core: CoreHarness
    let mirror: ConfigStore
    let log: WireLog
    let anchor: URL

    init(core: CoreHarness, connect: Bool = true) {
        let log = WireLog()
        let store = core.store
        let request: CoreConfigRequest = { path, method, body in
            try await MainActor.run { () throws -> Data in
                guard path == CoreConfigSync.path, method == "PUT", let body else {
                    throw LoopbackFailure(statusCode: 404, responseBody: nil)
                }
                log.puts.append(body)
                log.beforeApply?()
                do {
                    return try JSONEncoder().encode(store.applyCoreEdit(body))
                } catch let error as CoreConfigError {
                    throw LoopbackFailure(statusCode: error.httpStatus, responseBody: error.responseBody)
                }
            }
        }
        let anchor = core.directory.appendingPathComponent("mirror-anchor", isDirectory: true)
            .appendingPathComponent("config.json")
        self.core = core
        self.log = log
        self.anchor = anchor
        self.mirror = ConfigStore(remoteRequest: request,
                                  usageStore: UsageStore(remoteRequest: { _, _, _ in Data() }),
                                  configURL: anchor)
        if connect { mirror.acceptCoreSnapshot(core.store.coreSnapshot(), port: 39999) }
    }
}

// MARK: 真实传输（替身 HTTP 客户端）上的镜像

/// 真实 `CoreTransport`（签名、证明校验、体积上限都是生产代码）+ `MockCoreServer` 替身，不开 socket。
/// 核心 PUT 的应答是把收到的编辑原样回显成下一个 revision 的快照。
private final class WireFixture: @unchecked Sendable {
    let auth: CoreAuthFixture
    let server: MockCoreServer
    let transport: CoreTransport

    init() throws {
        let auth = CoreAuthFixture()
        let server = MockCoreServer(service: try auth.makeService())
        let clock = auth.clock
        self.auth = auth
        self.server = server
        self.transport = CoreTransport(port: 39001, credential: server.credential,
                                       serverID: server.credential.serverID, httpClient: server,
                                       now: { clock.date })
        server.setHandler { seen in
            guard seen.path == CoreAPI.configPath, seen.method == "PUT",
                  let edit = try? JSONDecoder().decode(CoreConfigEdit.self, from: seen.body),
                  let data = try? JSONEncoder().encode(
                    CoreConfigSnapshot(config: edit.config, revision: edit.baseRevision + 1)) else {
                return .json(404, #"{"error":"not_found"}"#)
            }
            return .json(200, String(decoding: data, as: UTF8.self))
        }
    }

    var puts: [MockCoreServer.Seen] { server.seen(path: CoreAPI.configPath).filter { $0.method == "PUT" } }
}

// MARK: - 参数化用例

/// 请求体里的各种“坏 UUID / 坏结构”。
enum CoreConfigSyncMalformedBody: String, CaseIterable, Sendable {
    case badRemoteID, badRouteRemoteID, badFallbackID
    case badSelectionKey, badSelectionValue, caseDuplicateSelectionKey
    case badRevisionType, negativeRevision, missingConfig
    case notJSON, empty, truncated

    func transform(_ valid: Data) throws -> Data {
        switch self {
        case .notJSON: return Data("{not json".utf8)
        case .empty: return Data()
        case .truncated: return valid.prefix(valid.count / 2)
        default: break
        }
        var root = try #require(try JSONSerialization.jsonObject(with: valid) as? [String: Any])
        var config = try #require(root["config"] as? [String: Any])
        var remotes = try #require(config["remotes"] as? [[String: Any]])
        var fakes = try #require(config["fakes"] as? [[String: Any]])
        switch self {
        case .badRemoteID: remotes[0]["id"] = "not-a-uuid"
        case .badRouteRemoteID: fakes[0]["remoteID"] = "not-a-uuid"
        case .badFallbackID: fakes[0]["fallbackRemoteIDs"] = ["not-a-uuid"]
        case .badSelectionKey: root["selections"] = ["not-a-uuid": IDs.alpha1.uuidString]
        case .badSelectionValue: root["selections"] = [IDs.main.uuidString: "not-a-uuid"]
        case .caseDuplicateSelectionKey:
            root["selections"] = [IDs.main.uuidString: IDs.alpha1.uuidString,
                                  IDs.main.uuidString.lowercased(): IDs.alpha1.uuidString]
        case .badRevisionType: root["baseRevision"] = "abc"
        case .negativeRevision: root["baseRevision"] = -1
        case .missingConfig: break
        case .notJSON, .empty, .truncated: break
        }
        config["remotes"] = remotes
        config["fakes"] = fakes
        root["config"] = self == .missingConfig ? nil : config
        return try JSONSerialization.data(withJSONObject: root)
    }
}

/// 缺上游 / 结构不合法：每项都应被核心以 422 `invalid_config` 拒绝。
enum CoreConfigSyncInvalidConfig: String, CaseIterable, Sendable {
    case noProtocolEnabled
    case routeReferencesMissingRemote
    case fallbackReferencesMissingRemote
    case remoteRemovedWhileStillRouted
    case selectedRemoteOutsideCandidates
    case selectionTargetOutsideRoute
    case selectionForUnknownRoute
    case duplicateRemoteID
    case duplicateRouteID
    case duplicateRouteModelID
    case portZero
    case portTooLarge

    var message: String {
        switch self {
        case .noProtocolEnabled: return "至少启用一种接口协议"
        case .routeReferencesMissingRemote, .fallbackReferencesMissingRemote,
             .remoteRemovedWhileStillRouted: return "引用了不存在的模型"
        case .selectedRemoteOutsideCandidates: return "手动选择不在候选列表中"
        case .selectionTargetOutsideRoute, .selectionForUnknownRoute: return "手动切换的目标不在该路由的候选列表中"
        case .duplicateRemoteID: return "远端 ID 重复"
        case .duplicateRouteID: return "路由 ID 重复"
        case .duplicateRouteModelID: return "路由模型 ID 重复"
        case .portZero, .portTooLarge: return "端口必须在 1–65535 之间"
        }
    }

    func apply(to config: inout AppConfig, selections: inout [UUID: UUID]) {
        switch self {
        case .noProtocolEnabled:
            config.remotes[0].apiEndpoints = APIEndpointSettings(chat: .disabled, responses: .disabled,
                                                                 messages: .disabled)
        case .routeReferencesMissingRemote: config.fakes[0].remoteID = UUID()
        case .fallbackReferencesMissingRemote: config.fakes[0].fallbackRemoteIDs = [UUID()]
        case .remoteRemovedWhileStillRouted: config.remotes.removeAll { $0.id == IDs.beta }
        case .selectedRemoteOutsideCandidates: config.fakes[0].selectedRemoteID = IDs.alpha2
        case .selectionTargetOutsideRoute: selections = [IDs.main: IDs.alpha2]
        case .selectionForUnknownRoute: selections = [UUID(): IDs.alpha1]
        case .duplicateRemoteID: config.remotes.append(config.remotes[0])
        case .duplicateRouteID: config.fakes[1].id = config.fakes[0].id
        case .duplicateRouteModelID: config.fakes[1].fakeModelID = config.fakes[0].fakeModelID
        case .portZero: config.port = 0
        case .portTooLarge: config.port = 65536
        }
    }
}

/// 占位符找不到可还原的原值：一律 422 `unresolved_placeholder`，占位符绝不落盘。
enum CoreConfigSyncUnresolved: String, CaseIterable, Sendable {
    case newProviderWithoutSibling
    case newModelWithHeaderMissingFromSibling
    case newModelWithRedactedURLButNoOriginalUserinfo
    case renamedHeaderKeepingPlaceholder
    case redactedQueryAddedToExistingURL
    case extensionSecretWithoutOriginal
    case extensionArrayResized

    func apply(to config: inout AppConfig) {
        let chatURL = "https://api.gamma.example/v1"
        switch self {
        case .newProviderWithoutSibling:
            config.remotes.append(RemoteModel(id: UUID(), name: "Gamma · g1", apiKey: placeholder, model: "g1",
                                              extraHeaders: [:], apiEndpoints: .all(baseURL: chatURL)))
        case .newModelWithHeaderMissingFromSibling:
            config.remotes.append(RemoteModel(id: UUID(), name: "Alpha · m3", apiKey: placeholder, model: "m3",
                                              extraHeaders: ["X-New": placeholder],
                                              apiEndpoints: config.remotes[0].apiEndpoints))
        case .newModelWithRedactedURLButNoOriginalUserinfo:
            config.remotes.append(RemoteModel(
                id: UUID(), name: "Beta · b2", apiKey: placeholder, model: "b2",
                extraHeaders: ["Authorization": placeholder],
                apiEndpoints: .all(baseURL: "https://\(CoreConfigRedaction.urlPlaceholder)@api.beta.example/v1")))
        case .renamedHeaderKeepingPlaceholder:
            config.remotes[0].extraHeaders = ["X-Renamed": placeholder, "X-Org": placeholder]
        case .redactedQueryAddedToExistingURL:
            config.remotes[2].apiEndpoints.chat.baseURL =
                "https://api.beta.example/v1?token=\(CoreConfigRedaction.urlPlaceholder)"
        case .extensionSecretWithoutOriginal:
            var tps = config.extensions.extensionValue(for: "tps")?.objectValue ?? [:]
            tps["newToken"] = .string(placeholder)
            config.extensions.setExtensionValue(.object(tps), for: "tps")
        case .extensionArrayResized:
            var tps = config.extensions.extensionValue(for: "tps")?.objectValue ?? [:]
            tps["backupTokens"] = .array([.string(placeholder)])
            config.extensions.setExtensionValue(.object(tps), for: "tps")
        }
    }
}

// MARK: - 测试

@MainActor
@Suite("Core config sync")
struct CoreConfigSyncTests {

    // MARK: 全量脱敏

    @Test func snapshotRedactsProviderKeysHeadersProxyAndTPSSecrets() throws {
        let core = try CoreHarness()
        // 夹具自检：所有 secret 都真的在磁盘配置里，否则下面的“不泄露”断言会空转。
        let disk = core.diskText
        for secret in Secrets.all { #expect(disk.contains(secret), "fixture lost \(secret)") }

        let snapshot = core.store.coreSnapshot()
        #expect(leaks(in: try encoded(snapshot)).isEmpty)

        // 结构、身份、非 secret 字段原样保留；secret 一律是占位符。
        #expect(snapshot.revision == core.store.coreRevision)
        #expect(snapshot.config.port == 8788)
        #expect(snapshot.config.remotes.map(\.id) == [IDs.alpha1, IDs.alpha2, IDs.beta])
        #expect(snapshot.config.remotes.map(\.name) == ["Alpha · m1", "Alpha · m2", "Beta · b1"])
        #expect(snapshot.config.fakes == core.store.config.fakes)
        #expect(snapshot.activeRouteIDs == [IDs.main: IDs.alpha1, IDs.fast: IDs.beta])

        let alpha = try #require(remote(IDs.alpha1, in: snapshot.config))
        #expect(alpha.apiKey == placeholder)
        #expect(Set(alpha.extraHeaders.keys) == ["X-Api-Key", "X-Org"])
        #expect(alpha.extraHeaders.values.allSatisfy { $0 == placeholder })
        let redactedURL = "https://__redacted__@api.alpha.example/v1?api_key=__redacted__&region=eu"
        for kind in [EndpointKind.chat, .responses, .messages] {
            #expect(alpha.apiEndpoints[kind].baseURL == redactedURL)
            #expect(alpha.apiEndpoints[kind].enabled)
        }
        #expect(ConfigStore.isValidHTTPURL(redactedURL))

        let beta = try #require(remote(IDs.beta, in: snapshot.config))
        #expect(beta.apiKey == placeholder)
        #expect(beta.extraHeaders == ["Authorization": placeholder])
        #expect(beta.apiEndpoints.chat.baseURL == "https://api.beta.example/v1")

        let proxy = try #require(snapshot.config.extensions.extensionValue(for: "outboundProxy")?.objectValue)
        #expect(proxy["enabled"] == .bool(true))
        #expect(proxy["providerNames"] == .array([.string("Alpha")]))
        #expect(proxy["address"] == .string("http://__redacted__@127.0.0.1:7890"))
        #expect(proxy["password"] == .string(placeholder))

        let tps = try #require(snapshot.config.extensions.extensionValue(for: "tps")?.objectValue)
        #expect(tps["enabled"] == .bool(true))
        #expect(tps["apiToken"] == .string(placeholder))
        #expect(tps["webhook"] == .string("https://hooks.tps.example/in?id=7&secret=__redacted__"))
        #expect(tps["nested"]?.objectValue?["clientSecret"] == .string(placeholder))
        #expect(tps["nested"]?.objectValue?["labels"] == .array([.string("public-label")]))
        #expect(tps["numericToken"] == .string(placeholder))
        #expect(tps["backupTokens"] == .array([.string(placeholder), .string(placeholder)]))
        #expect(tps["unrelated"] == .string("hello"))

        // 脱敏只作用于快照副本，核心的真实配置分毫未动。
        #expect(core.store.config.remotes[0].apiKey == Secrets.alphaKey)
        #expect(core.diskText == disk)
    }

    @Test func redactionIsIdempotentAndKeepsUnsetCredentialsVisible() throws {
        let core = try CoreHarness()
        let once = CoreConfigRedaction.redact(core.store.config)
        #expect(CoreConfigRedaction.redact(once) == once)
        #expect(once.remotes.allSatisfy(CoreConfigRedaction.containsPlaceholder))

        // 空值与模板 key 不是 secret：保持原样，前端据此区分“未设置 / 待配置”和“已保存”。
        let unset = RemoteModel(id: UUID(), name: "Unset · u", apiKey: "", model: "u",
                                extraHeaders: ["X-Empty": ""], apiEndpoints: .all(baseURL: "https://u.example/v1"))
        let template = RemoteModel(id: UUID(), name: "Tpl · t", apiKey: CoreConfigRedaction.templateAPIKey,
                                   model: "t", extraHeaders: [:], apiEndpoints: .all(baseURL: "https://t.example"))
        #expect(CoreConfigRedaction.redact(unset) == unset)
        #expect(CoreConfigRedaction.redact(template) == template)
        #expect(!CoreConfigRedaction.containsPlaceholder(CoreConfigRedaction.redact(unset)))
        #expect(!CoreConfigRedaction.containsPlaceholder(CoreConfigRedaction.redact(template)))
    }

    @Test(arguments: [
        ("https://u:p@host/v1", "https://__redacted__@host/v1"),
        ("https://tok@host", "https://__redacted__@host"),
        ("https://host/v1?api_key=abc&model=x", "https://host/v1?api_key=__redacted__&model=x"),
        ("https://host/v1?x-api-key=abc&Token=1&sig=2", "https://host/v1?x-api-key=__redacted__&Token=__redacted__&sig=__redacted__"),
        ("https://u:p@host/v1?token=a&token=b#frag", "https://__redacted__@host/v1?token=__redacted__&token=__redacted__#frag"),
        ("https://host/v1?key=", "https://host/v1?key="),
        ("https://host/v1?key", "https://host/v1?key"),
        ("https://host:8443/a/b?x=1#frag", "https://host:8443/a/b?x=1#frag"),
        ("http://[::1]:8080/v1", "http://[::1]:8080/v1"),
        ("not a url", "not a url"),
    ])
    func urlSecretsAreRedactedAndRestorable(raw: String, expected: String) {
        let redacted = CoreURLSecrets.redact(raw)
        #expect(redacted == expected)
        #expect(CoreURLSecrets.redact(redacted) == redacted)
        // 无 secret 的地址逐字节不变；有 secret 的能无损还原。
        #expect(CoreURLSecrets.restore(redacted, from: raw) == raw)
    }

    @Test func urlRestoreFailsWhenTheOriginalCannotSupplyTheSecret() {
        let redacted = "https://__redacted__@host/v1"
        #expect(CoreURLSecrets.restore(redacted, from: nil) == nil)
        #expect(CoreURLSecrets.restore(redacted, from: "https://host/v1") == nil)
        #expect(CoreURLSecrets.restore("https://host/v1?token=__redacted__", from: "https://host/v1") == nil)
        // 同名参数按出现次序对应，原值不够时失败而不是错位。
        #expect(CoreURLSecrets.restore("https://h/?token=__redacted__&token=__redacted__",
                                       from: "https://h/?token=a") == nil)
        #expect(CoreURLSecrets.restore("https://h/?token=__redacted__&token=__redacted__",
                                       from: "https://h/?token=a&token=b") == "https://h/?token=a&token=b")
    }

    @Test func secretNamesPropagateIntoNestedExtensionValues() {
        var settings = ExtensionSettings()
        settings.setExtensionValue(.object([
            "apiKey": .string("k1"),
            "emptySecret": .string(""),
            "authHeaders": .array([.object(["name": .string("Authorization"), "value": .string("Bearer v")])]),
            "plain": .object(["clientSecret": .string("s"), "depth": .object(["password": .int(42)]),
                              "flag": .bool(true), "nothing": .null, "note": .string("hi")]),
            "endpoint": .string("socks5://user:pw@proxy.local:1080"),
        ]), for: "ext")
        settings.setExtensionValue(.string("top-level-secret"), for: "apiToken")

        let out = CoreConfigRedaction.redact(settings)
        let node = out.extensionValue(for: "ext")?.objectValue
        #expect(node?["apiKey"] == .string(placeholder))
        #expect(node?["emptySecret"] == .string(""))
        #expect(node?["authHeaders"] == .array([.object(["name": .string(placeholder),
                                                         "value": .string(placeholder)])]))
        let plain = node?["plain"]?.objectValue
        #expect(plain?["clientSecret"] == .string(placeholder))
        #expect(plain?["depth"]?.objectValue?["password"] == .string(placeholder))   // 数字 secret 也被遮住
        #expect(plain?["flag"] == .bool(true))
        #expect(plain?["nothing"] == .null)
        #expect(plain?["note"] == .string("hi"))
        #expect(node?["endpoint"] == .string("socks5://__redacted__@proxy.local:1080"))
        #expect(out.extensionValue(for: "apiToken") == .string(placeholder))
    }

    // MARK: 占位符不修改原秘密

    @Test func placeholderOnlyEditKeepsEveryOriginalSecret() throws {
        let core = try CoreHarness()
        let before = core.store.config
        let base = core.store.coreSnapshot()

        let response = try core.store.applyCoreEdit(
            try encodeEdit(base) { $0.fakes[0].displayName = "Renamed route" })

        #expect(core.store.config.fakes[0].displayName == "Renamed route")   // 编辑本身生效
        #expect(core.store.config.remotes == before.remotes)                 // key / 请求头 / URL 凭据逐字不变
        #expect(core.store.config.extensions == before.extensions)           // 含数字 token 的原类型
        let disk = core.diskText
        for secret in Secrets.all { #expect(disk.contains(secret), "lost \(secret)") }
        #expect(!disk.contains(placeholder))
        #expect(!disk.contains(CoreConfigRedaction.urlPlaceholder))
        #expect(response.revision == base.revision + 1)
        #expect(leaks(in: try encoded(response)).isEmpty)
    }

    @Test func unchangedRoundTripDoesNotWriteOrBumpRevision() throws {
        let core = try CoreHarness()
        let base = core.store.coreSnapshot()
        let before = core.store.config
        let disk = core.diskData
        let old = try core.backdateFile()

        let response = try core.store.applyCoreEdit(try encodeEdit(base))

        #expect(response == core.store.coreSnapshot())
        #expect(response.revision == base.revision)
        #expect(core.store.config == before)
        #expect(core.diskData == disk)
        #expect(core.modificationDate == old, "an unchanged edit must not rewrite the config file")
    }

    @Test func placeholdersResolveByRecordIdentityNotPosition() throws {
        let core = try CoreHarness()
        let before = core.store.config
        let base = core.store.coreSnapshot()

        _ = try core.store.applyCoreEdit(try encodeEdit(base) { $0.remotes.reverse() })

        #expect(core.store.config.remotes.map(\.id) == [IDs.beta, IDs.alpha2, IDs.alpha1])   // 重排生效
        for original in before.remotes {
            #expect(remote(original.id, in: core.store.config) == original, "\(original.name) got another key")
        }
    }

    @Test(arguments: [
        ("<redacted>", "<redacted>"),
        ("<redacted>abc", "abc"),
        ("abc<redacted>", "abc"),
        ("<redacted><redacted>", "<redacted>"),
        ("", ""),
        ("plain", "plain"),
    ])
    func editedCredentialTextReconcilesWithResidualPlaceholder(text: String, expected: String) {
        #expect(CoreConfigRedaction.reconcileEditedCredential(text) == expected)
    }

    @Test(arguments: CoreConfigSyncUnresolved.allCases)
    func placeholdersWithoutAnOriginalAreRejectedAndNeverPersisted(_ scenario: CoreConfigSyncUnresolved) throws {
        let core = try CoreHarness()
        let body = try encodeEdit(core.store.coreSnapshot()) { scenario.apply(to: &$0) }
        expectRejected(core, body, status: 422, code: "unresolved_placeholder")
        #expect(!core.diskText.contains(placeholder))
        #expect(!core.diskText.contains(CoreConfigRedaction.urlPlaceholder))
    }

    // MARK: 新增和修改密钥能安全提交

    @Test func newProviderWithPlaintextCredentialsIsSavedAndNeverEchoed() throws {
        let core = try CoreHarness()
        let base = core.store.coreSnapshot()
        let before = core.store.config
        let key = "sk-gamma-NEW-4a8e", header = "gamma-header-NEW-21", pass = "gp-NEW-66"
        let gamma = RemoteModel(id: UUID(), name: "Gamma · g1", apiKey: key, model: "g1",
                                extraHeaders: ["X-Token": header],
                                apiEndpoints: .enabled([.chat], baseURL: "https://gu:\(pass)@api.gamma.example/v1/"))

        let response = try core.store.applyCoreEdit(try encodeEdit(base) { $0.remotes.append(gamma) })

        let saved = try #require(remote(gamma.id, in: core.store.config))
        #expect(saved.apiKey == key)
        #expect(saved.extraHeaders == ["X-Token": header])
        #expect(saved.apiEndpoints.chat.baseURL == "https://gu:\(pass)@api.gamma.example/v1")   // 仅规范化结尾斜杠
        let disk = core.diskText
        for secret in [key, header, pass] { #expect(disk.contains(secret)) }
        for original in before.remotes { #expect(remote(original.id, in: core.store.config) == original) }

        #expect(response.revision == base.revision + 1)
        let echoed = try #require(remote(gamma.id, in: response.config))
        #expect(echoed.apiKey == placeholder)
        #expect(echoed.extraHeaders == ["X-Token": placeholder])
        #expect(echoed.apiEndpoints.chat.baseURL == "https://__redacted__@api.gamma.example/v1")
        #expect(leaks(in: try encoded(response), Secrets.all + [key, header, pass]).isEmpty)
    }

    @Test func modifiedKeyAndHeaderReplaceOnlyTheEditedRecord() throws {
        let core = try CoreHarness()
        let before = core.store.config
        let rotated = "sk-alpha-ROTATED-91", rotatedHeader = "alpha-header-ROTATED-12"

        let response = try core.store.applyCoreEdit(try encodeEdit(core.store.coreSnapshot()) {
            $0.remotes[0].apiKey = rotated
            $0.remotes[0].extraHeaders["X-Api-Key"] = rotatedHeader   // X-Org 仍是占位符
        })

        let alpha1 = try #require(remote(IDs.alpha1, in: core.store.config))
        #expect(alpha1.apiKey == rotated)
        #expect(alpha1.extraHeaders["X-Api-Key"] == rotatedHeader)
        #expect(alpha1.extraHeaders["X-Org"] == Secrets.alphaOrgHeader)   // 未改的头沿用原值
        #expect(alpha1.apiEndpoints == before.remotes[0].apiEndpoints)    // URL 凭据沿用
        #expect(remote(IDs.alpha2, in: core.store.config) == before.remotes[1])
        #expect(remote(IDs.beta, in: core.store.config) == before.remotes[2])
        #expect(core.diskText.contains(rotated))
        #expect(leaks(in: try encoded(response), Secrets.all + [rotated, rotatedHeader]).isEmpty)
    }

    @Test func clearingAKeySubmitsEmptyAndRemovesIt() throws {
        let core = try CoreHarness()
        let response = try core.store.applyCoreEdit(try encodeEdit(core.store.coreSnapshot()) {
            $0.remotes[2].apiKey = ""
        })
        #expect(core.store.config.remotes[2].apiKey == "")
        #expect(!core.diskText.contains(Secrets.betaKey))
        let echoed = try #require(remote(IDs.beta, in: response.config))
        #expect(echoed.apiKey == "")   // 空 = 未设置，不是占位符
        #expect(echoed.extraHeaders == ["Authorization": placeholder])   // 没动的请求头仍受保护
    }

    @Test func newModelUnderAnExistingProviderInheritsCredentialsThroughPlaceholders() throws {
        let core = try CoreHarness()
        let alpha = core.store.config.remotes[0]
        // 与 `addModel` 对镜像的效果一致：复制供应商统一配置（此时全是占位符）。
        let added = RemoteModel(id: UUID(), name: "Alpha · m3", apiKey: placeholder, model: "m3",
                                extraHeaders: ["X-Api-Key": placeholder, "X-Org": placeholder],
                                apiEndpoints: core.store.coreSnapshot().config.remotes[0].apiEndpoints)

        _ = try core.store.applyCoreEdit(try encodeEdit(core.store.coreSnapshot()) { $0.remotes.append(added) })

        let saved = try #require(remote(added.id, in: core.store.config))
        #expect(saved.apiKey == alpha.apiKey)
        #expect(saved.extraHeaders == alpha.extraHeaders)
        #expect(saved.apiEndpoints == alpha.apiEndpoints)
        #expect(!core.diskText.contains(placeholder))
    }

    @Test func modifiedAndNewExtensionSecretsAreSavedAndRedactedBack() throws {
        let core = try CoreHarness()
        let before = core.store.config
        let token = "tps-token-ROTATED-12", refresh = "tps-refresh-NEW-33", password = "proxy-ROTATED-44"

        let response = try core.store.applyCoreEdit(try encodeEdit(core.store.coreSnapshot()) { config in
            var tps = config.extensions.extensionValue(for: "tps")?.objectValue ?? [:]
            tps["apiToken"] = .string(token)
            tps["refreshToken"] = .string(refresh)
            config.extensions.setExtensionValue(.object(tps), for: "tps")
            var proxy = config.extensions.extensionValue(for: "outboundProxy")?.objectValue ?? [:]
            proxy["password"] = .string(password)
            config.extensions.setExtensionValue(.object(proxy), for: "outboundProxy")
        })

        let tps = try #require(core.store.config.extensions.extensionValue(for: "tps")?.objectValue)
        #expect(tps["apiToken"] == .string(token))
        #expect(tps["refreshToken"] == .string(refresh))
        // 没动的 secret（含数字类型）沿用原值。
        let oldTPS = before.extensions.extensionValue(for: "tps")?.objectValue
        #expect(tps["numericToken"] == oldTPS?["numericToken"])
        #expect(tps["nested"] == oldTPS?["nested"])
        #expect(tps["webhook"] == oldTPS?["webhook"])
        let proxy = try #require(core.store.config.extensions.extensionValue(for: "outboundProxy")?.objectValue)
        #expect(proxy["password"] == .string(password))
        #expect(proxy["address"] == before.extensions.extensionValue(for: "outboundProxy")?.objectValue?["address"])
        #expect(leaks(in: try encoded(response), Secrets.all + [token, refresh, password]).isEmpty)
    }

    @Test func mirrorSubmitsRotatedAndNewKeysWithoutRevealingExistingSecrets() async throws {
        let pair = MirrorPair(core: try CoreHarness())
        let (core, mirror) = (pair.core, pair.mirror)
        #expect(mirror.isCoreConnected)
        #expect(mirror.config == core.store.coreSnapshot().config)   // 镜像只持有脱敏视图
        let before = core.store.config
        let rotated = "sk-alpha-MIRROR-ROTATED-5", fresh = "sk-delta-MIRROR-NEW-8"

        #expect(mirror.updateProvider("Alpha", name: "Alpha", apiEndpoints: nil, apiKey: rotated,
                                      extraHeaders: nil) == nil)
        #expect(mirror.addProvider(name: "Delta", modelIDs: ["d1"], apiKey: fresh, extraHeaders: [:],
                                   apiEndpoints: .all(baseURL: "https://api.delta.example/v1")) == nil)
        await mirror.awaitCoreWrites()

        // 线上只有：占位符 + 本次改动的新明文。
        #expect(!pair.log.puts.isEmpty)
        for body in pair.log.puts { #expect(leaks(in: body).isEmpty, "mirror PUT carried an existing secret") }
        #expect(pair.log.puts.contains { leaks(in: $0, [rotated]).count == 1 })
        #expect(pair.log.puts.contains { leaks(in: $0, [fresh]).count == 1 })

        // 核心：被改的与新增的生效，其余原样（占位符被还原）。
        for id in [IDs.alpha1, IDs.alpha2] {
            let record = try #require(remote(id, in: core.store.config))
            #expect(record.apiKey == rotated)
            #expect(record.extraHeaders == before.remotes[0].extraHeaders)
            #expect(record.apiEndpoints == before.remotes[0].apiEndpoints)
        }
        #expect(remote(IDs.beta, in: core.store.config) == before.remotes[2])
        #expect(core.store.config.remotes.first { $0.name == "Delta · d1" }?.apiKey == fresh)
        #expect(core.store.config.extensions == before.extensions)

        // 镜像：写入结束后回到核心的脱敏快照，不留任何明文；也从不写本机配置。
        #expect(mirror.configSaveError == nil)
        #expect(mirror.config == core.store.coreSnapshot().config)
        #expect(mirror.coreSync?.confirmedRevision == core.store.coreRevision)
        #expect(leaks(in: try encoded(mirror.config), Secrets.all + [rotated, fresh]).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: pair.anchor.path))
    }

    // MARK: 修订冲突 409 不覆盖

    @Test func staleRevisionIsRejectedWith409AndNothingIsOverwritten() throws {
        let core = try CoreHarness()
        let stale = core.store.coreSnapshot()
        let winner = try core.store.applyCoreEdit(try encodeEdit(stale) { $0.fakes[0].displayName = "Winner" })
        #expect(winner.revision == stale.revision + 1)

        let loserKey = "sk-loser-STALE-31"
        let body = try encodeEdit(stale) { config in
            config.fakes[0].displayName = "Loser"
            config.remotes.append(RemoteModel(id: UUID(), name: "Loser · l1", apiKey: loserKey, model: "l1",
                                              extraHeaders: [:], apiEndpoints: .all(baseURL: "https://l.example/v1")))
        }
        let error = try #require(expectRejected(core, body, status: 409, code: "revision_conflict",
                                                echo: [loserKey]))

        // 409 正文是核心最新的脱敏快照，前端据此对齐。
        let latest = try JSONDecoder().decode(CoreConfigSnapshot.self, from: error.responseBody)
        #expect(latest == core.store.coreSnapshot())
        #expect(latest.revision == winner.revision)
        #expect(latest.config.fakes[0].displayName == "Winner")
        #expect(!core.diskText.contains(loserKey))
    }

    @Test func anyRevisionOtherThanTheCurrentOneConflicts() throws {
        let core = try CoreHarness()
        let base = core.store.coreSnapshot()
        for revision in [0, base.revision - 1, base.revision + 1, UInt64.max] {
            let body = try encodeEdit(base, revision: revision) { $0.fakes[0].displayName = "X" }
            expectRejected(core, body, status: 409, code: "revision_conflict")
        }
    }

    @Test func conflictIsDecidedBeforePlaceholderResolutionOrValidation() throws {
        let core = try CoreHarness()
        let stale = core.store.coreSnapshot()
        _ = try core.store.applyCoreEdit(try encodeEdit(stale) { $0.fakes[0].displayName = "Winner" })
        // 既有无法还原的占位符，又有非法端口：仍是 409（而不是 422），且什么都没写。
        let body = try encodeEdit(stale) { config in
            config.port = 0
            config.remotes.append(RemoteModel(id: UUID(), name: "Gamma · g", apiKey: placeholder, model: "g",
                                              extraHeaders: [:], apiEndpoints: .all(baseURL: "ftp://x")))
        }
        expectRejected(core, body, status: 409, code: "revision_conflict")
    }

    @Test func mirrorAdoptsTheLatestSnapshotOn409WithoutOverwritingTheCore() async throws {
        let pair = MirrorPair(core: try CoreHarness())
        let (core, mirror) = (pair.core, pair.mirror)
        // 镜像同步之后，另一个写入者改了核心；镜像并不知道。
        core.store.setPort(9100)
        let latest = core.store.coreSnapshot()
        let coreConfig = core.store.config
        let disk = core.diskData
        let staleKey = "sk-epsilon-STALE-77"

        #expect(mirror.addProvider(name: "Epsilon", modelIDs: ["e1"], apiKey: staleKey, extraHeaders: [:],
                                   apiEndpoints: .all(baseURL: "https://api.epsilon.example/v1")) == nil)
        await mirror.awaitCoreWrites()

        #expect(pair.log.puts.count == 1)
        #expect(core.store.config == coreConfig)
        #expect(core.store.coreRevision == latest.revision)
        #expect(core.diskData == disk)
        #expect(!core.diskText.contains(staleKey))
        // 镜像回滚乐观修改，并采纳 409 正文里的最新快照。
        #expect(mirror.config == latest.config)
        #expect(mirror.config.port == 9100)
        #expect(!mirror.config.remotes.contains { $0.name.hasPrefix("Epsilon") })
        #expect(mirror.coreSync?.confirmedRevision == latest.revision)
        #expect(mirror.configSaveError?.contains("最新配置") == true)
        #expect(leaks(in: try encoded(mirror.config), [staleKey]).isEmpty)
    }

    // MARK: 坏 UUID / 无效 base URL / 缺上游

    @Test(arguments: CoreConfigSyncMalformedBody.allCases)
    func malformedBodiesAreRejectedWith400WithoutEchoOrSideEffects(_ kind: CoreConfigSyncMalformedBody) throws {
        let echo = "sk-malformed-ECHO-19"
        func validBody(for core: CoreHarness) throws -> Data {
            try encodeEdit(core.store.coreSnapshot(), selections: [IDs.main: IDs.alpha1]) { config in
                config.remotes.append(RemoteModel(id: UUID(), name: "Gamma · g1", apiKey: echo, model: "g1",
                                                  extraHeaders: [:],
                                                  apiEndpoints: .all(baseURL: "https://g.example/v1")))
            }
        }
        // 对照：未破坏的同一份请求能被接受，所以下面被拒绝的原因只可能是“坏”。
        let control = try CoreHarness()
        _ = try control.store.applyCoreEdit(try validBody(for: control))

        let core = try CoreHarness()
        expectRejected(core, try kind.transform(try validBody(for: core)), status: 400,
                       code: "malformed_body", echo: [echo])
    }

    @Test func snapshotDecodingRejectsCorruptRouteMapsAndRoundTripsValidOnes() throws {
        let snapshot = CoreConfigSnapshot(config: makeSecretConfig(), revision: 7,
                                          activeRouteIDs: [IDs.main: IDs.alpha1, IDs.fast: IDs.beta])
        let data = try encoded(snapshot)
        #expect(try JSONDecoder().decode(CoreConfigSnapshot.self, from: data) == snapshot)

        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let wire = try #require(root["activeRouteIDs"] as? [String: String])
        #expect(wire == [IDs.main.uuidString: IDs.alpha1.uuidString, IDs.fast.uuidString: IDs.beta.uuidString])

        func decode(activeRouteIDs: Any?) throws -> CoreConfigSnapshot {
            var copy = root
            copy["activeRouteIDs"] = activeRouteIDs
            return try JSONDecoder().decode(CoreConfigSnapshot.self,
                                            from: JSONSerialization.data(withJSONObject: copy))
        }
        #expect(try decode(activeRouteIDs: nil).activeRouteIDs.isEmpty)   // 缺省 = 空映射
        #expect(throws: DecodingError.self) { try decode(activeRouteIDs: ["not-a-uuid": IDs.alpha1.uuidString]) }
        #expect(throws: DecodingError.self) { try decode(activeRouteIDs: [IDs.main.uuidString: "not-a-uuid"]) }
        #expect(throws: DecodingError.self) {
            try decode(activeRouteIDs: [IDs.main.uuidString: IDs.alpha1.uuidString,
                                        IDs.main.uuidString.lowercased(): IDs.beta.uuidString])
        }
    }

    @Test(arguments: [
        "ftp://files.example/v1",
        "file:///etc/passwd",
        "javascript:alert(1)",
        "api.example.com/v1",
        "https://",
        "http:///v1",
        "https://user:ECHO-URL-PW@",
        "https://exa mple.com/v1",
        "",
        "   ",
    ])
    func invalidBaseURLsAreRejectedWithoutEchoingThem(_ badURL: String) throws {
        let core = try CoreHarness()
        let body = try encodeEdit(core.store.coreSnapshot()) { $0.remotes[0].apiEndpoints.chat.baseURL = badURL }
        let error = try #require(expectRejected(core, body, status: 422, code: "invalid_config",
                                                echo: ["ECHO-URL-PW"]))
        #expect(error.errorDescription?.contains("Base URL") == true)
    }

    @Test(arguments: EndpointKind.allCases)
    func everyEnabledProtocolEndpointIsValidated(_ kind: EndpointKind) throws {
        let core = try CoreHarness()
        let body = try encodeEdit(core.store.coreSnapshot()) { config in
            config.remotes[2].apiEndpoints[kind] = EndpointSetting(enabled: true, baseURL: "ftp://nope.example")
        }
        let error = try #require(expectRejected(core, body, status: 422, code: "invalid_config"))
        #expect(error.errorDescription?.contains(kind.displayName) == true)
    }

    @Test(arguments: CoreConfigSyncInvalidConfig.allCases)
    func missingUpstreamAndBrokenStructureAreRejected(_ scenario: CoreConfigSyncInvalidConfig) throws {
        let core = try CoreHarness()
        let base = core.store.coreSnapshot()
        var config = base.config
        var selections: [UUID: UUID] = [:]
        scenario.apply(to: &config, selections: &selections)
        let body = try encoded(CoreConfigEdit(baseRevision: base.revision, config: config,
                                              selections: selections))
        let error = try #require(expectRejected(core, body, status: 422, code: "invalid_config"))
        #expect(error.errorDescription?.contains(scenario.message) == true,
                "\(scenario): \(error.errorDescription ?? "nil")")
    }

    @Test func mirrorIgnoresInvalidSnapshotsAndKeepsTheLastGoodOne() throws {
        let core = try CoreHarness()
        let good = core.store.coreSnapshot()
        let invalid: [(String, (inout AppConfig) -> Void)] = [
            ("route to a missing upstream", { $0.fakes[0].remoteID = UUID() }),
            ("duplicate remote id", { $0.remotes.append($0.remotes[0]) }),
            ("port out of range", { $0.port = 0 }),
        ]

        // 从未连接过：坏的首个快照不能让镜像进入“已连接”。
        let fresh = MirrorPair(core: core, connect: false).mirror
        for (name, mutate) in invalid {
            var broken = good
            mutate(&broken.config)
            fresh.acceptCoreSnapshot(broken, port: 39999)
            #expect(!fresh.isCoreConnected, "\(name)")
            #expect(fresh.config == AppConfig(), "\(name)")
            #expect(fresh.configLoadError?.contains("核心配置快照无效") == true, "\(name)")
        }

        // 已连接：坏快照被忽略，保留上一个合法快照与 revision。
        let mirror = MirrorPair(core: core).mirror
        for (name, mutate) in invalid {
            var broken = good
            broken.revision += 1
            mutate(&broken.config)
            mirror.acceptCoreSnapshot(broken, port: 39999)
            #expect(mirror.config == good.config, "\(name)")
            #expect(mirror.coreSync?.confirmedRevision == good.revision, "\(name)")
            #expect(mirror.configLoadError != nil, "\(name)")
        }
    }

    // MARK: 输入规模超限

    @Test func clientAndServerAgreeOnTheRequestSizeLimit() {
        #expect(CoreTransport.maxRequestBytes == ManagementLimits.standard.maxBodyBytes)
        #expect(CoreTransport.maxRequestBytes == 1 << 20)
        #expect(CoreTransport.maxEventBytes == 8 << 20)
    }

    /// 前端对核心的 PUT 正文恰好等于上限放行、多 1 字节就在发出之前被拒绝，镜像回滚。
    @Test func oversizedMirrorEditIsRefusedBeforeAnyRequestAndRolledBack() async throws {
        let limit = CoreTransport.maxRequestBytes

        func submit(padding: Int) async throws -> (wire: WireFixture, mirror: ConfigStore) {
            let wire = try WireFixture()
            let mirror = ConfigStore(remote: wire.transport)
            mirror.acceptCoreSnapshot(CoreConfigSnapshot(config: AppConfig(port: 8788, remotes: [], fakes: []),
                                                         revision: 100), port: 39001)
            #expect(mirror.addProvider(name: "Big", modelIDs: ["b1"], apiKey: "k",
                                       extraHeaders: ["X-Pad": String(repeating: "a", count: padding)],
                                       apiEndpoints: .all(baseURL: "https://api.big.example/v1")) == nil)
            await mirror.awaitCoreWrites()
            return (wire, mirror)
        }

        // 正文大小随填充长度严格线性：先量出 1 字节填充时的大小，再算出恰好等于上限的填充。
        let probe = try await submit(padding: 1)
        let baseSize = try #require(probe.wire.puts.first).body.count
        let exact = limit - baseSize + 1

        let atLimit = try await submit(padding: exact)
        let sent = try #require(atLimit.wire.puts.first)
        #expect(sent.body.count == limit)
        #expect(atLimit.mirror.configSaveError == nil)
        #expect(atLimit.mirror.coreSync?.confirmedRevision == 101)

        let over = try await submit(padding: exact + 1)
        #expect(over.wire.puts.isEmpty, "an oversized body must be refused before it reaches the wire")
        #expect(over.mirror.configSaveError?.contains("\(limit)") == true)
        #expect(over.mirror.config.remotes.isEmpty)   // 乐观修改已回滚
        #expect(over.mirror.coreSync?.confirmedRevision == 100)
    }

    @Test func oversizedSnapshotEventIsRejectedByTheSSEParser() throws {
        let snapshot = CoreConfigSnapshot(config: CoreConfigRedaction.redact(makeSecretConfig()), revision: 9,
                                          activeRouteIDs: [IDs.main: IDs.alpha1])
        let payload = try encoded(snapshot)
        var event = Data("data: ".utf8)
        event.append(payload)
        event.append(Data("\n\n".utf8))

        var fits = CoreSSEParser(maxEventBytes: payload.count + 6)
        let events = try fits.feed(event)
        #expect(events == [payload])
        #expect(try JSONDecoder().decode(CoreConfigSnapshot.self, from: try #require(events.first)) == snapshot)

        var tooSmall = CoreSSEParser(maxEventBytes: payload.count / 2)
        #expect(throws: CoreSSEParser.ParseError.eventTooLarge) { try tooSmall.feed(event) }
    }

    // MARK: 管理端点（含鉴权与状态码映射）

    @Test func managementEndpointServesRedactedSnapshotAndMapsEditErrors() async throws {
        let core = try CoreHarness()
        let auth = CoreAuthFixture()
        let service = try auth.makeService()
        let signer = try auth.makeSigner(service.localCredential)
        let management = CoreManagement(store: core.store, auth: service, shutdown: {})

        func call(_ method: String, _ body: Data = Data(), signed: Bool = true) async throws -> (status: Int, body: Data) {
            var headers: [String: String] = [:]
            if signed {
                let request = try signer.sign(method: method, target: CoreAPI.configPath, body: .bytes(body))
                headers = Dictionary(uniqueKeysWithValues: request.headers.map { ($0.key.lowercased(), $0.value) })
            }
            let response = await management.handle(ManagementRequest(method: method, path: CoreAPI.configPath,
                                                                     headers: headers, body: body))
            switch response {
            case .json(let status, let data), .signedJSON(let status, let data, _):
                return (status, data)
            default:
                Issue.record("unexpected streaming response")
                return (0, Data())
            }
        }

        // 未认证拿不到任何配置。
        let anonymous = try await call("GET", signed: false)
        #expect(anonymous.status == 401)
        #expect(leaks(in: anonymous.body).isEmpty)
        #expect(!String(decoding: anonymous.body, as: UTF8.self).contains("revision"))

        let get = try await call("GET")
        #expect(get.status == 200)
        #expect(leaks(in: get.body).isEmpty)
        let snapshot = try JSONDecoder().decode(CoreConfigSnapshot.self, from: get.body)
        #expect(snapshot == core.store.coreSnapshot())

        let won = try await call("PUT", try encodeEdit(snapshot) { $0.fakes[0].displayName = "Winner" })
        #expect(won.status == 200)
        let winner = try JSONDecoder().decode(CoreConfigSnapshot.self, from: won.body)
        #expect(winner.revision == snapshot.revision + 1)
        #expect(leaks(in: won.body).isEmpty)

        let conflict = try await call("PUT", try encodeEdit(snapshot) { $0.fakes[0].displayName = "Loser" })
        #expect(conflict.status == 409)
        #expect(try JSONDecoder().decode(CoreConfigSnapshot.self, from: conflict.body) == winner)
        #expect(leaks(in: conflict.body).isEmpty)
        #expect(core.store.config.fakes[0].displayName == "Winner")

        let badURL = try await call("PUT", try encodeEdit(winner) {
            $0.remotes[0].apiEndpoints.chat.baseURL = "ftp://user:ECHO-URL-PW@x"
        })
        #expect(badURL.status == 422)
        #expect(leaks(in: badURL.body, Secrets.all + ["ECHO-URL-PW"]).isEmpty)
        #expect(CoreConfigErrorBody.message(from: badURL.body) != nil)

        let malformed = try await call("PUT", Data("{".utf8))
        #expect(malformed.status == 400)
        #expect(core.store.coreRevision == winner.revision)
    }

    // MARK: 已知缺口

    /// 生产传输抛出的 `CoreTransportError` 目前没有遵循 `CoreRequestFailure`
    /// （见 `CoreFrontendBootstrap.swift` 顶部注释：合并时才补这一行扩展）。结果是真实传输下
    /// `CoreConfigSync` 看不到 409 的最新快照 / 422 的错误原因，只能走“通用失败”分支。
    /// 补上 `extension CoreTransportError: CoreRequestFailure {}` 之后这条会因“已知问题未再出现”而提示删除。
    @Test func productionTransportErrorsCarryHTTPStatusToTheSync() {
        let error: Error = CoreTransportError.http(status: 409, body: Data("{}".utf8))
        withKnownIssue("CoreTransportError does not conform to CoreRequestFailure yet") {
            #expect(error is CoreRequestFailure)
        }
    }
}
