import Foundation
import Testing
@testable import EZSwitch

// 凭据地址绑定：核心只在地址 / 供应商归属不变时，才把前端回传的占位符还原成真实密钥。
// 全部使用内存 fixture（假域名 *.test、假密钥），不读用户配置、不访问网络。

private let alphaURL = "https://api.alpha.test/v1"
private let betaURL = "https://api.beta.test/v1"
private let realKey = "sk-alpha-REAL"

private func remote(_ provider: String, _ model: String, key: String = realKey,
                    baseURL: String = alphaURL, headers: [String: String] = [:],
                    id: UUID = UUID()) -> RemoteModel {
    RemoteModel(id: id, name: "\(provider) · \(model)", apiKey: key, model: model,
                extraHeaders: headers, apiEndpoints: .all(baseURL: baseURL))
}

private func config(_ remotes: [RemoteModel],
                    extensions: ExtensionSettings = ExtensionSettings()) -> AppConfig {
    var config = AppConfig(port: 8788, remotes: remotes, fakes: [])
    config.extensions = extensions
    return config
}

/// 模拟前端：拿到脱敏快照，改一改再回传。
private func edited(_ current: AppConfig, _ mutate: (inout AppConfig) -> Void) -> AppConfig {
    var copy = CoreConfigRedaction.redact(current)
    mutate(&copy)
    return copy
}

/// 还原被拒时返回面向用户的错误正文；还原成功返回 nil；出现其它错误类型会让断言失败。
private func refusal(_ incoming: AppConfig, from current: AppConfig) -> String? {
    do {
        _ = try CoreConfigRedaction.restore(incoming, from: current)
        return nil
    } catch let error as CoreConfigError {
        guard case .unresolvedPlaceholder = error else { return "unexpected: \(error)" }
        return error.errorDescription
    } catch {
        return "unexpected: \(error)"
    }
}

private func restored(_ incoming: AppConfig, from current: AppConfig) throws -> AppConfig {
    try CoreConfigRedaction.restore(incoming, from: current)
}

private func bridgeSettings(_ value: ExtensionJSONValue) -> ExtensionSettings {
    var settings = ExtensionSettings()
    settings.setExtensionValue(value, for: "bridge")
    return settings
}

@Suite("Credential address binding — remotes")
struct CoreCredentialBindingRemoteTests {
    @Test func unchangedEditRestoresEveryCredential() throws {
        let current = config([remote("Alpha", "m1", headers: ["X-Org": "org-REAL"])])
        #expect(try restored(CoreConfigRedaction.redact(current), from: current) == current)
    }

    @Test func changingBaseURLHostRefusesPlaceholderKeyWithClearMessage() {
        let current = config([remote("Alpha", "m1")])
        let incoming = edited(current) { $0.remotes[0].apiEndpoints = .all(baseURL: "https://evil.test/v1") }
        let message = refusal(incoming, from: current)
        #expect(message?.contains("API Key") == true)
        #expect(message?.contains("https://api.alpha.test") == true)
        #expect(message?.contains("https://evil.test") == true)
        #expect(message?.contains("重新输入") == true)
        #expect(message?.contains(realKey) == false)
    }

    @Test(arguments: [
        "http://api.alpha.test/v1",                    // scheme 降级
        "https://api.alpha.test:8443/v1",              // 端口
        "https://api.alpha.test.evil.test/v1",         // 前缀欺骗
        "https://api.alpha.test@evil.test/v1",         // userinfo 伪装
        "https://evil.test\\@api.alpha.test/v1",       // 反斜杠解析差异
        "https://api.alpha.test@api.alpha.test@evil.test/v1",
    ])
    func lookalikeAddressesAreAllRefused(_ target: String) {
        let current = config([remote("Alpha", "m1")])
        let incoming = edited(current) { $0.remotes[0].apiEndpoints = .all(baseURL: target) }
        #expect(refusal(incoming, from: current)?.contains("重新输入") == true)
    }

    @Test(arguments: [
        "https://API.Alpha.test/v1/",       // 大小写 + 尾斜杠
        "https://api.alpha.test:443/openai", // 默认端口 + 路径
        "https://api.alpha.test/v2",
    ])
    func sameOriginAdjustmentsKeepTheKey(_ target: String) throws {
        let current = config([remote("Alpha", "m1")])
        let incoming = edited(current) { $0.remotes[0].apiEndpoints = .all(baseURL: target) }
        #expect(try restored(incoming, from: current).remotes[0].apiKey == realKey)
    }

