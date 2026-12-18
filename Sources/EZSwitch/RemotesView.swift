import SwiftUI
import AppKit

// MARK: - 供应商页

/// 供应商页的可变 UI 状态：搜索词 + 当前编辑的 sheet 目标
@MainActor
final class RemotesViewDraft: ObservableObject {
    @Published var query = ""
    @Published var target: RemoteEditTarget?
    @Published var addingProvider = false
    @Published var provider: RemoteGroup?
    @Published var selection: RemoteListSelection?
    @Published var newModel = ""
    @Published var modelError: String?
    @Published var deletion: RemoteModel?
    @Published var providerDeletion: RemoteGroup?
    @Published var confirmDelete = false

    init() {
        if let provider = UserDefaults.standard.string(forKey: "selectedProvider") {
            selection = .provider(provider)
        }
    }

    func selectionAfterRemoving(_ remote: RemoteModel, from groups: [RemoteGroup]) -> RemoteListSelection? {
        let provider = splitProviderModel(remote.name).provider
        guard let group = groups.first(where: { $0.provider == provider }),
              let index = group.remotes.firstIndex(where: { $0.id == remote.id }) else { return nil }
        if index + 1 < group.remotes.count { return .model(group.remotes[index + 1].id) }
        if index > 0 { return .model(group.remotes[index - 1].id) }
        return nil
    }
}

struct RemoteEditTarget: Identifiable {
    let remote: RemoteModel?
    var id: String { remote?.id.uuidString ?? "new" }
}

enum RemoteListSelection: Hashable {
    case provider(String)
    case model(UUID)
}

