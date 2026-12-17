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
    var rolling: UsageStore.SecondTotals? = nil

    private let help = "读数为近 60 秒，每 2 秒刷新；曲线按已结束的自然分钟汇总。\n蓝色输入（含缓存）看左轴，绿色输出看右轴。流式输出先按事件估算，结束后校准；历史输出按生成时长分摊。"

    /// 图高固定：有无数据、坐标标签宽窄变化时，弹窗尺寸不跳。
    private let chartHeight: CGFloat = 100
    /// 读数值与纵轴标签的最小宽度：覆盖常见读数（≤ 99.9k），位数变化不推动邻近元素与绘图区。
    private let readingValueWidth: CGFloat = 66
    private let axisLabelWidth: CGFloat = 26

    /// 输入用钴蓝、输出用青绿，与活动页的状态色同一组；图例、读数、曲线、轴标签共用。
    private var inputColor: Color { ActivityTheme.cobalt }
    private var outputColor: Color { ActivityTheme.teal }

    var body: some View {
        let scale = ActivityRateScale(samples)
        let end = samples.last?.minute ?? 0
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                reading("输入", rolling?.input,
                        peak: scale.leftPeak, color: inputColor)
                Spacer(minLength: 0)
                reading("输出", rolling?.output,
                        peak: scale.rightPeak, color: outputColor)
            }
            .font(.callout).monospacedDigit().lineLimit(1)
            .overlay {
                Text("近 60 秒").font(.caption2).foregroundStyle(.secondary)
            }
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
                        .accessibilityValue(rate(left))
                    LineMark(x: .value("分钟", minute), y: .value("速率", right / scale.rightMax),
                             series: .value("方向", "输出"))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(outputColor)
                        .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                        .accessibilityLabel("\(1 - minute) 分钟前，输出")
                        .accessibilityValue(rate(right))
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
        .help(help)
    }

    /// 向下渐隐的面填充：顶部为曲线色的 `top` 透明度，底部完全透明。
    private func fade(_ color: Color, top: Double) -> LinearGradient {
        LinearGradient(colors: [color.opacity(top), color.opacity(0)], startPoint: .top, endPoint: .bottom)
    }

    /// 读数：语义色 10% 淡底的小胶囊，圆点 + 方向 + TPM。
    private func reading(_ label: String, _ value: Double?, peak: Double, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).foregroundStyle(.secondary)
            Text(value.map(rate) ?? "—").fontWeight(.semibold)
                .frame(minWidth: readingValueWidth, alignment: .trailing)
        }
        .padding(.horizontal, 8).padding(.vertical, 2)
        .background(color.opacity(0.10), in: Capsule())
        .accessibilityElement(children: .combine)
        .help("\(label)峰值 \(rate(peak))")
    }

    private func tick(_ value: Double) -> String { TPSFormat.compact(value) }

    private func rate(_ value: Double) -> String {
        TPSFormat.compact(value) + " TPM"
    }
}
