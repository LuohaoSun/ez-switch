import SwiftUI
import Testing
@testable import EZSwitch

@MainActor
struct MainMenuLayoutTests {
    @Test func compactAndScrollableMenuSizes() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let models = ["DeepSeek V3.2", "Kimi K2.5", "GLM-4.7"].map { name in
            RemoteModel(id: UUID(), name: "Demo · \(name)", apiKey: "", model: name,
                        extraHeaders: [:], apiEndpoints: .all(baseURL: "https://example.com"))
        }
        for count in [3, 9, 40] {
            let routes = (0..<count).map { index in
                let name = index == 0 ? "main" : "route-\(index)"
                return FakeModel(id: UUID(), fakeModelID: name, displayName: name,
                                 remoteID: models[0].id, fallbackRemoteIDs: index == 1 ? [] : models.dropFirst().map(\.id))
            }
            let url = folder.appendingPathComponent("\(count).json")
            try JSONEncoder().encode(AppConfig(port: 8788, remotes: models, fakes: routes)).write(to: url)
            let store = ConfigStore(configURL: url)
            if count == 9 {
                try store.createGroup(.route, name: "模型")
                let group = try #require(store.groups(.route).first)
                for route in routes.prefix(5) {
                    try store.moveToGroup(.route, member: route.id.uuidString, id: group.id)
                }
            }
            let state = MainMenuState()
            let host = NSHostingController(rootView: MainMenuPopover(store: store, dismiss: {}, openSettings: { _ in }, quit: {}, state: state))
            let view = try #require(host.view)
            let size = view.fittingSize
            #expect(abs(size.width - 404) < 1)
            #expect(size.height > 260 && size.height < 680)
            if count <= 9 {
                func findScroll(_ node: NSView) -> NSScrollView? {
                    if let scroll = node as? NSScrollView { return scroll }
                    for child in node.subviews { if let scroll = findScroll(child) { return scroll } }
                    return nil
                }
                view.setFrameSize(size)
                view.layoutSubtreeIfNeeded()
                let scroll = try #require(findScroll(view))
                let bounds = scroll.contentView.bounds
                let frame = scroll.convert(scroll.bounds, to: view)
                #expect(bounds.width >= 375)
                func checkTransition() {
                    for _ in 0..<15 {
                        RunLoop.main.run(until: Date().addingTimeInterval(0.016))
                        view.layoutSubtreeIfNeeded()
                        #expect(view.fittingSize == size)
                        #expect(scroll.contentView.bounds == bounds)
                        #expect(scroll.convert(scroll.bounds, to: view) == frame)
                    }
                }
                state.collapse()
                checkTransition()
                state.toggle(routes[1].id, currentlyExpanded: false)
                checkTransition()
                state.toggle(routes[0].id, currentlyExpanded: false)
                checkTransition()
            }
            if let path = ProcessInfo.processInfo.environment["EZS_LAYOUT_OUTPUT"] {
                let window = NSWindow(contentViewController: host)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.setContentSize(size)
                view.setFrameSize(size)
                view.layoutSubtreeIfNeeded()
                let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let file = URL(fileURLWithPath: path).appendingPathComponent("menu-\(count).png")
                try bitmap.representation(using: .png, properties: [:])?.write(to: file)
            }
        }
    }
}
