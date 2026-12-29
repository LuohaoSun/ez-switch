import AppKit
import SwiftUI

private struct SettingsPageActiveKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var settingsPageActive: Bool {
        get { self[SettingsPageActiveKey.self] }
        set { self[SettingsPageActiveKey.self] = newValue }
    }
}

struct NativeSettingsSplit<Sidebar: View, Detail: View>: NSViewControllerRepresentable {
    @Binding var isSidebarVisible: Bool
    let section: SettingsSection
    let storeID: ObjectIdentifier
    let sidebar: Sidebar
    let detail: Detail

    func makeNSViewController(context: Context) -> SettingsSplitContainerViewController<Sidebar, Detail> {
        SettingsSplitContainerViewController(isSidebarVisible: $isSidebarVisible,
                                             section: section, storeID: storeID, sidebar: sidebar,
                                             detail: detail)
    }

    func updateNSViewController(_ controller: SettingsSplitContainerViewController<Sidebar, Detail>,
                                context: Context) {
        controller.sidebarHost.rootView = sidebar
        controller.pages.show(section, storeID: storeID, detail: detail)
        controller.syncSidebarVisibility($isSidebarVisible)
    }
}

final class SettingsSplitContainerViewController<Sidebar: View, Detail: View>: NSViewController {
    let sidebarHost: NSHostingController<Sidebar>
    let pages = SettingsPageContainer<Detail>()

    private let splitViewController = NSSplitViewController()
    private let sidebarItem: NSSplitViewItem
    private let detailItem: NSSplitViewItem

    private var sidebarVisibility: Binding<Bool>
    private var collapseObservation: NSKeyValueObservation?
    private var didPlaceInitialPosition = false

    init(isSidebarVisible: Binding<Bool>, section: SettingsSection, storeID: ObjectIdentifier, sidebar: Sidebar, detail: Detail) {
        self.sidebarVisibility = isSidebarVisible

        let sidebarHost = NSHostingController(rootView: sidebar)
        // 内容不发布固有尺寸，避免撑大外层 split 与窗口。
        sidebarHost.sizingOptions = []
        if #available(macOS 14.0, *) {
            sidebarHost.sceneBridgingOptions = []
        }
        self.sidebarHost = sidebarHost
        pages.show(section, storeID: storeID, detail: detail)

        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarHost)
        sidebarItem.minimumThickness = 185
        sidebarItem.maximumThickness = 250
        // 品牌头需要贴到统一标题栏下方，保持侧栏全高原生材质。
        sidebarItem.allowsFullHeightLayout = true
        sidebarItem.canCollapse = true
        sidebarItem.canCollapseFromWindowResize = false
        sidebarItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView  // 折叠时保持 split 固定几何
        sidebarItem.holdingPriority = NSLayoutConstraint.Priority(450)

        let detailItem = NSSplitViewItem(viewController: pages)
        detailItem.minimumThickness = 640
        detailItem.holdingPriority = .defaultLow
        if #available(macOS 26.0, *) {
            detailItem.automaticallyAdjustsSafeAreaInsets = true
        }
        self.sidebarItem = sidebarItem
        self.detailItem = detailItem

        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = SettingsSplitContainerView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        splitViewController.splitView.isVertical = true
        splitViewController.splitView.dividerStyle = .thin
        splitViewController.addSplitViewItem(sidebarItem)
        splitViewController.addSplitViewItem(detailItem)

        addChild(splitViewController)
        let splitView = splitViewController.view
        splitView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(splitView)
        NSLayoutConstraint.activate([
            splitView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            splitView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            splitView.topAnchor.constraint(equalTo: view.topAnchor),
            splitView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        // 原生折叠（分隔条/菜单）异步回写，避免在 SwiftUI 更新中改状态。
        collapseObservation = sidebarItem.observe(\.isCollapsed, options: [.new]) { [weak self] item, _ in
            let visible = !item.isCollapsed
            DispatchQueue.main.async {
                guard let self, self.sidebarVisibility.wrappedValue != visible else { return }
                self.sidebarVisibility.wrappedValue = visible
            }
        }

        applySidebarVisibility(animated: false)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard !didPlaceInitialPosition else { return }
        let splitView = splitViewController.splitView
        let divider = splitView.dividerThickness
        let required = sidebarItem.minimumThickness + detailItem.minimumThickness + divider
        guard splitView.bounds.width >= required else { return }
        didPlaceInitialPosition = true
        let ideal = min(205, splitView.bounds.width - detailItem.minimumThickness - divider)
        splitView.setPosition(ideal, ofDividerAt: 0)
    }

    func syncSidebarVisibility(_ binding: Binding<Bool>) {
        sidebarVisibility = binding
        applySidebarVisibility(animated: true)
    }

    private func applySidebarVisibility(animated: Bool) {
        let collapsed = !sidebarVisibility.wrappedValue
        guard sidebarItem.isCollapsed != collapsed else { return }
        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            sidebarItem.animator().isCollapsed = collapsed
        } else {
            sidebarItem.isCollapsed = collapsed
        }
    }
}

/// 每个窗口只创建访问过的页面。缓存宿主移出视图层级后，SwiftUI 场景仍会保留它的工具栏。
/// 页面须用 settingsPageActive 控制工具栏和搜索框，窗口标题统一由 SettingsView 提供。
final class SettingsPageContainer<Content: View>: NSViewController {
    private final class Visibility: ObservableObject {
        @Published var active = true
    }

    private struct Page: View {
        let content: Content
        @ObservedObject var visibility: Visibility
        var body: some View { content.environment(\.settingsPageActive, visibility.active) }
    }

    private var cache: [SettingsSection: NSHostingController<Page>] = [:]
    private var selected: SettingsSection?
    private var store: ObjectIdentifier?
    private var pressure: DispatchSourceMemoryPressure?

    override func loadView() {
        view = SettingsSplitContainerView()
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in self?.discardInactivePages() }
        source.resume()
        pressure = source
    }

    deinit { pressure?.cancel() }

    func discardInactivePages() { cache = cache.filter { $0.key == selected } }

    func show(_ section: SettingsSection, storeID: ObjectIdentifier, detail: Content) {
        guard selected != section || store != storeID else { return }
        if let selected, let old = cache[selected] {
            old.rootView.visibility.active = false
            old.view.removeFromSuperview()
            old.removeFromParent()
        }
        if store != storeID { cache.removeAll(); store = storeID }
        selected = section
        let host: NSHostingController<Page>
        if let cached = cache[section] {
            host = cached
            host.rootView.visibility.active = true
        } else {
            host = NSHostingController(rootView: Page(content: detail, visibility: Visibility()))
            host.sizingOptions = []
            if #available(macOS 14.0, *) { host.sceneBridgingOptions = .toolbars }
            cache[section] = host
        }
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.width, .height]
        view.addSubview(host.view)
    }
}

private final class SettingsSplitContainerView: NSView {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}
