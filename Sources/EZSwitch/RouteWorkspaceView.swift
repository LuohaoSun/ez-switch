import SwiftUI

private enum WorkspaceSheet: Identifiable {
    case newProvider
    case provider(String)
    case newModel(UUID)
    case route(UUID?)
    case catalog(String)

    var id: String {
        switch self {
        case .newProvider: return "new-provider"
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
    /// 已收起的供应商卡片。写入 `UserDefaults`：切换页面或重启应用后保持用户的展开/收起选择，
    /// 新增的供应商默认展开。
    @Published var collapsedProviders: Set<String> {
        didSet {
            guard collapsedProviders != oldValue else { return }
            collapsedStorage.save(collapsedProviders)
        }
    }
    private let collapsedStorage = CollapsedProviderStorage()
    @Published var collapsedRoutes = Set<UUID>()
    @Published var supplierTableHeights: [String: CGFloat] = [:]
    @Published var sheet: WorkspaceSheet?
    @Published var providerToDelete: String?
    @Published var routeToDelete: UUID?
    /// 跨所有供应商卡片共享的单个选中模型；任一时刻最多一张卡片显示选中。
    @Published var selectedModelID: UUID?

    init() {
        collapsedProviders = collapsedStorage.load()
    }
}

struct RouteWorkspaceView: View {
    @ObservedObject var store: ConfigStore
    /// 通用扩展状态信号：连接器连接变化时 revision 递增，据此重算供应商卡片不可用提示。
    @ObservedObject private var runtime = ExtensionRuntime.shared
    @StateObject private var ui = WorkspaceDraft()
    /// 供应商卡片按名称排序（与访达一致）；配置里保存的供应商顺序不受影响。
    private var groups: [RemoteGroup] {
        ProviderOrdering.sortedByName(store.remoteGroups(matching: ui.query), name: \.provider)
    }
    private var remoteByID: [UUID: RemoteModel] {
        Dictionary(uniqueKeysWithValues: store.config.remotes.map { ($0.id, $0) })
    }
    /// 供应商名 → 品牌图标 key；无法可靠识别的供应商不在表中，调用方退回中性图标。
    private var brandKeys: [String: String] {
        ProviderBrandResolver.brandKeys(for: store.groupedRemotes())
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
        VStack(spacing: 0) {
            pageHeader
            Divider()
            NativeWorkspaceSplit(suppliers: supplierPanel, routes: routePanel)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        }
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
            Button("关闭", role: .cancel) { store.configSaveError = nil }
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
                }
                ui.providerToDelete = nil
            }
        } message: {
            Text("供应商的所有模型会被删除；使用这些模型的路由将移除对应候选项。")
        }
        .alert("删除路由？", isPresented: Binding(
            get: { ui.routeToDelete != nil }, set: { if !$0 { ui.routeToDelete = nil } }
        )) {
            Button("取消", role: .cancel) { ui.routeToDelete = nil }
            Button("删除", role: .destructive) {
                if let id = ui.routeToDelete { store.removeFake(id: id) }
                ui.routeToDelete = nil
            }
        } message: {
            Text("客户端将无法再使用这个模型 ID。")
        }
    }

    // MARK: 页面头

    /// 页面头 + 轻量配置摘要：供应商 / 模型 / 待凭据。
    /// 只读现有配置，不新增状态；服务运行状态由右侧 `ServiceSummary` 单独负责，这里不重复。
    /// 窄窗口放不下一行时，摘要自动换到标题下方，而不是挤压标题。
    private var pageHeader: some View {
        let counts = configurationCounts
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: AppDesign.Space.section) {
                headerTitle
                summaryStrip(counts)
            }
            VStack(alignment: .leading, spacing: 8) {
                headerTitle
                summaryStrip(counts)
            }
        }
        .padding(.horizontal, AppDesign.Space.page)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    private var headerTitle: some View {
        AppPageHeader(title: "供应商与路由",
                      subtitle: "把模型拖进右侧路由，客户端只需使用路由 ID。")
    }

    private var configurationCounts: (providers: Int, models: Int, pendingCredentials: Int) {
        let remotes = store.config.remotes
        let providers = Set(remotes.map { splitProviderModel($0.name).provider }).count
        let models = remotes.filter { !$0.isProviderShell }
        return (providers, models.count, models.filter(\.needsCredentials).count)
    }

    /// 真实模型数：供应商空壳只承载连接配置，不计入「模型」。与供应商卡片内的行数一致。
    private var configuredModelCount: Int {
        store.config.remotes.filter { !$0.isProviderShell }.count
    }

    private func summaryStrip(_ counts: (providers: Int, models: Int, pendingCredentials: Int)) -> some View {
        HStack(spacing: 16) {
            summaryItem("供应商", count: counts.providers, help: "已配置的供应商数量")
            summaryItem("模型", count: counts.models, help: "所有供应商下的模型总数")
            if counts.pendingCredentials > 0 {
                summaryItem("待凭据", count: counts.pendingCredentials,
                            help: "仍使用占位密钥 sk-REPLACE-ME 的模型数量",
                            warning: true)
            }
        }
        .fixedSize()
    }

    /// 数字在前、名称在后：数字用等宽数字 + 半粗，名称退到次要色，一眼扫到数量。
    private func summaryItem(_ title: String, count: Int, help: String,
                             warning: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if warning {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(AppDesign.warning)
            }
            Text("\(count)")
                .font(.title3.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(warning ? AppDesign.warning : Color.primary)
            Text(title)
                .font(.caption)
                .foregroundStyle(warning ? AppDesign.warning : Color.secondary)
        }
        .lineLimit(1)
        .help(help)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(count)")
    }

    /// 两个面板共用的小节标题：标题 + 数量胶囊。
    private func panelTitle(_ title: String, count: Int, help: String) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.headline)
            CountBadge(count: count)
                .help(help)
            Spacer(minLength: 0)
        }
    }

    // MARK: 供应商面板

    private var supplierPanel: some View {
        let usage = routeUsageCounts
        let brands = brandKeys
        return VStack(alignment: .leading, spacing: 12) {
            panelTitle("供应商与模型", count: configuredModelCount, help: "共 \(configuredModelCount) 个模型")
            // 搜索框排在“全部收起”按钮之前：键盘焦点环的起点仍是搜索框，而不是这个次要按钮。
            HStack(spacing: 8) {
                TextField("搜索供应商或模型", text: $ui.query)
                    .textFieldStyle(.roundedBorder)
                collapseAllButton
            }
            if store.config.remotes.isEmpty {
                EmptyState(title: "添加第一个供应商",
                           detail: "先配置地址、凭据和模型，再拖到右侧路由。",
                           symbol: "server.rack",
                           actionTitle: "添加供应商") { ui.sheet = .newProvider }
                Spacer()
            } else if groups.isEmpty {
                EmptyState(title: "没有匹配的供应商或模型",
                           detail: "换个搜索词试试。",
                           symbol: "magnifyingglass")
                Spacer()
            } else {
                // 卡片按名称排序，宽度够时自动分成 2 列、3 列……；每列独立向下堆叠。
                ScrollView {
                    AdaptiveColumnsLayout(spacing: 12) {
                        ForEach(groups) { group in
                            supplierGroup(group, usage: usage, brandKey: brands[group.provider])
                                .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
                        }
                    }
                    .padding(.bottom, 20)
                }
                .scrollIndicators(.never)
            }
        }
        .padding(.horizontal, AppDesign.Space.section)
        .padding(.top, AppDesign.Space.section)
        .padding(.bottom, AppDesign.Space.page)
        .background(AppDesign.canvas)
    }

    /// 一键收起/展开当前列出的全部供应商：供应商多时先收起，一屏看清全部名称再展开需要的那张。
    /// 搜索时命中的卡片强制展开，此时按钮不可用。
    @ViewBuilder
    private var collapseAllButton: some View {
        let names = groups.map(\.provider)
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
            .disabled(!ui.query.isEmpty)
            .help(allCollapsed ? "展开全部供应商" : "收起全部供应商")
            .accessibilityLabel(allCollapsed ? "展开全部供应商" : "收起全部供应商")
        }
    }

    private func supplierGroup(_ group: RemoteGroup, usage: [UUID: Int], brandKey: String?) -> some View {
        let expanded = !ui.query.isEmpty || !ui.collapsedProviders.contains(group.provider)
        let pendingCredentials = group.modelRemotes.filter(\.needsCredentials).count
        return VStack(alignment: .leading, spacing: 0) {
            CollapsibleCardHeader(
                dragID: group.id,
                // 供应商按名称排序，不再提供拖动排序；模型行拖到右侧路由、供应商内排序不受影响。
                dragEnabled: false,
                isExpanded: expanded,
                toggle: {
                    guard ui.query.isEmpty else { return }
                    if expanded { ui.collapsedProviders.insert(group.provider) }
                    else { ui.collapsedProviders.remove(group.provider) }
                },
                accessibilityLabel: "供应商 \(group.provider)，\(group.modelRemotes.count) 个模型"
                    + (pendingCredentials > 0 ? "，\(pendingCredentials) 个待配置凭据" : ""),
                help: "展开或收起"
            ) {
                // 品牌图标 + 名称 + 状态行：收起后仍能一眼看到是谁、有几个模型、是否缺凭据。
                HStack(spacing: 10) {
                    ProviderBrandTile(brandKey: brandKey, label: group.provider, size: 28)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(group.provider)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        providerStatusLine(modelCount: group.modelRemotes.count,
                                           pendingCredentials: pendingCredentials)
                    }
                    Spacer(minLength: 4)
                }
            } accessory: {
                Menu {
                    providerMenu(group)
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 28, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden)
                .help("管理 \(group.provider)")
                .accessibilityLabel("管理 \(group.provider) 供应商")
            }
            .contentShape(Rectangle())
            .contextMenu { providerMenu(group) }
            .providerHoverFill()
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
            CollapsibleBody(isExpanded: expanded,
                            expandedHeight: CollapsibleMetrics.supplierBodyHeight(
                                tableHeight: group.modelRemotes.isEmpty
                                    ? CollapsibleMetrics.emptySupplierHintHeight
                                    : ui.supplierTableHeights[group.provider] ?? 0)) {
                Divider()
                    .padding(.horizontal, CollapsibleMetrics.supplierSelectionInset)
                    .padding(.top, CollapsibleMetrics.supplierSeparatorTop)
                if group.modelRemotes.isEmpty {
                    Text("尚无模型。用右上角菜单获取列表或手动添加。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, CollapsibleMetrics.supplierSelectionInset)
                        .padding(.vertical, 8)
                }
                NativeSupplierModelList(
                    items: group.modelRemotes.map {
                        SupplierModelItem(id: $0.id, label: $0.model, needsCredentials: $0.needsCredentials,
                                          routeCount: usage[$0.id] ?? 0)
                    },
                    provider: group.provider,
                    sortEnabled: ui.query.isEmpty,
                    store: store,
                    onRename: { store.updateModel(id: $0, model: $1) },
                    onDelete: { id in
                        store.removeRemote(id: id)
                        if ui.selectedModelID == id { ui.selectedModelID = nil }
                    },
                    selectedModelID: selectedModelID,
                    onSelectionChange: { ui.selectedModelID = $0 },
                    onContentHeightChange: { height in
                        // 表格上报的真实净高；高度变化不改 identity，拖动/选中/就地重命名不受影响。
                        if ui.supplierTableHeights[group.provider] != height {
                            ui.supplierTableHeights[group.provider] = height
                        }
                    },
                    isInteractive: expanded
                )
                .padding(.top, CollapsibleMetrics.supplierListTop)
            } collapsed: {
                // 供应商卡片收起时不保留摘要，与原有行为一致。
                EmptyView()
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .ezsCardSurface()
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
        Button("获取模型列表…") { ui.sheet = .catalog(group.provider) }
        Button("添加模型…") {
            if let first = group.remotes.first { ui.sheet = .newModel(first.id) }
        }
        Button("编辑供应商…") { ui.sheet = .provider(group.provider) }
        Divider()
        Button("删除供应商…", role: .destructive) { ui.providerToDelete = group.provider }
    }

    @ViewBuilder
    private func routeMenu(_ fake: FakeModel) -> some View {
        Button("编辑路由 ID…") { ui.sheet = .route(fake.id) }
        Button("复制路由 ID") { copyText(fake.fakeModelID) }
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

    private var routePanel: some View {
        let modelsByID = remoteByID
        let brands = brandKeys
        return VStack(alignment: .leading, spacing: 12) {
            panelTitle("路由 ID", count: store.config.fakes.count,
                       help: "共 \(store.config.fakes.count) 条路由")
            ServiceSummary(store: store)
            if store.config.fakes.isEmpty {
                EmptyState(title: "添加第一条路由",
                           detail: "创建客户端模型 ID，然后从左侧拖入模型。",
                           symbol: "arrow.triangle.branch",
                           actionTitle: "添加路由") { ui.sheet = .route(nil) }
                Spacer()
            } else {
                NativeReorderableCards(items: store.config.fakes, spacing: 12,
                                       move: { store.moveFakes(sources: $0, before: $1) }) { fake in
                    routeCard(fake, modelsByID: modelsByID, brandKeys: brands)
                }
            }
        }
        .padding(.horizontal, AppDesign.Space.section)
        .padding(.top, AppDesign.Space.section)
        .padding(.bottom, AppDesign.Space.page)
        .background(AppDesign.canvas)
    }

    private func routeCard(_ fake: FakeModel, modelsByID: [UUID: RemoteModel],
                           brandKeys: [String: String]) -> some View {
        let expanded = !ui.collapsedRoutes.contains(fake.id)
        return VStack(alignment: .leading, spacing: 0) {
            CollapsibleCardHeader(
                dragID: fake.id,
                isExpanded: expanded,
                toggle: {
                    if expanded { ui.collapsedRoutes.insert(fake.id) }
                    else { ui.collapsedRoutes.remove(fake.id) }
                },
                accessibilityLabel: "路由 \(fake.fakeModelID)",
                help: "展开或收起；拖动标题调整路由顺序"
            ) {
                Text(fake.fakeModelID)
                    .font(.system(.headline, design: .monospaced))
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
            .padding(.horizontal, 14)
            .padding(.top, 10)
            CollapsibleBody(isExpanded: expanded,
                            expandedHeight: CollapsibleMetrics.routeBodyHeight(
                                candidateCount: fake.orderedRemoteIDs.count,
                                rowHeight: NativeRouteCandidateList.defaultRowHeight),
                            collapsedHeight: CollapsibleMetrics.routeSummaryHeight) {
                Divider().padding(.top, CollapsibleMetrics.routeSeparatorTop).padding(.horizontal, 14)
                RouteCandidateList(store: store, fake: fake, modelsByID: modelsByID,
                                   brandKeys: brandKeys, isInteractive: expanded)
                    .padding(.horizontal, 14)
                    .padding(.bottom, CollapsibleMetrics.routeListBottom)
            } collapsed: {
                TimelineView(.periodic(from: .now, by: 2)) { _ in
                    currentSummary(current: store.router.activeRemoteID(fakeID: fake.id).flatMap { modelsByID[$0] },
                                   brandKeys: brandKeys)
                }
                .frame(height: CollapsibleMetrics.routeSummaryLine, alignment: .leading)
                .padding(.leading, 34).padding(.trailing, 14)
                .padding(.top, CollapsibleMetrics.routeSummaryTop)
                .padding(.bottom, CollapsibleMetrics.routeSummaryBottom)
            }
        }
        .ezsCardSurface()
    }

    /// 收起后的一行摘要：当前使用的模型（品牌图标 + 模型名 + 供应商）。固定一行高，不随内容跳动。
    private func currentSummary(current: RemoteModel?, brandKeys: [String: String]) -> some View {
        HStack(spacing: 6) {
            if let current {
                let parts = splitProviderModel(current.name)
                Text("当前")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppDesign.brand)
                ProviderGlyph(brandKey: brandKeys[parts.provider], label: parts.provider, size: 14)
                Text(current.model)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(parts.provider)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            } else {
                Text("未配置模型")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
}

/// 单条路由的候选项列表：行几何、拖动发起与插入落点全部交给原生 `NSTableView`（见 `NativeRouteCandidateList`），
/// 末尾占位行也由该表格提供；这里只把当前配置映射成行模型。
private struct RouteCandidateList: View {
    @ObservedObject var store: ConfigStore
    let fake: FakeModel
    let modelsByID: [UUID: RemoteModel]
    let brandKeys: [String: String]
    /// 收起时传给表格：不参与键盘焦点循环、不暴露辅助功能元素。
    let isInteractive: Bool

    var body: some View {
        // 每 2s 取一次“当前”远端；行标识不变时代表层只就地更新指示，不会 reload 表格或打断拖动。
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            NativeRouteCandidateList(
                items: candidateItems,
                activeRemoteID: store.router.activeRemoteID(fakeID: fake.id),
                store: store,
                fakeID: fake.id,
                isInteractive: isInteractive
            )
            .padding(.top, CollapsibleMetrics.routeListTop)
        }
    }

    private var candidateItems: [RouteCandidateItem] {
        fake.orderedRemoteIDs.map { id in
            guard let remote = modelsByID[id] else { return RouteCandidateItem(id: id, label: "未知模型") }
            let provider = splitProviderModel(remote.name).provider
            return RouteCandidateItem(id: id, label: remote.routeLabel, model: remote.model,
                                      provider: provider, brandKey: brandKeys[provider])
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
        !draft.loading && draft.error == nil && !draft.models.isEmpty
            && ModelCatalogSelection.hasPendingChanges(selected: draft.selected,
                                                        choices: choices,
                                                        existing: existingModelIDs)
    }

    private var brandKey: String? {
        ProviderBrandResolver.resolve(
            provider: provider,
            remotes: store.config.remotes.filter { splitProviderModel($0.name).provider == provider }
        ).iconName
    }

    var body: some View {
        VStack(spacing: 0) {
            ProviderSheetHeader(title: provider,
                                subtitle: "勾选加入本地模型库，取消勾选移除；接口未返回的模型保持不变。",
                                brandKey: brandKey)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 20)
            if let applyError = draft.applyError {
                Text(applyError)
                    .font(.caption)
                    .foregroundStyle(AppDesign.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
            }
            Divider().padding(.top, 14)
            HStack(spacing: 12) {
                Button("重新获取") { Task { await fetch() } }.disabled(draft.loading)
                if !draft.loading, draft.error == nil, !draft.models.isEmpty {
                    Text("已返回 \(draft.models.count) 个 · 已勾选 \(draft.selected.count) 个")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("应用更改") { apply() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(AppDesign.brand)
                    .disabled(!canApply)
            }
            .padding(16)
        }
        .frame(width: 560, height: 540)
        .background(AppDesign.canvas)
        .task { await fetch() }
        .onChange(of: draft.selected) { _ in draft.applyError = nil }
    }

    @ViewBuilder
    private var content: some View {
        if draft.loading {
            ProgressView("正在获取模型列表…")
        } else if let error = draft.error {
            AppPageState(title: "获取失败", detail: error, symbol: "exclamationmark.triangle")
        } else if draft.models.isEmpty {
            AppPageState(title: "供应商未返回任何模型", detail: "检查接口设置后重新获取。", symbol: "tray")
        } else {
            List(draft.models, id: \.self) { model in
                ModelSelectionToggle(model: model, selection: $draft.selected)
            }
            .scrollContentBackground(.hidden)
            .ezsCardSurface(cornerRadius: AppDesign.Radius.inset)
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
            let fetched = try await ProviderModelCatalog.fetch(
                for: remote, settings: store.config.extensions, registry: store.registry)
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
