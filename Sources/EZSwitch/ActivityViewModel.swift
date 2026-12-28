import SwiftUI
import AppKit
import Foundation

/// 活动页共享阈值；停顿与慢请求阈值由 `ActivityTimeline.swift` 的扩展补充。
enum ActivityLimits {}

/// 活动页展示用的入站协议，对应后端 `ActivityRequest.endpoint`（EndpointKind.rawValue）。
enum ActivityProtocolKind: String, Identifiable, CaseIterable {
    case chat, responses, messages, gemini, images

    var id: String { rawValue }

    var badgeTitle: String {
        switch self {
        case .chat: return "Chat"
        case .responses: return "Responses"
        case .messages: return "Messages"
        case .gemini: return "Gemini"
        case .images: return "Images"
        }
    }
}

/// 请求级状态，镜像后端 `ActivityStatus`。
/// `.receiving` 表示已开始收到并转发上游响应字节，**不代表首字内容已到**。
/// `.fallenBack` 是展示层状态：该次尝试已被后续候选取代。旧条目保留并按自身结局陈述
/// （失败显示失败与 HTTP 码，不被「已切换」覆盖），展开时再写明切换到了哪里。
enum ActivityPhase: Equatable {
    case inFlight
    case receiving
    case succeeded
    case failed
    case cancelled
    case fallenBack

    var isActive: Bool { self == .inFlight || self == .receiving }
}

/// 单次上游尝试的结局（UI 侧），镜像后端 `ActivityAttemptOutcome`；单独命名避免同名冲突。
enum ActivityAttemptResult: Equatable {
    case pending
    case success
    case httpError
    case networkError
    case streamError
    case cancelled
    case clientError

    var isFailure: Bool {
        switch self {
        case .success, .pending: return false
        case .httpError, .networkError, .streamError, .cancelled, .clientError: return true
        }
    }

    /// 「失败」筛选计入的尝试结局：HTTP 错误、连接失败、传输中断。
    /// 取消不算尝试失败（与用量 / 性能的 `isFailure` 口径区别开），仍在途与成功也不计入。
    var isFailedAttempt: Bool {
        switch self {
        case .httpError, .networkError, .streamError: return true
        case .pending, .success, .cancelled, .clientError: return false
        }
    }
}

/// 状态色调；颜色统一由 `ActivityTheme` 映射到 `AppDesign` 令牌，浅深色由令牌自身负责。
enum ActivityTone: Equatable {
    case neutral, ok, warn, fail, active, stalled

    var color: Color { ActivityTheme.color(for: self) }
}

/// 活动页格式化：未报告一律「—」，绝不伪造 0。
enum ActivityFormat {
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static func time(_ date: Date) -> String { clock.string(from: date) }

    static func tokens(_ value: Int?) -> String {
        guard let value else { return "—" }
        return UsageFormat.exact(value)
    }

    /// 表格 token 列：极长数字退化为 compact，避免窄列撑破。
    static func tokenCell(_ value: Int?) -> String {
        guard let value else { return "—" }
        let exact = UsageFormat.exact(value)
        return exact.count <= 7 ? exact : UsageFormat.compact(value)
    }

    static func seconds(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        return String(format: "%.1f s", value)
    }

    /// 请求表首字列：短等待用毫秒保留精度，超过 1 秒退化为秒。
    static func ttft(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        if value < 1000 { return String(format: "%.0f ms", value) }
        return String(format: "%.1f s", value / 1000)
    }

    /// 请求表吞吐列：保留一位小数；非有限 / 负数视为未知。
    static func rate(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        return String(format: "%.1f", value)
    }

    /// 耗时统一取后端单调时钟 `elapsedMS`，不用 Date 差值，避免系统时钟跳变。
    static func elapsed(ms: Int) -> String {
        let interval = Double(max(0, ms)) / 1000
        if interval < 60 { return String(format: "%.1f s", interval) }
        let total = Int(interval)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// 请求体大小：1 KB 以下用字节，之上依次退化为 KB / MB。
    static func bytes(_ value: Int) -> String {
        if value < 1024 { return "\(value) B" }
        if value < 1024 * 1024 { return String(format: "%.1f KB", Double(value) / 1024) }
        return String(format: "%.1f MB", Double(value) / (1024 * 1024))
    }
}

/// 一次上游尝试（已脱敏，不含正文 / 凭据）。
struct ActivityAttemptModel: Identifiable, Equatable {
    var attempt: Int
    var provider: String
    var model: String
    var label: String
    var statusCode: Int?
    var outcome: ActivityAttemptResult
    var durationMS: Int?
    var tokens: UsageTokens = UsageTokens()
    var ttftMS: Double? = nil
    var reason: String? = nil

    var id: Int { attempt }

    /// 该次尝试是否报告了用量（input 与 output 都已知）。
    var reportedTokens: Bool { tokens.input != nil && tokens.output != nil }

    var displayProvider: String { provider.isEmpty ? label : provider }

    var statusPhrase: String { ActivityStatusPhrase.phrase(statusCode: statusCode, outcome: outcome) }

    var statusLabel: String {
        guard let statusCode else { return outcome == .cancelled ? "已取消" : "无响应" }
        return "\(statusCode)"
    }

