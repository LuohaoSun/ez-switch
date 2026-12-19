import Foundation

// 核心 ⇄ 前端 配置同步的线上协议。
//
//   GET/SSE  核心 → 前端   `CoreConfigSnapshot`（脱敏配置 + revision + 活动路由）
//   PUT /api/v1/config   前端 → 核心   `CoreConfigEdit`（基于哪个 revision 的完整脱敏配置 + 手动切换意图）
//                        核心 → 前端   成功：200 + 新的 `CoreConfigSnapshot`
//                                      失败：`CoreConfigError.httpStatus` + `responseBody`
//
// 凭据永远只存在于核心：快照里的 apiKey / 请求头值 / 扩展内 secret 一律是占位符，
// 前端回传占位符即表示“保持核心里的原值”（见 `CoreConfigRedaction`）。

/// 核心 → 前端的配置快照。
struct CoreConfigSnapshot: Codable, Equatable, Sendable {
    /// 已脱敏的配置。结构与磁盘 `config.json` 相同，secret 字段为 `CoreConfigRedaction` 占位符。
    var config: AppConfig
    /// 配置版本：核心进程内单调递增（初值取启动时刻毫秒数，重启不会复用旧值）。
    /// 仅 `config` 变化才递增；活动路由（运行期）变化不递增。
    var revision: UInt64
    /// 路由（`FakeModel.id`）→ 当前活动远端（`RemoteModel.id`）。
    /// 已包含自动回退后的粘性首选与手动切换；没有可用目标的路由不出现。
    /// JSON 编码为 `{"<路由 UUID>": "<远端 UUID>"}`。
    var activeRouteIDs: [UUID: UUID]

    init(config: AppConfig, revision: UInt64, activeRouteIDs: [UUID: UUID] = [:]) {
        self.config = config
        self.revision = revision
        self.activeRouteIDs = activeRouteIDs
    }

    private enum CodingKeys: String, CodingKey {
        case config, revision, activeRouteIDs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        config = try c.decode(AppConfig.self, forKey: .config)
        revision = try c.decode(UInt64.self, forKey: .revision)
        activeRouteIDs = try c.decodeUUIDMap(forKey: .activeRouteIDs)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(config, forKey: .config)
        try c.encode(revision, forKey: .revision)
        try c.encodeUUIDMap(activeRouteIDs, forKey: .activeRouteIDs)
    }
}

/// 前端 → 核心的写入请求体（`PUT /api/v1/config`）。
struct CoreConfigEdit: Codable, Equatable, Sendable {
    /// 编辑所基于的快照 revision。与核心当前 revision 不一致即冲突（409，正文为最新快照）。
    var baseRevision: UInt64
    /// 编辑后的完整配置。secret 字段保持快照里的占位符即“不修改”，写入明文即“替换”。
    var config: AppConfig
    /// 手动切换意图：路由 → 用户显式选中的远端。核心在应用配置后调用 `Router.selectRemote`，
    /// 使手动切换立即覆盖自动回退的粘性首选（即使 `selectedRemoteID` 在配置里没有变化）。
    var selections: [UUID: UUID]
    /// 新远端 → 本次编辑之前的供应商模板。仅用于复制未改动的连接配置。
    var templates: [UUID: UUID]

    init(baseRevision: UInt64, config: AppConfig, selections: [UUID: UUID] = [:],
         templates: [UUID: UUID] = [:]) {
        self.baseRevision = baseRevision
        self.config = config
        self.selections = selections
        self.templates = templates
    }

    private enum CodingKeys: String, CodingKey {
        case baseRevision, config, selections, templates
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        baseRevision = try c.decode(UInt64.self, forKey: .baseRevision)
        config = try c.decode(AppConfig.self, forKey: .config)
        selections = try c.decodeUUIDMap(forKey: .selections)
        templates = try c.decodeUUIDMap(forKey: .templates)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(baseRevision, forKey: .baseRevision)
        try c.encode(config, forKey: .config)
        try c.encodeUUIDMap(selections, forKey: .selections)
        if !templates.isEmpty { try c.encodeUUIDMap(templates, forKey: .templates) }
    }
}

