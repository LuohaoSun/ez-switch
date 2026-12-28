import Foundation
import Testing
import SwiftUI
@testable import EZSwitch

/// 活动页 UI 模型：状态文案 / 色调、token 不伪造、回退链与用量覆盖、
/// palette 颜色稳定性、时间线 ↔ 表高亮（不改动列表）、搜索与排序。
///
/// 数据经 `ingest(rows:...)` 注入，不依赖后端 `ActivityStore`，因此可离线覆盖边界。
@MainActor
@Suite("Activity view model")
struct ActivityViewModelTests {

    // MARK: - 夹具

    private func attempt(_ n: Int,
                         provider: String = "OpenAI",
                         model: String = "gpt-5",
                         status: Int? = 200,
                         outcome: ActivityAttemptResult = .success,
                         durationMS: Int? = 800,
                         tokens: UsageTokens = UsageTokens(),
                         ttftMS: Double? = nil,
                         reason: String? = nil) -> ActivityAttemptModel {
        ActivityAttemptModel(attempt: n, provider: provider, model: model,
                             label: "\(provider) · \(model)", statusCode: status,
                             outcome: outcome, durationMS: durationMS,
                             tokens: tokens, ttftMS: ttftMS, reason: reason)
    }

    private func row(id: UUID = UUID(),
                     shortID: String = "ABCD",
                     startedAt: Date = Date(),
                     endedAt: Date? = nil,
                     protocolKind: ActivityProtocolKind = .chat,
                     routeName: String = "main",
                     phase: ActivityPhase = .succeeded,
                     upstream: (String, String)? = ("OpenAI", "gpt-5"),
                     selectedAttempt: Int? = nil,
                     attempts: [ActivityAttemptModel] = [],
                     didFallback: Bool = false,
                     tokens: UsageTokens = UsageTokens(),
                     performance: UsagePerformance? = nil,
                     failureReason: String? = nil,
                     elapsedMS: Int = 1000,
                     statusCode: Int? = nil,
                     attemptResult: ActivityAttemptResult? = nil) -> ActivityRowModel {
        ActivityRowModel(id: id, shortID: shortID, startedAt: startedAt, endedAt: endedAt,
                         protocolKind: protocolKind, routeName: routeName, phase: phase,
                         upstreamProvider: upstream?.0, upstreamModel: upstream?.1,
                         selectedAttempt: selectedAttempt, attempts: attempts,
                         didFallback: didFallback, tokens: tokens, performance: performance,
                         failureReason: failureReason, statusCode: statusCode,
                         elapsedMS: elapsedMS, attemptResult: attemptResult)
    }

    @Test func timingUsesItsOwnScopeWithoutRequiringTPS() {
        let parts = TTFTBreakdown(preparationMS: 10, connectionMS: 10, uploadMS: 40,
                                  responseWaitMS: 30, firstOutputMS: 10)
        let perf = UsagePerformance(streaming: true, ttftMS: 100, requestTTFTMS: 200, breakdown: parts)
        var item = row(performance: perf)
        #expect(item.requestPerformanceDetail == nil)
        #expect(item.ttftBreakdown?.networkShare == 0.25)
        item.requestID = UUID()
        #expect(item.ttftBreakdown?.networkShare == 0.5)
        item.phase = .cancelled
        #expect(item.ttftBreakdown == nil)
        #expect(row(performance: UsagePerformance(streaming: true, ttftMS: 5)).ttftBreakdown == nil)
    }

    /// 后端 `ActivityRequest` 夹具：用于覆盖 `apply(_:)` 快照接入缝（含 `generatedAt` 计时）。
    private func request(id: UUID,
                         status: ActivityStatus,
                         startedAt: Date,
                         endedAt: Date?,
                         attempts: [ActivityAttempt] = [],
                         selectedAttempt: Int? = nil,
                         tokens: UsageTokens = UsageTokens(),
                         performance: UsagePerformance? = nil,
                         failureReason: String? = nil,
                         elapsedMS: Int = 1_200) -> ActivityRequest {
        ActivityRequest(id: id, route: "main", routeName: "main", endpoint: "chat", method: "POST",
                        startedAt: startedAt, endedAt: endedAt, status: status, elapsedMS: elapsedMS,
                        outcome: nil, statusCode: 200, failureReason: failureReason,
                        firstResponseAt: nil, selectedAttempt: selectedAttempt,
                        attempts: attempts, fallbacks: [],
                        tokens: tokens, performance: performance)
    }

    private func storedAttempt(_ n: Int,
                               provider: String = "OpenAI",
                               model: String = "gpt-5",
                               startedAt: Date,
                               endedAt: Date?,
                               durationMS: Int?,
                               statusCode: Int?,
                               outcome: ActivityAttemptOutcome,
                               tokens: UsageTokens = UsageTokens(),
                               performance: UsagePerformance? = nil,
                               reason: String? = nil) -> ActivityAttempt {
        ActivityAttempt(id: n, remoteID: "remote-\(n)", provider: provider, model: model,
                        label: "\(provider) · \(model)", source: "api", endpoint: "chat",
                        startedAt: startedAt, endedAt: endedAt, durationMS: durationMS,
                        outcome: outcome, statusCode: statusCode, reason: reason,
                        tokens: tokens, performance: performance)
    }

    /// 两次尝试的回退请求：第一次 429，第二次成功。
    private func makeFallbackModel() -> (ActivityViewModel, UUID) {
        let model = ActivityViewModel()
        // 避免随机短 ID 也包含搜索词「429」，导致同组的成功行命中。
        let id = UUID(uuidString: "ABCD0000-0000-4000-8000-000000000001")!
        let t0 = Date(timeIntervalSince1970: 90_000)
        let first = storedAttempt(1, provider: "OpenAI", model: "gpt-5", startedAt: t0,
                                  endedAt: t0.addingTimeInterval(0.8), durationMS: 800,
                                  statusCode: 429, outcome: .httpError, reason: "HTTP 429")
        let second = storedAttempt(2, provider: "DeepSeek", model: "deepseek-chat",
                                   startedAt: t0.addingTimeInterval(0.8),
                                   endedAt: t0.addingTimeInterval(2.0), durationMS: 1_200,
                                   statusCode: 200, outcome: .success,
                                   tokens: UsageTokens(input: 10, output: 20),
                                   performance: performance(ttft: 100, requestTTFT: 999, generation: 400))
        let entry = request(id: id, status: .succeeded, startedAt: t0,
                            endedAt: t0.addingTimeInterval(2.0),
                            attempts: [first, second], selectedAttempt: 2,
                            tokens: UsageTokens(input: 10, output: 20),
                            performance: performance(ttft: 100, requestTTFT: 999, generation: 400),
                            elapsedMS: 2_000)
        model.apply(ActivitySnapshot(generatedAt: t0.addingTimeInterval(2.0), activeCount: 0,
                                     capacity: 300, evictedCount: 0, requests: [entry]))
        return (model, id)
    }