    /// 自动切换链中的一段：如「OpenAI 限流（429，0.8 s）」。
    var chainPhrase: String {
        "\(displayProvider) \(statusPhrase)（\(statusLabel)，\(ActivityFormat.elapsed(ms: durationMS ?? 0))）"
    }
}

/// 尝试结局 / 状态码 → 中文短语。outcome 优先于状态码：响应头 2xx 但传输中断不会被说成成功。
enum ActivityStatusPhrase {
    static func phrase(statusCode: Int?, outcome: ActivityAttemptResult) -> String {
        switch outcome {
        case .cancelled: return "已取消"
        case .streamError: return "传输中断"
        case .networkError: return "连接失败"
        case .clientError: return "请求无效"
        case .pending: return statusCode.map(phrase(for:)) ?? "等待响应"
        case .success, .httpError: break
        }
        if let code = statusCode { return phrase(for: code) }
        return outcome == .success ? "成功" : "无响应"
    }

    private static func phrase(for code: Int) -> String {
        switch code {
        case 200..<300: return "成功"
        case 400: return "请求无效"
        // 403 只说明被拒绝（可能是 WAF、地区限制、额度等），不断言为鉴权失败。
        case 401: return "鉴权失败"
        case 403: return "禁止访问"
        case 404: return "未找到"
        case 408: return "超时"
        case 429: return "限流"
        case 500: return "服务器错误"
        case 502: return "网关错误"
        case 503: return "服务不可用"
        case 504: return "网关超时"
        case 500..<600: return "上游错误"
        case 400..<500: return "被拒绝"
        default: return "异常"
        }
    }
}

/// 活动页请求行（只读 UI 模型），全部派生自后端快照。
struct ActivityRowModel: Identifiable, Equatable {
    var id: UUID
    var shortID: String = ""
    var startedAt: Date
    var endedAt: Date? = nil
    var protocolKind: ActivityProtocolKind
    var routeName: String
    var phase: ActivityPhase
    var upstreamProvider: String? = nil
    var upstreamModel: String? = nil
    var selectedAttempt: Int? = nil
    var attempts: [ActivityAttemptModel] = []
    var didFallback: Bool = false
    var tokens: UsageTokens = UsageTokens()
    var performance: UsagePerformance? = nil
    /// 入站请求形状（字节数/消息条数/推理块数）；无数据时不显示。
    var requestShape: RequestShape? = nil
    var failureReason: String? = nil
    var statusCode: Int? = nil
    var outcome: String? = nil
    var elapsedMS: Int = 0
    /// 逐次尝试行专用：所属请求与请求级起始时刻；为 nil 时本行就是请求级行。
    var requestID: UUID? = nil
    var requestStartedAt: Date? = nil
    /// 1-based 尝试序号与当前已观测到的尝试总数。
    var attemptIndex: Int = 1
    var attemptCount: Int = 1
    /// 请求总耗时；逐次尝试行的 `elapsedMS` 只覆盖该次尝试。
    var requestElapsedMS: Int = 0
    /// 该次尝试被自动切换时，下一跳的 `provider · model`。
    var fallbackTo: String? = nil
    /// 尝试结局，用于把状态码翻译成「限流 / 连接失败」等短语。
    var attemptResult: ActivityAttemptResult? = nil
    var firstOutputMS: Int?
    var lastOutputMS: Int?
    var currentAttemptMS: Int?

    var outputSilenceMS: Int? {
        guard isActive, let lastOutputMS else { return nil }
        return max(0, (currentAttemptMS ?? elapsedMS) - lastOutputMS)
    }

    var isStalled: Bool { (outputSilenceMS ?? 0) >= ActivityLimits.stallMS }

    var liveText: String? {
        guard isActive else { return nil }
        if isStalled { return "输出停顿" }
        if firstOutputMS != nil { return "生成中" }
        return currentAttemptMS == nil ? nil : "等待首字"
    }

    var progressHelp: String? {
        guard let liveText else { return nil }
        if let gap = outputSilenceMS {
            return "\(liveText) · 距上次有效输出 \(ActivityFormat.elapsed(ms: gap))"
        }
        return "等待首字 · 本次尝试已等待 \(ActivityFormat.elapsed(ms: currentAttemptMS ?? elapsedMS))"
    }

    var isActive: Bool { phase.isActive }

    /// 本行是否陈述一次失败：最终失败，或自动切换前以 HTTP / 连接 / 传输错误结束的尝试。
    /// 旧数据缺少尝试结局时，`.fallenBack` 行保守按失败处理（与「失败」筛选口径一致）。
    var isFailureRow: Bool {
        if phase == .failed { return true }
        guard phase == .fallenBack else { return false }
        if let attemptResult { return attemptResult.isFailedAttempt }
        return true
    }

    /// 失败行的状态短语：尝试结局优先于 HTTP 状态（响应头 2xx 但传输中断不会写成「失败 200」），
    /// HTTP 失败写「失败 + 状态码」；只陈述快照已观测到的状态码 / 结局，不把 403 等翻译成具体原因。
    private var failureStatusText: String {
        switch attemptResult ?? .httpError {
        case .networkError: return "连接失败"
        case .streamError: return "传输中断"
        default: break
        }
        if let code = failureHTTPStatus { return "失败 \(code)" }
        return "失败"
    }

    /// 失败原因的简短描述：HTTP 失败只陈述状态码，没有响应头的失败沿用结局短语。
    private var attemptFailureDescription: String {
        let result = attemptResult ?? .httpError
        if result == .httpError { return failureHTTPStatus.map { "HTTP \($0)" } ?? "无响应" }
        return ActivityStatusPhrase.phrase(statusCode: statusCode, outcome: result)
    }

    /// 失败时值得写出来的 HTTP 状态：2xx 响应头之后仍失败（如传输中断）时，状态码不说明原因，不展示。
    private var failureHTTPStatus: Int? {
        guard let statusCode, !(200..<300).contains(statusCode) else { return nil }
        return statusCode
    }

