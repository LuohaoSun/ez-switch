import SwiftUI
import AppKit

// 液态玻璃：系统 chrome（标题栏 / 工具栏 / 侧栏）由 SDK 27 链接 + navigationTitle/标准 toolbar
// 自动生效。可以放心用官方 .buttonStyle(.glass)（HIG 推荐用按钮样式而非自绘玻璃）；
// 但 backgroundExtensionEffect() 绝不能加在 List 上——官方语义是把该视图镜像复制到四周再模糊裁剪，
// 加在内容列表上会让行渲染错乱（实测：行文字空白、单元格错位）。

extension View {
    /// 工具栏按钮玻璃样式（macOS 26+ 才有）；低版本原样返回
    @ViewBuilder
    func glassButtonIfAvailable() -> some View {
        if #available(macOS 26.0, *) {
            self.buttonStyle(.glass)
        } else {
            self
        }
    }

}

/// LSUIElement app 即使装了 NSApp.mainMenu，只要保持 .accessory，窗口成为 key 后
/// macOS 左上角菜单栏仍可能归上一个应用。这里只在 app 窗口可见时切到 .regular，
/// 全部窗口关闭后恢复 .accessory，避免长期占 Dock。
@MainActor
private final class WindowActivationController: NSObject {
    static let shared = WindowActivationController()

    private struct WeakWindow {
        weak var value: NSWindow?
    }

    private var registered: [ObjectIdentifier: WeakWindow] = [:]

    private override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(windowDidBecomeKey(_:)),
                           name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(windowWillClose(_:)),
                           name: NSWindow.willCloseNotification, object: nil)
    }

    func register(_ window: NSWindow?) {
        prune()
        guard let window else { return }
        registered[ObjectIdentifier(window)] = WeakWindow(value: window)
        if window.isKeyWindow { activate(window) }
    }

    private func isRegistered(_ window: NSWindow) -> Bool {
        registered[ObjectIdentifier(window)]?.value === window
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, isRegistered(window) else { return }
        activate(window)
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, isRegistered(window) else { return }
        registered.removeValue(forKey: ObjectIdentifier(window))
        DispatchQueue.main.async { [weak self] in self?.restoreAccessoryIfNeeded() }
    }

    private func activate(_ window: NSWindow) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func restoreAccessoryIfNeeded() {
        prune()
        if registered.isEmpty { NSApp.setActivationPolicy(.accessory) }
    }

    private func prune() {
        registered = registered.filter { $0.value.value != nil }
    }
}

private final class WindowActivationProbe: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in
            WindowActivationController.shared.register(self?.window)
        }
    }
}

