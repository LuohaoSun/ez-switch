import SwiftUI

/// 总览、分组与单次尝试共用一套阶段名称、顺序和占比。
struct TTFTBreakdownView: View {
    let timing: TTFTBreakdown
    var samples: Int? = nil
    var available: Int? = nil

    static let shareHelp = "建连与上传耗时之和 ÷ 同批样本的 TTFT 总和。首响应等待包含网络往返和上游处理，无法单独测出其中的网络耗时。"

    private struct Stage: Identifiable {
        var title: String
        var ms: Double
        var color: Color
        var help: String
        var id: String { title }
    }

    private var stages: [Stage] {
        var parts: [Stage] = []
        if timing.priorWaitMS > 0 {
            parts.append(Stage(title: "前序等待", ms: timing.priorWaitMS, color: AppDesign.warning,
                               help: "从路由开始到本次尝试开始，含前序尝试与自动回退。"))
        }
        parts.append(contentsOf: [
            Stage(title: "准备与调度", ms: timing.preparationMS, color: .secondary,
                  help: "发出请求前除建连以外的时间，包括组装请求、协议转换和等待连接可用。"),
            Stage(title: "建连", ms: timing.connectionMS, color: AppDesign.chartInput.opacity(0.55),
                  help: "DNS 解析和新建连接（含 TLS）的耗时。复用已有连接时为 0。"),
            Stage(title: "上传", ms: timing.uploadMS, color: AppDesign.chartInput,
                  help: "URLSession 开始发送请求到发送结束，包括请求头和请求体。"),
            Stage(title: "等首响应", ms: timing.responseWaitMS, color: AppDesign.chartOutput,
                  help: "发完请求到收到首字节，包括网络往返和上游处理。"),
            Stage(title: "等有效输出", ms: timing.firstOutputMS, color: AppDesign.chartOutput.opacity(0.55),
                  help: "收到首字节到首段有效正文、推理或工具参数。心跳和空事件不算输出。")
        ])
        return parts
    }

    var body: some View {
        let parts = stages
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("TTFT 分段").font(.headline)
                Text((samples == nil ? "" : "平均 ") + PerformanceFormat.milliseconds(timing.totalMS))
                    .font(.callout).monospacedDigit()
                if let samples, let available {
                    Text("完整样本 \(UsageFormat.exact(samples)) / \(UsageFormat.exact(available))")
                        .font(.caption).foregroundStyle(.secondary)
                        .help("分段均值和占比仅使用计时完整的样本。分母为本范围内全部有效 TTFT 样本。")
                }
                Spacer(minLength: 4)
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text("建连 + 上传").font(.callout).foregroundStyle(.secondary)
                    Text(PerformanceFormat.networkShare(timing.networkShare))
                        .font(.system(.headline, design: .rounded)).monospacedDigit()
                        .foregroundStyle(AppDesign.brand)
                }
                .help(Self.shareHelp)
            }
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    ForEach(parts) { part in
                        Rectangle().fill(part.color)
                            .frame(width: geometry.size.width * part.ms / timing.totalMS)
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 8)
            .accessibilityHidden(true)
            HStack(alignment: .top, spacing: 8) {
                ForEach(parts) { part in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Circle().fill(part.color).frame(width: 7, height: 7)
                            Text(part.title).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(part.ms > 0 && part.ms < 1 ? "<1 ms" : PerformanceFormat.milliseconds(part.ms))
                            .font(.system(.body, design: .rounded)).monospacedDigit()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .help(part.help)
                }
            }
        }
    }
}