    /// 展开详情里的失败日志行：原样保留核心给出的脱敏 reason（不按分号等再切分）。
    /// 旧核心只有 HTTP 状态码时如实说明未提供详情，不猜测原因。
    var failureLogLine: String? {
        guard isFailureRow else { return nil }
        if let reason = failureReason, Self.hasFailureDetail(reason) {
            return "失败日志：\(reason)"
        }
        if let code = failureHTTPStatus { return "未提供失败详情（仅记录了 HTTP \(code)）。" }
        return "未提供失败详情。"
    }

    /// 是否带有状态码之外的可展示详情；空串或只有裸 HTTP 状态（旧核心的 `HTTP 403`）都算没有详情。
    private static func hasFailureDetail(_ reason: String) -> Bool {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed.range(of: #"^HTTP\s+\d{3}$"#, options: .regularExpression) == nil
    }

    /// 尝试行归属于哪个请求；请求级行就是自身 ID。
    var groupID: UUID { requestID ?? id }

    /// 同一请求内的尝试按请求起始时刻分组排序，避免被其它并发请求穿插。
    var groupStartedAt: Date { requestStartedAt ?? startedAt }

    var isAttemptRow: Bool { requestID != nil }

    /// 表格「尝试」列：只有发生过自动切换的请求才显示序号，单次尝试保持安静。
    var attemptProgressText: String? {
        attemptCount > 1 ? "\(attemptIndex)/\(attemptCount)" : nil
    }

    /// 是否解析到上游（供应商或模型至少一个非空）。
    var hasUpstream: Bool {
        if let provider = upstreamProvider, let model = upstreamModel,
           !provider.isEmpty || !model.isEmpty { return true }
        return false
    }

    var statusText: String {
        if let liveText { return liveText }
        switch phase {
        case .inFlight: return "等待响应"
        case .receiving: return "接收响应"
        // 逐次尝试行只陈述本次尝试的结果；「切换成功」是请求级结论。
        case .succeeded: return didFallback && !isAttemptRow ? "✓ 切换成功" : "✓ 已完成"
        case .failed: return "! " + failureStatusText
        case .cancelled: return "已取消"
        case .fallenBack:
            // 失败的旧尝试显示失败与 HTTP 码，不被「已切换」覆盖；非失败的旧尝试按自身结局陈述。
            if isFailureRow { return "! " + failureStatusText }
            return ActivityStatusPhrase.phrase(statusCode: statusCode, outcome: attemptResult ?? .httpError)
        }
    }

    var tone: ActivityTone {
        if isStalled { return .stalled }
        if liveText != nil { return firstOutputMS == nil ? .warn : .ok }
        switch phase {
        case .inFlight: return .neutral
        case .receiving: return .active
        case .succeeded: return didFallback && !isAttemptRow ? .warn : .ok
        case .failed: return .fail
        case .cancelled: return .neutral
        case .fallenBack: return isFailureRow ? .fail : .warn
        }
    }

    var identityModelText: String {
        if let provider = upstreamProvider, let model = upstreamModel, !provider.isEmpty || !model.isEmpty {
            return provider.isEmpty ? model : "\(provider) · \(model)"
        }
        return "未绑定模型"
    }

    var durationText: String { ActivityFormat.elapsed(ms: elapsedMS) }

    /// 性能明细：逐次尝试行用该次尝试自身的 TTFT；请求级行保留请求口径（含自动切换等待）。
    /// 只有成功完成的尝试/请求才展示最终值；进行中、失败、取消、非流式或数据不足一律为 nil。
    var requestPerformanceDetail: RequestPerformanceDetail? {
        guard phase == .succeeded else { return nil }
        if isAttemptRow {
            return performance?.attemptDetail(outputTokens: tokens.output)
        }
        return performance?.requestDetail(outputTokens: tokens.output)
    }

    var ttftText: String {
        if isActive, let firstOutputMS { return ActivityFormat.ttft(Double(firstOutputMS)) }
        return ActivityFormat.ttft(requestPerformanceDetail?.ttftMS)
    }
    var tpsIncludingTTFTText: String { ActivityFormat.rate(requestPerformanceDetail?.tpsIncludingTTFT) }
    var tpsExcludingTTFTText: String { ActivityFormat.rate(requestPerformanceDetail?.tpsExcludingTTFT) }

    /// 首输出分段不依赖上游是否报告了 token 数或能否计算 TPS。
    var ttftBreakdown: TTFTBreakdown? {
        guard phase == .succeeded, let performance, performance.streaming else { return nil }
        if isAttemptRow { return performance.breakdown?.validated(for: performance.ttftMS) }
        return performance.requestBreakdown
    }

    /// 时间线与紧凑时间线的状态短语：只是 `statusText` 去掉对勾 / 叹号的紧凑版，同样只陈述快照已观测的阶段。
    /// 命中自动切换（有切换记录或多次尝试）时明确标注「切换后」；快照没有「正在切换上游」的实时证据，因此不这么写。
    var graphStatusText: String {
        if let liveText { return liveText }
        switch phase {
        case .inFlight: return didFallback && !isAttemptRow ? "切换后等待" : "等待响应"
        case .receiving: return didFallback && !isAttemptRow ? "切换后接收" : "接收响应"
        case .succeeded: return didFallback && !isAttemptRow ? "切换成功" : "已完成"
        case .failed: return failureStatusText
        case .cancelled: return "已取消"
        case .fallenBack:
            if isFailureRow { return failureStatusText }
            return ActivityStatusPhrase.phrase(statusCode: statusCode, outcome: attemptResult ?? .httpError)
        }
    }

    /// 自动切换链：多次尝试时把每段串起来。
    var attemptChainText: String? {
        guard attempts.count > 1 else { return nil }
        return attempts.map(\.chainPhrase).joined(separator: " → ")
    }

    /// 用量覆盖说明：表中 token 来自哪次尝试、此前哪次未报告。
    var coverageNote: String? {
        guard let selected = selectedAttempt, selected > 1 else { return nil }
        let missing = attempts.filter { $0.attempt < selected && !$0.reportedTokens }.map(\.attempt)
        guard !missing.isEmpty else { return nil }
        return "第 \(missing.map(String.init).joined(separator: "、")) 次尝试未上报用量，表中 Token 来自第 \(selected) 次尝试。"
    }

    /// 请求形状一行：字节数 + 可选的消息条数 / 推理块数（0 明确写「无推理块」）。
    private var requestShapeLine: String? {
        guard let shape = requestShape else { return nil }
        var parts = ["请求 \(ActivityFormat.bytes(shape.bodyBytes))"]
        if let count = shape.messageCount { parts.append("\(count) 条消息") }
        if let blocks = shape.reasoningBlocks {
            parts.append(blocks == 0 ? "无推理块" : "\(blocks) 个推理块")
        }
        return parts.joined(separator: " · ")
    }

    /// 展开详情文本行；只陈述已观测字段，未报告的不出现。
    var detailLines: [String] {
        if isAttemptRow { return attemptDetailLines }
        var lines: [String] = []
        switch phase {
        case .inFlight:
            lines.append("请求已发送 · 正在等待上游响应。")
        case .receiving:
            lines.append(didFallback
                ? "自动切换后上游已开始返回响应，正在转发（可能仍是心跳 / 非正文帧）。"
                : "上游已开始返回响应，正在转发（可能仍是心跳 / 非正文帧）。")
        case .succeeded:
            lines.append(attemptChainText ?? "1 次尝试，上游已完成响应。")
        case .failed:
            if didFallback, let chain = attemptChainText {
                lines.append(chain + "，没有可用的候选模型。")
            } else {
                lines.append("上游请求失败，没有可用的候选模型。")
            }
        case .cancelled:
            lines.append("请求已取消。")
        case .fallenBack:
            lines.append("该次尝试已自动切换，请求仍由后续尝试继续。")
        }

        if let progressHelp { lines = [progressHelp] }
        // 失败日志单独一行：原样保留脱敏 reason；旧核心只有 HTTP 状态时如实说明没有详情。
        if let log = failureLogLine { lines.append(log) }
        var metrics = detailMetrics(ttft: performance?.requestTTFTMS ?? performance?.ttftMS)
        if attempts.count > 1 { metrics.append("\(attempts.count) 次尝试") }
        if !metrics.isEmpty { lines.append(metrics.joined(separator: " · ")) }

        if let note = coverageNote { lines.append(note) }
        if phase == .failed, tokens.input == nil, tokens.output == nil {
            lines.append("上游未上报用量。")
        }
        if let shapeLine = requestShapeLine { lines.append(shapeLine) }
        return lines
    }

    /// 请求与单次尝试使用相同名称。TTFT 只用真实计时，不用首字节到达时刻代替。
    private func detailMetrics(ttft: Double?) -> [String] {
        var metrics: [String] = []
        if let cached = tokens.cachedInput, cached > 0 {
            metrics.append("缓存命中 \(ActivityFormat.tokens(cached))")
        }
        if let write = tokens.cacheWrite, write > 0 {
            metrics.append("缓存写入 \(ActivityFormat.tokens(write))")
        }
        if let reasoning = tokens.reasoning, reasoning > 0 {
            metrics.append("推理 Token \(ActivityFormat.tokens(reasoning))")
        }
        if let ttft { metrics.append("\(PerformanceLabel.ttft) \(ActivityFormat.seconds(ttft / 1000))") }
        return metrics
    }

    /// 逐次尝试详情：这一次为什么结束、切到哪、用量与首字。
    private var attemptDetailLines: [String] {
        var lines: [String] = []
        let ordinal = attemptCount > 1 ? "第 \(attemptIndex)/\(attemptCount) 次尝试" : "本次尝试"
        switch phase {
        case .fallenBack:
            let outcome = isFailureRow ? "失败（\(attemptFailureDescription)）"
                : ActivityStatusPhrase.phrase(statusCode: statusCode, outcome: attemptResult ?? .httpError)
            lines.append("\(ordinal)\(outcome)，已切换到 \(fallbackTo ?? "下一个候选模型")。")
        case .inFlight:
            lines.append("\(ordinal)已发送 · 正在等待上游响应。")
        case .receiving:
            lines.append("\(ordinal)已开始返回响应，正在转发（可能仍是心跳 / 非正文帧）。")
        case .succeeded:
            lines.append(attemptCount > 1 ? "\(ordinal)成功完成。" : "本次尝试成功完成。")
        case .failed:
            lines.append("\(ordinal)失败（\(attemptFailureDescription)），没有可用的候选模型。")
        case .cancelled:
            lines.append("请求已取消（\(ordinal)）。")
        }

        if let progressHelp { lines = [progressHelp] }
        // 失败日志单独一行：原样保留脱敏 reason；旧核心只有 HTTP 状态时如实说明没有详情。
        if let log = failureLogLine { lines.append(log) }
        let metrics = detailMetrics(ttft: phase == .succeeded ? performance?.ttftMS : nil)
        if !metrics.isEmpty { lines.append(metrics.joined(separator: " · ")) }

        if tokens.input == nil, tokens.output == nil, !phase.isActive {
            lines.append("本次尝试未上报用量。")
        }
        if let shapeLine = requestShapeLine { lines.append(shapeLine) }
        return lines
    }

    /// 展开区底部：尝试行点明第几次与请求总耗时，请求级行保持原样。
    var detailFooterText: String {
        guard isAttemptRow else { return "#\(shortID) · 耗时 \(durationText)" }
        let total = ActivityFormat.elapsed(ms: requestElapsedMS > 0 ? requestElapsedMS : elapsedMS)
        if attemptCount > 1 {
            return "#\(shortID) · 第 \(attemptIndex)/\(attemptCount) 次尝试 · 本次 \(durationText) · 请求总耗时 \(total)"
        }
        return "#\(shortID) · 耗时 \(durationText)"
    }

    func matches(_ query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return true }
        if shortID.localizedCaseInsensitiveContains(needle) { return true }
        if routeName.localizedCaseInsensitiveContains(needle) { return true }
        if protocolKind.badgeTitle.localizedCaseInsensitiveContains(needle) { return true }
        if statusText.localizedCaseInsensitiveContains(needle) { return true }
        if let provider = upstreamProvider, provider.localizedCaseInsensitiveContains(needle) { return true }
        if let model = upstreamModel, model.localizedCaseInsensitiveContains(needle) { return true }
        return false
    }

