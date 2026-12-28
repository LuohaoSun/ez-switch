import SwiftUI

/// 弹窗内联展开的路由。首次打开默认展开第一条路由（与设计稿一致），
/// 之后的展开 / 收起完全跟随用户操作；同一时刻只展开一条路由。
@MainActor
final class MainMenuState: ObservableObject {
    @Published private(set) var expandedRouteID: UUID?
    private var hasExplicitChoice = false

    func effectiveExpandedRouteID(defaultRouteID: UUID?) -> UUID? {
        hasExplicitChoice ? expandedRouteID : (expandedRouteID ?? defaultRouteID)
    }

    func toggle(_ routeID: UUID, currentlyExpanded: Bool) {
        hasExplicitChoice = true
        expandedRouteID = currentlyExpanded ? nil : routeID
    }

    func collapse() {
        hasExplicitChoice = true
        expandedRouteID = nil
    }
}

/// 主菜单弹窗与测试共用的路由快照逻辑：组顺序、候选顺序与运行期当前模型
/// 都沿用面板和原原生菜单的口径。
@MainActor
enum MainMenuRouting {
    static func sections(for store: ConfigStore) -> [MenuPresentation.RouteSection] {
        MenuPresentation.routeSections(store.config.fakes, groups: store.groups(.route)) {
            store.groupID(.route, member: $0)
        }
    }

    static func firstRouteID(in sections: [MenuPresentation.RouteSection]) -> UUID? {
        sections.first?.routes.first?.id
    }

    static func candidates(for route: FakeModel, in store: ConfigStore) -> [RemoteModel] {
        route.orderedRemoteIDs.compactMap { id in
            store.config.remotes.first { $0.id == id }
        }
    }

    static func currentRemoteID(for route: FakeModel, in store: ConfigStore) -> UUID? {
        store.router.activeRemoteID(fakeID: route.id)
    }

    static func currentLabel(for route: FakeModel, in store: ConfigStore) -> String {
        guard let active = currentRemoteID(for: route, in: store) else { return "未绑定" }
        return store.config.remotes.first { $0.id == active }?.routeLabel ?? "未绑定"
    }

    /// 选中候选即切换运行期首选；已选项再次点击不取消，只收起列表。
    static func select(_ remote: RemoteModel, for route: FakeModel, in store: ConfigStore,
                       state: MainMenuState) {
        if currentRemoteID(for: route, in: store) != remote.id {
            store.selectRouteModel(fakeID: route.id, remoteID: remote.id)
        }
        state.collapse()
    }
}
