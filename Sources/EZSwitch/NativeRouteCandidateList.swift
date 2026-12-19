import AppKit
import SwiftUI

/// 路由候选列表中的一行：稳定 ID（远端 UUID）+ 展示标签。
/// 列表项顺序与 `FakeModel.orderedRemoteIDs` 一一对应，因此原生表格提出的行下标可直接映射回配置顺序。
struct RouteCandidateItem: Identifiable, Equatable {
    let id: UUID
    let label: String
    /// 拆开展示用：模型名 / 供应商名 / 品牌图标 key。缺省（空串 / nil）时整行只显示 `label`，
    /// 因此只有 `id` + `label` 的既有调用方不受影响。
    var model: String = ""
    var provider: String = ""
    var brandKey: String? = nil
    var iconSource: ProviderSiteIcon?
}

// MARK: - 原生行共用的语义色与色块

/// 原生行（候选表 / 供应商模型表）共用：语义色全部取自 `AppDesign`，与 SwiftUI 卡片是同一套
/// 钴蓝与状态色。动态色在需要时按视图当前外观解析，切换浅 / 深色不会残留旧值。
@MainActor
enum NativeRowPalette {
    static func resolve(_ color: Color, in view: NSView) -> NSColor {
        var resolved = NSColor(color)
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = NSColor(color).usingColorSpace(.sRGB) ?? resolved
        }
        return resolved
    }
}

/// 圆角色块：背景 / 描边是 `AppDesign` 语义色，随外观切换重新解析；不参与命中测试，
/// 点击与拖动照常落到表格本身。
final class NativeTintView: NSView {
    var fill: Color? { didSet { needsDisplay = true } }
    var stroke: Color? { didSet { needsDisplay = true } }
    var cornerRadius: CGFloat = AppDesign.Radius.row { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = cornerRadius
        layer.cornerCurve = .continuous
        layer.backgroundColor = fill.map { NativeRowPalette.resolve($0, in: self).cgColor }
        if let stroke {
            layer.borderWidth = 1
            layer.borderColor = NativeRowPalette.resolve(stroke, in: self).cgColor
        } else {
            layer.borderWidth = 0
            layer.borderColor = nil
        }
    }
}

/// 用原生 `NSTableView` 承载单条路由候选：行几何、拖动发起与插入落点（固定 `.above`）都归表格；
/// 行内容是最简 AppKit cell（删除按钮仅悬停/键盘焦点时显现、吞掉自身点击；右键菜单提供同一操作），
/// 表格不自滚动，高度由外层 SwiftUI 滚动视图决定。
///
/// 末尾落点：空路由只有一行虚线占位提示；非空路由平时没有占位行，只在末行下方留一段无形落点区
/// （`CollapsibleMetrics.routeDropTail`，位于表格 frame 内），拖动悬停在末行下半部或该区域时都表示追加到末尾。
struct NativeRouteCandidateList: NSViewRepresentable {
    /// 默认行高：优先级徽标 + 品牌图标 + 模型名一行排开，上下各留 1pt 给悬停底色的行间缝；
    /// 与供应商模型行同高，左右两栏的首行才能对齐。
    static let defaultRowHeight: CGFloat = CollapsibleMetrics.rowHeight

    let items: [RouteCandidateItem]
    let activeRemoteID: UUID?
    let store: ConfigStore
    let fakeID: UUID
    /// 收起时内容不可交互：不参与键盘焦点循环，也不暴露辅助功能元素
    /// （SwiftUI 的裁剪与 `allowsHitTesting` 只作用于 SwiftUI 层，挡不住 Tab 焦点）。
    var isInteractive: Bool = true
    var rowHeight: CGFloat = NativeRouteCandidateList.defaultRowHeight

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> CandidateTableContainer {
        let container = CandidateTableContainer(rowHeight: rowHeight)
        wire(container.tableView, coordinator: context.coordinator)
        context.coordinator.apply(items: items, active: activeRemoteID)
        // 空路由时 apply 不会 reload；这里确保占位提示行从首次显示起就存在。
        container.tableView.reloadData()
        context.coordinator.setInteractive(isInteractive)
        return container
    }

