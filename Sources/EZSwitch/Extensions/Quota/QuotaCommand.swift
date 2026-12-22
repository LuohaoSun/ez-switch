import Foundation

/// Parses Command Code's read-only subscription billing replies.
///
/// The CLI reads the same two routes with its API key:
/// `GET https://api.commandcode.ai/alpha/billing/credits` and
/// `GET https://api.commandcode.ai/alpha/billing/subscriptions`.
///
/// Only fields that are actually present are used. In particular, the monthly
/// meter requires both the remaining monthly credits and the explicitly
/// reported monthly grant; a plan name is never used to infer a missing grant.
enum QuotaCommand {
    /// The usage endpoint reports the five-hour limit as a used amount and a
    /// cap. Only a positive cap yields the percentage required by `QuotaMeter`.
    private static func meter(
        _ key: String,
        in windowLimits: [String: Any]?,
        period: QuotaPeriod
    ) throws -> QuotaMeter? {
        guard let raw = windowLimits?[key], !(raw is NSNull) else { return nil }
        guard let window = raw as? [String: Any] else { throw QuotaError.invalidResponse }

        let used = try nonNegativeNumber(window["used"])
        let limit = try nonNegativeNumber(window["cap"])
        guard let used, let limit, limit > 0 else { return nil }

        return QuotaMeter(
            period: period,
            percent: min(100, max(0, used / limit * 100)),
            resetsAt: date(window["resetAt"]),
            used: used,
            limit: limit
        )
    }

    private struct SubscriptionInfo {
        let plan: String?
        let currentPeriodEnd: Date?
    }

    /// Subscription details are optional for this parser: a missing, refused,
    /// or malformed reply only drops the plan name and renewal date. The core
    /// billing data remains usable. No error text or account data from this
    /// optional reply reaches the returned summary or an error.
    private static func subscriptionInfo(_ data: Data?) -> SubscriptionInfo {
        let missing = SubscriptionInfo(plan: nil, currentPeriodEnd: nil)
        guard let data, let root = try? decodeObject(data) else { return missing }

        if let value = root["success"], !(value is NSNull) {
            guard let success = boolean(value), success else { return missing }
        }
        guard let raw = root["data"], !(raw is NSNull),
              let info = raw as? [String: Any] else { return missing }

        return SubscriptionInfo(
            plan: planName(info["planId"]),
            currentPeriodEnd: date(info["currentPeriodEnd"])
        )
    }

    /// Maps only the plan families documented in the public Command Code
    /// implementations. An unknown or malformed id is deliberately omitted
    /// rather than echoed back as an unverified display string.
    private static func planName(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        guard !normalized.isEmpty, normalized.count <= 80,
              normalized.unicodeScalars.allSatisfy({ scalar in
                  let code = Int(scalar.value)
                  return (48...57).contains(code)
                      || (97...122).contains(code)
                      || code == 45
              }) else { return nil }

        // Longest/most specific prefixes come first so that, for example,
        // `individual-pro-v1` is not mistaken for the newer Pro plan and
        // `individual-goat` is not mistaken for Go.
        let plans: [(prefix: String, name: String)] = [
            ("individual-provider", "Provider"),
            ("individual-pro-v1", "Pro"),
            ("individual-goat", "GOAT"),
            ("individual-ultra", "Ultra"),
            ("individual-max", "Max"),
            ("individual-pro", "Pro"),
            ("individual-go", "Go"),
            ("teams-pro", "Teams Pro"),
        ]
        for plan in plans where normalized == plan.prefix || normalized.hasPrefix(plan.prefix + "-") {
            return plan.name
        }
        return nil
    }

