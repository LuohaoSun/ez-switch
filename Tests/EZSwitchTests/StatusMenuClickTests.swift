import Testing
import SwiftUI
@testable import EZSwitch

struct StatusMenuClickTests {
    @MainActor @Test func reusedMenuAndRoutesFollowAppearanceChanges() throws {
        guard #available(macOS 15, *) else { return }
        _ = NSApplication.shared
        let menu = NSHostingMenu(rootView: Menu("路由") { Button("模型") {} })
        menu.update()
        for name in [NSAppearance.Name.aqua, .darkAqua, .aqua] {
            let appearance = try #require(NSAppearance(named: name))
            MainStatusItem.applyAppearance(appearance, to: menu)
            let submenu = try #require(menu.items.first?.submenu)
            #expect(menu.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == name)
            #expect(submenu.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == name)
        }
    }

    @MainActor @Test func mainMenuOpensWithPanelAndOmitsAddressCopy() throws {
        guard #available(macOS 15, *) else { return }
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ConfigStore(configURL: dir.appendingPathComponent("config.json"))
        let menu = NSHostingMenu(rootView: MenuView(store: store))
        menu.update()
        let panel = try #require(menu.items.first)
        #expect(panel.image != nil)
        #expect(panel.attributedTitle?.string == "EZ Switch 面板…  未运行")
        let width = menu.size.width
        menu.update()
        #expect(menu.size.width == width)
        #expect(menu.items.first?.attributedTitle?.string == "EZ Switch 面板…  未运行")
        #expect(!menu.items.contains { $0.title.contains("复制") })
        #expect(!menu.items.contains { $0.title == store.serviceTitle })
        #expect(menu.items.contains { $0.hasSubmenu })
    }

    @MainActor @Test func panelShowsOnlyDotWhenHealthy() throws {
        guard #available(macOS 15, *) else { return }
        _ = NSApplication.shared
        for failed in [false, true] {
            let menu = NSHostingMenu(rootView: PanelMenuButton(running: true, failed: failed) {})
            menu.update()
            let item = try #require(menu.items.first)
            #expect(item.attributedTitle?.string == (failed ? "EZ Switch 面板…  启动失败" : "EZ Switch 面板…  •"))
            #expect(item.toolTip == (failed ? "启动失败" : "运行中"))
        }
    }

    @MainActor @Test func panelFollowsCoreModeWording() throws {
        guard #available(macOS 15, *) else { return }
        _ = NSApplication.shared
        let cases: [(CoreMode, Bool, String)] = [
            (.local, true, "EZ Switch 面板…  •"),
            (.local, false, "EZ Switch 面板…  未运行"),
            (.connect, true, "EZ Switch 面板…  •"),
            (.connect, false, "EZ Switch 面板…  未连接"),
        ]
        for (mode, running, title) in cases {
            let menu = NSHostingMenu(rootView: PanelMenuButton(running: running, failed: false, mode: mode) {})
            menu.update()
            let item = try #require(menu.items.first)
            #expect(item.attributedTitle?.string == title)
            #expect(item.toolTip == MenuPresentation.statusText(failed: false, running: running, mode: mode))
        }
    }

    @Test func closingPressReplayedAfterDismissal() {
        var state = StatusMenuClickState()
        #expect(state.press(at: 1) == .pass)
        state.opened()
        state.closed(at: 2.003)
        #expect(state.press(at: 2) == .consume)
        #expect(state.press(at: 2) == .consume)
        #expect(state.press(at: 2.004) == .pass)
    }

    @Test func secondClickWhileTrackingCancelsAndThirdReopens() {
        var state = StatusMenuClickState()
        state.opened()
        #expect(state.press(at: 4) == .cancel)
        state.closed(at: 4.001)
        #expect(state.press(at: 4) == .consume)
        #expect(state.press(at: 4.002) == .pass)
        state.opened()
        #expect(state.press(at: 5) == .cancel)
    }

    @Test func escapeOutsideClickAndMenuSelectionDoNotBlockNextPress() {
        var state = StatusMenuClickState()
        for n in 1...3 {
            state.opened()
            state.closed(at: Double(n))
            #expect(state.press(at: Double(n) + 0.001) == .pass)
        }
    }

    @Test func longNamesTruncateByDisplayWidthAndShortOnesStayWhole() {
        #expect(MenuPresentation.truncated("openai · gpt-5", limit: 20) == "openai · gpt-5")
        #expect(MenuPresentation.truncated("abcdefghij", limit: 6) == "abc…ij")
        #expect(MenuPresentation.truncated("abcdefghij", limit: 6, edge: .end) == "abcde…")
        // 中文占两列：总宽恰为 9，头尾各留 2 个字。
        let cjk = MenuPresentation.truncated("你好世界你好世界", limit: 9)
        #expect(cjk == "你好…世界")
        #expect(MenuPresentation.columns(of: cjk) == 9)
        // 多行错误压成单行。
        #expect(MenuPresentation.truncated("first\n  second \n", limit: 40) == "first second")
    }

    @Test func statusSymbolFollowsFailureThenStoppedThenUpdate() {
        #expect(MenuPresentation.statusSymbol(failed: true, running: true, updateAvailable: true) == "exclamationmark.triangle")
        #expect(MenuPresentation.statusSymbol(failed: false, running: false, updateAvailable: true) == "network.slash")
        #expect(MenuPresentation.statusSymbol(failed: false, running: true, updateAvailable: true) == "arrow.down.circle")
        #expect(MenuPresentation.statusSymbol(failed: false, running: true, updateAvailable: false) == "arrow.triangle.branch")
        #expect(MenuPresentation.statusText(failed: false, running: true) == "运行中")
        #expect(MenuPresentation.statusText(failed: false, running: false) == "未运行")
        #expect(MenuPresentation.statusText(failed: true, running: true) == "启动失败")
    }

    @Test func statusTextUsesLocalRunningAndConnectConnected() {
        #expect(MenuPresentation.statusText(failed: false, running: true, mode: .local) == "运行中")
        #expect(MenuPresentation.statusText(failed: false, running: false, mode: .local) == "未运行")
        #expect(MenuPresentation.statusText(failed: false, running: true, mode: .connect) == "已连接")
        #expect(MenuPresentation.statusText(failed: false, running: false, mode: .connect) == "未连接")
        // 异常在两种模式下都是同一个独立用语，不与正常的未运行 / 未连接混淆。
        for mode in CoreMode.allCases {
            #expect(MenuPresentation.statusText(failed: true, running: false, mode: mode) == "启动失败")
        }
        #expect(MenuPresentation.accessibilityLabel(failed: false, running: true, updateVersion: nil, mode: .connect)
                .hasSuffix("，已连接"))
        #expect(MenuPresentation.accessibilityLabel(failed: false, running: true, updateVersion: "2.1.0", mode: .local)
                .hasSuffix("，运行中，新版本 2.1.0 可用"))
    }
}
