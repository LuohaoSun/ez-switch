import SwiftUI

extension ConfigStore {
    /// 面板打开期间候选顺序可能已被其他窗口修改，写入时始终取最新配置。
    @MainActor
    func routeAutoFallbackBinding(for routeID: UUID) -> Binding<Bool> {
        Binding(get: {
            self.config.fakes.first { $0.id == routeID }?.autoFallback ?? false
        }, set: { enabled in
            guard let route = self.config.fakes.first(where: { $0.id == routeID }),
                  route.autoFallback != enabled else { return }
            self.setRouteTargets(fakeID: routeID, remoteIDs: route.orderedRemoteIDs, autoFallback: enabled)
        })
    }
}

@MainActor
struct RouteAutoFallbackToggle: View {
    let store: ConfigStore
    let route: FakeModel

    var body: some View {
        Toggle("自动切换", isOn: store.routeAutoFallbackBinding(for: route.id))
            .toggleStyle(.switch)
            .controlSize(.small)
            .font(.caption)
            .accessibilityLabel("\(route.fakeModelID) 自动切换")
            .help("当前模型发生可重试的错误时，自动切换到下一个候选模型")
    }
}
