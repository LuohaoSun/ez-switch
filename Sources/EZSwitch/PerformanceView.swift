import SwiftUI
import Charts

/// 性能统计视图，嵌在「用量」页内，与用量共用时间区间筛选。
///
/// 顶部五个指标（请求数、失败率、平均 TTFT、平均 TPS 含 / 不含 TTFT，各带独立样本数）
/// 在同一张卡片里用发丝线分隔，其下是 TTFT 分段条与请求数柱状图（今天按小时、其余区间按天）；
/// 点击柱子会把指标与性能明细收敛到该时段，图表本身保留整个区间，
/// 再次点击同一根柱或点清除按钮回到整段。悬停图表时在所悬停的柱旁浮出该时段的请求数。
/// 再往下是可切换分组（路由 / 供应商 / 模型）的比较表；
/// 全部七列都可排序，点击建连+上传占比展开该组的首输出分段。
/// 点击某列按其默认方向排序，再次点击同一列反向，当前排序列显示方向箭头。
/// 路由维度的 TTFT / 含 TTFT 的 TPS 是含自动切换的请求口径；供应商 / 模型维度是单次上游尝试口径。
/// 失败率始终是上游尝试口径：失败尝试 / 全部尝试，取消也计入。
/// 不含 TTFT 的 TPS 只算生成时长，两维度共用，仅作对照。
/// 顶部总览固定为请求口径（与旧的 overall requestTTFT 一致）。
struct PerformanceView: View {
    @ObservedObject var model: UsageViewModel
    let store: UsageStore

    /// 表头与数据行使用同一列宽规格。
    private let columnLayout = TableRowLayout.performanceDetail

    /// 总览指标块的最小宽度：五个同排，放不下时回落成「主指标一行 + 2×2」。
    private static let tileMinWidth: CGFloat = 140

    var body: some View {
        content
    }

    /// 指标卡与性能明细跟随选中的柱；未选中时是整个区间。
    private var summary: PerformanceSummary { model.scopedPerformanceSummary }

    /// 路由维度用含自动切换的请求口径，其余维度用单次上游尝试口径。
    private var isRouteGrouping: Bool { model.performanceGrouping == .route }

    // MARK: - 总览取值（固定请求口径）

    private var summaryTTFTValue: Double? { summary.requestTTFTMeanMS }
    private var summaryTPSIncludingValue: Double? { summary.requestTpsIncludingTTFT }
    private var summaryTPSExcludingValue: Double? { summary.tpsExcludingTTFT }

    /// 当前分组对应的有效 TTFT 样本：路由用 requestTTFT 样本，其余用尝试 TTFT 样本。
    private func ttftSampleCount(_ s: PerformanceSummary) -> Int {
        isRouteGrouping ? s.requestTTFTSamples : s.ttftSamples
    }

    // MARK: - 主体分派

    @ViewBuilder
    private var content: some View {
        switch model.performancePhase {
        case .failed(let message):
            errorState(message)
        case .idle, .loading:
            if model.isInitialLoadingPerformance {
                loadingState
            } else {
                loadedContent
            }
        case .loaded:
            loadedContent
        }
    }

