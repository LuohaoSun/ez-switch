import SwiftUI
import AppKit
import Charts

/// 用量统计页。数据全部来自本机 UsageStore；不做费用估算，标签统一是 Token 与缓存命中。
///
/// 视觉：`AppDesign.canvas` 画布 + `AppDesign.surface` 卡片；总览是一张卡片里用发丝线分隔的五个指标，
/// `chartInput` = 输入、`chartOutput` = 输出，图表、图例、比例条与指标色点共用这两条数据色。
struct UsageView: View {
    let store: UsageStore

    @StateObject private var model: UsageViewModel
    @Environment(\.settingsPageActive) private var pageActive

    /// 列宽规格：与性能明细共用 `TableRowLayout.statsDetail`；
    /// 名称列权重最高、五个数值列等宽，表头与数据行逐列严格对齐。
    private let columnLayout = TableRowLayout.statsDetail

    /// 总览指标块的最小宽度：五个同排，放不下时由 `ViewThatFits` 回落成 3+2。
    private static let tileMinWidth: CGFloat = 120

    /// `initialSection` 由侧栏入口决定：用量入口传 .usage，性能入口传 .performance。
    /// 在 init 里写入 ViewModel，配合调用方的稳定视图身份，不依赖 onAppear 重置。
    init(store: UsageStore, initialSection: UsageSection = .usage) {
        self.store = store
        _model = StateObject(wrappedValue: UsageViewModel(section: initialSection))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .alert("操作失败", isPresented: actionErrorBinding) {
                    Button("好", role: .cancel) { model.actionError = nil }
                } message: {
                    Text(model.actionError ?? "")
                }
        }
        .background(AppDesign.canvas)
        .toolbar {
            // 主操作保持单个按钮；CSV 与清除放进「更多」，确认弹窗与禁用条件不变。
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await model.refresh(store: store) }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .help("立即刷新统计")
                .accessibilityLabel("刷新统计")
            }

            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        Task { await model.exportCSV(store: store) }
                    } label: {
                        Label("导出 CSV", systemImage: "square.and.arrow.up")
                    }
                    .disabled(model.isEmpty || model.isExporting)

                    Divider()

                    Button(role: .destructive) {
                        model.confirmClear = true
                    } label: {
                        Label("清除历史", systemImage: "trash")
                    }
                    .disabled(model.isEmpty || model.isClearing)
                } label: {
                    Label("更多", systemImage: "ellipsis.circle")
                }
                .help("导出 CSV 或清除本机用量历史")
                .accessibilityLabel("更多操作")
            }
        }
        .alert("清除用量历史？", isPresented: $model.confirmClear) {
            Button("取消", role: .cancel) {}
            Button("永久清除", role: .destructive) {
                Task { await model.clearHistory(store: store) }
            }
        } message: {
            Text("将永久删除此核心的全部用量记录。路由和供应商配置不变。")
        }
        .task(id: pageActive ? model.reloadKey : nil) {
            guard pageActive else { return }
            await model.runRefreshLoop(store: store)
        }
        .task(id: pageActive ? model.trendKey : nil) {
            if pageActive { await model.refreshTrend(store: store) }
        }
    }

    // MARK: - 顶部标题与区间控制

    /// 区间始终靠左，长状态在窄窗口另起一行。
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 14) {
                rangePicker
                if model.preset == .custom {
                    customDaysControl
                }
                Spacer(minLength: 8)
                if hasHeaderStatus {
                    headerStatus
                }
                rangeSummaryView
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 12) {
                    rangePicker
                    if model.preset == .custom {
                        customDaysControl
                    }
                    Spacer(minLength: 0)
                    rangeSummaryView
                }
                if hasHeaderStatus { headerStatus }
            }
        }
        .padding(.horizontal, AppDesign.Space.page)
        .padding(.vertical, 12)
    }

    private var hasHeaderStatus: Bool {
        model.isExporting || model.isClearing
            || model.shownPendingBucket != nil
            || model.shownSelectionError != nil
            || model.shownSelectedBucket != nil
            || model.shownSelectedGroupTitle != nil
    }

    /// 状态：导出 / 清除进度与图表选择 chip，按内容宽度排布，不参与标题换行。
    private var headerStatus: some View {
        HStack(spacing: 8) {
            if model.isExporting || model.isClearing {
                ProgressView().controlSize(.small)
            }
            if let pending = model.shownPendingBucket {
                selectionLoadingIndicator(pending)
            } else if let error = model.shownSelectionError {
                selectionErrorIndicator(error)
            } else if let bucket = model.shownSelectedBucket {
                selectionIndicator(bucket)
            }
            if let title = model.shownSelectedGroupTitle {
                groupSelectionIndicator(title: title, grouping: model.shownSelectedGroupGrouping)
                if model.trendError {
                    Button("重试趋势图") { Task { await model.refreshTrend(store: store) } }
                } else if model.chartPoints.isEmpty {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .fixedSize()
    }

    private var rangePicker: some View {
        Picker("时间区间", selection: $model.preset) {
            ForEach(UsageRangePreset.pagePresets) { preset in
                Text(preset.title).tag(preset)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel("时间区间")
    }

    /// 日期范围：单日（今天）只写一天，不重复成「12月17日 – 12月17日」。
    private var rangeSummaryView: some View {
        HStack(spacing: 5) {
            Image(systemName: "calendar")
                .font(.caption)
                .accessibilityHidden(true)
            Text(rangeSummary)
                .monospacedDigit()
                .lineLimit(1)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .fixedSize()
    }

    /// 自定义「近 N 天」输入：与区间选择器同一行，窄窗口下由日期说明让出空间。
    private var customDaysControl: some View {
        HStack(spacing: 4) {
            Text("近")
            TextField("", text: customDaysBinding, onEditingChanged: { editing in
                if !editing { model.commitCustomLastNDaysInput() }
            })
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
            .frame(width: 48)
            .multilineTextAlignment(.center)
            .onSubmit { model.commitCustomLastNDaysInput() }
            .accessibilityLabel("最近天数")
            .help("输入正整数天数，回车或失焦生效")
            Text("天")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var rangeSummary: String {
        let range = model.range
        let start = UsageFormat.day(range.from)
        let end = UsageFormat.day(range.inclusiveEnd)
        return start == end ? start : "\(start) – \(end)"
    }

    /// 已选柱的时段指示与清除入口：选中态用 `AppDesign.brand` 着色。
    private func selectionIndicator(_ bucket: UsageChartSelection) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "chart.bar.fill")
            Text("已选 \(bucket.label())")
                .monospacedDigit()
            Button { model.clearShownSelection() } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("清除所选时段")
        }
        .statusChip(tint: AppDesign.brand)
        .accessibilityElement(children: .contain)
    }

    /// 取数中的目标：点击立即有反馈，已展示数据保持到提交。
    private func selectionLoadingIndicator(_ bucket: UsageChartSelection) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text("正在加载 \(bucket.label())…")
        }
        .statusChip(tint: Color.secondary)
        .accessibilityElement(children: .combine)
    }

    private func groupSelectionIndicator(title: String, grouping: UsageGrouping) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease.circle.fill")
            Text("已选\(grouping.title)：\(title)")
                .lineLimit(1)
                .frame(maxWidth: 240)
                .help(title)
            Button { model.clearShownGroupSelection() } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("清除所选分组")
        }
        .statusChip(tint: AppDesign.brand)
        .accessibilityElement(children: .contain)
    }

    /// 加载失败：保留上一个 scope，仅就地提示，不改变布局。
    private func selectionErrorIndicator(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle")
            Text("所选时段加载失败")
        }
        .statusChip(tint: AppDesign.warning)
        .help(message)
        .accessibilityElement(children: .combine)
    }

    /// 仅合法正整数即时生效；非法输入只改缓冲，提交时回退，避免瞬时错误范围。
    private var customDaysBinding: Binding<String> {
        Binding(
            get: { model.customLastNDaysInput },
            set: { newValue in
                model.customLastNDaysInput = newValue
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if let value = Int(trimmed), value >= 1 {
                    model.customLastNDays = min(value, model.maxCustomLastNDays)
                }
            }
        )
    }

    private var actionErrorBinding: Binding<Bool> {
        Binding(
            get: { model.actionError != nil },
            set: { if !$0 { model.actionError = nil } }
        )
    }

    // MARK: - 主体分派

    @ViewBuilder
    private var content: some View {
        if model.section == .performance {
            PerformanceView(model: model, store: store)
        } else {
            usageContent
        }
    }

    @ViewBuilder
    private var usageContent: some View {
        switch model.phase {
        case .failed(let message):
            errorState(message)
        case .idle, .loading:
            if model.isInitialLoading {
                loadingState
            } else {
                loadedContent
            }
        case .loaded:
            loadedContent
        }
    }

    /// 单一滚动区：总览 + 完整图表 + 明细表头与行都在同一 ScrollView 内，
    /// 避免上下两个滚动区互相争高。明细行选择后只收敛总览，不裁剪趋势图。
    @ViewBuilder
    private var loadedContent: some View {
        if model.isEmpty {
            emptyState
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: UsageCardMetrics.sectionSpacing) {
                    if let error = model.lastError {
                        warningBanner(error)
                    }
                    overviewCard
                    if let images = scopedImages { imageSummary(images) }
                    chartCard
                    detailsCard
                }
                .padding(AppDesign.Space.page)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - 总览

    private var scopedImages: ImageUsage? {
        guard let id = model.selectedUsageGroupID else { return model.scopedSnapshot?.images }
        return model.scopedSnapshot?.groups.first { $0.id == id }?.images
    }

    private func imageSummary(_ images: ImageUsage) -> some View {
        HStack(spacing: 0) {
            StatTile(title: "返回图片", value: UsageFormat.compact(images.count), caption: "张 · 生成与编辑",
                     help: "实际返回 \(images.count) 张成图，输入图、蒙版和流式预览不计入。", primary: true, accent: AppDesign.chartInput)
            MetricDivider()
            StatTile(title: "图像请求", value: UsageFormat.compact(images.requests), caption: "次 · 已去重",
                     help: "共 \(images.requests) 次请求。同一请求切换供应商只计一次，已包含在总请求数中。", accent: UsagePalette.slate)
            MetricDivider()
            StatTile(title: "失败尝试", value: UsageFormat.compact(images.failures), caption: "共 \(UsageFormat.compact(images.attempts)) 次尝试",
                     help: "上游尝试 \(images.attempts) 次，其中失败或取消 \(images.failures) 次。", accent: UsagePalette.slate)
            MetricDivider()
            StatTile(title: "平均耗时", value: PerformanceFormat.milliseconds(images.meanDurationMS), caption: "成功尝试",
                     help: "成功的单次上游尝试从开始到响应转发完成的平均时长，按请求尝试计，不按图片张数计。", accent: UsagePalette.slate)
        }.cardSurface(padding: 0)
    }

    /// 卡片与明细都跟随图表选择；取数期间保持上一个 scope 的结构与数据，
    /// 由标题旁的 chip 标明当前状态。
    ///
    /// 一张卡片、五个指标，指标之间只有发丝分隔线；主指标（总 Token）用 `AppDesign.brand` 放大。
    /// 常规宽度同排，窄到放不下时回落成 3+2，避免数值被压到截断。
    private var overviewCard: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                totalTile.frame(minWidth: Self.tileMinWidth)
                MetricDivider()
                inputTile.frame(minWidth: Self.tileMinWidth)
                MetricDivider()
                outputTile.frame(minWidth: Self.tileMinWidth)
                MetricDivider()
                cachedTile.frame(minWidth: Self.tileMinWidth)
                MetricDivider()
                cacheRateTile.frame(minWidth: Self.tileMinWidth)
            }
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    totalTile
                    MetricDivider()
                    inputTile
                    MetricDivider()
                    outputTile
                }
                MetricDivider(vertical: false)
                HStack(spacing: 0) {
                    cachedTile
                    MetricDivider()
                    cacheRateTile
                }
            }
        }
        .cardSurface(padding: 0)
    }

    private var overviewTotals: UsageTotals { model.scopedTotals }

    private var totalTile: some View {
        metricTile(title: "总 Token", value: overviewTotals.total,
                   reported: max(overviewTotals.inputAttempts, overviewTotals.outputAttempts),
                   attempts: overviewTotals.attempts, unit: "Tokens",
                   helpNote: "总 Token = 输入 + 输出；缓存命中已包含在输入中，未上报的分项不作估算。",
                   primary: true, accent: AppDesign.brand)
    }

    private var inputTile: some View {
        metricTile(title: "输入", value: overviewTotals.input,
                   reported: overviewTotals.inputAttempts,
                   attempts: overviewTotals.attempts, unit: "Tokens",
                   helpNote: coverageSummary,
                   accent: AppDesign.chartInput)
    }

    private var outputTile: some View {
        metricTile(title: "输出", value: overviewTotals.output,
                   reported: overviewTotals.outputAttempts,
                   attempts: overviewTotals.attempts, unit: "Tokens",
                   accent: AppDesign.chartOutput)
    }

    private var cachedTile: some View {
        metricTile(title: "缓存命中", value: overviewTotals.cachedInput,
                   reported: overviewTotals.cachedInputAttempts,
                   attempts: overviewTotals.attempts, unit: "Tokens", helpNote: "输入的子集",
                   accent: AppDesign.chartInput.opacity(0.45))
    }

    /// 缓存命中率卡：上游没上报缓存/输入或输入为 0 时显示「—」（无值），不用精确的 0% 冒充缺失；
    /// 比例条只在命中率已知时绘制。说明行只在有状态要交代时出现（未上报 / 无输入 / 部分覆盖），
    /// 常态下的「命中/输入」公式不再常驻，口径留在 tooltip。
    private var cacheRateTile: some View {
        let caption = model.cacheRateCaption
        return StatTile(title: "缓存命中率",
                        value: UsageFormat.cacheRateText(model.cacheHitRate),
                        caption: caption == "命中/输入" ? "" : caption,
                        help: model.cacheRateHelp,
                        accent: UsagePalette.slate,
                        meter: model.cacheHitRate,
                        meterTint: AppDesign.chartOutput)
    }

    /// 无值与零值分开：上游没上报显示「—」+「未上报」；上报了且为 0 显示「0」+ 单位。
    private func metricTile(title: String, value: Int, reported: Int, attempts: Int, unit: String,
                            helpNote: String? = nil, primary: Bool = false,
                            accent: Color) -> some View {
        let missing = attempts > 0 && reported == 0
        let base = missing ? "\(title)：本区间无值，上游未上报（—）"
                           : "\(title)：\(UsageFormat.exact(value)) \(unit)"
        return StatTile(title: title,
                        value: missing ? "—" : UsageFormat.compact(value),
                        caption: missing ? "未上报" : unit,
                        help: [base, helpNote].compactMap { $0 }.joined(separator: "\n"),
                        primary: primary,
                        accent: accent)
    }

    /// 上游尝试用量的覆盖情况；仅在存在尝试时有意义，作为输入指标卡的 tooltip 补充。
    private var coverageSummary: String? {
        let totals = model.scopedTotals
        guard totals.attempts > 0 else { return nil }
        let unknown = max(0, totals.attempts - totals.knownAttempts)
        var text = "已获取 \(totals.knownAttempts)/\(totals.attempts) 次上游尝试用量"
        if unknown > 0 {
            text += "（\(unknown) 次未知或部分）"
        }
        return text
    }

    // MARK: - 图表

    private var chartCard: some View {
        UsageTokenChart(model: model, store: store)
    }

    // MARK: - 明细

    private var detailsCard: some View {
        let groups = model.sortedUsageGroups
        let maxTotal = groups.map { $0.totals.total }.max() ?? 0
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Text("用量明细").font(.headline)
                    CountBadge(count: groups.count)
                }
                Spacer(minLength: 8)
                Picker("分组", selection: $model.grouping) {
                    ForEach(UsageGrouping.allCases) { grouping in
                        Text(grouping.title).tag(grouping)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
                .accessibilityLabel("按分组查看用量")
            }
            .padding(.bottom, 10)

            tableHeader
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(groups) { row in
                    HoverableTableRow(horizontalPadding: UsageCardMetrics.tableInset,
                                      isSelected: model.selectedUsageGroupID == row.id,
                                      onSelect: { model.toggleUsageGroupSelection(row) }) {
                        groupRow(row, maxTotal: maxTotal)
                    }
                    if row.id != groups.last?.id {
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

    /// 表头是一条圆角浅底带，行内缩与数据行一致，列宽逐列对齐。
    private var tableHeader: some View {
        columnLayout {
            headerCell(.name)
            headerCell(.total)
            headerCell(.input)
            headerCell(.output)
            headerCell(.cached)
            headerCell(.cacheRate)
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

    /// 列头文案：与总览指标同名（缓存命中 / 缓存命中率），表头、指标卡与口径说明用同一套词。
    private func displayTitle(_ key: UsageSortKey) -> String {
        switch key {
        case .total: return "总 Token"
        case .cached: return "缓存命中"
        case .cacheRate: return "缓存命中率"
        case .name, .input, .output: return key.title
        }
    }

    /// 列头即排序入口：点击按该列排序，再次点击反向；当前排序列右侧显示方向箭头。
    /// 与性能表列头同款，箭头隐藏时保留同宽占位，避免列表横向跳动。
    private func headerCell(_ key: UsageSortKey) -> some View {
        let isActive = model.isUsageSortActive(key)
        return Button {
            model.toggleUsageSort(key)
        } label: {
            SortHeaderLabel(title: displayTitle(key),
                            leading: key == .name,
                            isActive: isActive,
                            ascending: model.usageSortAscending)
        }
        .buttonStyle(.plain)
        .help(headerHelp(key))
        .accessibilityLabel("按\(displayTitle(key))列排序")
        .accessibilityValue(isActive
                            ? (model.usageSortAscending ? "已按升序排列" : "已按降序排列")
                            : "未排序")
    }

    /// 列口径 + 点击排序提示合成一个 tooltip；「未上报/未知恒定置后」只对数值列有意义。
    private func headerHelp(_ key: UsageSortKey) -> String {
        let sortHint: String
        if model.isUsageSortActive(key) {
            sortHint = model.usageSortAscending
                ? "当前升序（小值在前），点击改为降序"
                : "当前降序（大值在前），点击改为升序"
        } else {
            sortHint = key.defaultAscending
                ? "点击排序，默认升序（小值在前）"
                : "点击排序，默认降序（大值在前）"
        }
        let base = "\(columnHelp(key))\n\(sortHint)"
        switch key {
        case .name:
            return "\(base)。"
        case .total, .input, .output, .cached, .cacheRate:
            return "\(base)；无值（—）恒定置后。"
        }
    }

    /// 各列统计口径；输入 / 缓存 / 缓存率的措辞与单元格 tooltip 保持一致。
    private func columnHelp(_ key: UsageSortKey) -> String {
        switch key {
        case .name:
            return "名称：当前分组（路由 ID / 供应商 / 模型）的显示名。"
        case .total:
            return "总 Token = 输入 + 输出；缓存命中已包含在输入中。"
        case .input:
            return "输入 token 总量（含缓存命中）。"
        case .output:
            return "输出 token 总量。"
        case .cached:
            return "缓存命中 token，是输入的子集。"
        case .cacheRate:
            return "缓存命中率 = 已上报缓存 ÷ 已上报输入；未上报或无输入时无值（—）。"
        }
    }

    private func groupRow(_ row: UsageGroupRow, maxTotal: Int) -> some View {
        let totals = row.totals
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
                if isPartial(totals) {
                    Text("部分尝试未上报")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                shareBar(totals, maxTotal: maxTotal)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .help((row.subtitle.isEmpty ? row.title : "\(row.title)\n\(row.subtitle)\n")
                  + "点击行以更新上方总览；再次点击取消筛选。")

            numberCell(value: totals.total,
                       reported: max(totals.inputAttempts, totals.outputAttempts),
                       attempts: totals.attempts)
            numberCell(value: totals.input, reported: totals.inputAttempts, attempts: totals.attempts)
            numberCell(value: totals.output, reported: totals.outputAttempts, attempts: totals.attempts)
            numberCell(value: totals.cachedInput, reported: totals.cachedInputAttempts, attempts: totals.attempts)
            cacheRateCell(totals)
        }
        .padding(.vertical, 6)
    }

    /// 名称下方的比例条：`chartInput` = 输入、`chartOutput` = 输出，长度按全表最大总量归一，行与行之间可直接比较。
    @ViewBuilder
    private func shareBar(_ totals: UsageTotals, maxTotal: Int) -> some View {
        if maxTotal > 0 {
            let scale = Double(maxTotal)
            ShareBar(segments: [
                ShareBar.Segment(fraction: Double(max(totals.input, 0)) / scale, color: AppDesign.chartInput),
                ShareBar.Segment(fraction: Double(max(totals.output, 0)) / scale, color: AppDesign.chartOutput)
            ])
            .frame(maxWidth: 140)
            .padding(.top, 2)
        }
    }

    private func isPartial(_ totals: UsageTotals) -> Bool {
        guard totals.attempts > 0 else { return false }
        return totals.inputAttempts < totals.attempts || totals.outputAttempts < totals.attempts
    }

    /// 无值（上游没上报，显示「—」）与零值（上报了且为 0，显示「0」）分开：
    /// 前者最淡，后者用次要色，二者都不与有值的数字抢眼。
    private func numberCell(value: Int, reported: Int, attempts: Int) -> some View {
        let missing = attempts > 0 && reported == 0
        let isZero = !missing && value == 0
        let help: String
        if missing {
            help = "无值：上游未上报"
        } else if isZero {
            help = "已上报，值为 0"
        } else {
            help = "精确值：\(UsageFormat.exact(value))"
        }
        return StatsNumberCell(text: missing ? "—" : UsageFormat.compact(value),
                               help: help,
                               isZero: isZero)
    }

    private func cacheRateCell(_ totals: UsageTotals) -> some View {
        let rate = UsageCacheRate.value(for: totals)
        return StatsNumberCell(text: UsageFormat.cacheRateText(rate),
                               help: cacheRateHelp(totals),
                               isZero: rate == 0)
    }

    private func cacheRateHelp(_ totals: UsageTotals) -> String {
        if let reason = UsageCacheRate.unknownReason(for: totals) {
            return "\(reason)，缓存命中率无值（—）"
        }
        var text = "缓存命中率 = 已上报缓存 \(UsageFormat.exact(totals.cachedInput)) ÷ 上报了缓存的那些尝试的输入 \(UsageFormat.exact(totals.cacheReportedInput))"
        if UsageCacheRate.isPartial(for: totals) {
            let skipped = totals.input - totals.cacheReportedInput
            let coverage = UsageCacheRate.coverage(for: totals).map(UsageFormat.percentCompact) ?? "—"
            text += "\n另有 \(UsageFormat.exact(skipped)) 输入来自未上报缓存的尝试（覆盖 \(coverage)），不计入分母"
        }
        return text
    }

    // MARK: - 空 / 错误 / 加载

    private var emptyState: some View {
        UsagePageState(kind: .empty,
                       title: "当前区间暂无记录",
                       detail: "所选时间区间内没有用量记录。",
                       symbol: "chart.bar.xaxis")
    }

    private func errorState(_ message: String) -> some View {
        UsagePageState(kind: .error,
                       title: "统计不可用",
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
            Text("正在读取本机用量…")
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

// MARK: - Token 图表

/// 每日 / 每小时 Token 堆叠柱状图。
///
/// `chartInput` = 输入、`chartOutput` = 输出；图例在卡片标题行，悬停时在所悬停的柱旁浮出该时段的精确数值，
/// 点击柱子仍是把总览与明细收敛到该时段（再次点击或点空白处回到整段，提示在 tooltip 里）。
/// 悬停与选中都只改柱的透明度，图表数据与坐标轴不变。
struct UsageTokenChart: View {
    @ObservedObject var model: UsageViewModel
    let store: UsageStore

    @StateObject private var hover = ChartHoverState()

    private var isHourly: Bool { model.chartUnit == .hour }

    var body: some View {
        let points = model.chartPoints
        StatsChartCard(title: isHourly ? "每小时 Token" : "每日 Token",
                       legend: [ChartLegendEntry(label: "输入", color: AppDesign.chartInput),
                                ChartLegendEntry(label: "输出", color: AppDesign.chartOutput)],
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
                y: .value("输入", point.input),
                width: .ratio(0.62)
            )
            .foregroundStyle(by: .value("类型", "输入"))
            .cornerRadius(3)
            .opacity(barOpacity(point.date))

            BarMark(
                x: .value(xLabel, point.date, unit: unit),
                y: .value("输出", point.output),
                width: .ratio(0.62)
            )
            .foregroundStyle(by: .value("类型", "输出"))
            .cornerRadius(3)
            .opacity(barOpacity(point.date))
        }
        .chartForegroundStyleScale(["输入": AppDesign.chartInput, "输出": AppDesign.chartOutput])
        .chartLegend(.hidden)
        .statsChartAxes(isHourly: isHourly,
                        dates: isHourly ? model.chartHours : model.chartDates)
        // 固定 X 轴为当前区间，避免「近 7 天只有一天有数据」时被压成今日外观。
        .chartXScale(domain: model.range.from...model.range.to)
        .statsChartInteraction(points: points, unit: unit, hover: hover,
                               readout: readout(in: points)) { date in
            handleTap(date, points: points, unit: unit)
        }
    }

    /// 选中的柱最亮；悬停的柱次之；其余按是否存在选中 / 悬停压暗。
    private func barOpacity(_ date: Date) -> Double {
        if let active = model.activeBucket {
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
            model.clearSelection()
            return
        }
        let store = self.store
        model.toggleSelection(at: date, points: points, unit: unit) { from, to, grouping in
            try await store.snapshot(from: from, to: to, grouping: grouping)
        }
    }

    private func readout(in points: [UsageDay]) -> ChartReadout? {
        guard let date = hover.date,
              let point = points.first(where: { $0.date == date }) else { return nil }
        let heading = isHourly ? UsageFormat.bucketHour(point.date) : UsageFormat.day(point.date)
        return ChartReadout(heading: heading, values: [
            ChartReadoutValue(label: "总 Token", value: UsageFormat.exact(UsageTokens(input: point.input, output: point.output).total), color: AppDesign.brand),
            ChartReadoutValue(label: "输入", value: UsageFormat.exact(point.input), color: AppDesign.chartInput),
            ChartReadoutValue(label: "输出", value: UsageFormat.exact(point.output), color: AppDesign.chartOutput)
        ])
    }

    /// 操作提示只放在 tooltip 里，卡片内不常驻教学文字。
    private var hint: String {
        model.activeBucket == nil
            ? "点选柱形，将总览与明细收敛到该时段"
            : "再次点击所选柱或空白处，恢复整个区间"
    }
}
