import Foundation

/// 一次 HTTP 事务在发送前、发送中和首响应前的计时。只保留时间，不持有请求或响应。
struct HTTPTransactionTiming: Sendable {
    let requestStart: Date
    let requestEnd: Date
    let responseStart: Date
    let connectionMS: Double

    init?(requestStart: Date?, requestEnd: Date?, responseStart: Date?, reused: Bool,
          dnsStart: Date?, dnsEnd: Date?, connectStart: Date?, connectEnd: Date?) {
        guard let requestStart, let requestEnd, let responseStart,
              requestStart <= requestEnd, requestEnd <= responseStart else { return nil }
        self.requestStart = requestStart
        self.requestEnd = requestEnd
        self.responseStart = responseStart

        // TLS 已包含在 connect 区间中。只算 DNS 与 connect 的并集，不把连接池等待算作建连。
        if reused {
            connectionMS = 0
        } else {
            guard let connectStart, let connectEnd,
                  connectStart <= connectEnd, connectEnd <= requestStart else { return nil }
            var seconds = connectEnd.timeIntervalSince(connectStart)
            if dnsStart != nil || dnsEnd != nil {
                guard let dnsStart, let dnsEnd, dnsStart <= dnsEnd, dnsEnd <= requestStart else { return nil }
                let overlap = min(dnsEnd, connectEnd).timeIntervalSince(max(dnsStart, connectStart))
                seconds += dnsEnd.timeIntervalSince(dnsStart) - max(0, overlap)
            }
            connectionMS = seconds * 1000
        }
    }

    func breakdown(attemptStart: Date, ttftMS: Double) -> TTFTBreakdown? {
        let result = TTFTBreakdown(
            preparationMS: requestStart.timeIntervalSince(attemptStart) * 1000 - connectionMS,
            connectionMS: connectionMS,
            uploadMS: requestEnd.timeIntervalSince(requestStart) * 1000,
            responseWaitMS: responseStart.timeIntervalSince(requestEnd) * 1000,
            firstOutputMS: ttftMS - responseStart.timeIntervalSince(attemptStart) * 1000
        )
        return result.validated(for: ttftMS)
    }
}

/// URLSession 在 didComplete 之前回调任务指标。流结束后只读一次，无需阻塞首包或转发。
final class UpstreamTiming: @unchecked Sendable {
    private let lock = NSLock()
    private var transaction: HTTPTransactionTiming?
    // URLSession 给的是绝对日期，解析器使用单调时钟。在创建本次任务时对齐两种时钟。
    private let anchorDate = Date()
    private let anchorTime = DispatchTime.now()

    /// URLSession 可在实际发送 POST 前追加本地缓存查询。它不产生网络耗时，
    /// 其等待仍在准备阶段。多次网络传输、重定向、推送和缓存响应不能按一次传输拆分。
    static func singleNetworkLoad<T>(_ transactions: [T], redirects: Int,
                                     fetchType: (T) -> URLSessionTaskMetrics.ResourceFetchType) -> T? {
        guard redirects == 0, let last = transactions.last, fetchType(last) == .networkLoad,
              transactions.dropLast().allSatisfy({ fetchType($0) == .localCache }) else { return nil }
        return last
    }

    func collect(_ metrics: URLSessionTaskMetrics) {
        guard let m = Self.singleNetworkLoad(metrics.transactionMetrics, redirects: metrics.redirectCount,
                                             fetchType: \.resourceFetchType) else { return }
        let value = HTTPTransactionTiming(requestStart: m.requestStartDate, requestEnd: m.requestEndDate,
                                          responseStart: m.responseStartDate, reused: m.isReusedConnection,
                                          dnsStart: m.domainLookupStartDate, dnsEnd: m.domainLookupEndDate,
                                          connectStart: m.connectStartDate, connectEnd: m.connectEndDate)
        lock.lock()
        transaction = value
        lock.unlock()
    }

    func breakdown(attemptStart: DispatchTime?, ttftMS: Double?) -> TTFTBreakdown? {
        guard let attemptStart, let ttftMS, attemptStart <= anchorTime else { return nil }
        let offset = Double(anchorTime.uptimeNanoseconds - attemptStart.uptimeNanoseconds) / 1e9
        lock.lock()
        defer { lock.unlock() }
        return transaction?.breakdown(attemptStart: anchorDate.addingTimeInterval(-offset), ttftMS: ttftMS)
    }
}
