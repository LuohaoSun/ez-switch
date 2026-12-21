import SwiftUI
import AppKit

struct CardReorderID<Value: Hashable & Codable & Sendable>: Hashable, Codable, Sendable {
    let value: Value
}

struct ProviderCardDrag: Codable { let provider: String }
struct RouteCardDrag: Codable {
    let id: CardReorderID<UUID>
    init(_ value: UUID) { id = CardReorderID(value: value) }
}

/// 卡片与表格里的模型行各用自己的类型。只在本进程注册，不依赖系统的 UTI 声明。
enum CardDragSource: Equatable, Sendable {
    case provider(String), route(UUID)

    static func type(for kind: OrganizationKind) -> String {
        kind == .provider ? "local.ezswitch.provider-card" : "local.ezswitch.route-card"
    }

    var kind: OrganizationKind {
        switch self { case .provider: return .provider; case .route: return .route }
    }

    func itemProvider() -> NSItemProvider {
        let item = NSItemProvider()
        item.registerDataRepresentation(forTypeIdentifier: Self.type(for: kind), visibility: .ownProcess) { complete in
            do {
                switch self {
                case .provider(let name): complete(try JSONEncoder().encode(ProviderCardDrag(provider: name)), nil)
                case .route(let id): complete(try JSONEncoder().encode(RouteCardDrag(id)), nil)
                }
            } catch { complete(nil, error) }
            return nil
        }
        return item
    }

    static func load(_ provider: NSItemProvider, kind: OrganizationKind,
                     receive: @escaping @MainActor (CardDragSource) -> Void) -> Bool {
        let identifier = type(for: kind)
        guard provider.hasItemConformingToTypeIdentifier(identifier) else { return false }
        provider.loadDataRepresentation(forTypeIdentifier: identifier) { data, _ in
            guard let data else { return }
            let source: CardDragSource
            switch kind {
            case .provider:
                guard let card = try? JSONDecoder().decode(ProviderCardDrag.self, from: data) else { return }
                source = .provider(card.provider)
            case .route:
                guard let card = try? JSONDecoder().decode(RouteCardDrag.self, from: data) else { return }
                source = .route(card.id.value)
            }
            DispatchQueue.main.async { receive(source) }
        }
        return true
    }
}

/// 用同一落点处理分组标题和卡片，避免拖入卡片后被嵌套的系统排序容器接管。
struct CardDropTarget: ViewModifier {
    let kind: OrganizationKind
    let enabled: Bool
    var inserting = false
    let receive: @MainActor (CardDragSource, Bool) -> Void
    @StateObject private var hover = Hover()
    private enum Placement { case before, after }
    private final class Hover: ObservableObject {
        @Published var placement: Placement?
    }

    func body(content: Content) -> some View {
        content.overlay {
            if let placement = hover.placement {
                if inserting {
                    Rectangle().fill(AppDesign.brand).frame(height: 3)
                        .frame(maxHeight: .infinity, alignment: placement == .before ? .top : .bottom)
                        .allowsHitTesting(false)
                } else {
                    RoundedRectangle(cornerRadius: AppDesign.Radius.row)
                        .strokeBorder(AppDesign.brand, lineWidth: 2).allowsHitTesting(false)
                }
            }
        }
        .contentShape(Rectangle())
        .onDrop(of: enabled ? [CardDragSource.type(for: kind)] : [], delegate: Target(
            kind: kind, enabled: enabled, placement: $hover.placement, receive: receive))
    }

    private struct Target: DropDelegate {
        let kind: OrganizationKind
        let enabled: Bool
        @Binding var placement: Placement?
        let receive: @MainActor (CardDragSource, Bool) -> Void
        var types: [String] { [CardDragSource.type(for: kind)] }
        func validateDrop(info: DropInfo) -> Bool { enabled && info.hasItemsConforming(to: types) }
        func dropEntered(info: DropInfo) { update(info) }
        func dropExited(info: DropInfo) { placement = nil }
        func dropUpdated(info: DropInfo) -> DropProposal? {
            update(info)
            return DropProposal(operation: .move)
        }
        func update(_ info: DropInfo) {
            let next: Placement = info.location.y < CollapsibleMetrics.headerMinHeight / 2 ? .before : .after
            if placement != next { placement = next }
        }
        func performDrop(info: DropInfo) -> Bool {
            placement = nil
            let items = info.itemProviders(for: types)
            guard enabled, items.count == 1, let item = items.first else { return false }
            let before = info.location.y < CollapsibleMetrics.headerMinHeight / 2
            return CardDragSource.load(item, kind: kind) { source in receive(source, before) }
        }
    }
}

struct NativeReorderableCards<Header: View, Row: View>: View {
    let sections: [WorkspaceSection<FakeModel>]
    let spacing: CGFloat
    var enabled = true
    let collapsed: (WorkspaceSection<FakeModel>) -> Bool
    let move: ([UUID], String?, UUID?) -> Void
    @ViewBuilder let header: (WorkspaceSection<FakeModel>) -> Header
    @ViewBuilder let row: (FakeModel) -> Row

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: spacing) {
                ForEach(sections) { section in
                    header(section)
                    if !collapsed(section), !section.items.isEmpty {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(section.items) { item in
                                row(item).frame(minWidth: 0, maxWidth: .infinity)
                                    .padding(.vertical, spacing / 2)
                                    .modifier(CardDropTarget(kind: .route, enabled: enabled, inserting: true) { source, before in
                                        guard case .route(let id) = source, id != item.id else { return }
                                        let next = section.items.drop(while: { $0.id != item.id }).dropFirst().first?.id
                                        let anchor = before ? item.id : next
                                        if id != anchor { move([id], section.id, anchor) }
                                    })
                            }
                        }
                        .padding(.vertical, -spacing / 2)
                        .transition(.workspaceGroup)
                    }
                }
            }
            .background(SupplierScrollAnchor(searching: !enabled))
            .frame(minWidth: 0, maxWidth: .infinity)
            .padding(.bottom, 20)
        }
        .scrollIndicators(.never)
    }
}
