import Foundation
import Testing
import SwiftUI
@testable import EZSwitch

/// 活动页 UI 模型：状态文案 / 色调、token 不伪造、回退链与用量覆盖、
/// palette 颜色稳定性、图 → 表高亮（不改动列表）、有界展示、搜索与排序。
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
        let id = UUID()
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

        // 逐次尝试行：旧尝试保留并标记为已回退，能带出 HTTP 状态码。
        #expect(row(phase: .fallenBack, statusCode: 429).statusText == "429 已切换")
        #expect(row(phase: .fallenBack).statusText == "↩ 已切换")
        #expect(row(phase: .fallenBack, attemptResult: .networkError).statusText == "↩ 连接失败")
        #expect(row(phase: .fallenBack).tone == .warn)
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

    // MARK: - 流向图请求节点：状态 + 耗时

    @Test("图上状态只陈述快照证据：回退加「回退后」前缀，不声称正在切换")
    func graphStatusTextFollowsSnapshotEvidence() {
        #expect(row(phase: .inFlight).graphStatusText == "等待响应")
        #expect(row(phase: .receiving).graphStatusText == "接收响应")
        #expect(row(phase: .inFlight, didFallback: true).graphStatusText == "切换后等待")
        #expect(row(phase: .receiving, didFallback: true).graphStatusText == "切换后接收")
        // 快照没有「正在切换」这一阶段，因此不出现进度式切换文案。
        for phase in [ActivityPhase.inFlight, .receiving] {
            #expect(!row(phase: phase, didFallback: true).graphStatusText.contains("正在切换"))
        }
    }

    @Test("图节点第二行 = #短ID · 状态 · 耗时，耗时沿用 elapsedMS")
    func graphNodeSubtitleUsesSnapshotDuration() {
        #expect(row(shortID: "AB12", phase: .receiving, elapsedMS: 2_400)
            .graphNodeSubtitle == "#AB12 · 接收响应 · 2.4 s")
        #expect(row(shortID: "CD34", phase: .inFlight, didFallback: true, elapsedMS: 12_000)
            .graphNodeSubtitle == "#CD34 · 切换后等待 · 12.0 s")
        // 超过 1 分钟沿用现有 m:ss 格式。
        #expect(row(shortID: "EF56", phase: .inFlight, elapsedMS: 65_000)
            .graphNodeSubtitle == "#EF56 · 等待响应 · 1:05")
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

    // MARK: - 图 → 表高亮（只高亮，不过滤）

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

    @Test("选中上游高亮关联行，不改变列表数量，再次点选取消")
    func upstreamSelectionHighlightsWithoutFilteringList() {
        let model = ActivityViewModel()
        let first = row(shortID: "AAAA", upstream: ("OpenAI", "gpt-5"))
        let second = row(shortID: "BBBB", upstream: ("DeepSeek", "deepseek-chat"))
        model.ingest(rows: [first, second], activeCount: 0)

        model.toggle(upstream: second.upstreamKey!)
        #expect(model.visibleRows.count == 2)
        #expect(model.highlightLabel == "· 已高亮 DeepSeek · deepseek-chat")
        #expect(model.isRowHighlighted(second))
        #expect(!model.isRowHighlighted(first))

        // 上游高亮时，该上游节点及其相关请求不被灰化。
        #expect(model.isUpstreamRelated(second.upstreamKey!))
        #expect(!model.isUpstreamRelated(first.upstreamKey!))
        #expect(model.isRequestRelated(second))
        #expect(!model.isRequestRelated(first))

        // 再次点击同一节点取消高亮（不残留）。
        model.toggle(upstream: second.upstreamKey!)
        #expect(model.selection == nil)
        #expect(model.highlightLabel == nil)
        #expect(!model.isRowHighlighted(second))
    }

    @Test("高亮期间搜索仍独立过滤列表")
    func searchFiltersIndependentlyOfHighlight() {
        let model = ActivityViewModel()
        let first = row(shortID: "AB12", upstream: ("OpenAI", "gpt-5"))
        let second = row(shortID: "CD34", upstream: ("DeepSeek", "deepseek-chat"))
        model.ingest(rows: [first, second], activeCount: 0)

        model.toggle(upstream: second.upstreamKey!)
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
            row(phase: .failed), row(phase: .cancelled),
            row(phase: .fallenBack, statusCode: 429, attemptResult: .httpError),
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

    // MARK: - 有界展示

    @Test("进行中请求超出图上限时给出剩余数量，图高度有界")
    func graphIsBounded() {
        let model = ActivityViewModel()
        let rows = (0..<10).map { index in
            row(shortID: "R\(index)", startedAt: Date(timeIntervalSince1970: Double(index)),
                phase: .receiving)
        }
        model.ingest(rows: rows, activeCount: 10)
        #expect(model.graphOverflowCount == 10 - ActivityLimits.graphRequests)
        #expect(model.activeRows.count == 10)

        let capped = ActivityRouteGraph.height(forNodeCount: ActivityLimits.graphRequests)
        #expect(ActivityRouteGraph.height(forNodeCount: 40) == capped)
        #expect(ActivityRouteGraph.height(forNodeCount: 0) > 0)
    }

    // MARK: - 排序 / 搜索 / 复制

    @Test("列表最新在前，图按开始时间升序稳定")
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

    // MARK: - 终态驻留（完成节点保留 5s）

    @Test("终态驻留按真实 endedAt 计时：不足 5s 保留，恰好 5s 起移出，列表不删历史")
    func terminalResidencyUsesRealEndedAt() {
        let model = ActivityViewModel()
        let t0 = Date(timeIntervalSince1970: 10_000)
        let done = row(shortID: "DONE", endedAt: t0, phase: .succeeded)

        model.ingest(rows: [done], activeCount: 0, generatedAt: t0)
        #expect(model.graphRows.map(\.id) == [done.id])

        model.ingest(rows: [done], activeCount: 0, generatedAt: t0.addingTimeInterval(4.999))
        #expect(model.graphRows.map(\.id) == [done.id])

        // 边界：命中 5s 即移出图（`< residentDuration`）。
        model.ingest(rows: [done], activeCount: 0, generatedAt: t0.addingTimeInterval(5))
        #expect(model.graphRows.isEmpty)

        model.ingest(rows: [done], activeCount: 0, generatedAt: t0.addingTimeInterval(5.001))
        #expect(model.graphRows.isEmpty)

        // 图外列表不改：历史行仍在。
        #expect(model.rows.map(\.id) == [done.id])
    }

    @Test("反复刷新不延长驻留：同一 endedAt 随时间推进终会移出")
    func residencyNotExtendedByRefresh() {
        let model = ActivityViewModel()
        let t0 = Date(timeIntervalSince1970: 20_000)
        let done = row(shortID: "DONE", endedAt: t0, phase: .failed)

        for offset in [0.5, 2.0, 4.0] {
            model.ingest(rows: [done], activeCount: 0, generatedAt: t0.addingTimeInterval(offset))
            #expect(model.graphRows.map(\.id) == [done.id])
        }
        model.ingest(rows: [done], activeCount: 0, generatedAt: t0.addingTimeInterval(5.5))
        #expect(model.graphRows.isEmpty)
    }

    @Test("未终结（endedAt 为空）的终态不会被误判为驻留")
    func terminalWithoutEndedAtIsNotResident() {
        let model = ActivityViewModel()
        let t0 = Date(timeIntervalSince1970: 25_000)
        model.ingest(rows: [row(shortID: "DONE", endedAt: nil, phase: .succeeded)],
                     activeCount: 0, generatedAt: t0)
        #expect(model.graphRows.isEmpty)
    }

    @Test("请求 active → terminal 驻留期间颜色不变，新请求拿到不同颜色")
    func colorStableAcrossResidency() {
        let model = ActivityViewModel()
        let t0 = Date(timeIntervalSince1970: 30_000)
        let a = UUID()

        model.ingest(rows: [row(id: a, shortID: "A", startedAt: t0, phase: .receiving)],
                     activeCount: 1, generatedAt: t0)
        let activeColor = model.color(for: a)

        // 同一请求转为终态并驻留：ID 不变 → 颜色不跳变，仍在图上。
        model.ingest(rows: [row(id: a, shortID: "A", startedAt: t0, endedAt: t0, phase: .succeeded)],
                     activeCount: 0, generatedAt: t0.addingTimeInterval(1))
        #expect(model.graphRows.map(\.id) == [a])
        #expect(model.color(for: a) == activeColor)

        // 新请求拿到不同颜色，驻留请求仍保持原色。
        let b = UUID()
        let rows = [row(id: a, shortID: "A", startedAt: t0, endedAt: t0, phase: .succeeded),
                    row(id: b, shortID: "B", startedAt: t0.addingTimeInterval(1), phase: .receiving)]
        model.ingest(rows: rows, activeCount: 1, generatedAt: t0.addingTimeInterval(1.5))
        #expect(model.color(for: a) == activeColor)
        #expect(model.color(for: b) != activeColor)

        // 驻留到期后 a 移出图，但列表仍保留两条历史。
        model.ingest(rows: rows, activeCount: 1, generatedAt: t0.addingTimeInterval(6))
        #expect(model.graphRows.map(\.id) == [b])
        #expect(model.rows.count == 2)
    }

    @Test("activeCount 只算在途：驻留终态出现在图上但不计入运行数")
    func activeCountIgnoresResidents() {
        let model = ActivityViewModel()
        let t0 = Date(timeIntervalSince1970: 40_000)
        let done = row(shortID: "DONE", endedAt: t0, phase: .succeeded)

        model.ingest(rows: [done], activeCount: 0, generatedAt: t0)
        #expect(model.graphRows.count == 1)
        #expect(model.activeCount == 0)
        #expect(model.activeRows.isEmpty)
        #expect(model.statusSummary == "当前没有进行中的请求 · 最近 1 条")
        // 图上只有驻留终态时没有溢出。
        #expect(model.graphOverflowCount == 0)
        #expect(model.graphOverflowText == nil)
    }

    @Test("上限内按开始时间升序位置稳定；超限时在途优先，溢出文案区分在途/刚结束")
    func graphCapPrefersActiveAndDistinguishesOverflow() {
        let model = ActivityViewModel()
        let base = Date(timeIntervalSince1970: 50_000)

        func active(_ i: Int) -> ActivityRowModel {
            row(shortID: "A\(i)", startedAt: base.addingTimeInterval(Double(i)), phase: .receiving)
        }
        func resident(_ i: Int) -> ActivityRowModel {
            row(shortID: "D\(i)", startedAt: base.addingTimeInterval(Double(i) + 10),
                endedAt: base, phase: .succeeded)
        }

        // 恰好 6 个候选：全部展示，按开始时间升序（active→terminal 不改位置）。
        var rows = (0..<3).map(active) + (0..<3).map(resident)
        model.ingest(rows: rows, activeCount: 3, generatedAt: base.addingTimeInterval(1))
        #expect(model.graphRows.map(\.shortID) == ["A0", "A1", "A2", "D0", "D1", "D2"])
        #expect(model.graphOverflowCount == 0)

        // 扩到 5 在途 + 5 刚结束：前 6 个展示节点全是优先的在途，溢出全为驻留终态。
        rows = (0..<5).map(active) + (0..<5).map(resident)
        model.ingest(rows: rows, activeCount: 5, generatedAt: base.addingTimeInterval(1))
        #expect(model.graphRows.count == 10)
        #expect(model.graphShownRows.count == ActivityLimits.graphRequests)
        #expect(model.graphShownRows.filter { $0.isActive }.count == 5)
        #expect(model.graphOverflowCount == 4)
        #expect(model.graphOverflowText == "另有 4 条刚结束的请求未在图中展示。")
    }

    @Test("溢出只含在途 / 混合时文案分别措辞")
    func overflowTextDistinguishesActiveAndResident() {
        let model = ActivityViewModel()
        let base = Date(timeIntervalSince1970: 60_000)

        // 8 在途：溢出 2 条全在途。
        let actives = (0..<8).map {
            row(shortID: "R\($0)", startedAt: base.addingTimeInterval(Double($0)), phase: .receiving)
        }
        model.ingest(rows: actives, activeCount: 8, generatedAt: base)
        #expect(model.graphOverflowText == "另有 2 个请求正在进行，未在图中展示。")

        // 7 在途 + 2 刚结束：展示 6 在途，溢出 1 在途 + 2 刚结束 → 混合措辞。
        let mixed = (0..<7).map {
            row(shortID: "R\($0)", startedAt: base.addingTimeInterval(Double($0)), phase: .receiving)
        } + (0..<2).map {
            row(shortID: "D\($0)", startedAt: base.addingTimeInterval(Double($0) + 20),
                endedAt: base, phase: .failed)
        }
        model.ingest(rows: mixed, activeCount: 7, generatedAt: base)
        #expect(model.graphOverflowText == "另有 3 条请求未在图中展示（1 个进行中，2 条刚结束）。")
    }

    @Test("暂停期间驻留节点冻结，不因时间推进消失")
    func residencyFrozenWhilePaused() {
        let model = ActivityViewModel()
        let t0 = Date(timeIntervalSince1970: 70_000)
        let done = row(shortID: "DONE", endedAt: t0, phase: .cancelled)

        model.ingest(rows: [done], activeCount: 0, generatedAt: t0)
        model.paused = true
        model.refresh() // 暂停：no-op，快照时刻冻结
        #expect(model.graphRows.map(\.id) == [done.id])
        #expect(model.statusSummary == "显示已暂停")
    }

    @Test("apply 以快照 generatedAt 计时：新快照到期即移出，列表仍保留历史")
    func applyUsesSnapshotGeneratedAt() {
        let model = ActivityViewModel()
        let t0 = Date(timeIntervalSince1970: 80_000)
        let id = UUID()
        let entry = request(id: id, status: .succeeded,
                            startedAt: t0.addingTimeInterval(-2), endedAt: t0)

        model.apply(ActivitySnapshot(generatedAt: t0, activeCount: 0, capacity: 300,
                                     evictedCount: 0, requests: [entry]))
        #expect(model.graphRows.map(\.id) == [id])
        #expect(model.activeCount == 0)

        model.apply(ActivitySnapshot(generatedAt: t0.addingTimeInterval(5.5), activeCount: 0,
                                     capacity: 300, evictedCount: 0, requests: [entry]))
        #expect(model.graphRows.isEmpty)
        #expect(model.rows.map(\.id) == [id])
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
        #expect(older.statusText == "429 已切换")
        #expect(older.identityModelText == "OpenAI · gpt-5")
        #expect(older.elapsedMS == 800)
        #expect(older.ttftText == "—")
        #expect(older.tpsExcludingTTFTText == "—")
        #expect(older.groupID == id)
        #expect(newest.groupID == id)
        #expect(older.detailLines.contains(where: { $0.contains("已切换到 DeepSeek · deepseek-chat") }))
        #expect(older.detailLines.contains(where: { $0.contains("限流") }))
        #expect(newest.detailLines.contains(where: { $0.contains("第 2/2 次尝试成功完成") }))
        #expect(older.detailFooterText.contains("第 1/2 次尝试"))
        #expect(older.detailFooterText.contains("请求总耗时 2.0 s"))
        #expect(model.copyText().contains("1/2"))

        // 图仍是一请求一个节点；选中请求会同时高亮它的所有尝试行。
        #expect(model.requestRows.count == 1)
        #expect(model.graphRows.map(\.id) == [id])
        model.toggle(request: id)
        #expect(model.isRowHighlighted(newest))
        #expect(model.isRowHighlighted(older))
        #expect(model.statusSummary.contains("2 条尝试记录"))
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
        #expect(aRows.map(\.statusText) == ["✓ 已完成", "503 已切换", "429 已切换"])
        #expect(aRows.allSatisfy { $0.attemptCount == 3 })
        #expect(aRows[1].detailLines.contains(where: { $0.contains("已切换到 Antigravity · gemini-3-pro") }))
        #expect(model.requestRows.count == 2)
        #expect(model.activeRows.map(\.id) == [b])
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
        #expect(model.requestRows.count == 1)
        #expect(model.graphRows.map(\.id) == [id])
    }
}
