import Foundation

enum ProviderFilter: String, CaseIterable {
    case all = "全部"
    case favorites = "收藏"
    case active = "使用中"
    case incomplete = "待配置"
}

/// 双栏共享的展示分区。只有创建了自定义组时才显示「未分组」。
struct WorkspaceSection<Member>: Identifiable {
    let group: OrganizationGroup?
    var items: [Member]
    var id: String? { group?.id }
    var collapseKey: String { group.map { "group:\($0.id)" } ?? "ungrouped" }

    static func partition(_ items: [Member], groups: [OrganizationGroup],
                          membership: (Member) -> String?) -> [Self] {
        guard !groups.isEmpty else { return [Self(group: nil, items: items)] }
        let valid = Set(groups.map(\.id))
        let buckets = Dictionary(grouping: items) { item in
            membership(item).flatMap { valid.contains($0) ? $0 : nil }
        }
        return groups.map { Self(group: $0, items: buckets[$0.id] ?? []) }
            + [Self(group: nil, items: buckets[nil] ?? [])]
    }
}

/// 筛选仅生成展示副本，不碰原始模型、路由顺序或候选列表。
struct ProviderBrowser {
    var query = ""
    var filter: ProviderFilter = .all
    var favorites = Set<String>()
    var active = Set<UUID>()

    static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func matches(_ remote: RemoteModel, _ query: String) -> Bool {
        remote.name.localizedStandardContains(query) || remote.model.localizedStandardContains(query)
            || remote.endpointSummary.localizedStandardContains(query)
            || remote.endpointBaseURLs.contains { $0.localizedStandardContains(query) }
    }

    func providers(_ providers: [RemoteGroup], groups: [OrganizationGroup],
                   membership: (String) -> String?, incomplete: (RemoteGroup) -> Bool) -> [WorkspaceSection<RemoteGroup>] {
        let query = Self.normalized(query)
        let filtered = providers.filter { provider in
            switch filter {
            case .all: return true
            case .favorites: return favorites.contains(provider.provider)
            case .active: return provider.remotes.contains { active.contains($0.id) }
            case .incomplete: return incomplete(provider)
            }
        }
        let sections = WorkspaceSection.partition(ProviderOrdering.sortedByName(filtered, name: \.provider),
                                                  groups: groups) { membership($0.provider) }
        return sections.compactMap { section in
            let matchesGroup = !groups.isEmpty && !query.isEmpty
                && (section.group?.name ?? "未分组").localizedStandardContains(query)
            let items = section.items.compactMap { provider -> RemoteGroup? in
                if query.isEmpty || matchesGroup || provider.provider.localizedStandardContains(query) { return provider }
                let matching = provider.remotes.filter { Self.matches($0, query) }
                return matching.isEmpty ? nil : RemoteGroup(provider: provider.provider, remotes: matching)
            }
            if items.isEmpty && (filter != .all || (!query.isEmpty && !matchesGroup)) { return nil }
            return WorkspaceSection(group: section.group, items: items)
        }
    }

    static func routes(_ routes: [FakeModel], groups: [OrganizationGroup], query: String,
                       models: [UUID: RemoteModel], membership: (String) -> String?) -> [WorkspaceSection<FakeModel>] {
        let sections = WorkspaceSection.partition(routes, groups: groups) { membership($0.id.uuidString) }
        let query = normalized(query)
        guard !query.isEmpty else { return sections }
        return sections.compactMap { section in
            if !groups.isEmpty && (section.group?.name ?? "未分组").localizedStandardContains(query) { return section }
            let items = section.items.filter { route in
                route.fakeModelID.localizedStandardContains(query) || route.displayName.localizedStandardContains(query)
                    || route.orderedRemoteIDs.contains { id in models[id].map { matches($0, query) } ?? false }
            }
            return items.isEmpty ? nil : WorkspaceSection(group: section.group, items: items)
        }
    }

    /// 每个供应商的所有模型同时改名；删除再新建不同对象不可继承旧收藏。
    static func reconciled(_ names: Set<String>, previous: [UUID: String], current: [UUID: String]) -> Set<String> {
        guard !previous.isEmpty, !names.isEmpty else { return names }
        let remaining = Set(current.values)
        var result = names.intersection(remaining)
        for (id, old) in previous where names.contains(old) && !remaining.contains(old) {
            if let new = current[id] { result.insert(new) }
        }
        return result
    }
}

/// 每账户偏好。不把筛选词、显示密度、收藏或折叠状态提交给 Core。
struct WorkspacePreferences {
    var defaults = UserDefaults.standard

    enum Key: String {
        case favorites, collapsedRoutes, collapsedProviderGroups, collapsedRouteGroups
        var name: String { "workspace." + rawValue }
    }

    subscript(key: Key) -> Set<String> {
        get { Set(defaults.stringArray(forKey: key.name) ?? []) }
        nonmutating set {
            if newValue.isEmpty { defaults.removeObject(forKey: key.name) }
            else { defaults.set(newValue.sorted(), forKey: key.name) }
        }
    }
}