    /// 由稳定 UUID 派生 4 位短 ID（同一 requestID 恒定，不随刷新变化）。
    static func shortID(for id: UUID) -> String {
        String(id.uuidString.prefix(4)).uppercased()
    }
}

/// 稳定 palette：颜色由请求身份（UUID）决定而非每帧数组下标；
/// 时间线与列表里的进行中请求共用同一识别色，同时刻在容量内取不同颜色。
///
/// 这里只放「识别色」：用来区分并发请求，不表达状态，`AppDesign` 的少数语义令牌不够用，所以保留这一组。
/// 成功 / 警告 / 失败 / 进行中等状态色一律走 `ActivityTheme`（即 `AppDesign` 令牌）。
enum ActivityPalette {
    static let colors: [Color] = [
        dynamic(0x3069BB, 0x8DB7F0),
        dynamic(0x2F7F73, 0x8FD0C4),
        dynamic(0x7E5CAA, 0xC4A6E9),
        dynamic(0x946214, 0xE5BC7B),
        dynamic(0xA64A78, 0xEBA6C4),
        dynamic(0x3D6B3D, 0x9ECF9E),
        dynamic(0x8A5A2B, 0xD8B48A),
        dynamic(0x4A50A8, 0xA6ABE9),
    ]

    static var count: Int { colors.count }

