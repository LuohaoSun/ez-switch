import SwiftUI

extension ActivityLimits {
    static let stallMS = 10_000
    static let slowMS = 5_000
}

enum ActivityVisualization: String, CaseIterable {
    case timeline = "时间线", routes = "流向图"
}

enum ActivityWindow: Int, CaseIterable {
    case minute = 60, twoMinutes = 120, five = 300, fifteen = 900
    var title: String { self == .minute ? "60 秒" : "\(rawValue / 60) 分钟" }
    func tick(_ index: Int) -> String {
        if index == 0 { return "现在" }
        let seconds = index * rawValue / 4
        if self == .minute || self == .twoMinutes { return "−\(seconds)s" }
        if seconds % 60 != 0 { return String(format: "−%d:%02d", seconds / 60, seconds % 60) }
        return seconds < 60 ? "−\(seconds)s" : "−\(seconds / 60)m"
    }
}

enum ActivityFilter: String, CaseIterable {
    case all = "全部", active = "进行中", failed = "失败", fallback = "自动切换", slow = "慢请求", stalled = "输出停顿"
    func includes(_ row: ActivityRowModel) -> Bool {
        switch self {
        case .all: return true
        case .active: return row.isActive
        case .failed: return row.phase == .failed
        case .fallback: return row.didFallback
        case .stalled: return row.isStalled
        case .slow:
            let wait = row.performance?.effectiveTTFTMS ?? row.firstOutputMS.map {
                Double(max(0, row.elapsedMS - (row.currentAttemptMS ?? row.elapsedMS)) + $0)
            }
            return (wait ?? (row.isActive ? Double(row.elapsedMS) : 0)) >= Double(ActivityLimits.slowMS)
        }
    }
    var help: String {
        switch self {
        case .slow: return "从请求开始到首个有效输出已等待至少 5 秒，包含自动切换等待"
        case .stalled: return "已开始生成，连续 10 秒没有有效输出。心跳不计入输出。"
        case .failed: return "最终失败的请求，不含已取消和自动切换成功"
        case .fallback: return "发生过自动切换的请求，包含整条尝试链"
        default: return "按请求计数，同一请求的多次尝试只计一次"
        }
    }
}

struct ActivityBand: Equatable {
    enum Kind: String, CaseIterable {
        case network = "准备与上传", waiting = "等待首字", output = "生成", stalled = "停顿", failed = "失败", neutral = "其他"
        /// 蓝色准备、琥珀色等待、青绿色生成、紫色停顿。失败与取消沿用状态色。
        var color: Color {
            switch self {
            case .network: return AppDesign.chartInput
            case .waiting: return ActivityTheme.warning.opacity(0.78)
            case .output: return AppDesign.chartOutput
            case .stalled: return ActivityTheme.stalled
            case .failed: return ActivityTheme.danger
            case .neutral: return ActivityTheme.neutral
            }
        }
    }
    let kind: Kind
    let start: Double
    let end: Double

    /// 以快照时刻为右端，归一化到 0...1。尝试的墙钟起点用于对齐，段长用单调时钟。
    static func make(_ row: ActivityRowModel, now: Date, window: ActivityWindow) -> [Self] {
        let span = Double(window.rawValue * 1000)
        let duration = Double(row.elapsedMS)
        let origin = row.isActive ? span - duration : span + row.startedAt.timeIntervalSince(now) * 1000
        var bands: [Self] = []
        func add(_ kind: Kind, _ a: Double, _ b: Double) {
            let x = max(0, (origin + a) / span)
            let y = min(1, (origin + b) / span)
            if y > x { bands.append(Self(kind: kind, start: x, end: y)) }
        }
        let length = max(1, duration)
        switch row.phase {
        case .failed, .fallenBack: add(.failed, 0, length)
        case .cancelled: add(.neutral, 0, length)
        default:
            let first = row.firstOutputMS.map(Double.init) ?? UsagePerformance.validDuration(row.performance?.ttftMS)
            guard let first else {
                add(row.isActive ? .waiting : .neutral, 0, length)
                return bands
            }
            let wait = min(first, duration)
            let phases = row.ttftBreakdown
            let network = min(wait, phases.map { $0.preparationMS + $0.connectionMS + $0.uploadMS } ?? 0)
            add(.network, 0, network)
            add(.waiting, network, wait)
            let last = row.isStalled ? min(length, max(wait, Double(row.lastOutputMS ?? 0))) : length
            add(.output, wait, last)
            add(.stalled, last, length)
        }
        return bands
    }
}

enum ActivityTimelineMotion {
    static let limit = 1.25

    static func elapsed(since anchor: TimeInterval, now: TimeInterval) -> TimeInterval {
        guard anchor.isFinite, now.isFinite else { return 0 }
        return min(limit, max(0, now - anchor))
    }

    static func shifted(_ bands: [ActivityBand], elapsed: TimeInterval,
                        window: ActivityWindow, active: Bool) -> [ActivityBand] {
        guard elapsed.isFinite, elapsed > 0 else { return bands }
        let shift = elapsed / Double(window.rawValue)
        return bands.enumerated().compactMap { index, band in
            let start = max(0, band.start - shift)
            let end = active && index == bands.count - 1 ? 1 : band.end - shift
            return end > start ? ActivityBand(kind: band.kind, start: start, end: end) : nil
        }
    }
}

