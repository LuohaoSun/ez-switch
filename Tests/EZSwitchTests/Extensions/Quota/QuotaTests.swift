import Foundation
import Testing
@testable import EZSwitch

@MainActor
struct QuotaTests {
    private func remote(_ url: String, name: String = "test") -> RemoteModel {
        RemoteModel(id: UUID(), name: name, apiKey: "test-key-never-export", model: "test-model",
                    extraHeaders: [:], apiEndpoints: .all(baseURL: url))
    }

    @Test func supportedOriginsOnlyAndOneEntryPerProvider() {
        let go = remote("https://opencode.ai/zen/go/v1/", name: "OpenCode · beam-free")
        let flash = remote("https://opencode.ai/zen/go/v1/", name: "OpenCode · deepseek-v4.1-flash")
        let other = remote("https://opencode.ai/inference/go", name: "OpenCode-163 · beam-free")
        let command = remote("https://api.commandcode.ai/provider/v1", name: "Command · deepseek/deepseek-v4.1-flash")
        let free = remote("https://api.commandcode.ai/provider/v1", name: "Command · recursive/flint-v1.1:free")
        let list = QuotaAccount.accounts(in: AppConfig(remotes: [go, flash, other, command, free]))
        #expect(list.map(\.name) == ["OpenCode", "OpenCode-163", "Command"])
        #expect(list.map(\.id) == [go.id, other.id, command.id])
        #expect(list.map(\.provider) == [.openCode, .openCode, .command])
        for url in ["http://opencode.ai/zen/go", "https://opencode.ai/zen/v1", "https://opencode.ai:444/zen/go",
                    "https://api.commandcode.ai.example.org/provider/v1", "https://example.org@api.commandcode.ai/provider/v1"] {
            #expect(QuotaProvider.identify(remote(url)) == nil)
        }
        var mixed = command
        mixed.apiEndpoints.chat = go.apiEndpoints.chat
        #expect(QuotaProvider.identify(mixed) == nil)
        #expect(BuiltinExtensions.panes.contains { $0.id == "quota" })
    }

    @Test func bigModelCodingWithOptionalResponses() throws {
        let preset = try #require(ProviderPreset.all.first { $0.id == "zhipu-coding" })
        let extra = remote("https://open.bigmodel.cn/api/v1/").apiEndpoints.responses
        var models: [RemoteModel] = []
        for index in 1...5 {
            for model in ["A", "B"] {
                var item = remote("", name: "Coding \(index) · \(model)")
                item.apiEndpoints = preset.endpoints
                if index <= 3 { item.apiEndpoints.responses = extra }
                models.append(item)
            }
        }
        #expect(extra.enabled)
        let accounts = QuotaAccount.accounts(in: AppConfig(remotes: models))
        #expect(accounts.map(\.name) == (1...5).map { "Coding \($0)" })
        var invalid = models[0]
        invalid.apiEndpoints.responses.baseURL = "https://other.example/api/v1"
        #expect(QuotaProvider.identify(invalid) == nil)
        invalid.apiEndpoints.responses = extra
        invalid.apiEndpoints.chat.enabled = false
        invalid.apiEndpoints.messages.enabled = false
        #expect(QuotaProvider.identify(invalid) == nil)
    }

    @Test func legacyGLMToolQuotaIsExcludedFromDisplay() async throws {
        let suite = "QuotaTests-\(UUID())"
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let monitor = QuotaMonitor(defaults: prefs) { _ in
            QuotaResult(summary: QuotaSummary(meters: [QuotaMeter(period: .weekly, percent: 22),
                QuotaMeter(period: .other, percent: 99, label: "工具月额度")]))
        }
        let account = QuotaAccount(id: UUID(), name: "Coding", provider: .bigModel)
        monitor.setAccounts([account], connected: true)
        monitor.enabled = true
        while monitor.refreshing { await Task.yield() }
        #expect(monitor.results[account.id]?.summary?.meters.first?.percent == 22)
        #expect(monitor.results[account.id]?.summary?.meters.map(\.title) == ["1 周"])
        monitor.enabled = false
    }

