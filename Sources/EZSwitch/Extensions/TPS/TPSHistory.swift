import Foundation

/// 各模型独立估算。历史和当前请求只用供应商及模型 ID 匹配，路由切换后不沿用前一候选的速度。
private struct TPSModel: Hashable {
    let provider: String
    let model: String
}

/// 数据库队列更新历史，核心读帧时只取正在生成的模型。线程间不共享请求内容。
final class TPSHistory: @unchecked Sendable {
    typealias Sample = UsageStore.GenerationSample
    private let lock = NSLock()
    private var samples: [TPSModel: [Sample]] = [:]
    private var lastSweep: Date?
    private static let lifetime: TimeInterval = 24 * 3600
    private static let halfLife: TimeInterval = 15 * 60
    private static let limit = 100

    func start(_ store: UsageStore, now: Date) {
        store.loadGenerationHistory(endingAt: now, onChange: { [weak self] sample in
            self?.update(sample)
        }) { [weak self] result in
            guard let self, case .success(let history) = result else { return }
            let grouped = Dictionary(grouping: history) { TPSModel(provider: $0.provider, model: $0.model) }
            self.lock.withLock {
                self.samples = grouped
                self.lastSweep = now
            }
        }
    }

    func update(_ sample: Sample?) {
        lock.withLock {
            guard let sample else { samples.removeAll(); return }
            let key = TPSModel(provider: sample.provider, model: sample.model)
            var recent = samples[key] ?? []
            // 并发请求的落库顺序可能与完成时刻不同。
            let index = recent.lastIndex { $0.completedAt <= sample.completedAt }.map { $0 + 1 } ?? 0
            recent.insert(sample, at: index)
            if recent.count > Self.limit { recent.removeFirst(recent.count - Self.limit) }
            samples[key] = recent
        }
    }

    static func median(_ recent: [Sample], now: Date) -> Double? {
        let cutoff = now.addingTimeInterval(-lifetime)
        var weighted: [(rate: Double, weight: Double)] = []
        var total = 0.0
        for sample in recent where sample.completedAt >= cutoff && sample.completedAt <= now {
            let duration = sample.generationMS
            guard duration.isFinite, duration > 0, sample.output >= 2 else { continue }
            let rate = Double(sample.output) * 1000 / duration
            let weight = duration * exp2(sample.completedAt.timeIntervalSince(now) / halfLife)
            guard rate.isFinite, weight > 0 else { continue }
            weighted.append((rate, weight))
            total += weight
        }
        guard total.isFinite, total > 0 else { return nil }
        var sum = 0.0
        for item in weighted.sorted(by: { $0.rate < $1.rate }) {
            sum += item.weight
            if sum >= total / 2 { return item.rate }
        }
        return nil
    }

    func estimate(_ frame: ActivitySnapshot, now: Date) -> CoreLiveThroughput.Estimate {
        var counts: [TPSModel: Int] = [:]
        var result = CoreLiveThroughput.Estimate(outputTPS: 0, generating: 0, waiting: 0, stalled: 0, unrated: 0)
        for request in frame.requests where request.status == .inFlight || request.status == .receiving {
            guard let attempt = request.attempts.last, attempt.outcome == .pending,
                  let first = attempt.firstOutputMS else { result.waiting += 1; continue }
            let silence = (attempt.durationMS ?? request.elapsedMS) - max(0, attempt.lastOutputMS ?? first)
            if silence >= ActivityLimits.stallMS { result.stalled += 1; continue }
            result.generating += 1
            counts[TPSModel(provider: attempt.provider, model: attempt.model), default: 0] += 1
        }
        let history = lock.withLock {
            if let lastSweep, now.timeIntervalSince(lastSweep) >= 3600 {
                let cutoff = now.addingTimeInterval(-Self.lifetime)
                samples = samples.filter { ($0.value.last?.completedAt ?? .distantPast) >= cutoff }
                self.lastSweep = now
            }
            return counts.keys.map { ($0, samples[$0] ?? []) }
        }
        var total = 0.0
        for (key, recent) in history {
            let count = counts[key, default: 0]
            guard let rate = Self.median(recent, now: now) else { result.unrated += count; continue }
            total += Double(count) * rate
        }
        result.outputTPS = result.unrated == 0 && total.isFinite ? total : nil
        return result
    }
}

/// 旧核心没有速度字段。只使用同一快照内的近期记录，不访问前端账户的用量库。
enum TPSFallback {
    static func estimate(from snapshot: CoreLiveSnapshot?) -> CoreLiveThroughput.Estimate? {
        guard let snapshot, let live = snapshot.throughput, live.estimate == nil,
              live.concurrent == snapshot.activity.activeCount else { return nil }
        let history = TPSHistory()
        let frame = snapshot.activity
        let needed = Set(frame.requests.compactMap { request -> TPSModel? in
            guard request.endedAt == nil, let attempt = request.attempts.last,
                  attempt.outcome == .pending, attempt.firstOutputMS != nil else { return nil }
            return TPSModel(provider: attempt.provider, model: attempt.model)
        })
        if !needed.isEmpty {
            for request in frame.requests where request.status == .succeeded {
                guard let attempt = request.attempts.last, attempt.outcome == .success,
                      needed.contains(TPSModel(provider: attempt.provider, model: attempt.model)),
                      let code = attempt.statusCode, (200...299).contains(code),
                      let end = attempt.endedAt ?? request.endedAt, end <= frame.generatedAt,
                      let sample = UsageStore.GenerationSample(provider: attempt.provider, model: attempt.model,
                          completedAt: end, output: attempt.tokens.output, performance: attempt.performance) else { continue }
                history.update(sample)
            }
        }
        return history.estimate(frame, now: frame.generatedAt)
    }
}
