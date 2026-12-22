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
    private var initialConfig: AnyCancellable?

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

    /// 镜像先安装有效快照，再发布连接状态。只取首次就绪，已就绪时同步读取。
    func migrateLegacyWhenReady(in store: ConfigStore) {
        guard initialConfig == nil, defaults.object(forKey: Self.defaultsKey) == nil else { return }
        initialConfig = store.$isCoreConnected.first(where: { $0 }).sink { [weak self, weak store] _ in
            guard let store else { return }
            self?.migrateLegacy(store.config.extensions.tpsEnabled)
        }
    }

    /// 快照到达前用户可能已操作过开关，因此写入前再次检查（含显式关闭）。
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

    /// 速率带明确单位 TPS（每秒输出 Token 的估算值），不把估算当作实际用量。
    static func tps(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        return compact(value) + " TPS"
    }

    /// 实时预估值带近似符号；菜单栏和面板直接使用这个完整显示串。
    static func approximateTPS(_ value: Double?) -> String {
        let text = tps(value)
        guard text != "—", value != 0, !text.hasPrefix("<"), !text.hasPrefix(">") else { return text }
        return "≈" + text
    }

    /// Token 计数用于滚动窗口和历史分钟图，与当前 TPS 区分。
    static func tokens(_ count: Double?) -> String {
        guard let count, count.isFinite, count >= 0 else { return "—" }
        return compact(count) + " Token"
    }

    /// 缺失的分类与缺失的样本都显示 —；已连接的空闲则显示 0。
    static func count(_ value: Int?) -> String {
        guard let value, value >= 0 else { return "—" }
        return String(value)
    }
}

/// 前端读到的吞吐镜像：来自核心快照，本身不采样。界面只在值变化时刷新。
@MainActor
final class TPSMirror: ObservableObject {
    @Published private(set) var samples: [ActivityThroughput.Sample] = []
    @Published private(set) var rolling: UsageStore.SecondTotals?
    @Published private(set) var concurrent = 0
    /// 核心实时估算；旧核心缺字段时由确认过的近期活动回退填充。
    @Published private(set) var estimate: CoreLiveThroughput.Estimate?
    /// 当前估算来自旧核心的近期活动回退，而不是当前帧的实时样本。
    @Published private(set) var usesFallbackEstimate = false
    @Published private(set) var historyError = false
    /// 已收到带吞吐数据的核心帧。
    @Published private(set) var isConnected = false
    /// 任一读数变化后发出，用于刷新菜单栏标签。
    let changes = PassthroughSubject<Void, Never>()

    private var observer: AnyCancellable?

    init(source: CoreLiveMirror = .shared) {
        apply(source.throughput, fallback: TPSFallback.estimate(from: source.snapshot))
        observer = NotificationCenter.default
            .publisher(for: CoreLive.mirrorDidChangeNotification, object: source)
            .sink { [weak self] _ in
                guard let self else { return }
                self.apply(source.throughput, fallback: TPSFallback.estimate(from: source.snapshot))
            }
    }

    /// 默认参数保持既有调用兼容。只有 live 存在却没有新字段（旧核心）时才使用回退；
    /// 新核心字段存在时永远以实时估算为准。
    func apply(_ live: CoreLiveThroughput?, fallback: CoreLiveThroughput.Estimate? = nil) {
        let connected = live != nil
        let concurrent = live?.concurrent ?? 0
        let historyError = live?.historyError ?? false
        let rolling = live?.rolling.map { UsageStore.SecondTotals(input: $0.input, output: $0.output) }
        let samples = live?.samples.map {
            ActivityThroughput.Sample(minute: $0.minute, input: $0.input, output: $0.output)
        } ?? []
        let estimate: CoreLiveThroughput.Estimate?
        let usesFallbackEstimate: Bool
        if let live, let liveEstimate = live.estimate {
            estimate = liveEstimate
            usesFallbackEstimate = false
        } else if live != nil {
            estimate = fallback
            usesFallbackEstimate = true
        } else {
            estimate = nil
            usesFallbackEstimate = false
        }
        var changed = false
        if isConnected != connected { isConnected = connected; changed = true }
        if self.concurrent != concurrent { self.concurrent = concurrent; changed = true }
        if self.historyError != historyError { self.historyError = historyError; changed = true }
        if self.rolling != rolling { self.rolling = rolling; changed = true }
        if self.samples != samples { self.samples = samples; changed = true }
        if self.estimate != estimate { self.estimate = estimate; changed = true }
        if self.usesFallbackEstimate != usesFallbackEstimate {
            self.usesFallbackEstimate = usesFallbackEstimate
            changed = true
        }
        if changed { changes.send() }
    }

    /// 菜单栏与面板共用的并发显示：未连接核心时是缺失值，不是空闲的 0。
    var concurrencyText: String {
        isConnected ? String(max(concurrent, 0)) : "—"
    }

