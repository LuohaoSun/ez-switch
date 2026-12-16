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
    case all = "全部", active = "进行中", failed = "失败", fallback = "回退", slow = "慢请求", stalled = "输出停顿"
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
        case .slow: return "从请求开始到首个有效输出已等待至少 5 秒，包含回退等待"
        case .stalled: return "已开始生成，连续 10 秒没有有效输出。心跳不计入输出。"
        case .failed: return "最终失败的请求，不含已取消和回退成功"
        case .fallback: return "发生过回退的请求，包含整条尝试链"
        default: return "按请求计数，同一请求的多次尝试只计一次"
        }
    }
}

struct ActivityBand: Equatable {
    enum Kind: String, CaseIterable {
        case network = "准备与上传", waiting = "等待首字", output = "生成", stalled = "停顿", failed = "失败", neutral = "其他"
        var color: Color {
            switch self {
            case .network: return .blue
            case .waiting: return .orange
            case .output: return AppDesign.chartOutput
            case .stalled: return .purple
            case .failed: return .red
            case .neutral: return .secondary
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

struct ActivityLane: Identifiable {
    let request: ActivityRowModel
    let bands: [ActivityBand]
    var id: UUID { request.id }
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

struct ActivityTimeline: View {
    @ObservedObject var model: ActivityViewModel
    let height: CGFloat
    private let labelWidth: CGFloat = 178
    private let statusWidth: CGFloat = 119
    private let lineHeight: CGFloat = 26

    var body: some View {
        let lanes = model.lanes
        VStack(spacing: 4) {
            HStack(spacing: 12) {
                Text("路由 / 模型").frame(width: labelWidth, alignment: .leading)
                GeometryReader { proxy in
                    ForEach(0...4, id: \.self) { i in
                        Text(i == 0 && model.paused ? ActivityFormat.time(model.generatedAt) : model.timeWindow.tick(i))
                            .monospacedDigit().frame(width: 60, alignment: i == 0 ? .trailing : i == 4 ? .leading : .center)
                            .position(x: proxy.size.width * CGFloat(4 - i) / 4 + (i == 0 ? -30 : i == 4 ? 30 : 0), y: 8)
                    }
                }
                Text("状态  /  耗时").frame(width: statusWidth, alignment: .trailing)
            }.font(ActivityTypeScale.cell).foregroundStyle(.secondary).frame(height: 17)
            if lanes.isEmpty {
                Text("这段时间内没有匹配的请求").font(ActivityTypeScale.label).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).frame(height: 60)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(lanes) { lane in laneView(lane) }
                    }
                }.frame(height: min(floor(height / lineHeight), CGFloat(lanes.count)) * lineHeight)
            }
            HStack(spacing: 12) {
                ForEach(ActivityBand.Kind.allCases, id: \.self) { kind in
                    HStack(spacing: 4) {
                        Capsule().fill(kind.color).frame(width: 10, height: 5)
                        Text(kind.rawValue)
                    }.help(kind == .neutral ? "已取消或没有首字计时的请求" : kind.rawValue)
                }
                Spacer()
                Text("\(lanes.count) 个请求").monospacedDigit()
            }.font(ActivityTypeScale.cell).foregroundStyle(.secondary).padding(.top, 4)
        }
    }

    private func laneView(_ lane: ActivityLane) -> some View {
        let row = lane.request
        return Button { model.toggle(request: row.id) } label: {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text(row.routeName).font(ActivityTypeScale.labelMedium).frame(maxWidth: 57, alignment: .leading)
                    Text(row.upstreamModel ?? "—").foregroundStyle(.secondary).truncationMode(.middle)
                }.frame(width: labelWidth, alignment: .leading)
                Canvas { context, size in
                    for i in 0...4 {
                        let x = CGFloat(i) * size.width / 4
                        context.fill(Path(CGRect(x: min(x, size.width - 1), y: 0, width: 1, height: size.height)), with: .color(.secondary.opacity(0.14)))
                    }
                    for band in lane.bands {
                        let x = min(band.start * size.width, size.width - 2)
                        let width = max(2, band.end * size.width - x)
                        let rect = CGRect(x: x, y: (size.height - 10) / 2, width: width, height: 10)
                        context.fill(Path(roundedRect: rect, cornerRadius: min(2, width / 2)), with: .color(band.kind.color.opacity(row.isActive ? 0.95 : 0.72)))
                    }
                }.frame(height: lineHeight)
                HStack(spacing: 4) {
                    Text(row.graphStatusText).foregroundStyle(row.tone.color)
                    Text(row.isStalled ? ActivityFormat.elapsed(ms: row.outputSilenceMS ?? 0) : row.durationText)
                        .monospacedDigit().foregroundStyle(.secondary).frame(width: 50, alignment: .trailing)
                }.frame(width: statusWidth, alignment: .trailing)
            }
            .lineLimit(1).font(ActivityTypeScale.cell)
            .background(model.isRowHighlighted(row) ? AppDesign.brand.opacity(0.1) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
            .opacity(model.isRequestRelated(row) ? 1 : 0.55)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("#\(row.shortID) · \(row.identityModelText)\n\(row.progressHelp ?? row.statusText) · 总耗时 \(row.durationText)\n\(row.attemptChainText ?? "点击高亮对应请求")")
    }
}