    // MARK: - 状态文案与色调

    @Test("状态文案与色调")
    func statusTextAndTone() {
        #expect(row(phase: .inFlight).statusText == "等待响应")
        #expect(row(phase: .inFlight).tone == .neutral)

        #expect(row(phase: .receiving).statusText == "接收响应")
        #expect(row(phase: .receiving).tone == .active)

        #expect(row(phase: .succeeded).statusText == "✓ 已完成")
        #expect(row(phase: .succeeded).tone == .ok)

        #expect(row(phase: .succeeded, didFallback: true).statusText == "✓ 切换成功")
        #expect(row(phase: .succeeded, didFallback: true).tone == .warn)

        #expect(row(phase: .failed).statusText == "! 失败")
        #expect(row(phase: .failed).tone == .fail)

        #expect(row(phase: .cancelled).statusText == "已取消")
        #expect(row(phase: .cancelled).tone == .neutral)

        // 逐次尝试行：失败的旧尝试显示失败与 HTTP 码，不被「已切换」覆盖。
        #expect(row(phase: .fallenBack, statusCode: 429).statusText == "! 失败 429")
        #expect(row(phase: .fallenBack).statusText == "! 失败")
        #expect(row(phase: .fallenBack, attemptResult: .networkError).statusText == "! 连接失败")
        #expect(row(phase: .fallenBack, attemptResult: .streamError).statusText == "! 传输中断")
        #expect(row(phase: .fallenBack, attemptResult: .cancelled).statusText == "已取消")
        #expect(row(phase: .fallenBack).tone == .fail)
        #expect(row(phase: .fallenBack, attemptResult: .cancelled).tone == .warn)
        #expect(row(phase: .failed, statusCode: 503).statusText == "! 失败 503")
        // 尝试结局优先于 HTTP 状态：响应头 2xx 但传输中断，不会写成「失败 200」。
        #expect(row(phase: .failed, statusCode: 200, attemptResult: .streamError).statusText == "! 传输中断")
        #expect(row(phase: .fallenBack, statusCode: 200, attemptResult: .streamError).graphStatusText == "传输中断")
    }

    @Test("receiving 视为进行中，终态不再活跃")
    func isActiveReflectsPhase() {
        #expect(row(phase: .inFlight).isActive)
        #expect(row(phase: .receiving).isActive)
        #expect(!row(phase: .succeeded).isActive)
        #expect(!row(phase: .failed).isActive)
        #expect(!row(phase: .cancelled).isActive)
        #expect(!row(phase: .fallenBack).isActive)
    }

    // MARK: - 紧凑状态文案（时间线）

    @Test("紧凑状态只陈述快照证据：切换后加前缀，不声称正在切换")
    func compactStatusTextFollowsSnapshotEvidence() {
        #expect(row(phase: .inFlight).graphStatusText == "等待响应")
        #expect(row(phase: .receiving).graphStatusText == "接收响应")
        #expect(row(phase: .inFlight, didFallback: true).graphStatusText == "切换后等待")
        #expect(row(phase: .receiving, didFallback: true).graphStatusText == "切换后接收")
        // 快照没有「正在切换」这一阶段，因此不出现进度式切换文案。
        for phase in [ActivityPhase.inFlight, .receiving] {
            #expect(!row(phase: phase, didFallback: true).graphStatusText.contains("正在切换"))
        }
        // 逐次尝试行只陈述本次尝试：所属请求切换过也不写「切换后」，成功不写成「切换成功」。
        var liveAttempt = row(phase: .inFlight, didFallback: true)
        liveAttempt.requestID = UUID()
        #expect(liveAttempt.graphStatusText == "等待响应")
        #expect(liveAttempt.statusText == "等待响应")
        var succeededAttempt = row(phase: .succeeded, didFallback: true)
        succeededAttempt.requestID = UUID()
        #expect(succeededAttempt.statusText == "✓ 已完成")
        #expect(succeededAttempt.graphStatusText == "已完成")
        #expect(succeededAttempt.tone == .ok)
        // 失败尝试行的时间线状态带 HTTP 码，不写「已切换」。
        var failedAttempt = row(phase: .fallenBack, statusCode: 403, attemptResult: .httpError)
        failedAttempt.requestID = UUID()
        #expect(failedAttempt.graphStatusText == "失败 403")
    }

    // MARK: - token 不伪造

    @Test("未报告 token 显示 —，已报告用千分位")
    func tokenCellNeverFabricates() {
        #expect(ActivityFormat.tokenCell(nil) == "—")
        #expect(ActivityFormat.tokens(nil) == "—")
        #expect(ActivityFormat.tokenCell(620) == "620")
        #expect(ActivityFormat.tokenCell(12_480) == "12,480")
        #expect(ActivityFormat.seconds(nil) == "—")
        #expect(ActivityFormat.seconds(nil as Double?) == "—")
    }

    @Test("超长 token 退化为 compact，不撑破窄列")
    func tokenCellCompactsLargeValues() {
        #expect(ActivityFormat.tokenCell(1_234_567) == "1.2M")
    }

    // MARK: - 状态短语（outcome 优先）

    @Test("outcome 优先于状态码：2xx + 传输中断不显示成功")
    func statusPhrasePrefersOutcome() {
        #expect(ActivityStatusPhrase.phrase(statusCode: 200, outcome: .streamError) == "传输中断")
        #expect(ActivityStatusPhrase.phrase(statusCode: 200, outcome: .cancelled) == "已取消")
        #expect(ActivityStatusPhrase.phrase(statusCode: 200, outcome: .success) == "成功")
        #expect(ActivityStatusPhrase.phrase(statusCode: nil, outcome: .networkError) == "连接失败")
        #expect(ActivityStatusPhrase.phrase(statusCode: 429, outcome: .httpError) == "限流")
        #expect(ActivityStatusPhrase.phrase(statusCode: 503, outcome: .httpError) == "服务不可用")
        // 403 只说明被拒绝（WAF、地区限制、额度都可能），不断言为鉴权失败；401 仍是鉴权失败。
        #expect(ActivityStatusPhrase.phrase(statusCode: 403, outcome: .httpError) == "禁止访问")
        #expect(ActivityStatusPhrase.phrase(statusCode: 403, outcome: .httpError) != "鉴权失败")
        #expect(ActivityStatusPhrase.phrase(statusCode: 401, outcome: .httpError) == "鉴权失败")
    }

    // MARK: - 失败详情行