    /// 表格接线（数据源/委托/点击 action/拖放类型/生命周期回调）；makeNSView 与测试共用。
    @MainActor
    func wire(_ tableView: CandidateTableView, coordinator: Coordinator) {
        tableView.delegate = coordinator
        tableView.dataSource = coordinator
        tableView.target = coordinator
        tableView.action = #selector(Coordinator.tableClicked(_:))
        tableView.registerForDraggedTypes([ModelDragPayload.nativePasteboardType])
        // 本进程内拖动是移动；跨进程（外部来源）只按副本处理，避免破坏性语义。
        tableView.setDraggingSourceOperationMask(.move, forLocal: true)
        tableView.setDraggingSourceOperationMask(.copy, forLocal: false)
        tableView.onDraggingStateChange = { [weak coordinator] active in
            coordinator?.draggingActiveChanged(active)
        }
        // 新一次按下清掉上一次拖动遗留的点击抑制；若本次按下随即开始拖动，willBegin 会再抑制。
        tableView.onMouseDown = { [weak coordinator] in coordinator?.newMouseDown() }
        // 原生右键菜单：为非鼠标操作提供“从路由移除”入口（不改动“当前”选中）。
        tableView.contextMenuProvider = { [weak coordinator] row in coordinator?.contextMenu(row: row) }
        coordinator.attach(tableView)
    }

    func updateNSView(_ container: CandidateTableContainer, context: Context) {
        context.coordinator.parent = self
        if container.tableView.rowHeight != rowHeight {
            container.tableView.rowHeight = rowHeight
        }
        context.coordinator.apply(items: items, active: activeRemoteID)
        context.coordinator.setInteractive(isInteractive)
    }

