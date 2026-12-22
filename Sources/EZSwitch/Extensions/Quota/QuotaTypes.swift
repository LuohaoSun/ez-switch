import Foundation

enum QuotaPeriod: String, Codable, CaseIterable, Sendable {
    case rolling, weekly, monthly, key, other
    var title: String {
        switch self {
        case .rolling: return "5 小时"
        case .weekly: return "1 周"
        case .monthly: return "1 个月"
        case .key: return "Key 限额"
        case .other: return "其他额度"
        }
    }
}

struct QuotaMeter: Codable, Equatable, Sendable {
    var period: QuotaPeriod
    var percent: Double
    var resetsAt: Date? = nil
    var used: Double? = nil
    var limit: Double? = nil
    var label: String? = nil
    // 保持旧核心的额度池标识不变，只统一面板和通知里的周期文案。
    var title: String {
        switch label {
        case "月总额度": return "1 个月 · 总计"
        case "编码月额度": return "1 个月 · 编码"
        case let label? where period == .rolling || period == .weekly:
            guard let split = label.range(of: " · ") else { return label }
            return "\(period.title) · \(label[..<split.lowerBound])"
        default: return label ?? period.title
        }
    }
    var identity: String { period.rawValue + "/" + (label ?? "") }
}

struct QuotaWallet: Codable, Equatable, Sendable {
    var currency: String
    var available: Double
    var cash: Double? = nil
    var bonus: Double? = nil

    func amount(_ value: Double) -> String {
        value.formatted(.currency(code: currency).locale(Locale(identifier: "zh_CN")).precision(.fractionLength(2...4)))
    }
}

struct QuotaSummary: Codable, Equatable, Sendable {
    var plan: String? = nil
    var meters: [QuotaMeter]
    var balance: Double? = nil
    var renewsAt: Date? = nil
    var wallets: [QuotaWallet]? = nil
    var unlimitedKey: Bool? = nil
    var monthlyRemaining: Double? = nil

    // 2.0.13 / 2.0.14 只在同时得到总额与余额时才返回月用量条。
    mutating func normalizeCommandMonth() {
        if monthlyRemaining == nil, let monthly = meters.first(where: { $0.period == .monthly }),
           let limit = monthly.limit, let used = monthly.used, limit >= used, used >= 0 {
            monthlyRemaining = limit - used
        }
        meters.removeAll { $0.period == .monthly }
    }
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
        case .invalidResponse: return "未识别到额度数据，请检查密钥类型"
        case .unavailable: return "账户已变更，请刷新"
        case .http(401): return "API Key 无效或已过期"
        case .http(403): return "当前密钥没有额度查询权限"
        case .http(429): return "查询过于频繁，请稍后重试"
        case .http(let code): return "额度查询失败（HTTP \(code)）"
        }
    }
}

enum QuotaProvider: String, Sendable {
    case openCode, command
    case deepSeek, moonshot, kimiCoding, bigModel, zai, miniMaxCN, miniMaxGlobal, openRouter

    var title: String {
        switch self {
        case .openCode: return "OpenCode Go"
        case .command: return "Command Code"
        case .deepSeek: return "DeepSeek"
        case .moonshot: return "Kimi"
        case .kimiCoding: return "Kimi Coding"
        case .bigModel: return "智谱 Coding"
        case .zai: return "Z.AI Coding"
        case .miniMaxCN: return "MiniMax 国内"
        case .miniMaxGlobal: return "MiniMax 海外"
        case .openRouter: return "OpenRouter"
        }
    }

    var walletProvider: Bool { self == .moonshot || self == .deepSeek || self == .openRouter }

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
            case "api.deepseek.com" where ["", "v1", "anthropic"].contains(path): match = .deepSeek
            case "api.moonshot.cn" where path == "v1": match = .moonshot
            case "api.kimi.com" where ["coding", "coding/v1"].contains(path): match = .kimiCoding
            case "open.bigmodel.cn" where ["api/coding/paas/v4", "api/anthropic"].contains(path): match = .bigModel
            // Responses 是附加协议。只在前面的 Chat 或 Messages 已确认智谱套餐时接受。
            case "open.bigmodel.cn" where kind == .responses && path == "api/v1" && provider == .bigModel:
                match = .bigModel
            case "api.z.ai" where ["api/coding/paas/v4", "api/anthropic"].contains(path): match = .zai
            case "api.minimax.cn" where ["v1", "anthropic"].contains(path): match = .miniMaxCN
            case "api.minimax.io" where ["v1", "anthropic"].contains(path): match = .miniMaxGlobal
            case "openrouter.ai" where ["api", "api/v1"].contains(path): match = .openRouter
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