/// 挂到每个 SwiftUI Window 的根视图；窗口出现时激活并置于最前，同时让菜单栏归属本 app。
struct WindowActivator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        WindowActivationProbe(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - 设置窗口骨架

enum SettingsSection: Hashable {
    case models, remotes, activity, usage, performance, quota, extensions, general

    var title: String {
        switch self {
        case .models, .remotes: return "供应商与路由"
        case .activity: return "活动"
        case .usage: return "用量"
        case .performance: return "性能"
        case .quota: return "额度"
        case .extensions: return "扩展"
        case .general: return "通用"
        }
    }
}

/// 侧栏当前页。不用 `@State`（本机只有 CommandLineTools，没有 SwiftUIMacros 插件，
/// `@State` 宏展开会报 "plugin for module 'SwiftUIMacros' not found"）。
@MainActor
final class SettingsNav: ObservableObject {
    @Published var section: SettingsSection = .models
    @Published var sidebarVisible = true
}

struct SettingsView: View {
    // 子页面自行观察配置；外层只转发对象，避免每次排序都更新整个设置宿主。
    let store: ConfigStore
    @ObservedObject var nav: SettingsNav

    var body: some View {
        Group {
            if #available(macOS 14.0, *) {
                NativeSettingsSplit(isSidebarVisible: $nav.sidebarVisible,
                                    section: nav.section == .remotes ? .models : nav.section,
                                    storeID: ObjectIdentifier(store),
                                    sidebar: sidebar,
                                    detail: detail)
                // 侧栏材质延伸到窗口顶部。右侧正文在自己的安全区内裁剪。
                .ignoresSafeArea(.container, edges: .top)
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        Button {
                            nav.sidebarVisible.toggle()
                        } label: {
                            Label(nav.sidebarVisible ? "隐藏侧栏" : "显示侧栏", systemImage: "sidebar.left")
                        }
                        .help(nav.sidebarVisible ? "隐藏侧栏" : "显示侧栏")
                        .accessibilityLabel(nav.sidebarVisible ? "隐藏侧栏" : "显示侧栏")
                        .keyboardShortcut("s", modifiers: [.command, .control])
                    }
                }
            } else {
                NavigationSplitView(columnVisibility: columnVisibility) {
                    sidebar
                } detail: {
                    detail
                }
                .navigationSplitViewStyle(.automatic)
            }
        }
        .navigationTitle(nav.section.title)
        .toolbarBackground(.hidden, for: .windowToolbar)
        .background(WindowActivator().frame(width: 0, height: 0))
        .frame(minWidth: 1000, minHeight: 640)
    }

    private var sidebar: some View {
        List(selection: Binding<SettingsSection?>(
            get: { nav.section },
            set: { if let section = $0 { nav.section = section } }
        )) {
            Section("工作区") {
                destination(.models, "arrow.triangle.branch")
            }
            Section("监控") {
                destination(.activity, "waveform.path.ecg")
                destination(.usage, "chart.bar.xaxis")
                destination(.performance, "speedometer")
                destination(.quota, "chart.pie")
            }
            Section("系统") {
                destination(.extensions, "puzzlepiece.extension")
                destination(.general, "gearshape")
            }
        }
        .listStyle(.sidebar)
        .environment(\.defaultMinListRowHeight, 36)
        .tint(AppDesign.brand)
        .safeAreaInset(edge: .top, spacing: 0) { brandHeader }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // 只有这个小块观察 store，服务状态变化不会触发整个设置宿主刷新。
            SettingsSidebarServiceStatus(store: store) { nav.section = .general }
        }
    }

    private func destination(_ section: SettingsSection, _ symbol: String) -> some View {
        Label {
            Text(section.title).font(.system(size: 13, weight: nav.section == section ? .semibold : .regular))
        } icon: {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium))
                .symbolVariant(nav.section == section ? .fill : .none)
                .foregroundStyle(nav.section == section ? Color.primary : AppDesign.brand)
                .frame(width: 18)
        }
        .frame(minHeight: 30)
        .tag(section)
    }

    /// 侧栏品牌头：真实应用图标 + 名称 + 版本，跟随原生侧栏材质，不加彩色底座或渐变。
    private var brandHeader: some View {
        HStack(spacing: 10) {
            if let icon = appIcon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 32, height: 32)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(AppDesign.brand)
                    .frame(width: 32, height: 32)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("EZ Switch")
                    .font(.system(size: 14, weight: .semibold))
                Text(versionText)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 10)
        .accessibilityElement(children: .combine)
    }

    private var appIcon: NSImage? {
        NSImage(named: NSImage.applicationIconName) ?? NSApplication.shared.applicationIconImage
    }

    private var versionText: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return short.map { "版本 \($0)" } ?? "开发版"
    }

    @ViewBuilder
    private var detail: some View {
        VStack(spacing: 0) {
            SettingsConfigWarning(store: store)
            detailContent
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .background(AppDesign.canvas.ignoresSafeArea(.container, edges: .top))
        .tint(AppDesign.brand)
    }

    @ViewBuilder
    private var detailContent: some View {
        switch nav.section {
        case .models, .remotes: RouteWorkspaceView(store: store)
        case .activity: LogWindowView(standalone: false)
        // 两个入口需独立身份，避免 StateObject 在页面之间复用。
        case .usage: UsageView(store: store.usageStore, initialSection: .usage).id(SettingsSection.usage)
        case .performance: UsageView(store: store.usageStore, initialSection: .performance).id(SettingsSection.performance)
        case .quota: QuotaPane(model: .shared)
        case .extensions: ExtensionsPane(store: store, onOpenSuppliers: { nav.section = .models })
        case .general: GeneralPane(store: store)
        }
    }

    private var columnVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { nav.sidebarVisible ? .all : .detailOnly },
            set: { nav.sidebarVisible = ($0 != .detailOnly) }
        )
    }
}

