import AppKit
import SwiftUI
import Testing
@testable import EZSwitch

/// 供应商卡片的自适应分列：列数/列宽规则、报纸式分栏的几何，以及真实 `Layout` 的摆放结果。
@Suite("Adaptive columns layout")
struct AdaptiveColumnsLayoutTests {
    // MARK: 列数与列宽

    private func metrics(_ width: CGFloat, max maxColumns: Int = 6) -> AdaptiveColumnsPlan.Metrics {
        AdaptiveColumnsPlan.metrics(availableWidth: width, minColumnWidth: 260, spacing: 10,
                                    maxColumns: maxColumns)
    }

    @Test func columnCountGrowsWhenAnotherColumnFits() {
        #expect(metrics(0).columnCount == 1)
        #expect(metrics(200).columnCount == 1)    // 比一列的最小宽度还窄：仍给一列
        #expect(metrics(260).columnCount == 1)
        #expect(metrics(529).columnCount == 1)    // 差 1pt 放不下第二列
        #expect(metrics(530).columnCount == 2)    // 2 × 260 + 间距 10
        #expect(metrics(799).columnCount == 2)
        #expect(metrics(800).columnCount == 3)    // 3 × 260 + 2 × 10
        #expect(metrics(1070).columnCount == 4)
    }

    @Test func columnCountIsCappedByMaxColumns() {
        #expect(metrics(5000, max: 4).columnCount == 4)
        #expect(metrics(5000, max: 1).columnCount == 1)
        // 上限为 0 或负数时按 1 列处理，不会得到 0 列。
        #expect(metrics(5000, max: 0).columnCount == 1)
        #expect(metrics(5000, max: -3).columnCount == 1)
    }

    @Test func invalidWidthFallsBackToOneColumn() {
        for width in [CGFloat.nan, .infinity, -50, 0] {
            #expect(metrics(width).columnCount == 1)
        }
    }

    @Test func columnsNeverOverflowTheAvailableWidth() {
        for width in stride(from: CGFloat(260), through: 2400, by: 7) {
            let result = metrics(width)
            let count = CGFloat(result.columnCount)
            let total = result.columnWidth * count + 10 * (count - 1)
            #expect(total <= width, "宽度 \(width) 时总宽 \(total) 溢出")
            #expect(result.columnWidth >= 260, "宽度 \(width) 时列宽 \(result.columnWidth) 小于下限")
            #expect(result.columnWidth == result.columnWidth.rounded(.down), "列宽应为整数点")
            // 列宽取整只会损失不到 1pt/列，不会浪费一整列。
            #expect(width - total < count, "宽度 \(width) 时多余 \(width - total)pt")
        }
    }

    // MARK: 报纸式分栏

    @Test func itemsAreSplitIntoContiguousBalancedColumns() {
        #expect(AdaptiveColumnsPlan.columnSizes(itemCount: 7, columns: 3) == [3, 2, 2])
        #expect(AdaptiveColumnsPlan.columnSizes(itemCount: 9, columns: 3) == [3, 3, 3])
        #expect(AdaptiveColumnsPlan.columnSizes(itemCount: 20, columns: 4) == [5, 5, 5, 5])
        #expect(AdaptiveColumnsPlan.columnSizes(itemCount: 5, columns: 1) == [5])
        // 条目比列数少时只用前几列，不产生空列。
        #expect(AdaptiveColumnsPlan.columnSizes(itemCount: 2, columns: 4) == [1, 1])
        #expect(AdaptiveColumnsPlan.columnSizes(itemCount: 0, columns: 3).isEmpty)
    }

