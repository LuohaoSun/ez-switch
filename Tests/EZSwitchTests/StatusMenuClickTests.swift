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
        #expect(menu.items.first?.title == "EZ Switch 面板…")
        #expect(!menu.items.contains { $0.title.contains("复制") })
        #expect(menu.items.contains { $0.title == store.serviceTitle })
        #expect(menu.items.contains { $0.hasSubmenu })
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
}