struct RemotesView: View {
    @ObservedObject var store: ConfigStore
    @StateObject private var ui = RemotesViewDraft()

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detail
        }
        .background(AppDesign.canvas)
        .onChange(of: ui.query) { _ in reconcileSelection() }
        .onChange(of: currentGroup?.provider) { _ in
            ui.newModel = ""
            ui.modelError = nil
        }
        .onChange(of: store.config.remotes) { _ in reconcileSelection() }
        .onChange(of: store.config.fakes) { _ in reconcileSelection() }
        .onAppear { reconcileSelection() }
        .searchable(text: $ui.query, prompt: "搜索所有供应商、模型或 URL")
        .navigationTitle("供应商")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { ui.addingProvider = true } label: {
                    Label("添加供应商", systemImage: "plus")
                }.disabled(!store.isEditable)
                    .help("添加供应商")
                Button { editProvider() } label: {
                    Label("编辑供应商", systemImage: "pencil")
                }.disabled(currentGroup == nil)
                    .help("编辑当前供应商")
                Button { requestProviderDelete() } label: {
                    Label("删除供应商", systemImage: "trash")
                }.disabled(currentGroup == nil || !store.isEditable)
                    .help("删除当前供应商")
            }
        }
        .sheet(item: $ui.provider) { group in
            ProviderEditSheet(store: store, group: group) { name in
                ui.selection = .provider(name)
                UserDefaults.standard.set(name, forKey: "selectedProvider")
            }.id(group.id)
        }
        .sheet(isPresented: $ui.addingProvider) {
            NewProviderSheet(store: store)
        }
        .sheet(item: $ui.target) { t in
            RemoteEditSheet(store: store, source: t.remote)
                .id(t.id)   // 换条目时重建 draft
        }
        .alert(Text(deletionTitle), isPresented: $ui.confirmDelete) {
            Button("取消", role: .cancel) {
                ui.deletion = nil
                ui.providerDeletion = nil
            }
            Button("删除", role: .destructive) {
                if let remote = ui.deletion {
                    let nextSelection = ui.selectionAfterRemoving(remote, from: visibleGroups)
                    store.removeRemote(id: remote.id)
                    ui.selection = nextSelection
                } else if let provider = ui.providerDeletion {
                    store.removeProvider(provider.provider)
                    UserDefaults.standard.removeObject(forKey: "selectedProvider")
                    ui.selection = nil
                }
                ui.deletion = nil
                ui.providerDeletion = nil
            }
        } message: {
            Text(deleteMessage)
        }
    }

    // MARK: 左栏：供应商列表

    /// 左栏宽度上限 260pt；窄窗口下可收到 200pt，右栏优先保住可读宽度。
    private var sidebar: some View {
        let icons = iconCatalog
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("供应商").font(.headline)
                CountBadge(count: visibleGroups.count)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.top, 20)
            List(selection: providerSelection) {
                ForEach(visibleGroups) { group in
                    providerRow(group, icons: icons)
                        .modifier(NativeListRow())
                        .tag(group.provider)
                        .listRowSeparator(.hidden)
                        .moveDisabled(!ui.query.isEmpty)
                }
                .onMove { offsets, destination in
                    guard ui.query.isEmpty else { return }
                    let groups = visibleGroups
                    let sources = offsets.map { groups[$0].provider }
                    let target = destination < groups.count ? groups[destination].provider : nil
                    store.moveProviders(sources: sources, before: target)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.hidden)
            .onDeleteCommand { requestDelete() }
        }
        .frame(minWidth: 200, idealWidth: 260, maxWidth: 260)
        .background(AppDesign.canvas)
    }

    /// 品牌图标 + 名称 + 待凭据标记 + 模型数。拖动排序由 `onMove` 提供，不再占一枚手柄图标。
    private func providerRow(_ group: RemoteGroup, icons: ProviderIconCatalog) -> some View {
        HStack(spacing: 8) {
            ProviderBrandTile(brandKey: icons.brandKey(for: group.provider),
                              label: group.provider, size: 22,
                              source: icons.source(for: group.provider))
            Text(group.provider).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if group.remotes.contains(where: \.needsCredentials) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(AppDesign.warning)
                    .help("存在待配置凭据")
            }
            Text("\(group.remotes.count)")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .help(ui.query.isEmpty ? "\(group.provider)；拖动调整供应商顺序" : group.provider)
    }

    // MARK: 右栏：当前供应商

    private var detail: some View {
        VStack(alignment: .leading, spacing: 0) {
            CoreConfigStatusBanner(store: store)
            if let group = currentGroup {
                detailHeader(group)
                addModelRow(group)
                if let error = ui.modelError {
                    Text(error).font(.caption).foregroundStyle(AppDesign.danger)
                        .padding(.horizontal, 20).padding(.top, 4)
                }
                modelList(group)
            } else {
                EmptyState(title: store.config.remotes.isEmpty ? "添加第一个供应商" : "没有匹配的模型",
                           detail: store.config.remotes.isEmpty ? "点击右上角添加供应商及其第一个模型。" : "尝试其他搜索词。",
                           symbol: "server.rack")
                Spacer()
            }
        }
        .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 标题区：品牌图标 + 名称 + 地址胶囊 + 匹配数。地址 / 名称都单行截断，窄栏不换行。
    private func detailHeader(_ group: RemoteGroup) -> some View {
        let icons = iconCatalog
        return HStack(alignment: .center, spacing: 14) {
            ProviderBrandTile(brandKey: icons.brandKey(for: group.provider),
                              label: group.provider, size: 44,
                              source: icons.source(for: group.provider))
            VStack(alignment: .leading, spacing: 5) {
                Text(group.provider).font(.title2.weight(.semibold)).lineLimit(1)
                Text(providerAddress)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(AppDesign.inset,
                                in: RoundedRectangle(cornerRadius: AppDesign.Radius.row, style: .continuous))
                    .help(providerAddress)
                Text("\(group.remotes.count) 个匹配模型 / 共 \(allCurrentRemotes.count) 个")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 14)
    }

    private func addModelRow(_ group: RemoteGroup) -> some View {
        HStack(spacing: 8) {
            TextField("模型 ID", text: $ui.newModel)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .onSubmit { addModel(to: group.provider) }
                .onChange(of: ui.newModel) { _ in ui.modelError = nil }
            Button { addModel(to: group.provider) } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderedProminent)
            .tint(AppDesign.brand)
            .help("添加模型到 \(group.provider)")
            .disabled(ui.newModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      || !store.isEditable)
        }
        .padding(.horizontal, 20)
    }

    private func modelList(_ group: RemoteGroup) -> some View {
        List(selection: modelSelection) {
            ForEach(group.remotes) { remote in
                EditableModelRow(store: store, remote: remote, used: usedIDs.contains(remote.id),
                                 canReorder: ui.query.isEmpty) {
                    ui.selection = .model(remote.id)
                    requestDelete()
                }
                .tag(remote.id)
            }
            .onMove { offsets, destination in
                guard ui.query.isEmpty else { return }
                let sources = offsets.map { group.remotes[$0].id }
                let target = destination < group.remotes.count
                    ? group.remotes[destination].id : nil
                store.moveModels(provider: group.provider, sources: sources, before: target)
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .onDeleteCommand { requestDelete() }
        .ezsCardSurface(cornerRadius: AppDesign.Radius.inset)
        .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 20)
    }

    private var usedIDs: Set<UUID> { Set(store.config.fakes.flatMap(\.orderedRemoteIDs)) }

    /// 图标始终按完整配置解析：搜索只过滤列表，不得让同一供应商的品牌 / 站点图标来源随之变化。
    private var iconCatalog: ProviderIconCatalog { ProviderIconCatalog(remotes: store.config.remotes) }

    private var visibleGroups: [RemoteGroup] {
        store.remoteGroups(matching: ui.query)
    }

    private var currentGroup: RemoteGroup? {
        switch ui.selection {
        case .provider(let provider):
            return visibleGroups.first { $0.provider == provider } ?? visibleGroups.first
        case .model(let id):
            return visibleGroups.first { group in group.remotes.contains { $0.id == id } }
                ?? visibleGroups.first
        case nil:
            return visibleGroups.first
        }
    }

    private var providerSelection: Binding<String?> {
        Binding(get: {
            return currentGroup?.provider
        }, set: { value in
            guard let value else {
                if case .provider = ui.selection { ui.selection = nil }
                return
            }
            ui.selection = .provider(value)
            UserDefaults.standard.set(value, forKey: "selectedProvider")
        })
    }

    private var modelSelection: Binding<UUID?> {
        Binding(get: {
            if case .model(let id) = ui.selection { return id }
            return nil
        }, set: { value in
            guard let value else {
                if case .model = ui.selection { ui.selection = nil }
                return
            }
            ui.selection = .model(value)
        })
    }

    private var allCurrentRemotes: [RemoteModel] {
        guard let name = currentGroup?.provider else { return [] }
        return allProviderRemotes(name)
    }

    private var providerAddress: String {
        let summaries = Set(allCurrentRemotes.map(\.endpointSummary))
        return summaries.count == 1 ? summaries.first! : "\(summaries.count) 种协议配置 · 编辑供应商可统一设置"
    }

    private func addModel(to provider: String) {
        guard !ui.newModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        ui.modelError = store.addModel(provider: provider, model: ui.newModel)
        guard ui.modelError == nil else { return }
        ui.query = ""
        ui.newModel = ""
        if let added = store.config.remotes.last { ui.selection = .model(added.id) }
    }

    private func editProvider() {
        guard let provider = currentGroup?.provider else { return }
        ui.provider = RemoteGroup(provider: provider, remotes: allProviderRemotes(provider))
    }

    private func requestDelete() {
        guard case .model(let id) = ui.selection,
              let remote = store.config.remotes.first(where: { $0.id == id }) else { return }
        ui.deletion = remote
        ui.providerDeletion = nil
        ui.confirmDelete = true
    }

    private func requestProviderDelete() {
        guard let provider = currentGroup?.provider else { return }
        ui.providerDeletion = RemoteGroup(provider: provider, remotes: allProviderRemotes(provider))
        ui.deletion = nil
        ui.confirmDelete = true
    }

    private func reconcileSelection() {
        switch ui.selection {
        case .provider(let provider):
            if !visibleGroups.contains(where: { $0.provider == provider }) {
                ui.selection = visibleGroups.first.map { .provider($0.provider) }
            }
        case .model(let id):
            if !visibleGroups.contains(where: { group in group.remotes.contains { $0.id == id } }) {
                ui.selection = visibleGroups.first.map { .provider($0.provider) }
            }
        case nil:
            ui.selection = visibleGroups.first.map { .provider($0.provider) }
        }
    }

    private func allProviderRemotes(_ provider: String) -> [RemoteModel] {
        store.config.remotes.filter { splitProviderModel($0.name).provider == provider }
    }

    private var deletionTitle: String {
        ui.providerDeletion == nil ? "删除选中的模型？" : "删除选中的供应商？"
    }

    private var deleteMessage: String {
        if let provider = ui.providerDeletion {
            let ids = Set(provider.remotes.map(\.id))
            let routes = store.config.fakes.filter { $0.remoteID.map(ids.contains) == true }
                .map(\.fakeModelID)
            let scope = "删除供应商 \(provider.provider) 及其 \(provider.remotes.count) 个模型。"
            return scope + (routes.isEmpty
                ? "没有路由引用这些模型。"
                : "以下路由将失去目标：\(routes.joined(separator: "、"))。")
        }
        guard let remote = ui.deletion else { return "" }
        let routes = store.config.fakes.filter { $0.remoteID == remote.id }
            .map(\.fakeModelID)
        return "删除 \(remote.routeLabel)。" + (routes.isEmpty
            ? "此模型未被路由引用，其他模型会保留。"
            : "以下路由将失去目标：\(routes.joined(separator: "、"))。")
    }

    /// 行尾只显示 host（拿不到 host 时退回整串）
    static func host(of baseURL: String) -> String {
        if let u = URL(string: baseURL), let h = u.host, !h.isEmpty { return h }
        return baseURL
    }
}

@MainActor
final class ModelRowDraft: ObservableObject {
    @Published var model: String
    @Published var error: String?

    init(model: String) { self.model = model }
}

private struct EditableModelRow: View {
    @ObservedObject var store: ConfigStore
    let remote: RemoteModel
    let used: Bool
    let canReorder: Bool
    let onDelete: () -> Void
    @StateObject private var draft: ModelRowDraft

    init(store: ConfigStore, remote: RemoteModel, used: Bool, canReorder: Bool,
         onDelete: @escaping () -> Void) {
        self.store = store
        self.remote = remote
        self.used = used
        self.canReorder = canReorder
        self.onDelete = onDelete
        _draft = StateObject(wrappedValue: ModelRowDraft(model: remote.model))
    }

    private var changed: Bool { draft.model != remote.model }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if canReorder {
                    Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                        .help("拖动调整模型顺序")
                }
                TextField("模型 ID", text: $draft.model)
                    .font(.system(.body, design: .monospaced).weight(.medium))
                    .textFieldStyle(.plain)
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .onSubmit { save() }
                    .onChange(of: draft.model) { _ in draft.error = nil }
                    .help(([remote.model, remote.endpointSummary] + remote.endpointBaseURLs).joined(separator: "\n"))
                if changed {
                    Button { save() } label: { Image(systemName: "checkmark") }
                        .buttonStyle(.borderless).help("保存模型 ID")
                    Button {
                        draft.model = remote.model
                        draft.error = nil
                    } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).help("取消修改")
                }
                if used {
                    Image(systemName: "arrow.triangle.branch")
                        .foregroundStyle(.secondary)
                        .help("用于：" + store.config.fakes.filter { $0.remoteID == remote.id }
                            .map(\.fakeModelID).joined(separator: "、"))
                        .accessibilityLabel("已用于路由")
                }
                if remote.needsCredentials {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(AppDesign.warning).help("凭据待配置")
                        .accessibilityLabel("凭据待配置")
                }
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless).help("删除模型")
                .accessibilityLabel("删除模型 \(remote.model)")
            }
            if let error = draft.error {
                Text(error).font(.caption).foregroundStyle(AppDesign.danger)
            }
        }
        .modifier(NativeListRow())
        .moveDisabled(!canReorder)
        .onChange(of: remote.model) { newValue in
            draft.model = newValue
            draft.error = nil
        }
        .contextMenu {
            Button("复制模型 ID") { copyText(remote.model) }
            Button("删除…", role: .destructive, action: onDelete)
        }
    }

    private func save() {
        guard changed else { return }
        draft.error = store.updateModel(id: remote.id, model: draft.model)
    }
}

