import Foundation

/// 向核心发一次管理 API 请求。生产路径由 `CoreTransport.request(_:method:body:)` 提供，测试可注入替身。
typealias CLICoreRequest = @Sendable (_ path: String, _ method: String, _ body: Data?) async throws -> Data

enum CoreCLIError: Error, LocalizedError, Equatable {
    /// 请求体超过 64 KiB。宿主应映射为 413，且不回显请求内容。
    case requestTooLarge

    var errorDescription: String? {
        switch self {
        case .requestTooLarge: return "CLI request too large"
        }
    }
}

/// 多账户下的 CLI 对接点。`ezs` 与每用户私有套接字协议保持不变：
/// - 核心宿主（可无 GUI）：本机套接字直接在核心 store 上执行，见 `CLIExtension.start`。
/// - 连接者前端：`attach` 在本机私有套接字上只做转发，命令一律交给核心的 `POST /api/v1/cli`，
///   本机路由与配置绝不被触碰；核心侧由 `handle` 执行。
@MainActor
enum CoreCLI {
    /// 核心管理 API 路径。
    static let path = "/api/v1/cli"
    /// 单个请求体上限，与本机套接字一致。
    static let maxRequestBytes = 64 * 1024

    // MARK: 核心侧

    /// `POST /api/v1/cli` 的处理体：`body` 是 `ezs` 发出的单个 JSON 对象，返回单个 JSON 对象（均不含换行）。
    /// 命令级失败（格式错误、路由不存在、写盘失败、CLI 已停用）都以 `{"ok":false,"message":…}` 返回；
    /// 仅请求体超限抛出 `CoreCLIError.requestTooLarge`。调用方须先完成管理 API 鉴权，并传入对应账户的 store。
    static func handle(_ body: Data, store: ConfigStore) async throws -> Data {
        guard body.count <= maxRequestBytes else { throw CoreCLIError.requestTooLarge }
        guard store.config.extensions.cliEnabled else {
            return CLIReplyEncoding.failure("command line control is disabled")
        }
        return await dispatch(body, store: store)
    }

    /// 在 `store` 上执行一条命令，返回编码后的响应。本机套接字与 `handle` 共用。
    static func dispatch(_ line: Data, store: ConfigStore) async -> Data {
        CLIReplyEncoding.encode(await store.handleCLICommandAsync(line))
    }

    // MARK: 连接者前端

    /// 启动（或替换）转发套接字：位于 `store.configURL` 旁的每用户私有套接字，只转发给 `transport`。
    /// 已有本机 CLI 服务会被停用，之后 `CLIExtension.start` 不再在本机 store 上执行命令。
    /// 是否监听仍遵循本机 `extensions.cli.enabled`；不依赖本机代理是否运行。
    static func attach(transport: CoreTransport, store: ConfigStore) {
        CLIExtension.attach(store: store) { path, method, body in
            try await transport.request(path, method: method, body: body)
        }
    }

    /// 停止转发并移除套接字。不会恢复本机命令执行。
    static func detach() {
        CLIExtension.detach()
    }

    static var isAttached: Bool { CLIExtension.isForwarding }

    static func forwarder(via request: @escaping CLICoreRequest) -> CLIControlServer.Respond {
        { line in await forward(line, via: request) }
    }

    /// 校验后原样转发一行请求；核心响应经校验并重新紧凑编码。
    /// 传输错误只回固定文案：不回显底层错误、地址、凭据，也不记录请求或响应内容。
    static func forward(_ line: Data, via request: CLICoreRequest) async -> Data {
        guard isCommandObject(line) else { return CLIReplyEncoding.failure("invalid command") }
        do {
            return normalized(try await request(path, "POST", line))
        } catch {
            Log.shared.log("cli: core request failed (\(type(of: error)))")
            return CLIReplyEncoding.failure("core unavailable; check the connection to the core")
        }
    }

    private static func isCommandObject(_ line: Data) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return false }
        return object["command"] is String
    }

    /// 核心响应必须是带布尔 `ok` 的 JSON 对象且不超限；重新编码保证是单行，不会破坏换行分帧。
    private static func normalized(_ reply: Data) -> Data {
        let invalid = CLIReplyEncoding.failure("invalid response from core")
        guard reply.count + 1 <= CLIUsage.maxResponseBytes,
              let object = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any],
              let ok = object["ok"] as? NSNumber, CFGetTypeID(ok) == CFBooleanGetTypeID(),
              let data = try? JSONSerialization.data(withJSONObject: object) else { return invalid }
        return CLIReplyEncoding.capped(data)
    }
}
