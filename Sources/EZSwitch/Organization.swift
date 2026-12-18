import Foundation

enum OrganizationKind: String, CaseIterable, Sendable {
    case provider, route
}

struct OrganizationGroup: Identifiable, Equatable, Codable, Sendable {
    var id: String
    var name: String
}

/// 配置只保存展示顺序和归属。供应商的身份是名称，路由使用不随模型 ID 改动的 UUID。
struct OrganizationIndex {
    var groups: [OrganizationGroup] = []
    var membership: [String: String] = [:]
    private var extras: [String: [String: ExtensionJSONValue]] = [:]

    init(_ settings: ExtensionSettings, kind: OrganizationKind) throws {
        guard let root = settings.extensionValue(for: "organization") else { return }
        let invalid = CoreConfigError.invalid("分组配置无法读取，已保留原始数据")
        guard case .object(let fields) = root else { throw invalid }
        guard let value = fields[kind.rawValue] else { return }
        guard case .array(let rows) = value else { throw invalid }
        for row in rows {
            guard case .object(var fields) = row,
                  case .string(let id)? = fields.removeValue(forKey: "id"), !id.isEmpty,
                  case .string(let name)? = fields.removeValue(forKey: "name"), !name.isEmpty,
                  extras[id] == nil else { throw invalid }
            if let members = fields.removeValue(forKey: "members") {
                guard case .array(let items) = members else { throw invalid }
                for item in items {
                    guard case .string(let key) = item, membership[key] == nil else { throw invalid }
                    membership[key] = id
                }
            }
            groups.append(OrganizationGroup(id: id, name: name))
            extras[id] = fields
        }
    }

    /// 通过旧 Core 已支持的任意 JSON 扩展节点往返，保留其它种类和每个组的未知字段。
    func write(to settings: inout ExtensionSettings, kind: OrganizationKind) {
        var root = settings.extensionValue(for: "organization")?.objectValue ?? [:]
        var byGroup: [String: [String]] = [:]
        for (member, id) in membership { byGroup[id, default: []].append(member) }
        root[kind.rawValue] = .array(groups.map { group in
            var row = extras[group.id] ?? [:]
            row["id"] = .string(group.id)
            row["name"] = .string(group.name)
            row["members"] = .array((byGroup[group.id] ?? []).sorted().map(ExtensionJSONValue.string))
            return .object(row)
        })
        settings.setExtensionValue(.object(root), for: "organization")
    }

    func position(_ id: String) throws -> Int {
        guard let index = groups.firstIndex(where: { $0.id == id }) else {
            throw CoreConfigError.invalid("分组已不存在")
        }
        return index
    }

    func checkedName(_ raw: String, excluding id: String? = nil) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw CoreConfigError.invalid("请输入分组名称") }
        guard name != "未分组" else { throw CoreConfigError.invalid("请使用其他分组名称") }
        guard !groups.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw CoreConfigError.invalid("分组名称已存在")
        }
        return name
    }
}

extension ExtensionSettings {
    mutating func replaceGroupMember(_ kind: OrganizationKind, old: String, new: String?) {
        guard var index = try? OrganizationIndex(self, kind: kind),
              let id = index.membership.removeValue(forKey: old) else { return }
        if let new, index.membership[new] == nil { index.membership[new] = id }
        index.write(to: &self, kind: kind)
    }
}

extension AppConfig {
    fileprivate func organizationMembers(_ kind: OrganizationKind) -> Set<String> {
        switch kind {
        case .provider: Set(remotes.map { splitProviderModel($0.name).provider })
        case .route: Set(fakes.map { $0.id.uuidString })
        }
    }

    mutating func pruneOrganizationMembers() {
        for kind in OrganizationKind.allCases {
            guard var index = try? OrganizationIndex(extensions, kind: kind), !index.membership.isEmpty else { continue }
            let valid = organizationMembers(kind)
            guard !valid.isSuperset(of: index.membership.keys) else { continue }
            index.membership = index.membership.filter { valid.contains($0.key) }
            index.write(to: &extensions, kind: kind)
        }
    }
}

extension ConfigStore {
    private func organization(_ kind: OrganizationKind) throws -> OrganizationIndex {
        if let index = organizationIndex[kind] { return index }
        let index = try OrganizationIndex(config.extensions, kind: kind)
        organizationIndex[kind] = index
        return index
    }

    func groups(_ kind: OrganizationKind) -> [OrganizationGroup] {
        (try? organization(kind).groups) ?? []
    }

    func groupID(_ kind: OrganizationKind, member: String) -> String? {
        try? organization(kind).membership[member]
    }

    private func editGroups(_ kind: OrganizationKind, _ body: (inout OrganizationIndex) throws -> Void) throws {
        var index = try organization(kind)
        try body(&index)
        var settings = config.extensions
        index.write(to: &settings, kind: kind)
        try saveOrganization(settings)
    }

    func createGroup(_ kind: OrganizationKind, name: String) throws {
        try editGroups(kind) { index in
            let name = try index.checkedName(name)
            index.groups.append(OrganizationGroup(id: UUID().uuidString, name: name))
        }
    }

    func renameGroup(_ kind: OrganizationKind, id: String, name: String) throws {
        try editGroups(kind) { index in
            let position = try index.position(id)
            index.groups[position].name = try index.checkedName(name, excluding: id)
        }
    }

    func deleteGroup(_ kind: OrganizationKind, id: String) throws {
        try editGroups(kind) { index in
            let position = try index.position(id)
            index.groups.remove(at: position)
            index.membership = index.membership.filter { $0.value != id }
        }
    }

    func moveToGroup(_ kind: OrganizationKind, member: String, id: String?) throws {
        guard config.organizationMembers(kind).contains(member) else {
            throw CoreConfigError.invalid(kind == .provider ? "供应商已不存在" : "路由已不存在")
        }
        try editGroups(kind) { index in
            if let id { _ = try index.position(id) }
            index.membership[member] = id
        }
    }

    /// 按当前快照核对源和插入锚点。移动到末尾时只取目标组的最后一张卡片作参照。
    func dropRoutes(_ ids: [UUID], in groupID: String?, before anchor: UUID?) throws {
        var index = try organization(.route)
        if let groupID { _ = try index.position(groupID) }
        let sources = Set(ids)
        let moving = config.fakes.filter { sources.contains($0.id) }
        guard !moving.isEmpty, moving.count == ids.count else { throw CoreConfigError.invalid("路由已变更，请重新拖动") }
        var remaining = config.fakes.filter { !sources.contains($0.id) }
        let destination: Int
        if let anchor {
            guard index.membership[anchor.uuidString] == groupID,
                  let position = remaining.firstIndex(where: { $0.id == anchor }) else {
                throw CoreConfigError.invalid("目标路由已变更，请重新拖动")
            }
            destination = position
        } else {
            destination = remaining.lastIndex { index.membership[$0.id.uuidString] == groupID }.map { $0 + 1 } ?? remaining.count
        }
        for id in sources { index.membership[id.uuidString] = groupID }
        remaining.insert(contentsOf: moving, at: destination)
        var settings = config.extensions
        index.write(to: &settings, kind: .route)
        try saveOrganization(settings, routes: remaining)
    }

    func reorderGroup(_ kind: OrganizationKind, id: String, by delta: Int) throws {
        try editGroups(kind) { index in
            let position = try index.position(id)
            let target = position + min(max(-position, delta), index.groups.count - position - 1)
            let group = index.groups.remove(at: position)
            index.groups.insert(group, at: target)
        }
    }
}
