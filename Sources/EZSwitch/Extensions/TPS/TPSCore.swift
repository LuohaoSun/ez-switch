import Foundation

// 核心侧吞吐采样：不依赖 AppKit / SwiftUI，不创建任何界面。
// 只要核心调用了 `TPSCore.start`，流式输出与用量上报就会持续写入 `ActivityThroughput`，
// 与菜单栏监控是否显示（前端偏好）无关。前端只读核心快照的镜像（见 TPSExtension.swift）。

@MainActor
final class TPSMonitor {
    let meter: ActivityThroughput
    let history = TPSHistory()
    private(set) var samples: [ActivityThroughput.Sample] = []
    private(set) var rolling: UsageStore.SecondTotals?
    private(set) var concurrent = 0
    private(set) var historyError = false
    private var restoring = false

    init(meter: ActivityThroughput = ActivityThroughput()) { self.meter = meter }

    func updateConcurrency(from activity: ActivityStore = .shared) {
        concurrent = activity.activeCount
    }

    func live(frame: ActivitySnapshot, now: Date) -> CoreLiveThroughput {
        concurrent = frame.activeCount
        var result = live
        result.estimate = history.estimate(frame, now: now)
        return result
    }

    func restore(from store: UsageStore, now: Date = Date(), ready: @escaping @MainActor () -> Void) {
        guard !restoring, samples.isEmpty else { return }
        restoring = true
        store.loadRecentMinutes(endingAt: now) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let history): self.meter.seed(history)
                case .failure: self.historyError = true
                }
                self.restoring = false
                self.tick(at: now)
                ready()
            }
        }
    }

    func tick(at now: Date) {
        guard !restoring else { return }
        let value = meter.rolling(endingAt: Int(now.timeIntervalSince1970))
        if rolling != value { rolling = value }
        refresh(at: ActivityThroughput.minute(at: now))
    }

    func refresh(at minute: Int) {
        guard !restoring, samples.last?.minute != minute - 1 else { return }
        samples = meter.snapshot(at: minute)
    }

    /// 当前读数的线格式（不含任何请求内容）。
    var live: CoreLiveThroughput {
        CoreLiveThroughput(
            concurrent: concurrent,
            rolling: rolling.map { .init(input: $0.input, output: $0.output) },
            samples: samples.map { .init(minute: $0.minute, input: $0.input, output: $0.output) },
            historyError: historyError)
    }
}

/// 核心持有的无界面采样器。
@MainActor
final class TPSCore {
    static let shared = TPSCore()

    /// 滚动读数每 2 秒刷新一次（与原菜单栏口径一致），核心每秒出帧时同一偶数秒内读数不变。
    nonisolated static let refreshInterval = 2.0

    private(set) var monitor: TPSMonitor?
    private let installsGlobalMeter: Bool

    /// - Parameter installsGlobalMeter: 是否把计数器挂到进程级 `ActivityThroughput.current`
    ///   （转发路径据此取流式观察器）。测试用独立实例时传 false，避免互相污染。
    init(installsGlobalMeter: Bool = true) { self.installsGlobalMeter = installsGlobalMeter }

    var isRunning: Bool { monitor != nil }

    /// 启动采样并异步从用量库恢复最近 60 分钟历史。幂等。
    /// - Parameter ready: 历史恢复结束（成功或失败）后回调；已启动时不再调用。
    @discardableResult
    func start(usage: UsageStore, now: Date = Date(),
               ready: @escaping @MainActor () -> Void = {}) -> TPSMonitor {
        if let monitor { return monitor }
        let monitor = TPSMonitor()
        self.monitor = monitor
        if installsGlobalMeter { ActivityThroughput.current = monitor.meter }
        monitor.history.start(usage, now: now)
        monitor.restore(from: usage, now: now, ready: ready)
        return monitor
    }

    /// 停止采样并撤下计数器（进程退出 / 测试清理）。旧流的回调只会写入旧计数器。
    func stop() {
        if installsGlobalMeter, let meter = monitor?.meter, ActivityThroughput.current === meter {
            ActivityThroughput.current = nil
        }
        monitor = nil
    }

    /// 读取当前吞吐。未启动时先幂等启动。
    func snapshot(usage: UsageStore, activity: ActivityStore = .shared,
                  now: Date = Date()) -> CoreLiveThroughput {
        snapshot(usage: usage, frame: activity.snapshot(), now: now)
    }

    func snapshot(usage: UsageStore, frame: ActivitySnapshot, now: Date) -> CoreLiveThroughput {
        let monitor = start(usage: usage, now: now)
        let step = Self.refreshInterval
        monitor.tick(at: Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / step) * step))
        return monitor.live(frame: frame, now: now)
    }
}
