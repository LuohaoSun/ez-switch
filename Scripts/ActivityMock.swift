import SwiftUI

// 仅用于独立演示。生产配置和设置窗口不参与编译。
enum EndpointKind: String { case chat, responses, messages, gemini, images }
extension EnvironmentValues {
    var settingsPageActive: Bool { true }
}
enum SettingsSection {
    case activity
    var title: String { "活动" }
}
struct WindowActivator: View { var body: some View { EmptyView() } }

@main
struct ActivityMockApp: App {
    private let feed = ActivityMockFeed()

    var body: some Scene {
        Window("活动 · 模拟", id: "activity-mock") {
            LogWindowView(snapshotProvider: feed.snapshot)
                .frame(minWidth: LogWindowView.minimumWidth, minHeight: 420)
                .navigationTitle("活动 · 模拟")
                .navigationSubtitle("模拟数据 · 离线演示")
        }
        .defaultSize(width: 1120, height: 760)
        .windowResizability(.contentMinSize)
    }
}

/// 每条通道的旧请求完成时，下一个请求刚好开始。直接按时钟生成快照，
/// 暂停、恢复和长时间挂起都不需要重放事件或维持额外定时器。
private struct ActivityMockFeed {
    private struct Lane {
        let route: String
        let endpoint: String
        let provider: String
        let model: String
        let period: Int
        let phase: Int
    }

    private let origin = Date()
    private let lanes = [
        Lane(route: "main", endpoint: "responses", provider: "DeepSeek", model: "deepseek-v4", period: 40_000, phase: 11_000),
        Lane(route: "ultra", endpoint: "messages", provider: "Anthropic", model: "claude-opus", period: 40_000, phase: 31_000),
        Lane(route: "review", endpoint: "gemini", provider: "Google", model: "gemini-pro", period: 16_000, phase: 8_000),
        Lane(route: "sub", endpoint: "chat", provider: "DeepSeek", model: "deepseek-flash", period: 13_000, phase: 6_000)
    ]

    func snapshot() -> ActivitySnapshot {
        let clock = max(0, Int(Date().timeIntervalSince(origin) * 1000))
        let now = origin.addingTimeInterval(Double(clock) / 1000)
        var rows: [ActivityRequest] = []
        for (lane, plan) in lanes.enumerated() {
            let current = (clock + plan.phase) / plan.period
            // 包含与十五分钟窗口左边界相交的请求。
            for index in (current - 900_000 / plan.period - 1)...current {
                let start = index * plan.period - plan.phase
                guard start + plan.period > clock - 900_000 else { continue }
                rows.append(request(lane: lane, index: index, start: start, clock: clock))
            }
        }
        rows.sort {
            if ($0.endedAt == nil) != ($1.endedAt == nil) { return $0.endedAt == nil }
            return $0.startedAt > $1.startedAt
        }
        return ActivitySnapshot(generatedAt: now, activeCount: lanes.count, capacity: 300,
                                evictedCount: 0, requests: rows)
    }

    private func request(lane: Int, index: Int, start: Int, clock: Int) -> ActivityRequest {
        let plan = lanes[lane]
        let began = origin.addingTimeInterval(Double(start) / 1000)
        func date(_ ms: Int) -> Date { began.addingTimeInterval(Double(ms) / 1000) }
        let age = min(clock - start, plan.period)
        let done = age == plan.period
        // 固定 ID 让时间线选择、搜索和展开详情在刷新前后指向同一条请求。
        let seed = UInt32(truncatingIfNeeded: index * 4 + lane) &* 2_654_435_761 &+ 0x5EA17265
        let id = UUID(uuidString: String(format: "%08X-0000-4000-8000-000000000000", seed))!
        let input = 4_200 + Int(seed % 104_000)
        var attempts: [ActivityAttempt] = []
        var fallbacks: [ActivityFallback] = []
        let label = "\(plan.provider) · \(plan.model)"
        let retry = lane == 3 && !index.isMultiple(of: 2)
        let offset = retry ? 3_200 : 0
        if retry {
            let previous = "OpenAI · gpt-5"
            let switched = age >= offset
            attempts.append(ActivityAttempt(id: 1, remoteID: "primary", provider: "OpenAI", model: "gpt-5",
                label: previous, source: "api", endpoint: plan.endpoint, startedAt: began,
                endedAt: switched ? date(offset) : nil, durationMS: min(age, offset),
                outcome: switched ? .httpError : .pending, statusCode: switched ? 429 : nil,
                reason: switched ? "HTTP 429" : nil, tokens: UsageTokens(), performance: nil))
            if switched {
                fallbacks.append(ActivityFallback(id: 1, from: previous, to: label,
                                                  reason: .httpStatus(429), at: date(offset)))
            }
        }

        // 两条错开 20 秒的长流，先生成再停顿；review 在等待后交付或返回 503。
        let failed = lane == 2 && (index + 1).isMultiple(of: 3)
        let first = lane == 2 ? 15_800 : 900 + Int(seed % 1_400)
        let duration = age - offset
        // review 模拟末尾集中到达的短回复，进行中只有首字等待。
        let hasOutput = !failed && duration >= first && (lane != 2 || done)
        let last = lane < 2 && !done ? min(duration, 9_700) : duration
        let generated = max(0, last - first)
        let output = max(2, generated * (65 + Int(seed % 55)) / 1000)
        let tokens = hasOutput ? UsageTokens(input: input, output: output, cachedInput: input * 9 / 10,
                                             reasoning: output / 5) : UsageTokens()
        let timing = TTFTBreakdown(preparationMS: 12, connectionMS: 74, uploadMS: 160,
                                   responseWaitMS: Double(first - 301), firstOutputMS: 55)
        let performance = hasOutput ? UsagePerformance(streaming: true, ttftMS: Double(first),
            requestTTFTMS: Double(offset + first), generationMS: done ? Double(generated) : nil,
            outputDeltaCount: max(2, output / 2), breakdown: timing) : nil
        let code: Int? = done && failed ? 503 : (hasOutput ? 200 : nil)
        let reason = done && failed ? "HTTP 503" : nil
        if duration >= 0 {
            attempts.append(ActivityAttempt(id: attempts.count + 1, remoteID: plan.model,
                provider: plan.provider, model: plan.model, label: label, source: "api", endpoint: plan.endpoint,
                startedAt: date(offset), endedAt: done ? date(age) : nil, durationMS: duration,
                outcome: done ? (failed ? .httpError : .success) : .pending, statusCode: code,
                reason: reason, tokens: tokens, performance: performance,
                firstOutputMS: hasOutput ? first : nil, lastOutputMS: hasOutput ? last : nil))
        }
        return ActivityRequest(id: id, route: plan.route, routeName: plan.route, endpoint: plan.endpoint,
            method: "POST", startedAt: began, endedAt: done ? date(age) : nil,
            status: done ? (failed ? .failed : .succeeded) : (hasOutput ? .receiving : .inFlight),
            elapsedMS: age, outcome: done ? (failed ? "httpError" : "success") : nil,
            statusCode: code, failureReason: reason, firstResponseAt: hasOutput ? date(offset + first - 55) : nil,
            selectedAttempt: hasOutput ? attempts.count : nil, attempts: attempts, fallbacks: fallbacks,
            tokens: tokens, performance: performance,
            requestShape: RequestShape(bodyBytes: input * 4, messageCount: 12 + input / 1200, reasoningBlocks: 3))
    }
}
