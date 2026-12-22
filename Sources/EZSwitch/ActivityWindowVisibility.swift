import SwiftUI
import AppKit

/// 独立活动窗口与设置页共用的可见性开关。完全被遮挡或最小化时停止构建列表。
struct ActivityWindowVisibility: NSViewRepresentable {
    let model: ActivityViewModel
    let pageActive: Bool

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        guard view.model !== model || view.pageActive != pageActive else { return }
        view.model?.stop()
        view.model = model
        view.pageActive = pageActive
        view.sync()
    }

    static func dismantleNSView(_ view: Probe, coordinator: ()) {
        view.model?.stop()
        view.model = nil
    }

    final class Probe: NSView {
        weak var model: ActivityViewModel?
        var pageActive = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
            if let window {
                NotificationCenter.default.addObserver(self, selector: #selector(sync),
                    name: NSWindow.didChangeOcclusionStateNotification, object: window)
            }
            sync()
        }

        @objc func sync() {
            // start() 会立即发布快照，避开 SwiftUI 正在更新 NSView 的阶段。
            DispatchQueue.main.async { [weak self] in
                guard let self, let model = self.model else { return }
                if self.pageActive && self.window?.occlusionState.contains(.visible) == true {
                    model.start()
                } else {
                    model.stop()
                }
            }
        }
    }
}
