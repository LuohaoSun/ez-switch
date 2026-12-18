import AppKit
import SwiftUI
import Testing
@testable import EZSwitch

@MainActor
struct SettingsLayoutTests {
    private struct Host: View {
        let store: ConfigStore
        @ObservedObject var nav: SettingsNav
        var body: some View { SettingsView(store: store, nav: nav).layout }
    }

    @Test func nativeTitleFollowsSidebar() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigStore(configURL: directory.appendingPathComponent("config.json"))
        let nav = SettingsNav()
        let host = NSHostingController(rootView: Host(store: store, nav: nav))
        let window = NSWindow(contentViewController: host)
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 1000, height: 640))
        window.appearance = NSAppearance(named: ProcessInfo.processInfo.environment["EZS_LAYOUT_DARK"] == "1" ? .darkAqua : .aqua)
        for section in [SettingsSection.models, .activity, .usage, .performance, .extensions, .general, .models] {
            nav.section = section
            for _ in 0..<20 {
                try await Task.sleep(nanoseconds: 10_000_000)
                host.view.layoutSubtreeIfNeeded()
                if window.title == section.title { break }
            }
            #expect(window.title == section.title)
            #expect(!section.title.isEmpty)
            #expect(!window.isVisible)
            if let path = ProcessInfo.processInfo.environment["EZS_LAYOUT_OUTPUT"] {
                try await Task.sleep(nanoseconds: 250_000_000)
                let view = host.view
                view.layoutSubtreeIfNeeded()
                let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path).appendingPathComponent("\(section).png"))
            }
        }
    }
}