    @Test("失败尝试展开：首句只写失败与 HTTP 码，失败日志单独一行原样保留脱敏 reason；403 不写成鉴权失败")
    func failedAttemptDetailKeepsSanitizedReasonOnItsOwnLine() {
        let reason = "message=balance billing is disabled for this key; redeem or upgrade a plan to continue; "
            + "type=forbidden_error; request-id=req-1"
        var forbidden = row(phase: .fallenBack, failureReason: reason, statusCode: 403, attemptResult: .httpError)
        forbidden.requestID = UUID()
        forbidden.attemptIndex = 1
        forbidden.attemptCount = 2
        forbidden.fallbackTo = "DeepSeek · deepseek-chat"
        let lines = forbidden.detailLines
        #expect(lines[0] == "第 1/2 次尝试失败（HTTP 403），已切换到 DeepSeek · deepseek-chat。")
        // 分号不截断、不拆行：整条脱敏 reason 原样跟在「失败日志：」后面。
        #expect(lines[1] == "失败日志：\(reason)")
        let detail = lines.joined(separator: "\n")
        #expect(!detail.contains("鉴权失败"))
        #expect(forbidden.statusText == "! 失败 403")
        #expect(forbidden.displayStatusText == "! 失败 403")
        #expect(forbidden.graphStatusText == "失败 403")
        #expect(forbidden.tone == .fail)
        #expect(forbidden.emphasis == .alert)

        // 旧核心的连接失败 reason（如 NSURLErrorDomain(-1004)）同样原样保留。
        var network = row(phase: .fallenBack, failureReason: "NSURLErrorDomain(-1004)", attemptResult: .networkError)
        network.requestID = UUID()
        #expect(network.detailLines[0] == "本次尝试失败（连接失败），已切换到 下一个候选模型。")
        #expect(network.detailLines[1] == "失败日志：NSURLErrorDomain(-1004)")
        #expect(network.statusText == "! 连接失败")

        // 最终失败的尝试行同样：首句 + 独立失败日志行。
        var final = row(phase: .failed, failureReason: "HTTP 503 Service Unavailable",
                        statusCode: 503, attemptResult: .httpError)
        final.requestID = UUID()
        #expect(final.detailLines[0] == "本次尝试失败（HTTP 503），没有可用的候选模型。")
        #expect(final.detailLines[1] == "失败日志：HTTP 503 Service Unavailable")

        // 旧核心只有 HTTP 状态（reason 为空或就是裸 `HTTP 403`）：如实提示未提供详情，不猜测原因。
        for legacyReason in [String?.none, "HTTP 403", "   "] {
            var legacy = row(phase: .fallenBack, failureReason: legacyReason, statusCode: 403, attemptResult: .httpError)
            legacy.requestID = UUID()
            #expect(legacy.detailLines.contains("未提供失败详情（仅记录了 HTTP 403）。"))
            #expect(!legacy.detailLines.joined(separator: "\n").contains("鉴权失败"))
        }
        var noStatus = row(phase: .failed, attemptResult: .httpError)
        noStatus.requestID = UUID()
        #expect(noStatus.detailLines.contains("未提供失败详情。"))

        // 请求级失败行（没有上游尝试）也把原因放在独立的失败日志行。
        let requestLevel = row(phase: .failed, failureReason: "connect: connection refused")
        #expect(requestLevel.detailLines[0] == "上游请求失败，没有可用的候选模型。")
        #expect(requestLevel.detailLines[1] == "失败日志：connect: connection refused")
    }

    // MARK: - 回退链与用量覆盖

    @Test("回退链按尝试顺序拼接")
    func fallbackChain() {
        let model = row(phase: .succeeded, selectedAttempt: 2, attempts: [
            attempt(1, provider: "OpenAI", status: 429, outcome: .httpError, durationMS: 800),
            attempt(2, provider: "DeepSeek", durationMS: 8400),
        ], didFallback: true)
        #expect(model.attemptChainText == "OpenAI 限流（429，0.8 s） → DeepSeek 成功（200，8.4 s）")
    }

    @Test("单次尝试没有回退链")
    func singleAttemptHasNoChain() {
        let model = row(attempts: [attempt(1)])
        #expect(model.attemptChainText == nil)
    }

    @Test("用量覆盖说明指明 token 来自哪次尝试")
    func coverageNoteFromSelectedAttempt() {
        let model = row(phase: .succeeded, selectedAttempt: 2, attempts: [
            attempt(1, status: 429, outcome: .httpError, durationMS: 800),
            attempt(2, provider: "DeepSeek", durationMS: 8400,
                    tokens: UsageTokens(input: 8_920, output: 936)),
        ], didFallback: true, tokens: UsageTokens(input: 8_920, output: 936))
        #expect(model.coverageNote == "第 1 次尝试未上报用量，表中 Token 来自第 2 次尝试。")
    }

    @Test("失败请求不伪造 token，并提示未报告")
    func failedRequestDoesNotFakeTokens() {
        let model = row(phase: .failed, upstream: ("Anthropic", "claude-sonnet-4"),
                        attempts: [attempt(1, provider: "Anthropic", status: nil,
                                           outcome: .networkError, durationMS: 200)],
                        failureReason: "connect: connection refused")
        #expect(model.tokens.input == nil)
        #expect(model.tokens.output == nil)
        let lines = model.detailLines.joined(separator: "\n")
        #expect(lines.contains("connect: connection refused"))
        #expect(lines.contains("上游未上报用量。"))
    }

    @Test("TTFT 只用 performance 度量，不用首字节时刻")
    func ttftComesFromPerformanceOnly() {
        let withTTFT = row(phase: .receiving,
                           performance: UsagePerformance(streaming: true, ttftMS: 700))
        #expect(withTTFT.detailLines.joined(separator: "\n").contains("TTFT 0.7 s"))

        let without = row(phase: .receiving, performance: nil)
        #expect(!without.detailLines.joined(separator: "\n").contains("TTFT"))
    }

    // MARK: - palette 颜色稳定性

    @Test("同一请求跨刷新同色，不同请求在容量内异色，且与数组下标无关")
    func colorsAreStableAndDistinct() {
        let model = ActivityViewModel()
        let a = UUID(), b = UUID()

        model.ingest(rows: [row(id: a, shortID: "A", phase: .receiving),
                            row(id: b, shortID: "B", phase: .receiving)], activeCount: 2)
        let colorA = model.color(for: a)
        let colorB = model.color(for: b)
        #expect(colorA != colorB)

        // 顺序颠倒后颜色不变（不按 index 取色）。
        model.ingest(rows: [row(id: b, shortID: "B", phase: .receiving),
                            row(id: a, shortID: "A", phase: .receiving)], activeCount: 2)
        #expect(model.color(for: a) == colorA)
        #expect(model.color(for: b) == colorB)

        // a 结束后 b 保持颜色，新请求拿到不同颜色。
        let c = UUID()
        model.ingest(rows: [row(id: b, shortID: "B", phase: .receiving),
                            row(id: c, shortID: "C", phase: .receiving)], activeCount: 2)
        #expect(model.color(for: b) == colorB)
        #expect(model.color(for: c) != colorB)
    }