    /// 高度：非空 = 行数 × 行高 + 末尾无形落点区；空路由 = 一行占位提示。与 `CollapsibleMetrics.routeBodyHeight` 同源。
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CandidateTableContainer, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 320,
               height: CollapsibleMetrics.routeListHeight(candidateCount: items.count, rowHeight: rowHeight))
    }

    /// 仅在行标识变化时 reloadData，且拖动期间绝不重载；落点行号先按显示快照换算成 UUID 锚点，再对当前配置解析。
    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: NativeRouteCandidateList
        private weak var tableView: NSTableView?

        /// 表格当前显示的行（拖动落点就按这个快照换算锚点）。
        private var displayedItems: [RouteCandidateItem] = []
        private var displayedActive: UUID?
        /// 拖动期间到达的最新数据；拖动结束后再应用，避免替换显示快照。
        private var latestItems: [RouteCandidateItem] = []
        private var latestActive: UUID?

        private var suppressReload = false
        private var pendingReload = false
        /// 本表格自身正在发起行内排序拖动：内部排序不触发末尾“拖入模型”槽位高亮。
        private var isInternalReorderDrag = false
        /// 本次拖动结束后短暂抑制行点击，保证拖动不改动“当前”选中模型。
        private var suppressClick = false
        /// 当前是否可交互（收起时否）。
        private var interactive = true
        private let focusShield = NativeTableFocusShield()

        init(_ parent: NativeRouteCandidateList) { self.parent = parent }

        func attach(_ tableView: NSTableView) { self.tableView = tableView }

        /// 收起时只拒绝焦点并禁用表内子控件；不隐藏表格，收起动画的绘制过渡不受影响。
        func setInteractive(_ value: Bool) {
            guard interactive != value else { return }
            interactive = value
            if let tableView { focusShield.apply(value, to: tableView) }
        }

        /// 表格当前显示的行标识；拖动落点即按这个快照换算锚点。
        var displayedIDs: [UUID] { displayedItems.map(\.id) }

        // MARK: 数据源

        /// 候选行；空路由时只有一行占位提示。非空路由没有占位行（末尾落点区不是行，见 `dropRow`）。
        func numberOfRows(in tableView: NSTableView) -> Int { max(displayedItems.count, 1) }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard row >= 0 else { return nil }
            if displayedItems.isEmpty {
                guard row == 0 else { return nil }
                return (tableView.makeView(withIdentifier: RouteCandidatePlaceholderCell.reuseIdentifier, owner: nil)
                        as? RouteCandidatePlaceholderCell) ?? RouteCandidatePlaceholderCell()
            }
            guard row < displayedItems.count else { return nil }
            let item = displayedItems[row]
            let cell = (tableView.makeView(withIdentifier: RouteCandidateCell.reuseIdentifier, owner: nil)
                        as? RouteCandidateCell) ?? RouteCandidateCell()
            cell.configure(item: item, rank: row + 1, isActive: item.id == displayedActive)
            cell.onRemove = { [weak self] in self?.remove(itemID: item.id) }
            cell.onSelect = { [weak self] in self?.select(itemID: item.id) }
            return cell
        }

        /// 空路由的占位提示行不可选中，因此也不能作为行拖拽的来源。
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            interactive && row >= 0 && row < displayedItems.count
        }

        // MARK: 视图更新（不打断拖动）

        func apply(items: [RouteCandidateItem], active: UUID?) {
            latestItems = items
            latestActive = active
            let identitiesChanged = items.map(\.id) != displayedItems.map(\.id)
            if identitiesChanged {
                guard !suppressReload else {
                    pendingReload = true
                    return
                }
                displayedItems = items
                displayedActive = active
                tableView?.reloadData()
                return
            }
            // 只有标签 / 当前指示变化：就地更新可见 cell，绝不 reload，拖动会话不受影响。
            displayedItems = items
            displayedActive = active
            refreshVisibleCells()
        }

        private func refreshVisibleCells() {
            guard let tableView else { return }
            for row in 0..<min(displayedItems.count, tableView.numberOfRows) {
                guard let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false)
                        as? RouteCandidateCell else { continue }
                let item = displayedItems[row]
                cell.configure(item: item, rank: row + 1, isActive: item.id == displayedActive)
            }
        }

        // MARK: 点击选择（拖动不改变选中模型）

        @objc func tableClicked(_ sender: NSTableView) {
            // clickedRow 在 action 派发期间有效；退回 selectedRow 兜底。
            handleClick(row: sender.clickedRow >= 0 ? sender.clickedRow : sender.selectedRow)
        }

        /// 新一次鼠标按下：清除上一次拖动遗留的点击抑制。
        func newMouseDown() {
            suppressClick = false
        }

        /// 行点击选择模型；拖动结束窗口内返回 false，保证拖动不改动显式选中模型。
        /// 收起态不可交互：不改变“当前”模型。
        @discardableResult
        func handleClick(row: Int) -> Bool {
            guard interactive, !suppressClick, row >= 0, row < displayedItems.count else { return false }
            select(itemID: displayedItems[row].id)
            return true
        }

        private func select(itemID: UUID) {
            guard interactive else { return }
            _ = parent.store.selectRouteModel(fakeID: parent.fakeID, remoteID: itemID)
        }

        private func remove(itemID: UUID) {
            guard interactive else { return }
            guard let current = parent.store.config.fakes.first(where: { $0.id == parent.fakeID }) else { return }
            let remaining = current.orderedRemoteIDs.filter { $0 != itemID }
            guard remaining != current.orderedRemoteIDs else { return }
            _ = parent.store.setRouteTargets(fakeID: current.id, remoteIDs: remaining,
                                            autoFallback: current.autoFallback)
        }

            // MARK: 右键菜单

        func contextMenu(row: Int) -> NSMenu? {
            guard interactive, row >= 0, row < displayedItems.count else { return nil }
            let delete = NSMenuItem(title: "从路由移除", action: #selector(removeMenuItemClicked(_:)), keyEquivalent: "")
            delete.target = self
            delete.representedObject = displayedItems[row].id
            let menu = NSMenu()
            menu.addItem(delete)
            return menu
        }

        @objc func removeMenuItemClicked(_ sender: NSMenuItem) {
            guard let id = sender.representedObject as? UUID else { return }
            remove(itemID: id)
        }

        // MARK: 拖动源（标准 NSTableView 行拖动）

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard interactive, row >= 0, row < displayedItems.count else { return nil }
            return ModelDragPayload.pasteboardItem(ModelDragItem(id: displayedItems[row].id))
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                       willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
            sourceDragWillBegin()
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                       endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            sourceDragDidEnd()
        }

        /// 本表格发起行拖动：冻结快照并抑制落点后的点击。
        func sourceDragWillBegin() {
            isInternalReorderDrag = true
            draggingActiveChanged(true)
            suppressClick = true
        }

        /// 行拖动结束：解冻，并在下一轮 runloop 解除点击抑制。
        func sourceDragDidEnd() {
            isInternalReorderDrag = false
            draggingActiveChanged(false)
            DispatchQueue.main.async { [weak self] in self?.suppressClick = false }
        }

        /// 冻结 = 不替换显示快照、不 reload，落点行号始终对应用户看到的行；解冻时应用拖动期间积压的数据。
        /// 成功（conclude）/失败（perform 返回 false）/取消（exited/ended）各结束路径都会调用。
        func draggingActiveChanged(_ active: Bool) {
            if active {
                suppressReload = true
                updatePlaceholderTarget(!isInternalReorderDrag)
                return
            }
            suppressReload = false
            updatePlaceholderTarget(false)
            guard pendingReload, let tableView else {
                // 拖动结束后指针多半已不在原行上：重算可见行的悬停态，避免残留底色。
                refreshVisibleCells()
                return
            }
            pendingReload = false
            displayedItems = latestItems
            displayedActive = latestActive
            tableView.reloadData()
        }

        /// 拖动悬停在空路由的候选表上时，虚线占位轻微染上强调色；离开即复原。
        /// 非空路由没有占位行：落点反馈由表格原生的插入线承担。
        private func updatePlaceholderTarget(_ targeted: Bool) {
            guard let tableView, displayedItems.isEmpty else { return }
            (tableView.view(atColumn: 0, row: 0, makeIfNecessary: false)
                as? RouteCandidatePlaceholderCell)?.setTargeted(targeted)
        }

        // MARK: 落点（插入行固定 .above）

        /// 表格坐标下的指针位置 → 插入行下标（0...count）：行上半部插到该行之前，下半部插到下一行之前；
        /// 末行下半部与其下方的无形落点区都得到 `count`，即追加到末尾。
        /// 指针不在任何行上（表格外、空路由）时退回系统提出的行，并夹在合法范围内。
        func dropRow(at point: NSPoint, proposedRow row: Int) -> Int {
            let count = displayedItems.count
            let fallback = max(0, min(row, count))
            guard count > 0, let tableView else { return fallback }
            if point.y >= tableView.rect(ofRow: count - 1).maxY { return count }
            let hit = tableView.row(at: point)
            guard hit >= 0, hit < count else { return fallback }
            return point.y > tableView.rect(ofRow: hit).midY ? hit + 1 : hit
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                       proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            // 全有或全无：任一条目类型不符或 Codable 解码失败都拒绝；来源身份按当前配置判定。
            guard interactive,
                  let payload = ModelDragPayload.decode(pasteboard: info.draggingPasteboard) else { return [] }
            let valid = Set(parent.store.config.remotes.map(\.id))
            guard !RouteCandidateReorder.sources(payload, validRemoteIDs: valid).isEmpty else { return [] }
            // 始终固定为 .above：按指针在行内的上/下半部取插入行，末行下半部与末尾落点区都是末尾插入线，
            // 不依赖系统提出的 .on / 行号，也就不需要常驻的末尾占位行。
            let target = dropRow(at: tableView.convert(info.draggingLocation, from: nil), proposedRow: row)
            tableView.setDropRow(target, dropOperation: .above)
            let mask = info.draggingSourceOperationMask
            if mask.contains(.move) { return .move }
            if mask.contains(.copy) { return .copy }
            return .generic
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                       row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            guard let payload = ModelDragPayload.decode(pasteboard: info.draggingPasteboard) else { return false }
            return commitDrop(row: row, operation: dropOperation, payload: payload)
        }

        /// 已解码载荷的落点提交（测试直接调用）。`row >= count`（含空路由的占位行、系统仍给出 .on）一律追加末尾；
        /// 其余必须是 `.above`，行按“显示快照”换算成锚点，提交时再对当前配置解析，锚点消失即拒绝。
        @discardableResult
        func commitDrop(row: Int, operation: NSTableView.DropOperation, payload: [ModelDragItem]) -> Bool {
            guard interactive else { return false }
            if row >= displayedItems.count { return parent.commit(payload, slot: .end) }
            guard operation == .above else { return false }
            let slot = RouteCandidateReorder.slot(row: row, ids: displayedItems.map(\.id))
            return parent.commit(payload, slot: slot)
        }
    }

    /// 提交一次候选重排：来源须为已知远端；落点锚点须仍存在于当前配置。收起态拒绝。
    @MainActor
    func commit(_ payload: [ModelDragItem], slot: RouteCandidateReorder.Slot) -> Bool {
        guard isInteractive else { return false }
        return store.reorderRouteCandidates(fakeID: fakeID, payload: payload, slot: slot)
    }
}

