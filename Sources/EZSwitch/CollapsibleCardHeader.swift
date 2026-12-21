import SwiftUI

/// 箭头保留原生按钮与键盘操作。标题可点按或拖动，尾部操作区独立命中。
struct CollapsibleCardHeader<Title: View, Accessory: View>: View {
    let dragID: CardDragSource
    var dragEnabled = true
    let isExpanded: Bool
    let toggle: () -> Void
    let accessibilityLabel: String
    let help: String
    @ViewBuilder let title: () -> Title
    @ViewBuilder let accessory: () -> Accessory
    /// 与展开体高度同一节奏地转动箭头；“减少运动”时直接切换。
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 9) {
            HStack(spacing: 0) {
                Button(action: toggle) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 10, alignment: .center)
                        .padding(.trailing, 9)
                        .frame(minHeight: CollapsibleMetrics.headerMinHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityValue(isExpanded ? "已展开" : "已收起")
                title()
                    .frame(maxWidth: .infinity, minHeight: CollapsibleMetrics.headerMinHeight, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggle)
                    .modifier(CardTitleDrag(source: dragID, enabled: dragEnabled))
                    .accessibilityHidden(true)
            }
            .help(help)
            // 箭头与展开体共用同一时长/曲线，收起与展开时两处过渡一致。
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isExpanded)

            // 尾部控件取自身理想宽度：原生 Menu 在新系统上横向可无限伸展，不固定会和标题按钮平分
            // 剩余宽度，标题被无谓截断、“自动切换”被挤成两行。
            accessory()
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

private struct CardTitleDrag: ViewModifier {
    let source: CardDragSource
    let enabled: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if enabled { content.onDrag { source.itemProvider() } }
        else { content }
    }
}
