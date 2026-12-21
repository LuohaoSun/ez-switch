import AppKit
import SwiftUI

/// 两栏分别由 NSHostingView 托管，在所属窗口处理查找，不安装全局快捷键。
struct WorkspaceSearchField: NSViewRepresentable {
    @Binding var query: String
    let kind: OrganizationKind

    final class Field: NSSearchField, NSSearchFieldDelegate {
        var routeSearch = false
        var changed: ((String) -> Void)?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if modifiers == (routeSearch ? [.command, .shift] : [.command]),
               event.charactersIgnoringModifiers?.lowercased() == "f", !isHiddenOrHasHiddenAncestor,
               let window, window.makeFirstResponder(self) {
                selectText(nil)
                return true
            }
            return super.performKeyEquivalent(with: event)
        }

        func controlTextDidChange(_ obj: Notification) { changed?(stringValue) }
        @objc func submit() { changed?(stringValue) }
    }

    func makeNSView(context: Context) -> Field {
        let field = Field(frame: .zero)
        field.delegate = field
        field.target = field
        field.action = #selector(Field.submit)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.placeholderString = "搜索"
        switch kind {
        case .provider: field.toolTip = "搜索分组、供应商、模型 ID 或接口地址 (⌘F)"
        case .route:
            field.routeSearch = true
            field.toolTip = "搜索分组、路由 ID、供应商或模型 ID (⇧⌘F)"
        }
        field.setAccessibilityLabel(field.toolTip)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        field.changed = { if query != $0 { query = $0 } }
        if field.stringValue != query { field.stringValue = query }
    }
}

/// 筛选结束后按原位置返回。等文档恢复完整高度再约束滚动范围。
struct SupplierScrollAnchor: NSViewRepresentable {
    let searching: Bool

    final class Anchor: NSView {
        var searching = false
        var saved = NSPoint.zero
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func update(_ value: Bool) {
            guard value != searching, let scroll = enclosingScrollView else { return }
            searching = value
            if value { saved = scroll.contentView.bounds.origin }
            let target = value ? NSPoint.zero : saved
            DispatchQueue.main.async { [weak self, weak scroll] in
                guard let self, self.searching == value, let scroll else { return }
                scroll.documentView?.layoutSubtreeIfNeeded()
                let clip = scroll.contentView
                clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: target, size: clip.bounds.size)).origin)
                scroll.reflectScrolledClipView(clip)
            }
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) { view.update(searching) }
}
