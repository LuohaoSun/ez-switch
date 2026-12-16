import AppKit
import Combine
import SwiftUI

extension ExtensionSettings {
    var tpsEnabled: Bool {
        get { extensionValue(for: "tps")?.objectValue?["enabled"] == .bool(true) }
        set {
            if let node = extensionValue(for: "tps"), node.objectValue == nil { return }
            var fields = extensionValue(for: "tps")?.objectValue ?? [:]
            fields["enabled"] = .bool(newValue)
            setExtensionValue(.object(fields), for: "tps")
        }
    }
}

enum TPSFormat {
    static func compact(_ rate: Double) -> String {
        guard rate.isFinite, rate >= 0 else { return "—" }
        if rate == 0 { return "0" }
        if rate < 0.1 { return "<0.1" }
        var value = rate
        for suffix in ["", "k", "M", "G"] {
            if value < 999.5 {
                let text = String(format: value < 99.95 ? "%.1f" : "%.0f", value)
                return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + suffix
            }
            value /= 1000
        }
        return ">999G"
    }
}

@MainActor
final class TPSMonitor: ObservableObject {
    let meter: ActivityThroughput
    @Published private(set) var samples: [ActivityThroughput.Sample] = []
    @Published private(set) var rolling: UsageStore.SecondTotals?
    @Published private(set) var concurrent = 0
    @Published private(set) var historyError = false
    private var restoring = false

    init(meter: ActivityThroughput = ActivityThroughput()) { self.meter = meter }

    func updateConcurrency(from activity: ActivityStore = .shared) {
        let value = activity.activeCount
        if concurrent != value { concurrent = value }
    }

    func restore(from store: UsageStore, now: Date = Date(), ready: @escaping @MainActor () -> Void) {
        guard !restoring, samples.isEmpty else { return }
        restoring = true
        store.loadRecentMinutes(endingAt: now) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let history): self.meter.seed(history)
                case .failure: self.historyError = true
                }
                self.restoring = false
                self.tick(at: now)
                ready()
            }
        }
    }

    func tick(at now: Date) {
        guard !restoring else { return }
        let value = meter.rolling(endingAt: Int(now.timeIntervalSince1970))
        if rolling != value { rolling = value }
        refresh(at: ActivityThroughput.minute(at: now))
    }

    func refresh(at minute: Int) {
        guard !restoring, samples.last?.minute != minute - 1 else { return }
        samples = meter.snapshot(at: minute)
    }
}

@MainActor
final class TPSExtension: NSObject, NSPopoverDelegate {
    static let shared = TPSExtension()
    static let pane = ExtensionPaneEntry(id: "tps") { store, _ in AnyView(TPSPane(store: store)) }

    private var settings: AnyCancellable?
    private var activityChanges: AnyCancellable?
    private var item: NSStatusItem?
    private var monitor: TPSMonitor?
    private var usage: MenuUsageSummary?
    private var timer: Timer?
    private let popover = NSPopover()
    private var closedAt: TimeInterval = 0

    func start(in store: ConfigStore) {
        settings = store.$config.map { $0.extensions.tpsEnabled }.removeDuplicates().sink { [weak self, weak store] in
            guard let store else { return }
            self?.setEnabled($0, store: store.usageStore)
        }
    }