    @Test func reenteredKeyAtNewAddressIsAcceptedButHeadersStayBound() throws {
        let current = config([remote("Alpha", "m1", headers: ["X-Org": "org-REAL"])])
        // 只重填 Key：请求头占位符仍绑定原地址，必须点名拒绝。
        let keyOnly = edited(current) {
            $0.remotes[0].apiEndpoints = .all(baseURL: "https://evil.test/v1")
            $0.remotes[0].apiKey = "sk-new"
        }
        let message = refusal(keyOnly, from: current)
        #expect(message?.contains("请求头 X-Org") == true)
        #expect(message?.contains("重新输入") == true)
        // Key 与请求头都重填：放行，且不夹带旧值。
        let both = edited(current) {
            $0.remotes[0].apiEndpoints = .all(baseURL: "https://evil.test/v1")
            $0.remotes[0].apiKey = "sk-new"
            $0.remotes[0].extraHeaders = ["X-Org": "org-new"]
        }
        let result = try restored(both, from: current).remotes[0]
        #expect(result.apiKey == "sk-new")
        #expect(result.extraHeaders == ["X-Org": "org-new"])
    }

    @Test func enablingAnEndpointAtANewOriginIsRefusedButShrinkingIsNot() throws {
        var chatOnly = remote("Alpha", "m1")
        chatOnly.apiEndpoints = .enabled([.chat], baseURL: alphaURL)
        let current = config([chatOnly])

        let widened = edited(current) {
            $0.remotes[0].apiEndpoints = .enabled([.chat, .messages], baseURL: alphaURL)
            $0.remotes[0].apiEndpoints.messages.baseURL = betaURL
        }
        #expect(refusal(widened, from: current)?.contains("https://api.beta.test") == true)

        let sameOrigin = edited(current) {
            $0.remotes[0].apiEndpoints = .enabled([.chat, .responses], baseURL: alphaURL)
        }
        #expect(try restored(sameOrigin, from: current).remotes[0].apiKey == realKey)

        let full = config([remote("Alpha", "m1")])
        let shrunk = edited(full) { $0.remotes[0].apiEndpoints = .enabled([.chat], baseURL: alphaURL) }
        #expect(try restored(shrunk, from: full).remotes[0].apiKey == realKey)
    }

    @Test func secretsInsideBaseURLAreBoundToTheirOwnOrigin() throws {
        let secretURL = "https://user:pw@api.alpha.test/v1?api_key=SECRET1"
        let current = config([remote("Alpha", "m1", key: "", baseURL: secretURL)])

        let moved = edited(current) {
            $0.remotes[0].apiEndpoints = .all(baseURL: "https://__redacted__@evil.test/v1?api_key=__redacted__")
        }
        let message = refusal(moved, from: current)
        #expect(message?.contains("Base URL") == true)
        #expect(message?.contains("重新输入") == true)
        #expect(message?.contains("pw") == false && message?.contains("SECRET1") == false)

        let samePlace = edited(current) {
            $0.remotes[0].apiEndpoints = .all(baseURL: "https://__redacted__@api.alpha.test/v2?api_key=__redacted__")
        }
        #expect(try restored(samePlace, from: current).remotes[0].apiEndpoints.chat.baseURL
                == "https://user:pw@api.alpha.test/v2?api_key=SECRET1")
    }
}

@Suite("Credential address binding — provider membership")
struct CoreCredentialBindingProviderTests {
    private func addModel(to incoming: inout AppConfig, like index: Int = 0,
                          provider: String, model: String) -> Int {
        var added = incoming.remotes[index]
        added.id = UUID()
        added.name = "\(provider) · \(model)"
        added.model = model
        incoming.remotes.append(added)
        return incoming.remotes.count - 1
    }

    @Test func newModelInSameProviderStillInheritsCredentials() throws {
        let current = config([remote("Alpha", "m1", headers: ["X-Org": "org-REAL"])])
        var incoming = CoreConfigRedaction.redact(current)
        let index = addModel(to: &incoming, provider: "Alpha", model: "m2")
        let result = try restored(incoming, from: current).remotes[index]
        #expect(result.apiKey == realKey)
        #expect(result.extraHeaders == ["X-Org": "org-REAL"])
        #expect(result.apiEndpoints == current.remotes[0].apiEndpoints)
    }

    @Test func newModelPicksTheSiblingWhoseAddressMatches() throws {
        let other = "https://api.alpha2.test/v1"
        let current = config([remote("Alpha", "m1"),
                              remote("Alpha", "m2", key: "sk-alpha2-REAL", baseURL: other)])
        var incoming = CoreConfigRedaction.redact(current)
        let index = addModel(to: &incoming, like: 1, provider: "Alpha", model: "m3")
        #expect(try restored(incoming, from: current).remotes[index].apiKey == "sk-alpha2-REAL")
    }

