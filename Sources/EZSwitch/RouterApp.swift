import SwiftUI
import AppKit
import Carbon

private enum AppBrand {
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
        window.titlebarSeparatorStyle = .line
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
        if #available(macOS 15, *) { mainStatus.start(store: .shared) }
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

@MainActor public func runFrontend() { RouterApp.main() }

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

struct RouterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = ConfigStore.shared

    init() {
        NSApplication.shared.setActivationPolicy(.accessory)
        CoreFrontend.start()
    }

    private var legacyMenu: Bool {
        if #available(macOS 15, *) { return false }
        return true
    }

    var body: some Scene {
        MenuBarExtra(isInserted: .constant(legacyMenu)) {
            MenuView(store: store)
        } label: {
            MenuBarLabel(store: store)
        }
        .menuBarExtraStyle(.menu)

        if #available(macOS 15, *) { PanelScene(store: store) }
        activityScene
    }

    private var activityScene: some Scene {
        Window("活动", id: "logs") {
            // 请求表 11 列常驻：窗口窄于最小宽度会把右侧的性能列裁掉，所以这里给出最小宽度。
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
        alert.informativeText = "点击菜单栏中的箭头图标可切换路由；选择“EZ Switch 面板…”可管理模型、供应商和服务端口。"
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}

/// 主图标由 AppKit 管理时，直接从窗口场景取得 SwiftUI 的开窗动作。
@available(macOS 15, *)
private struct PanelScene: Scene {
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

/// macOS 13–14 保留原先的菜单场景，避免登录启动时自动弹出活动窗口。
private struct MenuBarLabel: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject private var updater = UpdateChecker.shared

    var body: some View {
        Image(systemName: store.serverError != nil ? "exclamationmark.triangle" : store.runningPort == nil ? "network.slash" : updater.availableRelease != nil ? "arrow.down.circle" : "arrow.triangle.branch")
            .accessibilityLabel(updater.availableRelease.map { "\(store.serviceTitle)，新版本 \($0.version) 可用" } ?? store.serviceTitle)
    }
}

struct PanelMenuButton: View {
    let running: Bool
    let failed: Bool
    let action: () -> Void

    private var status: String { failed ? "启动失败" : running ? "服务运行中" : "服务未运行" }
    private var panelTitle: Text {
        var indicator = AttributedString(failed ? "启动失败" : running ? "•" : "未运行")
        indicator.foregroundColor = failed ? .red : running ? .green : .secondary
        return Text("EZ Switch 面板…  ") + Text(indicator)
    }

    var body: some View {
        Button(action: action) {
            Label { panelTitle } icon: { Image(systemName: "gearshape") }
        }
        .help(status)
        .accessibilityLabel("EZ Switch 面板，\(status)")
    }
}

struct MenuView: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject private var updater = UpdateChecker.shared

    var body: some View {
        PanelMenuButton(running: store.runningPort != nil, failed: store.serverError != nil) {
            AppWindowCoordinator.shared.showSettings(store: store)
        }
        if let err = store.serverError {
            Text("⚠️ \(err)")
        }

        if let release = updater.availableRelease {
            Button("新版本 \(release.version) 可用…") {
                AppWindowCoordinator.shared.showSettings(store: store, section: .general)
            }
        }

        Divider()

        ForEach(store.config.fakes) { fake in
            Menu {
                let candidates = fake.orderedRemoteIDs.compactMap { id in
                    store.config.remotes.first { $0.id == id }
                }
                if candidates.isEmpty {
                    Text("未添加模型，请在面板中拖入")
                } else {
                    ForEach(candidates) { remote in
                        Toggle(isOn: Binding(
                            get: { store.router.activeRemoteID(fakeID: fake.id) == remote.id },
                            set: { isOn in
                                if isOn { store.selectRouteModel(fakeID: fake.id, remoteID: remote.id) }
                            }
                        )) {
                            Text(remote.routeLabel)
                        }
                    }
                }
            } label: {
                // 原生菜单标签不承载 TimelineView 的定时更新。
                Text(fake.fakeModelID)
                    + Text(gray("  " + menuRouteLabel(fake)))
            }
        }

        Divider()

        Button("退出 \(AppBrand.name)") {
            NSApplication.shared.terminate(nil)
        }
    }

    private func menuRouteLabel(_ fake: FakeModel) -> String {
        let activeID = store.router.activeRemoteID(fakeID: fake.id)
        return store.config.remotes.first(where: { $0.id == activeID })?.routeLabel ?? "未绑定"
    }

    /// 菜单项文本的灰色部分（menu 里 AttributedString 的颜色才能保留）
    private func gray(_ s: String) -> AttributedString {
        var a = AttributedString(s)
        a.foregroundColor = .secondary
        return a
    }
}