    static func color(forSlot slot: Int) -> Color {
        let n = count
        guard n > 0 else { return .accentColor }
        return colors[((slot % n) + n) % n]
    }

    static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(activityRGB: isDark ? dark : light)
        })
    }
}

private extension NSColor {
    convenience init(activityRGB rgb: UInt32) {
        self.init(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
                  green: CGFloat((rgb >> 8) & 0xFF) / 255,
                  blue: CGFloat(rgb & 0xFF) / 255,
                  alpha: 1)
    }
}

/// 为时间线 / 列表里的进行中请求分配 palette 槽位；同一请求跨刷新保持同色。
/// 请求结束后释放槽位，供新的进行中请求复用，避免历史请求占满调色板。
struct ActivityColorAssigner {
    private(set) var slots: [UUID: Int] = [:]

    mutating func assign(ids: [UUID]) -> [UUID: Int] {
        let wanted = Set(ids)
        slots = slots.filter { wanted.contains($0.key) }
        var used = Set(slots.values)
        for id in ids where slots[id] == nil {
            let slot = (0..<ActivityPalette.count).first { !used.contains($0) }
                ?? (slots.count % max(ActivityPalette.count, 1))
            slots[id] = slot
            used.insert(slot)
        }
        return slots
    }
}

/// 活动页状态。纯轮询快照；暂停时冻结展示。
@MainActor
final class ActivityViewModel: ObservableObject {
    @Published private(set) var rows: [ActivityRowModel] = []
    /// 时间线与请求级统计用：每个请求一行（取最终尝试）；`rows` 则是逐次尝试展开后的表格行。
    @Published private(set) var requestRows: [ActivityRowModel] = []
    @Published var query: String = "" {
        didSet { if query != oldValue { rebuildTableCache() } }
    }
    @Published var paused: Bool = false {
        didSet { timelineFreeze = paused ? ProcessInfo.processInfo.systemUptime : nil }
    }
    private(set) var timelineFreeze: TimeInterval?
    private(set) var timelineAnchor = ProcessInfo.processInfo.systemUptime
    private var hasTimelineSnapshot = false
    @Published var chartExpanded = true
    @Published var timeWindow = ActivityWindow.twoMinutes
    @Published var filter = ActivityFilter.all {
        didSet { if filter != oldValue { rebuildTableCache() } }
    }
    /// 当前高亮的请求 ID（时间线点击行设置）；只影响强调与列表行底色，不增删列表行。
    @Published private(set) var highlightedRequestID: UUID?
    @Published private(set) var activeCount: Int = 0
    @Published private(set) var capacity: Int = 0
    @Published private(set) var evictedCount: Int = 0
    /// 展开详情的请求集合。放在 ObservableObject 上，避开仅 CLT 环境下 `@State` 宏不可用。
    @Published private(set) var expandedIDs: Set<UUID> = []
    /// 请求表的可见行与各筛选项命中数只在数据、搜索或筛选变化时计算一次。
    private(set) var visibleRows: [ActivityRowModel] = []
    private var filterCounts: [ActivityFilter: Int] = [:]

