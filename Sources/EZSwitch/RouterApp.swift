import SwiftUI
import AppKit
import Carbon

enum AppBrand {
    static var name: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "EZ Switch"
    }
}

enum AppLaunchContext {
    static func shouldShowPanel(for event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventClass == kCoreEventClass, event.eventID == kAEOpenApplication else {
            return true
        }
        return event.paramDescriptor(forKeyword: keyAELaunchedAsLogInItem) == nil &&
            event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue != keyAELaunchedAsLogInItem
    }
}

@MainActor
final class AppWindowCoordinator {
    static let shared = AppWindowCoordinator()

    private var settingsWindow: NSWindow?
    let settingsNav = SettingsNav()
    private var openWindow: OpenWindowAction?
    private var pendingPresentation = false

    func register(_ action: OpenWindowAction) {
        openWindow = action
        if pendingPresentation {
            pendingPresentation = false
            DispatchQueue.main.async { self.showSettings(store: .shared) }
        }
    }

    func showSettings(store: ConfigStore, section: SettingsSection? = nil) {
        if let section { settingsNav.section = section }
        if #available(macOS 15, *) {
            guard let openWindow else {
                pendingPresentation = true
                return
            }
            DispatchQueue.main.async {
                NSApp.setActivationPolicy(.regular)
                openWindow(id: "settings")
                NSApp.activate(ignoringOtherApps: true)
            }
            return
        }
        // macOS 13–14 cannot suppress a Window scene on login-item launch.
        if let settingsWindow {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            settingsWindow.makeKeyAndOrderFront(nil)
            return
        }

        // 隔离预览探针只挂在设置窗口；活动/日志窗口不参与预览尺寸调整。
        let rootView = CorePanel { [settingsNav] in SettingsView(store: store, nav: settingsNav) }
            .background(PreviewAppearanceProbe().frame(width: 0, height: 0))
        let hosting = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hosting)
        window.title = AppBrand.name
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.backgroundColor = NSColor(AppDesign.canvas)
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 1120, height: 760))
        window.minSize = NSSize(width: 1000, height: 640)
        window.isReleasedWhenClosed = false
        window.center()
        settingsWindow = window

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    private let mainStatus = MainStatusItem()

    func applicationDidFinishLaunching(_ notification: Notification) {
        mainStatus.start(store: .shared)
        // 额度监控由已选供应商驱动；先注册观察，保证设置页与主菜单入口使用同一份快照。
        QuotaMonitor.shared.observe(.shared)
        // 菜单栏扩展只在 AppKit 完成启动后注册，与设置窗口和 Core 连接无关。
        ExtensionRuntime.shared.start(in: .shared)
        UpdateChecker.shared.startAutomaticChecks()
        AutoFallbackNotificationService.shared.activate()
        if !CorePreferences.shared.hasChosenMode || AppLaunchContext.shouldShowPanel(for: NSAppleEventManager.shared().currentAppleEvent) {
            AppWindowCoordinator.shared.showSettings(store: ConfigStore.shared)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let sync = ConfigStore.shared.coreSync, sync.hasPendingWrites else { return .terminateNow }
        Task {
            await sync.waitUntilIdle()
            sender.reply(toApplicationShouldTerminate: ConfigStore.shared.configSaveError == nil)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        CoreFrontendBootstrap.current?.shutdown()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        AutoFallbackNotificationService.shared.activate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        AppWindowCoordinator.shared.showSettings(store: ConfigStore.shared)
        return true
    }
}

@MainActor public func runFrontend() {
    // 新系统只创建原生主菜单，避免隐藏的 SwiftUI 菜单保存临时 Item-N 的隐藏状态。
    if #available(macOS 15, *) { RouterApp<PanelScene>.main() }
    else { RouterApp<LegacyMenuScene>.main() }
}

private struct CorePanel<Content: View>: View {
    @ObservedObject private var preferences = CorePreferences.shared
    @ObservedObject private var session = CoreSession.shared
    @ViewBuilder let content: () -> Content
    var body: some View {
        Group {
            if !preferences.hasChosenMode { CoreWelcomeView() }
            else if session.connected { content() }
            else if session.busy {
                ProgressView("正在准备 EZ Switch…")
                    .frame(minWidth: 640, maxWidth: .infinity, minHeight: 520, maxHeight: .infinity)
                    .background(AppDesign.canvas)
            }
            else { CoreWaitingView().frame(minWidth: 640, minHeight: 520) }
        }
    }
}

private protocol FrontendScene: Scene {
    init(store: ConfigStore)
}

private struct LegacyMenuScene: FrontendScene {
    let store: ConfigStore

    var body: some Scene {
        // macOS 13–14 无法抑制登录启动时首个 Window 场景，也不能使用 macOS 15 的
        // PanelScene。这里只放一个不产生窗口和菜单栏图标的 Settings 场景占位；
        // 菜单栏主图标与弹窗统一由 AppDelegate 中的 MainStatusItem 管理，
        // 菜单栏上只会有主图标和可选的 Token 监控。
        Settings { EmptyView() }
    }
}

private struct RouterApp<MainScene: FrontendScene>: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = ConfigStore.shared

    init() {
        NSApplication.shared.setActivationPolicy(.accessory)
        CoreFrontend.start()
    }

    var body: some Scene {
        MainScene(store: store)
        activityScene
    }

    private var activityScene: some Scene {
        Window("活动", id: "logs") {
            // 最小宽度由请求表的常驻列决定。
            LogWindowView()
                .frame(minWidth: LogWindowView.minimumWidth)
        }
        .defaultSize(width: 860, height: 420)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("关于 \(AppBrand.name)") {
                    NSApplication.shared.orderFrontStandardAboutPanel(nil)
                }
            }
            CommandGroup(replacing: .appSettings) {
                Button("EZ Switch 面板…") {
                    AppWindowCoordinator.shared.showSettings(store: store)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .help) {
                Button("\(AppBrand.name) 帮助") {
                    showHelp()
                }
            }
        }
    }

    private func showHelp() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = AppBrand.name
        alert.informativeText = "点击菜单栏中的分支图标可切换路由；选择“EZ Switch 面板…”可管理模型、供应商和核心端口。"
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}

