import Foundation

/// 配置入口校验：核心收到前端编辑、前端收到核心快照时都先过这一关。
///
/// 结构性不变量（ID 唯一、引用不悬空、端口合法）对整份配置严格检查；
/// 名称 / 接口 / 来源 / 供应商主页规则只检查本次新增或修改过的远端，避免历史遗留的不完整记录
/// 阻塞与之无关的编辑（也避免整份核心快照因一条手改的旧记录被前端拒收）。
@MainActor
enum CoreConfigValidator {
    /// 返回第一个问题的可展示描述；nil = 合法。
    /// - Parameter endpointsOf: 需要额外校验名称 / 接口 / 来源规则的远端 ID。
    static func validate(_ config: AppConfig, endpointsOf: Set<UUID> = []) -> String? {
        guard CorePort.isValid(config.port) else { return "端口必须在 1–65535 之间" }

        var remoteIDs = Set<UUID>()
        for remote in config.remotes {
            guard remoteIDs.insert(remote.id).inserted else {
                return "模型记录 UUID 重复：\(remote.id.uuidString)"
            }
        }

        var fakeIDs = Set<UUID>()
        var routeModelIDs = Set<String>()
        for fake in config.fakes {
            guard fakeIDs.insert(fake.id).inserted else {
                return "路由记录 UUID 重复：\(fake.id.uuidString)"
            }
            guard !fake.fakeModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return "路由 ID 不能为空"
            }
            guard routeModelIDs.insert(fake.fakeModelID).inserted else {
                return "路由 ID 重复：\(fake.fakeModelID)"
            }
            let ordered = fake.orderedRemoteIDs
            guard ordered.allSatisfy(remoteIDs.contains) else {
                return "路由 \(fake.fakeModelID) 引用了不存在的模型"
            }
            if let selected = fake.selectedRemoteID, !ordered.contains(selected) {
                return "路由 \(fake.fakeModelID) 的手动选择不在候选列表中"
            }
        }

        for remote in config.remotes where endpointsOf.contains(remote.id) {
            guard !remote.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return "供应商 / 模型名称不能为空"
            }
            if remote.source.isAPI {
                if let problem = ConfigStore.validateEndpoints(
                    ConfigStore.normalizedEndpoints(remote.apiEndpoints)) {
                    return "\(remote.name)：\(problem)"
                }
            } else if !remote.apiKey.isEmpty || !remote.apiEndpoints.enabledKinds.isEmpty {
                // 连接器来源的记录由扩展持有凭据，native 端点恒关闭。
                return "\(remote.name)：连接器来源的记录不能包含凭据或原生接口"
            }
            // 主页：Core 端的最后一道闸，不依赖前端预检。非法值（如 javascript:）一律拒绝，
            // 不会被静默丢弃后放行。
            if let raw = remote.homepage, let problem = ConfigStore.resolveHomepage(raw).error {
                return "\(remote.name)：\(problem)"
            }
        }
        return homepageConsistencyProblem(config, endpointsOf: endpointsOf)
    }

    /// 同一供应商全部模型的主页必须统一（按规范化后的值比较；空串与 nil 都是「无主页」）。
    /// 只检查包含本次新增 / 修改远端的供应商；调用前每条被检远端的主页已确认合法。
    private static func homepageConsistencyProblem(_ config: AppConfig,
                                                   endpointsOf: Set<UUID>) -> String? {
        guard !endpointsOf.isEmpty else { return nil }
        var touched: [String] = []
        for remote in config.remotes where endpointsOf.contains(remote.id) {
            let provider = splitProviderModel(remote.name).provider
            if !touched.contains(provider) { touched.append(provider) }
        }
        for provider in touched {
            var seen: Set<String?> = []
            for remote in config.remotes where splitProviderModel(remote.name).provider == provider {
                seen.insert(remote.homepage.flatMap { ConfigStore.resolveHomepage($0).value })
            }
            if seen.count > 1 { return "供应商「\(provider)」下各模型的主页不一致，请统一后再保存" }
        }
        return nil
    }

    /// 还原之后仍带着占位符片段的远端（凭据残留 `<redacted>`、Base URL 残留 `__redacted__`）。
    /// 精确等于占位符的值已由还原处理；走到这里的是「复制旧占位符拼进新值」之类的残留（如
    /// `Bearer <redacted>`），写进配置只会把字面占位符发给上游或让凭据悄悄失效，一律拒绝。
    /// 只用于核心侧还原后的配置：前端镜像里的占位符是合法的，不能套用 `validate`。
    static func residualPlaceholderProblem(_ config: AppConfig, remoteIDs: Set<UUID>) -> String? {
        for remote in config.remotes where remoteIDs.contains(remote.id) {
            if remote.apiKey.contains(CoreConfigRedaction.placeholder) {
                return "\(remote.name)：API Key 含有占位符 \(CoreConfigRedaction.placeholder)，请重新输入完整的 API Key"
            }
            for name in remote.extraHeaders.keys.sorted()
            where remote.extraHeaders[name]?.contains(CoreConfigRedaction.placeholder) == true {
                return "\(remote.name)：请求头 \(name) 含有占位符 \(CoreConfigRedaction.placeholder)，请重新输入完整的值"
            }
            for kind in EndpointKind.allCases
            where remote.apiEndpoints[kind].baseURL.contains(CoreConfigRedaction.urlPlaceholder) {
                return "\(remote.name)：\(kind.displayName) Base URL 含有占位符，请重新输入完整地址"
            }
        }
        return nil
    }

    /// 相对 `base`，新增或内容有变化的远端 ID。
    static func changedRemoteIDs(_ config: AppConfig, versus base: AppConfig) -> Set<UUID> {
        let existing = Dictionary(base.remotes.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        return Set(config.remotes.filter { existing[$0.id] != $0 }.map(\.id))
    }
}