/// `ConfigStore.applyCoreEdit` 的失败。宿主用 `httpStatus` / `responseBody` 直接映射成 HTTP 响应。
enum CoreConfigError: Error, Equatable, LocalizedError {
    /// 请求体不是合法的 `CoreConfigEdit`。
    case malformedBody
    /// `baseRevision` 过期；关联值是核心当前的最新快照（409 正文）。
    case conflict(CoreConfigSnapshot)
    /// 配置不合法（UUID 重复、路由引用悬空、接口无效……）。关联值是可展示原因。
    case invalid(String)
    /// 占位符找不到可还原的原值（新增记录里残留占位符、重命名了请求头等）。
    case unresolvedPlaceholder(String)
    /// 核心磁盘上的配置文件无法解析，处于写保护状态。
    case writeBlocked
    /// 落盘失败；内存配置与 revision 均未改变。
    case saveFailed(String)
    /// 在前端镜像上调用了核心专用入口。
    case notCoreHost

    var httpStatus: Int {
        switch self {
        case .malformedBody: return 400
        case .invalid, .unresolvedPlaceholder: return 422
        case .conflict: return 409
        case .writeBlocked: return 423
        case .saveFailed, .notCoreHost: return 500
        }
    }

    /// 稳定的机器可读错误码（`conflict` 以快照为正文，不使用它）。
    var code: String {
        switch self {
        case .malformedBody: return "malformed_body"
        case .conflict: return "revision_conflict"
        case .invalid: return "invalid_config"
        case .unresolvedPlaceholder: return "unresolved_placeholder"
        case .writeBlocked: return "write_blocked"
        case .saveFailed: return "save_failed"
        case .notCoreHost: return "not_core_host"
        }
    }

    var errorDescription: String? {
        switch self {
        case .malformedBody: return "请求体不是有效的配置编辑"
        case .conflict: return "配置已被修改，请基于最新配置重试"
        case .invalid(let reason): return reason
        case .unresolvedPlaceholder(let what):
            return "无法还原已保存的凭据（\(what)）；请重新输入该值"
        case .writeBlocked: return "核心磁盘上的配置文件无法解析，已禁止写入"
        case .saveFailed(let reason): return "配置未保存：\(reason)"
        case .notCoreHost: return "当前实例是前端镜像，不能应用核心配置编辑"
        }
    }

    /// 409 → 最新快照 JSON；其余 → `{"error":"<code>","message":"<原因>"}`。
    var responseBody: Data {
        if case .conflict(let snapshot) = self,
           let data = try? JSONEncoder().encode(snapshot) {
            return data
        }
        let payload: [String: String] = ["error": code, "message": errorDescription ?? code]
        return (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
            ?? Data(#"{"error":"internal"}"#.utf8)
    }
}

/// 传输层错误可选遵循：`ConfigStore` 据此识别 409 冲突并读取正文里的最新快照 / 错误原因。
/// 不遵循时按通用失败处理（回滚乐观修改并提示），之后由下一次快照对齐。
protocol CoreRequestFailure: Error {
    var statusCode: Int { get }
    var responseBody: Data? { get }
}

/// 解析核心错误正文 `{"error":…,"message":…}`。
enum CoreConfigErrorBody {
    static func message(from body: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let message = object["message"] as? String, !message.isEmpty else { return nil }
        return message
    }
}

// MARK: - UUID → UUID 映射的 JSON 对象编码

extension KeyedEncodingContainer {
    fileprivate mutating func encodeUUIDMap(_ map: [UUID: UUID], forKey key: Key) throws {
        var raw: [String: String] = [:]
        for (from, to) in map { raw[from.uuidString] = to.uuidString }
        try encode(raw, forKey: key)
    }
}

extension KeyedDecodingContainer {
    /// 缺省 → 空映射；任何非法或重复（大小写不同）的 UUID 都视为损坏，整体失败。
    fileprivate func decodeUUIDMap(forKey key: Key) throws -> [UUID: UUID] {
        guard let raw = try decodeIfPresent([String: String].self, forKey: key) else { return [:] }
        var out: [UUID: UUID] = [:]
        for (from, to) in raw {
            guard let fromID = UUID(uuidString: from), let toID = UUID(uuidString: to),
                  out.updateValue(toID, forKey: fromID) == nil else {
                throw DecodingError.dataCorruptedError(
                    forKey: key, in: self, debugDescription: "invalid or duplicate UUID in map")
            }
        }
        return out
    }
}