/// 主图标由 AppKit 管理时，直接从窗口场景取得 SwiftUI 的开窗动作。
@available(macOS 15, *)
private struct PanelScene: FrontendScene {
    let store: ConfigStore
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        let _ = AppWindowCoordinator.shared.register(openWindow)
        Window(AppBrand.name, id: "settings") {
            CorePanel { SettingsView(store: store, nav: AppWindowCoordinator.shared.settingsNav) }
                .background(PreviewAppearanceProbe().frame(width: 0, height: 0))
        }
        .defaultSize(width: 1120, height: 760)
        .windowResizability(.contentMinSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
    }
}

/// 菜单与状态栏图标共用的展示规则：同一状态只映射一次，长文本统一截断（全称放进提示）。
enum MenuPresentation {
    /// 状态栏图标统一磅值与比例，不同符号的视觉大小一致。
    static let statusSymbolPointSize: CGFloat = 14
    /// 各类菜单文本的显示宽度上限（中日韩与全角字符按 2 列计）。
    static let routeNameLimit = 20
    static let currentRouteLimit = 28
    static let candidateLimit = 44
    static let errorLimit = 44

    struct RouteSection: Identifiable {
        let id: String?
        let title: String
        let routes: [FakeModel]
    }

    /// 组顺序跟随面板，组内保留路由顺序。菜单只列可操作的路由，跳过空组。
    static func routeSections(_ routes: [FakeModel], groups: [OrganizationGroup],
                              groupID: (String) -> String?) -> [RouteSection] {
        WorkspaceSection.partition(routes, groups: groups) { groupID($0.id.uuidString) }
            .compactMap { section in
                guard !section.items.isEmpty else { return nil }
                let title = section.group?.name ?? (groups.isEmpty ? "路由" : "未分组")
                return RouteSection(id: section.id, title: title, routes: section.items)
            }
    }

    static func statusSymbol(failed: Bool, running: Bool, updateAvailable: Bool) -> String {
        if failed { return "exclamationmark.triangle" }
        if !running { return "network.slash" }
        return updateAvailable ? "arrow.down.circle" : "arrow.triangle.branch"
    }

    /// 与设置页核心卡片同一套用语：本机托管“运行中 / 未运行”，连接已有“已连接 / 未连接”，
    /// 异常单独为“启动失败”，不与正常的未运行混用。
    static func statusText(failed: Bool, running: Bool, mode: CoreMode = .local) -> String {
        if failed { return "启动失败" }
        switch (mode, running) {
        case (.local, true): return "运行中"
        case (.local, false): return "未运行"
        case (.connect, true): return "已连接"
        case (.connect, false): return "未连接"
        }
    }

    static func accessibilityLabel(failed: Bool, running: Bool, updateVersion: String?,
                                   mode: CoreMode = .local) -> String {
        var label = "\(AppBrand.name)，\(statusText(failed: failed, running: running, mode: mode))"
        if let updateVersion { label += "，新版本 \(updateVersion) 可用" }
        return label
    }

    enum TruncationEdge { case middle, end }

    /// 压成单行并按显示宽度截断。名称取中间省略（保留供应商开头与模型版本后缀），
    /// 错误信息取末尾省略（开头才是原因）。未超限时原样返回。
    static func truncated(_ text: String, limit: Int, edge: TruncationEdge = .middle) -> String {
        let flat = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let limit = max(limit, 2)
        guard columns(of: flat) > limit else { return flat }
        let budget = limit - 1   // 省略号占 1 列
        switch edge {
        case .end:
            return head(of: flat, columns: budget) + "…"
        case .middle:
            let front = (budget + 1) / 2
            return head(of: flat, columns: front) + "…" + tail(of: flat, columns: budget - front)
        }
    }

    static func columns(of text: String) -> Int {
        text.reduce(0) { $0 + columns($1) }
    }

    private static func columns(_ character: Character) -> Int {
        guard let scalar = character.unicodeScalars.first else { return 0 }
        switch scalar.value {
        case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE6F,
             0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1FAFF, 0x20000...0x3FFFD:
            return 2
        default:
            return 1
        }
    }

    private static func head(of text: String, columns budget: Int) -> String {
        var used = 0
        var result = ""
        for character in text {
            let width = columns(character)
            if used + width > budget { break }
            used += width
            result.append(character)
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    private static func tail(of text: String, columns budget: Int) -> String {
        var used = 0
        var characters: [Character] = []
        for character in text.reversed() {
            let width = columns(character)
            if used + width > budget { break }
            used += width
            characters.append(character)
        }
        return String(characters.reversed()).trimmingCharacters(in: .whitespaces)
    }
}
