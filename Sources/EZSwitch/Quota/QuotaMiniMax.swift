import Foundation

/// Parses MiniMax's read-only M Plan usage reply from
/// `GET /backend/account/token_plan/remains_percent`.
///
/// Domestic (`api.minimax.cn`) and overseas (`api.minimax.io`) replies share
/// this shape. The endpoint, authentication and HTTP handling belong to the
/// caller; this parser only maps a successful reply to a `QuotaSummary`.
///
/// Official references:
/// https://platform.minimax.cn/docs/m-plan/usage-rules.md
/// https://platform.minimax.io/docs/m-plan/usage-rules.md
///
/// The API reports used and total quota percentages, not absolute amounts.
/// Only the percentage shown by the API is used: `used / total` gives the
/// `QuotaMeter.percent`, and `used`/`limit` remain unset. Status `1` is an
/// active window, `2` is exhausted (shown as 100%), and `3` means the window
/// does not apply and is omitted. Resets come from the millisecond epoch
/// `end_time` / `weekly_end_time` fields; `remains_time` is not converted
/// without a caller-supplied clock. Count fields are deliberately ignored.
///
/// Entries in `model_remains` are independent quota groups. Their raw names
/// are not copied into display labels. Unknown groups receive a positional
/// generic label, while `general` and the publicly observed `video` group get
/// stable Chinese labels. Duplicate meters for the same period and label are
/// rejected rather than merged, and any malformed, contradictory or unknown
/// status is reported as `QuotaError.invalidResponse`.
enum QuotaMiniMax {
    static func parse(_ data: Data) throws -> QuotaSummary {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let base = root["base_resp"] as? [String: Any],
              integer(base["status_code"]) == 0,
              let rows = root["model_remains"] as? [Any], !rows.isEmpty else {
            throw QuotaError.invalidResponse
        }

        var meters: [QuotaMeter] = []
        var seen = Set<String>()
        for (index, value) in rows.enumerated() {
            guard let row = value as? [String: Any],
                  let rawName = row["model_name"] as? String else {
                throw QuotaError.invalidResponse
            }
            let normalized = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalized.isEmpty else { throw QuotaError.invalidResponse }
            let group: String
            switch normalized {
            case "general": group = "通用"
            case "video": group = "视频"
            default: group = "分组 \(index + 1)"
            }

            for window in windows {
                guard let meter = try meter(
                    in: row, window: window, group: group
                ) else { continue }
                guard seen.insert(window.period.rawValue + "/" + (meter.label ?? "")).inserted else {
                    throw QuotaError.invalidResponse
                }
                meters.append(meter)
            }
        }
        guard !meters.isEmpty else { throw QuotaError.invalidResponse }
        return QuotaSummary(meters: meters)
    }

    private struct Window {
        let period: QuotaPeriod
        let status: String
        let used: String
        let total: String
        let reset: String
    }

    private static let windows = [
        Window(period: .rolling, status: "current_interval_status",
               used: "current_interval_used_percent", total: "current_interval_total_percent",
               reset: "end_time"),
        Window(period: .weekly, status: "current_weekly_status",
               used: "current_weekly_used_percent", total: "current_weekly_total_percent",
               reset: "weekly_end_time"),
    ]

    private static func meter(
        in row: [String: Any], window: Window, group: String
    ) throws -> QuotaMeter? {
        guard let status = integer(row[window.status]) else {
            throw QuotaError.invalidResponse
        }
        if status == 3 { return nil }
        guard status == 1 || status == 2,
              let used = percentage(row[window.used]),
              let total = percentage(row[window.total]),
              total > 0, used <= total,
              let resetsAt = milliseconds(row[window.reset]) else {
            throw QuotaError.invalidResponse
        }
        return QuotaMeter(
            period: window.period,
            percent: status == 2 ? 100 : used / total * 100,
            resetsAt: resetsAt,
            label: "\(group) · \(window.period.title)"
        )
    }

    /// MiniMax reports percentages as strings such as `"8%"` and `"100%"`.
    private static func percentage(_ value: Any?) -> Double? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix("%"),
              let number = Double(trimmed.dropLast()),
              number.isFinite, (0...100).contains(number) else {
            return nil
        }
        return number
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double.rounded() == double,
              let result = Int(exactly: double) else { return nil }
        return result
    }

    /// Reset times are Unix milliseconds, as documented for both regions.
    private static func milliseconds(_ value: Any?) -> Date? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let raw = number.doubleValue
        guard raw.isFinite, raw > 0, raw.rounded() == raw,
              raw <= 253_402_300_799_999 else { return nil }
        return Date(timeIntervalSince1970: raw / 1_000)
    }
}