@MainActor
extension ConfigStore {
    /// 按当前配置提交候选重排。来源必须都是已知远端（未知 → 全部拒绝）；
    /// 落点锚点在当前列表里消失 → 拒绝；顺序未变化 → 记为已处理但不写盘。
    @discardableResult
    func reorderRouteCandidates(fakeID: UUID, payload: [ModelDragItem], slot: RouteCandidateReorder.Slot) -> Bool {
        guard let current = config.fakes.first(where: { $0.id == fakeID }) else { return false }
        let sources = RouteCandidateReorder.sources(payload, validRemoteIDs: Set(config.remotes.map(\.id)))
        guard !sources.isEmpty else { return false }
        let original = current.orderedRemoteIDs
        guard let index = RouteCandidateReorder.insertionIndex(for: slot, in: original) else { return false }
        let ids = RouteCandidateReorder.reorder(original: original, sources: sources, before: index)
        guard ids != original else { return true }
        return setRouteTargets(fakeID: current.id, remoteIDs: ids, autoFallback: current.autoFallback)
    }
}

// MARK: - 原生表格

/// 原生表格：在 NSDraggingDestination 的全部结束路径上通知协调器解冻。
/// 成功的落点只会走 `concludeDragOperation`（目的表格不收到 `draggingExited`/`draggingEnded`），
/// 被拒绝的落点只走 `performDragOperation` 返回 false。冻结/解冻不含任何指针坐标。
final class CandidateTableView: NSTableView {
    var onDraggingStateChange: ((Bool) -> Void)?
    /// 每次新按下都会回调，用于清除上一次拖动遗留的点击抑制。
    var onMouseDown: (() -> Void)?
    /// 右键时按命中行构造菜单（占位行返回 nil）。
    var contextMenuProvider: ((Int) -> NSMenu?)?

