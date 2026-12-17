import Combine
import Foundation

/// EZ Switch 2.0 核心的两种显式运行模式。
enum CoreMode: String, CaseIterable, Identifiable, Sendable {
    /// 本机托管：由 EZ Switch 在本机启动并管理核心，可重启、停止、更新。
    case local
    /// 连接已有：只连接已在运行的核心；不自动拉起，也不创建本地供应商配置。
    case connect

    var id: String { rawValue }
}

/// 核心端口的取值规则，纯函数，供偏好与界面共用。
enum CorePort {
    static let defaultValue = 8788
    static let range = 1...65535

    static func isValid(_ port: Int) -> Bool { range.contains(port) }

    /// 去掉首尾空白后必须全是数字且落在合法范围内，否则返回 `nil`。
    static func parse(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = Int(trimmed), isValid(port) else { return nil }
        return port
    }
}

/// 核心连接偏好，按 macOS 用户写入 `UserDefaults`（默认 `.standard`，测试可注入独立 suite）。
///
/// - 默认：`local` + 8788，且 `hasChosenMode == false`。
/// - 给 `mode` 赋值（或调用 `choose`）即视为用户显式选择，`hasChosenMode` 随之置真并持久化。
/// - 非法端口赋值会被忽略；存储里损坏的模式或端口回落到默认值。
@MainActor
final class CorePreferences: ObservableObject {
    static let shared = CorePreferences()

    enum Key {
        static let mode = "core.mode"
        static let port = "core.port"
        static let hasChosenMode = "core.hasChosenMode"
    }

    private let defaults: UserDefaults

    @Published var mode: CoreMode {
        didSet {
            defaults.set(mode.rawValue, forKey: Key.mode)
            if !hasChosenMode { hasChosenMode = true }
        }
    }

    @Published var port: Int {
        didSet {
            guard CorePort.isValid(port) else {
                port = oldValue
                return
            }
            defaults.set(port, forKey: Key.port)
        }
    }

    @Published var hasChosenMode: Bool {
        didSet { defaults.set(hasChosenMode, forKey: Key.hasChosenMode) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        mode = defaults.string(forKey: Key.mode).flatMap(CoreMode.init(rawValue:)) ?? .local
        let storedPort = defaults.object(forKey: Key.port) as? Int
        port = storedPort.flatMap { CorePort.isValid($0) ? $0 : nil } ?? CorePort.defaultValue
        hasChosenMode = defaults.bool(forKey: Key.hasChosenMode)
    }

    /// 一次性写入模式与端口并标记为已选择；端口非法时不改动任何值。
    @discardableResult
    func choose(mode: CoreMode, port: Int) -> Bool {
        guard CorePort.isValid(port) else { return false }
        self.port = port
        self.mode = mode
        return true
    }

    /// 沿用 1.x 的本机端口：仅当用户从未选择过模式、也从未保存过核心端口时采纳一次。
    func adoptLegacyPort(_ legacyPort: Int) {
        guard !hasChosenMode,
              defaults.object(forKey: Key.port) == nil,
              CorePort.isValid(legacyPort) else { return }
        port = legacyPort
    }
}
