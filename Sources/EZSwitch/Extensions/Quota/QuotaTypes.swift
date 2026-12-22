import Foundation

enum QuotaPeriod: String, Codable, CaseIterable, Sendable {
    case rolling, weekly, monthly
    var title: String {
        switch self {
        case .rolling: return "5 小时"
        case .weekly: return "本周"
        case .monthly: return "本月"
        }
    }
}

struct QuotaMeter: Codable, Equatable, Sendable {
    var period: QuotaPeriod
    var percent: Double
    var resetsAt: Date? = nil
    var used: Double? = nil
    var limit: Double? = nil
}

struct QuotaSummary: Codable, Equatable, Sendable {
    var plan: String? = nil
    var meters: [QuotaMeter]
    var balance: Double? = nil
    var renewsAt: Date? = nil
}

struct QuotaResult: Codable, Equatable, Sendable {
    var summary: QuotaSummary?
    var error: String?
    var updatedAt: Date?
}

enum QuotaError: Error {
    case invalidResponse, missingKey, unavailable, http(Int)
    var message: String {
        switch self {
        case .missingKey: return "请检查供应商 API Key"
        case .invalidResponse: return "未识别到套餐数据"
        case .unavailable: return "账户已变更，请刷新"
        case .http(401): return "API Key 无效或已过期"
        case .http(403): return "当前密钥没有套餐查询权限"
        case .http(429): return "查询过于频繁，请稍后重试"
        case .http(let code): return "套餐查询失败（HTTP \(code)）"
        }
    }
}

enum QuotaProvider: String, Sendable {
    case openCode, command
    var title: String { self == .openCode ? "OpenCode Go" : "Command Code" }

    static func identify(_ remote: RemoteModel) -> Self? {
        guard remote.source == .api else { return nil }
        var provider: Self?
        for kind in [EndpointKind.chat, .messages, .responses] where remote.apiEndpoints[kind].enabled {
            let base = remote.apiEndpoints[kind].baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URLComponents(string: base), url.scheme?.lowercased() == "https",
                  url.user == nil, url.password == nil, url.port == nil || url.port == 443,
                  url.query == nil, url.fragment == nil else { return nil }
            let path = url.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let match: Self
            switch url.host?.lowercased() {
            case "opencode.ai" where ["zen/go", "zen/go/v1", "inference/go", "inference/go/v1"].contains(path): match = .openCode
            case "api.commandcode.ai" where ["provider", "provider/v1"].contains(path): match = .command
            default: return nil
            }
            if let provider, provider != match { return nil }
            provider = match
        }
        return provider
    }
}

struct QuotaAccount: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let provider: QuotaProvider

    static func accounts(in config: AppConfig) -> [Self] {
        var seen = Set<String>()
        return config.remotes.compactMap { remote in
            // 同一供应商的模型共用连接配置。仅以首条记录的 UUID 向 Core 定位账户。
            let name = splitProviderModel(remote.name).provider
            guard let provider = QuotaProvider.identify(remote), seen.insert(name).inserted else { return nil }
            return Self(id: remote.id, name: name, provider: provider)
        }
    }
}