    override func mouseDown(with event: NSEvent) {
        onMouseDown?()
        super.mouseDown(with: event)
    }

    /// 右键命中候选行：只弹删除菜单，不改动“当前”选中；占位行/空白不弹菜单。
    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0 else { return nil }
        return contextMenuProvider?(row)
    }

    /// 进入目的表格：冻结显示快照。
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        onDraggingStateChange?(true)
        return super.draggingEntered(sender)
    }

    /// 取消 / 离开。
    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDraggingStateChange?(false)
        super.draggingExited(sender)
    }

    /// 落点被拒绝：不会走到 conclude。
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let handled = super.performDragOperation(sender)
        if !handled { onDraggingStateChange?(false) }
        return handled
    }

    /// 落点成功：acceptDrop 已在 super 内、显示快照仍冻结时执行完毕。
    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        super.concludeDragOperation(sender)
        onDraggingStateChange?(false)
    }

    /// 拖动会话结束（源或取消）。
    override func draggingEnded(_ sender: NSDraggingInfo) {
        onDraggingStateChange?(false)
        super.draggingEnded(sender)
    }
}

/// 收起态键盘焦点屏蔽（路由候选表与供应商模型表共用）：只动自己这张表及其子控件，不跨卡片。
/// 不隐藏表格（隐藏会让收起动画的内容瞬间消失）；只拒绝焦点、禁用子控件并隐藏 AX，绘制保持。
final class NativeTableFocusShield {
    private var disabledControls: [NSControl] = []

    func apply(_ interactive: Bool, to table: NSTableView) {
        if interactive {
            for control in disabledControls {
                control.isEnabled = true
                control.refusesFirstResponder = false
            }
            disabledControls = []
        } else {
            // 只禁用本表子树里原本可用的子控件（行内按钮 / 文本域），表格自身不动以保持绘制。
            disabledControls = Self.controls(in: table).filter { $0 !== table && $0.isEnabled }
            for control in disabledControls {
                control.isEnabled = false
                control.refusesFirstResponder = true
            }
        }
        table.refusesFirstResponder = !interactive
        table.setAccessibilityHidden(!interactive)
        if !interactive, let window = table.window,
           let responder = window.firstResponder as? NSView, responder.isDescendant(of: table) {
            window.makeFirstResponder(nil)
        }
    }

    private static func controls(in root: NSView) -> [NSControl] {
        var result: [NSControl] = []
        var stack: [NSView] = [root]
        while let view = stack.popLast() {
            if let control = view as? NSControl { result.append(control) }
            stack.append(contentsOf: view.subviews)
        }
        return result
    }
}

/// 非滚动的 NSScrollView + NSTableView：外层 SwiftUI 滚动视图负责滚动，表格高度等于行数 × 行高。
final class CandidateTableContainer: NSScrollView {
    let tableView = CandidateTableView()

    init(rowHeight: CGFloat) {
        super.init(frame: .zero)
        borderType = .noBorder
        drawsBackground = false
        hasVerticalScroller = false
        hasHorizontalScroller = false
        autohidesScrollers = true
        verticalScrollElasticity = .none
        horizontalScrollElasticity = .none
        contentView.drawsBackground = false

        tableView.headerView = nil
        tableView.usesAutomaticRowHeights = false
        tableView.rowHeight = rowHeight
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.selectionHighlightStyle = .none
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.backgroundColor = .clear
        tableView.gridStyleMask = []
        tableView.focusRingType = .none
        tableView.style = .plain
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("route-candidate"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        documentView = tableView
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let width = contentSize.width
        // 表格至少铺满容器：非空路由末行下方的无形落点区（容器比行区多出的高度）必须在表格 frame 内，
        // 才能接收拖放；其余情况高度就是 行数 × 行高。
        let rowsHeight = CGFloat(tableView.numberOfRows) * tableView.rowHeight
        tableView.frame = NSRect(x: 0, y: 0, width: width, height: max(rowsHeight, contentSize.height))
        tableView.sizeLastColumnToFit()
    }
}

/// 单行 cell：优先级徽标（悬停时换成拖动手柄）、品牌图标、模型名 + 供应商、“当前”标记和按需显示的删除按钮。
/// 当前候选只有一处蓝色：优先级徽标的钴蓝实底；整行不染色，“当前”是次要色文字，模型名只加一档字重。
/// 悬停时整行铺中性底色；删除按钮独立命中，其他内容的点击和拖动交给表格。
final class RouteCandidateCell: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("RouteCandidateCell")

