import AppKit
import SwiftUI
import Testing
@testable import EZSwitch

@MainActor
struct SettingsLayoutTests {
    private struct Host: View {
        let store: ConfigStore
        @ObservedObject var nav: SettingsNav
        var body: some View { SettingsView(store: store, nav: nav) }
    }

    @Test func configWarningUsesActionsAvailableToTheCurrentAccount() {
        let local = SettingsConfigWarning.guidance(for: .local)
        let connected = SettingsConfigWarning.guidance(for: .connect)
        #expect(local.contains("在 Finder 中显示"))
        #expect(!local.contains("重新加载"))
        #expect(connected.contains("托管核心"))
        #expect(!connected.contains("Finder"))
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
        window.styleMask.insert(.fullSizeContentView)
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 1000, height: 640))
        window.appearance = NSAppearance(named: ProcessInfo.processInfo.environment["EZS_LAYOUT_DARK"] == "1" ? .darkAqua : .aqua)
        for section in [SettingsSection.models, .activity, .usage, .performance, .quota, .extensions, .general, .quota, .models] {
            nav.section = section
            for _ in 0..<20 {
                try await Task.sleep(nanoseconds: 10_000_000)
                host.view.layoutSubtreeIfNeeded()
                if window.title == section.title { break }
            }
            #expect(window.title == section.title)
            #expect(!section.title.isEmpty)
            #expect(!window.isVisible)
            if #available(macOS 14, *) {
                let split = try #require(firstSplit(in: host.view))
                let top = window.contentLayoutRect.maxY
                let sidebar = try #require(split.arrangedSubviews.first)
                let detail = try #require(split.arrangedSubviews.last)
                let fullHeight = host.view.convert(host.view.bounds, to: nil).maxY
                #expect(abs(sidebar.convert(sidebar.bounds, to: nil).maxY - fullHeight) <= 1)
                let detailTop = detail.convert(detail.safeAreaRect, to: nil).maxY
                #expect(abs(detailTop - top) <= 1)
                if section == .general || section == .extensions || section == .quota {
                    for scroll in scrollViews(in: detail) where scroll.hasVerticalScroller {
                        let clip = scroll.contentView
                        let offset = max(0, clip.documentRect.height - clip.bounds.height)
                        clip.scroll(to: NSPoint(x: 0, y: offset))
                        scroll.reflectScrolledClipView(clip)
                        #expect(clip.convert(clip.visibleRect, to: nil).maxY <= top + 1)
                    }
                }
            }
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

    private func firstSplit(in view: NSView) -> NSSplitView? {
        if let split = view as? NSSplitView { return split }
        for child in view.subviews {
            if let split = firstSplit(in: child) { return split }
        }
        return nil
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        if let scroll = view as? NSScrollView { return [scroll] }
        return view.subviews.flatMap { scrollViews(in: $0) }
    }
}
