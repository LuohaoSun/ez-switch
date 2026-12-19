import SwiftUI

private final class GroupDraft: ObservableObject {
    @Published var editing = false
    @Published var confirming = false
    @Published var failure: String?
    @Published var targeted = false
    @Published var name: String

    init(name: String = "") { self.name = name }
}

private extension OrganizationKind {
    var title: String {
        switch self {
        case .provider: return "供应商"
        case .route: return "路由"
        }
    }
}

struct NewGroupButton: View {
    let store: ConfigStore
    let kind: OrganizationKind
    @StateObject private var draft = GroupDraft()

    var body: some View {
        Button { draft.editing = true } label: {
            Image(systemName: "folder.badge.plus")
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help("新建\(kind.title)分组")
        .accessibilityLabel("新建\(kind.title)分组")
        .sheet(isPresented: $draft.editing) {
            GroupNameSheet(store: store, kind: kind, group: nil)
        }
    }
}

private struct GroupNameSheet: View {
    let store: ConfigStore
    let kind: OrganizationKind
    let group: OrganizationGroup?
    @StateObject private var draft: GroupDraft
    @Environment(\.dismiss) private var dismiss

    init(store: ConfigStore, kind: OrganizationKind, group: OrganizationGroup?) {
        self.store = store
        self.kind = kind
        self.group = group
        _draft = StateObject(wrappedValue: GroupDraft(name: group?.name ?? ""))
    }

    var body: some View {
        VStack(spacing: 0) {
            ProviderSheetHeader(title: (group == nil ? "新建" : "重命名") + kind.title + "分组",
                                symbol: "folder")
            Form {
                Section {
                    TextField("分组名称", text: $draft.name)
                        .onChange(of: draft.name) { _ in draft.failure = nil }
                } footer: {
                    if let failure = draft.failure { ProviderFormNote(failure, tone: .danger) }
                }
            }
            .providerSheetForm()
            ProviderSheetFooter {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(group == nil ? "创建" : "保存") {
                    do {
                        if let group { try store.renameGroup(kind, id: group.id, name: draft.name) }
                        else { try store.createGroup(kind, name: draft.name) }
                        dismiss()
                    } catch { draft.failure = error.localizedDescription }
                }
                .providerPrimaryAction()
                .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.name == group?.name)
            }
        }
        .providerSheetFrame(width: ProviderSheetLayout.compactWidth, height: 218)
    }
}

/// 下方分组随布局移动，内容从标题下揭开，不缩放卡片和原生表格。
private struct GroupReveal: AnimatableModifier {
    var animatableData: CGFloat

    func body(content: Content) -> some View {
        content.mask(alignment: .top) {
            Rectangle().scaleEffect(x: 1, y: animatableData, anchor: .top)
        }
    }
}

extension AnyTransition {
    static var workspaceGroup: AnyTransition {
        .modifier(active: GroupReveal(animatableData: 0), identity: GroupReveal(animatableData: 1))
            .combined(with: .opacity)
    }
}

