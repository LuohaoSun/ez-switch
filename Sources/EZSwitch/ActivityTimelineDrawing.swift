import SwiftUI

/// 只绘制当前帧。时间窗口、暂停和刷新节奏由时间线管理。
enum ActivityTimelineDrawing {
    static func draw(context: inout GraphicsContext, size: CGSize, bands: [ActivityBand],
                     active: Bool, pulse: Double, showTip: Bool, completion: Double = 1) {
        let width = size.width
        guard width > 0, size.height > 0 else { return }
        let normalOpacity = active ? 1 : 1 - 0.44 * min(1, max(0, completion))
        let center = size.height / 2
        let base = CGRect(x: 0, y: center - 3, width: width, height: 6)
        context.fill(Path(roundedRect: base, cornerRadius: 3), with: .color(ActivityTheme.hairline.opacity(0.26)))
        for index in 0..<4 {
            let tick = CGRect(x: width * CGFloat(index) / 4, y: 0, width: 0.5, height: size.height)
            context.fill(Path(tick), with: .color(ActivityTheme.hairline.opacity(0.75)))
        }
        let now = CGRect(x: max(0, width - 1), y: 0, width: 1, height: size.height)
        context.fill(Path(now), with: .color(ActivityTheme.brand.opacity(0.48)))

        // 相接的阶段只裁剪一次外轮廓。真正的时间空档分开绘制，避免跨过重试间隙。
        var start = bands.startIndex
        while start < bands.endIndex {
            var end = start + 1
            while end < bands.endIndex && bands[end].start <= bands[end - 1].end {
                end += 1
            }
            let left = CGFloat(bands[start].start) * width
            let right = CGFloat(bands[end - 1].end) * width
            let lower = start == 0 ? 0 : CGFloat(bands[start - 1].end) * width
            let upper = end == bands.endIndex ? width : CGFloat(bands[end].start) * width
            // 邻段各自最多借用空档的三分之一，短段放大后也不会填满空档。
            let limitLeft = start == 0 ? 0 : left - (left - lower) / 3
            let limitRight = end == bands.endIndex ? width : right + (upper - right) / 3
            let minSpan = CGFloat(end - start) * 2
            let span = min(max(minSpan, right - left), limitRight - limitLeft)
            if span > 0 {
                let x = max(limitLeft, min(left, limitRight - span))
                let rect = CGRect(x: x, y: center - 4.5, width: span, height: 9)
                var strip = context
                strip.clip(to: Path(roundedRect: rect, cornerRadius: min(4.5, span / 2)))
                // 极短阶段留出至多 2pt 的可见宽度，其余边界按真实时间定位。
                let minimum = min(2, span / CGFloat(end - start))
                var edge = x
                for i in start..<end {
                    let band = bands[i]
                    let ceiling = rect.maxX - minimum * CGFloat(end - i - 1)
                    let next = i == end - 1 ? rect.maxX : min(ceiling, max(edge + minimum, CGFloat(band.end) * width))
                    let strong = band.kind == .failed || band.kind == .stalled
                    let segment = CGRect(x: edge, y: rect.minY - 1, width: next - edge, height: rect.height + 2)
                    strip.fill(Path(segment), with: .color(band.kind.color.opacity(strong ? 1 : normalOpacity)),
                               style: FillStyle(antialiased: false))
                    edge = next
                }
            }
            start = end
        }

        guard active, showTip, let last = bands.last else { return }
        let tip = CGFloat(last.end) * width
        let x = max(0, tip - min(3, max(1, CGFloat(last.end - last.start) * width / 2)))
        let intensity = min(1, max(0, pulse))
        let radius = 5 + CGFloat(intensity) * 1.5
        let halo = CGRect(x: x - radius, y: center - radius, width: 2 * radius, height: 2 * radius)
        context.fill(Path(ellipseIn: halo), with: .color(last.kind.color.opacity(0.12 + intensity * 0.1)))
        let dot = CGRect(x: x - 2, y: center - 2, width: 4, height: 4)
        context.fill(Path(ellipseIn: dot), with: .color(.white.opacity(0.78 + intensity * 0.2)))
    }
}
