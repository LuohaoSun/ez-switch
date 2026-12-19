import SwiftUI

/// 前端只指定源、目标和配置版本。地址、认证和每个模型的协议设置全部在核心内复制。
struct ProviderCopy: Codable, Sendable {
    static let path = "/api/v1/providers/copy"
    let source: String
    let name: String
    let baseRevision: UInt64

    static func suggestedName(for source: String, in config: AppConfig) -> String {
        let names = Set(config.remotes.map { splitProviderModel($0.name).provider })
        let base = source + " 副本"
        if !names.contains(base) { return base }
        var n = 2
        while names.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    @MainActor func apply(in store: ConfigStore) throws -> CoreConfigSnapshot {
        guard store.coreSync == nil else { throw CoreConfigError.notCoreHost }
        guard baseRevision == store.coreRevision else { throw CoreConfigError.conflict(store.coreSnapshot()) }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains(" · "), !name.contains(where: \.isNewline) else {
            throw CoreConfigError.invalid("请输入有效的供应商名称，不能包含分隔符「 · 」。")
        }
        var config = store.config
        let members = config.remotes.filter { splitProviderModel($0.name).provider == source }
        guard !members.isEmpty else { throw CoreConfigError.invalid("原供应商已不存在。") }
        guard members.allSatisfy({ $0.source.isAPI }) else { throw CoreConfigError.invalid("连接器供应商不支持复制。") }
        guard !config.remotes.contains(where: { splitProviderModel($0.name).provider == name }) else {
            throw CoreConfigError.invalid("该供应商名称已存在。")
        }
        let copies = members.map { member in
            var copy = member
            copy.id = UUID()
            copy.name = "\(name) · \(member.model)"
            return copy
        }
        config.remotes.append(contentsOf: copies)
        var groups = try OrganizationIndex(config.extensions, kind: .provider)
        if let group = groups.membership[source] {
            groups.membership[name] = group
            groups.write(to: &config.extensions, kind: .provider)
        }
        BuiltinExtensions.providerCopied(from: source, to: name, in: &config)
        let edit = CoreConfigEdit(baseRevision: baseRevision, config: config)
        return try store.applyCoreEdit(JSONEncoder().encode(edit))
    }
}

private final class CopyDraft: ObservableObject {
    @Published var name: String
    @Published var error: String?
    @Published var saving = false
    let revision: UInt64
    init(name: String, revision: UInt64) { self.name = name; self.revision = revision }
}

struct ProviderCopySheet: View {
    @ObservedObject var store: ConfigStore
    let source: String
    @StateObject private var draft: CopyDraft
    @Environment(\.dismiss) private var dismiss

    init(store: ConfigStore, source: String) {
        self.store = store
        self.source = source
        _draft = StateObject(wrappedValue: CopyDraft(name: ProviderCopy.suggestedName(for: source, in: store.config),
                                                     revision: store.coreRevision))
    }

    var body: some View {
        VStack(spacing: 0) {
            ProviderSheetHeader(title: "复制供应商", subtitle: source, symbol: "doc.on.doc")
            Form {
                Section {
                    TextField("新名称", text: $draft.name).disabled(draft.saving)
                        .onChange(of: draft.name) { _ in draft.error = nil }
                } footer: {
                    ProviderFormNote("复制全部模型、连接配置、主页、分组和出站代理设置。原有路由保持不变。")
                    if let error = draft.error { ProviderFormNote(error, tone: .danger) }
                }
            }.providerSheetForm()
            ProviderSheetFooter {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(draft.saving)
                Button(draft.saving ? "正在创建…" : "创建副本") {
                    draft.saving = true
                    Task {
                        defer { draft.saving = false }
                        let copy = ProviderCopy(source: source, name: draft.name, baseRevision: draft.revision)
                        do {
                            if let sync = store.coreSync { try await sync.copyProvider(copy) }
                            else { _ = try copy.apply(in: store) }
                            dismiss()
                        } catch { draft.error = error.localizedDescription }
                    }
                }.providerPrimaryAction()
                    .disabled(draft.saving || !store.isEditable || draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .interactiveDismissDisabled(draft.saving)
        .providerSheetFrame(width: ProviderSheetLayout.compactWidth, height: 285)
    }
}