struct ActivityLane: Identifiable {
    let request: ActivityRowModel
    let bands: [ActivityBand]
    var id: UUID { request.id }

    var provider: String { Self.label(request.upstreamProvider) }
    var model: String { Self.label(request.upstreamModel) }

    private static func label(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "—" }
        return value
    }

    var help: String {
        let row = request
        var lines = ["#\(row.shortID) · \(row.routeName) · \(provider) · \(model)",
                     "\(row.progressHelp ?? row.statusText) · 总耗时 \(row.durationText)"]
        if row.attempts.count > 1 {
            for attempt in row.attempts {
                let duration = attempt.durationMS.map { ActivityFormat.elapsed(ms: $0) } ?? "—"
                let status = attempt.outcome == .pending ? "进行中" : attempt.statusPhrase
                let code = attempt.statusCode.map { "（\($0)）" } ?? ""
                lines.append("\(attempt.attempt). \(Self.label(attempt.provider)) · \(Self.label(attempt.model)) · \(status)\(code) · \(duration)")
            }
        } else {
            lines.append("点击高亮对应请求")
        }
        return lines.joined(separator: "\n")
    }
}

extension ActivityViewModel {
    var lanes: [ActivityLane] {
        let attempts = Dictionary(grouping: rows, by: \.groupID)
        let requests = filteredRequests
        let ordered = requests.filter(\.isActive) + requests.filter { !$0.isActive }
        return ordered.compactMap { request in
            if let end = request.endedAt, generatedAt.timeIntervalSince(end) >= Double(timeWindow.rawValue) { return nil }
            let bands = (attempts[request.id] ?? [request]).reversed().flatMap {
                ActivityBand.make($0, now: generatedAt, window: timeWindow)
            }
            return ActivityLane(request: request, bands: bands)
        }
    }
}

/// 三列均分标签区，长名称从中间省略以保留账号后缀。
private struct TimelineLabels: View {
    var lane: ActivityLane? = nil

    var body: some View {
        HStack(spacing: 8) {
            Text(lane?.request.routeName ?? "路由 ID")
                .font(lane == nil ? ActivityTypeScale.cell : ActivityTypeScale.labelMedium)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            Text(lane?.provider ?? "供应商")
                .font(lane == nil ? ActivityTypeScale.cell : ActivityTypeScale.pill)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            Text(lane?.model ?? "模型 ID")
                .foregroundStyle(.secondary)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 294)
        .lineLimit(1).truncationMode(.middle)
    }
}

/// LazyVStack 会保留已滚出视口的行。仅在显示期间订阅帧更新。
private final class LanePresentation: ObservableObject {
    @Published var visible = false
    @Published var completedAt: TimeInterval?
}

/// 一条请求的时间线：左侧路由、当前供应商与模型，中间分段条，右侧状态与耗时。
/// 行高固定为 `lineHeight`，外层滚动区按它整除计算可见行数。
private struct ActivityTimelineLaneRow: View {
    let lane: ActivityLane
    let accent: Color
    let isHighlighted: Bool
    let isRelated: Bool
    let statusWidth: CGFloat
    let lineHeight: CGFloat
    let window: ActivityWindow
    let anchor: TimeInterval
    let frozenAt: TimeInterval?
    let animate: Bool
    let onToggle: () -> Void

    @StateObject private var hover = HoverState()
    @StateObject private var presentation = LanePresentation()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let row = lane.request
        Button(action: onToggle) {
            HStack(spacing: 12) {
                TimelineLabels(lane: lane)
                track(row)
                HStack(spacing: 4) {
                    // 异常与进行中保留语义色，正常结束降为次要色，成功不抢眼。
                    Text(row.graphStatusText).foregroundStyle(row.statusForeground)
                    Text(row.isStalled ? ActivityFormat.elapsed(ms: row.outputSilenceMS ?? 0) : row.durationText)
                        .monospacedDigit().foregroundStyle(.secondary).frame(width: 50, alignment: .trailing)
                }.frame(width: statusWidth, alignment: .trailing)
            }
            .lineLimit(1).font(ActivityTypeScale.cell)
            .padding(.horizontal, ActivityTimeline.sideInset)
            .background(background, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            // 左缘状态轨与请求表同一规则：高亮 `brand`、异常取状态语义色、进行中取该请求的识别色。
            .overlay(alignment: .leading) {
                if let rail = railColor(row) {
                    Capsule().fill(rail).frame(width: 2, height: lineHeight - 10)
                }
            }
            .opacity(isRelated ? 1 : 0.55)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onAppear { presentation.visible = true }
        .onDisappear { presentation.visible = false }
        .onChange(of: row.isActive) { active in
            presentation.completedAt = !active && animate ? ProcessInfo.processInfo.systemUptime : nil
        }
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { hover.isHovered = hovering }
        }
        .help(lane.help)
    }

