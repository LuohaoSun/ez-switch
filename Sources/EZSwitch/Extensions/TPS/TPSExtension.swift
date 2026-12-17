import AppKit
import Combine
import SwiftUI

extension ExtensionSettings {
    /// 旧版把显示开关存在共享配置里。现仅用于首次启动时迁移到每账户偏好，核心采样不再看它。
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

/// 菜单栏 Token 监控「是否显示」：每个 macOS 账户各自的 UserDefaults 偏好，不进共享配置。
/// 它只控制前端界面；核心的采样始终开启。
@MainActor
final class TPSDisplayPreference: ObservableObject {
    static let shared = TPSDisplayPreference()
    static let defaultsKey = "EZSwitch.tps.menuBarVisible"

    @Published private(set) var isShown: Bool
    private let defaults: UserDefaults
    private var external: AnyCancellable?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isShown = defaults.bool(forKey: Self.defaultsKey)
        // 同账户下其他进程或 `defaults write` 的修改也同步到界面。
        external = NotificationCenter.default
            .publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .sink { [weak self] _ in self?.reload() }
    }

    func setShown(_ shown: Bool) {
        defaults.set(shown, forKey: Self.defaultsKey)
        reload()
    }

    /// 偏好从未写过时，沿用旧配置里的开关一次；已有偏好（含显式关闭）不被覆盖。
    func migrateLegacy(_ legacyEnabled: Bool) {
        guard legacyEnabled, defaults.object(forKey: Self.defaultsKey) == nil else { return }
        setShown(true)
    }

