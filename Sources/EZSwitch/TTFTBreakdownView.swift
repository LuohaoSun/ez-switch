import SwiftUI

enum TTFTBreakdownCopy {
    static func missing(available: Int) -> String {
        guard available > 0 else { return "暂无有效 TTFT 样本，无法计算建连+上传占比。" }
        return "已有 \(UsageFormat.exact(available)) 个有效 TTFT 样本。网络分段计时不完整，无法计算建连+上传占比。"
    }

    static func coverage(samples: Int, available: Int) -> String {
        guard available > 0 else { return missing(available: 0) }
        let percentage = Double(samples) / Double(available) * 100
        let rate = samples > 0 && percentage < 0.01 ? "<0.01%" : String(format: "%.2f%%", percentage)
        let counts = "完整计时样本 / 有效 TTFT 样本：\(UsageFormat.exact(samples)) / \(UsageFormat.exact(available))（覆盖率 \(rate)）"
        return counts + (samples == 0 ? "\n网络分段计时不完整，无法计算建连+上传占比。" : "\n占比仅根据完整计时样本计算。")
    }
}

/// 总览、分组与单次尝试共用一套阶段名称、顺序和占比。
///
/// 视觉：一条按阶段着色的分段圆角条（段间 2pt 间隙，宽度严格按耗时占比），
/// 下面是每个阶段的色块图例、耗时与占 TTFT 的百分比。
/// 色板取 `AppDesign` 令牌：`chartInput`（建连、上传）与 `chartOutput`（等待首响应、等待有效输出），
/// 准备与调度用中性色，前序等待用 `warning`。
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
                               help: "从路由开始到本次尝试开始，含前序尝试与自动切换。"))
        }
        parts.append(contentsOf: [
            Stage(title: "准备与调度", ms: timing.preparationMS, color: UsagePalette.slate,
                  help: "发出请求前除建连以外的时间，包括组装请求和等待连接可用。"),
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

    /// 占比分母：总耗时非正（理论上不会出现）时退化为 1，避免除零产生非有限宽度。
    private var total: Double {
        timing.totalMS.isFinite && timing.totalMS > 0 ? timing.totalMS : 1
    }

    var body: some View {
        let parts = stages
        VStack(alignment: .leading, spacing: 9) {
            heading
            segmentBar(parts)
            legend(parts)
        }
    }

    // MARK: - 标题行

    private var heading: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("TTFT 分段").font(.headline)
            Text((samples == nil ? "" : "平均 ") + PerformanceFormat.milliseconds(timing.totalMS))
                .font(.system(.callout, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
            if let samples, let available {
                Text("完整样本 \(UsageFormat.exact(samples)) / \(UsageFormat.exact(available))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help("分段均值和占比仅使用计时完整的样本。分母为本范围内全部有效 TTFT 样本。")
            }
            Spacer(minLength: 4)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("建连+上传")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(PerformanceFormat.networkShare(timing.networkShare))
                    .font(.system(.headline, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(AppDesign.brand)
            }
            .lineLimit(1)
            .help(Self.shareHelp)
        }
    }

    // MARK: - 分段条

    /// 耗时为 0 的阶段不占宽度（图例里仍列出）；其余阶段按耗时占比分配扣除间隙后的宽度。
    private func segmentBar(_ parts: [Stage]) -> some View {
        let visible = parts.filter { $0.ms > 0 }
        let total = self.total
        return GeometryReader { geometry in
            let gap: CGFloat = 2
            let usable = max(0, geometry.size.width - gap * CGFloat(max(visible.count - 1, 0)))
            HStack(spacing: gap) {
                ForEach(visible) { part in
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(part.color)
                        .frame(width: usable * CGFloat(part.ms / total))
                }
            }
        }
        .frame(height: 10)
        .background(
            RoundedRectangle(cornerRadius: 3, style: .continuous).fill(UsagePalette.track)
        )
        .accessibilityHidden(true)
    }

    // MARK: - 图例

    /// 自适应列：宽度够就排成一行，窄了自动折成两行；每格是色块 + 阶段名，下面是耗时与占比。
    private func legend(_ parts: [Stage]) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 92, maximum: 220), spacing: 12, alignment: .topLeading)],
            alignment: .leading,
            spacing: 8
        ) {
            ForEach(parts) { part in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(part.color)
                            .frame(width: 8, height: 8)
                        Text(part.title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        // 该阶段耗时为 0（例如复用连接时的建连）是明确的零值，用次要色，与有耗时的阶段区分。
                        Text(part.ms > 0 && part.ms < 1 ? "<1 ms" : PerformanceFormat.milliseconds(part.ms))
                            .font(.system(.callout, design: .rounded).weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(part.ms > 0 ? Color.primary : Color.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Text(shareText(part.ms))
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .help(part.help)
            }
        }
    }

    /// 阶段占 TTFT 的百分比：不足 1% 写「<1%」，其余取整。
    private func shareText(_ ms: Double) -> String {
        let fraction = ms / total
        guard fraction.isFinite, fraction > 0 else { return "0%" }
        if fraction < 0.01 { return "<1%" }
        return String(format: "%.0f%%", fraction * 100)
    }
}
