import SwiftUI
import Charts

enum ActivityMonitorMode { case tokens, traffic }

/// Token 使用自然分钟总量，传输使用字节每秒。双方共用 0...1 的绘图区。
struct ActivityRateScale {
    let leftPeak: Double
    let rightPeak: Double
    let leftMax: Double
    let rightMax: Double

    init(_ samples: [ActivityThroughput.Sample], mode: ActivityMonitorMode) {
        let tokens = mode == .tokens
        leftPeak = samples.map { tokens ? Double($0.input) : $0.uploadRate }.max() ?? 0
        rightPeak = samples.map { tokens ? $0.output : $0.downloadRate }.max() ?? 0
        leftMax = Self.ceiling(tokens ? leftPeak : max(leftPeak, rightPeak))
        rightMax = tokens ? Self.ceiling(rightPeak) : leftMax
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
    let mode: ActivityMonitorMode
    var rolling: UsageStore.SecondTotals? = nil

    private var tokens: Bool { mode == .tokens }
    private var help: String {
        tokens
            ? "读数统计最近 60 秒，每 2 秒刷新。曲线按已结束的自然分钟汇总。蓝色输入含缓存，看左轴。绿色输出看右轴，流式输出按事件估算并在结束后校准，历史输出按生成时长分摊。"
            : "每分钟的 HTTP 正文收发量除以 60。空白表示当时未采样，不含连接和加密开销。"
    }

    var body: some View {
        let scale = ActivityRateScale(samples, mode: mode)
        let points = tokens ? samples : samples.filter(\.hasTraffic)
        let last = samples.last.flatMap { tokens || $0.hasTraffic ? $0 : nil }
        let end = samples.last?.minute ?? 0
        let segments = segmentsByMinute(points)
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                reading(tokens ? "输入" : "上传", tokens ? rolling?.input : last?.uploadRate,
                        peak: scale.leftPeak, color: AppDesign.chartInput)
                Spacer(minLength: 0)
                reading(tokens ? "输出" : "下载", tokens ? rolling?.output : last?.downloadRate,
                        peak: scale.rightPeak, color: AppDesign.chartOutput)
            }
            .font(.callout).monospacedDigit().lineLimit(1)
            .overlay {
                if tokens { Text("近 60 秒").font(.caption2).foregroundStyle(.secondary) }
            }
            if points.isEmpty {
                Text(tokens ? "正在读取用量…" : "等待首个传输采样 · 每分钟更新")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).frame(height: 54)
            } else {
            Chart(points, id: \.minute) { sample in
                let minute = sample.minute - end
                let segment = segments[sample.minute] ?? 0
                let left = tokens ? Double(sample.input) : sample.uploadRate
                let right = tokens ? sample.output : sample.downloadRate
                if tokens {
                    AreaMark(x: .value("分钟", minute), y: .value("速率", right / scale.rightMax))
                        .foregroundStyle(AppDesign.chartOutput.opacity(0.09))
                        .accessibilityHidden(true)
                }
                LineMark(x: .value("分钟", minute), y: .value("速率", left / scale.leftMax),
                         series: .value("方向", "发送\(segment)"))
                    .foregroundStyle(AppDesign.chartInput)
                    .lineStyle(StrokeStyle(lineWidth: 1.6, lineJoin: .round))
                    .accessibilityLabel("\(1 - minute) 分钟前，\(tokens ? "输入" : "上传")")
                    .accessibilityValue(rate(left))
                LineMark(x: .value("分钟", minute), y: .value("速率", right / scale.rightMax),
                         series: .value("方向", "接收\(segment)"))
                    .foregroundStyle(AppDesign.chartOutput)
                    .lineStyle(StrokeStyle(lineWidth: 1.8, lineJoin: .round))
                    .accessibilityLabel("\(1 - minute) 分钟前，\(tokens ? "输出" : "下载")")
                    .accessibilityValue(rate(right))
                if !tokens, segments[sample.minute - 1] == nil, segments[sample.minute + 1] == nil {
                    PointMark(x: .value("分钟", minute), y: .value("速率", left / scale.leftMax))
                        .foregroundStyle(AppDesign.chartInput).symbolSize(16)
                    PointMark(x: .value("分钟", minute), y: .value("速率", right / scale.rightMax))
                        .foregroundStyle(AppDesign.chartOutput).symbolSize(16)
                }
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
                            .font(.caption2).foregroundStyle(tokens ? AppDesign.chartInput : Color.secondary) }
                    }
                }
                if tokens {
                    AxisMarks(position: .trailing, values: [0.0, 0.5, 1.0]) { value in
                        if let n = value.as(Double.self) {
                            AxisValueLabel { Text(tick(n * scale.rightMax))
                                .font(.caption2).foregroundStyle(AppDesign.chartOutput) }
                        }
                    }
                }
            }
            .frame(height: 100)
            }
        }
        .help(help)
    }

    private func segmentsByMinute(_ points: [ActivityThroughput.Sample]) -> [Int: Int] {
        var segments: [Int: Int] = [:]
        for point in points { segments[point.minute] = segments[point.minute - 1] ?? point.minute }
        return segments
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

    private func tick(_ value: Double) -> String {
        if value == 0 { return "0" }
        return tokens ? TPSFormat.compact(value) : rate(value).replacingOccurrences(of: "/s", with: "")
    }

    private func rate(_ value: Double) -> String {
        if tokens { return TPSFormat.compact(value) + " TPM" }
        if value >= 1_048_576 { return String(format: "%.2f MiB/s", value / 1_048_576) }
        if value >= 1024 { return String(format: "%.1f KiB/s", value / 1024) }
        return String(format: value > 0 && value < 1 ? "%.2f B/s" : "%.0f B/s", value)
    }
}
