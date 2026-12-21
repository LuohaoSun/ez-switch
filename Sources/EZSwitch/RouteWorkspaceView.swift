import SwiftUI

private struct ProviderPresentation: ViewModifier {
    let compact: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if compact {
            content.padding(.horizontal, 4).padding(.vertical, 1)
        } else {
            content.padding(.horizontal, CollapsibleMetrics.cardInsetX)
                .padding(.vertical, CollapsibleMetrics.cardInsetTop)
                .ezsCardSurface()
        }
    }
}

/// 悬停只更新当前标题行，避免整个工作区重新筛选或重建模型表格。
private struct ProviderHeaderActions<Content: View>: View {
    let compact: Bool
    @ViewBuilder let content: (Bool) -> Content
    @StateObject private var hover = ProviderHoverState()
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    var body: some View {
        content(!compact || hover.isHovering || voiceOver)
            .providerHoverFill(outsetX: compact ? 4 : 6, outsetY: compact ? 1 : 3)
            .onHover { hover.isHovering = $0 }
    }
}

private enum WorkspaceSheet: Identifiable {
    case newProvider
    case copyProvider(String)
    case provider(String)
    case newModel(UUID)
    case route(UUID?)
    case catalog(String)

    var id: String {
        switch self {
        case .newProvider: return "new-provider"
        case .copyProvider(let name): return "copy-provider-\(name)"
        case .provider(let name): return "provider-\(name)"
        case .newModel(let id): return "new-model-\(id)"
        case .route(let id): return "route-\(id?.uuidString ?? "new")"
        case .catalog(let name): return "catalog-\(name)"
        }
    }
}

@MainActor
private final class WorkspaceDraft: ObservableObject {
    @Published var query = ""
    @Published var routeQuery = ""
    @Published var filter: ProviderFilter = .all
    private let preferences = WorkspacePreferences()
    @Published var favorites: Set<String> {
        didSet { preferences[.favorites] = favorites }
    }
    @Published var collapsedProviderGroups: Set<String> {
        didSet { preferences[.collapsedProviderGroups] = collapsedProviderGroups }
    }
    @Published var collapsedRouteGroups: Set<String> {
        didSet { preferences[.collapsedRouteGroups] = collapsedRouteGroups }
    }
    private var providerNames: [UUID: String] = [:]

    func reconcile(_ names: [UUID: String]) {
        guard !names.isEmpty else { return } // 等待 Core 初始快照。
        let updatedFavorites = ProviderBrowser.reconciled(favorites, previous: providerNames, current: names)
        let updatedCollapsed = ProviderBrowser.reconciled(collapsedProviders, previous: providerNames, current: names)
        if updatedFavorites != favorites { favorites = updatedFavorites }
        if updatedCollapsed != collapsedProviders { collapsedProviders = updatedCollapsed }
        providerNames = names
    }
    /// 已收起的供应商卡片。写入 `UserDefaults`：切换页面或重启应用后保持用户的展开/收起选择，
    /// 新增的供应商默认展开。
    @Published var collapsedProviders: Set<String> {
        didSet {
            guard collapsedProviders != oldValue else { return }
            collapsedStorage.save(collapsedProviders)
        }
    }
    private let collapsedStorage = CollapsedProviderStorage()
    @Published var collapsedRoutes: Set<UUID> {
        didSet { preferences[.collapsedRoutes] = Set(collapsedRoutes.map(\.uuidString)) }
    }
    @Published var sheet: WorkspaceSheet?
    @Published var providerToDelete: String?
    @Published var routeToDelete: UUID?
    @Published var remoteToDelete: UUID?
    /// 跨所有供应商卡片共享的单个选中模型；任一时刻最多一张卡片显示选中。
    @Published var selectedModelID: UUID?

    init() {
        collapsedProviders = collapsedStorage.load()
        favorites = preferences[.favorites]
        collapsedProviderGroups = preferences[.collapsedProviderGroups]
        collapsedRouteGroups = preferences[.collapsedRouteGroups]
        collapsedRoutes = Set(preferences[.collapsedRoutes].compactMap(UUID.init(uuidString:)))
    }
}

