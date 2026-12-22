import SwiftUI

/// 仅保留最近一分钟的前端快照，不从用量记录推算过去的并发状态。
struct TPSConcurrencyTrend: Equatable {
    struct Point: Equatable {
        let second: Int
        let generating: Int
        let waiting: Int
        let stalled: Int
        var total: Int { generating + waiting + stalled }
    }

    private var source: UUID?
    private(set) var end = 0
    private(set) var points: [Point] = []
    var peak: Int? { points.map(\.total).max() }

    mutating func record(second: Int, coreID: UUID, concurrent: Int, estimate: CoreLiveThroughput.Estimate?) {
        if source != coreID || second < end { points.removeAll(keepingCapacity: true) }
        source = coreID
        end = second
        points.removeAll { $0.second <= second - 60 || $0.second == second }
        guard let e = estimate, e.generating >= 0, e.waiting >= 0, e.stalled >= 0,
              concurrent >= e.generating, concurrent - e.generating >= e.waiting,
              concurrent - e.generating - e.waiting == e.stalled else { return }
        points.append(Point(second: second, generating: e.generating, waiting: e.waiting, stalled: e.stalled))
    }
}

struct ActivityThroughputChart: View, Equatable {
    let trend: TPSConcurrencyTrend
    let estimate: CoreLiveThroughput.Estimate?
    let concurrency: Int?

    var body: some View {
        VStack(spacing: 10) {
            liveEstimate
            Divider()
            HStack {
                Text("近 60 秒并发").fontWeight(.medium)
                Spacer()
                Text("峰值 \(TPSFormat.count(trend.peak))").monospacedDigit().foregroundStyle(.secondary)
            }.font(.caption)
            plot
        }
    }

    private var plot: some View {
        let peak = trend.peak ?? 0
        let scale = max(2, peak + peak % 2)
        return VStack(spacing: 4) {
            HStack(spacing: 6) {
                VStack(alignment: .trailing, spacing: 0) {
                    Text(String(scale))
                    Spacer()
                    Text(String(scale / 2))
                    Spacer()
                    Text("0")
                }.frame(minWidth: 16, alignment: .trailing)
                Canvas { context, size in
                    let step = size.width / 60
                    let unit = size.height / CGFloat(scale)
                    for i in 0...2 {
                        let grid = CGRect(x: 0, y: CGFloat(i) * (size.height - 0.5) / 2, width: size.width, height: 0.5)
                        context.fill(Path(grid), with: .color(ActivityTheme.hairline))
                    }
                    for point in trend.points {
                        let x = CGFloat(59 - (trend.end - point.second)) * step + 0.5
                        let width = max(1, step - 1)
                        if point.total == 0 {
                            let tick = CGRect(x: x, y: size.height - 2, width: width, height: 2)
                            context.fill(Path(roundedRect: tick, cornerRadius: 1), with: .color(.secondary.opacity(0.35)))
                            continue
                        }
                        let height = CGFloat(point.total) * unit
                        let bar = CGRect(x: x, y: size.height - height, width: width, height: height)
                        var column = context
                        column.clip(to: Path(roundedRect: bar, cornerRadius: min(1.5, width / 2)))
                        var bottom = size.height
                        for (count, color) in [(point.generating, ActivityTheme.success),
                                               (point.waiting, ActivityTheme.warning),
                                               (point.stalled, ActivityTheme.stalled)] where count > 0 {
                            let h = CGFloat(count) * unit
                            bottom -= h
                            column.fill(Path(CGRect(x: x, y: bottom, width: width, height: h)),
                                        with: .color(color), style: FillStyle(antialiased: false))
                        }
                    }
                }
                .padding(.vertical, 5)
            }.frame(height: 92)
            HStack {
                Text("60 秒前")
                Spacer()
                Text("30 秒前")
                Spacer()
                Text("现在")
            }.padding(.leading, 22)
        }
        .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("近 60 秒并发，峰值 \(TPSFormat.count(trend.peak))，共 \(trend.points.count) 个采样点")
        .help("每秒一柱，柱高为并发请求数。绿色为生成中，琥珀色为等待首字，紫色为输出停顿。灰点表示空闲，缺少记录时留空。")
    }

    private var liveEstimate: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                metric("并发请求",
                       TPSFormat.count(concurrency),
                       tint: (concurrency ?? 0) > 0 ? AppDesign.brand : .secondary,
                       help: "当前正在处理的请求数，含等待首字和输出停顿。同一请求自动切换时只计一次。")
                metric("预估 TPS",
                       TPSFormat.approximateTPS(estimate?.outputTPS),
                       tint: estimate?.outputTPS == nil ? .secondary : ActivityTheme.success,
                       help: "只合计生成中的请求。按供应商和模型取近 24 小时最多 100 个有效样本，按生成时长和时间衰减取加权中位数（半衰期 15 分钟）。\n任一生成中的模型缺少样本时显示 —。预估值不计入用量。")
            }
            HStack(spacing: 0) {
                breakdown("生成中", estimate?.generating, color: ActivityTheme.success,
                          help: "已产生有效输出且未停顿的并发请求。")
                breakdown("等待首字", estimate?.waiting, color: ActivityTheme.warning,
                          help: "尚未产生有效输出的并发请求。")
                breakdown("输出停顿", estimate?.stalled, color: ActivityTheme.stalled,
                          help: "已开始生成，但连续至少 10 秒没有有效输出的请求。")
            }
            if let estimate, estimate.unrated > 0 {
                Text("\(estimate.unrated) 个生成中请求暂无历史样本")
                    .font(.caption2)
                    .foregroundStyle(ActivityTheme.warning)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
    }

    private func metric(_ title: String, _ value: String, tint: Color, help: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 20, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.62)
                .frame(height: 25, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(help)
        .accessibilityElement(children: .combine)
    }

    private func breakdown(_ label: String, _ value: Int?, color: Color, help: String) -> some View {
        let count = TPSFormat.count(value)
        let active = (value ?? 0) > 0
        return HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 5, height: 5)
            Text(label).foregroundStyle(.secondary)
            Text(count)
                .fontWeight(.semibold)
                .monospacedDigit()
                .foregroundStyle(active ? color : .secondary)
        }
        .font(.caption2)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(help)
        .accessibilityElement(children: .combine)
    }
}