    static func parse(credits: Data, subscriptions: Data?) throws -> QuotaSummary {
        let root = try decodeObject(credits)
        guard let rawCredits = root["credits"], !(rawCredits is NSNull),
              let creditInfo = rawCredits as? [String: Any] else {
            throw QuotaError.invalidResponse
        }

        let windowLimits: [String: Any]?
        if let raw = root["windowLimits"], !(raw is NSNull) {
            guard let windows = raw as? [String: Any] else { throw QuotaError.invalidResponse }
            windowLimits = windows
        } else {
            windowLimits = nil
        }

        // The quota fields are dollars/credits as reported by the endpoint.
        // Numeric strings occur in real replies, so both JSON numbers and
        // finite numeric strings are accepted. Missing values stay missing.
        let monthlyRemaining = try nonNegativeNumber(creditInfo["monthlyCredits"])
        let monthlyGrant = try nonNegativeNumber(creditInfo["monthlyCreditsGranted"])
        let purchasedBalance = try nonNegativeNumber(creditInfo["purchasedCredits"])

        let subscription = subscriptionInfo(subscriptions)
        let plan = subscription.plan ?? planName(creditInfo["planId"])

        var meters: [QuotaMeter] = []
        if let rolling = try meter("fiveHour", in: windowLimits, period: .rolling) {
            meters.append(rolling)
        }
        if let weekly = try meter("weekly", in: windowLimits, period: .weekly) {
            meters.append(weekly)
        }
        // `monthlyCredits` alone is only a remainder. A percentage is derived
        // solely when the reply also gives its positive grant explicitly.
        if let remaining = monthlyRemaining, let grant = monthlyGrant, grant > 0 {
            let used = max(0, grant - remaining)
            meters.append(QuotaMeter(
                period: .monthly,
                percent: min(100, max(0, used / grant * 100)),
                resetsAt: subscription.currentPeriodEnd,
                used: used,
                limit: grant
            ))
        }

        let summary = QuotaSummary(
            plan: plan,
            meters: meters,
            balance: purchasedBalance,
            renewsAt: subscription.currentPeriodEnd
        )

        // A successfully decoded dictionary with no usable billing field is
        // still not a quota response (for example an error envelope that
        // happens to be valid JSON). Never surface its contents as a summary.
        guard plan != nil || purchasedBalance != nil || !meters.isEmpty else {
            throw QuotaError.invalidResponse
        }
        return summary
    }

    // MARK: - Untrusted JSON helpers

    private static func decodeObject(_ data: Data) throws -> [String: Any] {
        let value: Any
        do {
            value = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw QuotaError.invalidResponse
        }
        guard let object = value as? [String: Any] else { throw QuotaError.invalidResponse }
        return object
    }

    private static func boolean(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func number(_ value: Any?) throws -> Double? {
        guard let value, !(value is NSNull) else { return nil }
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else {
                throw QuotaError.invalidResponse
            }
            let result = number.doubleValue
            guard result.isFinite else { throw QuotaError.invalidResponse }
            return result
        }
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let result = Double(trimmed), result.isFinite else {
                throw QuotaError.invalidResponse
            }
            return result
        }
        throw QuotaError.invalidResponse
    }

    private static func nonNegativeNumber(_ value: Any?) throws -> Double? {
        guard let result = try number(value) else { return nil }
        guard result >= 0 else { throw QuotaError.invalidResponse }
        return result
    }

    /// The reset fields are Unix milliseconds in current replies; public
    /// implementations also handle seconds and RFC 3339 strings. Zero or an
    /// unusable timestamp means "no reset time shown", not an epoch date.
    private static func date(_ value: Any?) -> Date? {
        guard let value, !(value is NSNull) else { return nil }
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            return date(epoch: number.doubleValue)
        }
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let epoch = Double(trimmed), epoch.isFinite {
                return date(epoch: epoch)
            }
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let parsed = fractional.date(from: trimmed) { return parsed }
            let whole = ISO8601DateFormatter()
            whole.formatOptions = [.withInternetDateTime]
            return whole.date(from: trimmed)
        }
        return nil
    }

    private static func date(epoch: Double) -> Date? {
        guard epoch.isFinite, epoch > 0 else { return nil }
        // Current Unix seconds are ~1.8e9 and milliseconds ~1.8e12. Keep the
        // same split at 1e12 that the public implementations use.
        let seconds = epoch < 1_000_000_000_000 ? epoch : epoch / 1_000
        guard seconds.isFinite, seconds <= 253_402_300_799 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}