    var estimatedTPSIndicator: String {
        TPSFormat.approximateTPS(estimate?.outputTPS)
    }
}

/// 菜单栏图标的固定版式。图形固定在左，两行文字右对齐在固定列内：第一行是并发请求数，
/// 第二行是带 ≈ 与 TPS 单位的预估值。读数位数变化时图形与右缘都不移动，字号也固定，
/// 只有超出列宽的极端读数（如 ≈>999G TPS）才逐级缩小。
/// 独立于 `@MainActor` 的 `TPSExtension`，绘制回调可直接取用。
private enum TPSIndicatorLayout {
    static let size = NSSize(width: 64, height: 22)
    static let inset: CGFloat = 1
    static let glyphWidth: CGFloat = 11.5
    static let fontSizes: [CGFloat] = [9, 8.5, 8, 7.5]
    /// 两行数字的垂直中线：第一行对齐箭头组，第二行对齐令牌图形。
    static let rowCenters: [CGFloat] = [16.5, 5.5]

    static func font(size: CGFloat) -> NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
    }

    static func rows(concurrent: Int, output: String) -> [String] {
        rows(concurrency: concurrent > 999 ? "999+" : String(max(concurrent, 0)), output: output)
    }

    static func rows(concurrency: String, output: String) -> [String] {
        [concurrency, output]
    }

    static func fontSize(for rows: [String]) -> CGFloat {
        let column = size.width - inset * 2 - glyphWidth
        for candidate in fontSizes {
            let attrs: [NSAttributedString.Key: Any] = [.font: font(size: candidate)]
            let width = rows.map { ($0 as NSString).size(withAttributes: attrs).width }.max() ?? 0
            if width <= column { return candidate }
        }
        return fontSizes[fontSizes.count - 1]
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
        preference.migrateLegacyWhenReady(in: store)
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
        // 让 AppKit 按固定尺寸的模板图和系统留白计算按钮宽度。
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.item = item
        item.autosaveName = "EZSwitch.Throughput"
        // 此处只处理首次注册和用户主动打开开关。读数变化和重连不修改可见性。
        item.isVisible = shown
        if let button = item.button {
            button.target = self
            button.action = #selector(toggle(_:))
            button.sendAction(on: .leftMouseDown)
        } else {
            NSLog("EZ Switch: Token 监控菜单项创建时没有可用的状态栏按钮")
        }
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        mirrorChanges = mirror.changes.sink { [weak self] in self?.refreshLabel() }
        refreshLabel()
    }

    private func refreshLabel() {
        guard let mirror, let button = item?.button else { return }
        Self.applyIndicator(concurrency: mirror.concurrencyText,
                            output: mirror.estimatedTPSIndicator, to: button)
    }

    static func applyIndicator(concurrent: Int, output: String, to button: NSButton) {
        let concurrency = concurrent > 999 ? "999+" : String(max(concurrent, 0))
        applyIndicator(concurrency: concurrency, output: output, to: button)
    }

    static func applyIndicator(concurrency: String, output: String, to button: NSButton) {
        let label = indicatorLabel(concurrency: concurrency, output: output)
        guard button.toolTip != label else { return }
        button.imagePosition = .imageOnly
        button.image = indicator(concurrency: concurrency, output: output)
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }

    static func indicatorLabel(concurrency: String, output: String) -> String {
        "并发请求 \(concurrency) 个\n预估输出速度 \(output)"
    }

    /// 能放进数字列的最大字号。常见读数（含 ≈ 与 TPS 单位、到 8.3k 量级）恒为 9pt。
    static func indicatorFontSize(concurrent: Int, output: String) -> CGFloat {
        TPSIndicatorLayout.fontSize(for: TPSIndicatorLayout.rows(concurrent: concurrent, output: output))
    }

    static func indicator(concurrent: Int, output: String) -> NSImage {
        let concurrency = concurrent > 999 ? "999+" : String(max(concurrent, 0))
        return indicator(concurrency: concurrency, output: output)
    }

    static func indicator(concurrency: String, output: String) -> NSImage {
        let rows = TPSIndicatorLayout.rows(concurrency: concurrency, output: output)
        let fontSize = TPSIndicatorLayout.fontSize(for: rows)
        let image = NSImage(size: TPSIndicatorLayout.size, flipped: false) { bounds in
            let font = TPSIndicatorLayout.font(size: fontSize)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
            let left = TPSIndicatorLayout.inset
            let right = bounds.width - TPSIndicatorLayout.inset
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

            // 按字体度量把数字的视觉中线落在固定位置，字号变化也不上下跳。
            for (text, center) in zip(rows, TPSIndicatorLayout.rowCenters) {
                let string = text as NSString
                let x = right - string.size(withAttributes: attrs).width
                let y = center - font.capHeight / 2 + font.descender
                string.draw(at: NSPoint(x: x, y: y), withAttributes: attrs)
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

private struct TPSPane: View {
    @ObservedObject var preference: TPSDisplayPreference

    var body: some View {
        ExtensionCard(title: "Token 监控", systemImage: "chart.xyaxis.line",
                      summary: "菜单栏显示并发请求与预估 TPS，点击查看实时估算、历史每分钟 Token、活动和今日用量。",
                      isEnabled: Binding(get: { preference.isShown }, set: { preference.setShown($0) })) {
            HStack(spacing: 16) {
                Image(nsImage: TPSExtension.indicator(concurrency: "3", output: "≈12.3 TPS"))
                    .padding(8).background(AppDesign.inset, in: RoundedRectangle(cornerRadius: AppDesign.Radius.inset))
                    .accessibilityLabel("菜单栏示例")
                Text("第一行为并发请求数，第二行为预估 TPS（≈ 近似值）。\n预估缺失时显示 —，空闲为 0；历史曲线按已结束自然分钟汇总 Token。\n仅影响当前 macOS 账户的菜单栏显示，关闭后仍在后台采集。")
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

/// 弹窗里统一的单色图标：同一字号、同一方框、次色，不加底座。
private struct TPSIcon: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 12, weight: .medium))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(.secondary)
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
    }
}

/// 菜单栏 Token 监控面板：冷灰画布上两张卡片——吞吐曲线卡与入口卡，标题行在画布上。
/// 入口卡把「活动」「今日用量」放在同一组：图标、标题、数值、箭头逐列对齐，行高相同。
struct TPSPopover: View {
    @ObservedObject var mirror: TPSMirror
    @ObservedObject var usage: MenuUsageSummary
    let openSection: (SettingsSection) -> Void

    var body: some View {
        VStack(spacing: 10) {
            header
            ActivityThroughputChart(samples: mirror.samples,
                                    estimate: mirror.estimate,
                                    concurrency: mirror.isConnected ? mirror.concurrent : nil,
                                    usesFallbackEstimate: mirror.usesFallbackEstimate)
                .padding(12)
                .modifier(CardSurfaceModifier(cornerRadius: AppDesign.Radius.inset))
            VStack(spacing: 0) {
                activityRow
                Divider().padding(.horizontal, 8)
                usageRow
            }
            .padding(4)
            .modifier(CardSurfaceModifier(cornerRadius: AppDesign.Radius.inset))
        }
        .padding(12)
        .frame(width: 384)
        .background(ActivityTheme.canvas)
    }

    private var header: some View {
        HStack(spacing: 8) {
            TPSIcon(name: "chart.xyaxis.line")
            Text("Token 监控").font(.headline)
            Text(headerStatus).font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .padding(.horizontal, 2)
    }

    private var headerStatus: String {
        if !mirror.isConnected { return "等待核心" }
        if mirror.historyError { return "历史暂不可用" }
        return ""
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.tertiary)
            .frame(width: 10)
            .accessibilityHidden(true)
    }

    /// 并发请求数用定宽等宽数字：0…99 之间变化不改变行内布局；有请求时数字用品牌色，空闲退回次色。
    private var activityRow: some View {
        Button { openSection(.activity) } label: {
            TPSLinkRow(horizontalPadding: 8, verticalPadding: 6) {
                HStack(spacing: 8) {
                    TPSIcon(name: "waveform.path.ecg")
                    Text("活动")
                    Spacer(minLength: 8)
                    HStack(spacing: 4) {
                        Text("并发请求").foregroundStyle(.secondary)
                        Text(mirror.concurrencyText)
                            .fontWeight(.semibold).monospacedDigit()
                            .foregroundStyle(mirror.concurrent > 0 ? AppDesign.brand : Color.secondary)
                            .frame(minWidth: 18, alignment: .trailing)
                    }
                    chevron
                }
                .font(.callout).lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .help("打开活动页面，查看请求时间线")
        .accessibilityLabel("打开活动，当前并发请求 \(mirror.concurrencyText) 个")
    }

    private var usageValue: String {
        guard usage.isAvailable else { return "暂不可用" }
        return usage.todayTokens.map { UsageFormat.compact($0) + " Token" } ?? "读取中…"
    }

    /// 缓存命中率列为完整百分比留出空间。
    private var usageRow: some View {
        Button { openSection(.usage) } label: {
            TPSLinkRow(horizontalPadding: 8, verticalPadding: 6) {
                HStack(spacing: 8) {
                    TPSIcon(name: "chart.bar")
                    Text("今日用量")
                    Text(usageValue).fontWeight(.semibold).monospacedDigit()
                    Spacer(minLength: 8)
                    Text("\(UsageSortKey.cacheRate.title) \(UsageFormat.cacheRateText(usage.cacheRate))")
                        .monospacedDigit().foregroundStyle(.secondary)
                        .frame(minWidth: 108, alignment: .trailing)
                    chevron
                }
                .font(.callout).lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .help(usage.menuHelp).accessibilityLabel(usage.menuTitle)
    }
}
