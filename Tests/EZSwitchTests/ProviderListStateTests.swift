import Foundation
import Testing
@testable import EZSwitch

/// 供应商列表的显示顺序（按名称）与“已收起”状态的持久化。
@Suite("Provider list ordering and collapsed state")
struct ProviderListStateTests {
    private let chinese = Locale(identifier: "zh_CN")
    private let english = Locale(identifier: "en_US")

    private func sorted(_ names: [String], locale: Locale) -> [String] {
        ProviderOrdering.sortedByName(names, locale: locale) { $0 }
    }

    // MARK: 名称排序

    @Test func latinNamesIgnoreCase() {
        #expect(sorted(["zed", "Anthropic", "openai", "Groq", "Cerebras"], locale: english)
                == ["Anthropic", "Cerebras", "Groq", "openai", "zed"])
    }

    @Test func numbersCompareByValueNotByDigits() {
        #expect(sorted(["Relay 10", "Relay 9", "relay 2"], locale: english)
                == ["relay 2", "Relay 9", "Relay 10"])
        #expect(sorted(["备用中转站 10", "备用中转站 2", "备用中转站 1"], locale: chinese)
                == ["备用中转站 1", "备用中转站 2", "备用中转站 10"])
    }

    @Test func chineseNamesFollowPinyinInChineseLocale() {
        // 阿(a) < 本(ben) < 火(huo) < 智(zhi)
        #expect(sorted(["智谱", "火山引擎", "阿里云百炼", "本地"], locale: chinese)
                == ["阿里云百炼", "本地", "火山引擎", "智谱"])
    }

    @Test func widthAndAccentsAreIgnoredWhenComparing() {
        #expect(ProviderOrdering.compare("ＡＢＣ", "abc", locale: english) == .orderedSame)
        #expect(ProviderOrdering.compare("résumé", "resume", locale: english) == .orderedSame)
        #expect(ProviderOrdering.compare("Alpha", "beta", locale: english) == .orderedAscending)
        #expect(ProviderOrdering.compare("beta", "Alpha", locale: english) == .orderedDescending)
    }

    @Test func equalNamesKeepTheirOriginalRelativeOrder() {
        struct Item { let name: String; let tag: Int }
        let items = [Item(name: "b", tag: 1), Item(name: "A", tag: 2), Item(name: "B", tag: 3),
                     Item(name: "a", tag: 4)]
        let result = ProviderOrdering.sortedByName(items, locale: english) { $0.name }
        #expect(result.map(\.tag) == [2, 4, 1, 3])
    }

    @Test func mixedScriptResultDoesNotDependOnInputOrder() {
        // 中英文谁先谁后跟随系统语言（与访达一致），这里只要求结果稳定、与输入顺序无关。
        let names = ["Zed", "阿里云百炼", "OpenAI", "智谱 GLM", "本地 Ollama", "Anthropic", "火山引擎", "xAI"]
        let reference = sorted(names, locale: chinese)
        #expect(Set(reference) == Set(names))
        #expect(reference.count == names.count)
        for seed in 0..<12 {
            var rotated = names
            rotated.rotate(by: seed)
            #expect(sorted(rotated, locale: chinese) == reference)
            #expect(sorted(rotated.reversed(), locale: chinese) == reference)
        }
    }

    @Test func emptyAndSingleListsAreUnchanged() {
        #expect(sorted([], locale: english).isEmpty)
        #expect(sorted(["Only"], locale: english) == ["Only"])
    }

    // MARK: 收起状态持久化

    private func makeDefaults() throws -> (defaults: UserDefaults, suite: String) {
        let suite = "ezs-collapsed-test-\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }

    @Test func collapsedProvidersRoundTripThroughDefaults() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = CollapsedProviderStorage(defaults: defaults)
        #expect(storage.load().isEmpty)

        storage.save(["OpenAI", "智谱 GLM"])
        #expect(storage.load() == ["OpenAI", "智谱 GLM"])
        // 另一个实例（模拟重启应用）读到同样的名单。
        #expect(CollapsedProviderStorage(defaults: defaults).load() == ["OpenAI", "智谱 GLM"])
    }

    @Test func savingAnEmptySetClearsTheStoredValue() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = CollapsedProviderStorage(defaults: defaults)
        storage.save(["OpenAI"])
        #expect(defaults.object(forKey: CollapsedProviderStorage.defaultsKey) != nil)

        storage.save([])
        #expect(defaults.object(forKey: CollapsedProviderStorage.defaultsKey) == nil)
        #expect(storage.load().isEmpty)
    }

    @Test func storedNamesAreWrittenInAStableOrder() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = CollapsedProviderStorage(defaults: defaults)
        storage.save(["b", "c", "a"])
        #expect(defaults.stringArray(forKey: CollapsedProviderStorage.defaultsKey) == ["a", "b", "c"])
    }

    @Test func malformedStoredValueIsIgnored() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("not an array", forKey: CollapsedProviderStorage.defaultsKey)
        #expect(CollapsedProviderStorage(defaults: defaults).load().isEmpty)
        defaults.set([1, 2, 3], forKey: CollapsedProviderStorage.defaultsKey)
        #expect(CollapsedProviderStorage(defaults: defaults).load().isEmpty)
    }
}

private extension Array {
    /// 循环左移 `count` 位，用来构造不同的输入顺序。
    mutating func rotate(by count: Int) {
        guard !isEmpty else { return }
        let shift = count % self.count
        self = Array(self[shift...] + self[..<shift])
    }
}