// MARK: - 远端编辑 sheet

/// 额外请求头的一行（按行编辑，保存时再合成字典）
struct HeaderRow: Identifiable {
    let id = UUID()
    var key: String
    var value: String
}

@MainActor
final class RemoteEditDraft: ObservableObject {
    @Published var providerName: String
    @Published var model: String
    @Published var endpoints: APIEndpointSettings
    @Published var apiKey: String
    @Published var headers: [HeaderRow]
    /// 新增供应商的可选主页；预设带入其官网，用户可改写或清空。添加 / 编辑模型不展示、不改动。
    @Published var homepage = ""
    @Published var revealKey = false
    @Published var confirmDelete = false
    @Published var error: String?
    @Published var modelTouched = false
    @Published var providerTouched = false
    @Published var homepageTouched = false
    @Published var endpointsTouched = false
    @Published var fetchingModels = false
    @Published var catalogModels: [String]?
    @Published var selectedModels = Set<String>()

    /// source/template 优先；新建预设分支只预填名称/协议/请求头/主页，凭据留空。
    init(source: RemoteModel?, preset: ProviderPreset? = nil, existingProviders: Set<String> = []) {
        if let source {
            providerName = splitProviderModel(source.name).provider
            model = source.model
            endpoints = source.apiEndpoints
            apiKey = source.apiKey
            headers = source.extraHeaders
                .sorted { $0.key < $1.key }
                .map { HeaderRow(key: $0.key, value: $0.value) }
        } else if let preset {
            providerName = ProviderPresetNaming.suggestedName(base: preset.name, existing: existingProviders)
            model = ""
            endpoints = preset.endpoints
            apiKey = ""
            headers = Self.initialHeaders(for: preset)
            homepage = preset.homepage ?? ""
        } else {
            providerName = ""
            model = ""
            endpoints = APIEndpointSettings(chat: .disabled, responses: .disabled, messages: .disabled)
            apiKey = ""
            headers = []
        }
    }