    // MARK: - 时间线 ↔ 表高亮（只高亮，不过滤）

    @Test("选中请求只高亮，不改变列表数量，可取消")
    func requestSelectionHighlightsWithoutFilteringList() {
        let model = ActivityViewModel()
        let first = row(shortID: "AAAA", upstream: ("OpenAI", "gpt-5"))
        let second = row(shortID: "BBBB", upstream: ("DeepSeek", "deepseek-chat"))
        model.ingest(rows: [first, second], activeCount: 0)
        #expect(model.visibleRows.count == 2)

        model.toggle(request: first.id)
        #expect(model.visibleRows.count == 2)
        #expect(Set(model.visibleRows.map(\.id)) == [first.id, second.id])
        #expect(model.highlightLabel == "· 已高亮 请求 #AAAA")
        #expect(model.isRowHighlighted(first))
        #expect(!model.isRowHighlighted(second))

        model.clearSelection()
        #expect(model.visibleRows.count == 2)
        #expect(model.highlightLabel == nil)
        #expect(!model.isRowHighlighted(first))
    }

    @Test("高亮期间搜索仍独立过滤列表")
    func searchFiltersIndependentlyOfHighlight() {
        let model = ActivityViewModel()
        let first = row(shortID: "AB12", upstream: ("OpenAI", "gpt-5"))
        let second = row(shortID: "CD34", upstream: ("DeepSeek", "deepseek-chat"))
        model.ingest(rows: [first, second], activeCount: 0)

        model.toggle(request: second.id)
        #expect(model.visibleRows.count == 2)

        model.query = "AB12"
        #expect(model.visibleRows.map(\.id) == [first.id])
        #expect(model.filterCount(for: .all) == 1)
        model.filter = .fallback
        #expect(model.visibleRows.isEmpty)
        #expect(model.filterCount(for: .all) == 1)
        model.filter = .all
        // 清除搜索后仍保留高亮，且恢复全部行。
        model.query = ""
        #expect(model.visibleRows.count == 2)
        #expect(model.isRowHighlighted(second))
        #expect(model.filterCount(for: .all) == 2)
        model.ingest(rows: [], activeCount: 0)
        #expect(model.visibleRows.isEmpty)
        #expect(model.filterCount(for: .all) == 0)
    }

    // MARK: - 表列宽

    /// 表头与数据行各有 10 个子视图，必须与列规格的列数一致，否则整行错位。
    @Test("列规格每列都有最小宽度与权重")
    func columnSpecIsConsistent() {
        let layout = ActivityColumns.layout
        #expect(layout.minWidths.count == 10)
        #expect(layout.weights.count == layout.minWidths.count)
        // 只有路由、上游模型两个文本列参与伸展，其余全部是定宽列。
        let flexible = layout.weights.enumerated().filter { $0.element > 0 }.map(\.offset)
        #expect(flexible == [3, 4])
    }

    /// 宽窗口：定宽列保持规格宽度，余量全部进入路由 / 上游模型，整行恰好铺满。
    @Test("余量只进入路由与上游模型，定宽列不变")
    func surplusGoesToTextColumns() {
        let layout = ActivityColumns.layout
        let mins = layout.minWidths
        for total: CGFloat in [ActivityColumns.minContentWidth + 40, 850, 1136, 1600] {
            let widths = layout.resolvedWidths(total: total, count: mins.count)
            for (index, weight) in layout.weights.enumerated() where weight == 0 {
                #expect(widths[index] == mins[index], "宽 \(total) 时定宽列 \(index) 被改动")
            }
            #expect(widths[3] >= mins[3] && widths[4] >= mins[4])
            // 上游模型权重更高，分到的余量更多。
            #expect(widths[4] > widths[3])
            let sum = widths.reduce(0, +) + layout.spacing * CGFloat(widths.count - 1)
            #expect(abs(sum - total) < 0.5, "宽 \(total) 时整行没有铺满：\(sum)")
        }
    }

    /// 最小内容宽度刚好放下全部列：文本列落在各自最小宽度，不再被压缩。
    @Test("最小内容宽度刚好放得下全部列")
    func minimumContentWidthFitsExactly() {
        let layout = ActivityColumns.layout
        let widths = layout.resolvedWidths(total: ActivityColumns.minContentWidth,
                                           count: layout.minWidths.count)
        #expect(widths == layout.minWidths)
    }

