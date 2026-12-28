import AppKit
import SwiftUI
import Testing
@testable import EZSwitch

@MainActor
struct QuotaLayoutTests {
    @Test func mixedAccountsFitDetailPane() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let subscription = QuotaAccount(id: UUID(), name: "OpenCode Go", provider: .openCode)
        let second = QuotaAccount(id: UUID(), name: "智谱", provider: .bigModel)
        let wallet = QuotaAccount(id: UUID(), name: "DeepSeek", provider: .deepSeek)
        let combined = QuotaAccount(id: UUID(), name: "OpenRouter", provider: .openRouter)
        let accounts = [subscription, second, wallet, combined]
        let monitor = QuotaMonitor(defaults: defaults) { id in
            let summary: QuotaSummary
            switch id {
            case combined.id:
                summary = QuotaSummary(meters: [.init(period: .key, percent: 32, used: 6.4, limit: 20)],
                                       wallets: [.init(currency: "USD", available: 23.64)])
            case wallet.id:
                summary = QuotaSummary(meters: [], wallets: [.init(currency: "CNY", available: 128.5, cash: 100, bonus: 28.5)])
            default:
                summary = QuotaSummary(plan: id == second.id ? "Coding Plan" : "Go", meters: [
                    .init(period: .rolling, percent: id == second.id ? 84 : 36, resetsAt: Date().addingTimeInterval(8300)),
                    .init(period: .weekly, percent: 62, resetsAt: Date().addingTimeInterval(260000))
                ])
            }
            return QuotaResult(summary: summary, updatedAt: Date())
        }
        monitor.setAccounts(accounts, connected: true)
        defer { monitor.setAccounts([], connected: false) }
        for account in accounts where !monitor.isSelected(account) { monitor.select(account, true) }
        for _ in 0..<100 where monitor.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(monitor.results.count == accounts.count)
        let host = NSHostingController(rootView: QuotaPane(model: monitor))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for width in [760, 920] {
            window.setContentSize(NSSize(width: width, height: 680))
            try await Task.sleep(nanoseconds: 50_000_000)
            let view = try #require(host.view)
            view.layoutSubtreeIfNeeded()
            #expect(view.fittingSize.width <= CGFloat(width) + 1)
            if let path = ProcessInfo.processInfo.environment["EZS_LAYOUT_OUTPUT"] {
                let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let file = URL(fileURLWithPath: path).appendingPathComponent("quota-\(width).png")
                try bitmap.representation(using: .png, properties: [:])?.write(to: file)
            }
        }
    }
}