    /// 每个草稿仅生成一次，后续编辑及目录请求复用该值。
    static func initialHeaders(for preset: ProviderPreset) -> [HeaderRow] {
        var values = preset.extraHeaders
        if preset.generatesOpenCodeSession {
            values["x-opencode-session"] = UUID().uuidString
        }
        return values.sorted { $0.key < $1.key }
            .map { HeaderRow(key: $0.key, value: $0.value) }
    }
}

struct RemoteEditSheet: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject private var session = CoreSession.shared
    private var supportsImages: Bool { store.coreSync == nil || session.health?.supportsImages == true }
    let source: RemoteModel?
    private let managesConnection: Bool
    private let addingModelToProvider: Bool
    /// 非 nil 时页脚显示“返回”，交回预设列表（新增供应商的第二步）。
    private let onBackToPresets: (() -> Void)?
    /// 新增供应商时标题区展示的预设品牌图标 key；自定义供应商为 nil（显示中性图标）。
    private let presetBrandKey: String?

    @StateObject private var draft: RemoteEditDraft
    @Environment(\.dismiss) private var dismiss

    init(store: ConfigStore, source: RemoteModel?, template: RemoteModel? = nil,
         preset: ProviderPreset? = nil, existingProviders: Set<String> = [],
         onBackToPresets: (() -> Void)? = nil) {
        self.store = store
        self.source = source
        self.onBackToPresets = onBackToPresets
        self.presetBrandKey = preset?.iconName
        self.managesConnection = source == nil && template == nil
        self.addingModelToProvider = source == nil && template != nil
        let initial = RemoteEditDraft(source: source ?? template, preset: preset,
                                      existingProviders: existingProviders)
        if source == nil { initial.model = "" }
        if source == nil, template == nil, store.coreSync != nil, CoreSession.shared.health?.supportsImages != true {
            initial.endpoints.images = .disabled
        }
        _draft = StateObject(wrappedValue: initial)
    }

    /// 标题区图标：新增供应商取预设品牌（自定义供应商无站点来源）；已有供应商与供应商页、工作区
    /// 同一套解析（`ProviderIconCatalog`，按该供应商的完整记录）。
    private var headerIcon: (brandKey: String?, source: RemoteModel?) {
        if managesConnection { return (presetBrandKey, nil) }
        let provider = draft.providerName
        let icons = ProviderIconCatalog(
            remotes: store.config.remotes.filter { splitProviderModel($0.name).provider == provider })
        return (icons.brandKey(for: provider), icons.source(for: provider))
    }

    /// 图标首字的来源：供应商名（新增时为输入框里的名称），与 `headerTitle` 无关。
    private var headerProvider: String {
        draft.providerName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var headerTitle: String {
        guard managesConnection else { return draft.providerName }
        let name = draft.providerName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "添加供应商" : name
    }

    private var headerSubtitle: String? {
        if managesConnection {
            if let models = draft.catalogModels { return "已获取 \(models.count) 个模型，选择要添加的条目" }
            return "新供应商 · 连接设置"
        }
        return source == nil ? "添加模型" : "编辑模型"
    }

    /// 新增供应商的连接表单更高，单个模型的表单只有两行。
    private var sheetWidth: CGFloat {
        managesConnection ? ProviderSheetLayout.formWidth : ProviderSheetLayout.compactWidth
    }
    private var sheetHeight: CGFloat { managesConnection ? 640 : 280 }

    /// 页脚上方的 sheet 级错误：保存 / 获取失败，已编辑主页后的网址校验，或已编辑过连接字段后的协议校验。
    private var sheetError: String? {
        if let error = draft.error { return error }
        if draft.homepageTouched, let error = homepageError { return error }
        guard draft.modelTouched || draft.providerTouched || draft.endpointsTouched else { return nil }
        return connectionError
    }

    var body: some View {
        VStack(spacing: 0) {
            ProviderSheetHeader(title: headerTitle, subtitle: headerSubtitle,
                                brandKey: headerIcon.brandKey,
                                provider: headerProvider, source: headerIcon.source)
            if managesConnection, let models = draft.catalogModels {
                catalogSelection(models)
            } else {
                Form {
                    if managesConnection {
                        connectionSections
                    } else {
                        modelSection
                    }
                }
                .providerSheetForm()
                .disabled(draft.fetchingModels)
                .onChange(of: draft.providerName) { _ in draft.providerTouched = true }
                .onChange(of: draft.homepage) { _ in draft.homepageTouched = true }
                .onChange(of: draft.model) { _ in draft.modelTouched = true }
                .onChange(of: draft.endpoints) { _ in draft.endpointsTouched = true }
            }
            CoreConfigStatusBanner(store: store)
            if let sheetError {
                ProviderSheetMessage(text: sheetError)
            }
            footer
        }
        .providerSheetFrame(width: sheetWidth, height: sheetHeight)
        .alert("删除这个供应商模型？", isPresented: $draft.confirmDelete) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                if let src = source { store.removeRemote(id: src.id) }
                dismiss()
            }
        } message: {
            Text(verbatim: deleteMessage)
        }
    }

    /// 添加 / 编辑单个模型：供应商只读，只有模型 ID 可改。
    @ViewBuilder
    private var modelSection: some View {
        Section {
            LabeledContent("供应商") {
                Text(draft.providerName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            TextField("模型 ID", text: $draft.model)
                .font(.system(.body, design: .monospaced))
        } footer: {
            if draft.modelTouched && draft.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ProviderFormNote("模型 ID 不能为空", tone: .danger)
            }
        }
    }

    /// 新增供应商：名称、可选主页 + 凭据、接口协议、额外请求头。
    @ViewBuilder
    private var connectionSections: some View {
        Section {
            TextField("名称", text: $draft.providerName)
            ProviderHomepageField(text: $draft.homepage)
            LabeledContent("API Key") { apiKeyField }
        } header: {
            Text("供应商")
        } footer: {
            VStack(alignment: .leading, spacing: 2) {
                if draft.providerTouched, let error = providerError {
                    ProviderFormNote(error, tone: .danger)
                }
                ProviderHomepageNote(raw: draft.homepage)
            }
        }

        Section {
            EndpointSettingsEditor(settings: $draft.endpoints, supportsImages: supportsImages)
        } header: {
            Text("接口协议")
        } footer: {
            ProviderFormNote("启用的协议需填写 Base URL；它是完整前缀，路由器只追加协议相对路径。")
        }

        Section {
            ForEach($draft.headers) { $row in
                HStack(spacing: 8) {
                    TextField("Header", text: $row.key, prompt: Text("名称"))
                        .labelsHidden()
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: 160)
                    TextField("值", text: $row.value, prompt: Text("值"))
                        .labelsHidden()
                        .font(.system(.caption, design: .monospaced))
                    Button {
                        draft.headers.removeAll { $0.id == row.id }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("删除这一行")
                    .accessibilityLabel("删除请求头")
                }
            }
            Button {
                draft.headers.append(HeaderRow(key: "", value: ""))
            } label: {
                Label("添加请求头", systemImage: "plus")
            }
            .buttonStyle(.borderless)
        } header: {
            Text("额外请求头")
        }
    }

    /// API Key：默认遮挡，眼睛按钮仅临时显示；两种形态共用同一份草稿文本。
    private var apiKeyField: some View {
        HStack(spacing: 6) {
            Group {
                if draft.revealKey {
                    TextField("API Key", text: $draft.apiKey, prompt: Text("可留空"))
                } else {
                    SecureField("API Key", text: $draft.apiKey, prompt: Text("可留空"))
                }
            }
            .labelsHidden()
            .font(.system(.body, design: .monospaced))
            .multilineTextAlignment(.leading)
            Button {
                draft.revealKey.toggle()
            } label: {
                Image(systemName: draft.revealKey ? "eye.slash" : "eye")
            }
            .buttonStyle(.borderless)
            .help(draft.revealKey ? "隐藏 Key" : "显示 Key")
            .accessibilityLabel(draft.revealKey ? "隐藏 API Key" : "显示 API Key")
        }
    }

    private var primaryTitle: String {
        managesConnection && draft.catalogModels == nil
            ? ProviderCatalogCopy.fetchTitle : ProviderCatalogCopy.saveTitle
    }

    private var footer: some View {
        ProviderSheetFooter(leading: {
            if draft.fetchingModels {
                ProgressView()
                    .controlSize(.small)
                Text(ProviderCatalogCopy.fetching)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if managesConnection, draft.catalogModels != nil {
                Button("返回连接设置") {
                    draft.catalogModels = nil
                    draft.selectedModels = []
                    draft.error = nil
                }
                Text(ProviderCatalogCopy.summary(returned: draft.catalogModels?.count ?? 0,
                                                 selected: draft.selectedModels.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            } else if let onBackToPresets {
                Button("返回") { onBackToPresets() }
                    .help("返回预设列表")
            }
            if source != nil {
                Button("删除") { draft.confirmDelete = true }
                    .foregroundStyle(AppDesign.danger)
                    .disabled(draft.fetchingModels)
            }
        }, trailing: {
            Button("取消") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .disabled(draft.fetchingModels)
            if managesConnection, draft.catalogModels == nil {
                Button(ProviderCatalogCopy.saveTitle) { save() }
                    .disabled(errorText != nil || draft.fetchingModels)
                    .help("暂不获取模型，先保存连接设置。需要代理的供应商：保存后到「扩展 → 出站代理」勾选并配置，再从供应商菜单获取模型列表。")
            }
            Button(primaryTitle) {
                if managesConnection, draft.catalogModels == nil {
                    Task { await fetchModels() }
                } else { save() }
            }
            .providerPrimaryAction()
            .disabled(errorText != nil || draft.fetchingModels)
        })
    }

    /// 选择阶段：标题区已说明供应商与数量，已选计数在页脚，这里只留列表。
    private func catalogSelection(_ models: [String]) -> some View {
        ProviderModelChoiceList(models: models, selection: $draft.selectedModels)
            .frame(maxHeight: .infinity)
    }

    private var parsedHeaders: [String: String] {
        var headers: [String: String] = [:]
        for row in draft.headers {
            let key = row.key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty { headers[key] = row.value }
        }
        return headers
    }

    private func fetchModels() async {
        guard errorText == nil else { return }
        draft.fetchingModels = true
        draft.error = nil
        defer { draft.fetchingModels = false }
        let remote = RemoteModel(id: UUID(), name: draft.providerName, apiKey: draft.apiKey,
                                 model: "", extraHeaders: parsedHeaders,
                                 apiEndpoints: ConfigStore.normalizedEndpoints(draft.endpoints))
        do {
            let models = try await ProviderModelCatalog.fetch(
                for: remote, settings: store.config.extensions, registry: store.registry)
            if models.isEmpty {
                draft.error = "供应商返回了空模型列表，请检查接口设置后重试"
            } else {
                draft.selectedModels = []
                draft.catalogModels = models
            }
        } catch {
            draft.error = error.localizedDescription
        }
    }

    /// 引用这个远端的路由。
    private var referencingFakes: [String] {
        guard let src = source else { return [] }
        return store.config.fakes
            .filter { $0.remoteID == src.id }
            .map(\.fakeModelID)
    }

    private var deleteMessage: String {
        let list = referencingFakes
        if list.isEmpty { return "此模型未被路由引用，其他供应商模型会保留。" }
        return "删除后以下路由将失去目标：\(list.joined(separator: ", "))"
    }

    /// 即时校验（红字）；nil = 可以保存
    private var errorText: String? {
        // 前端镜像未连接核心时不能写入；获取模型列表的入口也一并停用，避免白填一轮。
        if !store.isEditable { return CoreConfigSync.offlineMessage }
        if managesConnection {
            if draft.providerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "供应商名称不能为空"
            }
            if draft.catalogModels != nil, draft.selectedModels.isEmpty { return "请选择至少一个模型" }
        } else if draft.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "模型 ID 不能为空"
        }
        return providerError ?? homepageError ?? connectionError
    }

    /// 主页可留空；填写则必须是可用网址。仅新增供应商表单有此字段。
    private var homepageError: String? {
        guard managesConnection else { return nil }
        return ProviderHomepageInput(draft.homepage).errorMessage
    }

    private var providerError: String? {
        guard managesConnection else { return nil }
        let provider = draft.providerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = provider
        if name.isEmpty { return nil }
        if name.contains(" · ") { return "供应商名称不能包含 · 分隔符" }
        if store.config.remotes.contains(where: { splitProviderModel($0.name).provider == name }) {
            return "该供应商名称已存在"
        }
        return nil
    }

    private var connectionError: String? {
        guard managesConnection else { return nil }
        if draft.endpoints.images.enabled && !supportsImages { return EndpointSettingsEditorLogic.imagesUnavailable }
        return ConfigStore.validateEndpoints(ConfigStore.normalizedEndpoints(draft.endpoints))
    }

    private func save() {
        guard errorText == nil else { return }
        draft.error = nil
        let model = draft.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let provider = draft.providerName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let src = source {
            draft.error = store.updateModel(id: src.id, model: model)
        } else if addingModelToProvider {
            draft.error = store.addModel(provider: provider, model: model)
        } else if draft.catalogModels == nil {
            // 允许零模型保存：先落地供应商连接配置，获取模型列表与代理配置随后进行。
            draft.error = addNewProvider(provider, modelIDs: [])
        } else {
            guard let models = draft.catalogModels,
                  draft.selectedModels.isSubset(of: Set(models)) else { return }
            draft.error = addNewProvider(provider, modelIDs: draft.selectedModels.sorted())
        }
        if draft.error == nil { dismiss() }
    }

    /// 新增供应商（零个、单个或多个模型）并带上主页。
    private func addNewProvider(_ provider: String, modelIDs: [String]) -> String? {
        ProviderHomepageCommit.addProvider(
            store: store, name: provider, modelIDs: modelIDs, apiKey: draft.apiKey,
            extraHeaders: parsedHeaders, apiEndpoints: draft.endpoints, homepage: draft.homepage)
    }
}
