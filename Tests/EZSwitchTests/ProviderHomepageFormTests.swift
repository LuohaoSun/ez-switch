import Foundation
import Testing
@testable import EZSwitch

/// 供应商表单里的“主页”字段：输入判定、保存语义、预设预填，以及新增 / 编辑的落盘。
/// 网址规范化本身由 `ProviderHomepage.normalized` 负责；这里只断言表单如何使用它。
@MainActor
@Suite("Provider homepage form")
struct ProviderHomepageFormTests {

    // MARK: 输入判定

    @Test
    func blankInputIsEmpty() {
        #expect(ProviderHomepageInput("") == .empty)
        #expect(ProviderHomepageInput("  \t\n") == .empty)
        #expect(ProviderHomepageInput("").url == nil)
        #expect(ProviderHomepageInput("   ").errorMessage == nil)
    }

    @Test
    func validInputCarriesNormalizedURL() throws {
        let expected = try #require(ProviderHomepage.normalized("example.com"))
        let input = ProviderHomepageInput("  example.com  ")

        #expect(input == .valid(expected))
        #expect(input.errorMessage == nil)
        #expect(input.url?.absoluteString == expected)
        #expect(["http", "https"].contains(input.url?.scheme?.lowercased() ?? ""))
    }

    @Test
    func unusableInputIsInvalidAndNotOpenable() {
        for raw in ["https://", "http://", "exa mple.com"] {
            let input = ProviderHomepageInput(raw)
            #expect(input == .invalid, "\(raw) 应判为非法")
            #expect(input.isInvalid)
            #expect(input.errorMessage == ProviderHomepageInput.invalidMessage)
            #expect(input.url == nil)
        }
    }

    // MARK: 说明文案

    @Test
    func noteExplainsAutoCompletionAndRemoval() throws {
        let expected = try #require(ProviderHomepage.normalized("example.com"))
        let completing = ProviderHomepageInput("example.com")
        #expect(completing.note(raw: "example.com") == "将保存为 \(expected)")
        // 已是规范网址：不重复说明。
        #expect(ProviderHomepageInput(expected).note(raw: expected) == nil)

        // 清空已有主页 → 提示将移除；本来就没有则不提示。
        let cleared = ProviderHomepageInput("")
        #expect(cleared.note(raw: "", original: expected)?.contains("移除") == true)
        #expect(cleared.note(raw: "", original: "") == nil)

        // 与已保存值一致：无需说明；非法输入的错误走 errorMessage，不在说明里重复。
        #expect(completing.note(raw: "example.com", original: "example.com") == nil)
        #expect(ProviderHomepageInput("https://").note(raw: "https://") == nil)
    }

    // MARK: 保存语义：nil 保留 / 空串清空 / 规范网址

    @Test
    func untouchedHomepageIsPreserved() {
        #expect(ProviderHomepageInput.submission(raw: "https://a.example", original: "https://a.example") == nil)
        // 仅首尾空白不同也算未改动。
        #expect(ProviderHomepageInput.submission(raw: " https://a.example ", original: "https://a.example") == nil)
        #expect(ProviderHomepageInput.submission(raw: "", original: "") == nil)
        #expect(ProviderHomepageInput.submission(raw: "  ", original: "") == nil)
    }

    @Test
    func clearingHomepageSubmitsEmptyString() {
        #expect(ProviderHomepageInput.submission(raw: "", original: "https://a.example") == "")
        #expect(ProviderHomepageInput.submission(raw: "   ", original: "https://a.example") == "")
    }

    @Test
    func editedHomepageSubmitsNormalizedURL() throws {
        let expected = try #require(ProviderHomepage.normalized("b.example"))
        #expect(ProviderHomepageInput.submission(raw: "b.example", original: "https://a.example") == expected)
        // 新增：original 为空，填写即写入。
        #expect(ProviderHomepageInput.submission(raw: "b.example") == expected)
    }