/// 单独观察配置错误，收到有效快照后提示随之消失。
struct SettingsConfigWarning: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject private var preferences = CorePreferences.shared

    static func guidance(for mode: CoreMode) -> String {
        mode == .local
            ? "请打开“通用”→“高级”→“配置文件”，点击“在 Finder 中显示”并修正文件。"
            : "请让托管核心的账户检查并修正配置文件。"
    }

    var body: some View {
        if let error = store.configLoadError {
            configLoadErrorBanner(error)
            Divider()
        }
    }

    private func configLoadErrorBanner(_ error: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(AppDesign.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text("无法读取配置").font(.callout)
                Text(error).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Text(Self.guidance(for: preferences.mode))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, AppDesign.Space.section)
        .padding(.vertical, 8)
        .background(AppDesign.warning.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: AppDesign.Radius.inset, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AppDesign.Radius.inset, style: .continuous)
                .strokeBorder(AppDesign.warning.opacity(0.22), lineWidth: 1)
        )
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }

}

// MARK: - 侧栏底部服务状态

/// 侧栏底部的本地服务摘要。独立持有观察，避免路由或配置变更刷新整页。
private struct SettingsSidebarServiceStatus: View {
    @ObservedObject var store: ConfigStore

    private var statusColor: Color {
        if store.serverError != nil { return AppDesign.danger }
        return store.runningPort == nil ? Color.secondary : AppDesign.success
    }

    let openSettings: () -> Void
    @ObservedObject private var preferences = CorePreferences.shared
    @StateObject private var feedback = CopyFeedback()

    @MainActor private final class CopyFeedback: ObservableObject {
        @Published var hovered = false
        @Published var copied = false
    }

    private var title: String {
        CoreStatusPresentation.make(mode: preferences.mode, connected: store.runningPort != nil,
                                    busy: false, message: "", failed: store.serverError != nil).title
    }

    var body: some View {
        HStack(spacing: 2) {
            Button(action: openSettings) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 7) {
                        Circle().fill(statusColor).frame(width: 7, height: 7)
                            .background(Circle().fill(statusColor.opacity(0.14)).padding(-3))
                        Text(title).font(.system(size: 12, weight: .semibold))
                    }
                    if let port = store.runningPort {
                        Text("127.0.0.1:\(String(port))")
                            .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                            .minimumScaleFactor(0.8)
                    }
                }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help(store.serverError ?? "打开核心设置")
            if store.runningPort != nil {
                Button {
                    copyText(store.connectionURL)
                    feedback.copied = true
                } label: {
                    Image(systemName: feedback.copied ? "checkmark" : "doc.on.doc")
                        .foregroundStyle(feedback.copied ? AppDesign.success : Color.secondary)
                        .opacity(feedback.hovered || feedback.copied ? 1 : 0.42)
                        .frame(width: 24, height: 28).contentShape(Rectangle())
                }.buttonStyle(.borderless).help("复制地址").accessibilityLabel("复制地址")
                .task(id: feedback.copied) {
                    guard feedback.copied else { return }
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    feedback.copied = false
                }
            }
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 15)
        .contentShape(Rectangle())
        .onHover { feedback.hovered = $0 }
    }
}

// MARK: - 模型页

/// 模型页的可变 UI 状态：当前打开的编辑 sheet 目标
@MainActor
final class ModelsPaneDraft: ObservableObject {
    @Published var target: FakeEditTarget?
    @Published var selection: UUID?
    @Published var deletion: FakeModel?
    @Published var confirmDelete = false
}