/// 一次核心配置编辑经还原、校验、规范化后的执行计划。
struct CoreConfigEditPlan: Equatable {
    /// 将要落盘并生效的配置（已还原真实凭据，已按「重新加载」同款流水线规范化）。
    var candidate: AppConfig
    /// 需要在配置生效后调用 `Router.selectRemote` 的手动切换。
    var selections: [UUID: UUID]
}

@MainActor
enum CoreConfigPlanner {
    static func plan(_ edit: CoreConfigEdit, current: AppConfig,
                     registry: ExtensionRegistry) throws -> CoreConfigEditPlan {
        // 地址本身不合法时先报告对应接口，避免把格式问题误报为必须更换凭据。
        let submitted = CoreConfigValidator.changedRemoteIDs(edit.config, versus: CoreConfigRedaction.redact(current))
        if let problem = CoreConfigValidator.validate(edit.config, endpointsOf: submitted) {
            throw CoreConfigError.invalid(problem)
        }
        // 还原即地址绑定的执行点：占位符只会沿用给原来的地址 / 供应商，否则抛 `unresolvedPlaceholder`
        // （正文写明原因并要求重新输入），不会把真实密钥发往改过的地址。
        let restored = try CoreConfigRedaction.restore(edit.config, from: current, templates: edit.templates)
        let changed = CoreConfigValidator.changedRemoteIDs(restored, versus: current)
        if let problem = CoreConfigValidator.residualPlaceholderProblem(restored, remoteIDs: changed) {
            throw CoreConfigError.invalid(problem)
        }
        if let problem = CoreConfigValidator.validate(restored, endpointsOf: changed) {
            throw CoreConfigError.invalid(problem)
        }
        for (fakeID, remoteID) in edit.selections {
            guard let fake = restored.fakes.first(where: { $0.id == fakeID }),
                  fake.orderedRemoteIDs.contains(remoteID) else {
                throw CoreConfigError.invalid("手动切换的目标不在该路由的候选列表中")
            }
        }
        let candidate = canonicalized(restored, registry: registry)
        // 规范化可能合并重复远端；已不存在的切换目标静默丢弃，不让整次编辑失败。
        let selections = edit.selections.filter { fakeID, remoteID in
            candidate.fakes.first(where: { $0.id == fakeID })?
                .orderedRemoteIDs.contains(remoteID) == true
        }
        return CoreConfigEditPlan(candidate: candidate, selections: selections)
    }

    /// 与启动 / `reloadFromDisk` 完全相同的规范化流水线，保证「保存后再被文件监控重新加载」
    /// 不会再改动内容（否则会无谓地多出一次 revision 递增）。
    static func canonicalized(_ config: AppConfig, registry: ExtensionRegistry) -> AppConfig {
        let (homepages, _) = ConfigStore.normalizeHomepages(config)
        let (normalizedURLs, _) = ConfigStore.normalizeBaseURLs(homepages)
        let (merged, _) = ConfigStore.mergeDuplicateRemotes(normalizedURLs)
        let (fakes, _) = ConfigStore.normalizeFakes(merged)
        let (selections, _) = ConfigStore.pruneExtensionSelections(fakes)
        let (connectors, _) = ConfigStore.pruneConnectorBindings(selections, registry: registry)
        return connectors
    }
}
