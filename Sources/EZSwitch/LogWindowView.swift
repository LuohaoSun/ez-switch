import SwiftUI
import AppKit

/// 活动页局部字型档位：列表、流向图和底部状态共用一套字号，避免各处散落字面量。
/// 图节点的两行文字固定 12/10pt，与 `ActivityRouteGraphGeometry.nodeHeight` 的几何约定一致。
enum ActivityTypeScale {
    /// 卡片内小节标题与状态行（12pt）。
    static let label = Font.system(size: 12)
    static let labelMedium = Font.system(size: 12, weight: .medium)
    /// 表格单元格、表头及辅助说明（11pt）。
    static let cell = Font.system(size: 11)
    /// 数字列（时间 / token / TTFT / 耗时 / TPS）：11pt 圆体数字，配合 `monospacedDigit()` 逐位等宽。
    /// 所有数字列同一字号，强弱只靠颜色区分；列宽按它实测（见 `ActivityColumns`）。
    static let number = Font.system(size: 11, design: .rounded)
    /// 状态胶囊文字（11pt medium）：与数字列、表头同一字号，胶囊高度才与行内其他元素协调。
    static let pill = Font.system(size: 11, weight: .medium)
    static let compactNumber = Font.system(.caption2, design: .rounded)
    /// 协议徽标（10pt）。
    static let badge = Font.system(size: 10)
    /// 流向图节点：固定两行高度，不改字号以免挤压固定 38pt 节点。
    static let nodeTitle = Font.system(size: 12)
    static let nodeTitleMedium = Font.system(size: 12, weight: .medium)
    static let nodeSubtitle = Font.system(size: 10)
    /// 展开箭头等微型符号。
    static let microSymbol = Font.system(size: 9, weight: .semibold)
}

/// 活动页（含菜单栏吞吐面板）配色：表面、描边与状态色全部取 `AppDesign` 令牌，这里不声明十六进制。
///
/// 状态语义与用量 / 性能页一致：
/// - `brand`：进行中、选中；
/// - `success`：生成中、成功；
/// - `warning`：等待首字、自动切换、慢请求、输出停顿；
/// - `danger`：最终失败；
/// - `neutral`：空闲、已取消、正常结束的文字。
/// 输入 / 输出序列用 `AppDesign.chartInput` / `chartOutput`。
enum ActivityTheme {
    /// 页面画布，卡片（`AppDesign.surface`）比它亮一档。
    static let canvas = AppDesign.canvas
    /// 卡片内嵌块：流向图底、表头、时间线轨道、详情面板。单层底色，不再加描边。
    static let well = AppDesign.inset
    /// 细分隔线与节点描边：与卡片描边同一令牌。
    static let hairline = AppDesign.cardBorder
    /// 悬停底色：与明细表行悬停（`HoverableTableRow`）同一令牌与透明度。
    static let hover = AppDesign.hover.opacity(0.55)

    static let brand = AppDesign.brand
    static let success = AppDesign.success
    static let warning = AppDesign.warning
    static let danger = AppDesign.danger
    static let neutral = Color.secondary

    /// 行 / 节点状态色：与 `ActivityTone` 一一对应。
    /// 输出停顿与自动切换、慢请求同属「需要留意但未失败」，统一取 `warning`，靠状态文字与图例区分。
    static func color(for tone: ActivityTone) -> Color {
        switch tone {
        case .neutral: return neutral
        case .ok: return success
        case .warn: return warning
        case .fail: return danger
        case .active: return brand
        case .stalled: return warning
        }
    }
}

/// 请求状态的强调档位：异常强调、成功降噪。
///
/// 表格、时间线、流向图共用这一套判定，所以「哪些请求值得看一眼」在三处一致：
/// - `quiet`：已正常结束（成功 / 取消）。纯次要色文字，没有胶囊、状态轨和状态点。
/// - `live`：进行中的正常阶段（等待响应 / 接收 / 生成）。语义色文字，不加胶囊。
/// - `alert`：失败、自动切换、输出停顿，或进行中却已等待过久（慢请求）。语义色胶囊 + 状态轨。
enum ActivityEmphasis {
    case quiet, live, alert
}

extension ActivityRowModel {
    var emphasis: ActivityEmphasis {
        if phase == .failed || phase == .fallenBack || isStalled { return .alert }
        if isActive { return ActivityFilter.slow.includes(self) ? .alert : .live }
        return didFallback ? .alert : .quiet
    }

    /// 表格 / 时间线显示的状态文字：正常结束的「✓ 」前缀只是成功噪音，去掉；
    /// 异常保留「! / ↩」等符号前缀，作为不依赖颜色的辅助线索。
    var displayStatusText: String {
        emphasis == .quiet ? statusText.replacingOccurrences(of: "✓ ", with: "") : statusText
    }

