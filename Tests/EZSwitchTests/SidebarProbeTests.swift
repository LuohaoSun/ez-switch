import AppKit
import SwiftUI
import Testing
@testable import EZSwitch

@MainActor struct SidebarProbeTests {
    @Test func onlyActivePageIsAttachedAndPressureDropsInactivePages() throws {
        _ = NSApplication.shared
        let pages = SettingsPageContainer<Text>()
        let id = ObjectIdentifier(pages)
        pages.show(.models, storeID: id, detail: Text("A"))
        let first = try #require(pages.children.first)
        pages.show(.general, storeID: id, detail: Text("B"))
        #expect(first.parent == nil && first.view.superview == nil)
        #expect(pages.children.count == 1)
        pages.show(.models, storeID: id, detail: Text("A"))
        #expect(pages.children.first === first)
        pages.show(.general, storeID: id, detail: Text("B"))
        pages.discardInactivePages()
        pages.show(.models, storeID: id, detail: Text("A"))
        #expect(pages.children.first !== first)
    }

    // 仅手动测量。与实际使用同样从侧栏状态切换，记录至标题更新并完成布局的时间。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["EZS_SIDEBAR_BENCH"] == "1"))
    func probeSidebarLatency() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for count in [1, 19, 60] {
            let url = dir.appendingPathComponent("config-\(count).json")
            let models = (0..<(count == 19 ? 45 : count * 2)).map { n in
                RemoteModel(id: UUID(), name: "Local\(n % count) · model\(n)", apiKey: "", model: "model\(n)",
                            extraHeaders: [:], apiEndpoints: .all(baseURL: "http://localhost"))
            }
            let routes = [2, 4, 5, 2, 2, 6, 3, 2].enumerated().map { n, total in
                FakeModel(id: UUID(), fakeModelID: "r\(n)", displayName: "r\(n)", remoteID: models[0].id,
                          fallbackRemoteIDs: Array(models.dropFirst().prefix(total - 1).map(\.id)))
            }
            try JSONEncoder().encode(AppConfig(port: 8788, remotes: models, fakes: routes)).write(to: url)
            let store = ConfigStore(configURL: url)
            if count > 1 {
                var index = try OrganizationIndex(store.config.extensions, kind: .provider)
                index.groups = ["A", "B", "C"].map { OrganizationGroup(id: $0, name: $0) }
                for i in 0..<count { index.membership["Local\(i)"] = index.groups[i % 3].id }
                store.updateExtensions { index.write(to: &$0, kind: .provider) }
            }
            let nav = SettingsNav()
            nav.section = .extensions
            let host = NSHostingController(rootView: SettingsView(store: store, nav: nav))
            let w = NSWindow(contentViewController: host)
            w.styleMask.insert(.fullSizeContentView)
            w.toolbarStyle = .unified
            w.isReleasedWhenClosed = false
            defer { w.close() }
            w.setContentSize(NSSize(width: 1120, height: 760))
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 250_000_000)
            func tables(_ v: NSView) -> Int { (v is NSTableView ? 1 : 0) + v.subviews.map(tables).reduce(0, +) }
            for _ in 0..<3 {
                for page in [SettingsSection.models, .activity, .usage, .performance, .general, .extensions] {
                    let start = CACurrentMediaTime()
                    nav.section = page
                    for _ in 0..<100 {
                        try await Task.sleep(nanoseconds: 1_000_000)
                        host.view.layoutSubtreeIfNeeded()
                        if w.title == page.title { break }
                    }
                    let elapsed = Int((CACurrentMediaTime() - start) * 1000)
                    var last = CACurrentMediaTime(), stall = 0
                    while CACurrentMediaTime() - start < 0.32 {
                        try await Task.sleep(nanoseconds: 5_000_000)
                        host.view.layoutSubtreeIfNeeded()
                        let now = CACurrentMediaTime()
                        stall = max(stall, Int((now - last) * 1000))
                        last = now
                    }
                    print("BENCH", count, page.title, elapsed, stall, tables(host.view), w.title == page.title)
                    #expect(w.title == page.title)
                }
            }
        }
    }
}
