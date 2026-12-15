import Foundation

/// 只保存最近 60 个已结束的自然分钟和当前分钟的计数。所有视图共享同一条时间线。
final class ActivityThroughput: @unchecked Sendable {
    // 停用时撤下计数器。旧流即使仍有回调也只会写入旧实例。
    private static let monitorLock = NSLock()
    private static var active: ActivityThroughput?
    static var current: ActivityThroughput? {
        get { monitorLock.withLock { active } }
        set { monitorLock.withLock { active = newValue } }
    }
    static let window = 60
    static func minute(at date: Date = Date()) -> Int { Int(floor(date.timeIntervalSince1970 / 60)) }

    struct Sample: Equatable, Sendable {
        let minute: Int
        var input = 0
        var output = 0.0
        var sent = 0
        var received = 0
        var hasTraffic = false

        var uploadRate: Double { Double(sent) / 60 }
        var downloadRate: Double { Double(received) / 60 }
    }

    private let lock = NSLock()
    let startMinute: Int
    private var ring = (0...window).map { Sample(minute: -1 - $0) }
    private var seconds = Array(repeating: (time: -1, value: UsageStore.SecondTotals()), count: 61)

    // 保存当前秒和之前 60 个完整秒。迟到的上报及校准按原事件时间写入。
    func addSecond(_ second: Int, input: Double = 0, output: Double = 0) {
        guard second >= 0 else { return }
        lock.withLock {
            let i = second % seconds.count
            guard seconds[i].time <= second else { return }
            if seconds[i].time != second { seconds[i] = (second, .init()) }
            seconds[i].value.input += input
            seconds[i].value.output = max(0, seconds[i].value.output + output)
        }
    }

    func rolling(endingAt second: Int) -> UsageStore.SecondTotals {
        lock.withLock {
            seconds.reduce(into: UsageStore.SecondTotals()) { sum, bucket in
                guard (second - 60..<second).contains(bucket.time) else { return }
                sum.input += bucket.value.input
                sum.output += bucket.value.output
            }
        }
    }

    init(startMinute: Int = ActivityThroughput.minute()) { self.startMinute = startMinute }

    func seed(_ history: [Int: UsageStore.MinuteTotals]) {
        for (minute, totals) in history {
            add(sent: totals.sent ?? 0, received: totals.received ?? 0, input: totals.input,
                output: totals.output, at: minute, measured: totals.sent != nil && totals.received != nil)
            for (second, value) in totals.seconds {
                addSecond(second, input: value.input, output: value.output)
            }
        }
    }

    func add(sent: Int = 0, received: Int = 0, input: Int = 0, output: Double = 0,
             at minute: Int = ActivityThroughput.minute(), measured: Bool = false) {
        guard minute >= 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        let index = minute % ring.count
        guard ring[index].minute <= minute else { return }
        if ring[index].minute != minute { ring[index] = Sample(minute: minute) }
        ring[index].sent += sent
        ring[index].received += received
        if measured || sent > 0 || received > 0 { ring[index].hasTraffic = true }
        ring[index].input += min(max(input, 0), Int.max - ring[index].input)
        ring[index].output = max(0, ring[index].output + output)
    }

    /// 上游用量可能到结束才上报。输入归入尝试开始的分钟，非流式输出归入完成分钟。
    /// 已有有效事件的流由 Stream 负责，避免在结算时重复累加。
    func recordUsage(_ tokens: UsageTokens, started: Date, performance: UsagePerformance?,
                     ended: Date = Date()) {
        let now = Self.minute(at: ended)
        let start = Self.minute(at: started)
        if let input = tokens.input, input > 0, (now - Self.window...now).contains(start) {
            add(input: input, at: start)
            addSecond(Int(started.timeIntervalSince1970), input: Double(input))
        }
        if let output = tokens.output, output > 0, (performance?.outputDeltaCount ?? 0) == 0 {
            add(output: Double(output), at: now)
            addSecond(Int(ended.timeIntervalSince1970), output: Double(output))
        }
    }

    func snapshot(at now: Int = ActivityThroughput.minute()) -> [Sample] {
        lock.lock()
        defer { lock.unlock() }
        return ((now - Self.window)..<now).map { minute in
            guard minute >= 0 else { return Sample(minute: minute) }
            let value = ring[minute % ring.count]
            var sample = value.minute == minute ? value : Sample(minute: minute)
            if minute >= startMinute { sample.hasTraffic = true }
            return sample
        }
    }

    /// 以有效输出事件估算进行中流量，结束后按各分钟的事件数分配整次输出量。
    struct Stream: StreamOutputObserver {
        private let monitor: ActivityThroughput
        private var buckets: [Int: Int] = [:]
        private var recent: [Int: Int] = [:]
        private var total = 0

        init(monitor: ActivityThroughput) { self.monitor = monitor }

        mutating func observe(cumulative: Int) { observe(cumulative: cumulative, second: Int(Date().timeIntervalSince1970)) }
        func calibrate(output: Int?) { calibrate(output: output, second: Int(Date().timeIntervalSince1970)) }

        mutating func observe(cumulative: Int, second: Int) {
            guard cumulative > total else { return }
            let minute = second / 60
            let count = cumulative - total
            total = cumulative
            if recent[second] == nil { recent = recent.filter { $0.key >= second - 60 } }
            recent[second, default: 0] += count
            monitor.addSecond(second, output: Double(count))
            if buckets[minute] == nil, buckets.count >= ActivityThroughput.window {
                buckets = buckets.filter { $0.key >= minute - ActivityThroughput.window }
            }
            buckets[minute, default: 0] += count
            monitor.add(output: Double(count), at: minute)
        }

        func calibrate(output: Int?, second: Int) {
            guard let output, output >= 0, total > 0, output != total else { return }
            let correction = Double(output) / Double(total) - 1
            for (time, events) in recent where time >= second - 60 {
                monitor.addSecond(time, output: Double(events) * correction)
            }
            let now = second / 60
            for (minute, events) in buckets where minute >= now - ActivityThroughput.window {
                monitor.add(output: Double(events) * correction, at: minute)
            }
        }
    }
}