struct OrganizationHeader: View {
    let store: ConfigStore
    let kind: OrganizationKind
    let group: OrganizationGroup?
    let count: Int
    let collapsed: Bool
    let toggle: () -> Void
    var acceptsCards = true
    @StateObject private var draft = GroupDraft()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { toggle() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).frame(width: 12)
                        .rotationEffect(.degrees(collapsed ? 0 : 90))
                        .accessibilityHidden(true)
                    Text(group?.name ?? "未分组").font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(String(count)).font(.caption.monospacedDigit())
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(collapsed ? "已折叠" : "已展开")
            if let group {
                Menu { actions(group) } label: {
                    Image(systemName: "ellipsis").frame(width: 22, height: 22)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("管理分组 \(group.name)")
            }
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .background(draft.targeted ? AppDesign.brand.opacity(0.16) : .clear,
                    in: RoundedRectangle(cornerRadius: AppDesign.Radius.row))
        .contentShape(Rectangle())
        .modifier(GroupCardTarget(store: store, kind: kind, groupID: group?.id, enabled: acceptsCards,
                                  targeted: $draft.targeted, failure: $draft.failure))
        .contextMenu { if let group { actions(group) } }
        .sheet(isPresented: $draft.editing) {
            if let group { GroupNameSheet(store: store, kind: kind, group: group) }
        }
        .alert("删除分组“\(group?.name ?? "")”？", isPresented: $draft.confirming) {
            Button("取消", role: .cancel) {}
            Button("删除分组", role: .destructive) {
                guard let group else { return }
                do { try store.deleteGroup(kind, id: group.id) }
                catch { draft.failure = error.localizedDescription }
            }
        } message: {
            Text("组内\(kind.title)将移至“未分组”，原有配置和路由顺序保持不变。")
        }
        .groupFailure($draft.failure)
    }

    @ViewBuilder private func actions(_ group: OrganizationGroup) -> some View {
        let groups = store.groups(kind)
        Button("重命名…") { draft.editing = true }
        Button("上移") { move(group, by: -1) }.disabled(groups.first?.id == group.id)
        Button("下移") { move(group, by: 1) }.disabled(groups.last?.id == group.id)
        Divider()
        Button("删除分组…", role: .destructive) { draft.confirming = true }
    }

    private func move(_ group: OrganizationGroup, by offset: Int) {
        do { try store.reorderGroup(kind, id: group.id, by: offset) }
        catch { draft.failure = error.localizedDescription }
    }
}

/// 空组、折叠组和「未分组」也始终有标题落点。只接收同栏卡片，模型行仍由原生表格处理。
private struct GroupCardTarget: ViewModifier {
    let store: ConfigStore
    let kind: OrganizationKind
    let groupID: String?
    let enabled: Bool
    @Binding var targeted: Bool
    @Binding var failure: String?

    @ViewBuilder func body(content: Content) -> some View {
        if !enabled { content }
        else if kind == .provider {
            content.dropDestination(for: ProviderCardDrag.self) { cards, _ in
                guard cards.count == 1, let card = cards.first else { return false }
                do { try store.moveToGroup(.provider, member: card.provider, id: groupID); return true }
                catch { failure = error.localizedDescription; return false }
            } isTargeted: { targeted = $0 }
        } else {
            content.dropDestination(for: RouteCardDrag.self) { cards, _ in
                guard !cards.isEmpty else { return false }
                do { try store.dropRoutes(cards.map(\.id.value), in: groupID, before: nil); return true }
                catch { failure = error.localizedDescription; return false }
            } isTargeted: { targeted = $0 }
        }
    }
}

struct MoveGroupMenu: View {
    let store: ConfigStore
    let kind: OrganizationKind
    let member: String
    @StateObject private var draft = GroupDraft()

    var body: some View {
        let groups = store.groups(kind)
        if !groups.isEmpty {
            Menu("移至分组") {
                Picker("分组", selection: Binding<String?>(
                    get: { store.groupID(kind, member: member) },
                    set: { id in
                        do { try store.moveToGroup(kind, member: member, id: id) }
                        catch { draft.failure = error.localizedDescription }
                    }
                )) {
                    ForEach(groups) { group in Text(group.name).tag(Optional(group.id)) }
                    Text("未分组").tag(String?.none)
                }
                .pickerStyle(.inline).labelsHidden()
            }
            .groupFailure($draft.failure)
        }
    }
}

private extension View {
    func groupFailure(_ failure: Binding<String?>) -> some View {
        alert("无法修改分组", isPresented: Binding(
            get: { failure.wrappedValue != nil }, set: { if !$0 { failure.wrappedValue = nil } }
        )) { Button("好", role: .cancel) {} } message: { Text(failure.wrappedValue ?? "") }
    }
}
