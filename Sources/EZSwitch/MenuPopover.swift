import SwiftUI

extension NSPopover {
    /// 先确定 SwiftUI 内容的实际宽度，避免 AppKit 按初始尺寸定位后再单侧扩展。
    @MainActor
    func showMenuContent<Content: View>(_ content: Content, below button: NSStatusBarButton,
                                        sizingOptions: NSHostingSizingOptions? = nil) {
        let host = NSHostingController(rootView: content)
        if let sizingOptions { host.sizingOptions = sizingOptions }
        let size = host.view.fittingSize
        host.view.setFrameSize(size)
        host.preferredContentSize = size
        contentViewController = host
        contentSize = size

        // 以按钮中央的窄矩形为锚点，保留原有的菜单栏下缘及系统屏幕避让。
        let bounds = button.bounds
        let anchor = NSRect(x: bounds.midX - 0.5, y: bounds.minY, width: 1, height: bounds.height)
        show(relativeTo: anchor, of: button, preferredEdge: .minY)
    }
}
