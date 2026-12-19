import AppKit
import SwiftUI
import Testing
@testable import EZSwitch

@MainActor struct WorkspacePerfTests {
    @Test func layoutReusesMeasurementsUntilGeometryOrContentChanges() {
        var cache = AdaptiveColumnsLayout.Cache()
        var calls = 0
        func plan(width: CGFloat, gap: CGFloat, count: Int) -> AdaptiveColumnsPlan {
            let metrics = AdaptiveColumnsPlan.Metrics(columnCount: 2, columnWidth: width)
            return cache.resolve(metrics: metrics, spacing: gap, count: count) {
                calls += 1
                return Array(repeating: 100, count: count)
            }
        }
        let measured = plan(width: 270, gap: 12, count: 19)
        let placed = plan(width: 270, gap: 12, count: 19)
        #expect(placed == measured)
        #expect(calls == 1)
        #expect(plan(width: 300, gap: 12, count: 19).metrics.columnWidth == 300)
        #expect(plan(width: 300, gap: 14, count: 19).frames[1].minY == 114)
        #expect(plan(width: 300, gap: 14, count: 1).frames.count == 1)
        #expect(calls == 4)
    }

    private final class TableMarker: NSView {}
    private struct Table: NSViewRepresentable {
        func makeNSView(context: Context) -> TableMarker { TableMarker() }
        func updateNSView(_ view: TableMarker, context: Context) {}
    }

    private final class Draft: ObservableObject {
        @Published var expanded = false
        @Published var active = true
    }

    private struct Fixture: View {
        @ObservedObject var draft: Draft

        var body: some View {
            ScrollView {
                AdaptiveColumnsLayout(spacing: 12) {
                    ForEach(0..<30, id: \.self) { i in
                        VStack(spacing: 0) {
                            Text("Provider \(i)").frame(height: 32)
                            DeferredSupplierBody(expanded: draft.expanded, rows: 3, rowHeight: 30) { _ in
                                Table().frame(height: 90)
                            }
                        }
                    }
                }
            }
            .environment(\.settingsPageActive, draft.active)
        }
    }

    @Test func onlyExpandedVisibleTablesMountAndCanScroll() async throws {
        guard #available(macOS 14, *) else { return }
        _ = NSApplication.shared
        guard !NSWorkspace.shared.isVoiceOverEnabled else { return }
        let draft = Draft()
        let view = NSHostingView(rootView: Fixture(draft: draft))
        // 让窗口决定可用宽度，避免测试宿主根据单列理想宽度自行缩小窗口。
        view.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 350),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        func descendants(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(descendants) }
        func count() -> Int { descendants(view).filter { $0 is TableMarker }.count }
        func settle() async throws {
            for _ in 0..<15 {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        try await settle()
        #expect(count() == 0)
        draft.active = false
        draft.expanded = true
        try await settle()
        #expect(count() == 0)
        draft.active = true
        try await settle()
        let initial = count()
        #expect(initial > 0 && initial < 30)
        let scroll = try #require(descendants(view).compactMap { $0 as? NSScrollView }.first)
        let clip = scroll.contentView
        #expect(clip.bounds.width >= 532)
        #expect(clip.documentRect.height > 1700)
        clip.scroll(to: NSPoint(x: 0, y: clip.documentRect.height - clip.bounds.height))
        scroll.reflectScrolledClipView(clip)
        try await settle()
        #expect(count() > initial)
        draft.expanded = false
        try await settle()
        #expect(count() == 0)
        #expect(clip.documentRect.height < 800)
    }
}
