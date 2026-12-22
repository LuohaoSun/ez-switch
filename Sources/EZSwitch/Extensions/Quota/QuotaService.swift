import Foundation

/// 供应商的认证只发生在 Core，前端只能提交已配置的远端记录 ID。
@MainActor
final class QuotaService {
    static let shared = QuotaService()
    private struct Entry {
        let revision: UInt64
        let start: TimeInterval
        let task: Task<QuotaResult, Never>
    }
    private var entries: [UUID: Entry] = [:]
    typealias Fetch = @Sendable (QuotaProvider, String, OutboundPolicy) async throws -> QuotaSummary
    private let fetch: Fetch

    init(fetch: @escaping Fetch = { try await QuotaAPI.fetch($0, key: $1, policy: $2) }) {
        self.fetch = fetch
    }

    func reply(body: Data, store: ConfigStore) async throws -> Data {
        let id = try JSONDecoder().decode(UUID.self, from: body)
        let result = await lookup(id, store: store)
        return try JSONEncoder().encode(result)
    }

    func lookup(_ id: UUID, store: ConfigStore) async -> QuotaResult {
        guard let account = QuotaAccount.accounts(in: store.config).first(where: { $0.id == id }),
              let remote = store.config.remotes.first(where: { $0.id == id }) else {
            return QuotaResult(error: QuotaError.unavailable.message)
        }
        let key = remote.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !CoreConfigRedaction.containsPlaceholder(remote),
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return QuotaResult(error: QuotaError.missingKey.message)
        }
        let revision = store.coreRevision
        let now = ProcessInfo.processInfo.systemUptime
        entries = entries.filter { $0.value.revision == revision && now - $0.value.start < 15 }
        if let cached = entries[id] { return await cached.task.value }
        let policy = BuiltinExtensions.outboundPolicy(remote: remote, settings: store.config.extensions)
        let task = Task<QuotaResult, Never> { [fetch] in
            do {
                let value = try await fetch(account.provider, key, policy)
                return QuotaResult(summary: value, updatedAt: Date())
            } catch let error as QuotaError {
                return QuotaResult(error: error.message)
            } catch {
                return QuotaResult(error: "无法连接供应商，请检查网络或代理")
            }
        }
        entries[id] = Entry(revision: revision, start: now, task: task)
        return await task.value
    }
}

struct QuotaAPI {
    private struct OpenCodeResponse: Decodable {
        struct Meter: Decodable { let status: String; let percent: Int; let resetsAt: String }
        let usage: [String: Meter]
    }

    static func openCode(_ data: Data) throws -> QuotaSummary {
        guard let body = try? JSONDecoder().decode(OpenCodeResponse.self, from: data) else { throw QuotaError.invalidResponse }
        let standard = ISO8601DateFormatter()
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let meters = try [QuotaPeriod.rolling, .weekly, .monthly].map { period -> QuotaMeter in
            guard let m = body.usage[period.rawValue], (0...100).contains(m.percent),
                  ["ok", "rate-limited"].contains(m.status),
                  let date = precise.date(from: m.resetsAt) ?? standard.date(from: m.resetsAt) else {
                throw QuotaError.invalidResponse
            }
            return QuotaMeter(period: period, percent: m.status == "rate-limited" ? 100 : Double(m.percent), resetsAt: date)
        }
        return QuotaSummary(meters: meters)
    }

    static func fetch(_ provider: QuotaProvider, key: String, policy: OutboundPolicy) async throws -> QuotaSummary {
        let session = try OutboundTransport.session(for: policy)
        return try await load(provider) { url in
            try OutboundTransport.validateDestination(url, policy: policy)
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 9)
            req.setValue(authorization(provider, key: key), forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.httpShouldHandleCookies = false
            let (data, response) = try await session.data(for: req, delegate: NoRedirect())
            guard let http = response as? HTTPURLResponse else { throw QuotaError.invalidResponse }
            guard http.statusCode == 200 else { throw QuotaError.http(http.statusCode) }
            guard data.count <= 512 * 1024 else { throw QuotaError.invalidResponse }
            return data
        }
    }

    static func authorization(_ provider: QuotaProvider, key: String) -> String {
        provider == .bigModel || provider == .zai ? key : "Bearer \(key)"
    }

    static func load(_ provider: QuotaProvider, get: @Sendable (URL) async throws -> Data) async throws -> QuotaSummary {
        switch provider {
        case .bigModel, .zai:
            let host = provider == .bigModel ? "open.bigmodel.cn" : "api.z.ai"
            return try QuotaCoding.glm(await get(URL(string: "https://\(host)/api/monitor/usage/quota/limit")!))
        case .kimiCoding:
            return try QuotaCoding.kimi(await get(URL(string: "https://api.kimi.com/coding/v1/usages")!))
        case .miniMaxCN, .miniMaxGlobal:
            let host = provider == .miniMaxCN ? "api.minimax.cn" : "api.minimax.io"
            return try QuotaMiniMax.parse(await get(URL(string: "https://\(host)/backend/account/token_plan/remains_percent")!))
        case .deepSeek:
            return try QuotaWalletAPI.deepSeek(await get(URL(string: "https://api.deepseek.com/user/balance")!))
        case .moonshot:
            return try QuotaWalletAPI.moonshot(await get(URL(string: "https://api.moonshot.cn/v1/users/me/balance")!))
        case .openRouter:
            async let credits = try? get(URL(string: "https://openrouter.ai/api/v1/credits")!)
            let key = try await get(URL(string: "https://openrouter.ai/api/v1/key")!)
            return try await QuotaWalletAPI.openRouter(key: key, credits: credits)
        case .openCode:
            return try openCode(await get(URL(string: "https://opencode.ai/inference/go/v1/usage")!))
        case .command:
            async let subscriptions = try? get(URL(string: "https://api.commandcode.ai/alpha/billing/subscriptions")!)
            let credits = try await get(URL(string: "https://api.commandcode.ai/alpha/billing/credits")!)
            return try await QuotaCommand.parse(credits: credits, subscriptions: subscriptions)
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