    @ViewBuilder
    private var loadedContent: some View {
        if model.performanceIsEmpty {
            noHistoryState
        } else {
            // 有转发记录就始终展示请求数与图表；无性能样本时仅以提示条说明 TTFT / TPS 为「—」。
            ScrollView {
                VStack(alignment: .leading, spacing: UsageCardMetrics.sectionSpacing) {
                    if let error = model.performanceLastError {
                        warningBanner(error)
                    }
                    if model.performanceHasNoSamples {
                        noSamplesBanner
                    }
                    metricsCard
                    if let timing = summary.requestBreakdown {
                        TTFTBreakdownView(timing: timing.mean, samples: timing.samples,
                                          available: summary.requestTTFTSamples)
                            .cardSurface(padding: UsageCardMetrics.cardPadding)
                    } else if summary.requestTTFTSamples > 0 {
                        StatusBanner(tone: .info,
                                     systemImage: "info.circle",
                                     message: "没有计时完整的 HTTP 流式样本。")
                    }
                    requestChartCard
                    comparisonCard
                }
                .padding(.horizontal, AppDesign.Space.page)
                .padding(.top, 14)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - 顶部指标

    /// 请求数是主指标（`AppDesign.brand` 放大），其余四项为次指标；指标之间只有发丝分隔线。
    /// 宽窗口五个同排；最小窗口回落成「主指标一行 + 2×2」，
    /// 标题与数值不靠压缩字号硬塞。
    private var metricsCard: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                requestCountTile.frame(minWidth: Self.tileMinWidth)
                MetricDivider()
                failureRateTile.frame(minWidth: Self.tileMinWidth)
                MetricDivider()
                ttftTile.frame(minWidth: Self.tileMinWidth)
                MetricDivider()
                tpsIncludingTile.frame(minWidth: Self.tileMinWidth)
                MetricDivider()
                tpsExcludingTile.frame(minWidth: Self.tileMinWidth)
            }
            VStack(spacing: 0) {
                requestCountTile
                MetricDivider(vertical: false)
                HStack(spacing: 0) {
                    failureRateTile
                    MetricDivider()
                    ttftTile
                }
                MetricDivider(vertical: false)
                HStack(spacing: 0) {
                    tpsIncludingTile
                    MetricDivider()
                    tpsExcludingTile
                }
            }
        }
        .cardSurface(padding: 0)
    }

    private var requestCountTile: some View {
        StatTile(title: "请求数",
                 value: UsageFormat.compact(summary.requests),
                 caption: "次 · 尝试 \(PerformanceFormat.samples(summary.attempts))",
                 help: requestCountHelp,
                 primary: true,
                 accent: AppDesign.chartInput)
    }

    /// 失败率带一条比例条：失败尝试占全部尝试的比例，无值（没有尝试）时显示「—」且不画比例条；
    /// 0 次失败是明确的零值，照常显示「0.00%」与空比例条。口径（分母是尝试数）写在说明和 tooltip 里。
    private var failureRateTile: some View {
        StatTile(title: "失败率",
                 value: PerformanceFormat.failureRate(summary.failureRate),
                 caption: summary.attempts > 0
                    ? "失败 \(UsageFormat.compact(summary.failedAttempts)) / \(UsageFormat.compact(summary.attempts)) 次尝试"
                    : "无尝试",
                 help: attemptFailureHelp,
                 accent: UsagePalette.slate,
                 meter: summary.failureRate,
                 meterTint: AppDesign.danger)
    }

    private var ttftTile: some View {
        metricTile(title: PerformanceSortKey.ttftMean.title(for: .route),
                   value: PerformanceFormat.milliseconds(summaryTTFTValue),
                   unit: "总等待",
                   samples: summary.requestTTFTSamples,
                   help: "\(ttftMeanHelp(requestScope: true))\n\(coverageHelp)",
                   accent: UsagePalette.slate)
    }

    private var tpsIncludingTile: some View {
        metricTile(title: PerformanceSortKey.tpsIncludingTTFT.title(for: .route),
                   value: PerformanceFormat.tps(summaryTPSIncludingValue),
                   unit: "Tokens/秒",
                   samples: summary.tpsSamples,
                   help: "\(tpsMeanHelp(includingTTFT: true))\n\(coverageHelp)",
                   accent: AppDesign.chartOutput)
    }

    private var tpsExcludingTile: some View {
        metricTile(title: PerformanceSortKey.tpsExcludingTTFT.title(for: .route),
                   value: PerformanceFormat.tps(summaryTPSExcludingValue),
                   unit: "Tokens/秒",
                   samples: summary.tpsSamples,
                   help: "\(tpsMeanHelp(includingTTFT: false))\n\(coverageHelp)",
                   accent: AppDesign.chartOutput.opacity(0.45))
    }