    private var timer: Timer?
    private var assigner = ActivityColorAssigner()
    private var colorSlots: [UUID: Int] = [:]
    /// 最近一次快照中未变请求的展示模型，刷新时按请求 ID 与值复用。
    private var appliedPresentations: [UUID: AppliedPresentation] = [:]
    /// 最近一次快照的生成时刻；终态驻留以它为参考（暂停时冻结，恢复后按新快照计算）。
    private(set) var generatedAt: Date = Date()
    private let snapshotProvider: () -> ActivitySnapshot

    /// 默认读前端内存镜像（核心经传输层每秒推送，见 `CoreLive.accept`），不直接碰核心独占的 `ActivityStore`。
    init(snapshotProvider: @escaping () -> ActivitySnapshot = { CoreLive.mirroredActivity() }) {
        self.snapshotProvider = snapshotProvider
    }

    private let pollInterval: TimeInterval = 1

    private struct AppliedPresentation {
        let request: ActivityRequest
        let requestRow: ActivityRowModel
        let attemptRows: [ActivityRowModel]
        let reusable: Bool
    }

    func start() {
        guard timer == nil else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    deinit { timer?.invalidate() }

    /// 暂停时只冻结展示，恢复即取到最新数据。
    func refresh() {
        guard !paused else { return }
        refreshFromStore()
    }

    func togglePause() {
        paused.toggle()
        if !paused { refresh() }
    }

    func ingest(rows: [ActivityRowModel], requestRows: [ActivityRowModel]? = nil,
                activeCount: Int, capacity: Int = 0, evictedCount: Int = 0,
                generatedAt: Date = Date()) {
        let sorted = rows.sorted(by: Self.newestFirst)
        let sortedRequestRows = (requestRows ?? rows).sorted(by: Self.newestFirst)
        var tableChanged = false
        if sorted != self.rows {
            self.rows = sorted
            tableChanged = true
        }
        if sortedRequestRows != self.requestRows {
            self.requestRows = sortedRequestRows
            tableChanged = true
        }
        if self.activeCount != activeCount { self.activeCount = activeCount }
        if self.capacity != capacity { self.capacity = capacity }
        if self.evictedCount != evictedCount { self.evictedCount = evictedCount }
        if tableChanged { rebuildTableCache() }
        // 重读同一帧不重置起点，避免断线时重复播放。保留相邻快照之间的时间差，
        // 消除前端轮询早晚几毫秒造成的左右抖动，不依赖核心与前端的绝对时钟同步。
        if !hasTimelineSnapshot || self.generatedAt != generatedAt {
            // 没有新请求时，最近完成的时间条仍需左移，时间线才会按快照时刻推进。
            if !tableChanged, chartExpanded, let latest = self.requestRows.compactMap(\.endedAt).max(),
               self.generatedAt.timeIntervalSince(latest) < Double(timeWindow.rawValue) {
                objectWillChange.send()
            }
            let now = ProcessInfo.processInfo.systemUptime
            let delta = generatedAt.timeIntervalSince(self.generatedAt)
            let predicted = timelineAnchor + delta
            timelineAnchor = hasTimelineSnapshot && delta > 0 && abs(predicted - now) < 0.25 ? predicted : now
            hasTimelineSnapshot = true
        }
        self.generatedAt = generatedAt
        if let id = highlightedRequestID, !self.requestRows.contains(where: { $0.id == id }) {
            highlightedRequestID = nil
        }
        // 同一请求的多次尝试共用请求颜色，方便在列表里认出它们属于同一条链。
        colorSlots = assigner.assign(ids: activeRows.map(\.id))
    }

    /// 列表排序：请求仍按开始时间最新在前；同一请求内按尝试倒序（最新一次在最上面）。
    /// 这样一次请求的旧尝试不会被其它并发请求插开，自动切换链在列表里保持相邻。
    private static func newestFirst(_ a: ActivityRowModel, _ b: ActivityRowModel) -> Bool {
        if a.groupStartedAt != b.groupStartedAt { return a.groupStartedAt > b.groupStartedAt }
        if a.groupID != b.groupID { return a.groupID.uuidString > b.groupID.uuidString }
        if a.attemptIndex != b.attemptIndex { return a.attemptIndex > b.attemptIndex }
        return a.id.uuidString > b.id.uuidString
    }

    /// 按行重建表格缓存：筛选与计数都以「一行 = 一次上游尝试」为单位，不再沿请求展开整组。
    /// 顺序保持原有分组导航：进行中的请求组在前，同一请求的尝试行相邻（新 → 旧）。
    private func rebuildTableCache() {
        let searched = searchedRows
        let matching = searched.filter(filter.includes)
        filterCounts = Dictionary(uniqueKeysWithValues: ActivityFilter.allCases.map { item in
            (item, searched.reduce(0) { $0 + (item.includes($1) ? 1 : 0) })
        })
        let active = Set(matching.filter(\.isActive).map(\.groupID))
        visibleRows = matching.filter { active.contains($0.groupID) }
            + matching.filter { !active.contains($0.groupID) }
    }

    func filterCount(for filter: ActivityFilter) -> Int {
        filterCounts[filter] ?? 0
    }

    /// 进行中请求按开始时间升序（旧 → 新），供时间线与进行中概况使用。
    var activeRows: [ActivityRowModel] {
        requestRows.filter { $0.isActive }.sorted(by: Self.oldestFirst)
    }

    private static func oldestFirst(_ a: ActivityRowModel, _ b: ActivityRowModel) -> Bool {
        if a.groupStartedAt != b.groupStartedAt { return a.groupStartedAt < b.groupStartedAt }
        if a.groupID != b.groupID { return a.groupID.uuidString < b.groupID.uuidString }
        if a.attemptIndex != b.attemptIndex { return a.attemptIndex < b.attemptIndex }
        return a.id.uuidString < b.id.uuidString
    }

    var searchedRows: [ActivityRowModel] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return rows }
        return rows.filter { $0.matches(query) }
    }

    var statusSummary: String {
        if paused { return "显示已暂停" }
        let head = activeCount > 0 ? "\(activeCount) 个请求进行中" : "当前没有进行中的请求"
        let requests = requestRows.count
        guard rows.count != requests else { return "\(head) · 最近 \(requests) 条" }
        return "\(head) · 最近 \(requests) 个请求 · \(rows.count) 条尝试记录"
    }

    /// 当前高亮对象说明（仅提示，不改动列表内容）。
    var highlightLabel: String? {
        guard let id = highlightedRequestID else { return nil }
        let short = requestRows.first(where: { $0.id == id })?.shortID
            ?? rows.first(where: { $0.groupID == id })?.shortID
            ?? ActivityRowModel.shortID(for: id)
        return "· 已高亮 请求 #\(short)"
    }

    func color(for id: UUID) -> Color {
        if let slot = colorSlots[id] { return ActivityPalette.color(forSlot: slot) }
        return ActivityPalette.color(forSlot: id.hashValue)
    }

    func toggle(request id: UUID) {
        highlightedRequestID = highlightedRequestID == id ? nil : id
    }

    func clearSelection() { highlightedRequestID = nil }

    func isExpanded(_ id: UUID) -> Bool { expandedIDs.contains(id) }

    func toggleExpanded(_ id: UUID) {
        if expandedIDs.contains(id) { expandedIDs.remove(id) } else { expandedIDs.insert(id) }
    }

    /// 某请求是否与当前选择相关（不被灰化）。逐次尝试行按所属请求匹配。
    func isRequestRelated(_ row: ActivityRowModel) -> Bool {
        guard let id = highlightedRequestID else { return true }
        return row.groupID == id
    }

    /// 列表行是否应加高亮底色：无高亮对象时不加；高亮某请求时，同请求的逐次尝试行同样高亮。
    func isRowHighlighted(_ row: ActivityRowModel) -> Bool {
        guard highlightedRequestID != nil else { return false }
        return isRequestRelated(row)
    }

    /// 复制当前可见列表为纯文本（不含正文 / 凭据）。
    func copyText() -> String {
        visibleRows.map { row in
            [
                ActivityFormat.time(row.startedAt),
                row.protocolKind.badgeTitle,
                row.routeName,
                row.identityModelText,
                row.statusText,
                row.attemptProgressText ?? "",
                "\(ActivityFormat.tokenCell(row.tokens.input))/\(ActivityFormat.tokenCell(row.tokens.output))",
                row.durationText,
                "\(PerformanceLabel.ttft) \(row.ttftText)",
                "\(PerformanceLabel.tpsIncludingTTFT) \(row.tpsIncludingTTFTText)",
                "\(PerformanceLabel.tps) \(row.tpsExcludingTTFTText)",
            ]
            .filter { !$0.isEmpty }
            .joined(separator: "  ")
        }.joined(separator: "\n")
    }
}

