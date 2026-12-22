import SwiftUI
import Combine

@MainActor
final class QuotaExtension: NSObject, NSPopoverDelegate {
    static let shared = QuotaExtension()
    static let pane = ExtensionPaneEntry(id: "quota") { _, _ in AnyView(QuotaPane(model: shared.model)) }
    private let model = QuotaMonitor()
    private let panel = NSPopover()
    private var item: NSStatusItem?
    private var observer: AnyCancellable?

    func start(in store: ConfigStore) {
        guard observer == nil else { return }
        panel.behavior = .transient
        panel.delegate = self
        panel.animates = false
        model.observe(store)
        observer = model.$enabled.combineLatest(model.$showMenu)
            .map { $0 && $1 }.removeDuplicates()
            .sink { [weak self] in self?.setVisible($0) }
    }

    private func setVisible(_ visible: Bool) {
        guard visible else {
            if let item { panel.close(); NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        if item == nil {
            let entry = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            entry.autosaveName = "EZSwitch.Quota"
            entry.isVisible = true
            entry.button?.target = self
            entry.button?.action = #selector(toggle(_:))
            entry.button?.image = Self.menuIcon
            entry.button?.imagePosition = .imageOnly
            entry.button?.toolTip = "额度监控"
            entry.button?.setAccessibilityLabel("额度监控")
            item = entry
        }
    }

    // 静态标识。翻转坐标后从上向下画，短条在上，长条在下。
    static let menuIcon: NSImage = {
        let image = NSImage(size: NSSize(width: 17, height: 16), flipped: true) { bounds in
            let thickness: CGFloat = 5.5
            let gap: CGFloat = 3
            let top = bounds.midY - gap / 2 - thickness
            func bar(y: CGFloat, width: CGFloat) -> NSBezierPath {
                let rect = NSRect(x: 0, y: y, width: width, height: thickness)
                return NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2)
            }
            NSColor.black.withAlphaComponent(0.27).setFill()
            bar(y: top, width: bounds.width).fill()
            NSColor.black.setFill()
            bar(y: top, width: bounds.width * 2 / 3).fill()
            bar(y: top + thickness + gap, width: bounds.width).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()

    @objc private func toggle(_ button: NSStatusBarButton) {
        if panel.isShown { panel.performClose(nil); return }
        let root = QuotaPopover(model: model) { [weak self] in
            self?.panel.performClose(nil)
            AppWindowCoordinator.shared.showSettings(store: .shared, section: .extensions)
        }
        panel.contentViewController = NSHostingController(rootView: root)
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if NSApp.currentEvent?.type != .keyDown && NSApp.currentEvent?.type != .keyUp {
            panel.contentViewController?.view.window?.makeFirstResponder(nil)
        }
    }

    func popoverDidClose(_ notification: Notification) { panel.contentViewController = nil }
}
