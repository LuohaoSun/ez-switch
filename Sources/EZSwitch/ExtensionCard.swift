import SwiftUI
import AppKit

/// 扩展页统一卡片：标题折叠按钮与启用开关分开，避免点击开关触发折叠。
///
/// 图标底座随启用状态变化：启用为钴蓝，停用为中性灰。
struct ExtensionCard<Content: View>: View {
    let title: String
    let systemImage: String
    let summary: String
    @Binding var isEnabled: Bool
    private let content: Content

    @StateObject private var state = ExtensionCardState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(title: String, systemImage: String, summary: String,
         isEnabled: Binding<Bool>, @ViewBuilder content: () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.summary = summary
        self._isEnabled = isEnabled
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if state.expanded {
                PaneDivider()
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, AppDesign.Space.card)
                    .padding(.vertical, AppDesign.Space.section)
            }
        }
        .ezsCardSurface(cornerRadius: AppDesign.Radius.card)
        .tint(PanePalette.cobalt)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Button(action: toggleExpanded) {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(state.expanded ? 90 : 0))
                        .frame(width: 10)
                        .accessibilityHidden(true)
                    PaneSymbolTile(
                        systemName: systemImage,
                        tint: isEnabled ? PanePalette.cobalt : Color.secondary,
                        size: 34
                    )
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(.headline)
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(state.expanded ? nil : 1).help(summary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(state.expanded ? "收起" : "展开")
            .accessibilityLabel(title)
            .accessibilityValue(state.expanded ? "已展开" : "已收起")

            // 仅由用户手动启用时展开，以便查看设置或写入错误。初始同步不改变折叠状态。
            Toggle("", isOn: Binding(get: { isEnabled }, set: { enabled in
                withAnimation(expandAnimation) { state.expanded = enabled }
                isEnabled = enabled
            }))
                .toggleStyle(.switch)
                .labelsHidden()
                .help(isEnabled ? "停用" : "启用")
                .accessibilityLabel("启用\(title)")
        }
        .padding(.horizontal, AppDesign.Space.card)
        .padding(.vertical, 14)
        .animation(expandAnimation, value: state.expanded)
    }

    private var expandAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.2)
    }

    private func toggleExpanded() {
        withAnimation(expandAnimation) { state.expanded.toggle() }
    }
}

final class ExtensionCardState: ObservableObject {
    @Published var expanded = false
}