    @Test func presetRoutingAndAuthorization() async throws {
        let expected: [String: QuotaProvider] = ["opencode-go": .openCode, "commandcode": .command,
            "zhipu-coding": .bigModel, "zai-coding": .zai, "kimi-coding": .kimiCoding, "kimi": .moonshot,
            "deepseek": .deepSeek, "minimax": .miniMaxCN, "minimax-overseas": .miniMaxGlobal, "openrouter": .openRouter]
        for preset in ProviderPreset.all {
            var model = remote("", name: preset.name)
            model.apiEndpoints = preset.endpoints
            #expect(QuotaProvider.identify(model) == expected[preset.id])
            guard let provider = expected[preset.id] else { continue }
            let hosts = Set(preset.endpoints.enabledKinds.compactMap { URL(string: preset.endpoints[$0].baseURL)?.host })
            let header = QuotaAPI.authorization(provider, key: "test")
            #expect(header == (["zhipu-coding", "zai-coding"].contains(preset.id) ? "test" : "Bearer test"))
            do {
                _ = try await QuotaAPI.load(provider) { url in
                    #expect(url.scheme == "https" && hosts.contains(url.host ?? ""))
                    #expect(url.query == nil)
                    throw QuotaError.http(401)
                }
                Issue.record("Unexpected successful response")
            } catch QuotaError.http(401) { }
        }
    }

    @Test func separateAlertThresholdsAndRearmAfterTopUp() throws {
        let suite = "QuotaTests-\(UUID())"
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(true, forKey: "EZSwitch.Quota.balanceNotify")
        prefs.set(true, forKey: "EZSwitch.Quota.notify")
        let monitor = QuotaMonitor(defaults: prefs)
        let account = QuotaAccount(id: UUID(), name: "fixture", provider: .deepSeek)
        #expect(monitor.cnyThreshold == 10 && monitor.usdThreshold == 5)
        let wallets = [QuotaWallet(currency: "USD", available: 5), QuotaWallet(currency: "CNY", available: 6)]
        let summary = QuotaSummary(meters: [], wallets: wallets)
        #expect(monitor.alertLines(account, summary).count == 1)
        #expect(monitor.alertLines(account, summary).isEmpty)
        monitor.cnyThreshold = 3
        monitor.usdThreshold = 10
        #expect(monitor.alertLines(account, summary).count == 1)
        let funded = QuotaSummary(meters: [], wallets: [.init(currency: "USD", available: 25)])
        #expect(monitor.alertLines(account, funded).isEmpty)
        #expect(monitor.alertLines(account, summary).count == 1)
        let meters = [QuotaMeter(period: .monthly, percent: 96, label: "A"), QuotaMeter(period: .monthly, percent: 81, label: "B")]
        #expect(monitor.alertLines(account, QuotaSummary(meters: meters)).count == 2)
        #expect(monitor.alertLines(account, QuotaSummary(meters: meters)).isEmpty)
        #expect(QuotaMonitor(defaults: prefs).usdThreshold == 10)
    }

    @Test func openCodeDocumentedContract() async throws {
        let json = #"{"usage":{"rolling":{"status":"ok","percent":30,"resetsAt":"2026-11-21T15:00:00.000Z"},"weekly":{"status":"rate-limited","percent":100,"resetsAt":"2026-11-23T00:00:00Z"},"monthly":{"status":"ok","percent":50,"resetsAt":"2026-12-01T00:00:00.000Z"}}}"#
        let summary = try await QuotaAPI.load(.openCode) { url in
            #expect(url.absoluteString == "https://opencode.ai/inference/go/v1/usage")
            return Data(json.utf8)
        }
        #expect(summary.meters.map(\.percent) == [30, 100, 50])
        #expect(summary.meters.map(\.period) == [.rolling, .weekly, .monthly])
        #expect(summary.meters.allSatisfy { $0.resetsAt != nil })
        for bad in ["{}", json.replacingOccurrences(of: "100,", with: "101,"), json.replacingOccurrences(of: "2026-", with: "bad-")] {
            #expect(throws: QuotaError.self) { try QuotaAPI.openCode(Data(bad.utf8)) }
        }
    }

    private actor Requests {
        var count = 0
        func record() { count += 1 }
    }

    @Test func oneQueryPerSupplierAndExistingOptOutSurvivesModelChanges() async throws {
        let suite = "QuotaTests-\(UUID())"
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(["Command · old-model"], forKey: "EZSwitch.Quota.excluded")
        let calls = Requests()
        let monitor = QuotaMonitor(defaults: prefs) { _ in
            await calls.record()
            return QuotaResult(summary: QuotaSummary(meters: []), updatedAt: Date())
        }
        let models = ["a", "b", "c"].map { remote("https://api.commandcode.ai/provider/v1", name: "Command · \($0)") }
        let accounts = QuotaAccount.accounts(in: AppConfig(remotes: models))
        let command = try #require(accounts.first)
        monitor.setAccounts(accounts, connected: true)
        monitor.enabled = true
        #expect(!monitor.isSelected(command))
        #expect(await calls.count == 0)
        monitor.select(command, true)
        while monitor.refreshing { await Task.yield() }
        #expect(await calls.count == 1)
        #expect(monitor.results.count == 1)
        monitor.enabled = false
    }

