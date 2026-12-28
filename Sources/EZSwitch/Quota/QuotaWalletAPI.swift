import Foundation

/// 只解析官方余额响应；认证、请求与权限状态由调用方处理。
enum QuotaWalletAPI {
    private struct DeepSeekResponse: Decodable {
        struct Balance: Decodable {
            let currency: String
            let totalBalance: String
            let grantedBalance: String
            let toppedUpBalance: String

            enum CodingKeys: String, CodingKey {
                case currency, totalBalance = "total_balance"
                case grantedBalance = "granted_balance", toppedUpBalance = "topped_up_balance"
            }
        }
        let isAvailable: Bool
        let balanceInfos: [Balance]
        enum CodingKeys: String, CodingKey {
            case isAvailable = "is_available", balanceInfos = "balance_infos"
        }
    }

    static func deepSeek(_ data: Data) throws -> QuotaSummary {
        let response: DeepSeekResponse
        do { response = try JSONDecoder().decode(DeepSeekResponse.self, from: data) }
        catch { throw QuotaError.invalidResponse }

        guard !response.balanceInfos.isEmpty else { throw QuotaError.invalidResponse }
        var seen = Set<String>()
        let wallets = try response.balanceInfos.map { balance -> QuotaWallet in
            guard ["CNY", "USD"].contains(balance.currency),
                  seen.insert(balance.currency).inserted,
                  let available = amount(balance.totalBalance),
                  let cash = amount(balance.toppedUpBalance),
                  let bonus = amount(balance.grantedBalance) else {
                throw QuotaError.invalidResponse
            }
            return QuotaWallet(currency: balance.currency, available: available, cash: cash, bonus: bonus)
        }
        return QuotaSummary(meters: [], wallets: wallets)
    }

    private struct MoonshotResponse: Decodable {
        struct Balance: Decodable {
            let availableBalance: Double
            let voucherBalance: Double
            let cashBalance: Double

            enum CodingKeys: String, CodingKey {
                case availableBalance = "available_balance"
                case voucherBalance = "voucher_balance", cashBalance = "cash_balance"
            }
        }
        let code: Int
        let status: Bool
        let data: Balance
    }

    static func moonshot(_ data: Data) throws -> QuotaSummary {
        let response: MoonshotResponse
        do { response = try JSONDecoder().decode(MoonshotResponse.self, from: data) }
        catch { throw QuotaError.invalidResponse }

        let balance = response.data
        guard response.code == 0, response.status,
              balance.availableBalance.isFinite, balance.cashBalance.isFinite,
              balance.voucherBalance.isFinite, balance.voucherBalance >= 0 else {
            throw QuotaError.invalidResponse
        }
        let wallet = QuotaWallet(currency: "CNY", available: balance.availableBalance,
                                 cash: balance.cashBalance, bonus: balance.voucherBalance)
        return QuotaSummary(meters: [], wallets: [wallet])
    }

    /// 保留字段是否存在：limit/limit_remaining 必须同时存在，且两者均为 null 才表示无上限。
    private struct Nullable<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            value = container.decodeNil() ? nil : try container.decode(Value.self)
        }
    }

    private struct OpenRouterKeyResponse: Decodable {
        struct Key: Decodable {
            let limit: Nullable<Double>
            let limitRemaining: Nullable<Double>
            let usage: Double
            enum CodingKeys: String, CodingKey {
                case limit, usage, limitRemaining = "limit_remaining"
            }
        }
        let data: Key
    }

    private struct OpenRouterCreditsResponse: Decodable {
        struct Credits: Decodable {
            let totalCredits: Double
            let totalUsage: Double
            enum CodingKeys: String, CodingKey {
                case totalCredits = "total_credits", totalUsage = "total_usage"
            }
        }
        let data: Credits
    }

    /// `credits` 为 nil 表示账户余额没有权限或未取得；不能由 Key 限额推算账户余额。
    static func openRouter(key: Data, credits: Data?) throws -> QuotaSummary {
        let keyInfo: OpenRouterKeyResponse
        do { keyInfo = try JSONDecoder().decode(OpenRouterKeyResponse.self, from: key) }
        catch { throw QuotaError.invalidResponse }

        let key = keyInfo.data
        guard key.usage.isFinite, key.usage >= 0 else { throw QuotaError.invalidResponse }
        let meter: QuotaMeter
        switch (key.limit.value, key.limitRemaining.value) {
        case (nil, nil):
            var wallets: [QuotaWallet]?
            if let credits {
                wallets = [try openRouterCredits(credits)]
            }
            return QuotaSummary(meters: [], wallets: wallets, unlimitedKey: true)
        case let (limit?, remaining?):
            guard limit.isFinite, limit >= 0, remaining.isFinite, remaining >= 0, remaining <= limit else {
                throw QuotaError.invalidResponse
            }
            if limit == 0 {
                guard remaining == 0 else { throw QuotaError.invalidResponse }
                meter = QuotaMeter(period: .key, percent: 100, used: 0, limit: 0, label: "Key 限额")
            } else {
                let used = limit - remaining
                meter = QuotaMeter(period: .key, percent: used / limit * 100,
                                   used: used, limit: limit, label: "Key 限额")
            }
        default:
            throw QuotaError.invalidResponse
        }

        var wallets: [QuotaWallet]?
        if let credits {
            wallets = [try openRouterCredits(credits)]
        }
        return QuotaSummary(meters: [meter], wallets: wallets)
    }

    private static func openRouterCredits(_ data: Data) throws -> QuotaWallet {
        let response: OpenRouterCreditsResponse
        do { response = try JSONDecoder().decode(OpenRouterCreditsResponse.self, from: data) }
        catch { throw QuotaError.invalidResponse }
        let account = response.data
        guard account.totalCredits.isFinite, account.totalCredits >= 0,
              account.totalUsage.isFinite, account.totalUsage >= 0 else {
            throw QuotaError.invalidResponse
        }
        // 官方余额公式；活跃赠金字段不重复并入，也不标成 bonus。
        return QuotaWallet(currency: "USD", available: account.totalCredits - account.totalUsage)
    }

    private static func amount(_ string: String) -> Double? {
        guard let value = Double(string), value.isFinite else { return nil }
        return value
    }
}