    private var background: Color {
        if isHighlighted { return ActivityTheme.brand.opacity(0.08) }
        return hover.isHovered ? ActivityTheme.hover : Color.clear
    }

    private func railColor(_ row: ActivityRowModel) -> Color? {
        if isHighlighted { return ActivityTheme.brand }
        switch row.emphasis {
        case .alert: return ActivityTheme.color(for: row.tone)
        case .live: return accent
        case .quiet: return nil
        }
    }

    /// 帧时钟只作用于可见行的画布。标签、分组和统计仍按快照更新。
    private func track(_ row: ActivityRowModel) -> some View {
        let active = row.isActive
        let moving = presentation.visible && animate && frozenAt == nil && !reduceMotion
        let completedAt = presentation.completedAt
        let stale = ProcessInfo.processInfo.systemUptime - anchor >= ActivityTimelineMotion.limit
        return TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !moving || stale)) { _ in
            let now = frozenAt ?? ProcessInfo.processInfo.systemUptime
            let delta = reduceMotion ? 0 : ActivityTimelineMotion.elapsed(since: anchor, now: now)
            let bands = ActivityTimelineMotion.shifted(lane.bands, elapsed: delta, window: window, active: active)
            let pulse = moving && delta < ActivityTimelineMotion.limit ? (1 - cos(now * .pi)) / 2 : 0
            let fade = completedAt.map { (now - $0) / 0.3 } ?? 1
            Canvas { context, size in
                ActivityTimelineDrawing.draw(context: &context, size: size, bands: bands,
                                             active: active, pulse: pulse, showTip: active,
                                             completion: reduceMotion ? 1 : fade)
            }
        }
        .frame(height: lineHeight)
    }
}

struct ActivityTimeline: View {
    @ObservedObject var model: ActivityViewModel
    @Environment(\.settingsPageActive) private var pageActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let height: CGFloat
    private let statusWidth: CGFloat = 119
    private let lineHeight: CGFloat = 26
    /// 状态轨贴卡片左边，内容和请求表使用同一组左右边距。
    fileprivate static let sideInset = ActivityColumns.cardInset

    var body: some View {
        let lanes = model.lanes
        let animate = pageActive && !reduceMotion && !model.paused
        VStack(spacing: 4) {
            if lanes.isEmpty {
                axis
                AppInlineEmptyState(title: "这段时间内没有匹配的请求", symbol: "clock")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            ForEach(lanes) { lane in
                                ActivityTimelineLaneRow(
                                    lane: lane,
                                    accent: model.color(for: lane.request.id),
                                    isHighlighted: model.isRowHighlighted(lane.request),
                                    isRelated: model.isRequestRelated(lane.request),
                                    statusWidth: statusWidth, lineHeight: lineHeight,
                                    window: model.timeWindow, anchor: model.timelineAnchor,
                                    frozenAt: model.timelineFreeze, animate: animate,
                                    onToggle: { model.toggle(request: lane.request.id) })
                                .transition(animate ? .opacity : .identity)
                            }
                        } header: {
                            axis.padding(.bottom, 4).background(AppDesign.surface)
                        }
                    }
                    .animation(animate ? .easeInOut(duration: 0.22) : nil, value: lanes.map(\.id))
                }.frame(height: axisHeight + 4 + min(floor(height / lineHeight), CGFloat(lanes.count)) * lineHeight)
            }
            HStack(spacing: 12) {
                ForEach(ActivityBand.Kind.allCases, id: \.self) { kind in
                    HStack(spacing: 4) {
                        Capsule().fill(kind.color).frame(width: 10, height: 5)
                        Text(kind.rawValue)
                    }.help(kind == .neutral ? "已取消或没有 TTFT 数据的请求" : kind.rawValue)
                }
                Spacer()
                Text("\(lanes.count) 个请求").monospacedDigit()
            }
            .font(ActivityTypeScale.cell).foregroundStyle(.secondary)
            .padding(.top, 4).padding(.horizontal, Self.sideInset)
        }
    }

    // 常驻滚动条会占用可见宽度，刻度和时间条必须共用滚动区。
    private let axisHeight: CGFloat = 17
    private var axis: some View {
        HStack(spacing: 12) {
            TimelineLabels()
                .help("显示当前或最终供应商。自动切换后，悬停请求行可查看每次尝试的供应商和耗时。")
            GeometryReader { proxy in
                ForEach(0...4, id: \.self) { i in
                    Text(i == 0 && model.paused ? ActivityFormat.time(model.generatedAt) : model.timeWindow.tick(i))
                        .foregroundStyle(i == 0 ? ActivityTheme.brand : Color.secondary)
                        .monospacedDigit().frame(width: 60, alignment: i == 0 ? .trailing : i == 4 ? .leading : .center)
                        .position(x: proxy.size.width * CGFloat(4 - i) / 4 + (i == 0 ? -30 : i == 4 ? 30 : 0), y: 8)
                }
            }
            Text("状态  /  耗时").frame(width: statusWidth, alignment: .trailing)
        }
        .font(ActivityTypeScale.cell).foregroundStyle(.secondary).frame(height: axisHeight)
        .padding(.horizontal, Self.sideInset)
    }
}
