import AppKit
import SwiftUI
import Testing
@testable import EZSwitch

@Suite("Main menu popover")
struct MainMenuTests {
    private func remote(_ provider: String, _ model: String) -> RemoteModel {
        RemoteModel(id: UUID(), name: "\(provider) · \(model)", apiKey: "k", model: model,
                    extraHeaders: [:], apiEndpoints: .all(baseURL: "https://example.com"))
    }

    // MARK: - 状态栏 SF Symbol 图标

    @Test func statusSymbolFollowsFailureThenStoppedThenUpdate() {
        #expect(MenuPresentation.statusSymbolPointSize == 14)
        #expect(MenuPresentation.statusSymbol(failed: true, running: true, updateAvailable: true) == "exclamationmark.triangle")
        #expect(MenuPresentation.statusSymbol(failed: false, running: false, updateAvailable: true) == "network.slash")
        #expect(MenuPresentation.statusSymbol(failed: false, running: true, updateAvailable: true) == "arrow.down.circle")
        #expect(MenuPresentation.statusSymbol(failed: false, running: true, updateAvailable: false) == "arrow.triangle.branch")
        #expect(MenuPresentation.statusText(failed: false, running: true) == "运行中")
        #expect(MenuPresentation.statusText(failed: false, running: false) == "未运行")
        #expect(MenuPresentation.statusText(failed: true, running: true) == "启动失败")
    }

    @MainActor @Test func statusImageUsesTemplateSFSymbol() throws {
        _ = NSApplication.shared
        for symbol in ["exclamationmark.triangle", "network.slash", "arrow.down.circle", "arrow.triangle.branch"] {
            let image = try #require(MainStatusItem.statusImage(symbol: symbol, description: symbol))
            #expect(image.isTemplate)
            #expect(image.size.width > 0 && image.size.height > 0)
        }
        #expect(MainStatusItem.statusImage(symbol: "not.a.real.symbol", description: "无效") == nil)
    }

    @MainActor @Test func statusButtonShowsSFSymbolAndUpdatesAccessibilityText() throws {
        _ = NSApplication.shared
        let button = NSStatusBarButton(frame: NSRect(x: 0, y: 0, width: 32, height: 24))
        let cases: [(Bool, Bool, String?, CoreMode)] = [
            (false, true, nil, .local),
            (false, false, nil, .local),
            (true, true, nil, .local),
            (false, false, nil, .local),
            (false, true, "2.1.0", .local),
            (false, true, nil, .connect),
            (false, false, nil, .connect),
        ]
        for (failed, running, version, mode) in cases {
            MainStatusItem.applyStatus(failed: failed, running: running, updateVersion: version,
                                       mode: mode, to: button)
            let label = MenuPresentation.accessibilityLabel(failed: failed, running: running,
                                                            updateVersion: version, mode: mode)
            let symbol = MenuPresentation.statusSymbol(failed: failed, running: running,
                                                       updateAvailable: version != nil)
            let image = try #require(MainStatusItem.statusImage(symbol: symbol, description: label))
            #expect(button.image != nil)
            #expect(button.image?.isTemplate == true)
            #expect(button.image?.size == image.size)
            #expect(button.toolTip == label)
            #expect(button.accessibilityLabel() == label)
        }
    }

