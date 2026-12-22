import SwiftUI
import Combine

/// 仅由展开的面板持有，直接使用推送的活动帧，独立于设置页的暂停和筛选。
@MainActor
final class TPSActivitySession {
    let model: ActivityViewModel
    private var subscription: AnyCancellable?

    init(source: CoreLiveMirror = .shared) {
        model = ActivityViewModel {
            var snapshot = source.activity
            let cutoff = snapshot.generatedAt.addingTimeInterval(-Double(ActivityWindow.minute.rawValue))
            snapshot.requests.removeAll { ($0.endedAt ?? .distantFuture) <= cutoff }
            // 面板只留一列，优先显示实际请求的路由 ID，避免同名路由混淆。
            for i in snapshot.requests.indices {
                let route = snapshot.requests[i].route
                if !route.isEmpty { snapshot.requests[i].routeName = route }
            }
            return snapshot
        }
        model.timeWindow = .minute
        model.refresh()
        subscription = NotificationCenter.default.publisher(for: CoreLive.mirrorDidChangeNotification, object: source)
            .sink { [weak model] _ in model?.refresh() }
    }

    func stop() { subscription = nil }
}

struct TPSLiveMetrics: View, Equatable {
    let estimate: CoreLiveThroughput.Estimate?
    let concurrency: Int?

    var body: some View {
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
