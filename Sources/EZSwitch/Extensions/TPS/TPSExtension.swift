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

    /// 监控只显示整数。超过四位用整千计，保留与无样本和空闲的区别。
    static func integerRate(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        if value == 0 { return "0" }
        if value < 1 { return "<1" }
        if value < 9999.5 { return String(Int(value.rounded())) }
        for (scale, suffix) in [(1e3, "k"), (1e6, "M"), (1e9, "G")] {
            let count = (value / scale).rounded()
            if count < 1000 { return String(Int(count)) + suffix }
        }
        return ">1T"
    }

    static func tps(_ value: Double?) -> String {
        let text = integerRate(value)
        return text == "—" ? text : text + " TPS"
    }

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
        receive(source.snapshot)
        observer = NotificationCenter.default
            .publisher(for: CoreLive.mirrorDidChangeNotification, object: source)
            .sink { [weak self] _ in
                self?.receive(source.snapshot)
            }
    }

    private func receive(_ frame: CoreLiveSnapshot?) {
        apply(frame?.throughput, fallback: TPSFallback.estimate(from: frame))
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

    /// 分子只计算正在生成的请求。旧核心快照缺少分类时仍保留已知的并发总数。
    var concurrencyText: String {
        guard isConnected else { return "—" }
        let generating = estimate?.generating ?? (concurrent == 0 ? 0 : nil)
        return "\(TPSFormat.count(generating))/\(concurrent)"
    }

    var estimatedTPSIndicator: String {
        TPSFormat.integerRate(estimate?.outputTPS)
    }
}

/// 菜单栏图标的固定版式。图形固定在左，两行文字右对齐在固定列内：第一行是并发请求数，
/// 第二行只显示预估速度数值。读数位数变化时图形与右缘都不移动，字号也固定，
/// 只有超出列宽的极端读数（如 999M）才逐级缩小。
/// 独立于 `@MainActor` 的 `TPSExtension`，绘制回调可直接取用。
private enum TPSIndicatorLayout {
    // 9pt 等宽数字下四位约 24.3pt，另留 11.5pt 图形和两侧各 1pt。
    static let size = NSSize(width: 38, height: 22)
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
    private var activity: TPSActivitySession?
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
            stopActivity()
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
        "生成中/总并发 \(concurrency)\n预估 TPS \(output)"
    }

    /// 常见读数使用 9pt 等宽数字。
    static func indicatorFontSize(concurrent: Int, output: String) -> CGFloat {
        TPSIndicatorLayout.fontSize(for: TPSIndicatorLayout.rows(concurrent: concurrent, output: output))
    }

    static func indicator(concurrent: Int, output: String) -> NSImage {
        let concurrency = concurrent > 999 ? "999+" : String(max(concurrent, 0))
        return indicator(concurrency: concurrency, output: output)
    }

    static func indicator(concurrency: String, output: String) -> NSImage {
        let rows = TPSIndicatorLayout.rows(concurrency: concurrency, output: output)
        let fontSize = TPSIndicatorLayout.fontSize(for: [output])
        let topSize = TPSIndicatorLayout.fontSize(for: [concurrency])
        let topFont = TPSIndicatorLayout.font(size: topSize)
        let topWidth = (concurrency as NSString).size(withAttributes: [.font: topFont]).width
        let column = TPSIndicatorLayout.size.width - 2 * TPSIndicatorLayout.inset - TPSIndicatorLayout.glyphWidth
        let showArrows = topWidth <= column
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
            if showArrows { arrows.stroke() }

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
            for (index, row) in zip(rows, TPSIndicatorLayout.rowCenters).enumerated() {
                let (text, center) = row
                let rowFont = index == 0 ? topFont : font
                var attributes = attrs
                attributes[.font] = rowFont
                let string = text as NSString
                let width = string.size(withAttributes: attributes).width
                let y = center - rowFont.capHeight / 2 + rowFont.descender
                // 极高并发优先完整保留分子、分母，不挤占下排速度的空间。
                NSGraphicsContext.saveGraphicsState()
                let transform = NSAffineTransform()
                transform.translateX(by: right, yBy: y)
                transform.scaleX(by: min(1, (right - left) / max(1, width)), yBy: 1)
                transform.concat()
                string.draw(at: NSPoint(x: -width, y: 0), withAttributes: attributes)
                NSGraphicsContext.restoreGraphicsState()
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
        let session = TPSActivitySession()
        activity = session
        let root = TPSPopover(mirror: mirror, usage: usage, activity: session.model) { [weak self] section in
            self?.popover.performClose(nil)
            AppWindowCoordinator.shared.showSettings(store: .shared, section: section)
        }
        popover.showMenuContent(root, below: button)
        guard popover.isShown else {
            stopActivity()
            popover.contentViewController = nil
            return
        }
        if let window = popover.contentViewController?.view.window {
            window.makeKey()
            Self.prepareInitialFocus(in: window, event: NSApp.currentEvent?.type)
        }
    }

    /// 仅在鼠标打开时清除初始焦点，Tab 仍可访问各页面入口。
    static func prepareInitialFocus(in window: NSWindow, event: NSEvent.EventType?) {
        if event != .keyDown && event != .keyUp {
            window.makeFirstResponder(nil)
        }
    }

    private func stopActivity() {
        activity?.stop()
        activity = nil
    }

    func popoverDidClose(_ notification: Notification) {
        stopActivity()
        closedAt = ProcessInfo.processInfo.systemUptime
        popover.contentViewController = nil
    }
}

