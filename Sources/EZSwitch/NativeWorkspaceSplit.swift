import AppKit
import SwiftUI

/// 工作区左右两栏的宽度规则：右侧路由栏宽度固定（窗口缩放时不变），左侧供应商栏吸收所有宽度变化。
/// 与泛型的 `WorkspaceSplitView` 分开放置，几何规则可以直接单测。
enum WorkspaceSplitMetrics {
    /// 路由栏默认宽度，也是窗口缩放时它保持的宽度；用户拖动分隔线后保持拖动后的宽度。
    static let defaultRouteWidth: CGFloat = 420
    /// 路由栏可拖动范围。下限保证卡片头（路由 ID + 自动切换开关）完整，上限避免挤占供应商栏。
    static let minRouteWidth: CGFloat = 360
    static let maxRouteWidth: CGFloat = 560
    /// 供应商栏下限：再窄卡片头放不下名称与操作。设置窗口最小 1000pt 时详情区约 750pt，
    /// 默认 420pt 的路由栏之后仍有 320pt 以上，不会触到下限。
    static let minSupplierWidth: CGFloat = 280

    /// 分隔线能放置的最小总宽度：两栏都处于下限。
    static func minimumTotalWidth(dividerThickness: CGFloat) -> CGFloat {
        minSupplierWidth + minRouteWidth + dividerThickness
    }

    /// 初次布局时分隔线的位置（= 供应商栏宽度）：让路由栏取默认宽度，剩余全部给供应商栏；
    /// 总宽度紧张时两栏都不低于下限。
    static func initialDividerPosition(totalWidth: CGFloat, dividerThickness: CGFloat) -> CGFloat {
        let preferred = totalWidth - defaultRouteWidth - dividerThickness
        let upper = totalWidth - minRouteWidth - dividerThickness
        return min(max(preferred, minSupplierWidth), max(upper, minSupplierWidth))
    }
}

struct NativeWorkspaceSplit<Suppliers: View, Routes: View>: NSViewRepresentable {
    let suppliers: Suppliers
    let routes: Routes

    func makeNSView(context: Context) -> WorkspaceSplitView<Suppliers, Routes> {
        WorkspaceSplitView(suppliers: suppliers, routes: routes)
    }

    func updateNSView(_ view: WorkspaceSplitView<Suppliers, Routes>, context: Context) {
        view.suppliers.rootView = suppliers
        view.routes.rootView = routes
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: WorkspaceSplitView<Suppliers, Routes>, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 800, height: proposal.height ?? 640)
    }
}

/// 原生左右分栏。分隔线的初始位置必须在分栏自己完成首次布局之后再设置：
/// 此前外层容器布局时两栏还没有真实宽度，设置会被随后的约束求解覆盖，
/// 窗口一开始就很宽时路由栏就会被按比例撑宽。
final class WorkspaceNSSplitView: NSSplitView {
    private var placedDivider = false

    override func layout() {
        super.layout()
        guard !placedDivider,
              arrangedSubviews.count == 2,
              bounds.width >= WorkspaceSplitMetrics.minimumTotalWidth(dividerThickness: dividerThickness)
        else { return }
        // 只在首次有足够宽度时摆放一次：之后窗口缩放由持有优先级决定（路由栏保持宽度），
        // 用户拖动过的分隔线也不会被弹回默认位置。
        placedDivider = true
        setPosition(
            WorkspaceSplitMetrics.initialDividerPosition(totalWidth: bounds.width,
                                                         dividerThickness: dividerThickness),
            ofDividerAt: 0)
    }
}

final class WorkspaceSplitView<Suppliers: View, Routes: View>: NSView {
    typealias Metrics = WorkspaceSplitMetrics

    let suppliers: NSHostingView<Suppliers>
    let routes: NSHostingView<Routes>
    let splitView = WorkspaceNSSplitView()

    init(suppliers: Suppliers, routes: Routes) {
        self.suppliers = NSHostingView(rootView: suppliers)
        self.routes = NSHostingView(rootView: routes)
        super.init(frame: .zero)
        // Pane content must not push its fitting size back into the surrounding navigation split.
        self.suppliers.sizingOptions = []
        self.routes.sizingOptions = []
        self.suppliers.frame = NSRect(x: 0, y: 0, width: 380, height: 640)
        self.routes.frame = NSRect(x: 381, y: 0, width: Metrics.defaultRouteWidth, height: 640)
        self.suppliers.translatesAutoresizingMaskIntoConstraints = false
        self.routes.translatesAutoresizingMaskIntoConstraints = false
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.addArrangedSubview(self.suppliers)
        splitView.addArrangedSubview(self.routes)
        // 窗口缩放时优先改变持有优先级最低的一栏：供应商栏（250）吸收宽度变化，路由栏（450）保持原宽。
        // 两者都保持在 500（窗口保持尺寸优先级）以下，拖动分隔线时不会反过来拉动窗口。
        splitView.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        splitView.setHoldingPriority(NSLayoutConstraint.Priority(450), forSubviewAt: 1)
        splitView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(splitView)
        // 外层侧栏或标题栏可能与详情区域重叠，内部 split 按安全区约束。
        let safeArea = safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            splitView.leadingAnchor.constraint(equalTo: safeArea.leadingAnchor),
            splitView.trailingAnchor.constraint(equalTo: safeArea.trailingAnchor),
            splitView.topAnchor.constraint(equalTo: safeArea.topAnchor),
            splitView.bottomAnchor.constraint(equalTo: safeArea.bottomAnchor),
            // 供应商栏只有下限：上限由路由栏下限隐含，宽窗口里多出的空间全部归它。
            self.suppliers.widthAnchor.constraint(greaterThanOrEqualToConstant: Metrics.minSupplierWidth),
            self.routes.widthAnchor.constraint(greaterThanOrEqualToConstant: Metrics.minRouteWidth),
            self.routes.widthAnchor.constraint(lessThanOrEqualToConstant: Metrics.maxRouteWidth),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
