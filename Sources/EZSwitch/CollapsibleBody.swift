import SwiftUI

/// 折叠卡片几何：展开高度使用原生表格的固定行几何。
/// 两栏卡片共用同一套外圈内缩、标题栏高度、分隔线留白与行高，左右首行才能对齐。
/// 供应商 = 分隔线及其留白 + 原生表格真实行区净高（`tightContentHeight`）；
/// 路由 = 分隔线及留白 + 候选表高度（`routeListHeight`）+ 底部留白。
enum CollapsibleMetrics {
    static let separator: CGFloat = 1

    /// 卡片内容相对卡片边缘的左右 / 顶部内缩：供应商卡与路由卡一致。
    static let cardInsetX: CGFloat = 12
    static let cardInsetTop: CGFloat = 10
    /// 标题栏最小高度：供应商标题（品牌图标 + 两行文字）与路由标题（路由 ID + 开关）取同一高度。
    static let headerMinHeight: CGFloat = 32
    /// 标题文字相对卡片内容左缘的缩进 = 箭头列宽 10 + 间距 9（见 `CollapsibleCardHeader`）。
    static let headerTitleInset: CGFloat = 19
    /// 面板首行（标题 + 数量，供应商栏还有搜索）的固定行高：两栏第一张卡片因此同高起笔。
    static let panelHeaderHeight: CGFloat = 28
    /// 行高：供应商模型行与路由候选行共用。
    static let rowHeight: CGFloat = 30

    static let supplierSeparatorTop: CGFloat = 6
    static let supplierListTop: CGFloat = 6
    /// 分隔线与列表底色相对卡片内容左右缘的缩进：与 `.inset` 表格原生选中的内缩一致，路由侧沿用。
    static let supplierSelectionInset: CGFloat = 10
    static let listInsetX: CGFloat = CollapsibleMetrics.supplierSelectionInset
    /// 空壳供应商（尚无模型行）的提示高度：caption 两行 + 上下内边距。
    static let emptySupplierHintHeight: CGFloat = 48

    static let routeSeparatorTop: CGFloat = 6
    static let routeListTop: CGFloat = 6
    /// 候选表自带末尾落点区，底部不再额外留白。
    static let routeListBottom: CGFloat = 0
    /// 非空路由末行下方的无形落点区（表格 frame 内，不画占位）：拖动时可投放到末尾。
    static let routeDropTail: CGFloat = 10
    /// 与 `NativeRouteCandidateList.defaultRowHeight` 一致（工作区未覆盖行高）。
    static let routeRowHeight: CGFloat = CollapsibleMetrics.rowHeight

    static let routeSummaryTop: CGFloat = 2
    static let routeSummaryLine: CGFloat = 18
    static let routeSummaryBottom: CGFloat = 10

    /// 没有内容时不显示分隔线。
    static func supplierBodyHeight(tableHeight: CGFloat) -> CGFloat {
        guard tableHeight > 0 else { return 0 }
        return separator + supplierSeparatorTop + supplierListTop + tableHeight
    }

    /// 候选表自身高度：空路由是一行占位提示；非空路由没有占位行，只在末行下方留一段无形落点区。
    static func routeListHeight(candidateCount: Int,
                                rowHeight: CGFloat = CollapsibleMetrics.routeRowHeight) -> CGFloat {
        guard candidateCount > 0 else { return rowHeight }
        return CGFloat(candidateCount) * rowHeight + routeDropTail
    }

    static func routeBodyHeight(candidateCount: Int, rowHeight: CGFloat = CollapsibleMetrics.routeRowHeight) -> CGFloat {
        separator + routeSeparatorTop + routeListTop
            + routeListHeight(candidateCount: candidateCount, rowHeight: rowHeight) + routeListBottom
    }

    static var routeSummaryHeight: CGFloat { routeSummaryTop + routeSummaryLine + routeSummaryBottom }
}

/// 每张卡片独立控制建表和校准高度，避免一张表格的高度回调重建整个工作区。
private final class SupplierMountState: ObservableObject {
    @Published var mounted = false
    @Published var measured: (rows: Int, rowHeight: CGFloat, height: CGFloat)?
}

struct DeferredSupplierBody<Table: View>: View {
    let expanded: Bool
    let rows: Int
    let rowHeight: CGFloat
    let table: (@escaping (CGFloat) -> Void) -> Table
    @Environment(\.settingsPageActive) private var pageActive
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var state = SupplierMountState()

