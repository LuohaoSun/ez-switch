import AppKit
import SwiftUI

/// 主图标点击后的 SwiftUI 弹窗：品牌与实时状态、分组路由原地展开切换、
/// 面板与退出入口。Store、更新器与偏好都由本视图直接观察，
/// 弹窗打开期间核心错误、运行状态、更新提示与路由配置变化都会原地刷新。
@MainActor
struct MainMenuPopover: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject private var updater = UpdateChecker.shared
    @ObservedObject private var preferences = CorePreferences.shared
    @StateObject private var state: MainMenuState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let dismiss: () -> Void
    let openSettings: (SettingsSection?) -> Void
    let quit: () -> Void

    /// 打开面板与退出都在关闭弹窗后执行。
    init(store: ConfigStore, dismiss: @escaping () -> Void) {
        self.init(store: store, dismiss: dismiss,
                  openSettings: { section in
                      AppWindowCoordinator.shared.showSettings(store: store, section: section)
                  },
                  quit: { NSApplication.shared.terminate(nil) })
    }

    /// 测试入口：注入窗口与退出动作。
    init(store: ConfigStore, dismiss: @escaping () -> Void,
         openSettings: @escaping (SettingsSection?) -> Void,
          quit: @escaping () -> Void, state: MainMenuState? = nil) {
        _state = StateObject(wrappedValue: state ?? MainMenuState())
        self.store = store
        self.dismiss = dismiss
        self.openSettings = openSettings
        self.quit = quit
    }

    var body: some View {
        let sections = MainMenuRouting.sections(for: store)
        let expandedRouteID = state.effectiveExpandedRouteID(
            defaultRouteID: MainMenuRouting.firstRouteID(in: sections))
        VStack(alignment: .leading, spacing: 0) {
            header
            if let error = store.serverError {
                errorNotice(error).padding(.top, 10)
            }
            if let release = updater.availableRelease {
                updateNotice(release).padding(.top, 10)
            }
            routeCard(sections: sections, expandedRouteID: expandedRouteID).padding(.top, 12)
            footer.padding(.top, 10)
        }
        .padding(13)
        .frame(width: 404)
        .background(AppDesign.canvas)
        .onExitCommand(perform: dismiss)
        .accessibilityElement(children: .contain)
    }

    // MARK: - 头部与实时状态

    private var status: (text: String, dot: Color) {
        let failed = store.serverError != nil
        let running = store.runningPort != nil
        let text = MenuPresentation.statusText(failed: failed, running: running, mode: preferences.mode)
        let dot: Color = failed ? AppDesign.danger : (running ? AppDesign.success : .secondary)
        return (text, dot)
    }

    private var header: some View {
        let current = status
        return HStack(spacing: 9) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(AppDesign.brand)
                .frame(width: 19, height: 19)
                .accessibilityHidden(true)
            Text(AppBrand.name)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Circle()
                    .fill(current.dot)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(current.text)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(AppBrand.name)，\(current.text)")
        .accessibilityAddTraits(.isHeader)
    }

    private func errorNotice(_ error: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(AppDesign.danger)
                .accessibilityHidden(true)
            Text(MenuPresentation.truncated(error, limit: MenuPresentation.errorLimit, edge: .end))
                .font(.system(size: 12))
                .foregroundStyle(AppDesign.danger)
                .lineLimit(1)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(CardSurfaceModifier(cornerRadius: 10))
        .help(error)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("启动失败")
        .accessibilityValue(error)
    }

    private func updateNotice(_ release: UpdateRelease) -> some View {
        MainMenuRowButton(minHeight: 31, action: {
            dismiss()
            openSettings(.general)
        }) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AppDesign.brand)
                    .accessibilityHidden(true)
                Text("新版本 \(release.version) 可用…")
                    .font(.system(size: 12))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
        .modifier(CardSurfaceModifier(cornerRadius: 10))
        .help("新版本 \(release.version) 可用，打开通用设置")
        .accessibilityLabel("新版本 \(release.version) 可用，打开通用设置")
    }

    // MARK: - 路由

    /// 路由卡片的高度上限；超过后只在卡片内滚动，页头、状态提示与底部入口保持可见可操作。
    private static let routeCardMaxHeight: CGFloat = 420
    private static let groupHeight: CGFloat = 31
    private static let rowHeight: CGFloat = 37
    private static let fallbackHeight: CGFloat = 32

    private func routeCard(sections: [MenuPresentation.RouteSection],
                           expandedRouteID: UUID?) -> some View {
        let routes = sections.flatMap(\.routes)
        let expanded = routes.first { $0.id == expandedRouteID }
        let candidates = expanded.map { MainMenuRouting.candidates(for: $0, in: store) } ?? []
        // 按首次打开时默认展开的第一条路由预留空间。切换展开项时不改变
        // NSPopover 的首选高度，避免 AppKit 重新定位弹窗与 SwiftUI 动画相互干扰。
        let initialCount = routes.first.map { first in
            first.id == expandedRouteID ? candidates.count : MainMenuRouting.candidates(for: first, in: store).count
        } ?? 0
        let choicesHeight = Self.fallbackHeight + CGFloat(max(1, initialCount)) * Self.rowHeight + 6
        let rowsHeight = CGFloat(routes.count) * Self.rowHeight + CGFloat(sections.count) * Self.groupHeight
        let contentHeight = routes.isEmpty ? 50 : rowsHeight + 8 + choicesHeight
        // 保持同一个滚动容器，避免越过高度上限时重建路由行、打断动画或改变可用宽度。
        return ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                if sections.isEmpty {
                    Text("暂无路由，请在面板中添加")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 13)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(sections) { section in
                        Text(MenuPresentation.truncated(section.title, limit: MenuPresentation.candidateLimit))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(section.title)
                            .padding(.horizontal, 10)
                            .frame(height: Self.groupHeight, alignment: .center)
                            .offset(y: 4)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(section.routes) { route in
                            routeRow(route, isExpanded: expandedRouteID == route.id, candidates: candidates)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 1)
            .padding(.bottom, 7)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: expandedRouteID)
        }
        .frame(height: min(contentHeight, Self.routeCardMaxHeight))
        .modifier(CardSurfaceModifier(cornerRadius: 13))
    }

    private func routeRow(_ route: FakeModel, isExpanded: Bool,
                          candidates: [RemoteModel]) -> some View {
        let current = MainMenuRouting.currentLabel(for: route, in: store)
        return VStack(spacing: 0) {
            MainMenuRowButton(minHeight: Self.rowHeight, action: {
                state.toggle(route.id, currentlyExpanded: isExpanded)
            }) {
                HStack(spacing: 8) {
                    Text(MenuPresentation.truncated(route.fakeModelID, limit: MenuPresentation.routeNameLimit))
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(MenuPresentation.truncated(current, limit: MenuPresentation.currentRouteLimit))
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 13, height: 13)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
            }
            .help("\(route.fakeModelID)：\(current)")
            .accessibilityLabel("\(route.fakeModelID)，当前 \(current)")
            .accessibilityValue(isExpanded ? "已展开" : "已收起")

            if isExpanded {
                VStack(spacing: 0) {
                    HStack {
                        Text("自动切换").font(.callout).accessibilityHidden(true)
                        Spacer()
                        RouteAutoFallbackToggle(store: store, route: route).labelsHidden()
                    }
                    .padding(.horizontal, 12)
                    .frame(height: Self.fallbackHeight)
                    .overlay(alignment: .bottom) { Divider().padding(.horizontal, 10) }
                    choices(candidates, route: route)
                }
                .padding(3)
                .background(AppDesign.inset,
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .transition(.opacity)
            }
        }
        .clipped()
    }

    @ViewBuilder
    private func choices(_ candidates: [RemoteModel], route: FakeModel) -> some View {
        if candidates.isEmpty {
            Text("尚未添加模型")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .frame(height: Self.rowHeight)
        } else {
            let activeID = MainMenuRouting.currentRemoteID(for: route, in: store)
            VStack(spacing: 0) {
                ForEach(candidates) { remote in
                    let isActive = activeID == remote.id
                    MainMenuRowButton(minHeight: Self.rowHeight, action: {
                        MainMenuRouting.select(remote, for: route, in: store, state: state)
                    }) {
                        HStack(spacing: 10) {
                            Group {
                                if isActive {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(AppDesign.brand)
                                } else {
                                    Color.clear
                                }
                            }
                            .frame(width: 15, height: 15)
                            .accessibilityHidden(true)
                            Text(MenuPresentation.truncated(remote.routeLabel, limit: MenuPresentation.candidateLimit))
                                .font(.system(size: 13))
                                .foregroundStyle(isActive ? AppDesign.brand : Color.primary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.leading, 13)
                    }
                    .help(remote.routeLabel)
                    .accessibilityLabel(remote.routeLabel)
                    .accessibilityValue(isActive ? "当前使用" : "")
                    .accessibilityAddTraits(isActive ? .isSelected : AccessibilityTraits())
                }
            }
        }
    }

    // MARK: - 底部入口

    private var footer: some View {
        HStack(spacing: 0) {
            footerButton("打开面板", symbol: "sidebar.left", tint: AppDesign.brand,
                         help: "打开供应商与路由", accessibilityLabel: "打开供应商与路由") {
                dismiss()
                openSettings(.models)
            }
            footerDivider
            footerButton("退出", symbol: "power", tint: .secondary,
                         help: "退出 \(AppBrand.name)", accessibilityLabel: "退出 \(AppBrand.name)") {
                dismiss()
                quit()
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        .padding(5)
        .modifier(CardSurfaceModifier(cornerRadius: 13))
    }

    private func footerButton(_ title: String, symbol: String, tint: Color, help: String,
                              accessibilityLabel: String, action: @escaping () -> Void) -> some View {
        MainMenuRowButton(minHeight: 31, action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: 17, height: 17)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .fixedSize()
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .help(help)
        .accessibilityLabel(accessibilityLabel)
    }

    private var footerDivider: some View {
        Rectangle()
            .fill(AppDesign.cardBorder)
            .frame(width: 1, height: 15)
            .accessibilityHidden(true)
    }
}

/// 悬停反馈统一的整行按钮：路由、候选、更新提示与底部入口共用。
private struct MainMenuRowButton<Content: View>: View {
    let minHeight: CGFloat
    let action: () -> Void
    @ViewBuilder let content: () -> Content
    @StateObject private var hover = HoverState()

    init(minHeight: CGFloat = 37, action: @escaping () -> Void,
         @ViewBuilder content: @escaping () -> Content) {
        self.minHeight = minHeight
        self.action = action
        self.content = content
    }

    var body: some View {
        Button(action: action) {
            content()
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
                .background(hover.isHovered ? AppDesign.hover : Color.clear,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .onHover { hover.isHovered = $0 }
    }
}
