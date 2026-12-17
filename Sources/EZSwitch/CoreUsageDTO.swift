import Foundation

// 用量远程化的线上协议（前端 UsageStore(remote:) ⇄ 核心 CoreUsageAPI）。
//
// 约定：
// - 全部为 `POST /api/v1/usage/<name>`，请求/响应均为 JSON。
// - `Date` 一律编码为 epoch 秒（Double）；非有限浮点以字符串编码，往返不丢值。
// - 成功响应是裸 DTO；失败响应是 `CoreUsageErrorBody`（核心用 `CoreUsageAPI.errorResponse` 生成）。
// - 载荷只有聚合数据、时间区间与 CSV 文本，不含 prompt、响应正文或密钥。

/// 用量接口路由；前端与核心共用这一份，避免路径字符串两边漂移。
enum CoreUsageRoute: String, CaseIterable, Sendable {
    case snapshot
    case performance
    case totals
    case exportCSV = "export-csv"
    case recentMinutes = "recent-minutes"
    case clear
    case flush

    static let pathPrefix = "/api/v1/usage/"
    /// 全部接口都是 POST。
    static let method = "POST"

    var path: String { Self.pathPrefix + rawValue }

    /// 宽容解析：忽略查询串与结尾斜杠；前缀或名称不符返回 nil。
    init?(path: String) {
        var trimmed = Substring(path)
        if let query = trimmed.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            trimmed = trimmed[..<query]
        }
        while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed = trimmed.dropLast() }
        guard trimmed.hasPrefix(Self.pathPrefix),
              let route = Self(rawValue: String(trimmed.dropFirst(Self.pathPrefix.count))) else { return nil }
        self = route
    }
}

enum CoreUsageCodec {
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf",
                                                                      negativeInfinity: "-inf", nan: "nan")
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf",
                                                                        negativeInfinity: "-inf", nan: "nan")
        return decoder
    }
}

// MARK: - 请求

/// `[from, to)` 半开区间，用于 totals / export-csv。
struct CoreUsageRangeRequest: Codable, Equatable, Sendable {
    var from: Date
    var to: Date
}

struct CoreUsageSnapshotRequest: Codable, Equatable, Sendable {
    var from: Date
    var to: Date
    var grouping: UsageGrouping
    var includeHourly: Bool

    init(from: Date, to: Date, grouping: UsageGrouping, includeHourly: Bool = false) {
        self.from = from
        self.to = to
        self.grouping = grouping
        self.includeHourly = includeHourly
    }

    /// `grouping` 缺省按路由、`includeHourly` 缺省 false，便于其他客户端手写请求。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        from = try container.decode(Date.self, forKey: .from)
        to = try container.decode(Date.self, forKey: .to)
        grouping = try container.decodeIfPresent(UsageGrouping.self, forKey: .grouping) ?? .route
        includeHourly = try container.decodeIfPresent(Bool.self, forKey: .includeHourly) ?? false
    }
}

struct CoreUsagePerformanceRequest: Codable, Equatable, Sendable {
    var from: Date
    var to: Date
    var grouping: UsageGrouping

    init(from: Date, to: Date, grouping: UsageGrouping) {
        self.from = from
        self.to = to
        self.grouping = grouping
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        from = try container.decode(Date.self, forKey: .from)
        to = try container.decode(Date.self, forKey: .to)
        grouping = try container.decodeIfPresent(UsageGrouping.self, forKey: .grouping) ?? .model
    }
}

struct CoreUsageRecentMinutesRequest: Codable, Equatable, Sendable {
    var now: Date
}

/// `clear` / `flush` 没有参数；接受空 body 或 `{}`。
struct CoreUsageEmpty: Codable, Equatable, Sendable {}

/// `clear` / `flush` 的成功确认：`{"ok":true}`。必须带 `ok`，错误体不会被误读成成功。
struct CoreUsageAck: Codable, Equatable, Sendable {
    var ok: Bool
}

// MARK: - 响应

struct CoreUsageTotalsResponse: Codable, Equatable, Sendable {
    var totals: UsageTotals
}

struct CoreUsageCSVResponse: Codable, Equatable, Sendable {
    var csv: String
}

/// `UsageStore.loadRecentMinutes` 的线上形态。`[Int: X]` 的 JSON 键编码在各 Foundation 版本间不稳定，
/// 故用显式数组。
struct CoreUsageRecentMinutesResponse: Codable, Equatable, Sendable {
    struct Second: Codable, Equatable, Sendable {
        var second: Int
        var input: Double
        var output: Double
    }

    struct Minute: Codable, Equatable, Sendable {
        var minute: Int
        var input: Int
        var output: Double
        var seconds: [Second]
    }

    var minutes: [Minute]

    init(_ totals: [Int: UsageStore.MinuteTotals]) {
        minutes = totals.keys.sorted().map { key in
            let value = totals[key] ?? UsageStore.MinuteTotals()
            return Minute(minute: key, input: value.input, output: value.output,
                          seconds: value.seconds.keys.sorted().map { second in
                              let item = value.seconds[second] ?? UsageStore.SecondTotals()
                              return Second(second: second, input: item.input, output: item.output)
                          })
        }
    }

    var totals: [Int: UsageStore.MinuteTotals] {
        var result: [Int: UsageStore.MinuteTotals] = [:]
        for minute in minutes {
            var value = UsageStore.MinuteTotals()
            value.input = minute.input
            value.output = minute.output
            for second in minute.seconds {
                value.seconds[second.second] = UsageStore.SecondTotals(input: second.input, output: second.output)
            }
            result[minute.minute] = value
        }
        return result
    }
}

// MARK: - 错误

/// 核心的路由层错误（非存储错误）。
enum CoreUsageAPIError: Error, LocalizedError, Equatable {
    case notFound(path: String)
    case badRequest(String)

    var errorDescription: String? {
        switch self {
        case .notFound(let path): return "未知的用量接口：\(path)"
        case .badRequest(let message): return "用量请求无效：\(message)"
        }
    }
}

/// 失败响应体：`{"error": {"code": "...", "message": "..."}}`。
/// 存储错误带上结构化字段，前端可还原成与本地模式相同的 `UsageStoreError`。
struct CoreUsageErrorBody: Codable, Equatable, Sendable {
    struct Payload: Codable, Equatable, Sendable {
        var code: String
        var message: String
        var sqliteCode: Int32? = nil
        var found: Int32? = nil
        var supported: Int32? = nil
    }

    var error: Payload

    /// 还原为本地错误；未知 code 归为 `.remote`。
    var asError: Error {
        switch error.code {
        case "open_failed":
            return UsageStoreError.openFailed(code: error.sqliteCode ?? 0, message: error.message)
        case "future_schema":
            if let found = error.found, let supported = error.supported {
                return UsageStoreError.futureSchema(found: found, supported: supported)
            }
        case "sqlite":
            return UsageStoreError.sqlite(message: error.message, code: error.sqliteCode ?? 0)
        case "not_found":
            return CoreUsageAPIError.notFound(path: error.message)
        case "bad_request":
            return CoreUsageAPIError.badRequest(error.message)
        default:
            break
        }
        return UsageStoreError.remote(message: error.message)
    }
}
