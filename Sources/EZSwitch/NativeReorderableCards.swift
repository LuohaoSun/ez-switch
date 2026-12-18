import SwiftUI
import CoreTransferable
import UniformTypeIdentifiers

struct CardReorderID<Value: Hashable & Codable & Sendable>: Hashable, Codable, Sendable {
    let value: Value
}

private struct CardDragItem<Item: Identifiable>: Identifiable, Transferable where Item.ID: Hashable & Codable & Sendable {
    let item: Item
    var id: CardReorderID<Item.ID> { CardReorderID(value: item.id) }

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .data) { card in
            try JSONEncoder().encode(card.id)
        }
    }
}

struct NativeCardDragHandle<ID: Hashable & Codable & Sendable>: ViewModifier {
    let id: ID
    var enabled = true

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 27, *), enabled {
            content.draggable(containerItemID: CardReorderID(value: id))
        } else {
            content
        }
    }
}

struct NativeReorderableCards<Item: Identifiable, Header: View, Row: View>: View where Item.ID: Hashable & Codable & Sendable {
    let sections: [WorkspaceSection<Item>]
    let spacing: CGFloat
    var enabled = true
    let collapsed: (WorkspaceSection<Item>) -> Bool
    let move: ([Item.ID], Item.ID?) -> Void
    @ViewBuilder let header: (WorkspaceSection<Item>) -> Header
    @ViewBuilder let row: (Item) -> Row

    @ViewBuilder
    var body: some View {
        if #available(macOS 27, *) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: spacing) {
                    ForEach(sections) { section in
                        header(section)
                        if !collapsed(section), !section.items.isEmpty {
                            reorderableSection(section.items)
                        }
                    }
                }
                .background(SupplierScrollAnchor(searching: !enabled))
                .frame(minWidth: 0, maxWidth: .infinity)
                .padding(.bottom, 20)
            }
            .scrollIndicators(.never)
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
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                                .listRowInsets(EdgeInsets(top: spacing / 2, leading: 0, bottom: spacing / 2, trailing: 0))
                                .moveDisabled(!enabled)
                        }
                        .onMove { offsets, destination in
                            guard enabled else { return }
                            let items = section.items
                            move(offsets.map { items[$0].id }, destination < items.count ? items[destination].id : nil)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.hidden)
        }
    }

    // 每组独立排序，跨组移动只通过明确的「移至分组」操作。
    @available(macOS 27, *)
    private func reorderableSection(_ items: [Item]) -> some View {
        LazyVStack(alignment: .leading, spacing: spacing) {
            ForEach(items.map { CardDragItem(item: $0) }) { card in
                row(card.item).frame(minWidth: 0, maxWidth: .infinity)
            }
            .reorderable()
        }
        .dragContainer(for: CardDragItem<Item>.self) { ids in
            let sourceIDs = Set(ids.map(\.value))
            return items.filter { sourceIDs.contains($0.id) }.map { CardDragItem(item: $0) }
        }
        .reorderContainer(for: CardDragItem<Item>.self, isEnabled: enabled) { difference in
            let ids = difference.sources.map(\.value)
            guard enabled, Set(ids).isSubset(of: Set(items.map(\.id))) else { return }
            switch difference.destination.position {
            case .before(let target): move(ids, target.value)
            case .end: move(ids, nil)
            }
        }
    }
}
