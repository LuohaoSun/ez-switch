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

    private let help = "读数统计最近 60 秒，每 2 秒刷新。曲线按已结束的自然分钟汇总。蓝色输入含缓存，看左轴。绿色输出看右轴，流式输出按事件估算并在结束后校准，历史输出按生成时长分摊。"

    var body: some View {
        let scale = ActivityRateScale(samples)
        let end = samples.last?.minute ?? 0
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                reading("输入", rolling?.input,
                        peak: scale.leftPeak, color: AppDesign.chartInput)
                Spacer(minLength: 0)
                reading("输出", rolling?.output,
                        peak: scale.rightPeak, color: AppDesign.chartOutput)
            }
            .font(.callout).monospacedDigit().lineLimit(1)
            .overlay {
                Text("近 60 秒").font(.caption2).foregroundStyle(.secondary)
            }
            if samples.isEmpty {
                Text("正在读取用量…")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).frame(height: 54)
            } else {
                Chart(samples, id: \.minute) { sample in
                    let minute = sample.minute - end
                    let left = Double(sample.input)
                    let right = sample.output
                    AreaMark(x: .value("分钟", minute), y: .value("速率", right / scale.rightMax))
                        .foregroundStyle(AppDesign.chartOutput.opacity(0.09))
                        .accessibilityHidden(true)
                    LineMark(x: .value("分钟", minute), y: .value("速率", left / scale.leftMax),
                             series: .value("方向", "输入"))
                        .foregroundStyle(AppDesign.chartInput)
                        .lineStyle(StrokeStyle(lineWidth: 1.6, lineJoin: .round))
                        .accessibilityLabel("\(1 - minute) 分钟前，输入")
                        .accessibilityValue(rate(left))
                    LineMark(x: .value("分钟", minute), y: .value("速率", right / scale.rightMax),
                             series: .value("方向", "输出"))
                        .foregroundStyle(AppDesign.chartOutput)
                        .lineStyle(StrokeStyle(lineWidth: 1.8, lineJoin: .round))
                        .accessibilityLabel("\(1 - minute) 分钟前，输出")
                        .accessibilityValue(rate(right))
                }
                .chartXScale(domain: -59...0)
                .chartYScale(domain: 0.0...1.0)
                .chartXAxis {
                    AxisMarks(values: [-59, -44, -29, -14, 0]) { value in
                        AxisGridLine()
                        if let n = value.as(Int.self) {
                            AxisValueLabel(anchor: n == 0 ? .topTrailing : (n == -59 ? .topLeading : .top)) {
                                Text("−\(1 - n)m").font(.caption2)
                            }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: [0.0, 0.5, 1.0]) { value in
                        AxisGridLine()
                        if let n = value.as(Double.self) {
                            AxisValueLabel { Text(tick(n * scale.leftMax))
                                .font(.caption2).foregroundStyle(AppDesign.chartInput) }
                        }
                    }
                    AxisMarks(position: .trailing, values: [0.0, 0.5, 1.0]) { value in
                        if let n = value.as(Double.self) {
                            AxisValueLabel { Text(tick(n * scale.rightMax))
                                .font(.caption2).foregroundStyle(AppDesign.chartOutput) }
                        }
                    }
                }
                .frame(height: 100)
            }
        }
        .help(help)
    }

    private func reading(_ label: String, _ value: Double?, peak: Double, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).foregroundStyle(.secondary)
            Text(value.map(rate) ?? "—").fontWeight(.semibold)
        }
        .accessibilityElement(children: .combine)
        .help("\(label)峰值 \(rate(peak))")
    }

    private func tick(_ value: Double) -> String { TPSFormat.compact(value) }

    private func rate(_ value: Double) -> String {
        TPSFormat.compact(value) + " TPM"
    }
}
