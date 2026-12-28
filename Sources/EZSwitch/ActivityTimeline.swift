import SwiftUI

extension ActivityLimits {
    static let stallMS = 10_000
    static let slowMS = 5_000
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
    /// 筛选以「一行 = 一次上游尝试」为单位：命中与否只看这一行自己，不沿请求展开整组。
    func includes(_ row: ActivityRowModel) -> Bool {
        switch self {
        case .all: return true
        case .active: return row.isActive
        // 只命中失败行本身：最终失败的请求，或自动切换前失败并被保留的那次尝试。
        case .failed: return row.isFailureRow
        // 发生过自动切换的请求，其每次尝试行都保留，各自成行。
        case .fallback: return row.didFallback || row.attemptCount > 1
        case .stalled: return row.isStalled
        case .slow:
            let ttft = row.isAttemptRow ? row.performance?.ttftMS : row.performance?.effectiveTTFTMS
            let wait = ttft ?? row.firstOutputMS.map {
                Double(max(0, row.elapsedMS - (row.currentAttemptMS ?? row.elapsedMS)) + $0)
            }
            return (wait ?? (row.isActive ? Double(row.elapsedMS) : 0)) >= Double(ActivityLimits.slowMS)
        }
    }
    var help: String {
        switch self {
        case .slow: return "该行从开始到首个有效输出已等待至少 5 秒；进行中按已等待时长"
        case .stalled: return "已开始生成，连续 10 秒没有有效输出。心跳不计入输出。"
        case .failed: return "只显示失败的尝试，即使后续切换成功也会保留"
        case .fallback: return "显示发生自动切换的请求所包含的每次尝试"
        default: return "每次尝试单独计数"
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
        case .failed: add(.failed, 0, length)
        case .fallenBack: add(row.isFailureRow ? .failed : .neutral, 0, length)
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
        // 只描述本行这一次尝试，不再把同一请求的其它尝试拼接进来。
        var lines = ["#\(row.shortID) · \(row.routeName) · \(provider) · \(model)"]
        let state = row.progressHelp ?? row.statusText
        if row.attemptCount > 1 {
            lines.append("第 \(row.attemptIndex)/\(row.attemptCount) 次尝试 · \(state) · 本次耗时 \(row.durationText)")
            if row.requestElapsedMS > 0 {
                lines.append("请求总耗时 \(ActivityFormat.elapsed(ms: row.requestElapsedMS))")
            }
        } else {
            lines.append("\(state) · 耗时 \(row.durationText)")
        }
        if let error = row.failureLogLine { lines.append(error) }
        lines.append("TTFT \(row.ttftText) · TPS \(row.tpsExcludingTTFTText)")
        return lines.joined(separator: "\n")
    }
}

extension ActivityViewModel {
    /// 时间线按行绘制：每次上游尝试一条 lane，各有独立状态、耗时与时间条。
    /// 顺序保持原有导航：进行中的请求组在前（新 → 旧），已结束的按结束时间新 → 旧，
    /// 同一请求的尝试行相邻并按尝试序号新 → 旧；超出时间范围的行按各自结束时刻退出。
    var lanes: [ActivityLane] {
        let span = Double(timeWindow.rawValue)
        let matching = visibleRows.filter { row in
            guard let end = row.endedAt else { return true }
            return generatedAt.timeIntervalSince(end) < span
        }
        let grouped = Dictionary(grouping: matching, by: \.groupID)
        let requestsByID = Dictionary(requestRows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // 请求组先按 requestRows 的既有顺序（开始时间新 → 旧）登记，再补上快照外的手工行。
        var order: [UUID] = []
        var seen = Set<UUID>()
        for request in requestRows where grouped[request.id] != nil {
            if seen.insert(request.id).inserted { order.append(request.id) }
        }
        for row in matching where seen.insert(row.groupID).inserted { order.append(row.groupID) }
        func isActive(_ id: UUID) -> Bool {
            requestsByID[id]?.isActive ?? (grouped[id]?.contains(where: \.isActive) ?? false)
        }
        func endedAt(_ id: UUID) -> Date {
            if let end = requestsByID[id]?.endedAt { return end }
            return grouped[id]?.compactMap(\.endedAt).max() ?? grouped[id]?.first?.startedAt ?? .distantPast
        }
        let active = order.filter(isActive)
        let finished = order.enumerated().filter { !isActive($0.element) }.sorted { a, b in
            let lhs = endedAt(a.element), rhs = endedAt(b.element)
            return lhs != rhs ? lhs > rhs : a.offset < b.offset
        }.map(\.element)
        return (active + finished).flatMap { id in
            (grouped[id] ?? []).map { row in
                ActivityLane(request: row, bands: ActivityBand.make(row, now: generatedAt, window: timeWindow))
            }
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
    let compact: Bool
    let onToggle: () -> Void

    @StateObject private var hover = HoverState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let row = lane.request
        Button(action: onToggle) {
            HStack(spacing: compact ? 8 : 12) {
                if compact {
                    Text(row.routeName).font(.caption.weight(.medium)).truncationMode(.middle)
                        .frame(width: ActivityTimeline.routeWidth, alignment: .leading)
                } else { TimelineLabels(lane: lane) }
                track(row)
                if compact {
                    Text(row.durationText).monospacedDigit().foregroundStyle(row.isStalled ? ActivityTheme.stalled : Color.secondary)
                        .frame(width: statusWidth, alignment: .trailing)
                } else {
                    HStack(spacing: 4) {
                        Text(row.graphStatusText).foregroundStyle(row.statusForeground)
                        Text(row.isStalled ? ActivityFormat.elapsed(ms: row.outputSilenceMS ?? 0) : row.durationText)
                            .monospacedDigit().foregroundStyle(.secondary).frame(width: 50, alignment: .trailing)
                    }.frame(width: statusWidth, alignment: .trailing)
                }
            }
            .lineLimit(1).font(ActivityTypeScale.cell)
            .padding(.horizontal, compact ? 0 : ActivityTimeline.sideInset)
            .background(background, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            // 左缘状态轨与请求表同一规则：高亮 `brand`、异常取状态语义色、进行中取该请求的识别色。
            .overlay(alignment: .leading) {
                if !compact, let rail = railColor(row) {
                    Capsule().fill(rail).frame(width: 2, height: lineHeight - 10)
                }
            }
            .opacity(isRelated ? 1 : 0.55)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { hover.isHovered = hovering }
        }
        .help(lane.help + (compact ? "\n点击打开活动页" : "\n点击高亮对应请求"))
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

    /// 快照变化时才更新图层。动画在合成器中结束，不需要每行订阅帧时钟。
    private func track(_ row: ActivityRowModel) -> some View {
        ActivityTimelineTrack(bands: lane.bands, active: row.isActive, window: window,
                              anchor: anchor, frozenAt: frozenAt, animate: animate && !reduceMotion,
                              reduceMotion: reduceMotion)
            .frame(maxWidth: .infinity).frame(height: lineHeight)
            .allowsHitTesting(false)
    }
}

struct ActivityTimeline: View {
    @ObservedObject var model: ActivityViewModel
    @Environment(\.settingsPageActive) private var pageActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let height: CGFloat
    var openActivity: (() -> Void)? = nil
    private var compact: Bool { openActivity != nil }
    fileprivate static let routeWidth: CGFloat = 71
    private var statusWidth: CGFloat { compact ? 54 : 119 }
    static let lineHeight: CGFloat = 26
    private var lineHeight: CGFloat { Self.lineHeight }
    /// 状态轨贴卡片左边，内容和请求表使用同一组左右边距。
    fileprivate static let sideInset = ActivityColumns.cardInset

    var body: some View {
        let lanes = model.lanes
        let animate = (compact || pageActive) && !reduceMotion && !model.paused
        VStack(spacing: 4) {
            if lanes.isEmpty {
                axis
                if compact {
                    Label("近 60 秒暂无请求", systemImage: "clock").font(.caption)
                        .foregroundStyle(.secondary).frame(height: height)
                } else { AppInlineEmptyState(title: "这段时间内没有匹配的请求", symbol: "clock") }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            ForEach(lanes) { lane in
                                ActivityTimelineLaneRow(
                                    lane: lane,
                                    // 颜色、高亮与切换都按请求级 ID（尝试行的 groupID）归属，同一请求的各次尝试同色并可互相定位。
                                    accent: model.color(for: lane.request.groupID),
                                    isHighlighted: model.isRowHighlighted(lane.request),
                                    isRelated: model.isRequestRelated(lane.request),
                                    statusWidth: statusWidth, lineHeight: lineHeight,
                                    window: model.timeWindow, anchor: model.timelineAnchor,
                                    frozenAt: model.timelineFreeze, animate: animate,
                                    compact: compact, onToggle: {
                                        if let openActivity { openActivity() } else { model.toggle(request: lane.request.groupID) }
                                    })
                                .transition(animate ? .opacity : .identity)
                            }
                        } header: {
                            axis.padding(.bottom, 4).background(AppDesign.surface)
                        }
                    }
                }.frame(height: axisHeight + 4 + (compact ? height : min(floor(height / lineHeight), CGFloat(lanes.count)) * lineHeight))
            }
            HStack(spacing: compact ? 6 : 12) {
                ForEach(ActivityBand.Kind.allCases, id: \.self) { kind in
                    HStack(spacing: 4) {
                        Capsule().fill(kind.color).frame(width: 10, height: 5)
                        Text(compact && kind == .network ? "准备" : compact && kind == .waiting ? "等待" : kind.rawValue)
                    }.help(kind == .neutral ? "已取消或没有 TTFT 数据的请求" : kind.rawValue)
                    if compact && kind != .neutral { Spacer(minLength: 0) }
                }
                if !compact {
                    Spacer()
                    Text("\(lanes.count) 行").monospacedDigit()
                }
            }
            .font(compact ? .caption : ActivityTypeScale.cell).foregroundStyle(.secondary)
            .padding(.top, 4).padding(.horizontal, compact ? 0 : Self.sideInset)
        }
    }

    // 常驻滚动条会占用可见宽度，刻度和时间条必须共用滚动区。
    private let axisHeight: CGFloat = 17
    private var axis: some View {
        HStack(spacing: compact ? 8 : 12) {
            if compact { Text("路由 ID").frame(width: Self.routeWidth, alignment: .leading) }
            else {
                TimelineLabels()
                    .help("每行是一次上游尝试，显示该次尝试的供应商与模型；同一请求的多次尝试相邻排列。")
            }
            GeometryReader { proxy in
                ForEach(compact ? [0, 2, 4] : [0, 1, 2, 3, 4], id: \.self) { i in
                    Text(i == 0 && model.paused ? ActivityFormat.time(model.generatedAt) : model.timeWindow.tick(i))
                        .foregroundStyle(i == 0 ? ActivityTheme.brand : Color.secondary)
                        .monospacedDigit().frame(width: 60, alignment: i == 0 ? .trailing : i == 4 ? .leading : .center)
                        .position(x: proxy.size.width * CGFloat(4 - i) / 4 + (i == 0 ? -30 : i == 4 ? 30 : 0), y: 8)
                }
            }
            Text(compact ? "耗时" : "状态  /  耗时").frame(width: statusWidth, alignment: .trailing)
        }
        .font(ActivityTypeScale.cell).foregroundStyle(.secondary).frame(height: axisHeight)
        .padding(.horizontal, compact ? 0 : Self.sideInset)
    }
}