// MARK: - 后端接入缝（只消费 ActivitySnapshot；默认来源是 CoreLive 镜像）

extension ActivityViewModel {
    func refreshFromStore() {
        apply(snapshotProvider())
    }

    func apply(_ snapshot: ActivitySnapshot) {
        var requestRows: [ActivityRowModel] = []
        var attemptRows: [ActivityRowModel] = []
        var nextPresentations: [UUID: AppliedPresentation] = [:]
        requestRows.reserveCapacity(snapshot.requests.count)
        for request in snapshot.requests {
            let cached = appliedPresentations[request.id]
            if let cached, cached.reusable, cached.request == request {
                requestRows.append(cached.requestRow)
                attemptRows.append(contentsOf: cached.attemptRows)
                nextPresentations[request.id] = cached
            } else {
                let requestRow = ActivityRowModel(request: request)
                let rows = ActivityRowModel.attemptRows(for: request, asOf: snapshot.generatedAt)
                requestRows.append(requestRow)
                attemptRows.append(contentsOf: rows)
                nextPresentations[request.id] = AppliedPresentation(
                    request: request,
                    requestRow: requestRow,
                    attemptRows: rows,
                    // 缺少尝试耗时时 elapsed 依赖快照时刻，这类行不跨快照复用。
                    reusable: request.attempts.allSatisfy { $0.durationMS != nil })
            }
        }
        appliedPresentations = nextPresentations
        ingest(rows: attemptRows, requestRows: requestRows,
               activeCount: snapshot.activeCount,
               capacity: snapshot.capacity,
               evictedCount: snapshot.evictedCount,
               generatedAt: snapshot.generatedAt)
    }
}

