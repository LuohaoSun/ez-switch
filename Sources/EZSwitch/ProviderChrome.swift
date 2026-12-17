import SwiftUI

// 供应商 / 路由页面共用的小部件：品牌图标基座、悬停填充、sheet 标题区。
// 颜色、圆角、间距全部取自 `AppDesign`；不使用 `@State`（见 ProviderPresetPicker 的说明），
// 悬停态由各区域自己持有的 `ObservableObject` 提供，避免一处悬停让整页重算。

// MARK: - 品牌图标

/// 供应商品牌图标：命中 catalog 品牌用离线图标，否则退回中性 `server.rack`。
/// 基座是单层中性内嵌底 + 淡描边，不使用彩色基座；`size` 是基座边长。
struct ProviderBrandTile: View {
    /// `ProviderBrandResolver` 解析出的品牌 key；nil 表示无法可靠识别。
    let brandKey: String?
    let label: String
    var size: CGFloat = 28

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: size >= 36 ? AppDesign.Radius.inset : AppDesign.Radius.row + 2,
                         style: .continuous)
    }

    var body: some View {
        ProviderGlyph(brandKey: brandKey, label: label, size: size * 0.6)
            .frame(width: size, height: size)
            .background(AppDesign.inset, in: shape)
            .overlay(shape.strokeBorder(AppDesign.cardBorder, lineWidth: 0.5))
            .accessibilityHidden(true)
    }
}

/// 无基座的品牌图标，用于行内小尺寸位置（路由当前模型摘要等）。
struct ProviderGlyph: View {
    let brandKey: String?
    let label: String
    var size: CGFloat = 14

    var body: some View {
        Group {
            if let brandKey {
                ProviderPresetIcon(brandKey: brandKey, label: label)
            } else {
                Image(systemName: "server.rack")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
                    .padding(size * 0.1)
            }
        }
        .frame(width: size, height: size)
    }
}

extension ProviderBrandResolver {
    /// 一次性解析多个供应商的品牌 key，供候选行与当前模型摘要按供应商名查表。
    static func brandKeys(for groups: [RemoteGroup]) -> [String: String] {
        var result: [String: String] = [:]
        for group in groups {
            if let key = resolve(group).iconName { result[group.provider] = key }
        }
        return result
    }
}

// MARK: - 悬停

/// 单个悬停区域的状态。每个区域各持一份（`StateObject`），悬停变化只重绘该区域。
@MainActor
final class ProviderHoverState: ObservableObject {
    @Published var isHovering = false
}

/// 悬停时在内容背后铺一层中性 `hover` 底色。
/// 底色向外溢出 `outsetX / outsetY`（只影响绘制，不改变布局与既有几何），
/// 因此标题栏内容的对齐不受影响。底色过渡 0.12s，“减少动态效果”时直接切换。
struct ProviderHoverFill: ViewModifier {
    var cornerRadius: CGFloat = AppDesign.Radius.inset
    var outsetX: CGFloat = 6
    var outsetY: CGFloat = 3
    @StateObject private var hover = ProviderHoverState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(hover.isHovering ? AppDesign.hover : Color.clear)
                    .padding(.horizontal, -outsetX)
                    .padding(.vertical, -outsetY)
            }
            .onHover { hover.isHovering = $0 }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: hover.isHovering)
    }
}

extension View {
    /// 悬停底色；见 `ProviderHoverFill`。
    func providerHoverFill(cornerRadius: CGFloat = AppDesign.Radius.inset,
                           outsetX: CGFloat = 6, outsetY: CGFloat = 3) -> some View {
        modifier(ProviderHoverFill(cornerRadius: cornerRadius, outsetX: outsetX, outsetY: outsetY))
    }
}

// MARK: - Sheet 标题区

/// 供应商相关 sheet 的标题区：品牌图标 + 标题 + 一行说明。
struct ProviderSheetHeader: View {
    let title: String
    var subtitle: String?
    var brandKey: String?
    /// 没有供应商可展示品牌时（例如新增供应商）隐藏图标基座。
    var showsBrand = true

    var body: some View {
        HStack(spacing: 12) {
            if showsBrand {
                ProviderBrandTile(brandKey: brandKey, label: title, size: 40)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let subtitle {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 14)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}
