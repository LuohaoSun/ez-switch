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

    init(snapshotProvider: @escaping () -> ActivitySnapshot = { ActivityStore.shared.snapshot() }) {
        _model = StateObject(wrappedValue: ActivityViewModel(snapshotProvider: snapshotProvider))
    }

    var body: some View {
        GeometryReader { geo in
            let hPad: CGFloat = geo.size.width < Self.minimumWidth + 16 ? Self.compactPadding : 20
            VStack(spacing: 0) {
                // 实时流向图固定在顶部：请求表单独滚动，图不会跟着滚出视野。
                graphSection(height: geo.size.height)
                    .padding(.horizontal, hPad)
                    .padding(.top, 12)
                    .padding(.bottom, 10)

                requestTable
                    .padding(.horizontal, hPad)

                foot
                    .padding(.horizontal, hPad)
                    .padding(.vertical, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        // 活动页也作为独立小窗口显示，保留自己的标题；设置窗口内由 SettingsView 提供窗口标题。
        .navigationTitle("活动")
        .searchable(text: $model.query, prompt: "搜索路由、上游模型或 #ID")
        .background(WindowActivator().frame(width: 0, height: 0))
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
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }

    /// 限制流向图占用的高度，较矮的窗口仍能查看请求表。
    private func graphSection(height: CGFloat) -> some View {
        let graphHeight = ActivityRouteGraph.height(forNodeCount: model.graphRows.count)
        let available = max(90, height - 275)
        return VStack(alignment: .leading, spacing: 0) {
            statusLine
            if model.chartExpanded && model.visualization == .timeline {
                ActivityTimeline(model: model, height: max(52, min(available - 66, height * 0.305)))
                    .padding(.top, 12)
            } else if model.chartExpanded {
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
                        .padding(.top, 6)
                }
            }
        }
        .cardSurface(padding: AppDesign.Space.card)
    }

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
    }

    private var statusLine: some View {
        let active = model.activeRows
        let stalled = active.filter(\.isStalled).count
        let generating = active.filter { $0.firstOutputMS != nil && !$0.isStalled }.count
        return HStack(spacing: 10) {
            Picker("图表", selection: $model.visualization) {
                ForEach(ActivityVisualization.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 139)
            Label(model.paused ? "已暂停" : "进行中 \(active.count)", systemImage: statusSymbol)
                .foregroundStyle(model.paused ? ActivityPalette.warn : ActivityPalette.active)
            if !active.isEmpty {
                Text("等待首字 \(active.count - stalled - generating)").foregroundStyle(ActivityPalette.warn)
                Text("生成中 \(generating)").foregroundStyle(ActivityPalette.ok)
                if stalled > 0 { Text("停顿 \(stalled)").foregroundStyle(.purple) }
            }
            Spacer(minLength: 0)
            if model.visualization == .timeline && model.chartExpanded {
                Picker("时间范围", selection: $model.timeWindow) {
                    ForEach(ActivityWindow.allCases, id: \.self) { Text("近 \($0.title)").tag($0) }
                }.labelsHidden().controlSize(.small).fixedSize()
            }
            Button {
                model.chartExpanded.toggle()
            } label: {
                Image(systemName: model.chartExpanded ? "chevron.up" : "chevron.down")
            }
            .buttonStyle(.plain)
            .help(model.chartExpanded ? "收起图表" : "展开图表")
        }
        .font(ActivityTypeScale.labelMedium).monospacedDigit().lineLimit(1)
    }

    private var statusSymbol: String {
        if model.paused { return "pause.circle" }
        return model.activeCount > 0 ? "dot.radiowaves.left.and.right" : "checkmark.circle"
    }

    private var listHeader: some View {
        let requests = model.searchedRequests
        return HStack(spacing: 5) {
            ForEach(ActivityFilter.allCases, id: \.self) { filter in
                Button { model.filter = filter } label: {
                    HStack(spacing: 5) {
                        Text(filter.rawValue)
                        Text(String(requests.filter(filter.includes).count)).monospacedDigit()
                            .foregroundStyle(model.filter == filter ? AppDesign.brand : Color.secondary)
                    }
                    .font(ActivityTypeScale.labelMedium)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .foregroundStyle(model.filter == filter ? AppDesign.brand : Color.primary)
                    .background(model.filter == filter ? AppDesign.brand.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).help(filter.help)
                .accessibilityAddTraits(model.filter == filter ? .isSelected : [])
            }
            if let highlight = model.highlightLabel {
                Text(highlight)
                    .font(ActivityTypeScale.cell)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if model.selection != nil {
                Button("取消高亮") { model.clearSelection() }
                    .buttonStyle(.plain)
                    .font(ActivityTypeScale.label)
                    .foregroundStyle(AppDesign.brand)
            }
        }
    }

    /// 请求卡：标题固定，表头钉在滚动区顶部。
    /// 表头必须和数据行待在同一个 `ScrollView` 里：滚动条会吃掉内容宽度，
    /// 表头若留在外面就会比行宽，弹性文本列一压缩，它右边的列集体左移。
    private var requestTable: some View {
        VStack(spacing: 0) {
            listHeader
                .padding(.horizontal, 12)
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
                                Divider().opacity(0.65)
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

    private var emptyState: some View {
        VStack(spacing: 6) {
            Text(isSearching ? "没有匹配的请求" : "暂无请求记录")
                .font(ActivityTypeScale.label)
                .foregroundStyle(.secondary)
            Text(isSearching ? "尝试更换搜索词或筛选条件。" : "服务启动和转发请求会显示在这里。")
                .font(ActivityTypeScale.cell)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(20)
    }

    private var isSearching: Bool {
        model.filter != .all || !model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var foot: some View {
        Text(footText)
            .font(ActivityTypeScale.cell)
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footText: String {
        var parts: [String] = []
        parts.append(model.paused ? "显示已暂停 · 恢复后继续更新" : "每秒刷新 · 点击条目查看详情")
        if model.capacity > 0 { parts.append("保留最近 \(model.capacity) 个请求") }
        if model.evictedCount > 0 { parts.append("已超出保留上限 \(model.evictedCount) 个请求") }
        return parts.joined(separator: "　·　")
    }
}