struct RouteWorkspaceView: View {
    @ObservedObject var store: ConfigStore
    /// 通用扩展状态信号：连接器连接变化时 revision 递增，据此重算供应商卡片不可用提示。
    @ObservedObject private var runtime = ExtensionRuntime.shared
    @StateObject private var ui = WorkspaceDraft()
    @AppStorage("workspace.compactProviders") private var compact = false
    @Environment(\.settingsPageActive) private var pageActive
    private var searching: Bool { !ProviderBrowser.normalized(ui.query).isEmpty }
    private var searchingRoutes: Bool { !ProviderBrowser.normalized(ui.routeQuery).isEmpty }
    private var providerNames: [UUID: String] {
        Dictionary(uniqueKeysWithValues: store.config.remotes.map { ($0.id, splitProviderModel($0.name).provider) })
    }
    private var providerSections: [WorkspaceSection<RemoteGroup>] {
        let active = ui.filter == .active ? store.config.fakes.compactMap { store.router.activeRemoteID(fakeID: $0.id) } : []
        let browser = ProviderBrowser(query: ui.query, filter: ui.filter, favorites: ui.favorites, active: Set(active))
        return browser.providers(store.groupedRemotes(), groups: store.groups(.provider),
                                 membership: { store.groupID(.provider, member: $0) }) { provider in
            provider.modelRemotes.isEmpty || unavailableConnector(provider) != nil || provider.remotes.contains {
                $0.source == .api && ($0.needsCredentials || ConfigStore.validateEndpoints($0.apiEndpoints) != nil)
            }
        }
    }
    private var remoteByID: [UUID: RemoteModel] {
        Dictionary(uniqueKeysWithValues: store.config.remotes.map { ($0.id, $0) })
    }
    /// 供应商名 → 品牌图标 key / 站点图标来源，按完整配置解析（搜索过滤不影响）。
    /// 供应商卡片、候选行、当前模型摘要与各 sheet 共用，同一供应商处处同图。
    private var iconCatalog: ProviderIconCatalog {
        ProviderIconCatalog(remotes: store.config.remotes)
    }
    /// 每个模型被多少条路由引用：供应商模型行据此显示“用于路由”标记。
    private var routeUsageCounts: [UUID: Int] {
        var counts: [UUID: Int] = [:]
        for fake in store.config.fakes {
            for id in fake.orderedRemoteIDs { counts[id, default: 0] += 1 }
        }
        return counts
    }
    /// 工作区共享选中只在模型仍存在时生效：模型被移除（删模型 / 删供应商 / 目录取消勾选）后自动清空。
    private var selectedModelID: UUID? {
        guard let id = ui.selectedModelID,
              store.config.remotes.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    var body: some View {
        let icons = iconCatalog
        NativeWorkspaceSplit(suppliers: supplierPanel(icons: icons).environment(\.settingsPageActive, pageActive),
                             routes: routePanel(icons: icons).environment(\.settingsPageActive, pageActive))
        .onAppear { ui.reconcile(providerNames) }
        .onChange(of: providerNames) { ui.reconcile($0) }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .background(AppDesign.canvas)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("添加供应商") { ui.sheet = .newProvider }
                    Button("添加路由") { ui.sheet = .route(nil) }
                } label: {
                    Image(systemName: "plus")
                }
                .menuIndicator(.hidden)
                .help("添加供应商或路由")
                .accessibilityLabel("添加")
            }
        }
        .sheet(item: $ui.sheet) { target in
            switch target {
            case .newProvider:
                NewProviderSheet(store: store)
            case .copyProvider(let name):
                ProviderCopySheet(store: store, source: name)
            case .provider(let name):
                if let group = store.groupedRemotes().first(where: { $0.provider == name }) {
                    ProviderEditSheet(store: store, group: group)
                }
            case .newModel(let id):
                if let template = remoteByID[id] {
                    RemoteEditSheet(store: store, source: nil, template: template)
                }
            case .route(let id):
                FakeEditSheet(store: store, source: store.config.fakes.first { $0.id == id })
            case .catalog(let name):
                if let group = store.groupedRemotes().first(where: { $0.provider == name }),
                   let remote = group.remotes.first {
                    ModelCatalogSheet(store: store, provider: name, remote: remote)
                }
            }
        }
        .alert("配置未保存", isPresented: Binding(
            get: { store.configSaveError != nil },
            set: { if !$0 { store.configSaveError = nil } }
        )) {
            Button("重试保存") { store.save() }
            Button("好", role: .cancel) { store.configSaveError = nil }
        } message: {
            Text(store.configSaveError ?? "")
        }
        .alert("删除供应商？", isPresented: Binding(
            get: { ui.providerToDelete != nil }, set: { if !$0 { ui.providerToDelete = nil } }
        )) {
            Button("取消", role: .cancel) { ui.providerToDelete = nil }
            Button("删除", role: .destructive) {
                if let name = ui.providerToDelete {
                    store.removeProvider(name)
                    ui.collapsedProviders.remove(name)
                    ui.favorites.remove(name)
                }
                ui.providerToDelete = nil
            }
        } message: {
            Text("该供应商的所有模型将被删除，并从相关路由中移除。")
        }
        .alert(Text(RouteCopy.deleteTitle), isPresented: Binding(
            get: { ui.routeToDelete != nil }, set: { if !$0 { ui.routeToDelete = nil } }
        )) {
            Button("取消", role: .cancel) { ui.routeToDelete = nil }
            Button("删除", role: .destructive) {
                if let id = ui.routeToDelete {
                    store.removeFake(id: id)
                    ui.collapsedRoutes.remove(id)
                }
                ui.routeToDelete = nil
            }
        } message: {
            // 与路由编辑 sheet 里的删除确认同一套文案（`RouteCopy`）。
            Text(verbatim: RouteCopy.deleteMessage(
                routeID: store.config.fakes.first { $0.id == ui.routeToDelete }?.fakeModelID))
        }
    }

    /// 两个面板共用的标题 + 数量胶囊；不含 Spacer，由各面板首行自己决定尾部。
    private func panelTitle(_ title: String, count: Int, help: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.headline)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            CountBadge(count: count)
                .help(help)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    // MARK: 供应商面板

    private func supplierPanelHeader(names: [String]) -> some View {
        HStack(spacing: 6) {
            panelTitle("供应商", count: names.count, help: "显示 \(names.count) 个供应商")
            Spacer(minLength: 0)
            WorkspaceSearchField(query: $ui.query, kind: .provider)
                .frame(minWidth: 74, idealWidth: 160, maxWidth: 220)
            Menu {
                Picker("筛选供应商", selection: $ui.filter) {
                    ForEach(ProviderFilter.allCases, id: \.self) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .pickerStyle(.inline)
                Divider()
                Picker("显示密度", selection: $compact) {
                    Text("标准视图").tag(false)
                    Text("紧凑视图").tag(true)
                }
                .pickerStyle(.inline)
            } label: {
                Image(systemName: ui.filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    .foregroundStyle(ui.filter == .all ? Color.secondary : AppDesign.brand)
                    .frame(width: 22, height: 22)
            }
            .fixedSize()
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .help("筛选与显示密度（\(ui.filter.rawValue)）")
            .accessibilityLabel("筛选与显示密度")
            .accessibilityValue(ui.filter.rawValue)
            collapseAllButton(names: names)
            NewGroupButton(store: store, kind: .provider)
        }
        .frame(minHeight: CollapsibleMetrics.panelHeaderHeight)
    }

    private func supplierPanel(icons: ProviderIconCatalog) -> some View {
        let usage = routeUsageCounts
        let sections = providerSections
        let grouped = !store.groups(.provider).isEmpty
        return VStack(alignment: .leading, spacing: 12) {
            supplierPanelHeader(names: sections.flatMap { $0.items.map(\.provider) })
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(sections) { section in
                        let collapsed = grouped && !searching && ui.collapsedProviderGroups.contains(section.collapseKey)
                        if grouped {
                            OrganizationHeader(store: store, kind: .provider, group: section.group,
                                               count: section.items.count, collapsed: collapsed, toggle: {
                                guard !searching else { return }
                                if collapsed { ui.collapsedProviderGroups.remove(section.collapseKey) }
                                else { ui.collapsedProviderGroups.insert(section.collapseKey) }
                            }, acceptsCards: !searching)
                        }
                        if !collapsed, !section.items.isEmpty {
                            if compact {
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    supplierCards(section, usage: usage, icons: icons)
                                }
                                .transition(.workspaceGroup)
                            } else {
                                AdaptiveColumnsLayout(spacing: 12) {
                                    supplierCards(section, usage: usage, icons: icons)
                                }
                                .transition(.workspaceGroup)
                            }
                        }
                    }
                    if store.config.remotes.isEmpty && !searching && ui.filter == .all {
                        EmptyState(title: "添加第一个供应商", detail: "填写接口地址和凭据，添加模型。",
                                   symbol: "server.rack", actionTitle: "添加供应商") { ui.sheet = .newProvider }
                    } else if sections.isEmpty {
                        EmptyState(title: "没有匹配的供应商或模型", detail: "尝试其他搜索词或筛选条件。",
                                   symbol: "magnifyingglass")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 20)
                .background(SupplierScrollAnchor(searching: searching))
            }
            .scrollIndicators(.never)
        }
        .padding(.horizontal, AppDesign.Space.section)
        .padding(.top, AppDesign.Space.section)
        .padding(.bottom, AppDesign.Space.page)
        .background(AppDesign.canvas)
        .alert(Text(ModelDeleteCopy.title), isPresented: Binding(
            get: { ui.remoteToDelete != nil }, set: { if !$0 { ui.remoteToDelete = nil } }
        )) {
            Button("取消", role: .cancel) { ui.remoteToDelete = nil }
            Button("删除", role: .destructive) {
                if let id = ui.remoteToDelete {
                    store.removeRemote(id: id)
                    if ui.selectedModelID == id { ui.selectedModelID = nil }
                }
                ui.remoteToDelete = nil
            }
        } message: {
            Text(verbatim: modelDeleteMessage)
        }
    }

    /// 一键收起/展开当前列出的全部供应商：供应商多时先收起，一屏看清全部名称再展开需要的那张。
    /// 搜索时命中的卡片强制展开，此时按钮不可用。
    @ViewBuilder
    private func collapseAllButton(names: [String]) -> some View {
        if names.count > 1 {
            let allCollapsed = names.allSatisfy { ui.collapsedProviders.contains($0) }
            Button {
                if allCollapsed { ui.collapsedProviders.subtract(names) }
                else { ui.collapsedProviders.formUnion(names) }
            } label: {
                Image(systemName: allCollapsed ? "rectangle.expand.vertical"
                                               : "rectangle.compress.vertical")
                    .foregroundStyle(Color.secondary)
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(searching)
            .help(allCollapsed ? "展开全部供应商" : "收起全部供应商")
            .accessibilityLabel(allCollapsed ? "展开全部供应商" : "收起全部供应商")
        }
    }

    private func supplierCards(_ section: WorkspaceSection<RemoteGroup>, usage: [UUID: Int], icons: ProviderIconCatalog) -> some View {
        let enabled = !searching && !store.groups(.provider).isEmpty
        return ForEach(section.items) { group in
            supplierGroup(group, usage: usage, icons: icons)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
                .modifier(CardDropTarget(kind: .provider, enabled: enabled) { source, _ in
                    guard case .provider(let name) = source,
                          store.groupID(.provider, member: name) != section.id else { return }
                    do { try store.moveToGroup(.provider, member: name, id: section.id) }
                    catch { store.configSaveError = error.localizedDescription }
                })
        }
    }

    private func supplierGroup(_ group: RemoteGroup, usage: [UUID: Int], icons: ProviderIconCatalog) -> some View {
        let expanded = searching || !ui.collapsedProviders.contains(group.provider)
        let pendingCredentials = group.modelRemotes.filter(\.needsCredentials).count
        return VStack(alignment: .leading, spacing: 0) {
            ProviderHeaderActions(compact: compact) { showActions in
                supplierHeader(group, icons: icons, expanded: expanded, pendingCredentials: pendingCredentials,
                               showActions: showActions)
            }
            if let connector = unavailableConnector(group) {
                Label("\(connector) 连接不可用，请在“扩展”页连接", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(AppDesign.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(AppDesign.warning.opacity(0.10),
                                in: RoundedRectangle(cornerRadius: AppDesign.Radius.row, style: .continuous))
                    .padding(.top, 8)
            }
            supplierModels(group, usage: usage, expanded: expanded)
        }
        .modifier(ProviderPresentation(compact: compact))
    }

    private func supplierHeader(_ group: RemoteGroup, icons: ProviderIconCatalog, expanded: Bool,
                                pendingCredentials: Int, showActions: Bool) -> some View {
        CollapsibleCardHeader(
            dragID: .provider(group.id),
            dragEnabled: !searching && !store.groups(.provider).isEmpty,
            isExpanded: expanded,
            toggle: {
                guard !searching else { return }
                if expanded { ui.collapsedProviders.insert(group.provider) }
                else { ui.collapsedProviders.remove(group.provider) }
            },
            accessibilityLabel: "供应商 \(group.provider)，\(group.modelRemotes.count) 个模型"
                + (pendingCredentials > 0 ? "，\(pendingCredentials) 个待配置凭据" : ""),
            help: !searching && !store.groups(.provider).isEmpty ? "拖动标题到目标分组标题或组内卡片可移动供应商" : "展开或收起"
        ) {
            // 品牌图标 + 名称 + 状态行：收起后仍能一眼看到是谁、有几个模型、是否缺凭据。
            HStack(spacing: compact ? 6 : 10) {
                // 图标放大到原 16.8 pt 的 137.5%，保留原来的 28 pt 占位。
                ProviderGlyph(brandKey: icons.brandKey(for: group.provider), label: group.provider,
                              size: 23.1, source: icons.source(for: group.provider))
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
                let layout = compact ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 1))
                layout {
                    Text(group.provider)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if compact {
                        Text("\(group.modelRemotes.count)").font(.caption).foregroundStyle(.secondary)
                        if pendingCredentials > 0 {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundStyle(AppDesign.warning)
                                .help("\(pendingCredentials) 个模型待配置凭据")
                        }
                    } else {
                        providerStatusLine(modelCount: group.modelRemotes.count,
                                           pendingCredentials: pendingCredentials)
                    }
                }
                if ui.favorites.contains(group.provider) {
                    Image(systemName: "star.fill").font(.caption).foregroundStyle(AppDesign.brand)
                        .help("已收藏")
                }
                Spacer(minLength: 4)
            }
        } accessory: {
            Menu {
                providerMenu(group)
            } label: {
                Image(systemName: "ellipsis")
                    .opacity(showActions ? 1 : 0)
                    .frame(width: 28, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .help("管理 \(group.provider)")
            .accessibilityLabel("管理 \(group.provider) 供应商")
        }
        .contentShape(Rectangle())
        .contextMenu { providerMenu(group) }
    }

    private func supplierModels(_ group: RemoteGroup, usage: [UUID: Int], expanded: Bool) -> some View {
        let models = group.modelRemotes
        let rowHeight: CGFloat = compact ? 26 : CollapsibleMetrics.rowHeight
        return DeferredSupplierBody(expanded: expanded, rows: models.count, rowHeight: rowHeight) { report in
            NativeSupplierModelList(
                items: models.map {
                    SupplierModelItem(id: $0.id, label: $0.model, needsCredentials: $0.needsCredentials,
                                      routeCount: usage[$0.id] ?? 0)
                },
                provider: group.provider,
                sortEnabled: !searching,
                store: store,
                onRename: { store.updateModel(id: $0, model: $1) },
                onDelete: { id in
                    ui.remoteToDelete = id
                },
                selectedModelID: selectedModelID,
                onSelectionChange: { ui.selectedModelID = $0 },
                onContentHeightChange: report,
                isInteractive: expanded,
                rowHeight: rowHeight
            )
        }
    }

    /// 标题下的状态行：模型数 + 待凭据提示（只在需要时出现，用警告色）。
    private func providerStatusLine(modelCount: Int, pendingCredentials: Int) -> some View {
        HStack(spacing: 6) {
            Text(modelCount == 0 ? "尚无模型" : "\(modelCount) 个模型")
                .foregroundStyle(.secondary)
            if pendingCredentials > 0 {
                Label("\(pendingCredentials) 待凭据", systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(AppDesign.warning)
                    .help("\(pendingCredentials) 个模型待配置凭据")
            }
        }
        .font(.caption)
        .lineLimit(1)
    }

    @ViewBuilder
    private func providerMenu(_ group: RemoteGroup) -> some View {
        if let site = group.homepage, let url = ProviderHomepageInput(site).url {
            Button { NSWorkspace.shared.open(url) } label: {
                Label("打开供应商主页", systemImage: "arrow.up.right.square")
            }
            Divider()
        }
        Button(ProviderCatalogCopy.fetchTitle + "…") { ui.sheet = .catalog(group.provider) }
        Button("添加模型…") {
            if let first = group.remotes.first { ui.sheet = .newModel(first.id) }
        }
        Button("编辑供应商…") { ui.sheet = .provider(group.provider) }
        if group.remotes.allSatisfy({ $0.source.isAPI }) {
            Button { ui.sheet = .copyProvider(group.provider) } label: {
                Label("复制供应商…", systemImage: "doc.on.doc")
            }.disabled(!store.isEditable)
        }
        Divider()
        let favorite = ui.favorites.contains(group.provider)
        Button {
            if favorite { ui.favorites.remove(group.provider) }
            else { ui.favorites.insert(group.provider) }
        } label: {
            Label(favorite ? "取消收藏" : "收藏", systemImage: favorite ? "star.slash" : "star")
        }
        MoveGroupMenu(store: store, kind: .provider, member: group.provider)
        Divider()
        Button("删除供应商…", role: .destructive) { ui.providerToDelete = group.provider }
    }

    @ViewBuilder
    private func routeMenu(_ fake: FakeModel) -> some View {
        Button("编辑路由 ID…") { ui.sheet = .route(fake.id) }
        Button("复制路由 ID") { copyText(fake.fakeModelID) }
        MoveGroupMenu(store: store, kind: .route, member: fake.id.uuidString)
        Divider()
        Button("删除路由…", role: .destructive) { ui.routeToDelete = fake.id }
    }

    /// 扩展连接器供应商：连接由扩展/CLI 提供，native 端点恒关闭。返回不可用时用于提示的
    /// 显示名（缺失扩展注册则退回 source.rawValue）；就绪状态只由通用 router 判定。
    private func unavailableConnector(_ group: RemoteGroup) -> String? {
        guard let source = group.remotes.first?.source, source != .api else { return nil }
        guard !store.router.connectorAvailable(source: source) else { return nil }
        return store.registry.connector(for: source)?.displayName ?? source.rawValue
    }

    // MARK: 路由面板

    private func routePanel(icons: ProviderIconCatalog) -> some View {
        let modelsByID = remoteByID
        let groups = store.groups(.route)
        let sections = ProviderBrowser.routes(store.config.fakes, groups: groups, query: ui.routeQuery,
                                              models: modelsByID) { store.groupID(.route, member: $0) }
        // CoreConfigSync.install 在仅活动目标变化时也发布 store.objectWillChange。
        // 在观察 store 的父层读取，保证即使路由配置本身未变化，内部宿主也能收到新值。
        var targets: [UUID: UUID] = [:]
        for section in sections {
            for fake in section.items { targets[fake.id] = store.router.activeRemoteID(fakeID: fake.id) }
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                panelTitle("路由 ID", count: store.config.fakes.count,
                           help: "共 \(store.config.fakes.count) 条路由")
                Spacer(minLength: 0)
                WorkspaceSearchField(query: $ui.routeQuery, kind: .route)
                    .frame(minWidth: 74, idealWidth: 160, maxWidth: 220)
                NewGroupButton(store: store, kind: .route)
            }
            .frame(maxWidth: .infinity, minHeight: CollapsibleMetrics.panelHeaderHeight, alignment: .leading)
            if store.config.fakes.isEmpty && groups.isEmpty {
                EmptyState(title: "添加第一条路由",
                           detail: "设置路由 ID，再从左侧拖入模型。",
                           symbol: "arrow.triangle.branch",
                           actionTitle: "添加路由") { ui.sheet = .route(nil) }
                Spacer()
            } else {
                NativeReorderableCards(sections: sections, spacing: 12, enabled: !searchingRoutes,
                                        collapsed: { !groups.isEmpty && !searchingRoutes && ui.collapsedRouteGroups.contains($0.collapseKey) },
                                        move: { ids, groupID, anchor in
                    if groups.isEmpty { store.moveFakes(sources: ids, before: anchor) }
                    else {
                        do { try store.dropRoutes(ids, in: groupID, before: anchor) }
                        catch { store.configSaveError = error.localizedDescription }
                    }
                }) { section in
                    if !groups.isEmpty {
                        let collapsed = !searchingRoutes && ui.collapsedRouteGroups.contains(section.collapseKey)
                        OrganizationHeader(store: store, kind: .route, group: section.group,
                                           count: section.items.count, collapsed: collapsed, toggle: {
                            guard !searchingRoutes else { return }
                            if collapsed { ui.collapsedRouteGroups.remove(section.collapseKey) }
                            else { ui.collapsedRouteGroups.insert(section.collapseKey) }
                        }, acceptsCards: !searchingRoutes)
                    }
                } row: { [targets] fake in
                    routeCard(fake, activeID: targets[fake.id], modelsByID: modelsByID, icons: icons)
                }
                .overlay(alignment: .top) {
                    if sections.isEmpty {
                        EmptyState(title: "没有匹配的路由", detail: "尝试其他搜索词。", symbol: "magnifyingglass")
                    }
                }
            }
        }
        .padding(.horizontal, AppDesign.Space.section)
        .padding(.top, AppDesign.Space.section)
        .padding(.bottom, AppDesign.Space.page)
        .background(AppDesign.canvas)
    }

    private func routeCard(_ fake: FakeModel, activeID: UUID?, modelsByID: [UUID: RemoteModel],
                           icons: ProviderIconCatalog) -> some View {
        let expanded = searchingRoutes || !ui.collapsedRoutes.contains(fake.id)
        return VStack(alignment: .leading, spacing: 0) {
            CollapsibleCardHeader(
                dragID: .route(fake.id),
                dragEnabled: !searchingRoutes,
                isExpanded: expanded,
                toggle: {
                    guard !searchingRoutes else { return }
                    if expanded { ui.collapsedRoutes.insert(fake.id) }
                    else { ui.collapsedRoutes.remove(fake.id) }
                },
                accessibilityLabel: "路由 \(fake.fakeModelID)",
                help: "展开或收起，拖动卡片标题调整顺序或移至其他分组"
            ) {
                Text(fake.fakeModelID)
                    .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
            } accessory: {
                HStack(spacing: 8) {
                    Toggle("自动切换", isOn: Binding(
                        get: { store.config.fakes.first(where: { $0.id == fake.id })?.autoFallback ?? false },
                        set: { store.setRouteTargets(fakeID: fake.id, remoteIDs: fake.orderedRemoteIDs, autoFallback: $0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.caption)
                    .help("当前模型失败时自动切换到下一个候选")
                    Menu {
                        routeMenu(fake)
                    } label: {
                        Image(systemName: "ellipsis")
                            .frame(width: 28, height: 24)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .accessibilityLabel("管理路由 \(fake.fakeModelID)")
                }
            }
            .contentShape(Rectangle())
            .contextMenu { routeMenu(fake) }
            .providerHoverFill()
            CollapsibleBody(isExpanded: expanded,
                            expandedHeight: CollapsibleMetrics.routeBodyHeight(
                                candidateCount: fake.orderedRemoteIDs.count,
                                rowHeight: NativeRouteCandidateList.defaultRowHeight),
                            collapsedHeight: CollapsibleMetrics.routeSummaryHeight) {
                Divider()
                    .padding(.horizontal, CollapsibleMetrics.listInsetX)
                    .padding(.top, CollapsibleMetrics.routeSeparatorTop)
                RouteCandidateList(store: store, fake: fake, activeID: activeID, modelsByID: modelsByID,
                                   icons: icons, isInteractive: expanded)
                    .padding(.horizontal, CollapsibleMetrics.listInsetX)
                    .padding(.bottom, CollapsibleMetrics.routeListBottom)
            } collapsed: {
                currentSummary(current: activeID.flatMap { modelsByID[$0] }, icons: icons)
                    .frame(height: CollapsibleMetrics.routeSummaryLine, alignment: .leading)
                    .padding(.leading, CollapsibleMetrics.headerTitleInset)
                    .padding(.top, CollapsibleMetrics.routeSummaryTop)
                    .padding(.bottom, CollapsibleMetrics.routeSummaryBottom)
            }
        }
        // 与供应商卡片同一套外圈内缩；底部留白在 `CollapsibleBody` 内（展开时由表格的末尾落点区承担）。
        .padding(.horizontal, CollapsibleMetrics.cardInsetX)
        .padding(.top, CollapsibleMetrics.cardInsetTop)
        .ezsCardSurface()
    }

    /// 收起后的一行摘要：当前使用的模型（品牌图标 + 模型名 + 供应商）。固定一行高，不随内容跳动。
    /// “当前”只是次要色文字；有品牌图标时供应商名与图标重复，退成三级色。
    private func currentSummary(current: RemoteModel?, icons: ProviderIconCatalog) -> some View {
        HStack(spacing: 6) {
            if let current {
                let parts = splitProviderModel(current.name)
                let brandKey = icons.brandKey(for: parts.provider)
                Text("当前")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ProviderGlyph(brandKey: brandKey, label: parts.provider, size: 14,
                              source: icons.source(for: parts.provider) ?? current)
                Text(current.model)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(parts.provider)
                    .font(.caption)
                    .foregroundStyle(brandKey == nil ? HierarchicalShapeStyle.secondary : .tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            } else {
                Text("尚未添加模型")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private var modelDeleteMessage: String {
        guard let id = ui.remoteToDelete,
              let remote = store.config.remotes.first(where: { $0.id == id }) else { return "" }
        let affected = store.config.fakes.filter { $0.orderedRemoteIDs.contains(id) }.count
        return ModelDeleteCopy.message(provider: splitProviderModel(remote.name).provider,
                                       model: remote.model, affectedRouteCount: affected)
    }
}

/// 单条路由的候选项列表：行几何、拖动发起与插入落点全部交给原生 `NSTableView`（见 `NativeRouteCandidateList`），
/// 空路由的占位提示与非空路由的末尾落点区也由该表格提供；这里只把当前配置映射成行模型。
private struct RouteCandidateList: View {
    let store: ConfigStore
    let fake: FakeModel
    let activeID: UUID?
    let modelsByID: [UUID: RemoteModel]
    let icons: ProviderIconCatalog
    /// 收起时传给表格：不参与键盘焦点循环、不暴露辅助功能元素。
    let isInteractive: Bool

    var body: some View {
        NativeRouteCandidateList(
            items: candidateItems,
            activeRemoteID: activeID,
            store: store,
            fakeID: fake.id,
            isInteractive: isInteractive
        )
        .padding(.top, CollapsibleMetrics.routeListTop)
    }

    private var candidateItems: [RouteCandidateItem] {
        fake.orderedRemoteIDs.map { id in
            guard let remote = modelsByID[id] else { return RouteCandidateItem(id: id, label: "未知模型") }
            let provider = splitProviderModel(remote.name).provider
            let brandKey = icons.brandKey(for: provider)
            // 站点图标取供应商的代表记录，而不是各行自己的记录：同一供应商所有候选行与卡片同一个图标。
            return RouteCandidateItem(id: id, label: remote.routeLabel, model: remote.model,
                                      provider: provider, brandKey: brandKey,
                                      iconSource: brandKey == nil
                                          ? ProviderSiteIcon(icons.source(for: provider) ?? remote) : nil)
        }
    }
}

/// 目录选择只作用于当前展示的模型，接口未返回的现有模型不参与删除。
enum ModelCatalogSelection {
    /// 首次加载：勾选本次返回且本地已有（按当前配置）的模型。
    static func initialSelection(models: [String], existing: Set<String>) -> Set<String> {
        Set(models).intersection(existing)
    }

    /// 重新获取保留仍在列表中的草稿选择；新条目按当前配置初始化。
    static func selectionAfterRefetch(models: [String], previouslyDisplayed: Set<String>,
                                      previousSelection: Set<String>, existing: Set<String>) -> Set<String> {
        var result = Set<String>()
        for model in models {
            if previouslyDisplayed.contains(model) {
                if previousSelection.contains(model) { result.insert(model) }
            } else if existing.contains(model) {
                result.insert(model)
            }
        }
        return result
    }

    static func hasPendingChanges(selected: Set<String>, choices: Set<String>, existing: Set<String>) -> Bool {
        selected != choices.intersection(existing)
    }
}

@MainActor
private final class ModelCatalogDraft: ObservableObject {
    @Published var models: [String] = []
    @Published var selected = Set<String>()
    @Published var error: String?
    @Published var applyError: String?
    @Published var loading = true
}

private struct ModelCatalogSheet: View {
    @ObservedObject var store: ConfigStore
    let provider: String
    let remote: RemoteModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var draft = ModelCatalogDraft()

    private var existingModelIDs: Set<String> {
        Set(store.config.remotes.filter { splitProviderModel($0.name).provider == provider }.map(\.model))
    }

    private var choices: Set<String> { Set(draft.models) }
    private var canApply: Bool {
        store.isEditable && !draft.loading && draft.error == nil && !draft.models.isEmpty
            && ModelCatalogSelection.hasPendingChanges(selected: draft.selected,
                                                        choices: choices,
                                                        existing: existingModelIDs)
    }

    /// 与供应商卡片、候选行同一套解析（完整配置）；首字固定取供应商名，不用弹窗标题。
    private var icons: ProviderIconCatalog { ProviderIconCatalog(remotes: store.config.remotes) }

    var body: some View {
        VStack(spacing: 0) {
            ProviderSheetHeader(title: provider,
                                subtitle: "取消勾选将移除模型。列表外的模型不变。",
                                brandKey: icons.brandKey(for: provider),
                                provider: provider,
                                source: icons.source(for: provider) ?? remote)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            CoreConfigStatusBanner(store: store)
            if let applyError = draft.applyError {
                ProviderSheetMessage(text: applyError)
            }
            footer
        }
        .providerSheetFrame(width: ProviderSheetLayout.formWidth, height: 540)
        .task { await fetch() }
        .onChange(of: draft.selected) { _ in draft.applyError = nil }
    }

    /// 与新增供应商的选择阶段同一套页脚：左侧辅助操作 + 计数，右侧 取消 / 保存。
    private var footer: some View {
        ProviderSheetFooter(leading: {
            Button(ProviderCatalogCopy.refetchTitle) { Task { await fetch() } }
                .disabled(draft.loading)
            if !draft.loading, draft.error == nil, !draft.models.isEmpty {
                Text(ProviderCatalogCopy.summary(returned: draft.models.count, selected: draft.selected.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }, trailing: {
            Button("取消") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(ProviderCatalogCopy.saveTitle) { apply() }
                .providerPrimaryAction()
                .disabled(!canApply)
        })
    }

    @ViewBuilder
    private var content: some View {
        if draft.loading {
            ProgressView(ProviderCatalogCopy.fetching)
        } else if let error = draft.error {
            AppPageState(title: "获取失败", detail: error, symbol: "exclamationmark.triangle",
                         tone: AppDesign.danger)
        } else if draft.models.isEmpty {
            AppPageState(title: "供应商未返回任何模型", detail: "检查接口设置后重新获取。", symbol: "tray")
        } else {
            ProviderModelChoiceList(models: draft.models, selection: $draft.selected)
        }
    }

    /// 重新获取只更新草稿视图：已展示过的 ID 沿用用户的勾选，新 ID 按当前配置初始化；不写配置。
    private func fetch() async {
        let previouslyDisplayed = Set(draft.models)
        let previousSelection = draft.selected
        draft.loading = true
        draft.error = nil
        draft.applyError = nil
        do {
            let fetched: [String]
            if let sync = store.coreSync, CoreSession.shared.health?.supportsProviderCatalog == true {
                fetched = try await ProviderCatalogAPI.fetch(id: remote.id, interactive: true, request: sync.catalogRequest)
            } else {
                // 本地配置和旧核心仍可查询公开目录，已脱敏的凭据不会发送到供应商。
                fetched = try await ProviderModelCatalog.fetch(
                    for: remote, settings: store.config.extensions, registry: store.registry)
            }
            try Task.checkCancellation()
            draft.models = fetched
            draft.selected = previouslyDisplayed.isEmpty
                ? ModelCatalogSelection.initialSelection(models: fetched, existing: existingModelIDs)
                : ModelCatalogSelection.selectionAfterRefetch(
                    models: fetched,
                    previouslyDisplayed: previouslyDisplayed,
                    previousSelection: previousSelection,
                    existing: existingModelIDs)
        } catch {
            draft.error = error.localizedDescription
        }
        draft.loading = false
    }

    private func apply() {
        guard canApply else { return }
        if let error = store.applyModelCatalogSelection(provider: provider, choices: choices,
                                                       selected: draft.selected) {
            draft.applyError = error
            return
        }
        dismiss()
    }
}
