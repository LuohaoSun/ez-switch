import Combine
import Foundation

// MARK: - 文案

extension CoreMode {
    var displayName: String {
        switch self {
        case .local: return "本机托管"
        case .connect: return "连接已有核心"
        }
    }

    var summary: String {
        switch self {
        case .local:
            return "由 EZ Switch 在本机启动并管理核心，可重启、停止和更新。"
        case .connect:
            return "只连接已在运行的核心：不会自动启动，也不会创建本地供应商配置；断开后会自动重连，也可手动重新连接。"
        }
    }
}

// MARK: - 操作与策略

enum CoreSettingsAction: Hashable, Sendable {
    case apply
    case retry
    case restart
    case stop
    case update

    var title: String {
        switch self {
        case .apply: return "应用"
        case .retry: return "重新连接"
        case .restart: return "重启核心"
        case .stop: return "停止核心"
        case .update: return "更新核心"
        }
    }

    var confirmationTitle: String {
        self == .apply ? "应用更改？" : "\(title)？"
    }

    var systemImage: String {
        switch self {
        case .apply: return "checkmark.circle"
        case .retry: return "arrow.clockwise"
        case .restart: return "arrow.triangle.2.circlepath"
        case .stop: return "stop.circle"
        case .update: return "arrow.down.circle"
        }
    }
}

enum CoreSettingsPolicy {
    /// 设置卡片里按模式提供的操作：宿主可重启 / 更新 / 停止，连接者只能重新连接。
    static func actions(for mode: CoreMode) -> [CoreSettingsAction] {
        switch mode {
        case .local: return [.restart, .update, .stop]
        case .connect: return [.retry]
        }
    }

    /// 停止核心会让所有客户端不可用：界面用红色标出并放在操作行最右，与重启 / 更新分开。
    static func isDestructive(_ action: CoreSettingsAction) -> Bool {
        action == .stop
    }

    /// `apply` 始终允许（它本身就是切换模式）；其余操作必须在当前模式的操作集合内。
    static func permits(_ action: CoreSettingsAction, mode: CoreMode) -> Bool {
        action == .apply || actions(for: mode).contains(action)
    }

    /// 连接已有时绝不写本地配置；设置页也不再写旧 store 的端口。
    static func syncsLocalConfig(mode: CoreMode) -> Bool {
        mode == .local
    }

    /// 草稿相对已应用的偏好是否改变了连接目标；草稿端口无效视为未改变。
    static func connectionChanges(
        draftMode: CoreMode,
        draftPort: Int?,
        appliedMode: CoreMode,
        appliedPort: Int
    ) -> Bool {
        guard let draftPort else { return false }
        return draftMode != appliedMode || draftPort != appliedPort
    }

    /// 可应用：草稿端口有效，且（首次尚未确认过模式，或连接目标有变化）。
    static func canApply(
        draftMode: CoreMode,
        draftPort: Int?,
        appliedMode: CoreMode,
        appliedPort: Int,
        hasChosenMode: Bool
    ) -> Bool {
        guard draftPort != nil else { return false }
        return !hasChosenMode || connectionChanges(
            draftMode: draftMode, draftPort: draftPort, appliedMode: appliedMode, appliedPort: appliedPort
        )
    }

    /// 影响请求才需要确认：有进行中的请求，且操作确实会动到连接。
    static func needsConfirmation(
        _ action: CoreSettingsAction,
        activeCount: Int,
        connectionChanges: Bool = true
    ) -> Bool {
        guard activeCount > 0 else { return false }
        return action == .apply ? connectionChanges : true
    }

    static func confirmationMessage(for action: CoreSettingsAction, activeCount: Int) -> String {
        let prefix = "当前有 \(activeCount) 个请求正在进行。"
        switch action {
        case .apply: return prefix + "切换模式或端口会断开当前核心（本机托管的核心会先被停止），这些请求会中断。"
        case .retry: return prefix + "重新连接会短暂断开，这些请求可能中断。"
        case .restart: return prefix + "重启核心会中断这些请求。"
        case .update: return prefix + "更新会重启核心，这些请求会被中断。"
        case .stop: return prefix + "停止核心会中断这些请求，所有客户端将无法使用。"
        }
    }

