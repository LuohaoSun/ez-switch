import SwiftUI
import AppKit

enum CardDragSource: Equatable, Sendable {
    case provider(String), route(UUID)

    var kind: OrganizationKind {
        switch self { case .provider: return .provider; case .route: return .route }
    }

    var pasteboardType: NSPasteboard.PasteboardType {
        Self.type(for: kind)
    }

    static func type(for kind: OrganizationKind) -> NSPasteboard.PasteboardType {
        NSPasteboard.PasteboardType(kind == .provider ? "local.ezswitch.provider-card" : "local.ezswitch.route-card")
    }
}

/// 标题和落点共用 AppKit 的本地拖动会话。剪贴板只传类型标记，身份直接取自源视图。
struct CardTitleDrag: NSViewRepresentable {
    let source: CardDragSource
    let toggle: () -> Void

    func makeNSView(context: Context) -> CardTitleView { CardTitleView() }
    func updateNSView(_ view: CardTitleView, context: Context) {
        view.source = source
        view.toggle = toggle
    }
}

final class CardTitleView: NSView, NSDraggingSource {
    var source: CardDragSource?
    var toggle: (() -> Void)?
    private var start: NSPoint?
    private(set) var draggingCard: CardDragSource?
    private(set) weak var sourceWindow: NSWindow?
    private(set) static weak var active: CardTitleView?

    override func hitTest(_ point: NSPoint) -> NSView? {
        // 右键和 Control 点按仍交给原有的卡片菜单。
        if NSApp.currentEvent?.type == .rightMouseDown || NSApp.currentEvent?.modifierFlags.contains(.control) == true { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) { start = event.locationInWindow }
    override func mouseUp(with event: NSEvent) {
        defer { start = nil }
        if start != nil, bounds.contains(convert(event.locationInWindow, from: nil)) { toggle?() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start, let source, let window,
              hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) >= 4 else { return }
        self.start = nil
        let marker = NSPasteboardItem()
        marker.setString("card", forType: source.pasteboardType)
        let item = NSDraggingItem(pasteboardWriter: marker)
        guard let (frame, image) = preview(for: source, in: window) else { return }
        item.setDraggingFrame(frame, contents: image)
        beginCardDrag(source, in: window)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func preview(for source: CardDragSource, in window: NSWindow) -> (NSRect, NSImage)? {
        let target = CardDestinationView.targets.allObjects.first { $0.window === window && $0.card == source }
        let root = target?.enclosingScrollView?.documentView ?? window.contentView ?? self
        let cardView: NSView = target ?? self
        let rect = cardView.convert(cardView.bounds, to: root)
        // 限制超长卡片的位图大小，避免渲染窗口以外的数百行模型。
        let visible = rect.intersection(root.visibleRect)
        guard !visible.isEmpty, let bitmap = root.bitmapImageRepForCachingDisplay(in: visible) else { return nil }
        root.cacheDisplay(in: visible, to: bitmap)
        let image = NSImage(size: visible.size)
        image.addRepresentation(bitmap)
        return (convert(visible, from: root), image)
    }

    func beginCardDrag(_ card: CardDragSource, in window: NSWindow) {
        // 长列表自动滚动时，LazyVStack 可以暂时移除起拖行。
        sourceWindow = window
        draggingCard = card
        Self.active = self
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        endCardDrag()
    }

    func endCardDrag() {
        sourceWindow = nil
        draggingCard = nil
        Self.active = nil
        for target in CardDestinationView.targets.allObjects { target.clearHighlight() }
    }
}

struct CardDropTarget: ViewModifier {
    let kind: OrganizationKind
    let enabled: Bool
    var card: CardDragSource? = nil
    var inserting = false
    let receive: @MainActor (CardDragSource, Bool) -> Void

    func body(content: Content) -> some View {
        content.overlay {
            if enabled { CardDestination(target: self).accessibilityHidden(true) }
        }
    }
}

private struct CardDestination: NSViewRepresentable {
    let target: CardDropTarget
    func makeNSView(context: Context) -> CardDestinationView { CardDestinationView() }
    func updateNSView(_ view: CardDestinationView, context: Context) { view.target = target }
}

final class CardDestinationView: NSView {
    static let targets = NSHashTable<CardDestinationView>.weakObjects()
    var card: CardDragSource? { target?.card }
    var target: CardDropTarget? {
        didSet {
            if let target, oldValue?.kind != target.kind {
                registerForDraggedTypes([CardDragSource.type(for: target.kind)])
            }
        }
    }
    override var isFlipped: Bool { true }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { Self.targets.add(self) }
        else { Self.targets.remove(self); clearHighlight() }
    }

    // 普通点击、表格行拖动和右键操作穿透覆盖层。只有卡片会话才接管整块落点。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let source = CardTitleView.active, source.sourceWindow === window,
              let value = source.draggingCard, accepts(value) else { return nil }
        return super.hitTest(point)
    }

