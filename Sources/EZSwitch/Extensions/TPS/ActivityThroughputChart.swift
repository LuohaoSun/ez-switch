import SwiftUI
import Charts

/// 输入和输出共用绘图区，按各自的分钟峰值独立缩放。
struct ActivityRateScale {
    let leftPeak: Double
    let rightPeak: Double
    let leftMax: Double
    let rightMax: Double

    init(_ samples: [ActivityThroughput.Sample]) {
        leftPeak = samples.map { Double($0.input) }.max() ?? 0
        rightPeak = samples.map(\.output).max() ?? 0
        leftMax = Self.ceiling(leftPeak)
        rightMax = Self.ceiling(rightPeak)
    }

    private static func ceiling(_ peak: Double) -> Double {
        guard peak > 0 else { return 1 }
        // 按两位有效数字向上取整，避免峰值刚跨量级时曲线只占半幅。
        let step = pow(10.0, floor(log10(peak)) - 1)
        return ceil(peak / step * 1.05) * step
    }
}

struct ActivityThroughputChart: View, Equatable {
    let samples: [ActivityThroughput.Sample]
    var estimate: CoreLiveThroughput.Estimate? = nil
    /// nil = 尚未连接核心，显示缺失的 —；0 才是已连接时的空闲。
    var concurrency: Int? = nil
    var usesFallbackEstimate = false

    /// 图高固定：有无数据、坐标标签宽窄变化时，弹窗尺寸不跳。
    private let chartHeight: CGFloat = 100
    private let axisLabelWidth: CGFloat = 26

    /// 输入与输出分别使用全局图表数据色；图例、读数、曲线、轴标签共用。
    private var inputColor: Color { AppDesign.chartInput }
    private var outputColor: Color { AppDesign.chartOutput }

    var body: some View {
        let scale = ActivityRateScale(samples)
        let end = samples.last?.minute ?? 0
        VStack(spacing: 10) {
            liveEstimate
            Rectangle()
                .fill(ActivityTheme.hairline)
                .frame(height: 0.5)
                .accessibilityHidden(true)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("近 1 小时 · 每分钟 Token").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                legend("输入", color: inputColor)
                legend("输出", color: outputColor)
            }
            .lineLimit(1)
            .help("历史每分钟 Token：按已结束自然分钟汇总，输入看蓝色左轴，输出看绿色右轴；事件先估后校准，缺上报时仍为估算。")
            if samples.isEmpty {
                Text("正在读取用量…")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).frame(height: chartHeight)
            } else {
                Chart(samples, id: \.minute) { sample in
                    let minute = sample.minute - end
                    let left = Double(sample.input)
                    let right = sample.output
                    // 两条曲线下各铺一层向下渐隐的淡色面；`unstacked` 让两层互相独立，不叠加。
                    AreaMark(x: .value("分钟", minute), y: .value("速率", left / scale.leftMax),
                             series: .value("方向", "输入面"), stacking: .unstacked)
                        .interpolationMethod(.monotone)
                        .foregroundStyle(fade(inputColor, top: 0.14))
                        .accessibilityHidden(true)
                    AreaMark(x: .value("分钟", minute), y: .value("速率", right / scale.rightMax),
                             series: .value("方向", "输出面"), stacking: .unstacked)
                        .interpolationMethod(.monotone)
                        .foregroundStyle(fade(outputColor, top: 0.20))
                        .accessibilityHidden(true)
                    LineMark(x: .value("分钟", minute), y: .value("速率", left / scale.leftMax),
                             series: .value("方向", "输入"))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(inputColor)
                        .lineStyle(StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                        .accessibilityLabel("\(1 - minute) 分钟前，输入")
                        .accessibilityValue(minuteTokens(left))
                    LineMark(x: .value("分钟", minute), y: .value("速率", right / scale.rightMax),
                             series: .value("方向", "输出"))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(outputColor)
                        .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                        .accessibilityLabel("\(1 - minute) 分钟前，输出")
                        .accessibilityValue(minuteTokens(right))
                }
                .chartXScale(domain: -59...0)
                .chartYScale(domain: 0.0...1.0)
                // 绘图区下沉成一块浅色底，网格线只留细虚线，轴标签在底外。
                .chartPlotStyle { plot in
                    plot.background(ActivityTheme.well,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .chartXAxis {
                    AxisMarks(values: [-59, -44, -29, -14, 0]) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                            .foregroundStyle(ActivityTheme.hairline)
                        if let n = value.as(Int.self) {
                            AxisValueLabel(anchor: n == 0 ? .topTrailing : (n == -59 ? .topLeading : .top)) {
                                Text("−\(1 - n)m").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: [0.0, 0.5, 1.0]) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                            .foregroundStyle(ActivityTheme.hairline)
                        if let n = value.as(Double.self) {
                            AxisValueLabel { Text(tick(n * scale.leftMax))
                                .font(.caption2).monospacedDigit().foregroundStyle(inputColor)
                                .frame(minWidth: axisLabelWidth, alignment: .trailing) }
                        }
                    }
                    AxisMarks(position: .trailing, values: [0.0, 0.5, 1.0]) { value in
                        if let n = value.as(Double.self) {
                            AxisValueLabel { Text(tick(n * scale.rightMax))
                                .font(.caption2).monospacedDigit().foregroundStyle(outputColor)
                                .frame(minWidth: axisLabelWidth, alignment: .leading) }
                        }
                    }
                }
                .frame(height: chartHeight)
            }
        }
    }

    /// 当前并发请求与预估 TPS、历史每分钟 Token 用量分开展示。
    private var liveEstimate: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                metric("并发请求",
                       TPSFormat.count(concurrency),
                       tint: (concurrency ?? 0) > 0 ? AppDesign.brand : .secondary,
                       help: "当前正在处理的请求数，含等待首字和输出停顿。同一请求自动切换时只计一次。")
                metric("预估 TPS",
                       TPSFormat.approximateTPS(estimate?.outputTPS),
                       tint: estimate?.outputTPS == nil ? .secondary : outputColor,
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
            if estimate != nil {
                Text(usesFallbackEstimate ? "基于近期活动估算" : "基于近 24 小时的生成速度估算")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
    }

    private func legend(_ label: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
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
                .fill(active ? color : Color.secondary.opacity(0.35))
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

    /// 向下渐隐的面填充：顶部为曲线色的 `top` 透明度，底部完全透明。
    private func fade(_ color: Color, top: Double) -> LinearGradient {
        LinearGradient(colors: [color.opacity(top), color.opacity(0)], startPoint: .top, endPoint: .bottom)
    }

    private func tick(_ value: Double) -> String { TPSFormat.compact(value) }

    private func minuteTokens(_ value: Double) -> String {
        TPSFormat.tokens(value) + "/分钟"
    }
}