    @Test func framesFollowColumnMajorOrderWithIndependentStacking() {
        // 5 个条目 → 两列 [3, 2]；高度各不相同，每列独立向下堆叠。
        let plan = AdaptiveColumnsPlan(itemHeights: [30, 50, 20, 40, 60],
                                       metrics: .init(columnCount: 2, columnWidth: 100), spacing: 10)
        #expect(plan.usedColumns == 2)
        #expect(plan.frames == [
            CGRect(x: 0, y: 0, width: 100, height: 30),
            CGRect(x: 0, y: 40, width: 100, height: 50),
            CGRect(x: 0, y: 100, width: 100, height: 20),
            CGRect(x: 110, y: 0, width: 100, height: 40),
            CGRect(x: 110, y: 50, width: 100, height: 60),
        ])
        // 总高度取最高的一列：左列 30+10+50+10+20 = 120，右列 40+10+60 = 110。
        #expect(plan.size == CGSize(width: 210, height: 120))
    }

    @Test func expandingACardOnlyMovesCardsBelowItInTheSameColumn() {
        let columns = AdaptiveColumnsPlan.Metrics(columnCount: 3, columnWidth: 100)
        let collapsed = AdaptiveColumnsPlan(itemHeights: Array(repeating: 40, count: 6),
                                            metrics: columns, spacing: 10)
        var heights = Array(repeating: CGFloat(40), count: 6)
        heights[0] = 200   // 第 1 列第 1 张展开
        let expanded = AdaptiveColumnsPlan(itemHeights: heights, metrics: columns, spacing: 10)
        // 同列的第 2 张被推下去；其余所有卡片的位置完全不变，也没有换列。
        #expect(expanded.frames[1].minY == 210)
        #expect(expanded.frames[1].minX == collapsed.frames[1].minX)
        for index in 2...5 {
            #expect(expanded.frames[index] == collapsed.frames[index])
        }
    }

    @Test func emptyPlanHasNoSize() {
        let plan = AdaptiveColumnsPlan(itemHeights: [], metrics: .init(columnCount: 3, columnWidth: 100),
                                       spacing: 10)
        #expect(plan.frames.isEmpty)
        #expect(plan.usedColumns == 0)
        #expect(plan.size == .zero)
    }

    // MARK: 真实 Layout

    /// 每个子视图把自己在布局容器内的矩形通过 preference 报告出来。
    private struct FramesKey: PreferenceKey {
        static let defaultValue: [Int: CGRect] = [:]
        static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
            value.merge(nextValue()) { _, new in new }
        }
    }

    @MainActor
    private final class FramesBox { var frames: [Int: CGRect] = [:] }

    /// 在给定宽度下用真实的 `AdaptiveColumnsLayout` 摆放若干固定高度的子视图，读回 SwiftUI 的实际摆放结果。
    @MainActor
    private func place(heights: [CGFloat], width: CGFloat) async -> (frames: [CGRect], fittingHeight: CGFloat) {
        let box = FramesBox()
        let content = AdaptiveColumnsLayout(minColumnWidth: 100, spacing: 10, maxColumns: 6) {
            ForEach(Array(heights.enumerated()), id: \.offset) { index, height in
                Color.clear
                    .frame(height: height)
                    .background(GeometryReader { proxy in
                        Color.clear.preference(key: FramesKey.self,
                                               value: [index: proxy.frame(in: .named("columns"))])
                    })
            }
        }
        .coordinateSpace(name: "columns")
        .frame(width: width, alignment: .topLeading)
        .onPreferenceChange(FramesKey.self) { box.frames = $0 }

        let host = NSHostingView(rootView: content)
        let size = host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 20_000_000)
            if box.frames.count == heights.count { break }
        }
        window.orderOut(nil)
        return (heights.indices.map { box.frames[$0] ?? .null }, size.height)
    }

    @MainActor
    @Test func layoutPlacesChildrenColumnMajor() async {
        // 宽 340、每列至少 100、间距 10 → 3 列、列宽 106；7 个高 40 的子视图 → 列内数量 [3, 2, 2]。
        let result = await place(heights: Array(repeating: 40, count: 7), width: 340)
        let expected: [CGRect] = [
            CGRect(x: 0, y: 0, width: 106, height: 40), CGRect(x: 0, y: 50, width: 106, height: 40),
            CGRect(x: 0, y: 100, width: 106, height: 40),
            CGRect(x: 116, y: 0, width: 106, height: 40), CGRect(x: 116, y: 50, width: 106, height: 40),
            CGRect(x: 232, y: 0, width: 106, height: 40), CGRect(x: 232, y: 50, width: 106, height: 40),
        ]
        #expect(result.frames == expected)
        // 布局报告的高度是最高那一列：3 × 40 + 2 × 10。
        #expect(result.fittingHeight == 140)
    }

    @MainActor
    @Test func layoutMatchesThePurePlanForMixedHeights() async {
        let heights: [CGFloat] = [70, 40, 120, 40, 90, 40, 40, 150, 40]
        for width in [CGFloat(100), 230, 340, 560, 900] {
            let result = await place(heights: heights, width: width)
            let plan = AdaptiveColumnsPlan(
                itemHeights: heights,
                metrics: AdaptiveColumnsPlan.metrics(availableWidth: width, minColumnWidth: 100,
                                                     spacing: 10, maxColumns: 6),
                spacing: 10)
            #expect(result.frames == plan.frames, "宽度 \(width) 时摆放与纯几何不一致")
            #expect(result.fittingHeight == plan.size.height, "宽度 \(width) 时高度不一致")
        }
    }

    @MainActor
    @Test func widerContainerUsesMoreColumnsAndIsShorter() async {
        let heights = Array(repeating: CGFloat(40), count: 8)
        let narrow = await place(heights: heights, width: 100)
        let wide = await place(heights: heights, width: 450)
        let singleColumnHeight: CGFloat = 8 * 40 + 7 * 10
        #expect(narrow.fittingHeight == singleColumnHeight)   // 单列
        #expect(wide.fittingHeight < narrow.fittingHeight)
        #expect(Set(wide.frames.map(\.minX)).count == 4)    // 450 宽放得下 4 列
    }
}