    func accepts(_ source: CardDragSource) -> Bool {
        guard let target else { return false }
        return target.enabled && target.kind == source.kind && source != card
    }

    private func localCard(_ sender: NSDraggingInfo) -> CardDragSource? {
        guard let source = sender.draggingSource as? CardTitleView, source === CardTitleView.active,
              source.sourceWindow === window, let value = source.draggingCard, accepts(value) else { return nil }
        return value
    }

    private var before: Bool? { didSet { if oldValue != before { needsDisplay = true } } }
    func clearHighlight() { before = nil }
    override func draw(_ dirtyRect: NSRect) {
        guard let before else { return }
        NSColor(AppDesign.brand).set()
        if target?.inserting == true {
            NSRect(x: 0, y: before ? 0 : bounds.height - 3, width: bounds.width, height: 3).fill()
        } else {
            let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
            outline.lineWidth = 2
            outline.stroke()
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard localCard(sender) != nil else { clearHighlight(); return [] }
        before = convert(sender.draggingLocation, from: nil).y < bounds.midY
        if let event = NSApp.currentEvent { autoscroll(with: event) }
        return .move
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { clearHighlight() }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { localCard(sender) != nil }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        clearHighlight()
        guard let value = localCard(sender) else { return false }
        return receiveCard(value, at: convert(sender.draggingLocation, from: nil))
    }

    func receiveCard(_ value: CardDragSource, at point: NSPoint) -> Bool {
        guard let target, accepts(value), bounds.contains(point) else { return false }
        target.receive(value, point.y < bounds.midY)
        return true
    }
}

struct NativeReorderableCards<Header: View, Row: View>: View {
    let sections: [WorkspaceSection<FakeModel>]
    let spacing: CGFloat
    var enabled = true
    let collapsed: (WorkspaceSection<FakeModel>) -> Bool
    let move: ([UUID], String?, UUID?) -> Void
    @ViewBuilder let header: (WorkspaceSection<FakeModel>) -> Header
    @ViewBuilder let row: (FakeModel) -> Row

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: spacing) {
                ForEach(sections) { section in
                    header(section)
                    if !collapsed(section), !section.items.isEmpty {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(section.items) { item in
                                row(item).frame(minWidth: 0, maxWidth: .infinity)
                                    .padding(.vertical, spacing / 2)
                                    .modifier(CardDropTarget(kind: .route, enabled: enabled, card: .route(item.id), inserting: true) { source, before in
                                        guard case .route(let id) = source, id != item.id else { return }
                                        let next = section.items.drop(while: { $0.id != item.id }).dropFirst().first?.id
                                        let anchor = before ? item.id : next
                                        if id != anchor { move([id], section.id, anchor) }
                                    })
                            }
                        }
                        .padding(.vertical, -spacing / 2)
                        .transition(.workspaceGroup)
                    }
                }
            }
            .background(SupplierScrollAnchor(searching: !enabled))
            .frame(minWidth: 0, maxWidth: .infinity)
            .padding(.bottom, 20)
        }
        .scrollIndicators(.never)
    }
}
