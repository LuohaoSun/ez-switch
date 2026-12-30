import AppKit
import SwiftUI
import Testing
@testable import EZSwitch

@MainActor
struct OrganizationLayoutTests {
    @Test func groupedWorkspaceAtMinimumWidth() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ConfigStore(configURL: dir.appendingPathComponent("config.json"))
        let endpoints = APIEndpointSettings(chat: EndpointSetting(enabled: true, baseURL: "https://example.invalid/v1"),
                                            responses: .disabled, messages: .disabled)
        for name in ["OpenAI", "DeepSeek", "Gemini", "Atlas"] {
            try #require(store.addProvider(name: name, modelIDs: ["fast", "pro"], apiKey: "", extraHeaders: [:],
                                          apiEndpoints: endpoints) == nil)
        }
        for name in ["coding", "reasoning", "chat"] {
            try #require(store.addFake(fakeModelID: name, remoteID: store.config.remotes.first?.id))
        }
        for name in ["官方订阅", "官方API", "中转站"] { try store.createGroup(.provider, name: name) }
        try store.moveToGroup(.provider, member: "DeepSeek", id: store.groups(.provider)[1].id)
        try store.createGroup(.route, name: "开发")
        try store.moveToGroup(.route, member: store.config.fakes[0].id.uuidString, id: store.groups(.route)[0].id)
        let suite = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let host = NSHostingController(rootView: RouteWorkspaceView(store: store).defaultAppStorage(preferences))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 750, height: 620))
        window.appearance = NSAppearance(named: .aqua)
        for dark in [false, true] {
            preferences.set(dark, forKey: "workspace.compactProviders")
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            try await Task.sleep(nanoseconds: 180_000_000)
            let view = host.view
            view.layoutSubtreeIfNeeded()
            try verifyCardTargets(in: view, window: window)
            let fields = searchFields(view)
            #expect(fields.count == 2)
            for field in fields {
                let rect = field.convert(field.bounds, to: view)
                #expect(rect.width >= 70 && rect.minX >= 0 && rect.maxX <= view.bounds.width)
            }
            #expect(!window.isVisible)
            if let path = ProcessInfo.processInfo.environment["EZS_LAYOUT_OUTPUT"] {
                let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let file = dark ? "groups-dark.png" : "groups.png"
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path).appendingPathComponent(file))
            }
        }
    }

    private func verifyCardTargets(in view: NSView, window: NSWindow) throws {
        func titles(_ node: NSView) -> [CardTitleView] {
            if let title = node as? CardTitleView { return [title] }
            return node.subviews.flatMap(titles)
        }
        let targets = CardDestinationView.targets.allObjects.filter { $0.window === window && !$0.visibleRect.isEmpty }
        for kind in [OrganizationKind.provider, .route] {
            let source = try #require(titles(view).first { $0.source?.kind == kind && !$0.visibleRect.isEmpty })
            let value = try #require(source.source)
            let (frame, image) = try #require(source.preview(for: value, in: window))
            #expect(image.size == frame.size)
            #expect(frame.width > source.bounds.width && frame.height > source.bounds.height)
            let point = source.convert(NSPoint(x: source.bounds.maxX - 5, y: source.bounds.midY), to: view.superview)
            #expect(view.hitTest(point) === source)
            source.beginCardDrag(value, in: window)
            defer { source.endCardDrag() }
            for isGroup in [true, false] {
                let destination = try #require(targets.first { $0.accepts(value) && ($0.card == nil) == isGroup })
                let rect = destination.visibleRect
                let targetPoint = destination.convert(NSPoint(x: rect.midX, y: rect.midY), to: view.superview)
                #expect(view.hitTest(targetPoint) === destination)
            }
        }
    }

    private func searchFields(_ view: NSView) -> [NSSearchField] {
        if let field = view as? NSSearchField { return [field] }
        return view.subviews.flatMap(searchFields)
    }
}
