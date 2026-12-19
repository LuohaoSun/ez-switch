import Foundation

/// `UsageStore` 的远程模式实现：不打开任何数据库，把查询与清空转发给核心的
/// `POST /api/v1/usage/...`（核心侧由 `CoreUsageAPI.handle` 处理）。
///
/// 入口在 `UsageStore.swift` 里按 `remote != nil` 分流；此处只负责编解码与错误还原。
extension UsageStore {

    // MARK: - 转发

    func remoteSnapshot(from: Date, to: Date, grouping: UsageGrouping,
                        includeHourly: Bool) async throws -> UsageSnapshot {
        try await call(.snapshot, CoreUsageSnapshotRequest(from: from, to: to, grouping: grouping,
                                                           includeHourly: includeHourly))
    }

    func remotePerformanceSnapshot(from: Date, to: Date,
                                   grouping: UsageGrouping) async throws -> PerformanceSnapshot {
        try await call(.performance, CoreUsagePerformanceRequest(from: from, to: to, grouping: grouping))
    }

    func remoteTotals(from: Date, to: Date) async throws -> UsageTotals {
        let response: CoreUsageTotalsResponse = try await call(.totals, CoreUsageRangeRequest(from: from, to: to))
        return response.totals
    }

    func remoteExportCSV(from: Date, to: Date) async throws -> String {
        let response: CoreUsageCSVResponse = try await call(.exportCSV, CoreUsageRangeRequest(from: from, to: to))
        return response.csv
    }

    func remoteRecentMinutes(endingAt now: Date) async throws -> [Int: MinuteTotals] {
        let response: CoreUsageRecentMinutesResponse = try await call(.recentMinutes,
                                                                      CoreUsageRecentMinutesRequest(now: now))
        return response.totals
    }

    func remoteClear() async throws {
        let ack: CoreUsageAck = try await call(.clear, CoreUsageEmpty())
        guard ack.ok else { throw UsageStoreError.remote(message: "核心未确认清除用量") }
    }

    func remoteFlush() async throws {
        let ack: CoreUsageAck = try await call(.flush, CoreUsageEmpty())
        guard ack.ok else { throw UsageStoreError.remote(message: "核心未确认用量写入") }
    }

    // MARK: - 传输

    /// 发请求并解码。传输层自身的错误（含取消）原样抛出；
    /// 传输层不按状态码抛错时，响应体若是 `CoreUsageErrorBody` 则还原为对应错误。
    private func call<Request: Encodable, Response: Decodable>(_ route: CoreUsageRoute,
                                                               _ request: Request) async throws -> Response {
        guard let remote else {
            throw UsageStoreError.remote(message: "用量存储不是远程模式")
        }
        let body = try CoreUsageCodec.makeEncoder().encode(request)
        let data = try await remote(route.path, CoreUsageRoute.method, body)
        let decoder = CoreUsageCodec.makeDecoder()
        do {
            return try decoder.decode(Response.self, from: data)
        } catch {
            if let failure = try? decoder.decode(CoreUsageErrorBody.self, from: data) {
                throw failure.asError
            }
            throw UsageStoreError.remote(message: "核心返回了无法解析的用量响应")
        }
    }
}