    @Test
    func invalidHomepageIsNeverSubmitted() {
        #expect(ProviderHomepageInput.submission(raw: "https://", original: "") == nil)
        #expect(ProviderHomepageInput.submission(raw: "exa mple.com", original: "https://a.example") == nil)
    }

    // MARK: 预设预填

    @Test
    func commonPresetsCarryUsableHomepage() throws {
        for id in ["openai", "anthropic", "gemini", "deepseek", "kimi", "openrouter", "siliconflow", "bailian"] {
            let preset = try #require(ProviderPreset.all.first { $0.id == id }, "缺少预设 \(id)")
            let homepage = try #require(preset.homepage, "\(id) 应带主页")
            #expect(homepage.hasPrefix("https://"), "\(id): \(homepage)")
            #expect(ProviderHomepageInput(homepage).url != nil, "\(id): \(homepage) 应是可打开的网址")
        }
    }

    @Test
    func everyPresetHomepageIsValidWhenPresent() {
        for preset in ProviderPreset.all {
            guard let homepage = preset.homepage else { continue }
            #expect(homepage.hasPrefix("https://"), "\(preset.id): \(homepage)")
            #expect(ProviderHomepageInput(homepage).url != nil, "\(preset.id): \(homepage)")
            // 主页是官网，不是接口地址。
            let baseURLs = EndpointKind.allCases.map { preset.endpoints[$0].baseURL }
            #expect(!baseURLs.contains(homepage), "\(preset.id) 主页不应等于接口 Base URL")
        }
    }

    @Test
    func presetDraftPrefillsHomepage() throws {
        let openAI = try #require(ProviderPreset.all.first { $0.id == "openai" })
        let draft = RemoteEditDraft(source: nil, preset: openAI, existingProviders: [])
        #expect(draft.homepage == openAI.homepage)
        #expect(!draft.homepage.isEmpty)
        // 预填不算用户编辑，也不影响名称 / Key 的既有预填规则。
        #expect(draft.homepageTouched == false)
        #expect(draft.apiKey.isEmpty)
    }

    @Test
    func presetWithoutHomepageAndCustomDraftStartEmpty() {
        let bare = ProviderPreset(id: "bare", name: "Bare", iconName: "bare",
                                  endpoints: .all(baseURL: "https://example.com/v1"), extraHeaders: [:])
        #expect(RemoteEditDraft(source: nil, preset: bare, existingProviders: []).homepage.isEmpty)
        #expect(RemoteEditDraft(source: nil, existingProviders: []).homepage.isEmpty)
    }

    // MARK: 编辑表单草稿

    @Test
    func providerDraftLoadsSavedHomepage() {
        var one = remote("Alpha", "one")
        one.homepage = "https://alpha.example"
        let two = remote("Alpha", "two", homepage: "https://alpha.example")
        let draft = ProviderDraft(group: RemoteGroup(provider: "Alpha", remotes: [one, two]))

        #expect(draft.homepage == "https://alpha.example")
        #expect(draft.originalHomepage == "https://alpha.example")
    }

    @Test
    func providerDraftWithoutHomepageStartsEmpty() {
        let draft = ProviderDraft(group: RemoteGroup(provider: "Alpha", remotes: [remote("Alpha", "one")]))
        #expect(draft.homepage.isEmpty)
        #expect(draft.originalHomepage.isEmpty)
    }

    // MARK: 新增供应商：零 / 单 / 多模型均保留主页