    /// 状态文字 / 状态点的颜色：正常结束降为次要色，其余沿用语义色。
    var statusForeground: Color {
        emphasis == .quiet ? Color.secondary : ActivityTheme.color(for: tone)
    }
}

extension ActivityFilter {
    /// 异常类筛选在有命中时着色（失败 `danger`，自动切换 / 慢请求 / 停顿 `warning`）；其余保持中性。
    var alertColor: Color? {
        switch self {
        case .failed: return ActivityTheme.danger
        case .fallback, .slow, .stalled: return ActivityTheme.warning
        case .all, .active: return nil
        }
    }
}

/// 状态行上的小胶囊：图标或圆点 + 文字，底色取语义色 11%。
private struct ActivityStatusChip: View {
    let text: String
    var symbol: String? = nil
    let color: Color

    var body: some View {
        HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol)
            } else {
                Circle().fill(color).frame(width: 5, height: 5)
            }
            Text(text)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(color.opacity(0.11), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

/// 快速筛选：选中为 `brand` 淡底，悬停只给一层极淡底色，不改变尺寸。
/// 异常类筛选有命中时，计数着语义色（一眼看出哪里出了问题）；计数为 0 的筛选整体淡一档。
private struct ActivityFilterChip: View {
    let filter: ActivityFilter
    let count: Int
    let isSelected: Bool
    let action: () -> Void

    @StateObject private var hover = HoverState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var countColor: Color {
        if let alert = filter.alertColor, count > 0 { return alert }
        if isSelected { return ActivityTheme.brand }
        return Color.secondary.opacity(count == 0 ? 0.5 : 0.85)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(filter.rawValue)
                Text(String(count)).monospacedDigit().foregroundStyle(countColor)
            }
            .font(ActivityTypeScale.labelMedium)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .foregroundStyle(isSelected ? ActivityTheme.brand : Color.secondary)
            .background(background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(filter.help)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { hover.isHovered = hovering }
        }
    }

    private var background: Color {
        if isSelected { return ActivityTheme.brand.opacity(0.12) }
        return hover.isHovered ? ActivityTheme.hover : Color.clear
    }
}

/// 活动页：顶部实时流向图（请求 → EZSwitch → 上游），下方简洁请求表。
/// 工具栏保留暂停 / 复制，搜索走 `.searchable`；点图节点只高亮，不改动列表内容。
struct LogWindowView: View {
    /// 最小宽度下为系统常驻滚动条留出空间，宽窗口继续使用原有页边距。
    private static let compactPadding: CGFloat = 12

    /// 请求表放得下全部列所需的最小页面宽度：列规格的最小内容宽 + 卡片内边距 + 页面左右外边距。
    /// 独立活动窗口用它做最小宽度；设置窗口（最小 1000、侧栏最宽 250）里的详情区恒大于它。
    static let minimumWidth: CGFloat = ActivityColumns.minContentWidth
        + ActivityColumns.cardInset * 2 + compactPadding * 2 + 16

    @StateObject private var model: ActivityViewModel
    @Environment(\.settingsPageActive) private var pageActive
    private let standalone: Bool

    init(standalone: Bool = true, snapshotProvider: @escaping () -> ActivitySnapshot = { CoreLive.mirroredActivity() }) {
        self.standalone = standalone
        _model = StateObject(wrappedValue: ActivityViewModel(snapshotProvider: snapshotProvider))
    }

    var body: some View {
        GeometryReader { geo in
            let hPad = geo.size.width < Self.minimumWidth + 2 * (AppDesign.Space.page - Self.compactPadding)
                ? Self.compactPadding : AppDesign.Space.page
            VStack(spacing: 0) {
                // 实时流向图固定在顶部：请求表单独滚动，图不会跟着滚出视野。
                graphSection(height: geo.size.height)
                    .padding(.horizontal, hPad)
                    .padding(.top, AppDesign.Space.page)
                    .padding(.bottom, UsageCardMetrics.sectionSpacing)

                requestTable
                    .padding(.horizontal, hPad)

                foot
                    .padding(.horizontal, hPad)
                    .padding(.vertical, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        // 冷灰画布铺满内容区（含工具栏下方），白色 / 石墨卡片在它上面立起。
        .background(ActivityTheme.canvas)
        // 活动页也作为独立小窗口显示，保留自己的标题；设置窗口内由 SettingsView 提供窗口标题。
        .navigationTitle(SettingsSection.activity.title)
        .searchable(text: $model.query, prompt: "搜索路由、供应商、模型或 #ID")
        .background { if standalone { WindowActivator().frame(width: 0, height: 0) } }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    model.togglePause()
                } label: {
                    Label(model.paused ? "继续" : "暂停", systemImage: model.paused ? "play" : "pause")
                }
                Button {
                    copyText(model.copyText())
                } label: {
                    Label("复制列表", systemImage: "doc.on.doc")
                }
                .disabled(model.visibleRows.isEmpty)
            }
        }
        .onAppear { if pageActive { model.start() } }
        .onChange(of: pageActive) { active in
            if active { model.start() } else { model.stop() }
        }
        .onDisappear { model.stop() }
    }