    /// 接入工具使用的地址：连接已有时以核心端口为准；本机托管沿用 1.x 本地服务地址。
    static func endpointURL(mode: CoreMode, corePort: Int, localURL: String) -> String {
        switch mode {
        case .connect: return "http://127.0.0.1:\(corePort)"
        case .local: return localURL
        }
    }
}

// MARK: - 状态展示

/// 核心状态的统一用语：本机托管正常为“运行中”，连接已有正常为“已连接”；
/// 正常停止（“未运行” / “未连接”）与异常（“连接失败”，附原因）分开表达，不混用。
struct CoreStatusPresentation: Equatable {
    enum Tone: Equatable {
        case connected
        case working
        /// 正常的未运行 / 未连接（例如用户停止了核心），不是故障。
        case offline
        /// 连接或启动出错，`detail` 带原因。
        case failed
    }

    let tone: Tone
    let title: String
    let detail: String?

    /// 会话处于“未连接且正在退避重连”才算异常；`idle`（已停止、已关闭）不是。
    static func failed(in state: CoreConnectionState) -> Bool {
        if case .disconnected = state { return true }
        return false
    }

    static func make(mode: CoreMode, connected: Bool, busy: Bool, message: String,
                     failed: Bool = false) -> CoreStatusPresentation {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = trimmed.isEmpty ? nil : trimmed
        if busy {
            let title = connected ? "正在处理…" : (mode == .local ? "正在启动核心…" : "正在连接核心…")
            return CoreStatusPresentation(tone: .working, title: title, detail: detail)
        }
        if connected {
            return CoreStatusPresentation(tone: .connected, title: mode == .local ? "运行中" : "已连接", detail: detail)
        }
        if failed {
            return CoreStatusPresentation(tone: .failed, title: "连接失败", detail: detail)
        }
        return CoreStatusPresentation(
            tone: .offline,
            title: mode == .local ? "未运行" : "未连接",
            detail: detail
        )
    }
}

// MARK: - 首次检测其他核心

enum CoreFirstRunStage: Equatable {
    case notNeeded
    case probing
    case found(version: String)
    /// 缺少认证凭据，无法判断端口上有没有核心；必须让用户明确选择。
    case credentialsMissing
    case notFound
}

enum CoreFirstRunGuide {
    static func stage(
        hasChosenMode: Bool,
        probeStarted: Bool,
        connected: Bool,
        busy: Bool,
        version: String,
        credentialsMissing: Bool = false
    ) -> CoreFirstRunStage {
        if hasChosenMode { return .notNeeded }
        if connected { return .found(version: CoreVersionText.core(version)) }
        if !probeStarted || busy { return .probing }
        return credentialsMissing ? .credentialsMissing : .notFound
    }
}

// MARK: - 双版本

enum CoreVersionText {
    static let unknown = "—"

    static func app(short: String?, build: String?) -> String {
        "\(short ?? "0") (\(build ?? "0"))"
    }

    static func app(bundle: Bundle = .main) -> String {
        app(
            short: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        )
    }

    static func core(_ version: String) -> String {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? unknown : trimmed
    }
}

// MARK: - 草稿

/// 设置卡片与等待页共用的“待应用”草稿：改动不会立即生效，必须点应用。
@MainActor
final class CoreSettingsDraft: ObservableObject {
    @Published var editingConnection = false
    @Published var pendingAction: CoreSettingsAction?
    var probeStarted = false
    @Published var mode: CoreMode
    @Published var portText: String

    init(preferences: CorePreferences) {
        mode = preferences.mode
        portText = String(preferences.port)
    }

    var validPort: Int? { CorePort.parse(portText) }

    func load(from preferences: CorePreferences) {
        mode = preferences.mode
        portText = String(preferences.port)
    }

    func connectionChanges(from preferences: CorePreferences) -> Bool {
        CoreSettingsPolicy.connectionChanges(
            draftMode: mode, draftPort: validPort,
            appliedMode: preferences.mode, appliedPort: preferences.port
        )
    }

    func canApply(to preferences: CorePreferences) -> Bool {
        CoreSettingsPolicy.canApply(
            draftMode: mode, draftPort: validPort,
            appliedMode: preferences.mode, appliedPort: preferences.port,
            hasChosenMode: preferences.hasChosenMode
        )
    }
}
