import AppKit
import SwiftUI
import Testing
@testable import EZSwitch

/// 供应商与路由页的左右分栏：右侧路由栏宽度固定，窗口缩放时只有左侧供应商栏变化。
@MainActor
@Suite("Workspace split geometry")
struct WorkspaceSplitGeometryTests {
    private typealias Metrics = WorkspaceSplitMetrics
    private typealias Split = WorkspaceSplitView<Color, Color>

    // MARK: 纯几何

    @Test func routePaneGetsItsDefaultWidthAndSuppliersTakeTheRest() {
        for total in [CGFloat(800), 1000, 1500, 2600] {
            let position = Metrics.initialDividerPosition(totalWidth: total, dividerThickness: 1)
            #expect(total - position - 1 == Metrics.defaultRouteWidth, "总宽 \(total) 时路由栏不是默认宽度")
        }
    }

    @Test func tightWidthsNeverPushEitherPaneBelowItsMinimum() {
        let minimumTotal = Metrics.minimumTotalWidth(dividerThickness: 1)
        #expect(minimumTotal == Metrics.minSupplierWidth + Metrics.minRouteWidth + 1)
        for total in stride(from: minimumTotal, through: 760, by: 5) {
            let position = Metrics.initialDividerPosition(totalWidth: total, dividerThickness: 1)
            let routes = total - position - 1
            #expect(position >= Metrics.minSupplierWidth, "总宽 \(total) 时供应商栏 \(position) 低于下限")
            #expect(routes >= Metrics.minRouteWidth, "总宽 \(total) 时路由栏 \(routes) 低于下限")
        }
    }

    @Test func routeWidthRangeContainsTheDefault() {
        #expect(Metrics.minRouteWidth <= Metrics.defaultRouteWidth)
        #expect(Metrics.defaultRouteWidth <= Metrics.maxRouteWidth)
    }

    /// 设置窗口最窄 1000pt、侧栏最宽 250pt 时，默认路由栏之后供应商栏仍不低于下限。
    @Test func smallestSettingsWindowStillFitsBothPanes() {
        let smallestDetail: CGFloat = 1000 - 250 - 1
        let position = Metrics.initialDividerPosition(totalWidth: smallestDetail, dividerThickness: 1)
        #expect(position >= Metrics.minSupplierWidth)
        #expect(smallestDetail - position - 1 == Metrics.defaultRouteWidth)
    }

    // MARK: 真实分栏视图

    private func makeSplit(width: CGFloat) -> (split: Split, window: NSWindow) {
        let split = WorkspaceSplitView(suppliers: Color.red, routes: Color.blue)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = split
        split.layoutSubtreeIfNeeded()
        return (split, window)
    }

    private func resize(_ window: NSWindow, to width: CGFloat) {
        window.setContentSize(NSSize(width: width, height: 600))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func widths(_ split: Split) -> (suppliers: CGFloat, routes: CGFloat) {
        (split.suppliers.frame.width, split.routes.frame.width)
    }

    @Test func routePaneKeepsItsWidthWhileTheWindowIsResized() {
        let (split, window) = makeSplit(width: 900)
        #expect(widths(split).routes == Metrics.defaultRouteWidth)

        // 750 是设置窗口最窄（1000pt，侧栏最宽 250pt）时的详情区宽度。
        for width in [CGFloat(1400), 750, 2000, 1000, 1120] {
            resize(window, to: width)
            let result = widths(split)
            #expect(result.routes == Metrics.defaultRouteWidth, "窗口 \(width) 时路由栏变成了 \(result.routes)")
            // 变化全部落在供应商栏：两栏加分隔线正好填满。
            #expect(result.suppliers + result.routes + split.splitView.dividerThickness == width)
        }
    }

    @Test func tooNarrowWindowKeepsSupplierMinimumAndLetsRoutesGiveWay() {
        // 比设置窗口允许的最窄宽度还窄时：供应商栏先守住下限，路由栏让出剩余宽度（不会出现负宽度或重叠）。
        let (split, window) = makeSplit(width: 1000)
        defer { window.orderOut(nil) }
        resize(window, to: 700)
        let result = widths(split)
        #expect(result.suppliers == Metrics.minSupplierWidth)
        #expect(result.routes < Metrics.defaultRouteWidth)
        #expect(result.routes >= Metrics.minRouteWidth - 1)
    }

    @Test func routePaneStartsAtDefaultWidthEvenWhenCreatedVeryWide() {
        // 回归：窗口一开始就很宽时，首次布局曾把多出的宽度按比例分给路由栏（撑到 560）。
        for width in [CGFloat(760), 1200, 1500, 2600] {
            let (split, window) = makeSplit(width: width)
            defer { window.orderOut(nil) }
            #expect(widths(split).routes == Metrics.defaultRouteWidth, "创建宽度 \(width) 时路由栏不是默认宽度")
        }
    }

    @Test func draggedDividerWidthSurvivesResizing() {
        let (split, window) = makeSplit(width: 1200)
        let thickness = split.splitView.dividerThickness
        // 用户把路由栏拖到 500pt。
        split.splitView.setPosition(1200 - 500 - thickness, ofDividerAt: 0)
        split.layoutSubtreeIfNeeded()
        #expect(widths(split).routes == 500)

        for width in [CGFloat(1600), 1000, 1300] {
            resize(window, to: width)
            #expect(widths(split).routes == 500, "窗口 \(width) 时拖动后的宽度没有保持")
        }
    }

    @Test func routePaneWidthStaysWithinItsRange() {
        let (split, window) = makeSplit(width: 1400)
        defer { window.orderOut(nil) }
        let thickness = split.splitView.dividerThickness
        // 往右拖到极限：路由栏不会低于下限。
        split.splitView.setPosition(1400, ofDividerAt: 0)
        split.layoutSubtreeIfNeeded()
        #expect(widths(split).routes >= Metrics.minRouteWidth)
        // 往左拖到极限：路由栏不会超过上限。
        split.splitView.setPosition(0, ofDividerAt: 0)
        split.layoutSubtreeIfNeeded()
        #expect(widths(split).routes <= Metrics.maxRouteWidth)
        #expect(widths(split).suppliers >= Metrics.minSupplierWidth - thickness)
    }
}