    @Test
    func addProviderKeepsHomepageForZeroOneAndManyModels() throws {
        let expected = try #require(ProviderHomepage.normalized("example.com"))
        let (store, url, cleanup) = try makeStore()
        defer { cleanup() }

        for (name, models) in [("Shell", [String]()), ("Single", ["m1"]), ("Many", ["m1", "m2", "m3"])] {
            let error = ProviderHomepageCommit.addProvider(
                store: store, name: name, modelIDs: models, apiKey: "k", extraHeaders: [:],
                apiEndpoints: .all(baseURL: "https://example.com/v1"), homepage: "example.com")
            #expect(error == nil, "\(name): \(error ?? "")")
        }

        for name in ["Shell", "Single", "Many"] {
            let members = store.config.remotes.filter { splitProviderModel($0.name).provider == name }
            #expect(!members.isEmpty)
            #expect(members.allSatisfy { $0.homepage == expected }, "\(name) 全部模型应带主页")
        }
        #expect(store.config.remotes.filter { splitProviderModel($0.name).provider == "Many" }.count == 3)

        // 已落盘。
        let persisted = try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: url))
        #expect(persisted.remotes.count == store.config.remotes.count)
        #expect(persisted.remotes.allSatisfy { $0.homepage == expected })
    }

    @Test
    func addProviderWithoutHomepageLeavesItUnset() throws {
        let (store, _, cleanup) = try makeStore()
        defer { cleanup() }

        for raw in ["", "   "] {
            let name = "Blank\(raw.count)"
            let error = ProviderHomepageCommit.addProvider(
                store: store, name: name, modelIDs: ["m1", "m2"], apiKey: "", extraHeaders: [:],
                apiEndpoints: .all(baseURL: "https://example.com/v1"), homepage: raw)
            #expect(error == nil)
        }
        #expect(store.config.remotes.count == 4)
        #expect(store.config.remotes.allSatisfy { $0.homepage == nil })
    }

    @Test
    func addProviderFailureReportsErrorWithoutWritingAnything() throws {
        let (store, _, cleanup) = try makeStore()
        defer { cleanup() }

        let error = ProviderHomepageCommit.addProvider(
            store: store, name: "  ", modelIDs: ["m1"], apiKey: "", extraHeaders: [:],
            apiEndpoints: .all(baseURL: "https://example.com/v1"), homepage: "example.com")
        #expect(error != nil)
        #expect(store.config.remotes.isEmpty)
    }

    // MARK: 编辑供应商：保留 / 修改 / 清空

    @Test
    func editSubmissionPreservesChangesAndClearsHomepage() throws {
        let existing = [remote("Alpha", "one", homepage: "https://alpha.example"),
                        remote("Alpha", "two", homepage: "https://alpha.example")]
        let (store, _, cleanup) = try makeStore(remotes: existing)
        defer { cleanup() }
        let original = "https://alpha.example"

        func save(_ raw: String) -> String? {
            store.updateProvider("Alpha", name: "Alpha", apiEndpoints: nil, apiKey: nil, extraHeaders: nil,
                                 homepage: ProviderHomepageInput.submission(raw: raw, original: original))
        }
        func homepages() -> [String?] {
            store.config.remotes.map(\.homepage)
        }

        // 未改动 → nil → 保留。
        #expect(save(original) == nil)
        #expect(homepages() == [original, original])

        // 改成新网址 → 全部模型同步。
        let updated = try #require(ProviderHomepage.normalized("beta.example"))
        #expect(save("beta.example") == nil)
        #expect(homepages() == [updated, updated])

        // 清空 → 空串 → 全部删除。
        #expect(save("") == nil)
        #expect(homepages() == [nil, nil])
    }

    // MARK: 辅助

    private func makeStore(remotes: [RemoteModel] = []) throws -> (ConfigStore, URL, () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EZSwitchHomepageTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("config.json")
        try JSONEncoder().encode(AppConfig(port: 8788, remotes: remotes, fakes: [])).write(to: url)
        let store = ConfigStore(configURL: url)
        return (store, url, { try? FileManager.default.removeItem(at: directory) })
    }

    private func remote(_ provider: String, _ model: String, homepage: String? = nil) -> RemoteModel {
        var remote = RemoteModel(id: UUID(), name: "\(provider) · \(model)", apiKey: "key", model: model,
                                 extraHeaders: [:], apiEndpoints: .all(baseURL: "https://example.com/v1"))
        remote.homepage = homepage
        return remote
    }
}