    @Test func newModelAtANewAddressOrInAnUnknownProviderIsRefused() {
        let current = config([remote("Alpha", "m1")])
        var redirected = CoreConfigRedaction.redact(current)
        let index = addModel(to: &redirected, provider: "Alpha", model: "m2")
        redirected.remotes[index].apiEndpoints = .all(baseURL: "https://evil.test/v1")
        #expect(refusal(redirected, from: current)?.contains("重新输入") == true)

        var stranger = CoreConfigRedaction.redact(current)
        _ = addModel(to: &stranger, provider: "Beta", model: "m2")
        #expect(refusal(stranger, from: current)?.contains("重新输入") == true)
    }

    @Test func movingAnExistingModelIntoAnotherExistingProviderIsRefused() {
        let current = config([remote("Alpha", "m1"),
                              remote("Beta", "m2", key: "sk-beta-REAL")])   // 同一地址，不同账号
        let incoming = edited(current) { $0.remotes[0].name = "Beta · m1" }
        let message = refusal(incoming, from: current)
        #expect(message?.contains("跨供应商") == true)
        #expect(message?.contains("重新输入") == true)
    }

    @Test func renamingAWholeProviderToAFreshNameKeepsCredentials() throws {
        let current = config([remote("Alpha", "m1")])
        var incoming = CoreConfigRedaction.redact(current)
        incoming.remotes[0].name = "Gamma · m1"
        let index = addModel(to: &incoming, provider: "Gamma", model: "m2")
        let result = try restored(incoming, from: current)
        #expect(result.remotes[0].apiKey == realKey)
        #expect(result.remotes[index].apiKey == realKey)
    }

    @Test func movedMemberCannotCarryItsOldProvidersKeyToNewModels() throws {
        let current = config([remote("Alpha", "m1"),
                              remote("Beta", "m2", key: "sk-beta-REAL")])
        var incoming = CoreConfigRedaction.redact(current)
        incoming.remotes[0].name = "Beta · m1"
        incoming.remotes[0].apiKey = "typed-by-user"        // 自己填了新值：不涉及还原
        let index = addModel(to: &incoming, like: 1, provider: "Beta", model: "m3")
        let result = try restored(incoming, from: current)
        #expect(result.remotes[0].apiKey == "typed-by-user")
        #expect(result.remotes[index].apiKey == "sk-beta-REAL")   // 来自 Beta 自己的成员，不是 Alpha 的 Key
    }
}

@Suite("Credential address binding — extensions")
struct CoreCredentialBindingExtensionTests {
    @Test func proxyAddressNamesAreRecognised() {
        for name in ["proxyUrl", "base_url", "serverHost", "port", "address", "baseURL"] {
            #expect(CoreCredentialBinding.isAddressName(name), "\(name)")
        }
        for name in ["enabledEndpoints", "export", "providerNames", "token", "timeout"] {
            #expect(!CoreCredentialBinding.isAddressName(name), "\(name)")
        }
    }

