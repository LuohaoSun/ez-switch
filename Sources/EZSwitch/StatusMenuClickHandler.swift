import SwiftUI
import Combine
import AppKit

/// 菜单的跟踪循环有时先关闭菜单，再把同一次按下事件退回应用的事件队列。
/// 按事件发生时间判别这次点击，后续独立点击无需等待防抖间隔。
struct StatusMenuClickState {
    enum Action: Equatable { case pass, cancel, consume }

    private var tracking = false
    private var closedAt: TimeInterval?

    mutating func opened() {
        tracking = true
        closedAt = nil
    }

    mutating func closed(at time: TimeInterval) {
        tracking = false
        closedAt = time
    }

    func press(at time: TimeInterval) -> Action {
        if tracking { return .cancel }
        if let closedAt, time <= closedAt { return .consume }
        return .pass
    }
}

/// 按下主图标时同步跟踪原生菜单。跟踪结束后，系统可能重投刚才的按下事件。
/// 仅在本按钮动作中检查时间戳，独立监控按钮、普通窗口和子菜单均不受影响。
@MainActor
final class MainStatusItem: NSObject {
    private var item: NSStatusItem?
    private var menu: NSMenu?
    private var state = StatusMenuClickState()
    private var subscription: AnyCancellable?

    @available(macOS 15, *)
    func start(store: ConfigStore) {
        guard item == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        item.autosaveName = "EZSwitch.Main"
        // 创建时先绑定稳定名称，再声明初始显示状态，避免继承旧占位菜单的临时编号偏好。
        item.isVisible = true
        guard let button = item.button else { return }
        button.target = self
        button.action = #selector(pressed(_:))
        button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        menu = NSHostingMenu(rootView: MenuView(store: store))
        subscription = Publishers.CombineLatest4(
            store.$serverError, store.$runningPort, UpdateChecker.shared.$availableRelease, CorePreferences.shared.$mode
        )
            .sink { [weak button] error, port, release, mode in
                guard let button else { return }
                Self.applyStatus(failed: error != nil, running: port != nil, updateVersion: release?.version,
                                 mode: mode, to: button)
            }
    }

    /// 状态变化只换符号，不换大小：统一磅值与比例的单色模板图，悬停与无障碍文本同步。
    /// 文案随模式：本机托管“运行中”，连接已有“已连接”。
    static func applyStatus(failed: Bool, running: Bool, updateVersion: String?, mode: CoreMode = .local,
                            to button: NSStatusBarButton) {
        let label = MenuPresentation.accessibilityLabel(failed: failed, running: running,
                                                        updateVersion: updateVersion, mode: mode)
        let symbol = MenuPresentation.statusSymbol(failed: failed, running: running, updateAvailable: updateVersion != nil)
        button.image = statusImage(symbol: symbol, description: label)
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }

    static func statusImage(symbol: String, description: String) -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: MenuPresentation.statusSymbolPointSize,
                                                        weight: .regular, scale: .medium)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)?
            .withSymbolConfiguration(configuration)
        image?.isTemplate = true
        return image
    }

    // 状态栏按钮可能随桌面背景变色。每次展开时以应用外观为准，包含路由子菜单。
    static func applyAppearance(_ appearance: NSAppearance, to menu: NSMenu) {
        menu.appearance = appearance
        for item in menu.items {
            if let submenu = item.submenu { applyAppearance(appearance, to: submenu) }
        }
    }

    @objc private func pressed(_ button: NSStatusBarButton) {
        guard let menu else { return }
        let timestamp: TimeInterval
        if let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .rightMouseDown {
            timestamp = event.timestamp
        } else {
            timestamp = ProcessInfo.processInfo.systemUptime
        }
        switch state.press(at: timestamp) {
        case .consume: return
        case .cancel: menu.cancelTrackingWithoutAnimation(); return
        case .pass: break
        }
        state.opened()
        button.highlight(true)
        defer {
            state.closed(at: ProcessInfo.processInfo.systemUptime)
            button.highlight(false)
        }
        menu.update()
        Self.applyAppearance(NSApp.effectiveAppearance, to: menu)
        let y = button.isFlipped ? button.bounds.maxY : button.bounds.minY
        menu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: y), in: button)
    }
}