/// sheet(item:) 的目标；新增时 id 固定为 "new"
struct FakeEditTarget: Identifiable {
    let fake: FakeModel?
    var id: String { fake?.id.uuidString ?? "new" }
}

struct ModelsPane: View {
    @ObservedObject var store: ConfigStore
    @StateObject private var ui = ModelsPaneDraft()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ServiceSummary(store: store).padding(.horizontal, 24).padding(.top, 20)
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("路由").font(.title2.bold())
                    Text("客户端使用固定的路由 ID，可随时切换供应商模型。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(store.config.fakes.count) 条路由").font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal, 24)
            List(selection: $ui.selection) {
                if store.config.fakes.isEmpty {
                    EmptyState(title: "添加第一条路由", detail: "先添加供应商模型，再为客户端设置路由 ID。", symbol: "arrow.triangle.branch")
                }
                ForEach(store.config.fakes) { fake in routeRow(fake) }
                    .onMove { offsets, destination in
                        let sources = offsets.map { store.config.fakes[$0].id }
                        let target = destination < store.config.fakes.count
                            ? store.config.fakes[destination].id : nil
                        store.moveFakes(sources: sources, before: target)
                    }
            }
            .listStyle(.inset)
            .onDeleteCommand { requestDelete() }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    if let fake = selectedFake { ui.target = FakeEditTarget(fake: fake) }
                } label: { Label(RouteCopy.editID, systemImage: "pencil") }
                .disabled(selectedFake == nil).help(RouteCopy.editID)
                Button { requestDelete() } label: { Label("删除路由", systemImage: "trash") }
                    .disabled(selectedFake == nil).help("删除选中的路由")
                Button { ui.target = FakeEditTarget(fake: nil) } label: {
                    Label("添加路由", systemImage: "plus")
                }
            }
        }
        .sheet(item: $ui.target) { target in
            FakeEditSheet(store: store, source: target.fake).id(target.id)
        }
        .alert(RouteCopy.deleteTitle, isPresented: $ui.confirmDelete) {
            Button("取消", role: .cancel) { ui.deletion = nil }
            Button("删除", role: .destructive) {
                if let fake = ui.deletion { store.removeFake(id: fake.id) }
                ui.selection = nil
                ui.deletion = nil
            }
        } message: {
            Text(RouteCopy.deleteMessage(routeID: ui.deletion?.fakeModelID))
        }
    }

    private var selectedFake: FakeModel? {
        store.config.fakes.first { $0.id == ui.selection }
    }

    private func requestDelete() {
        guard let fake = selectedFake else { return }
        ui.deletion = fake
        ui.confirmDelete = true
    }

    private func routeRow(_ fake: FakeModel) -> some View {
        let remote = store.routeRemote(fake)
        return HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                .help("拖动排序，也可右键上移或下移")
            Text(fake.fakeModelID).font(.system(.body, design: .monospaced).weight(.medium))
                .lineLimit(1).truncationMode(.middle).help(fake.fakeModelID)
                .frame(maxWidth: 150, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            Button { copyText(fake.fakeModelID) } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless).help(RouteCopy.copyID).accessibilityLabel(RouteCopy.copyID)
            Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary)
                Menu {
                    Button("未绑定") { store.setRoute(fakeID: fake.id, remoteID: nil) }
                    ForEach(store.groupedRemotes()) { group in
                        if !group.modelRemotes.isEmpty {
                            Section(group.provider) {
                                ForEach(group.modelRemotes) { target in
                                    Button((fake.remoteID == target.id ? "✓ " : "") + target.routeLabel) {
                                        store.setRoute(fakeID: fake.id, remoteID: target.id)
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    Text(remote?.routeLabel ?? "选择目标模型")
                        .font(.callout).lineLimit(1).truncationMode(.middle)
                }
                .menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
                .help(remote?.routeLabel ?? "选择目标模型")
            Spacer(minLength: 8)
            StatusLabel(title: remote == nil ? "未绑定" : remote!.needsCredentials ? ProviderModelCopy.pendingCredentials : "已绑定",
                        warning: remote == nil || remote?.needsCredentials == true)

        }
        .modifier(NativeListRow())
        .tag(fake.id)
        .contextMenu {
            Button(RouteCopy.editID + "…") { ui.target = FakeEditTarget(fake: fake) }
            Button(RouteCopy.copyID) { copyText(fake.fakeModelID) }
            Divider()
            Button("上移") { store.nudgeFake(id: fake.id, by: -1) }
            Button("下移") { store.nudgeFake(id: fake.id, by: 1) }
            Divider()
            Button("删除…", role: .destructive) {
                ui.selection = fake.id
                requestDelete()
            }
        }
    }
}

// MARK: - fake 编辑 sheet

@MainActor
final class FakeEditDraft: ObservableObject {
    @Published var modelID: String
    @Published var remoteID: UUID?
    @Published var confirmDelete = false
    @Published var modelTouched = false

    init(source: FakeModel?) {
        modelID = source?.fakeModelID ?? ""
        remoteID = source?.remoteID
    }
}

struct FakeEditSheet: View {
    @ObservedObject var store: ConfigStore
    let source: FakeModel?

    @StateObject private var draft: FakeEditDraft
    @Environment(\.dismiss) private var dismiss

    init(store: ConfigStore, source: FakeModel?) {
        self.store = store
        self.source = source
        _draft = StateObject(wrappedValue: FakeEditDraft(source: source))
    }

    var body: some View {
        VStack(spacing: 0) {
            ProviderSheetHeader(title: source == nil ? "添加路由" : RouteCopy.editID,
                                subtitle: RouteCopy.sheetSubtitle,
                                symbol: "arrow.triangle.branch")
            Form {
                Section {
                    TextField(RouteCopy.fieldTitle, text: $draft.modelID)
                        .font(.system(.body, design: .monospaced))
                } footer: {
                    VStack(alignment: .leading, spacing: 2) {
                        if draft.modelTouched, let error = errorText {
                            ProviderFormNote(error, tone: .danger)
                        }
                        ProviderFormNote("在“供应商与路由”中拖动模型，可添加候选模型或调整自动切换顺序。")
                    }
                }
            }
            .providerSheetForm()
            .onChange(of: draft.modelID) { _ in draft.modelTouched = true }
            footer
        }
        .providerSheetFrame(width: ProviderSheetLayout.compactWidth, height: 230)
        .alert(Text(RouteCopy.deleteTitle), isPresented: $draft.confirmDelete) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                if let src = source { store.removeFake(id: src.id) }
                dismiss()
            }
        } message: {
            // 与路由工作区里的删除确认同一套文案（`RouteCopy`）。
            Text(verbatim: RouteCopy.deleteMessage(routeID: source?.fakeModelID))
        }
    }

    private var footer: some View {
        ProviderSheetFooter(leading: {
            if source != nil {
                Button("删除") { draft.confirmDelete = true }
                    .foregroundStyle(AppDesign.danger)
            }
        }, trailing: {
            Button("取消") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("保存") { save() }
                .providerPrimaryAction()
                .disabled(errorText != nil)
        })
    }

    /// 即时校验（红字）；nil = 可以保存
    private var errorText: String? {
        RouteCopy.validationError(
            draft.modelID,
            others: store.config.fakes.filter { $0.id != source?.id }.map(\.fakeModelID))
    }

    private func save() {
        if let src = source {
            if let err = store.updateFake(id: src.id, fakeModelID: draft.modelID,
                                          remoteID: draft.remoteID) {
                // 兜底：理论上 errorText 已经拦住了
                Log.shared.log("fake: 保存被拒绝 — \(err)")
                return
            }
        } else if !store.addFake(fakeModelID: draft.modelID, remoteID: draft.remoteID) {
            return
        }
        dismiss()
    }
}