    /// 当前候选徽标上的数字 / 手柄：浅色外观用白，深色外观的钴蓝偏亮，改用深色保证对比。
    private static let activeBadgeInk = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 1)
            : NSColor.white
    }

    /// 悬停底色，上下各让 1pt，相邻行之间留出细缝。
    private let rowFill = NativeTintView()
    /// 尝试顺序徽标：数字；悬停时换成拖动手柄，当前候选用钴蓝实底。
    private let rankBadge = NativeTintView()
    private let rankLabel = PassthroughTextField(labelWithString: "")
    private let grip = PassthroughImageView()
    private var siteGlyph: NSHostingView<ProviderSiteGlyph>?
    private let brandIcon = PassthroughImageView()
    private let title = CandidateTitleField(labelWithString: "")
    private let provider = PassthroughTextField(labelWithString: "")
    private let currentText = PassthroughTextField(labelWithString: "当前")
    private let removeButton = RouteRemoveButton()
    private let contentStack = NSStackView()
    /// 悬停跟踪区：`.inVisibleRect` 让 AppKit 随尺寸/位置自动更新，无需重建。
    private var hoverTrackingArea: NSTrackingArea?
    private var isActive = false

    var onRemove: (() -> Void)?
    var onSelect: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(item: RouteCandidateItem, rank: Int, isActive: Bool) {
        self.isActive = isActive
        let split = !item.model.isEmpty
        title.stringValue = split ? item.model : item.label
        title.setAccessibilityTitle(item.label)
        title.accessibleLabel = "第 \(rank) 候选，\(item.label)" + (isActive ? "，当前使用" : "")
        provider.stringValue = item.provider
        provider.isHidden = !split || item.provider.isEmpty
        rankLabel.stringValue = "\(rank)"
        currentText.isHidden = !isActive
        // 有品牌图标时供应商名与图标重复：退成三级色；无品牌（中性图标）时它是唯一的来源信息，保持次要色。
        let hasBrand = applyBrand(item)
        provider.textColor = hasBrand ? .tertiaryLabelColor : .secondaryLabelColor
        removeButton.setAccessibilityLabel("从路由移除 \(item.label)")
        // 复用行可能带着上一行的悬停状态：按指针实际位置重算，避免按钮和底色假显。
        isHovering = pointerIsInside()
        applyState()
    }

    // MARK: 悬停

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // `.inVisibleRect` 会随视图移动/缩放自动维护矩形，只需创建一次，绝不重复重建。
        guard hoverTrackingArea == nil else { return }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        applyState()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        applyState()
    }

    private var isHovering = false

    /// 悬停 / 当前状态 → 行底色、徽标、手柄与删除按钮。直切状态，不做动画；
    /// 隐藏删除按钮只清图标，按钮仍留在可访问性树中。
    private func applyState() {
        rowFill.fill = isHovering ? AppDesign.hover : nil
        rankBadge.fill = isActive ? AppDesign.brand : (isHovering ? AppDesign.surface : AppDesign.inset)
        let badgeInk: NSColor = isActive ? Self.activeBadgeInk : .secondaryLabelColor
        rankLabel.textColor = badgeInk
        grip.contentTintColor = badgeInk
        rankLabel.alphaValue = isHovering ? 0 : 1
        grip.alphaValue = isHovering ? 1 : 0
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: isActive ? .medium : .regular)
        removeButton.setRevealed(isHovering)
    }

    /// 指针是否落在本行内（复用/刷新时校准悬停状态）。
    /// 与跟踪区 `.activeInKeyWindow` 语义一致：无非 key 窗口时视为未悬停。
    private func pointerIsInside() -> Bool {
        guard let window, window.isVisible, window.isKeyWindow else { return false }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return bounds.contains(point)
    }

    /// 品牌图标：命中 catalog 的离线图标（单色品牌按 `labelColor` 着色），否则中性 server.rack。
    /// 返回是否显示了真实品牌图标。
    @discardableResult
    private func applyBrand(_ item: RouteCandidateItem) -> Bool {
        if let key = item.brandKey, let image = ProviderPresetIconStore.image(named: key) {
            siteGlyph?.isHidden = true
            brandIcon.image = image
            brandIcon.contentTintColor = ProviderPresetIconStore.isMonochrome(key) ? .labelColor : nil
            return true
        }
        brandIcon.image = nil
        let glyph = ProviderSiteGlyph(label: item.provider, source: item.iconSource)
        if let siteGlyph {
            siteGlyph.rootView = glyph
            siteGlyph.isHidden = false
        } else {
            let view = NSHostingView(rootView: glyph)
            view.frame = brandIcon.bounds
            view.autoresizingMask = [.width, .height]
            brandIcon.addSubview(view)
            siteGlyph = view
        }
        return false
    }

    private func build() {
        toolTip = "选择此模型用于后续请求；拖动调整尝试顺序"

        rowFill.cornerRadius = AppDesign.Radius.row + 2
        rowFill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rowFill)

        rankBadge.cornerRadius = 10
        rankBadge.translatesAutoresizingMaskIntoConstraints = false
        rankLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        rankLabel.alignment = .center
        rankLabel.translatesAutoresizingMaskIntoConstraints = false
        grip.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: "拖动调整尝试顺序")
        grip.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        grip.translatesAutoresizingMaskIntoConstraints = false
        rankBadge.addSubview(rankLabel)
        rankBadge.addSubview(grip)
        NSLayoutConstraint.activate([
            rankBadge.widthAnchor.constraint(equalToConstant: 20),
            rankBadge.heightAnchor.constraint(equalToConstant: 20),
            rankLabel.centerXAnchor.constraint(equalTo: rankBadge.centerXAnchor),
            rankLabel.centerYAnchor.constraint(equalTo: rankBadge.centerYAnchor),
            grip.centerXAnchor.constraint(equalTo: rankBadge.centerXAnchor),
            grip.centerYAnchor.constraint(equalTo: rankBadge.centerYAnchor),
        ])

        brandIcon.imageScaling = .scaleProportionallyUpOrDown
        brandIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        brandIcon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            brandIcon.widthAnchor.constraint(equalToConstant: 16),
            brandIcon.heightAnchor.constraint(equalToConstant: 16),
        ])

        // 模型名优先保留，供应商名先被压缩；供应商名紧跟模型名，多余宽度也归它。
        title.font = .systemFont(ofSize: NSFont.systemFontSize)
        title.lineBreakMode = .byTruncatingMiddle
        title.textColor = .labelColor
        title.toolTip = "选择此模型用于后续请求；拖动调整尝试顺序"
        title.setContentHuggingPriority(NSLayoutConstraint.Priority(251), for: .horizontal)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.onPress = { [weak self] in self?.onSelect?() }

        provider.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        provider.textColor = .secondaryLabelColor
        provider.lineBreakMode = .byTruncatingTail
        provider.setContentHuggingPriority(NSLayoutConstraint.Priority(249), for: .horizontal)
        provider.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(249), for: .horizontal)

        // “当前”只是次要色文字：不再有蓝色胶囊，颜色之外仍由文字、字重与可访问性文案表达。
        currentText.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        currentText.textColor = .secondaryLabelColor
        currentText.setContentHuggingPriority(.required, for: .horizontal)
        currentText.setContentCompressionResistancePriority(.required, for: .horizontal)

        removeButton.isBordered = false
        removeButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        removeButton.imagePosition = .imageOnly
        removeButton.contentTintColor = .secondaryLabelColor
        removeButton.toolTip = "从路由移除"
        removeButton.target = self
        removeButton.action = #selector(removeTapped)
        // 图标仅作显现/隐藏的开关：隐藏时清空图标，view 本身始终留在层次与可访问性树中。
        removeButton.revealImage = NSImage(systemSymbolName: "minus.circle", accessibilityDescription: "从路由移除")
        removeButton.setRevealed(false)
        removeButton.setAccessibilityLabel("从路由移除")
        removeButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            removeButton.widthAnchor.constraint(equalToConstant: 20),
            removeButton.heightAnchor.constraint(equalToConstant: 20),
        ])

        contentStack.orientation = .horizontal
        contentStack.alignment = .centerY
        contentStack.spacing = 8
        contentStack.distribution = .fill
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.setViews([rankBadge, brandIcon, title, provider, currentText, removeButton], in: .leading)
        contentStack.setCustomSpacing(6, after: title)
        addSubview(contentStack)
        NSLayoutConstraint.activate([
            rowFill.leadingAnchor.constraint(equalTo: leadingAnchor),
            rowFill.trailingAnchor.constraint(equalTo: trailingAnchor),
            rowFill.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            rowFill.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            contentStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            contentStack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 2),
            contentStack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -2),
        ])
        applyState()
    }

    @objc private func removeTapped() { onRemove?() }
}