private struct TPSPane: View {
    @ObservedObject var preference: TPSDisplayPreference

    var body: some View {
        ExtensionCard(title: "Token 监控", systemImage: "chart.xyaxis.line",
                      summary: "菜单栏显示并发请求数与预估 TPS，点击查看最近 60 秒的请求时间线。",
                      isEnabled: Binding(get: { preference.isShown }, set: { preference.setShown($0) })) {
            HStack(spacing: 16) {
                Image(nsImage: TPSExtension.indicator(concurrency: "2/3", output: "128"))
                    .padding(8).background(AppDesign.inset, in: RoundedRectangle(cornerRadius: AppDesign.Radius.inset))
                    .accessibilityLabel("菜单栏示例")
                Text("第一行为生成中/总并发，第二行为预估 TPS。\n等待首字和输出停顿只计入总并发。点击可打开活动、用量或性能页。\n仅影响当前 macOS 账户的菜单栏显示，关闭后仍在后台采集。")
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

/// 三个并列入口与设置窗口侧栏使用同一标识。今日用量独立于并发快照。
struct TPSPopover: View {
    @ObservedObject var mirror: TPSMirror
    @ObservedObject var usage: MenuUsageSummary
    let activity: ActivityViewModel
    let openSection: (SettingsSection) -> Void

    static let destinations: [SettingsSection] = [.activity, .usage, .performance, .quota]
    static func symbol(for section: SettingsSection) -> String {
        switch section {
        case .activity: return "waveform.path.ecg"
        case .usage: return "chart.bar"
        case .quota: return "chart.pie"
        default: return "speedometer"
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                TPSIcon(name: "chart.xyaxis.line")
                Text("Token 监控").font(.headline)
                Spacer()
                Text(!mirror.isConnected ? "等待核心" : mirror.usesFallbackEstimate ? "基于近期活动估算" : "基于近 24 小时的生成速度估算")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 2)
            VStack(spacing: 12) {
                TPSLiveMetrics(estimate: mirror.estimate, concurrency: mirror.isConnected ? mirror.concurrent : nil)
                Divider()
                HStack {
                    Text("实时活动").font(.callout.weight(.semibold))
                    Spacer()
                    Text("近 60 秒").font(.caption).foregroundStyle(.secondary)
                }
                ActivityTimeline(model: activity, height: 6 * ActivityTimeline.lineHeight, openActivity: { openSection(.activity) })
                Divider()
                HStack(spacing: 5) {
                    Text("今日用量").foregroundStyle(.secondary)
                    Text(usageValue).fontWeight(.medium)
                    Spacer(minLength: 4)
                    Text(UsageSortKey.cacheRate.title).foregroundStyle(.secondary)
                    Text(UsageFormat.cacheRateText(usage.cacheRate)).fontWeight(.medium)
                }
                .font(.caption).monospacedDigit().lineLimit(1)
                .help(usage.menuHelp).accessibilityElement(children: .combine)
            }
            .padding(12)
            .modifier(CardSurfaceModifier(cornerRadius: AppDesign.Radius.inset))
            HStack(spacing: 0) {
                ForEach(Self.destinations, id: \.self) { section in
                    if section != .activity { Divider().frame(height: 16) }
                    Button { openSection(section) } label: {
                        TPSLinkRow(horizontalPadding: 4, verticalPadding: 7) {
                            HStack(spacing: 5) {
                                TPSIcon(name: Self.symbol(for: section))
                                Text(section.title).font(.callout.weight(.medium))
                            }.frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("打开\(section.title)页面")
                    .accessibilityLabel("打开\(section.title)")
                }
            }
            .padding(4)
            .modifier(CardSurfaceModifier(cornerRadius: AppDesign.Radius.inset))
        }
        .padding(12)
        .frame(width: 404)
        .background(ActivityTheme.canvas)
    }

    private var usageValue: String {
        guard usage.isAvailable else { return "暂不可用" }
        return usage.todayTokens.map { UsageFormat.compact($0) + " Token" } ?? "读取中…"
    }
}
