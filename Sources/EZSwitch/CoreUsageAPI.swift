import Foundation

/// 核心侧的用量接口：把前端 `UsageStore(remote:)` 发来的 `POST /api/v1/usage/...` 请求
/// 交给独占 SQLite 的本地 `UsageStore` 执行，返回 JSON。
///
/// 核心的 HTTP 层只需做三件事：
/// 1. 对 `CoreUsageRoute.pathPrefix` 下、方法为 POST 的请求调用 `handle`，成功返回 200 + 响应体；
/// 2. 捕获错误后用 `errorResponse(for:)` 得到状态码与 JSON 错误体；
/// 3. 订阅 `UsageStore.didChangeNotification`，向前端 SSE 推送「用量已变更」（不携带数据）。
@MainActor
enum CoreUsageAPI {
    /// 全部可用路径，供核心注册路由或做白名单。
    nonisolated static var paths: [String] { CoreUsageRoute.allCases.map(\.path) }

    /// 路径是否属于用量接口（忽略查询串与结尾斜杠）。
    nonisolated static func handles(path: String) -> Bool { CoreUsageRoute(path: path) != nil }

    /// 处理一次请求。`path` 为 URL path（可带查询串）；`body` 为原始 JSON（`clear`/`flush` 可为空）。
    /// 不吞错误：存储错误按原样抛出，路由层错误抛 `CoreUsageAPIError`。
    static func handle(path: String, body: Data, store: UsageStore) async throws -> Data {
        guard let route = CoreUsageRoute(path: path) else {
            throw CoreUsageAPIError.notFound(path: path)
        }
        switch route {
        case .snapshot:
            let request = try decode(CoreUsageSnapshotRequest.self, from: body)
            try validate(request.from, request.to)
            return try encode(await store.snapshot(from: request.from, to: request.to,
                                                   grouping: request.grouping,
                                                   includeHourly: request.includeHourly))
        case .performance:
            let request = try decode(CoreUsagePerformanceRequest.self, from: body)
            try validate(request.from, request.to)
            return try encode(await store.performanceSnapshot(from: request.from, to: request.to,
                                                              grouping: request.grouping))
        case .totals:
            let request = try decode(CoreUsageRangeRequest.self, from: body)
            try validate(request.from, request.to)
            return try encode(CoreUsageTotalsResponse(totals: try await store.totals(from: request.from,
                                                                                    to: request.to)))
        case .exportCSV:
            let request = try decode(CoreUsageRangeRequest.self, from: body)
            try validate(request.from, request.to)
            return try encode(CoreUsageCSVResponse(csv: try await store.exportCSV(from: request.from,
                                                                                  to: request.to)))
        case .recentMinutes:
            let request = try decode(CoreUsageRecentMinutesRequest.self, from: body)
            try validate(request.now)
            let minutes = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[Int: UsageStore.MinuteTotals], Error>) in
                store.loadRecentMinutes(endingAt: request.now) { continuation.resume(with: $0) }
            }
            return try encode(CoreUsageRecentMinutesResponse(minutes))
        case .clear:
            try requireEmptyOrObject(body)
            try await store.clear()
            return try encode(CoreUsageAck(ok: true))
        case .flush:
            try requireEmptyOrObject(body)
            try await store.flush()
            return try encode(CoreUsageAck(ok: true))
        }
    }

    /// 把 `handle` 抛出的错误转成 HTTP 状态码与 JSON 错误体，前端据此还原错误类型。
    nonisolated static func errorResponse(for error: Error) -> (status: Int, body: Data) {
        let status: Int
        let payload: CoreUsageErrorBody.Payload
        switch error {
        case CoreUsageAPIError.notFound(let path):
            status = 404
            payload = .init(code: "not_found", message: path)
        case CoreUsageAPIError.badRequest(let message):
            status = 400
            payload = .init(code: "bad_request", message: message)
        case UsageStoreError.openFailed(let code, let message):
            status = 503
            payload = .init(code: "open_failed", message: message, sqliteCode: code)
        case UsageStoreError.futureSchema(let found, let supported):
            status = 503
            payload = .init(code: "future_schema", message: error.localizedDescription,
                            found: found, supported: supported)
        case UsageStoreError.sqlite(let message, let code):
            status = 500
            payload = .init(code: "sqlite", message: message, sqliteCode: code)
        default:
            status = 500
            payload = .init(code: "internal", message: error.localizedDescription)
        }
        let body = (try? CoreUsageCodec.makeEncoder().encode(CoreUsageErrorBody(error: payload)))
            ?? Data(#"{"error":{"code":"internal","message":"encode failed"}}"#.utf8)
        return (status, body)
    }

    // MARK: - 编解码与校验

    private static func decode<T: Decodable>(_ type: T.Type, from body: Data) throws -> T {
        do {
            return try CoreUsageCodec.makeDecoder().decode(type, from: body)
        } catch {
            throw CoreUsageAPIError.badRequest("无法解析请求体")
        }
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        try CoreUsageCodec.makeEncoder().encode(value)
    }

    private static func validate(_ dates: Date...) throws {
        guard dates.allSatisfy({ $0.timeIntervalSince1970.isFinite }) else {
            throw CoreUsageAPIError.badRequest("时间必须是有限数值")
        }
    }

    private static func requireEmptyOrObject(_ body: Data) throws {
        guard !body.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) else { return }
        _ = try decode(CoreUsageEmpty.self, from: body)
    }
}