    @MainActor @Test func mouseOpeningClearsOnlyInitialFocusForTabNavigation() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 404, height: 120),
                              styleMask: .titled, backing: .buffered, defer: false)
        let control = NSButton(title: "打开面板", target: nil, action: nil)
        window.contentView = control
        #expect(window.makeFirstResponder(control))
        MainStatusItem.prepareInitialFocus(in: window, event: .leftMouseDown)
        #expect(window.firstResponder === window)
        #expect(window.makeFirstResponder(control))
        MainStatusItem.prepareInitialFocus(in: window, event: .keyDown)
        #expect(window.firstResponder === control)
    }

    // MARK: - 原地展开

    @MainActor @Test func expansionStartsWithFirstRouteThenFollowsClicks() {
        let state = MainMenuState()
        let first = UUID()
        let second = UUID()
        #expect(state.effectiveExpandedRouteID(defaultRouteID: first) == first)

        // 首次点击默认展开的第一条即收起。
        state.toggle(first, currentlyExpanded: true)
        #expect(state.effectiveExpandedRouteID(defaultRouteID: first) == nil)

        // 再点另一条：切换到它，不叠加展开。
        state.toggle(second, currentlyExpanded: false)
        #expect(state.effectiveExpandedRouteID(defaultRouteID: first) == second)

        // 同一时刻只展开一条。
        state.toggle(first, currentlyExpanded: false)
        #expect(state.effectiveExpandedRouteID(defaultRouteID: second) == first)

        // 已展开项再次点击收起。
        state.toggle(first, currentlyExpanded: true)
        #expect(state.effectiveExpandedRouteID(defaultRouteID: first) == nil)

        // 显式选择全部收起后，不再回落到默认第一项。
        state.collapse()
        #expect(state.effectiveExpandedRouteID(defaultRouteID: first) == nil)
    }

    @MainActor @Test func choosingCandidateSwitchesRuntimeModelAndCollapsesWithoutDeselecting() throws {
        let first = remote("DeepSeek", "DeepSeek V3.2")
        let second = remote("Moonshot", "Kimi K2.5")
        let route = FakeModel(id: UUID(), fakeModelID: "main", displayName: "main",
                              remoteID: first.id, fallbackRemoteIDs: [second.id])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.json")
        try JSONEncoder().encode(AppConfig(port: 8788, remotes: [first, second], fakes: [route])).write(to: url)
        let store = ConfigStore(configURL: url)

        #expect(MainMenuRouting.sections(for: store).flatMap(\.routes).map(\.fakeModelID) == ["main"])
        #expect(MainMenuRouting.candidates(for: route, in: store).map(\.id) == [first.id, second.id])
        #expect(MainMenuRouting.currentRemoteID(for: route, in: store) == first.id)
        #expect(MainMenuRouting.currentLabel(for: route, in: store) == "DeepSeek · DeepSeek V3.2")

        let state = MainMenuState()
        let defaultRouteID = MainMenuRouting.firstRouteID(in: MainMenuRouting.sections(for: store))
        state.toggle(route.id, currentlyExpanded: false)
        #expect(state.effectiveExpandedRouteID(defaultRouteID: defaultRouteID) == route.id)

        // 点击当前已选模型：收起列表，不清除首选，也不写回多余选择。
        MainMenuRouting.select(first, for: route, in: store, state: state)
        #expect(store.router.activeRemoteID(fakeID: route.id) == first.id)
        #expect(store.config.fakes[0].selectedRemoteID == nil)
        #expect(state.effectiveExpandedRouteID(defaultRouteID: defaultRouteID) == nil)

        // 点击另一个候选：切换运行期首选并落盘，同样收起。
        MainMenuRouting.select(second, for: route, in: store, state: state)
        #expect(store.router.activeRemoteID(fakeID: route.id) == second.id)
        #expect(store.config.fakes[0].selectedRemoteID == second.id)
        #expect(MainMenuRouting.currentLabel(for: route, in: store) == "Moonshot · Kimi K2.5")
        #expect(state.effectiveExpandedRouteID(defaultRouteID: defaultRouteID) == nil)
    }

    // MARK: - 路由自动切换开关

    @MainActor @Test func routeAutoFallbackBindingTogglePreservesManualSelectionOrderAndOtherRoutes() throws {
        let first = remote("DeepSeek", "DeepSeek V3.2")
        let second = remote("Moonshot", "Kimi K2.5")
        let third = remote("Qwen", "Qwen3")
        var route = FakeModel(id: UUID(), fakeModelID: "main", displayName: "main",
                              remoteID: first.id, fallbackRemoteIDs: [second.id, third.id],
                              autoFallback: true)
        route.selectedRemoteID = second.id
        var other = FakeModel(id: UUID(), fakeModelID: "other", displayName: "other",
                              remoteID: third.id, fallbackRemoteIDs: [first.id, second.id],
                              autoFallback: true)
        other.selectedRemoteID = third.id
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.json")
        try JSONEncoder().encode(AppConfig(port: 8788, remotes: [first, second, third], fakes: [route, other]))
            .write(to: url)
        let store = ConfigStore(configURL: url)
        let binding = store.routeAutoFallbackBinding(for: route.id)
        #expect(binding.wrappedValue == true)

        // 关闭自动切换：只改该路由的开关，手动首选、候选顺序、其他路由都保持不变并落盘。
        binding.wrappedValue = false
        #expect(binding.wrappedValue == false)
        var storedRoute = try #require(store.config.fakes.first { $0.id == route.id })
        #expect(storedRoute.autoFallback == false)
        #expect(storedRoute.selectedRemoteID == second.id)
        #expect(storedRoute.orderedRemoteIDs == [first.id, second.id, third.id])
        let storedOther = try #require(store.config.fakes.first { $0.id == other.id })
        #expect(storedOther == other)
        var saved = try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: url))
        var savedRoute = try #require(saved.fakes.first { $0.id == route.id })
        #expect(savedRoute.autoFallback == false)
        #expect(savedRoute.selectedRemoteID == second.id)
        #expect(savedRoute.orderedRemoteIDs == [first.id, second.id, third.id])
        let savedOther = try #require(saved.fakes.first { $0.id == other.id })
        #expect(savedOther == other)

        // 再开启：同样只改开关，前一次操作和外部未参与的状态都不被覆盖。
        binding.wrappedValue = true
        #expect(binding.wrappedValue == true)
        storedRoute = try #require(store.config.fakes.first { $0.id == route.id })
        #expect(storedRoute.autoFallback == true)
        #expect(storedRoute.selectedRemoteID == second.id)
        #expect(storedRoute.orderedRemoteIDs == [first.id, second.id, third.id])
        #expect(try #require(store.config.fakes.first { $0.id == other.id }) == other)
        saved = try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: url))
        savedRoute = try #require(saved.fakes.first { $0.id == route.id })
        #expect(savedRoute.autoFallback == true)
        #expect(savedRoute.selectedRemoteID == second.id)
        #expect(savedRoute.orderedRemoteIDs == [first.id, second.id, third.id])
        #expect(try #require(saved.fakes.first { $0.id == other.id }) == other)
    }

    @MainActor @Test func routeAutoFallbackBindingReadsAndWritesLatestStateAfterExternalChange() throws {
        let first = remote("DeepSeek", "DeepSeek V3.2")
        let second = remote("Moonshot", "Kimi K2.5")
        let third = remote("Qwen", "Qwen3")
        var route = FakeModel(id: UUID(), fakeModelID: "main", displayName: "main",
                              remoteID: first.id, fallbackRemoteIDs: [second.id, third.id],
                              autoFallback: true)
        route.selectedRemoteID = second.id
        let other = FakeModel(id: UUID(), fakeModelID: "other", displayName: "other",
                              remoteID: second.id, fallbackRemoteIDs: [third.id])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.json")
        try JSONEncoder().encode(AppConfig(port: 8788, remotes: [first, second, third], fakes: [route, other]))
            .write(to: url)
        let store = ConfigStore(configURL: url)
        // 先取得 binding，再让配置从磁盘外部变化；binding 必须读取和写入最新状态。
        let binding = store.routeAutoFallbackBinding(for: route.id)
        #expect(binding.wrappedValue == true)

        var external = try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: url))
        let index = try #require(external.fakes.firstIndex { $0.id == route.id })
        external.fakes[index].remoteID = third.id
        external.fakes[index].fallbackRemoteIDs = [first.id, second.id]
        external.fakes[index].autoFallback = false
        external.fakes[index].selectedRemoteID = second.id
        try JSONEncoder().encode(external).write(to: url, options: .atomic)
        store.reloadFromDisk()
        #expect(store.configLoadError == nil)
        #expect(binding.wrappedValue == false)
        #expect(store.config.fakes.first { $0.id == route.id }?.orderedRemoteIDs == [third.id, first.id, second.id])

        // 写入时沿用外部变更后的候选顺序和手动选择，不能回写 binding 创建时捕获的旧顺序。
        binding.wrappedValue = true
        #expect(binding.wrappedValue == true)
        let storedRoute = try #require(store.config.fakes.first { $0.id == route.id })
        #expect(storedRoute.autoFallback == true)
        #expect(storedRoute.selectedRemoteID == second.id)
        #expect(storedRoute.orderedRemoteIDs == [third.id, first.id, second.id])
        #expect(try #require(store.config.fakes.first { $0.id == other.id }) == other)
        let saved = try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: url))
        let savedRoute = try #require(saved.fakes.first { $0.id == route.id })
        #expect(savedRoute.autoFallback == true)
        #expect(savedRoute.selectedRemoteID == second.id)
        #expect(savedRoute.orderedRemoteIDs == [third.id, first.id, second.id])
        #expect(try #require(saved.fakes.first { $0.id == other.id }) == other)
    }
}
