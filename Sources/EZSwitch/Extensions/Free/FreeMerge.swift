#if EZSWITCH_FREE_EXTENSION
import Foundation

@MainActor enum FreeMerge {
    private enum Conflict: LocalizedError {
        case existingRoute

        var errorDescription: String? {
            "已有手动创建的 free 路由。请先将其改名，再同步免费模型。"
        }
    }

    nonisolated private static func naturalOrder(_ lhs: String, _ rhs: String) -> Bool {
        let order = lhs.localizedStandardCompare(rhs)
        return order == .orderedSame ? lhs < rhs : order == .orderedAscending
    }

    static func validateRoute(in config: AppConfig, state: FreeSettings) throws {
        // UUID 和路由 ID 必须同时匹配。用户改名后的路由视为独立手工路由。
        let index = config.fakes.firstIndex { $0.id == state.routeID && $0.fakeModelID == "free" }
        for i in config.fakes.indices where i != index {
            if config.fakes[i].fakeModelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "free" {
                throw Conflict.existingRoute
            }
        }
    }

    @discardableResult
    static func apply(to config: inout AppConfig, catalogs: [String: [String]], state: inout FreeSettings) throws -> [UUID: UUID] {
        try validateRoute(in: config, state: state)
        let index = config.fakes.firstIndex { $0.id == state.routeID && $0.fakeModelID == "free" }
        var route = index.map { config.fakes[$0] }
            ?? FakeModel(id: UUID(), fakeModelID: "free", displayName: "free", remoteID: nil)
        var protected = Set<UUID>()
        for other in config.fakes where other.id != route.id {
            protected.formUnion(other.orderedRemoteIDs)
            if let selected = other.selectedRemoteID { protected.insert(selected) }
        }

        let providers = Dictionary(grouping: config.remotes) { splitProviderModel($0.name).provider }
        var additions: [UUID: [RemoteModel]] = [:]
        var removed = Set<UUID>()
        var imported: [String: String] = [:]
        var candidates: [UUID] = []
        var templates: [UUID: UUID] = [:]
        for provider in providers.keys.sorted(by: naturalOrder) {
            guard let members = providers[provider], let template = members.first, let last = members.last else { continue }
            // 缺失表示拉取失败。成功但为空的目录则应移除这个供应商的所有候选。
            let ids = catalogs[provider] ?? members.map(\.model)
            let wanted = Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.lowercased().contains("free") })
            var existing: [String: UUID] = [:]
            for remote in members {
                let model = remote.model.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = remote.id.uuidString
                if state.imported[key] == remote.model && !remote.isProviderShell {
                    if !wanted.contains(model) && !protected.contains(remote.id) {
                        removed.insert(remote.id)
                        continue
                    }
                    imported[key] = remote.model
                }
                if existing[model] == nil { existing[model] = remote.id }
            }

            func makeRemote(_ model: String) -> RemoteModel {
                var remote = template
                remote.id = UUID()
                remote.name = "\(provider) · \(model)"
                remote.model = model
                templates[remote.id] = template.id
                return remote
            }
            var added: [RemoteModel] = []
            for model in wanted.sorted(by: naturalOrder) {
                if let id = existing[model] {
                    candidates.append(id)
                } else {
                    let remote = makeRemote(model)
                    added.append(remote)
                    candidates.append(remote.id)
                    imported[remote.id.uuidString] = model
                }
            }
            if !added.isEmpty {
                for member in members where member.isProviderShell && !protected.contains(member.id) {
                    removed.insert(member.id)
                }
            } else if members.allSatisfy({ removed.contains($0.id) }) {
                added.append(makeRemote(""))
            }
            if !added.isEmpty { additions[last.id] = added }
        }

        // 新增项插在原供应商末尾，保持其它供应商和本地模型的相对位置。
        if !removed.isEmpty || !additions.isEmpty {
            var remotes: [RemoteModel] = []
            for remote in config.remotes {
                if !removed.contains(remote.id) { remotes.append(remote) }
                if let extra = additions[remote.id] { remotes.append(contentsOf: extra) }
            }
            config.remotes = remotes
        }
        let valid = Set(candidates)
        let retained = route.orderedRemoteIDs.filter(valid.contains)
        let known = Set(retained)
        let ordered = retained + candidates.filter { !known.contains($0) }
        route.remoteID = ordered.first
        route.fallbackRemoteIDs = Array(ordered.dropFirst())
        if let selected = route.selectedRemoteID, !valid.contains(selected) { route.selectedRemoteID = nil }
        if let index { config.fakes[index] = route } else { config.fakes.append(route) }
        state.routeID = route.id
        state.imported = imported
        return templates
    }
}
#endif