    private func reload() {
        let value = defaults.bool(forKey: Self.defaultsKey)
        if isShown != value { isShown = value }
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

/// 前端读到的吞吐镜像：来自核心快照，本身不采样。界面只在值变化时刷新。
@MainActor
final class TPSMirror: ObservableObject {
    @Published private(set) var samples: [ActivityThroughput.Sample] = []
    @Published private(set) var rolling: UsageStore.SecondTotals?
    @Published private(set) var concurrent = 0
    @Published private(set) var historyError = false
    /// 已收到带吞吐数据的核心帧。
    @Published private(set) var isConnected = false
    /// 任一读数变化后发出，用于刷新菜单栏标签。
    let changes = PassthroughSubject<Void, Never>()

    private var observer: AnyCancellable?

    init(source: CoreLiveMirror = .shared) {
        apply(source.throughput)
        observer = NotificationCenter.default
            .publisher(for: CoreLive.mirrorDidChangeNotification, object: source)
            .sink { [weak self] _ in self?.apply(source.throughput) }
    }

    func apply(_ live: CoreLiveThroughput?) {
        let connected = live != nil
        let concurrent = live?.concurrent ?? 0
        let historyError = live?.historyError ?? false
        let rolling = live?.rolling.map { UsageStore.SecondTotals(input: $0.input, output: $0.output) }
        let samples = live?.samples.map {
            ActivityThroughput.Sample(minute: $0.minute, input: $0.input, output: $0.output)
        } ?? []
        var changed = false
        if isConnected != connected { isConnected = connected; changed = true }
        if self.concurrent != concurrent { self.concurrent = concurrent; changed = true }
        if self.historyError != historyError { self.historyError = historyError; changed = true }
        if self.rolling != rolling { self.rolling = rolling; changed = true }
        if self.samples != samples { self.samples = samples; changed = true }
        if changed { changes.send() }
    }
}

@MainActor
final class TPSExtension: NSObject, NSPopoverDelegate {
    static let shared = TPSExtension()
    static let pane = ExtensionPaneEntry(id: "tps") { _, _ in AnyView(TPSPane(preference: .shared)) }

    private var visibility: AnyCancellable?
    private var mirrorChanges: AnyCancellable?
    private var item: NSStatusItem?
    private var mirror: TPSMirror?
    private var usage: MenuUsageSummary?
    private let popover = NSPopover()
    private var closedAt: TimeInterval = 0

    /// 前端入口：只按当前账户的显示偏好创建/移除菜单栏项，读核心镜像，不做任何采样。
    func start(in store: ConfigStore) {
        let preference = TPSDisplayPreference.shared
        preference.migrateLegacy(store.config.extensions.tpsEnabled)
        visibility = preference.$isShown.removeDuplicates().sink { [weak self, weak store] in
            guard let store else { return }
            self?.setShown($0, usage: store.usageStore)
        }
    }

    private func setShown(_ shown: Bool, usage store: UsageStore) {
        guard shown != (item != nil) else { return }
        guard shown else {
            mirrorChanges = nil
            popover.close()
            popover.contentViewController = nil
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            mirror = nil
            usage = nil
            return
        }
        let mirror = TPSMirror()
        self.mirror = mirror
        usage = MenuUsageSummary(store: store)
        usage?.invalidate()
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
        mirrorChanges = mirror.changes.sink { [weak self] in self?.refreshLabel() }
        refreshLabel()
    }

    private func refreshLabel() {
        guard let mirror, let button = item?.button else { return }
        let output = mirror.rolling.map { TPSFormat.compact($0.output) } ?? "—"
        let label = "当前并发 \(mirror.concurrent) 个请求\n最近 60 秒输出约 \(output) TPM"
        guard button.toolTip != label else { return }
        let view = button.subviews.compactMap { $0 as? TPSLabel }.first
        view?.image = Self.indicator(concurrent: mirror.concurrent, output: output)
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
        guard let mirror, let usage else { return }
        usage.invalidate()
        let root = TPSPopover(mirror: mirror, usage: usage) { [weak self] section in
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
    @ObservedObject var preference: TPSDisplayPreference

    var body: some View {
        ExtensionCard(title: "Token 监控", systemImage: "chart.xyaxis.line",
                      summary: "菜单栏显示并发请求数和输出 TPM，点击查看趋势、活动和今日用量。",
                      isEnabled: Binding(get: { preference.isShown }, set: { preference.setShown($0) })) {
            HStack(spacing: 16) {
                Image(nsImage: TPSExtension.indicator(concurrent: 3, output: "8.3k"))
                    .padding(8).background(AppDesign.inset, in: RoundedRectangle(cornerRadius: AppDesign.Radius.inset))
                    .accessibilityLabel("菜单栏示例")
                Text("上行显示正在处理的请求数，下行显示最近 60 秒的输出量。\n输出 TPM 每 2 秒刷新，曲线按自然分钟汇总。\n此开关只影响当前 macOS 账户的菜单栏显示，关闭后后台仍持续采集。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// 菜单栏面板里的整行可点入口：悬停给一层淡底，不改变行高与内容位置。
private struct TPSLinkRow<Content: View>: View {
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let content: Content

    @StateObject private var hover = HoverState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(horizontalPadding: CGFloat, verticalPadding: CGFloat, @ViewBuilder content: () -> Content) {
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.content = content()
    }

    var body: some View {
        content
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(hover.isHovered ? ActivityTheme.hover : Color.clear,
                        in: RoundedRectangle(cornerRadius: AppDesign.Radius.row, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: AppDesign.Radius.row, style: .continuous))
            .onHover { hovering in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { hover.isHovered = hovering }
            }
    }
}

/// 菜单栏 Token 监控面板：冷灰画布上两张卡片——吞吐曲线卡与今日用量卡，标题行在画布上。
struct TPSPopover: View {
    @ObservedObject var mirror: TPSMirror
    @ObservedObject var usage: MenuUsageSummary
    let openSection: (SettingsSection) -> Void

    var body: some View {
        VStack(spacing: 10) {
            header
            ActivityThroughputChart(samples: mirror.samples, rolling: mirror.rolling)
                .padding(12)
                .modifier(CardSurfaceModifier(cornerRadius: AppDesign.Radius.inset))
            usageRow
                .padding(4)
                .modifier(CardSurfaceModifier(cornerRadius: AppDesign.Radius.inset))
        }
        .padding(12)
        .frame(width: 384)
        .background(ActivityTheme.canvas)
    }

    private var header: some View {
        HStack(spacing: 7) {
            Image(systemName: "chart.xyaxis.line")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ActivityTheme.cobalt)
                .frame(width: 22, height: 22)
                .background(ActivityTheme.cobalt.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityHidden(true)
            Text("Token 监控").font(.headline)
            Text(mirror.historyError ? "历史暂不可用" : "近 60 分钟").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button { openSection(.activity) } label: {
                TPSLinkRow(horizontalPadding: 8, verticalPadding: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform.path.ecg").foregroundStyle(ActivityTheme.cobalt)
                        Text("活动").fontWeight(.medium)
                        // 有并发请求时数字用青绿胶囊，空闲时退回次色。
                        Text("并发 \(mirror.concurrent)").monospacedDigit()
                            .foregroundStyle(mirror.concurrent > 0 ? ActivityTheme.teal : Color.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background((mirror.concurrent > 0 ? ActivityTheme.teal : ActivityTheme.slate).opacity(0.12),
                                        in: Capsule())
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    }.font(.callout)
                }
            }
            .buttonStyle(.plain).help("打开活动页面，查看请求时间线")
            .accessibilityLabel("打开活动，当前并发 \(mirror.concurrent) 个请求")
        }
        .padding(.leading, 2)
    }

    private var usageRow: some View {
        Button { openSection(.usage) } label: {
            TPSLinkRow(horizontalPadding: 8, verticalPadding: 6) {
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
    }
}
