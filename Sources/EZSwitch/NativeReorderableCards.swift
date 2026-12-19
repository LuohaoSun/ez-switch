import SwiftUI
import CoreTransferable
import UniformTypeIdentifiers

struct CardReorderID<Value: Hashable & Codable & Sendable>: Hashable, Codable, Sendable {
    let value: Value
}

struct ProviderCardDrag: Codable, Transferable {
    let provider: String
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "local.ezswitch.provider-card"))
            .visibility(.ownProcess)
    }
}

struct RouteCardDrag: Identifiable, Codable, Transferable {
    let id: CardReorderID<UUID>
    init(_ value: UUID) { id = CardReorderID(value: value) }
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "local.ezswitch.route-card"))
            .visibility(.ownProcess)
    }
}

enum CardDragSource {
    case provider(String), route(UUID)
}

struct NativeCardDragHandle: ViewModifier {
    let source: CardDragSource
    var enabled = true

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            switch source {
            case .provider(let name): content.draggable(ProviderCardDrag(provider: name))
            case .route(let id):
                if #available(macOS 27, *) {
                    content.draggable(containerItemID: CardReorderID(value: id))
                } else {
                    content.draggable(RouteCardDrag(id))
                }
            }
        } else {
            content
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

    @ViewBuilder
    var body: some View {
        if #available(macOS 27, *) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: spacing) {
                    ForEach(sections) { section in
                        header(section)
                        if !collapsed(section), !section.items.isEmpty {
                            LazyVStack(alignment: .leading, spacing: spacing) {
                                ForEach(section.items, id: \.cardID) { item in
                                    row(item).frame(minWidth: 0, maxWidth: .infinity)
                                }
                                .reorderable(collectionID: section.collapseKey)
                            }
                            .transition(.workspaceGroup)
                        }
                    }
                }
                .background(SupplierScrollAnchor(searching: !enabled))
                .frame(minWidth: 0, maxWidth: .infinity)
                .padding(.bottom, 20)
            }
            .scrollIndicators(.never)
            .dragContainer(for: RouteCardDrag.self) { ids in ids.map { RouteCardDrag($0.value) } }
            .reorderContainer(for: RouteCardDrag.self, in: String.self, isEnabled: enabled) { difference in
                let ids = difference.sources.map(\.value)
                guard enabled, let section = sections.first(where: { $0.collapseKey == difference.destination.collectionID }) else { return }
                switch difference.destination.position {
                case .before(let target):
                    if !ids.contains(target.value) { move(ids, section.id, target.value) }
                case .end: move(ids, section.id, nil)
                }
            }
        } else {
            List {
                ForEach(sections) { section in
                    header(section)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: spacing / 2, leading: 0, bottom: spacing / 2, trailing: 0))
                    if !collapsed(section) {
                        ForEach(section.items) { item in
                            row(item)
                                .dropDestination(for: RouteCardDrag.self) { cards, location in
                                    guard enabled, let drag = cards.first, drag.id.value != item.id else { return false }
                                    let next = section.items.drop(while: { $0.id != item.id }).dropFirst().first?.id
                                    let target = location.y <= CollapsibleMetrics.headerMinHeight / 2 ? item.id : next
                                    if drag.id.value != target { move([drag.id.value], section.id, target) }
                                    return true
                                }
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                                .listRowInsets(EdgeInsets(top: spacing / 2, leading: 0, bottom: spacing / 2, trailing: 0))
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.hidden)
        }
    }

}

private extension FakeModel {
    var cardID: CardReorderID<UUID> { CardReorderID(value: id) }
}