    /// 设置窗口最小 1000、侧栏最宽 250（`SettingsView` / `NativeSettingsSplit` 的字面量）时，
    /// 详情区仍必须放得下请求表，避免右侧的 TTFT 和耗时被卡片裁掉。
    @Test("设置窗口最窄时请求表仍放得下")
    func requestTableFitsInSmallestSettingsWindow() {
        let smallestDetail: CGFloat = 1000 - 250 - 1
        #expect(smallestDetail >= LogWindowView.minimumWidth,
                "活动页最小宽度 \(LogWindowView.minimumWidth) 超过设置窗口最窄时的详情区 \(smallestDetail)")
    }

    /// 每个定宽列都放得下最坏情况的内容——「数字折行 / 被截断」这类问题的回归防线。
    /// 用与视图相同的字体量取真实渲染宽度，所以改字号或改列宽时这里会第一时间报警。
    @Test("定宽列放得下最坏内容")
    func fixedColumnsFitWorstCaseContent() {
        func measured<V: View>(_ view: V) -> CGFloat {
            NSHostingController(rootView: view.fixedSize())
                .sizeThatFits(in: CGSize(width: 10_000, height: 10_000)).width
        }
        func number(_ text: String) -> CGFloat {
            measured(Text(text).font(ActivityTypeScale.number).monospacedDigit())
        }
        func widest(_ values: [CGFloat]) -> CGFloat { values.max() ?? 0 }

        #expect(number("23:59:59") <= ActivityColumns.time, "时间列放不下")
        #expect(widest([ActivityFormat.tokenCell(888_888), ActivityFormat.tokenCell(1_234_567)].map(number))
                <= ActivityColumns.tokens, "输入 / 输出列放不下")
        #expect(widest([ActivityFormat.ttft(999), ActivityFormat.ttft(99_900),
                        ActivityFormat.ttft(123_400)].map(number))
                <= ActivityColumns.ttft, "TTFT 列放不下")
        #expect(widest([ActivityFormat.elapsed(ms: 59_900),
                        ActivityFormat.elapsed(ms: (123 * 60 + 45) * 1000)].map(number))
                <= ActivityColumns.elapsed, "耗时列放不下")

        // 状态胶囊：取全部阶段与常见回退写法的真实 statusText，含左右内边距。
        let statuses = [
            row(phase: .inFlight), row(phase: .receiving),
            row(phase: .succeeded), row(phase: .succeeded, didFallback: true),
            row(phase: .failed), row(phase: .failed, statusCode: 503), row(phase: .cancelled),
            row(phase: .fallenBack, statusCode: 403, attemptResult: .httpError),
            row(phase: .fallenBack, statusCode: 504, attemptResult: .httpError),
            row(phase: .fallenBack, attemptResult: .networkError),
            row(phase: .fallenBack, attemptResult: .streamError),
        ].map(\.statusText)
        let pill = widest(statuses.map { measured(Text($0).font(ActivityTypeScale.pill)) })
            + ActivityColumns.statusPillInset * 2
        #expect(pill <= ActivityColumns.status, "状态胶囊 \(pill) 放不下")

        let badge = widest(ActivityProtocolKind.allCases.map {
            measured(Text($0.badgeTitle).font(ActivityTypeScale.badge))
        }) + ActivityColumns.badgeInset * 2
        #expect(badge <= ActivityColumns.api, "协议徽标 \(badge) 放不下")

        // 表头文字同样不能被挤。
        let headers: [(String, CGFloat)] = [
            ("时间", ActivityColumns.time), ("API 类型", ActivityColumns.api),
            ("状态", ActivityColumns.status), ("输入", ActivityColumns.tokens),
            ("输出", ActivityColumns.tokens), ("TTFT", ActivityColumns.ttft),
            ("耗时", ActivityColumns.elapsed),
        ]
        for (title, column) in headers {
            #expect(measured(Text(title).font(ActivityTypeScale.cell)) <= column,
                    "表头「\(title)」放不下")
        }
    }

    // MARK: - 请求级性能明细

    private func performance(streaming: Bool = true,
                             ttft: Double? = 100,
                             requestTTFT: Double? = 200,
                             generation: Double? = 800,
                             deltaCount: Int = 4) -> UsagePerformance {
        UsagePerformance(streaming: streaming, ttftMS: ttft, requestTTFTMS: requestTTFT,
                         generationMS: generation, outputDeltaCount: deltaCount)
    }

    @Test("性能明细优先请求级 requestTTFT，含 TTFT 除以总时长")
    func requestPerformanceDetailUsesRequestTTFTAndGeneration() {
        let model = row(phase: .succeeded,
                        tokens: UsageTokens(input: 12, output: 10),
                        performance: performance())
        // 10 × 1000 / (200 + 800) = 10.0。
        #expect(model.ttftText == "200 ms")
        #expect(model.tpsIncludingTTFTText == "10.0")
        #expect(model.tpsExcludingTTFTText == "12.5")
        #expect(model.requestPerformanceDetail?.ttftMS == 200)
    }

    @Test("缺少请求级 TTFT 时回退尝试级 TTFT，生成时长口径不变")
    func requestPerformanceDetailFallsBackToAttemptTTFT() {
        let model = row(phase: .succeeded,
                        tokens: UsageTokens(output: 10),
                        performance: performance(ttft: 100, requestTTFT: nil, generation: 900))
        // 10 × 1000 / (100 + 900) = 10.0。
        #expect(model.ttftText == "100 ms")
        #expect(model.tpsIncludingTTFTText == "10.0")

        // 长 TTFT 退化为秒，保持窄列可读。
        let long = row(phase: .succeeded,
                       tokens: UsageTokens(output: 10),
                       performance: performance(ttft: nil, requestTTFT: 1_500, generation: 500))
        #expect(long.ttftText == "1.5 s")
    }

    @Test("进行中 / 失败 / 取消 / 非流式 / 缺数据一律显示 —，不伪造零")
    func performanceDetailOnlyShowsCompletedValidValues() {
        let tokens = UsageTokens(input: 12, output: 10)
        for phase in [ActivityPhase.inFlight, .receiving, .failed, .cancelled] {
            let model = row(phase: phase, tokens: tokens, performance: performance())
            #expect(model.requestPerformanceDetail == nil)
            #expect(model.ttftText == "—")
            #expect(model.tpsIncludingTTFTText == "—")
            #expect(model.tpsExcludingTTFTText == "—")
        }

        let nonStreaming = row(phase: .succeeded, tokens: tokens,
                               performance: performance(streaming: false))
        #expect(nonStreaming.ttftText == "—")
        #expect(nonStreaming.tpsIncludingTTFTText == "—")

        let missingPerformance = row(phase: .succeeded, tokens: tokens, performance: nil)
        #expect(missingPerformance.ttftText == "—")
        #expect(missingPerformance.tpsIncludingTTFTText == "—")

        let missingOutput = row(phase: .succeeded, tokens: UsageTokens(input: 12),
                                performance: performance())
        #expect(missingOutput.tpsIncludingTTFTText == "—")
    }

    @Test("输出 token / 生成时长 / 输出增量 / TTFT 不满足有效性约束时为 —")
    func performanceDetailRejectsInsufficientData() {
        func model(output: Int? = 10,
                   ttft: Double? = 100,
                   requestTTFT: Double? = 200,
                   generation: Double? = 800,
                   deltaCount: Int = 4) -> ActivityRowModel {
            row(phase: .succeeded, tokens: UsageTokens(output: output),
                performance: performance(ttft: ttft, requestTTFT: requestTTFT,
                                         generation: generation, deltaCount: deltaCount))
        }

        #expect(model(output: 1).tpsIncludingTTFTText == "—")       // 输出 token 不足 2
        #expect(model(generation: 0).tpsIncludingTTFTText == "—")   // 生成时长必须 > 0
        #expect(model(generation: -1).tpsIncludingTTFTText == "—")
        #expect(model(generation: .nan).tpsIncludingTTFTText == "—")
        #expect(model(generation: .infinity).tpsIncludingTTFTText == "—")
        #expect(model(deltaCount: 1).tpsIncludingTTFTText == "—")   // 输出增量不足 2
        #expect(model(ttft: nil, requestTTFT: nil).ttftText == "—") // 无有效 TTFT
        #expect(model(ttft: nil, requestTTFT: nil).tpsIncludingTTFTText == "—")
    }

    // MARK: - 排序 / 搜索 / 复制

    @Test("列表最新在前，进行中按开始时间升序稳定")
    func ordering() {
        let model = ActivityViewModel()
        let older = row(shortID: "OLD", startedAt: Date(timeIntervalSince1970: 100), phase: .receiving)
        let newer = row(shortID: "NEW", startedAt: Date(timeIntervalSince1970: 200), phase: .receiving)
        model.ingest(rows: [older, newer], activeCount: 2)

        #expect(model.rows.map(\.id) == [newer.id, older.id])
        #expect(model.activeRows.map(\.id) == [older.id, newer.id])
    }

    @Test("搜索匹配路由、上游、协议与短 ID")
    func searchMatches() {
        let model = ActivityViewModel()
        let first = row(shortID: "AB12", routeName: "main", upstream: ("OpenAI", "gpt-5"))
        let second = row(shortID: "CD34", routeName: "coding", upstream: ("DeepSeek", "deepseek-chat"))
        model.ingest(rows: [first, second], activeCount: 0)

        model.query = "deepseek"
        #expect(model.visibleRows.map(\.id) == [second.id])
        model.query = "AB12"
        #expect(model.visibleRows.map(\.id) == [first.id])
        model.query = "responses"
        #expect(model.visibleRows.isEmpty)
    }

    @Test("复制文本含短 ID 与状态，不含正文")
    func copyText() {
        let model = ActivityViewModel()
        model.ingest(rows: [row(shortID: "AB12", routeName: "main", phase: .succeeded,
                                tokens: UsageTokens(input: 100, output: 20))], activeCount: 0)
        let text = model.copyText()
        #expect(text.contains("main"))
        #expect(text.contains("✓ 已完成"))
        #expect(text.contains("100/20"))
    }

    @Test("暂停冻结展示，恢复读取最新快照")
    func pauseFreezesDisplay() {
        let model = ActivityViewModel()
        model.ingest(rows: [row(shortID: "AB12")], activeCount: 0)
        model.paused = true
        #expect(model.statusSummary == "显示已暂停")
        model.paused = false
        #expect(model.statusSummary.contains("最近 1 条"))
    }

    @Test("展开状态由视图模型持有并可切换")
    func expansionToggle() {
        let model = ActivityViewModel()
        let entry = row(shortID: "AB12")
        model.ingest(rows: [entry], activeCount: 0)

        #expect(!model.isExpanded(entry.id))
        model.toggleExpanded(entry.id)
        #expect(model.isExpanded(entry.id))
        model.toggleExpanded(entry.id)
        #expect(!model.isExpanded(entry.id))
    }

    // MARK: - 回退逐条展开

    @Test("每次回退生成新条目：旧尝试标记已回退，新尝试独立成行")
    func fallbackSplitsIntoAttemptRows() {
        let (model, id) = makeFallbackModel()

        #expect(model.rows.count == 2)
        let newest = model.rows[0]
        let older = model.rows[1]

        #expect(newest.attemptIndex == 2)
        #expect(newest.attemptCount == 2)
        #expect(newest.attemptProgressText == "2/2")
        #expect(newest.phase == .succeeded)
        #expect(newest.statusText == "✓ 已完成")
        #expect(newest.graphStatusText == "已完成")
        #expect(newest.tone == .ok)
        #expect(newest.identityModelText == "DeepSeek · deepseek-chat")
        #expect(newest.tokens.output == 20)
        #expect(newest.elapsedMS == 1_200)
        // 逐尝试口径：TTFT 用该次尝试自身（100ms），不是请求级 999ms。
        #expect(newest.ttftText == "100 ms")
        #expect(newest.tpsIncludingTTFTText == "40.0")
        #expect(newest.tpsExcludingTTFTText == "50.0")
        #expect(model.copyText().contains("TTFT \(newest.ttftText)  TPS（含 TTFT） 40.0  TPS 50.0"))

        #expect(older.attemptIndex == 1)
        #expect(older.attemptCount == 2)
        #expect(older.attemptProgressText == "1/2")
        #expect(older.phase == .fallenBack)
        // 旧尝试按自身结局陈述：失败 + HTTP 码，红色失败色调，不被「已切换」覆盖。
        #expect(older.statusText == "! 失败 429")
        #expect(older.graphStatusText == "失败 429")
        #expect(older.tone == .fail)
        #expect(older.identityModelText == "OpenAI · gpt-5")
        #expect(older.elapsedMS == 800)
        #expect(older.ttftText == "—")
        #expect(older.tpsExcludingTTFTText == "—")
        #expect(older.groupID == id)
        #expect(newest.groupID == id)
        #expect(older.detailLines.contains(where: { $0.contains("已切换到 DeepSeek · deepseek-chat") }))
        #expect(older.detailLines.contains(where: { $0.contains("失败（HTTP 429）") }))
        // 旧核心的 reason 只有裸 `HTTP 429`：如实提示未提供详情。
        #expect(older.detailLines.contains("未提供失败详情（仅记录了 HTTP 429）。"))
        #expect(newest.detailLines.contains(where: { $0.contains("第 2/2 次尝试成功完成") }))
        #expect(older.detailFooterText.contains("第 1/2 次尝试"))
        #expect(older.detailFooterText.contains("请求总耗时 2.0 s"))
        #expect(model.copyText().contains("1/2"))

        // 请求级行仍是一请求一条；选中请求会同时高亮它的所有尝试行。
        #expect(model.requestRows.count == 1)
        // 所属请求切换过：两次尝试行都带 didFallback，「自动切换」筛选按行计数。
        #expect(newest.didFallback)
        #expect(older.didFallback)
        #expect(model.filterCount(for: .fallback) == 2)
        model.toggle(request: id)
        #expect(model.isRowHighlighted(newest))
        #expect(model.isRowHighlighted(older))
        #expect(model.statusSummary.contains("2 条尝试记录"))
    }

    @Test("失败筛选保留自动切换前失败的尝试，最终成功也不隐藏")
    func failedFilterIncludesFailedAttemptAfterSuccessfulFallback() throws {
        let model = ActivityViewModel()
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 130_000)
        let summary = "HTTP 429 Too Many Requests; message=quota_exceeded; request-id=req-1"
        let first = storedAttempt(1, provider: "OpenAI", model: "gpt-5", startedAt: t0,
                                  endedAt: t0.addingTimeInterval(0.8), durationMS: 800,
                                  statusCode: 429, outcome: .httpError, reason: summary)
        let second = storedAttempt(2, provider: "DeepSeek", model: "deepseek-chat",
                                   startedAt: t0.addingTimeInterval(0.8),
                                   endedAt: t0.addingTimeInterval(2.0), durationMS: 1_200,
                                   statusCode: 200, outcome: .success)
        let entry = request(id: id, status: .succeeded, startedAt: t0,
                            endedAt: t0.addingTimeInterval(2.0),
                            attempts: [first, second], selectedAttempt: 2, elapsedMS: 2_000)
        model.apply(ActivitySnapshot(generatedAt: t0.addingTimeInterval(2.0), activeCount: 0,
                                     capacity: 300, evictedCount: 0, requests: [entry]))

        #expect(model.filterCount(for: .failed) == 1)
        #expect(model.filterCount(for: .all) == 2)
        model.filter = .failed
        // 只保留失败的那次尝试行；最终成功的重试行不再跟着出现。
        #expect(model.visibleRows.map(\.attemptIndex) == [1])
        let failed = try #require(model.visibleRows.first { $0.phase == .fallenBack })
        #expect(failed.attemptIndex == 1)
        #expect(failed.failureReason == summary)
        #expect(failed.statusText == "! 失败 429")
        #expect(failed.graphStatusText == "失败 429")
        #expect(failed.detailLines[0] == "第 1/2 次尝试失败（HTTP 429），已切换到 DeepSeek · deepseek-chat。")
        #expect(failed.detailLines[1] == "失败日志：\(summary)")
        let detail = failed.detailLines.joined(separator: "\n")
        #expect(detail.contains(summary))
        #expect(detail.contains("已切换到 DeepSeek · deepseek-chat"))
        // 时间线同样只剩这条失败行：ID 是稳定的尝试行 ID，归属仍是原请求。
        #expect(model.lanes.map(\.request.id) == [failed.id])
        #expect(model.lanes.first?.request.groupID == id)
        #expect(model.lanes.first?.bands.map(\.kind) == [.failed])
        // 自动切换筛选显示关联的各行（成功重试 + 失败旧尝试），计数按行。
        model.filter = .fallback
        #expect(model.filterCount(for: .fallback) == 2)
        #expect(model.visibleRows.map(\.attemptIndex) == [2, 1])
        #expect(model.lanes.map(\.request.attemptIndex) == [2, 1])
        #expect(model.lanes.allSatisfy { $0.request.groupID == id })
        #expect(model.rows.count == 2)
    }

    @Test("失败筛选只认失败行：HTTP / 网络 / 传输失败的尝试与最终失败，不含取消、请求无效与仍在途")
    func failedFilterMatchesFailedAttemptOutcomes() {
        for outcome in [ActivityAttemptResult.httpError, .networkError, .streamError] {
            let code: Int? = outcome == .httpError ? 429 : nil
            #expect(ActivityFilter.failed.includes(
                row(phase: .fallenBack, statusCode: code, attemptResult: outcome)))
            #expect(ActivityFilter.failed.includes(
                row(phase: .failed, statusCode: code, attemptResult: outcome)))
        }
        // 成功的请求行 / 重试行本身不是失败行，即使所属请求链里出现过失败。
        let chain = row(phase: .succeeded, attempts: [
            attempt(1, status: 429, outcome: .httpError, reason: "upstream summary"),
            attempt(2),
        ], didFallback: true)
        #expect(!ActivityFilter.failed.includes(chain))
        #expect(ActivityFilter.fallback.includes(chain))
        #expect(!ActivityFilter.failed.includes(row(phase: .fallenBack, attemptResult: .cancelled)))
        #expect(!ActivityFilter.failed.includes(row(phase: .fallenBack, attemptResult: .clientError)))
        #expect(!ActivityFilter.failed.includes(row(phase: .fallenBack, attemptResult: .pending)))
        // 旧数据没有尝试结局时保守按失败处理，与「已切换」旧行的显示一致。
        #expect(ActivityFilter.failed.includes(row(phase: .fallenBack)))
        #expect(ActivityFilter.failed.includes(row(phase: .failed)))
        #expect(!ActivityFilter.failed.includes(row(phase: .inFlight)))
        #expect(!ActivityFilter.failed.includes(row(phase: .succeeded)))
        // 自动切换筛选：请求级行或同请求的每次尝试行都命中；单次尝试不命中。
        var retry = row(phase: .succeeded)
        retry.attemptCount = 2
        #expect(ActivityFilter.fallback.includes(retry))
        #expect(!ActivityFilter.fallback.includes(row(phase: .succeeded)))
    }

    @Test("多次回退全部保留：同请求尝试相邻且按新→旧排列")
    func multipleFallbacksKeepGrouping() {
        let model = ActivityViewModel()
        let a = UUID()
        let b = UUID()
        let t0 = Date(timeIntervalSince1970: 100_000)
        let a1 = storedAttempt(1, provider: "OpenAI", model: "gpt-5", startedAt: t0,
                               endedAt: t0.addingTimeInterval(0.8), durationMS: 800,
                               statusCode: 429, outcome: .httpError, reason: "HTTP 429")
        let a2 = storedAttempt(2, provider: "Krill", model: "gpt-6.1-sol",
                               startedAt: t0.addingTimeInterval(10),
                               endedAt: t0.addingTimeInterval(11.2), durationMS: 1_200,
                               statusCode: 503, outcome: .httpError, reason: "HTTP 503")
        let a3 = storedAttempt(3, provider: "Antigravity", model: "gemini-3-pro",
                               startedAt: t0.addingTimeInterval(20),
                               endedAt: t0.addingTimeInterval(22.4), durationMS: 2_400,
                               statusCode: 200, outcome: .success,
                               tokens: UsageTokens(input: 5, output: 8),
                               performance: performance(ttft: 900, requestTTFT: 12_000, generation: 1_500))
        let aEntry = request(id: a, status: .succeeded, startedAt: t0,
                             endedAt: t0.addingTimeInterval(22.4),
                             attempts: [a1, a2, a3], selectedAttempt: 3,
                             tokens: UsageTokens(input: 5, output: 8),
                             performance: performance(ttft: 900, requestTTFT: 12_000, generation: 1_500),
                             elapsedMS: 22_400)
        let b1 = storedAttempt(1, provider: "OpenRouter", model: "other-model",
                               startedAt: t0.addingTimeInterval(25), endedAt: nil,
                               durationMS: nil, statusCode: nil, outcome: .pending)
        let bEntry = request(id: b, status: .receiving, startedAt: t0.addingTimeInterval(25),
                             endedAt: nil, attempts: [b1], selectedAttempt: nil,
                             elapsedMS: 5_000)
        model.apply(ActivitySnapshot(generatedAt: t0.addingTimeInterval(30), activeCount: 1,
                                     capacity: 300, evictedCount: 0,
                                     requests: [aEntry, bEntry]))

        // 请求仍按开始时间排序；A 的三次尝试必须相邻，不能与 B 穿插。
        #expect(model.rows.map(\.attemptIndex) == [1, 3, 2, 1])
        #expect(Array(model.rows[1...3]).map(\.groupID) == [a, a, a])
        let aRows = model.rows.filter { $0.groupID == a }
        #expect(aRows.map(\.attemptIndex) == [3, 2, 1])
        // 每次尝试独立状态：失败的旧尝试显示失败 + HTTP 码，最新成功尝试仍是「已完成」。
        #expect(aRows.map(\.statusText) == ["✓ 已完成", "! 失败 503", "! 失败 429"])
        #expect(aRows.map(\.graphStatusText) == ["已完成", "失败 503", "失败 429"])
        #expect(aRows.map(\.tone) == [.ok, .fail, .fail])
        #expect(aRows.allSatisfy { $0.attemptCount == 3 })
        #expect(aRows.allSatisfy { $0.didFallback })
        #expect(aRows[1].detailLines.contains(where: { $0.contains("已切换到 Antigravity · gemini-3-pro") }))
        #expect(model.requestRows.count == 2)
        #expect(model.activeRows.map(\.id) == [b])
        #expect(model.filterCount(for: .fallback) == 3)
        // 时间线按尝试行绘制：进行中的 B 在前，A 的三次尝试相邻、各自独立耗时，归属同一请求。
        #expect(model.lanes.map(\.request.groupID) == [b, a, a, a])
        #expect(model.lanes.map(\.request.id) == [model.rows[0].id, aRows[0].id, aRows[1].id, aRows[2].id])
        #expect(model.lanes.map(\.request.statusText) == ["接收响应", "✓ 已完成", "! 失败 503", "! 失败 429"])
        // 在途的 B 按快照时刻估算（25 s → 30 s = 5.0 s）；A 的三次尝试各用自己的单调时钟耗时。
        #expect(model.lanes.map(\.request.durationText) == ["5.0 s", "2.4 s", "1.2 s", "0.8 s"])
    }

    @Test("回退进行中：旧尝试已回退，新尝试显示当前阶段")
    func inFlightFallbackShowsLatestAttemptAsActive() {
        let model = ActivityViewModel()
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 95_000)
        let first = storedAttempt(1, provider: "OpenAI", model: "gpt-5", startedAt: t0,
                                  endedAt: t0.addingTimeInterval(0.8), durationMS: 800,
                                  statusCode: 429, outcome: .httpError, reason: "HTTP 429")
        let second = storedAttempt(2, provider: "DeepSeek", model: "deepseek-chat",
                                   startedAt: t0.addingTimeInterval(0.8), endedAt: nil,
                                   durationMS: nil, statusCode: nil, outcome: .pending)
        let entry = request(id: id, status: .receiving, startedAt: t0, endedAt: nil,
                            attempts: [first, second], elapsedMS: 3_600)
        model.apply(ActivitySnapshot(generatedAt: t0.addingTimeInterval(2.8), activeCount: 1,
                                     capacity: 300, evictedCount: 0, requests: [entry]))

        #expect(model.rows.count == 2)
        #expect(model.rows[0].attemptIndex == 2)
        #expect(model.rows[0].phase == .receiving)
        #expect(model.rows[0].statusText == "接收响应")
        #expect(model.rows[0].isActive)
        #expect(model.rows[0].elapsedMS == 2_000)
        #expect(model.rows[1].phase == .fallenBack)
        #expect(model.rows[1].statusText == "! 失败 429")
        #expect(!model.rows[1].isActive)
        #expect(model.activeRows.map(\.id) == [id])
        #expect(model.requestRows.count == 1)
    }

    @Test("搜索能命中只出现在旧尝试里的模型与回退状态")
    func searchMatchesFallbackRows() {
        let (model, _) = makeFallbackModel()

        model.query = "gpt-5"
        #expect(model.visibleRows.map(\.attemptIndex) == [1])
        model.query = "429"
        #expect(model.visibleRows.map(\.attemptIndex) == [1])
        model.query = "deepseek"
        #expect(model.visibleRows.map(\.attemptIndex) == [2])
        model.query = "已完成"
        #expect(model.visibleRows.map(\.attemptIndex) == [2])
        model.query = "失败"
        #expect(model.visibleRows.map(\.attemptIndex) == [1])
    }

    @Test("尝试行 ID 跨刷新稳定，新增回退不丢展开状态")
    func attemptRowIDsStableAcrossRefresh() {
        let model = ActivityViewModel()
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 110_000)
        let first = storedAttempt(1, provider: "OpenAI", model: "gpt-5", startedAt: t0,
                                  endedAt: t0.addingTimeInterval(0.8), durationMS: 800,
                                  statusCode: 429, outcome: .httpError, reason: "HTTP 429")
        let single = request(id: id, status: .inFlight, startedAt: t0, endedAt: nil,
                             attempts: [first], elapsedMS: 1_000)
        model.apply(ActivitySnapshot(generatedAt: t0.addingTimeInterval(1), activeCount: 1,
                                     capacity: 300, evictedCount: 0, requests: [single]))
        let firstRowID = model.rows[0].id
        #expect(model.rows[0].attemptProgressText == nil)
        model.toggleExpanded(firstRowID)

        // 回退发生后：旧尝试变成「已回退」行，但 ID 不变，展开状态保留。
        let second = storedAttempt(2, provider: "DeepSeek", model: "deepseek-chat",
                                   startedAt: t0.addingTimeInterval(1),
                                   endedAt: t0.addingTimeInterval(2), durationMS: 1_000,
                                   statusCode: 200, outcome: .success,
                                   tokens: UsageTokens(input: 3, output: 4))
        let updated = request(id: id, status: .succeeded, startedAt: t0,
                              endedAt: t0.addingTimeInterval(2),
                              attempts: [first, second], selectedAttempt: 2, elapsedMS: 2_000)
        model.apply(ActivitySnapshot(generatedAt: t0.addingTimeInterval(2), activeCount: 0,
                                     capacity: 300, evictedCount: 0, requests: [updated]))

        #expect(model.rows.count == 2)
        #expect(model.rows[1].id == firstRowID)
        #expect(model.rows[1].phase == .fallenBack)
        #expect(model.rows[1].statusText == "! 失败 429")
        #expect(model.isExpanded(firstRowID))
        #expect(model.rows[0].attemptProgressText == "2/2")
        #expect(model.rows[1].attemptProgressText == "1/2")
    }

    @Test("没有任何上游尝试的请求仍保留一条请求级记录")
    func requestWithoutAttemptsKeepsRow() {
        let model = ActivityViewModel()
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 120_000)
        let entry = request(id: id, status: .failed, startedAt: t0,
                            endedAt: t0.addingTimeInterval(0.2),
                            failureReason: "没有可用候选", elapsedMS: 200)
        model.apply(ActivitySnapshot(generatedAt: t0.addingTimeInterval(0.2), activeCount: 0,
                                     capacity: 300, evictedCount: 0, requests: [entry]))

        #expect(model.rows.count == 1)
        #expect(!model.rows[0].isAttemptRow)
        #expect(model.rows[0].phase == .failed)
        #expect(model.rows[0].statusText == "! 失败")
        #expect(model.rows[0].detailLines.contains(where: { $0.contains("没有可用候选") }))
        #expect(model.rows[0].detailLines.contains("失败日志：没有可用候选"))
        #expect(model.requestRows.count == 1)
    }
}