    @Test func urlUserinfoInExtensionsIsBoundToItsOrigin() throws {
        let current = config([], extensions: bridgeSettings(
            .object(["address": .string("http://user:pw@proxy1.test:3128")])))
        func incoming(_ address: String) -> AppConfig {
            edited(current) { $0.extensions = bridgeSettings(.object(["address": .string(address)])) }
        }
        let message = refusal(incoming("http://__redacted__@proxy2.test:3128"), from: current)
        #expect(message?.contains("extensions.bridge.address") == true)
        #expect(message?.contains("重新输入") == true)
        #expect(message?.contains("pw") == false)

        let kept = try restored(incoming("http://__redacted__@proxy1.test:3128/pac"), from: current)
        #expect(kept.extensions.extensionValue(for: "bridge")
                == .object(["address": .string("http://user:pw@proxy1.test:3128/pac")]))
    }

    private var proxyNode: ExtensionJSONValue {
        .object(["url": .string("http://proxy1.test:3128"), "timeout": .int(30),
                 "password": .string("hunter2"),
                 "auth": .object(["token": .string("tok-REAL")])])
    }

    @Test func secretFieldsAreBoundToSiblingAndAncestorAddresses() throws {
        let current = config([], extensions: bridgeSettings(proxyNode))
        func incoming(_ mutate: (inout [String: ExtensionJSONValue]) -> Void) -> AppConfig {
            edited(current) { cfg in
                var node = cfg.extensions.extensionValue(for: "bridge")?.objectValue ?? [:]
                mutate(&node)
                cfg.extensions = bridgeSettings(.object(node))
            }
        }
        // 未改地址（只改无关字段）：照常还原，包括嵌套对象里的 secret。
        let unrelated = try restored(incoming { $0["timeout"] = .int(60) }, from: current)
        #expect(unrelated.extensions.extensionValue(for: "bridge")?.objectValue?["password"]
                == .string("hunter2"))
        #expect(unrelated.extensions.extensionValue(for: "bridge")?.objectValue?["auth"]?.objectValue?["token"]
                == .string("tok-REAL"))
        // 改了代理地址：同对象和下级对象里的占位符全部拒绝，并点名字段。
        let message = refusal(incoming { $0["url"] = .string("http://proxy2.test:3128") }, from: current)
        #expect(message?.contains("地址字段") == true && message?.contains("url") == true)
        #expect(message?.contains("重新输入") == true)
        // 地址与密钥一并重填：放行。
        let reentered = try restored(incoming {
            $0["url"] = .string("http://proxy2.test:3128")
            $0["password"] = .string("new-pass")
            $0["auth"] = .object(["token": .string("new-token")])
        }, from: current)
        #expect(reentered.extensions.extensionValue(for: "bridge")?.objectValue?["password"]
                == .string("new-pass"))
    }

    @Test func changingAPortAlsoUnbindsSecrets() {
        let current = config([], extensions: bridgeSettings(
            .object(["host": .string("p1.test"), "port": .int(3128), "password": .string("hunter2")])))
        let incoming = edited(current) {
            $0.extensions = bridgeSettings(
                .object(["host": .string("p1.test"), "port": .int(9999), "password": .string("<redacted>")]))
        }
        #expect(refusal(incoming, from: current)?.contains("port") == true)
    }
}

@MainActor
@Suite("Credential address binding — core edit planning")
struct CoreCredentialBindingPlannerTests {
    private func plan(_ incoming: AppConfig, current: AppConfig) throws -> CoreConfigEditPlan {
        try CoreConfigPlanner.plan(CoreConfigEdit(baseRevision: 0, config: incoming),
                                   current: current, registry: .builtIn)
    }

    @Test func addingASameProviderModelPlansAndKeepsTheRealKey() throws {
        let current = config([remote("Alpha", "m1", headers: ["X-Org": "org-REAL"])])
        var incoming = CoreConfigRedaction.redact(current)
        var added = incoming.remotes[0]
        added.id = UUID()
        added.name = "Alpha · m2"
        added.model = "m2"
        incoming.remotes.append(added)
        let candidate = try plan(incoming, current: current).candidate
        #expect(candidate.remotes.count == 2)
        #expect(candidate.remotes.allSatisfy { $0.apiKey == realKey && $0.extraHeaders == ["X-Org": "org-REAL"] })
        #expect(candidate.remotes.allSatisfy { !CoreConfigRedaction.containsPlaceholder($0) })
    }

    @Test func redirectingBaseURLFailsThePlanWithReenterMessage() {
        let current = config([remote("Alpha", "m1")])
        let incoming = edited(current) { $0.remotes[0].apiEndpoints = .all(baseURL: "https://evil.test/v1") }
        do {
            _ = try plan(incoming, current: current)
            Issue.record("地址变更后沿用占位符应被拒绝")
        } catch let error as CoreConfigError {
            #expect(error.httpStatus == 422)
            #expect(error.errorDescription?.contains("重新输入") == true)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func residualPlaceholderFragmentsAreRejected() throws {
        let current = config([remote("Alpha", "m1")])
        let keyFragment = edited(current) { $0.remotes[0].apiKey = "Bearer <redacted>" }
        let headerFragment = edited(current) { $0.remotes[0].extraHeaders = ["X-Org": "x-<redacted>"] }
        for incoming in [keyFragment, headerFragment] {
            do {
                _ = try plan(incoming, current: current)
                Issue.record("残留占位符片段应被拒绝")
            } catch let error as CoreConfigError {
                guard case .invalid(let reason) = error else {
                    Issue.record("unexpected error: \(error)")
                    continue
                }
                #expect(reason.contains("占位符"))
            } catch {
                Issue.record("unexpected error: \(error)")
            }
        }
        // 用户完整重填则正常通过。
        let typed = edited(current) { $0.remotes[0].apiKey = "sk-typed" }
        #expect(try plan(typed, current: current).candidate.remotes[0].apiKey == "sk-typed")
    }
}