    @Test func onlyCoreUsesKeyAndLimitsRepeatedQueries() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.json")
        let model = remote("https://api.commandcode.ai/provider/v1")
        try JSONEncoder().encode(AppConfig(remotes: [model])).write(to: url)
        let store = ConfigStore(configURL: url)
        let calls = Requests()
        let service = QuotaService { provider, key, policy in
            #expect(key == model.apiKey && provider == .command)
            await calls.record()
            return QuotaSummary(meters: [QuotaMeter(period: .weekly, percent: 38)])
        }
        for _ in 0..<2 {
            let data = try await service.reply(body: JSONEncoder().encode(model.id), store: store)
            #expect(!String(decoding: data, as: UTF8.self).contains(model.apiKey))
            let result = try JSONDecoder().decode(QuotaResult.self, from: data)
            #expect(result.summary?.meters.first?.percent == 38)
        }
        let unknown = await service.lookup(UUID(), store: store)
        #expect(unknown.error != nil)
        #expect(await calls.count == 1)
    }

    @Test func staticQuotaMenuIcon() {
        let icon = QuotaExtension.menuIcon
        #expect(icon.isTemplate)
        #expect(icon.size == CGSize(width: 20, height: 16))
    }

    @Test func preferencesSelectionAndCancellation() async throws {
        let name = "QuotaTests-\(UUID())"
        let prefs = try #require(UserDefaults(suiteName: name))
        defer { prefs.removePersistentDomain(forName: name) }
        let a = QuotaAccount(id: UUID(), name: "A", provider: .command)
        let b = QuotaAccount(id: UUID(), name: "B", provider: .openCode)
        let monitor = QuotaMonitor(defaults: prefs) { id in
            QuotaResult(summary: QuotaSummary(meters: [QuotaMeter(period: .weekly, percent: id == a.id ? 98 : 30)]), updatedAt: Date())
        }
        monitor.setAccounts([a,b], connected: true)
        #expect(!monitor.enabled && monitor.results.isEmpty && monitor.interval == 5)
        monitor.enabled = true
        while monitor.refreshing { await Task.yield() }
        #expect(monitor.results[a.id]?.summary?.meters.first?.percent == 98)
        monitor.select(a, false)
        while monitor.refreshing { await Task.yield() }
        #expect(monitor.results[a.id] == nil)
        #expect(monitor.results[b.id]?.summary?.meters.first?.percent == 30)
        monitor.refresh()
        monitor.enabled = false
        await Task.yield()
        #expect(monitor.results.isEmpty)
        #expect(!QuotaMonitor(defaults: prefs).isSelected(a))
        #expect([79,80,94,95,100].map { QuotaMonitor.threshold(Double($0)) } == [0,80,80,95,95])
    }

    @Test func signedLoopbackOnlyAcceptsAccountIDs() async throws {
        let core = try CoreMgmtHarness()
        defer { core.tearDown() }
        let transport = CoreTransport(port: core.port, credential: core.localCredential, serverID: core.auth.serverID)
        let path = "/api/v1/subscription-usage"
        let data = try await transport.request(path, method: "POST", body: JSONEncoder().encode(UUID()))
        let result = try JSONDecoder().decode(QuotaResult.self, from: data)
        #expect(result.error == QuotaError.unavailable.message)
        #expect(result.summary == nil)
        do {
            _ = try await transport.request(path, method: "POST", body: Data(#"{"url":"https://example.org"}"#.utf8))
            Issue.record("Expected a malformed body to be rejected")
        } catch let error as CoreTransportError { #expect(error.statusCode == 400) }
    }

    @Test func oldCoreGivesActionableMessage() async throws {
        let name = "QuotaTests-\(UUID())"
        let prefs = try #require(UserDefaults(suiteName: name))
        defer { prefs.removePersistentDomain(forName: name) }
        let monitor = QuotaMonitor(defaults: prefs) { _ in throw CoreTransportError.http(status: 404, body: Data()) }
        monitor.setAccounts([QuotaAccount(id: UUID(), name: "demo", provider: .openCode)], connected: true)
        monitor.enabled = true
        while monitor.refreshing { await Task.yield() }
        #expect(monitor.message?.contains("2.0.16") == true)
        #expect(monitor.results.isEmpty)
        monitor.enabled = false
    }
}
