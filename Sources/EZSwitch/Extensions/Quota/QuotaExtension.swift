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
        observer = model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in self?.sync() }
        sync()
    }

    private func sync() {
        guard model.enabled && model.showMenu else {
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
            entry.button?.image = NSImage(systemSymbolName: "gauge", accessibilityDescription: "额度监控")
            entry.button?.imagePosition = .imageLeading
            entry.button?.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            item = entry
        }
        let wallets = model.results.values.flatMap { $0.summary?.wallets ?? [] }
        let low = wallets.filter(model.isLow).count
        let text = model.peak.map { "\($0)%" } ?? (wallets.isEmpty ? "—" : "")
        item?.button?.title = text
        let usage = text.isEmpty ? "" : " · 最高已用 \(text)"
        item?.button?.toolTip = model.message ?? "额度监控" + usage + (low > 0 ? " · \(low) 笔余额偏低" : "")
    }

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