/// 图标隐藏时保留按钮的布局与辅助功能入口，并让出鼠标命中。
private final class RouteRemoveButton: NSButton {
    var revealImage: NSImage?
    private var hovered = false
    private var keyboardFocused = false
    private var isRevealed = true

    func setRevealed(_ revealed: Bool) {
        hovered = revealed
        updateAppearance()
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        keyboardFocused = true
        updateAppearance()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        keyboardFocused = false
        updateAppearance()
        return true
    }

    private func updateAppearance() {
        let revealed = hovered || keyboardFocused
        guard revealed != isRevealed else { return }
        isRevealed = revealed
        image = revealed ? revealImage : nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isRevealed ? super.hitTest(point) : nil
    }

    override func isAccessibilityElement() -> Bool { true }
}

/// 命中测试直接让出，点击/拖动落到表格本身。
private final class PassthroughImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class PassthroughTextField: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 模型名：命中测试让给表格，但仍作为可访问性按钮暴露 AXPress（选择该模型），
/// 使坐标点击与辅助功能“按下”都能选中模型；拖动仍由表格的行拖动完成。
private final class CandidateTitleField: NSTextField {
    var onPress: (() -> Void)?
    /// 完整的辅助功能朗读文案（优先级 + 供应商 · 模型 + 当前）；空时退回显示文本。
    var accessibleLabel = ""

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityActionNames() -> [NSAccessibility.Action] { [.press] }
    override func accessibilityPerformPress() -> Bool { onPress?(); return true }
    override func accessibilityLabel() -> String? { accessibleLabel.isEmpty ? stringValue : accessibleLabel }
}