    /// 请求数口径：去重计数与尝试数并列给出，说明自动切换只计一次。
    private var requestCountHelp: String {
        "请求数：按 request_id 去重，同一请求的多次自动切换尝试只计一次。\n" +
        "区间内共 \(summary.attempts) 次转发尝试（含失败 / 取消 / 非流式，均计入请求数）。"
    }

    /// 失败率口径：分母是尝试数，不是请求数；取消也计入失败。
    private var attemptFailureHelp: String {
        guard summary.attempts > 0 else {
            return "无值：区间内没有上游尝试。"
        }
        return "失败率 = 失败尝试 ÷ 全部上游尝试。\n" +
        "失败 = outcome 不是 success，取消也计入（本区间取消 \(UsageFormat.exact(summary.cancelledAttempts)) 次）。\n" +
        "自动切换的每次尝试各自计入；路由前失败的请求没有写入 usage.sqlite，因此不计入。"
    }

    /// 无样本时显示「—」+「无样本」，与有值但为 0 的情况分开；样本数跟在单位后面。
    private func metricTile(title: String, value: String, unit: String,
                            samples: Int, help: String, accent: Color) -> some View {
        StatTile(title: title,
                 value: value,
                 caption: samples > 0 ? "\(unit) · 样本 \(PerformanceFormat.samples(samples))" : "无样本",
                 help: help,
                 accent: accent)
    }

    private func ttftMeanHelp(requestScope: Bool) -> String {
        requestScope
            ? "平均 TTFT 为请求进入路由器到首个有效输出的平均等待时间，包含自动切换等待。"
            : "平均 TTFT 为单次上游尝试开始到首个有效输出的平均等待时间，不计此前的自动切换等待。"
    }

    /// 含 TTFT 的吞吐分母覆盖整个响应期，攒批一次性下发也不失真；
    /// 不含 TTFT 的版本只算生成时长，作为服务端"纯生成速度"的对照，攒批下发时会偏高。
    private func tpsMeanHelp(includingTTFT: Bool) -> String {
        includingTTFT
            ? "平均 TPS(含TTFT) = 输出 Token 总数 ÷（请求 TTFT 总和 + 生成总时长）。时间以秒计，包含自动切换等待。输出包含推理 Token。"
            : "平均 TPS = 输出 Token 总数 ÷ 生成总时长（秒）。从首个有效输出计时到流结束，输出包含推理 Token。上游集中返回时数值可能偏高，可对照 TPS(含TTFT)。"
    }

    /// 分母解释：只统计成功流式请求，以及包含升级前无性能数据的全部尝试历史。
    private var coverageHelp: String {
        let s = summary
        guard s.attempts > 0 else { return "区间内没有转发尝试，因此没有可统计的性能样本。" }
        return "区间内共 \(s.attempts) 次转发尝试，其中 \(s.successfulStreamingAttempts) 次为成功完成的流式请求。TTFT、TPS 和 TPS(含TTFT) 仅统计其中数据完整的样本。"
    }

    // MARK: - 请求数图表

    /// 请求数柱状图：展示整个区间的去重请求数序列；点击柱子收敛指标卡与明细，图表本身不裁剪。
    private var requestChartCard: some View {
        PerformanceRequestChart(model: model, store: store)
    }

    // MARK: - 比较表

