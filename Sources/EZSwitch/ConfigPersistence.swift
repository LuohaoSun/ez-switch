import Foundation

/// 同步编辑与后台排序共享同一条写入队列，旧排序快照不能覆盖后续编辑。
final class ConfigPersistence: @unchecked Sendable {
    enum Result {
        case saved
        case failed(String)
        case changedOnDisk
    }

    private let url: URL
    private let queue = DispatchQueue(label: "local.ezswitch.config-write", qos: .utility)
    private let lock = NSLock()
    private var revision: UInt64 = 0
    private var knownData: Data?
    private let writeData: @Sendable (Data, URL) throws -> Void
    /// 脱离磁盘（前端镜像模式）：从不读写任何文件。
    private let isDetached: Bool

    /// 前端写入被拒绝时的统一原因。
    static let detachedFailureReason = "前端不读写本地配置；配置由核心保存"

    init(url: URL, writeData: @escaping @Sendable (Data, URL) throws -> Void = {
        try $0.write(to: $1, options: .atomic)
    }) {
        self.url = url
        self.writeData = writeData
        isDetached = false
        knownData = try? Data(contentsOf: url)
    }

    private init(detached: Bool) {
        // 占位路径：detached 模式下不会被读取或写入。
        url = URL(fileURLWithPath: "/dev/null")
        writeData = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        isDetached = detached
    }

    /// 前端（连接核心）使用：`init` 不读文件，`save` / `enqueue` 一律失败，`changedData` 恒为 nil。
    /// GUI 因此在任何路径下都不可能读取、创建、迁移或覆盖本机用户配置。
    static func detached() -> ConfigPersistence {
        ConfigPersistence(detached: true)
    }

    private func advance() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        revision &+= 1
        return revision
    }

    func isCurrent(_ value: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value == revision
    }

    func save(_ config: AppConfig) -> Result {
        _ = advance()
        if isDetached { return .failed(Self.detachedFailureReason) }
        return queue.sync { write(config) }
    }

    func enqueue(_ config: AppConfig,
                 completion: @escaping @Sendable (UInt64, Result) -> Void) {
        let value = advance()
        if isDetached {
            queue.async { completion(value, .failed(Self.detachedFailureReason)) }
            return
        }
        queue.async { [self] in
            guard isCurrent(value) else { return }
            // 外部编辑优先于尚未落盘的排序；由宿主重新加载，不覆盖用户文件。
            let diskData = try? Data(contentsOf: url)
            guard diskData == knownData else {
                completion(value, .changedOnDisk)
                return
            }
            completion(value, write(config))
        }
    }

    func flush() {
        queue.sync {}
    }

    /// 相同字节（含自身写入）在 JSON 解码之前跳过；不同字节取消尚未执行的旧排序。
    func changedData() throws -> Data? {
        if isDetached { return nil }
        return try queue.sync {
            let data = try Data(contentsOf: url)
            guard data != knownData else { return nil }
            _ = advance()
            knownData = data
            return data
        }
    }

    private func write(_ config: AppConfig) -> Result {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(config)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try writeData(data, url)
            knownData = data
            return .saved
        } catch {
            return .failed(String(describing: error))
        }
    }
}