/// 空路由唯一的一行：虚线“拖入第一个模型”提示，同时是空路由的落点（追加到末尾）。
/// 非空路由没有这一行，不占布局空间。它不可选中，也不作为拖拽来源
/// （bounds guard 在 pasteboardWriterForRow / shouldSelectRow / handleClick）。
final class RouteCandidatePlaceholderCell: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("RouteCandidatePlaceholderCell")

    private let slot = DashedSlotView()
    private let content = NSStackView()
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "拖入第一个模型")
    private(set) var isTargeted = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 拖动悬停到空路由上：落点轻微染上强调色，提示可放置；离开即复原。
    func setTargeted(_ targeted: Bool) {
        guard isTargeted != targeted else { return }
        isTargeted = targeted
        slot.isTargeted = targeted
        applyTint()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTint()
    }

    private func applyTint() {
        let tint: NSColor = isTargeted
            ? NativeRowPalette.resolve(AppDesign.brand, in: self)
            : .secondaryLabelColor
        icon.contentTintColor = tint
        label.textColor = tint
    }

    private func build() {
        setAccessibilityLabel("拖入第一个模型")
        icon.image = NSImage(systemSymbolName: "plus.circle.dashed", accessibilityDescription: "拖入模型")
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        icon.contentTintColor = .secondaryLabelColor
        // 图标落在与候选行优先级徽标同一列（20pt 宽），文字紧随其后。
        icon.imageAlignment = .alignCenter
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true

        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor

        content.orientation = .horizontal
        content.alignment = .centerY
        content.spacing = 8
        content.translatesAutoresizingMaskIntoConstraints = false
        content.setViews([icon, label], in: .leading)

        slot.translatesAutoresizingMaskIntoConstraints = false
        slot.addSubview(content)
        addSubview(slot)
        NSLayoutConstraint.activate([
            slot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            slot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
            slot.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            slot.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            content.leadingAnchor.constraint(equalTo: slot.leadingAnchor, constant: 7),
            content.centerYAnchor.constraint(equalTo: slot.centerYAnchor),
            content.trailingAnchor.constraint(lessThanOrEqualTo: slot.trailingAnchor, constant: -10),
        ])
    }
}

/// 只画一个虚线圆角边框，作为空路由占位行背景；
/// `isTargeted` 时改用强调色轻染，提示当前拖动可落在这里。
final class DashedSlotView: NSView {
    var isTargeted = false {
        didSet { if isTargeted != oldValue { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = AppDesign.Radius.row + 2
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        path.lineWidth = 1
        path.setLineDash([5, 4], count: 2, phase: 0)
        if isTargeted {
            let brand = NativeRowPalette.resolve(AppDesign.brand, in: self)
            brand.withAlphaComponent(0.55).setStroke()
            brand.withAlphaComponent(0.06).setFill()
            path.stroke()
            path.fill()
        } else {
            NSColor.labelColor.withAlphaComponent(0.16).setStroke()
            path.stroke()
        }
    }
}
