import SwiftUI
import AppKit

/// 扩展页统一卡片：标题折叠按钮与启用开关分开，避免点击开关触发折叠。
///
/// 图标底座随启用状态变化：启用为钴蓝，停用为中性灰；标题旁的圆点与文字再给出明确的“已启用 / 未启用”。
struct ExtensionCard<Content: View>: View {
    let title: String
    let systemImage: String
    let summary: String
    @Binding var isEnabled: Bool
    private let content: Content

    @StateObject private var state: ExtensionCardState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(title: String, systemImage: String, summary: String,
         isEnabled: Binding<Bool>, @ViewBuilder content: () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.summary = summary
        self._isEnabled = isEnabled
        self.content = content()
        self._state = StateObject(wrappedValue: ExtensionCardState(expanded: isEnabled.wrappedValue))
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
        .onChange(of: isEnabled) { enabled in
            withAnimation(expandAnimation) { state.expanded = enabled }
        }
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
                        HStack(alignment: .center, spacing: 8) {
                            Text(title).font(.headline)
                            ExtensionStateLabel(isEnabled: isEnabled)
                        }
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(state.expanded ? "收起" : "展开")
            .accessibilityLabel(title)
            .accessibilityValue(state.expanded ? "已展开" : "已收起")

            Toggle("", isOn: enableBinding)
                .toggleStyle(.switch)
                .labelsHidden()
                .help(isEnabled ? "停用" : "启用")
                .accessibilityLabel("启用\(title)")
        }
        .padding(.horizontal, AppDesign.Space.card)
        .padding(.vertical, 14)
        .animation(expandAnimation, value: state.expanded)
    }

    /// 启用时先展开，即使写入被拒也能看到错误与设置；停用仍按正常路径收起。
    private var enableBinding: Binding<Bool> {
        Binding(
            get: { isEnabled },
            set: { newValue in
                if newValue { withAnimation(expandAnimation) { state.expanded = true } }
                isEnabled = newValue
            }
        )
    }

    private var expandAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.2)
    }

    private func toggleExpanded() {
        withAnimation(expandAnimation) { state.expanded.toggle() }
    }
}

/// 标题旁的启用状态：6pt 语义色圆点 + 弱化文字。
private struct ExtensionStateLabel: View {
    let isEnabled: Bool

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(isEnabled ? AppDesign.success : Color.secondary.opacity(0.45))
                .frame(width: 6, height: 6)
            Text(isEnabled ? "已启用" : "未启用")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

final class ExtensionCardState: ObservableObject {
    @Published var expanded: Bool
    init(expanded: Bool) { self.expanded = expanded }
}
