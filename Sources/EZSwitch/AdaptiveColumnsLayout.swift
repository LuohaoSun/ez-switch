import SwiftUI

/// 自适应分列的纯几何，不依赖 SwiftUI 视图，便于直接单测。
///
/// 规则：
/// - 列数由可用宽度决定：每列不窄于 `minColumnWidth`，列间距 `spacing`，最多 `maxColumns` 列。
/// - 条目按给定顺序“从上到下、再从左到右”分入各列（报纸式分栏）：每列是连续的一段，
///   各列条目数最多相差 1。名称排序时每列都是一段连续的字母区间，扫读时先看列头即可定位。
/// - 每列独立向下堆叠，不做行对齐：展开某张卡片只推动同一列后面的卡片，其他列纹丝不动，
///   也不会因为展开/收起让卡片在列之间跳动。
struct AdaptiveColumnsPlan: Equatable {
    struct Metrics: Equatable {
        /// 当前宽度能容纳的列数（≥ 1）；条目少于列数时，实际使用的列数更少。
        var columnCount: Int
        var columnWidth: CGFloat
    }

    let metrics: Metrics
    /// 每个条目相对布局原点的位置与尺寸，顺序与输入一致。
    let frames: [CGRect]
    /// 实际有条目的列数（≤ `metrics.columnCount`）。
    let usedColumns: Int
    let size: CGSize

    /// 列数与列宽。宽度不足一列时仍给一列（宽度取可用宽度）；列宽取整数点，避免卡片边缘落在半像素上。
    static func metrics(availableWidth: CGFloat, minColumnWidth: CGFloat, spacing: CGFloat,
                        maxColumns: Int) -> Metrics {
        guard availableWidth.isFinite, availableWidth > 0 else {
            return Metrics(columnCount: 1, columnWidth: max(0, minColumnWidth))
        }
        let fitting = Int(((availableWidth + spacing) / (minColumnWidth + spacing)).rounded(.down))
        let count = min(max(1, fitting), max(1, maxColumns))
        let width = ((availableWidth - spacing * CGFloat(count - 1)) / CGFloat(count)).rounded(.down)
        return Metrics(columnCount: count, columnWidth: max(0, width))
    }

    /// 把 `itemCount` 个条目连续地分进至多 `columns` 列，各列数量最多相差 1，靠前的列多一个。
    static func columnSizes(itemCount: Int, columns: Int) -> [Int] {
        let used = min(max(columns, 1), itemCount)
        guard used > 0 else { return [] }
        let base = itemCount / used
        let extra = itemCount % used
        return (0..<used).map { base + ($0 < extra ? 1 : 0) }
    }

    init(itemHeights: [CGFloat], metrics: Metrics, spacing: CGFloat) {
        self.metrics = metrics
        let sizes = Self.columnSizes(itemCount: itemHeights.count, columns: metrics.columnCount)
        var frames: [CGRect] = []
        frames.reserveCapacity(itemHeights.count)
        var tallest: CGFloat = 0
        var index = 0
        for (column, count) in sizes.enumerated() {
            let x = CGFloat(column) * (metrics.columnWidth + spacing)
            var y: CGFloat = 0
            for _ in 0..<count {
                let height = max(0, itemHeights[index])
                frames.append(CGRect(x: x, y: y, width: metrics.columnWidth, height: height))
                y += height + spacing
                index += 1
            }
            tallest = max(tallest, y - spacing)
        }
        self.frames = frames
        self.usedColumns = sizes.count
        let usedWidth = sizes.isEmpty
            ? 0
            : CGFloat(sizes.count) * metrics.columnWidth + CGFloat(sizes.count - 1) * spacing
        self.size = CGSize(width: usedWidth, height: max(0, tallest))
    }
}

/// 供应商卡片使用的自适应分列容器：宽度够就自动排成 2 列、3 列……
///
/// 用自定义 `Layout` 而不是 `LazyVGrid`：网格会按行对齐，一张展开的卡片会把同一行里收起的卡片
/// 撑出大片空白；这里每列独立堆叠。布局读取的是 `ScrollView` 内容区的真实宽度，系统设置为
/// “始终显示滚动条”时也不会因为滚动条占宽而横向溢出。子视图身份不随列数变化，缩放窗口时
/// 卡片只是换位置，不会被销毁重建（展开状态、表格选中都不丢）。
struct AdaptiveColumnsLayout: Layout {
    var minColumnWidth: CGFloat = 260
    var spacing: CGFloat = 10
    var maxColumns: Int = 6

    /// 只缓存最近一次测量。子视图的内容或尺寸变化（含折叠动画）时由 Layout 清空。
    struct Cache {
        private var plan: AdaptiveColumnsPlan?
        private var gap: CGFloat = 0

        mutating func resolve(metrics: AdaptiveColumnsPlan.Metrics, spacing: CGFloat, count: Int,
                              heights: () -> [CGFloat]) -> AdaptiveColumnsPlan {
            if let plan, plan.metrics == metrics, plan.frames.count == count, gap == spacing { return plan }
            let fresh = AdaptiveColumnsPlan(itemHeights: heights(), metrics: metrics, spacing: spacing)
            gap = spacing
            plan = fresh
            return fresh
        }
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) { cache = Cache() }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        // 没有明确宽度（理想尺寸查询）时不测量子视图，只报告单列最小宽度。
        guard let width = proposal.width, width.isFinite else {
            return CGSize(width: minColumnWidth, height: 0)
        }
        let plan = plan(availableWidth: width, subviews: subviews, cache: &cache)
        return CGSize(width: width, height: plan.size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let plan = plan(availableWidth: bounds.width, subviews: subviews, cache: &cache)
        for (subview, frame) in zip(subviews, plan.frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading,
                          proposal: ProposedViewSize(width: frame.width, height: nil))
        }
    }

    private func plan(availableWidth: CGFloat, subviews: Subviews, cache: inout Cache) -> AdaptiveColumnsPlan {
        let metrics = AdaptiveColumnsPlan.metrics(availableWidth: availableWidth,
                                                  minColumnWidth: minColumnWidth,
                                                  spacing: spacing, maxColumns: maxColumns)
        return cache.resolve(metrics: metrics, spacing: spacing, count: subviews.count) {
            subviews.map {
                $0.sizeThatFits(ProposedViewSize(width: metrics.columnWidth, height: nil)).height
            }
        }
    }
}