    private var comparisonCard: some View {
        let rows = model.sortedPerformanceGroups
        let maxRequests = rows.map { $0.summary.requests }.max() ?? 0
        return VStack(alignment: .leading, spacing: 0) {
            // 与用量明细同一层级：标题、分组 segmented 紧邻；排序不再占用控件，改为点击列头。
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Text("性能明细")
                        .font(.headline)
                        .help("数值悬停可查看该分组的有效样本数；顶部卡片显示所选范围的总样本数。")
                    CountBadge(count: rows.count)
                }
                Spacer(minLength: 8)
                Picker("分组", selection: $model.performanceGrouping) {
                    ForEach(UsageGrouping.allCases) { grouping in
                        Text(grouping.title).tag(grouping)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
                .accessibilityLabel("按分组查看性能")
                .help(groupingHelp)
            }
            .padding(.bottom, 10)

            tableHeader
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    HoverableTableRow(horizontalPadding: UsageCardMetrics.tableInset) {
                        groupRow(row, maxRequests: maxRequests)
                    }
                    if model.expandedTimingGroups.contains(row.id), let timing = breakdown(row.summary) {
                        TTFTBreakdownView(timing: timing.mean, samples: timing.samples,
                                          available: ttftSampleCount(row.summary))
                            .padding(12)
                            .background(
                                AppDesign.inset,
                                in: RoundedRectangle(cornerRadius: UsageCardMetrics.tileCornerRadius, style: .continuous)
                            )
                            .padding(.bottom, 8)
                    }
                    if row.id != rows.last?.id {
                        Divider()
                            .opacity(0.5)
                            .padding(.horizontal, UsageCardMetrics.tableInset)
                    }
                }
            }
            .padding(.top, 2)
        }
        .cardSurface(padding: UsageCardMetrics.cardPadding)
    }

    /// 分组口径不再单独占说明行，改为分组控件的 tooltip。
    private var groupingHelp: String {
        isRouteGrouping
            ? "按路由分组时，TTFT 和 TPS(含TTFT) 包含自动切换等待。"
            : "按供应商或模型分组时，TTFT 和 TPS(含TTFT) 只计算单次上游尝试。"
    }

    /// 表头是一条圆角浅底带，行内缩与数据行一致，列宽逐列对齐。
    private var tableHeader: some View {
        columnLayout {
            headerCell(.name)
            headerCell(.failureRate)
            headerCell(.ttftMean)
            headerCell(.networkShare)
            headerCell(.tpsIncludingTTFT)
            headerCell(.tpsExcludingTTFT)
            headerCell(.requests)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, UsageCardMetrics.tableInset)
        .padding(.vertical, 6)
        .background(
            AppDesign.inset,
            in: RoundedRectangle(cornerRadius: UsageCardMetrics.rowCornerRadius, style: .continuous)
        )
    }

    /// 列头文案：与总览指标同名（请求数 / 失败率 / 建连+上传），表头、指标卡与口径说明用同一套词。
    private func displayTitle(_ key: PerformanceSortKey) -> String {
        switch key {
        case .requests: return "请求数"
        case .failureRate: return "失败率"
        case .networkShare: return "建连+上传"
        case .name, .ttftMean, .tpsIncludingTTFT, .tpsExcludingTTFT:
            return key.columnTitle(for: model.performanceGrouping)
        }
    }

    /// 列头即排序入口：点击按该列排序，再次点击反向；当前排序列右侧显示方向箭头。
    private func headerCell(_ key: PerformanceSortKey) -> some View {
        let isActive = model.isPerformanceSortActive(key)
        return Button {
            model.togglePerformanceSort(key)
        } label: {
            SortHeaderLabel(title: displayTitle(key),
                            leading: key == .name,
                            isActive: isActive,
                            ascending: model.performanceSortAscending)
        }
        .buttonStyle(.plain)
        .help(headerHelp(key))
        .accessibilityLabel("按\(displayTitle(key))排序")
        .accessibilityValue(isActive
                            ? (model.performanceSortAscending ? "已按升序排列" : "已按降序排列")
                            : "未排序")
    }

    /// 列口径 + 点击排序提示（当前方向 / 新列默认方向）合成一个 tooltip。
    /// 「无值恒定置后」只对指标列与失败率列有意义：名称总有值，请求数恒为已知值。
    private func headerHelp(_ key: PerformanceSortKey) -> String {
        let sortHint: String
        if model.isPerformanceSortActive(key) {
            sortHint = model.performanceSortAscending
                ? "当前升序（小值在前），点击改为降序"
                : "当前降序（大值在前），点击改为升序"
        } else if key == .failureRate {
            sortHint = "点击排序，默认降序（失败率高的在前）"
        } else {
            sortHint = key.defaultAscending
                ? "点击排序，默认升序（小值在前）"
                : "点击排序，默认降序（大值在前）"
        }
        let base = "\(columnHelp(key))\n\(sortHint)"
        switch key {
        case .failureRate, .ttftMean, .networkShare, .tpsIncludingTTFT, .tpsExcludingTTFT:
            return "\(base)；无值（—）恒定置后。"
        case .name, .requests:
            return "\(base)。"
        }
    }

    /// 列口径进入表头 tooltip，替代原先独立的分组说明行。
    private func columnHelp(_ key: PerformanceSortKey) -> String {
        switch key {
        case .name:
            return "名称：当前分组（路由 ID / 供应商 / 模型）的显示名。"
        case .failureRate:
            return "失败率：失败尝试 ÷ 全部上游尝试；失败 = outcome 不是 success，取消也计入。自动切换的每次尝试各自计入，分母不是请求数；路由前失败未入库，不计入。"
        case .requests:
            return "请求数：按 request_id 去重；同一请求的自动切换尝试只计一次。"
        case .networkShare:
            return TTFTBreakdownView.shareHelp
        case .ttftMean:
            return ttftMeanHelp(requestScope: isRouteGrouping)
        case .tpsIncludingTTFT:
            return isRouteGrouping
                ? tpsMeanHelp(includingTTFT: true)
                : "平均 TPS(含TTFT) = 输出 Token 总数 ÷（上游尝试 TTFT 总和 + 生成总时长）。时间以秒计，输出包含推理 Token。"
        case .tpsExcludingTTFT:
            return tpsMeanHelp(includingTTFT: false)
        }
    }

    private func groupRow(_ row: PerformanceGroupRow, maxRequests: Int) -> some View {
        let s = row.summary
        let ttft = PerformanceFormat.milliseconds(isRouteGrouping ? s.requestTTFTMeanMS : s.ttftMeanMS)
        let tpsIncluding = PerformanceFormat.tps(isRouteGrouping ? s.requestTpsIncludingTTFT : s.tpsIncludingTTFT)
        let tpsExcluding = PerformanceFormat.tps(s.tpsExcludingTTFT)
        let sampleCount = ttftSampleCount(s)

        return columnLayout {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !row.subtitle.isEmpty {
                    Text(row.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                requestShareBar(s, maxRequests: maxRequests)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .help(row.subtitle.isEmpty ? row.title : "\(row.title)\n\(row.subtitle)")

            failureRateCell(s)
            valueCell(ttft, help: "\(PerformanceSortKey.ttftMean.columnTitle(for: model.performanceGrouping))：\(sampleCount) 个 TTFT 样本")
            timingCell(row)
            valueCell(tpsIncluding, help: "\(PerformanceSortKey.tpsIncludingTTFT.columnTitle(for: model.performanceGrouping))：\(s.tpsSamples) 个 TPS 样本")
            valueCell(tpsExcluding, help: "\(PerformanceSortKey.tpsExcludingTTFT.columnTitle(for: model.performanceGrouping))：\(s.tpsSamples) 个 TPS 样本")
            requestsCell(s)
        }
        .padding(.vertical, 6)
    }

    /// 名称下方的比例条：`chartInput`，长度是该组请求数 / 全表最大请求数，行与行之间可直接比较。
    @ViewBuilder
    private func requestShareBar(_ s: PerformanceSummary, maxRequests: Int) -> some View {
        if maxRequests > 0 {
            ShareBar(segments: [
                ShareBar.Segment(fraction: Double(max(s.requests, 0)) / Double(maxRequests),
                                 color: AppDesign.chartInput)
            ])
            .frame(maxWidth: 140)
            .padding(.top, 2)
        }
    }

    private func breakdown(_ summary: PerformanceSummary) -> TTFTBreakdownSummary? {
        isRouteGrouping ? summary.requestBreakdown : summary.breakdown
    }

    @ViewBuilder
    private func timingCell(_ row: PerformanceGroupRow) -> some View {
        if let timing = breakdown(row.summary) {
            let expanded = model.expandedTimingGroups.contains(row.id)
            let share = PerformanceFormat.networkShare(timing.mean.networkShare)
            Button {
                if expanded { model.expandedTimingGroups.remove(row.id) }
                else { model.expandedTimingGroups.insert(row.id) }
            } label: {
                HStack(spacing: 4) {
                    Text(share)
                        .font(.system(.callout, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                }
                .foregroundStyle(AppDesign.brand)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(row.title) 建连+上传占比 \(share)，\(expanded ? "收起" : "展开") TTFT 分段")
            .help("\(timing.samples) 个完整样本，点击\(expanded ? "收起" : "展开") TTFT 分段。\n\(TTFTBreakdownView.shareHelp)")
        } else {
            valueCell("—", help: "该分组没有计时完整的 TTFT 分段样本。")
        }
    }

    /// 无值（「—」，没有样本）与零值分开：无值最淡并在 tooltip 里写明「无样本」。
    private func valueCell(_ text: String, help: String) -> some View {
        StatsNumberCell(text: text,
                        help: text == "—" ? "无值：无样本\n\(help)" : help)
    }

    /// 失败率：分母是该分组的上游尝试数，不是请求数；取消也计入失败。
    /// 无值（没有尝试，「—」）最淡；0% 是明确的零值，用次要色；达到 5% 起用危险色提醒，其余保持主文字色。
    private func failureRateCell(_ s: PerformanceSummary) -> some View {
        let help = s.attempts > 0
            ? "失败 \(UsageFormat.exact(s.failedAttempts)) / \(UsageFormat.exact(s.attempts)) 次尝试，其中取消 \(UsageFormat.exact(s.cancelledAttempts)) 次。\n失败 = outcome 不是 success；自动切换的每次尝试各自计入。"
            : "无值：该分组没有上游尝试。"
        return StatsNumberCell(text: PerformanceFormat.failureRate(s.failureRate),
                               help: help,
                               tint: failureTint(s.failureRate),
                               isZero: s.failureRate == 0)
    }

    private func failureTint(_ rate: Double?) -> Color? {
        guard let rate = rate, rate.isFinite else { return nil }
        return rate >= 0.05 ? AppDesign.danger : nil
    }

    private func requestsCell(_ s: PerformanceSummary) -> some View {
        StatsNumberCell(text: UsageFormat.compact(s.requests),
                        help: "请求数：\(UsageFormat.exact(s.requests))（按 request_id 去重）\n转发尝试：\(UsageFormat.exact(s.attempts)) 次",
                        isZero: s.requests == 0)
    }

    // MARK: - 空 / 错误 / 加载

    private var noHistoryState: some View {
        UsagePageState(kind: .empty,
                       title: "当前区间暂无记录",
                       detail: "所选时间区间内没有转发记录，暂无性能数据。",
                       symbol: "speedometer")
    }

    /// 有转发记录但无 TTFT / TPS 样本：请求数与图表照常展示，仅提示延迟 / 吞吐不可用。
    private var noSamplesBanner: some View {
        StatusBanner(tone: .info,
                     systemImage: "info.circle",
                     message: noSamplesBannerText)
    }

    /// 选中柱时点名所选时段，避免把「这一小时没样本」误读成「整个区间没样本」。
    private var noSamplesBannerText: String {
        let scope = model.performanceSelectedBucket.map { "所选时段（\($0.label())）" } ?? "当前区间"
        return "\(scope)没有有效流式样本。"
    }

    private func errorState(_ message: String) -> some View {
        UsagePageState(kind: .error,
                       title: "性能统计不可用",
                       detail: "\(message)\n请求仍可正常转发。",
                       symbol: "exclamationmark.triangle") {
            Button {
                Task { await model.refresh(store: store) }
            } label: {
                Label("重试", systemImage: "arrow.clockwise")
            }
        }
    }

    private var loadingState: some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.small)
            Text("正在读取性能样本…")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func warningBanner(_ message: String) -> some View {
        StatusBanner(tone: .warning,
                     systemImage: "exclamationmark.triangle.fill",
                     message: "刷新失败：\(message)（保留上次数据）")
    }
}

// MARK: - 请求数图表

/// 每日 / 每小时请求数柱状图（`chartInput` 单序列）。
///
/// 图表粒度与用量页一致：今天按小时，其余区间按天。悬停时在所悬停的柱旁浮出该时段的精确请求数；
/// 点击柱子把指标与明细收敛到该时段（再次点击或点空白处回到整段，提示在 tooltip 里）。
/// 悬停与选中都只改柱的透明度，图表数据与坐标轴不变。
struct PerformanceRequestChart: View {
    @ObservedObject var model: UsageViewModel
    let store: UsageStore

    @StateObject private var hover = ChartHoverState()

    private var isHourly: Bool { model.chartUnit == .hour }

    var body: some View {
        let points = model.chartPoints
        StatsChartCard(title: isHourly ? "每小时请求数" : "每日请求数",
                       legend: [ChartLegendEntry(label: "请求数", color: AppDesign.chartInput)],
                       hint: hint) {
            chart(points)
        }
    }

    private func chart(_ points: [UsageDay]) -> some View {
        let unit = model.chartUnit
        let xLabel = isHourly ? "时间" : "日期"
        return Chart(points) { point in
            BarMark(
                x: .value(xLabel, point.date, unit: unit),
                y: .value("请求数", point.requests),
                width: .ratio(0.62)
            )
            .foregroundStyle(AppDesign.chartInput)
            .cornerRadius(3)
            .opacity(barOpacity(point.date))
        }
        // 固定 X 轴为当前区间，与用量图表一致，避免只有零星柱时被压缩。
        .chartXScale(domain: model.range.from...model.range.to)
        .statsChartAxes(isHourly: isHourly,
                        dates: isHourly ? model.chartHours : model.chartDates)
        .statsChartInteraction(points: points, unit: unit, hover: hover,
                               readout: readout(in: points)) { date in
            handleTap(date, points: points, unit: unit)
        }
    }

    /// 选中的柱最亮；悬停的柱次之；其余按是否存在选中 / 悬停压暗。
    private func barOpacity(_ date: Date) -> Double {
        if let active = model.performanceActiveBucket {
            if active.date == date { return 1 }
            return hover.date == date ? 0.62 : 0.32
        }
        if let hovered = hover.date {
            return hovered == date ? 1 : 0.55
        }
        return 1
    }

    private func handleTap(_ date: Date?, points: [UsageDay], unit: Calendar.Component) {
        guard let date = date else {
            model.clearPerformanceSelection()
            return
        }
        let store = self.store
        model.togglePerformanceSelection(at: date, points: points, unit: unit) { from, to, grouping in
            try await store.performanceSnapshot(from: from, to: to, grouping: grouping)
        }
    }

    private func readout(in points: [UsageDay]) -> ChartReadout? {
        guard let date = hover.date,
              let point = points.first(where: { $0.date == date }) else { return nil }
        let heading = isHourly ? UsageFormat.bucketHour(point.date) : UsageFormat.day(point.date)
        return ChartReadout(heading: heading, values: [
            ChartReadoutValue(label: "请求数", value: UsageFormat.exact(point.requests), color: AppDesign.chartInput)
        ])
    }

    /// 操作提示只放在 tooltip 里，卡片内不常驻教学文字。
    private var hint: String {
        model.performanceActiveBucket == nil
            ? "点选柱形，将指标与明细收敛到该时段"
            : "再次点击所选柱或空白处，恢复整个区间"
    }
}