extension ActivityRowModel {
    /// 由后端 `ActivityRequest` 构造 UI 行；只读已观测字段，不做推测。
    init(request: ActivityRequest) {
        let current = request.attempts.last(where: { $0.id == request.selectedAttempt })
            ?? request.attempts.last
        self.init(
            id: request.id,
            shortID: ActivityRowModel.shortID(for: request.id),
            startedAt: request.startedAt,
            endedAt: request.endedAt,
            protocolKind: ActivityProtocolKind(rawValue: request.endpoint) ?? .chat,
            routeName: request.routeName.isEmpty ? request.route : request.routeName,
            phase: ActivityPhase(request.status),
            upstreamProvider: current?.provider,
            upstreamModel: current?.model,
            selectedAttempt: request.selectedAttempt,
            attempts: request.attempts.map(ActivityAttemptModel.init(attempt:)),
            didFallback: !request.fallbacks.isEmpty || request.attempts.count > 1,
            tokens: request.tokens,
            performance: request.performance,
            requestShape: request.requestShape,
            failureReason: request.failureReason,
            statusCode: request.statusCode,
            outcome: request.outcome,
            elapsedMS: request.elapsedMS,
            firstOutputMS: current?.firstOutputMS, lastOutputMS: current?.lastOutputMS,
            currentAttemptMS: current?.durationMS
        )
    }

    /// 把一次请求展开成逐次尝试行：最新尝试在最上，旧尝试在下并各自陈述本次尝试的结局。
    /// 同一次请求的所有行共享 `requestID` 与短 ID，排序时保持相邻，不会被并发请求插开。
    static func attemptRows(for request: ActivityRequest, asOf: Date) -> [ActivityRowModel] {
        let attempts = request.attempts
        guard !attempts.isEmpty else {
            // 还没观测到上游尝试（例如路由前失败）：保留一条请求级行，避免记录消失。
            return [ActivityRowModel(request: request)]
        }
        let total = attempts.count
        let protocolKind = ActivityProtocolKind(rawValue: request.endpoint) ?? .chat
        let routeName = request.routeName.isEmpty ? request.route : request.routeName
        let shortID = shortID(for: request.id)
        let requestPhase = ActivityPhase(request.status)
        // 所属请求是否发生过自动切换：每次尝试行都带上，供「自动切换」筛选逐行命中。
        let requestDidFallback = !request.fallbacks.isEmpty || total > 1
        return (0..<total).reversed().map { index in
            let attempt = attempts[index]
            let isLatest = index == total - 1
            let phase: ActivityPhase = isLatest ? requestPhase : .fallenBack
            let endedAt = attempt.endedAt ?? (isLatest ? request.endedAt : nil)
            // 已终结的尝试用后端单调时钟；仍在途的最新尝试按快照时刻估算。
            let elapsed: Int
            if let duration = attempt.durationMS {
                elapsed = duration
            } else {
                let end = endedAt ?? asOf
                elapsed = max(0, Int(end.timeIntervalSince(attempt.startedAt) * 1000))
            }
            let next = index + 1 < total ? attempts[index + 1] : nil
            return ActivityRowModel(
                id: attemptRowID(requestID: request.id, attempt: attempt.id),
                shortID: shortID,
                startedAt: attempt.startedAt,
                endedAt: endedAt,
                protocolKind: protocolKind,
                routeName: routeName,
                phase: phase,
                upstreamProvider: attempt.provider,
                upstreamModel: attempt.model,
                selectedAttempt: isLatest ? request.selectedAttempt : attempt.id,
                attempts: [],
                didFallback: requestDidFallback,
                tokens: attempt.tokens,
                performance: attempt.performance,
                requestShape: request.requestShape,
                failureReason: attempt.reason,
                statusCode: attempt.statusCode,
                outcome: attempt.outcome.rawValue,
                elapsedMS: elapsed,
                requestID: request.id,
                requestStartedAt: request.startedAt,
                attemptIndex: attempt.id,
                attemptCount: total,
                requestElapsedMS: request.elapsedMS,
                fallbackTo: next?.label,
                attemptResult: ActivityAttemptResult(attempt.outcome),
                firstOutputMS: attempt.firstOutputMS, lastOutputMS: attempt.lastOutputMS,
                currentAttemptMS: attempt.durationMS
            )
        }
    }

    /// 尝试行 ID：保留请求 ID 的前 14 字节，尾部写入尝试序号。
    /// 跨刷新稳定（展开状态不丢），且同一请求内不同尝试互不相同。
    static func attemptRowID(requestID: UUID, attempt: Int) -> UUID {
        var bytes = requestID.uuid
        bytes.14 = 0xE1
        bytes.15 = UInt8(truncatingIfNeeded: attempt)
        return UUID(uuid: bytes)
    }
}

extension ActivityPhase {
    init(_ status: ActivityStatus) {
        switch status {
        case .inFlight: self = .inFlight
        case .receiving: self = .receiving
        case .succeeded: self = .succeeded
        case .failed: self = .failed
        case .cancelled: self = .cancelled
        }
    }
}

extension ActivityAttemptModel {
    init(attempt: ActivityAttempt) {
        self.init(
            attempt: attempt.id,
            provider: attempt.provider,
            model: attempt.model,
            label: attempt.label,
            statusCode: attempt.statusCode,
            outcome: ActivityAttemptResult(attempt.outcome),
            durationMS: attempt.durationMS,
            tokens: attempt.tokens,
            ttftMS: attempt.performance?.ttftMS,
            reason: attempt.reason
        )
    }
}

extension ActivityAttemptResult {
    init(_ outcome: ActivityAttemptOutcome) {
        switch outcome {
        case .pending: self = .pending
        case .success: self = .success
        case .httpError: self = .httpError
        case .networkError: self = .networkError
        case .streamError: self = .streamError
        case .cancelled: self = .cancelled
        case .clientError: self = .clientError
        }
    }
}
