import Foundation // Coding Plan parser: percentage is used; CREDIT_LIMIT replaces TOKENS_LIMIT.
enum QuotaCoding {
    private enum Window: Hashable { case rolling, weekly, tool, monthlyTotal, monthlyCode }
    private static let labels: [Window: String] = [.tool: "工具月额度", .monthlyTotal: "月总额度", .monthlyCode: "编码月额度"]
    static func glm(_ data: Data) throws -> QuotaSummary {
        let root = try object(data)
        guard root["success"] as? Bool == true, try integer(root["code"]) == 200,
              let info = root["data"] as? [String: Any],
              let rawLimits = info["limits"] as? [Any] else { throw QuotaError.invalidResponse }
        var found: [Window: (priority: Int, meter: QuotaMeter)] = [:]
        for raw in rawLimits {
            guard let item = raw as? [String: Any], let type = item["type"] as? String,
                  ["TOKENS_LIMIT", "CREDIT_LIMIT", "TIME_LIMIT"].contains(type),
                  let window = try glmWindow(type: type, item: item) else { continue }
            let priority = type == "CREDIT_LIMIT" ? 2 : 1
            guard (found[window]?.priority ?? 0) < priority else { continue }
            guard let percentage = try number(item["percentage"]), (0...100).contains(percentage) else {
                throw QuotaError.invalidResponse
            }
            let meter = self.meter(window, percent: percentage,
                resetsAt: timestamp(item["nextResetTime"]), used: try nonNegative(item["currentValue"]),
                limit: try nonNegative(item["usage"]))
            found[window] = (priority, meter)
        }
        let meters = [Window.rolling, .weekly, .tool].compactMap { found[$0]?.meter }
        let plan = planName(info["level"])
        guard plan != nil || !meters.isEmpty else { throw QuotaError.invalidResponse }
        return QuotaSummary(plan: plan, meters: meters)
    }
    static func kimi(_ data: Data) throws -> QuotaSummary {
        let root = try object(data)
        var usages: [String: Any] = [:]
        if let raw = root["usages"], !(raw is NSNull) {
            guard let value = raw as? [String: Any] else { throw QuotaError.invalidResponse }
            usages = value
        }
        var found: [Window: QuotaMeter] = [:]
        let current: [(String, Window)] = [
            ("limit_5h", .rolling), ("limit_7d", .weekly),
            ("limit_month_total", .monthlyTotal), ("limit_month_code", .monthlyCode),
        ]
        for (key, window) in current {
            guard let raw = usages[key], !(raw is NSNull) else { continue }
            guard let entry = raw as? [String: Any],
                  let ratio = try number(entry["used_ratio"]),
                  (0...1).contains(ratio) else { throw QuotaError.invalidResponse }
            found[window] = meter(window, percent: ratio * 100, resetsAt: iso(entry["reset_time"]))
        }
        if found[.rolling] == nil { found[.rolling] = try legacyFiveHour(root["limits"]) }
        let hasCurrentMonthly = found[.monthlyTotal] != nil || found[.monthlyCode] != nil
        if found[.weekly] == nil && !hasCurrentMonthly,
           let raw = root["usage"], !(raw is NSNull) {
            guard let detail = raw as? [String: Any] else { throw QuotaError.invalidResponse }
            found[.weekly] = try legacyMeter(detail, window: .weekly)
        }
        let meters = [Window.rolling, .weekly, .monthlyTotal, .monthlyCode].compactMap { found[$0] }
        guard !meters.isEmpty else { throw QuotaError.invalidResponse }
        return QuotaSummary(meters: meters)
    }
    private static func glmWindow(type: String, item: [String: Any]) throws -> Window? {
        let unit = try integer(item["unit"])
        let count = try integer(item["number"])
        switch type {
        case "TIME_LIMIT":
            return unit == 5 && (count == nil || count == 1) ? .tool : nil
        case "TOKENS_LIMIT", "CREDIT_LIMIT":
            if unit == 3 && (count == nil || count == 5) { return .rolling }
            if unit == 6 && (count == nil || count == 1) { return .weekly }
            return nil
        default: return nil
        }
    }
    private static func legacyFiveHour(_ raw: Any?) throws -> QuotaMeter? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let rows = raw as? [Any] else { throw QuotaError.invalidResponse }
        for case let row as [String: Any] in rows {
            guard let window = row["window"] as? [String: Any],
                  try integer(window["duration"]) == 300,
                  window["timeUnit"] as? String == "TIME_UNIT_MINUTE" else { continue }
            let detail: [String: Any]
            if let rawDetail = row["detail"], !(rawDetail is NSNull) {
                guard let value = rawDetail as? [String: Any] else { throw QuotaError.invalidResponse }
                detail = value
            } else { detail = row }
            if let meter = try legacyMeter(detail, window: .rolling) { return meter }
        }
        return nil
    }
    private static func legacyMeter(_ detail: [String: Any], window: Window) throws -> QuotaMeter? {
        guard let limit = try nonNegative(detail["limit"]), limit > 0 else { return nil }
        var used = try nonNegative(detail["used"])
        if used == nil, let remaining = try nonNegative(detail["remaining"]) {
            used = max(0, limit - remaining)
        }
        guard let used else { return nil }
        return meter(window, percent: min(100, max(0, used / limit * 100)),
                     resetsAt: iso(detail["resetTime"] ?? detail["reset_time"]), used: used, limit: limit)
    }
    private static func meter(_ window: Window, percent: Double, resetsAt: Date? = nil,
                              used: Double? = nil, limit: Double? = nil) -> QuotaMeter {
        let period: QuotaPeriod = window == .rolling ? .rolling : window == .weekly ? .weekly : .other
        return QuotaMeter(period: period, percent: percent, resetsAt: resetsAt,
                          used: used, limit: limit, label: labels[window])
    }
    private static func planName(_ raw: Any?) -> String? {
        guard let raw = raw as? String else { return nil }
        return ["lite": "Lite", "pro": "Pro", "max": "Max"][raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }
    private static func object(_ data: Data) throws -> [String: Any] {
        guard let value = try? JSONSerialization.jsonObject(with: data, options: []),
              let object = value as? [String: Any] else { throw QuotaError.invalidResponse }
        return object
    }
    private static func number(_ raw: Any?) throws -> Double? {
        guard let raw, !(raw is NSNull) else { return nil }
        if let value = raw as? NSNumber {
            guard CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else {
                throw QuotaError.invalidResponse
            }
            return value.doubleValue
        }
        if let text = raw as? String,
           let value = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)), value.isFinite {
            return value
        }
        throw QuotaError.invalidResponse
    }
    private static func integer(_ raw: Any?) throws -> Int? {
        guard let value = try number(raw) else { return nil }
        guard let integer = Int(exactly: value) else { throw QuotaError.invalidResponse }
        return integer
    }
    private static func nonNegative(_ raw: Any?) throws -> Double? {
        guard let value = try number(raw) else { return nil }
        guard value >= 0 else { throw QuotaError.invalidResponse }
        return value
    }
    private static func timestamp(_ raw: Any?) -> Date? {
        guard let milliseconds = try? number(raw), milliseconds > 0,
              milliseconds <= 253_402_300_799_000 else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1000)
    }
    private static func iso(_ raw: Any?) -> Date? {
        guard let raw = raw as? String else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}
