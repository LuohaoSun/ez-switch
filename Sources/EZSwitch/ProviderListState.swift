import Foundation

/// 供应商卡片的显示顺序：按名称，与访达的排序一致。
///
/// - 不区分大小写、全半角与音调；数字按数值比较（“节点 2”排在“节点 10”之前）。
/// - 中文按系统语言的排序规则（中文系统下按拼音）；中英文谁先谁后同样跟随系统，与访达一致。
/// - 名称完全相同时保持配置里的原有相对顺序，结果稳定。
///
/// 只改变显示顺序，不改动配置里保存的供应商顺序。
enum ProviderOrdering {
    static func compare(_ lhs: String, _ rhs: String, locale: Locale = .current) -> ComparisonResult {
        lhs.compare(rhs,
                    options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive, .numeric],
                    range: nil, locale: locale)
    }

    static func sortedByName<Element>(_ items: [Element], locale: Locale = .current,
                                      name: (Element) -> String) -> [Element] {
        items.enumerated()
            .sorted { lhs, rhs in
                switch compare(name(lhs.element), name(rhs.element), locale: locale) {
                case .orderedAscending: return true
                case .orderedDescending: return false
                case .orderedSame: return lhs.offset < rhs.offset
                }
            }
            .map(\.element)
    }
}

/// 已收起的供应商卡片名单，存进 `UserDefaults`：切换页面、重启应用后保持收起/展开状态。
/// 只记“收起”的名字，所以新增的供应商默认展开；名单里残留已删除供应商的名字不影响显示。
struct CollapsedProviderStorage {
    static let defaultsKey = "workspace.collapsedProviders"

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> Set<String> {
        Set(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
    }

    func save(_ names: Set<String>) {
        if names.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else {
            defaults.set(names.sorted(), forKey: Self.defaultsKey)
        }
    }
}