    private func setEnabled(_ enabled: Bool, store: UsageStore) {
        guard enabled != (item != nil) else { return }
        guard enabled else {
            activityChanges = nil
            timer?.invalidate()
            timer = nil
            popover.close()
            popover.contentViewController = nil
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            ActivityThroughput.current = nil
            monitor = nil
            usage = nil
            return
        }
        let monitor = TPSMonitor()
        self.monitor = monitor
        usage = MenuUsageSummary(store: store)
        usage?.invalidate()
        monitor.restore(from: store) { [weak self] in self?.update() }
        ActivityThroughput.current = monitor.meter
        let item = NSStatusBar.system.statusItem(withLength: Self.indicatorSize.width + 1)
        self.item = item
        item.autosaveName = "EZSwitch.Throughput"
        if let button = item.button {
            button.target = self
            button.action = #selector(toggle(_:))
            button.sendAction(on: .leftMouseDown)
            // 直接在按钮内布局，避免系统为 imageOnly 模式追加左右留白。
            let label = TPSLabel(frame: button.bounds)
            label.autoresizingMask = [.width, .height]
            button.addSubview(label)
        }
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        activityChanges = NotificationCenter.default.publisher(for: ActivityStore.didChangeNotification, object: ActivityStore.shared)
            .map { _ in ActivityStore.shared.activeCount }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshLabel() }
        update()
    }

    private func update() {
        guard let monitor else { return }
        let now = Date()
        monitor.tick(at: now)
        refreshLabel()
        timer?.invalidate()
        let next = Date(timeIntervalSince1970: (floor(now.timeIntervalSince1970 / 2) + 1) * 2 + 0.1)
        let timer = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.update() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func refreshLabel() {
        guard let monitor, let button = item?.button else { return }
        monitor.updateConcurrency()
        let output = monitor.rolling.map { TPSFormat.compact($0.output) } ?? "—"
        let label = "当前并发 \(monitor.concurrent) 个请求\n最近 60 秒输出约 \(output) TPM"
        guard button.toolTip != label else { return }
        let view = button.subviews.compactMap { $0 as? TPSLabel }.first
        view?.image = Self.indicator(concurrent: monitor.concurrent, output: output)
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }

    private static let indicatorSize = NSSize(width: 39, height: 22)

    static func indicator(concurrent: Int, output: String) -> NSImage {
        let image = NSImage(size: indicatorSize, flipped: false) { bounds in
            let count = concurrent > 999 ? "999+" : String(concurrent)
            let rows = [count as NSString, output as NSString]
            var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.black]
            var width = CGFloat.zero
            for size in stride(from: CGFloat(10), through: 8, by: -0.5) {
                attrs[.font] = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
                width = rows.map { $0.size(withAttributes: attrs).width }.max() ?? 0
                if width <= bounds.width - 13 { break }
            }
            // 双行作为一组居中，空闲时避免图形和单个 0 之间留下大片空白。
            let left = floor((bounds.width - 13 - width) / 2)
            let right = bounds.width - left
            let ink = NSColor.black.withAlphaComponent(0.9)
            ink.setStroke()
            let arrows = NSBezierPath()
            arrows.lineWidth = 1.25
            arrows.lineCapStyle = .round
            arrows.lineJoinStyle = .round
            for y in [19.0, 14.0] {
                arrows.move(to: NSPoint(x: left + 1, y: y))
                arrows.line(to: NSPoint(x: left + 8.5, y: y))
                arrows.move(to: NSPoint(x: left + 6.5, y: y + 1.8))
                arrows.line(to: NSPoint(x: left + 8.5, y: y))
                arrows.line(to: NSPoint(x: left + 6.5, y: y - 1.8))
            }
            arrows.stroke()

            // 在模板图中镂空 T，深浅色和菜单选中态均透出系统背景。
            let token = NSBezierPath()
            token.move(to: NSPoint(x: left + 5, y: 10.5))
            token.line(to: NSPoint(x: left + 9.5, y: 8))
            token.line(to: NSPoint(x: left + 9.5, y: 3))
            token.line(to: NSPoint(x: left + 5, y: 0.5))
            token.line(to: NSPoint(x: left + 0.5, y: 3))
            token.line(to: NSPoint(x: left + 0.5, y: 8))
            token.close()
            token.windingRule = .evenOdd
            token.appendRect(NSRect(x: left + 2.5, y: 7, width: 5, height: 1.25))
            token.appendRect(NSRect(x: left + 4.3, y: 2.75, width: 1.4, height: 4.25))
            ink.setFill()
            token.fill()
            for (i, text) in rows.enumerated() {
                let x = right - text.size(withAttributes: attrs).width
                text.draw(at: NSPoint(x: x, y: i == 0 ? 10 : -1), withAttributes: attrs)
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    @objc private func toggle(_ button: NSStatusBarButton) {
        if popover.isShown { popover.performClose(nil); return }
        if let event = NSApp.currentEvent, event.type == .leftMouseDown, event.timestamp <= closedAt { return }
        guard let monitor, let usage else { return }
        update()
        usage.invalidate()
        let root = TPSPopover(monitor: monitor, usage: usage) { [weak self] section in
            self?.popover.performClose(nil)
            AppWindowCoordinator.shared.showSettings(store: .shared, section: section)
        }
        popover.contentViewController = NSHostingController(rootView: root)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if let window = popover.contentViewController?.view.window {
            window.makeKey()
            Self.prepareInitialFocus(in: window, event: NSApp.currentEvent?.type)
        }
    }

    /// 仅在鼠标打开时清除初始焦点，Tab 仍可访问活动与用量入口。
    static func prepareInitialFocus(in window: NSWindow, event: NSEvent.EventType?) {
        if event != .keyDown && event != .keyUp {
            window.makeFirstResponder(nil)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        closedAt = ProcessInfo.processInfo.systemUptime
        popover.contentViewController = nil
    }
}

private final class TPSLabel: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct TPSPane: View {
    @ObservedObject var store: ConfigStore

    var body: some View {
        ExtensionCard(title: "Token 监控", systemImage: "chart.xyaxis.line",
                      summary: "菜单栏显示并发请求数和输出 TPM，点击查看趋势、活动和今日用量。",
                      isEnabled: Binding(get: { store.config.extensions.tpsEnabled }, set: { enabled in
                          store.updateExtensions { $0.tpsEnabled = enabled }
                      })) {
            HStack(spacing: 16) {
                Image(nsImage: TPSExtension.indicator(concurrent: 3, output: "8.3k"))
                    .padding(8).background(AppDesign.inset, in: RoundedRectangle(cornerRadius: AppDesign.Radius.inset))
                    .accessibilityLabel("菜单栏示例")
                if let node = store.config.extensions.extensionValue(for: "tps"), node.objectValue == nil {
                    Text("Token 监控配置格式异常，请检查 extensions.tps。")
                        .foregroundStyle(AppDesign.warning)
                } else {
                    Text("上行显示正在处理的请求数，下行显示最近 60 秒的输出量。\n输出 TPM 每 2 秒刷新，曲线按自然分钟汇总。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

struct TPSPopover: View {
    @ObservedObject var monitor: TPSMonitor
    @ObservedObject var usage: MenuUsageSummary
    let openSection: (SettingsSection) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "chart.xyaxis.line").foregroundStyle(AppDesign.brand)
                Text("Token 监控").font(.headline)
                Text(monitor.historyError ? "历史暂不可用" : "近 60 分钟").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { openSection(.activity) } label: {
                    HoverableTableRow(horizontalPadding: 8, verticalPadding: 6) {
                        HStack(spacing: 6) {
                            Image(systemName: "waveform.path.ecg").foregroundStyle(AppDesign.brand)
                            Text("活动").fontWeight(.medium)
                            Text("并发 \(monitor.concurrent)").monospacedDigit().foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        }.font(.callout)
                    }
                }
                .buttonStyle(.plain).help("打开活动页面，查看请求时间线")
                .accessibilityLabel("打开活动，当前并发 \(monitor.concurrent) 个请求")
            }
            .padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 6)
            Divider()
            ActivityThroughputChart(samples: monitor.samples, rolling: monitor.rolling).padding(14)
            Divider()
            Button { openSection(.usage) } label: {
                HoverableTableRow(horizontalPadding: 8, verticalPadding: 8) {
                    HStack(spacing: 6) {
                        Text("今日用量")
                        Text(usage.isAvailable ? (usage.todayTokens.map { UsageFormat.compact($0) + " Tokens" } ?? "读取中…") : "暂不可用")
                            .fontWeight(.semibold).monospacedDigit()
                        Spacer()
                        Text("缓存率 \(UsageFormat.cacheRateText(usage.cacheRate))").foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    }.font(.callout)
                }
            }
            .buttonStyle(.plain)
            .help(usage.menuHelp).accessibilityLabel(usage.menuTitle)
            .padding(6)
        }
        .frame(width: 384)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