    private var height: CGFloat {
        if rows == 0 { return CollapsibleMetrics.emptySupplierHintHeight }
        if let m = state.measured, m.rows == rows, m.rowHeight == rowHeight { return m.height }
        // NSTableView 禁用自动行高，行距为零。提前留出行区净高，避免首帧所有卡片挤在顶部。
        return CGFloat(rows) * rowHeight
    }

    var body: some View {
        let eligible = pageActive && expanded && rows > 0
        CollapsibleBody(isExpanded: expanded,
                        expandedHeight: CollapsibleMetrics.supplierBodyHeight(tableHeight: height)) {
            Divider()
                .padding(.horizontal, CollapsibleMetrics.supplierSelectionInset)
                .padding(.top, CollapsibleMetrics.supplierSeparatorTop)
            if rows == 0 {
                Text("从右上角菜单获取或添加模型。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, CollapsibleMetrics.supplierSelectionInset)
                    .padding(.vertical, 8)
            } else if state.mounted || (eligible && voiceOver) {
                table { measured in
                    if measured > 0 && measured != height { state.measured = (rows, rowHeight, measured) }
                }
                .padding(.top, CollapsibleMetrics.supplierListTop)
            }
        } collapsed: {
            EmptyView()
        }
        .onGeometryChange(for: Bool.self) { geometry in
            guard eligible else { return false }
            if #available(macOS 14, *), let viewport = geometry.bounds(of: .scrollView) {
                // 提前一张短卡片建表；滚出后保留原生拖放源和正在编辑的字段。
                return viewport.height > 0 && viewport.insetBy(dx: 0, dy: -100)
                    .intersects(CGRect(origin: .zero, size: geometry.size))
            }
            return true
        } action: { visible in
            if visible && !state.mounted { state.mounted = true }
        }
        .task(id: expanded) {
            guard !expanded, state.mounted else { return }
            if !reduceMotion { try? await Task.sleep(nanoseconds: 220_000_000) }
            if !Task.isCancelled { state.mounted = false }
        }
    }
}

/// 展开/收起容器：两段内容始终挂载，内层固定自然高度，
/// 外层只插值裁剪高度；命中与 AX 按目标 `isExpanded` 切换，不跟随中间帧。
struct CollapsibleBody<Expanded: View, Collapsed: View>: View {
    let isExpanded: Bool
    /// 展开态净高，来自原生表格真实净高 / 行几何。
    let expandedHeight: CGFloat
    /// 收起态净高（摘要占位）；无摘要时为 0。
    var collapsedHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewBuilder let expanded: () -> Expanded
    @ViewBuilder let collapsed: () -> Collapsed

    var body: some View {
        CollapsibleBodyLayout(progress: isExpanded ? 1 : 0,
                              isExpanded: isExpanded,
                              expandedHeight: expandedHeight,
                              collapsedHeight: collapsedHeight,
                              expanded: expanded(),
                              collapsed: collapsed())
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isExpanded)
    }
}

/// `progress` 0(收起)↔1(展开) 由 SwiftUI 插值；每段先按自然高度定尺寸，再套插值高度的裁剪框。
private struct CollapsibleBodyLayout<Expanded: View, Collapsed: View>: View, Animatable {
    var progress: CGFloat
    let isExpanded: Bool
    let expandedHeight: CGFloat
    let collapsedHeight: CGFloat
    let expanded: Expanded
    let collapsed: Collapsed

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            // 闭包可能是多子节点的 TupleView（如 Divider + 表格），必须显式纵排后再定高。
            VStack(spacing: 0) { expanded }
                .frame(height: expandedHeight, alignment: .top)
                .frame(height: expandedHeight * progress, alignment: .top)
                .clipped()
                .allowsHitTesting(isExpanded)
                .accessibilityHidden(!isExpanded)
            VStack(spacing: 0) { collapsed }
                .frame(height: collapsedHeight, alignment: .top)
                .frame(height: collapsedHeight * (1 - progress), alignment: .top)
                .clipped()
                .opacity(Double(1 - progress))
                .allowsHitTesting(!isExpanded)
                .accessibilityHidden(isExpanded)
        }
    }
}
