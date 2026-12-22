import Foundation

// 核心 ↔ 前端的实时数据面（活动 + 吞吐）。
//
// 分工：
// - 核心（无 GUI）独占 `ActivityStore.shared` 与吞吐采样，前端是否打开都持续采集。
//   核心每秒调用一次 `CoreLive.snapshot(store:)` 得到 `CoreLiveSnapshot`，交给传输层（REST/SSE）。
// - 前端每收到一帧就调用 `CoreLive.accept(_:)`，写入进程内存镜像 `CoreLiveMirror`。
//   活动页与菜单栏监控只读镜像，绝不直接读 `ActivityStore.shared`。
// - 快照只含元数据：不含请求/响应正文、API Key、Base URL 或 query（沿用 ActivityStore 的约束）。
//
// 本文件会被 Scripts/ActivityMock.swift 的 `Activity*.swift` 通配一起编译，
// 因此不得引用 ConfigStore / BuiltinExtensions 等宿主类型；核心侧入口（start/snapshot）
// 在 BuiltinExtensions.swift 的 `extension CoreLive` 中。

/// 吞吐监控的线格式。由核心采样，前端只读。核心未编入吞吐采样时整体为 nil。
struct CoreLiveThroughput: Codable, Sendable, Equatable {
    /// 输出速度是预测值，绝不作为实际用量。部分生成请求缺少样本时不显示残缺的合计。
    struct Estimate: Codable, Sendable, Equatable {
        var outputTPS: Double?
        var generating: Int
        var waiting: Int
        var stalled: Int
        var unrated: Int
    }

    /// 最近 60 秒滚动合计（Token / 窗口，即 TPM）。
    struct Rolling: Codable, Sendable, Equatable {
        var input: Double
        var output: Double
    }

    /// 一个已结束的自然分钟。
    struct Sample: Codable, Sendable, Equatable {
        var minute: Int
        var input: Int
        var output: Double
    }

    /// 当前并发请求数（一次请求的所有回退只计一次）。
    var concurrent: Int
    /// nil = 历史尚在恢复，滚动读数还不可用。
    var rolling: Rolling?
    /// 最近 60 个已结束的自然分钟，按时间升序；恢复中为空。
    var samples: [Sample]
    /// 从用量库恢复历史失败。
    var historyError: Bool
    /// 旧核心没有该字段，保留 rolling 供旧前端使用。
    var estimate: Estimate? = nil
}

/// 核心每秒产出的一帧完整实时快照。
struct CoreLiveSnapshot: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    /// 核心进程每次启动生成一个新 ID。与 `sequence` 一起让前端丢弃乱序/重复帧，
    /// 并在核心重启（sequence 归零）后正确接受新帧。
    var coreID: UUID
    /// 同一 `coreID` 内严格递增。
    var sequence: Int
    var generatedAt: Date
    var activity: ActivitySnapshot
    var throughput: CoreLiveThroughput?

    init(schemaVersion: Int = CoreLiveSnapshot.currentSchemaVersion,
         coreID: UUID, sequence: Int, generatedAt: Date = Date(),
         activity: ActivitySnapshot, throughput: CoreLiveThroughput? = nil) {
        self.schemaVersion = schemaVersion
        self.coreID = coreID
        self.sequence = sequence
        self.generatedAt = generatedAt
        self.activity = activity
        self.throughput = throughput
    }

    /// 两端统一的 JSON 编解码配置：日期为 Unix 毫秒，键按字典序。传输层请直接用它们。
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}

/// 前端进程内的最新快照镜像。线程安全：任意线程可读，`CoreLive.accept` 写入。
final class CoreLiveMirror: @unchecked Sendable {
    static let shared = CoreLiveMirror()

    private let lock = NSLock()
    private var latest: CoreLiveSnapshot?
    private var received: Date?

    init() {}

    var snapshot: CoreLiveSnapshot? { lock.withLock { latest } }
    /// 最近一次采纳帧的本机接收时刻；前端可据此判断核心是否失联。
    var receivedAt: Date? { lock.withLock { received } }
    /// 尚未收到任何帧时为空占位。
    var activity: ActivitySnapshot { lock.withLock { latest?.activity } ?? .empty() }
    var throughput: CoreLiveThroughput? { lock.withLock { latest?.throughput } }

    /// 同一核心内序号不大于已有的帧视为乱序/重复，丢弃；其余采纳。返回是否采纳。
    @discardableResult
    func accept(_ snapshot: CoreLiveSnapshot, at now: Date = Date()) -> Bool {
        lock.withLock {
            if let current = latest, current.coreID == snapshot.coreID,
               snapshot.sequence <= current.sequence { return false }
            latest = snapshot
            received = now
            return true
        }
    }

    /// 仅供测试隔离与前端断开连接时清空。
    func reset() {
        lock.withLock {
            latest = nil
            received = nil
        }
    }
}

@MainActor
enum CoreLive {
    /// 镜像采纳新帧后发出（不带负载，主线程）；观察者再读 `mirroredSnapshot()`。
    nonisolated static let mirrorDidChangeNotification = Notification.Name("com.ezswitch.core-live.mirror-did-change")

    private static let coreID = UUID()
    private static var sequence = 0
    private static var loopback: Timer?

    // MARK: - 前端

    /// 前端每秒收到一帧后调用。乱序/重复帧被丢弃。
    /// 调用外部帧会停止本地回环（见 `startLoopback`），避免两个来源互相覆盖。
    static func accept(_ snapshot: CoreLiveSnapshot) {
        stopLoopback()
        accept(snapshot, into: .shared)
    }

    static func accept(_ snapshot: CoreLiveSnapshot, into mirror: CoreLiveMirror) {
        guard mirror.accept(snapshot) else { return }
        NotificationCenter.default.post(name: mirrorDidChangeNotification, object: mirror)
    }

    /// 活动页的数据源：读镜像，不碰 `ActivityStore.shared`。可在任意线程调用。
    nonisolated static func mirroredActivity() -> ActivitySnapshot { CoreLiveMirror.shared.activity }
    nonisolated static func mirroredSnapshot() -> CoreLiveSnapshot? { CoreLiveMirror.shared.snapshot }

    // MARK: - 核心

    /// 以当前核心身份封装一帧。序号在核心进程内单调递增。
    static func makeSnapshot(activity: ActivitySnapshot, throughput: CoreLiveThroughput?,
                             now: Date = Date()) -> CoreLiveSnapshot {
        sequence += 1
        return CoreLiveSnapshot(coreID: coreID, sequence: sequence, generatedAt: now,
                                activity: activity, throughput: throughput)
    }

    // MARK: - 单进程内嵌（过渡 / 开发预览）

    /// 单进程内嵌模式：定时把本进程核心的快照直接喂给本进程镜像，无需传输层。
    /// 拆分后前端进程不要调用；一旦 `accept(_:)` 收到外部帧会自动停止。
    static func startLoopback(interval: TimeInterval = 1,
                              source: @escaping @MainActor () -> CoreLiveSnapshot) {
        guard loopback == nil else { return }
        accept(source(), into: .shared)
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            Task { @MainActor in
                guard loopback != nil else { return }
                accept(source(), into: .shared)
            }
        }
        loopback = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    static func stopLoopback() {
        loopback?.invalidate()
        loopback = nil
    }
}