    /// 限制流向图占用的高度，较矮的窗口仍能查看请求表。
    private func graphSection(height: CGFloat) -> some View {
        let available = max(90, height - 275)
        return VStack(alignment: .leading, spacing: 0) {
            statusLine
                .padding(.horizontal, ActivityColumns.cardInset)
            if model.chartExpanded && model.visualization == .timeline {
                ActivityTimeline(model: model, height: max(52, min(available - 66, height * 0.305)))
                    .padding(.top, 12)
            } else if model.chartExpanded {
                let graphHeight = ActivityRouteGraph.height(forNodeCount: model.graphRows.count)
                Spacer().frame(height: 8)
                if graphHeight > available {
                    ScrollView { routeGraph }.frame(height: available)
                } else {
                    routeGraph
                }
                if let overflow = model.graphOverflowText {
                    Text(overflow)
                        .font(ActivityTypeScale.cell)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, ActivityColumns.cardInset)
                        .padding(.top, 6)
                }
            }
        }
        .padding(.vertical, ActivityColumns.cardInset)
        .modifier(CardSurfaceModifier(clipsContent: true))
    }

    /// 流向图放在一块嵌入底上：节点是浅色 / 石墨卡片，连线在底色上更清楚。底色不改变图的几何高度。
    private var routeGraph: some View {
        ActivityRouteGraph(
            rows: model.graphRows,
            activeCount: model.filteredRequests.filter(\.isActive).count,
            selection: model.selection,
            colorFor: { model.color(for: $0) },
            isRequestRelated: { model.isRequestRelated($0) },
            isUpstreamRelated: { model.isUpstreamRelated($0) },
            onToggleRequest: { model.toggle(request: $0) },
            onToggleUpstream: { model.toggle(upstream: $0) },
            onClear: { model.clearSelection() }
        )
        .background(ActivityTheme.well,
                    in: RoundedRectangle(cornerRadius: AppDesign.Radius.inset, style: .continuous))
        .padding(.horizontal, ActivityColumns.cardInset)
    }

    /// 图表状态行：视图切换 + 进行中概况在左，时间范围与折叠在右，放得下就同一行；
    /// 窄了回落成两行：控件一行，概况一行。
    /// 概况里只有「进行中 / 已暂停」是胶囊；等待首字与生成中是正常阶段，只用一行次要色文字，
    /// 只有出现输出停顿才升级成 `warning` 胶囊——异常强调，正常降噪。
    private var statusLine: some View {
        let active = model.activeRows
        let stalled = active.filter(\.isStalled).count
        let generating = active.filter { $0.firstOutputMS != nil && !$0.isStalled }.count
        let waiting = active.count - stalled - generating
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                visualizationPicker
                statusSummary(activeCount: active.count, waiting: waiting, generating: generating, stalled: stalled)
                Spacer(minLength: 0)
                timeControls
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    visualizationPicker
                    Spacer(minLength: 0)
                    timeControls
                }
                statusSummary(activeCount: active.count, waiting: waiting, generating: generating, stalled: stalled)
            }
        }
        .font(ActivityTypeScale.pill).monospacedDigit().lineLimit(1)
    }

    private var visualizationPicker: some View {
        Picker("图表", selection: $model.visualization) {
            ForEach(ActivityVisualization.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.labelsHidden().pickerStyle(.segmented).controlSize(.small).fixedSize()
    }

    private func statusSummary(activeCount: Int, waiting: Int, generating: Int, stalled: Int) -> some View {
        HStack(spacing: 8) {
            ActivityStatusChip(text: model.paused ? "已暂停" : "进行中 \(activeCount)",
                               symbol: statusSymbol, color: statusColor)
            if activeCount > 0 {
                Text("等待首字 \(waiting) · 生成中 \(generating)")
                    .font(ActivityTypeScale.cell)
                    .foregroundStyle(.secondary)
                if stalled > 0 { ActivityStatusChip(text: "停顿 \(stalled)", color: ActivityTheme.warning) }
            }
        }
        .fixedSize()
    }

    /// 时间范围（仅时间线）与图表折叠按钮。
    private var timeControls: some View {
        HStack(spacing: 8) {
            if model.visualization == .timeline && model.chartExpanded {
                Picker("时间范围", selection: $model.timeWindow) {
                    ForEach(ActivityWindow.allCases, id: \.self) { Text("近 \($0.title)").tag($0) }
                }.labelsHidden().controlSize(.small).fixedSize()
            }
            Button {
                model.chartExpanded.toggle()
            } label: {
                Image(systemName: model.chartExpanded ? "chevron.up" : "chevron.down")
                    .font(ActivityTypeScale.microSymbol)
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(ActivityTheme.well, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(model.chartExpanded ? "收起图表" : "展开图表")
            .accessibilityLabel(model.chartExpanded ? "收起图表" : "展开图表")
        }
        .fixedSize()
    }

    private var statusSymbol: String {
        if model.paused { return "pause.circle" }
        return model.activeCount > 0 ? "dot.radiowaves.left.and.right" : "checkmark.circle"
    }

    /// 暂停为 `warning`，有在途请求为 `brand`，空闲为中性色：空闲时不再用强调色抢眼。
    private var statusColor: Color {
        if model.paused { return ActivityTheme.warning }
        return model.activeCount > 0 ? ActivityTheme.brand : ActivityTheme.neutral
    }

    private var listHeader: some View {
        let requests = model.searchedRequests
        return HStack(spacing: 4) {
            ForEach(ActivityFilter.allCases, id: \.self) { filter in
                ActivityFilterChip(filter: filter,
                                   count: requests.filter(filter.includes).count,
                                   isSelected: model.filter == filter) { model.filter = filter }
            }
            if let highlight = model.highlightLabel {
                Text(highlight)
                    .font(ActivityTypeScale.cell)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.leading, 4)
            }
            Spacer(minLength: 0)
            if model.selection != nil {
                Button("取消高亮") { model.clearSelection() }
                    .buttonStyle(.plain)
                    .font(ActivityTypeScale.label)
                    .foregroundStyle(ActivityTheme.brand)
            }
        }
    }

    /// 请求卡：标题固定，表头钉在滚动区顶部。
    /// 表头必须和数据行待在同一个 `ScrollView` 里：滚动条会吃掉内容宽度，
    /// 表头若留在外面就会比行宽，弹性文本列一压缩，它右边的列集体左移。
    private var requestTable: some View {
        VStack(spacing: 0) {
            listHeader
                .padding(.horizontal, ActivityColumns.cardInset)
                .padding(.top, 8)
                .padding(.bottom, 6)

            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        if model.visibleRows.isEmpty {
                            emptyState
                        } else {
                            ForEach(model.visibleRows) { row in
                                ActivityRequestRow(row: row,
                                                   accent: model.color(for: row.groupID),
                                                   isHighlighted: model.isRowHighlighted(row),
                                                   isExpanded: model.isExpanded(row.id),
                                                   onToggleExpand: { model.toggleExpanded(row.id) })
                                Divider().opacity(0.6)
                            }
                        }
                    } header: {
                        VStack(spacing: 0) {
                            ActivityListHeader()
                            Divider()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: model.selection) { choice in
                if case .request(let id) = choice, let match = model.visibleRows.first(where: { $0.groupID == id }) {
                    proxy.scrollTo(match.id, anchor: .center)
                }
            }
            }
        }
        // 与流向图、统计页共用同一卡片表面；表头与行需要收进圆角，所以这里开启内容裁剪。
        .modifier(CardSurfaceModifier(cornerRadius: AppDesign.Radius.card, clipsContent: true))
    }

    /// 空态只留一行：符号 + 一句话，不再附说明。
    private var emptyState: some View {
        AppInlineEmptyState(title: isSearching ? "没有匹配的请求" : "暂无请求记录",
                            symbol: isSearching ? "magnifyingglass" : "tray")
            .frame(minHeight: 59)
            .padding(.horizontal, 20)
    }

    private var isSearching: Bool {
        model.filter != .all || !model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 页脚只陈述保留容量与超限情况（数据），不再常驻刷新频率或操作提示；没有内容时整行不出现。
    @ViewBuilder
    private var foot: some View {
        let text = footText
        if !text.isEmpty {
            Text(text)
                .font(ActivityTypeScale.cell)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var footText: String {
        var parts: [String] = []
        if model.capacity > 0 { parts.append("保留最近 \(model.capacity) 个请求") }
        if model.evictedCount > 0 { parts.append("已超出保留上限 \(model.evictedCount) 个请求") }
        return parts.joined(separator: "　·　")
    }
}
