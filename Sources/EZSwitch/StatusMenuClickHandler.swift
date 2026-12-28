import AppKit
import Combine
import SwiftUI

/// 主图标按钮有时会把同一次按下事件先后交给弹窗关闭与按钮动作。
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

/// 主图标统一由 AppKit 状态栏项管理，点击后以 SwiftUI 内容展示 transient 弹窗。
/// 同一套实现覆盖 macOS 13 及以上：主图标按状态切换 SF Symbol 模板图，状态文字与错误
/// 通过提示、无障碍文本和弹窗头部实时更新。
@MainActor
final class MainStatusItem: NSObject, NSPopoverDelegate {
    private var item: NSStatusItem?
    private let popover = NSPopover()
    private var state = StatusMenuClickState()
    private var subscription: AnyCancellable?
    private var store: ConfigStore?

    func start(store: ConfigStore) {
        guard item == nil else { return }
        self.store = store
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        item.autosaveName = "EZSwitch.Main"
        // 创建时先绑定稳定名称，再声明初始显示状态，避免继承旧占位菜单的临时编号偏好。
        item.isVisible = true
        guard let button = item.button else { return }
        button.imagePosition = .imageOnly
        button.target = self
        button.action = #selector(pressed(_:))
        button.sendAction(on: [.leftMouseDown, .rightMouseDown])

        popover.behavior = .transient
        popover.delegate = self
        popover.animates = false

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

    @objc private func pressed(_ button: NSStatusBarButton) {
        let timestamp: TimeInterval
        if let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .rightMouseDown {
            timestamp = event.timestamp
        } else {
            timestamp = ProcessInfo.processInfo.systemUptime
        }
        // transient 弹窗可能已先一步关闭同一次点击；此时按钮动作只负责保持关闭。
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        switch state.press(at: timestamp) {
        case .consume: return
        case .cancel: popover.performClose(nil); return
        case .pass: break
        }
        guard let store else { return }
        state.opened()
        show(store: store, from: button)
    }

    private func show(store: ConfigStore, from button: NSStatusBarButton) {
        // 状态栏按钮可能随桌面背景变色；弹窗每次展开都以应用当前外观为准。
        popover.appearance = NSApp.effectiveAppearance
        let root = MainMenuPopover(store: store) { [weak self] in
            self?.popover.performClose(nil)
        }
        popover.showMenuContent(root, below: button, sizingOptions: [.preferredContentSize])
        guard popover.isShown else {
            state.closed(at: ProcessInfo.processInfo.systemUptime)
            return
        }
        button.highlight(true)
        if let window = popover.contentViewController?.view.window {
            window.makeKey()
            Self.prepareInitialFocus(in: window, event: NSApp.currentEvent?.type)
        }
    }

    /// 鼠标打开时清除初始焦点，Tab 仍可逐项访问控件；键盘打开时保留系统初始焦点。
    static func prepareInitialFocus(in window: NSWindow, event: NSEvent.EventType?) {
        if event != .keyDown && event != .keyUp {
            window.makeFirstResponder(nil)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        state.closed(at: ProcessInfo.processInfo.systemUptime)
        item?.button?.highlight(false)
        // 每次打开都创建新的 SwiftUI 根视图，展开状态不跨弹窗保留。
        popover.contentViewController = nil
    }
}
