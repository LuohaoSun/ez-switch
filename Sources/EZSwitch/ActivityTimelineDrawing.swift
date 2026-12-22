import SwiftUI
import AppKit
import QuartzCore

/// 同一尝试内的短阶段至少占 2pt，自动切换之间保留真实空档。
enum ActivityTimelineDrawing {
    struct Strip {
        var rect: CGRect
        var segments: [(ActivityBand.Kind, CGRect)]
    }

    static func strips(_ bands: [ActivityBand], width: CGFloat) -> [Strip] {
        guard width > 0 else { return [] }
        var result: [Strip] = []
        var start = 0
        while start < bands.count {
            var end = start + 1
            while end < bands.count && bands[end].start <= bands[end - 1].end { end += 1 }
            let left = CGFloat(bands[start].start) * width
            let right = CGFloat(bands[end - 1].end) * width
            let lower = start == 0 ? 0 : left - (left - CGFloat(bands[start - 1].end) * width) / 3
            let upper = end == bands.count ? width : right + (CGFloat(bands[end].start) * width - right) / 3
            let span = min(max(CGFloat(end - start) * 2, right - left), upper - lower)
            if span > 0 {
                let x = max(lower, min(left, upper - span))
                let minimum = min(2, span / CGFloat(end - start))
                var strip = Strip(rect: CGRect(x: x, y: 0, width: span, height: 9), segments: [])
                var edge: CGFloat = 0
                for i in start..<end {
                    let ceiling = span - minimum * CGFloat(end - i - 1)
                    let next = i == end - 1 ? span : min(ceiling, max(edge + minimum, CGFloat(bands[i].end) * width - x))
                    strip.segments.append((bands[i].kind, CGRect(x: edge, y: 0, width: next - edge, height: 9)))
                    edge = next
                }
                result.append(strip)
            }
            start = end
        }
        return result
    }
}

struct ActivityTimelineTrack: NSViewRepresentable, Equatable {
    let bands: [ActivityBand]
    let active: Bool
    let window: ActivityWindow
    let anchor: TimeInterval
    let frozenAt: TimeInterval?
    let animate: Bool
    let reduceMotion: Bool

    func makeNSView(context: Context) -> TrackView { TrackView(frame: .zero) }
    func updateNSView(_ view: TrackView, context: Context) {
        guard view.input != self else { return }
        view.input = self
        view.render()
    }

    /// 每个轨道复用自己的图层。动画最长 1.25 秒，停更、遮挡或离屏后无需定时器唤醒。
    final class TrackView: NSView {
        var input: ActivityTimelineTrack?
        private var renderedSize = CGSize.zero
        private var wasActive = false
        private var layers: [CALayer] = []
        private var used = 0

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.masksToBounds = true
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() {
            super.layout()
            if bounds.size != renderedSize { render() }
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            render()
        }

        private func shape(_ parent: CALayer, _ rect: CGRect, _ color: Color, radius: CGFloat = 0) -> CALayer {
            if used == layers.count { layers.append(CALayer()) }
            let item = layers[used]
            used += 1
            if item.superlayer !== parent { parent.addSublayer(item) }
            item.removeAllAnimations()
            item.anchorPoint = .zero
            item.frame = rect
            item.backgroundColor = NSColor(color).cgColor
            item.cornerRadius = radius
            item.masksToBounds = radius > 0
            item.opacity = 1
            return item
        }

        private func interpolate(_ item: CALayer, _ key: String, from: CGFloat, to: CGFloat, duration: Double) {
            guard duration > 0, from != to else { return }
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = from
            animation.toValue = to
            animation.duration = duration
            animation.isRemovedOnCompletion = false
            animation.fillMode = .forwards
            item.add(animation, forKey: key)
        }

        func render() {
            guard let input, let root = layer, bounds.width > 0, bounds.height > 0 else { return }
            renderedSize = bounds.size
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            used = 0
            let w = bounds.width, y = bounds.midY
            let now = input.frozenAt ?? ProcessInfo.processInfo.systemUptime
            let elapsed = input.reduceMotion ? 0 : ActivityTimelineMotion.elapsed(since: input.anchor, now: now)
            let duration = input.animate && input.frozenAt == nil ? ActivityTimelineMotion.limit - elapsed : 0
            let distance = w * duration / Double(input.window.rawValue)
            let bands = ActivityTimelineMotion.shifted(input.bands, elapsed: elapsed, window: input.window, active: input.active)
            let strips = ActivityTimelineDrawing.strips(bands, width: w)
            _ = shape(root, CGRect(x: 0, y: y - 3, width: w, height: 6), ActivityTheme.hairline.opacity(0.26), radius: 3)
            for index in 0..<4 {
                _ = shape(root, CGRect(x: w * CGFloat(index) / 4, y: 0, width: 0.5, height: bounds.height), ActivityTheme.hairline.opacity(0.75))
            }
            _ = shape(root, CGRect(x: w - 1, y: 0, width: 1, height: bounds.height), ActivityTheme.brand.opacity(0.48))
            for (index, strip) in strips.enumerated() {
                let grows = input.active && index == strips.count - 1
                let group = shape(root, strip.rect.offsetBy(dx: 0, dy: y - 4.5), .clear, radius: min(4.5, strip.rect.width / 2))
                interpolate(group, "position.x", from: strip.rect.minX, to: strip.rect.minX - distance, duration: duration)
                if grows {
                    interpolate(group, "bounds.size.width", from: strip.rect.width, to: strip.rect.width + distance, duration: duration)
                }
                for (i, segment) in strip.segments.enumerated() {
                    let (kind, rect) = segment
                    let part = shape(group, rect, kind.color)
                    if !input.active && kind != .failed && kind != .stalled {
                        part.opacity = 0.56
                        if wasActive && duration > 0 { interpolate(part, "opacity", from: 1, to: 0.56, duration: 0.3) }
                    }
                    if grows && i == strip.segments.count - 1 {
                        interpolate(part, "bounds.size.width", from: rect.width, to: rect.width + distance, duration: duration)
                    }
                }
            }
            if input.active, let last = bands.last {
                let x = w - min(3, max(1, (last.end - last.start) * w / 2))
                let halo = shape(root, CGRect(x: x - 6, y: y - 6, width: 12, height: 12), last.kind.color.opacity(0.22), radius: 6)
                if duration > 0 {
                    let start = 0.75 - 0.25 * cos(now * .pi)
                    let end = 0.75 - 0.25 * cos((now + duration) * .pi)
                    interpolate(halo, "opacity", from: start, to: end, duration: duration)
                }
                _ = shape(root, CGRect(x: x - 2, y: y - 2, width: 4, height: 4), .white.opacity(0.88), radius: 2)
            }
            while layers.count > used { layers.removeLast().removeFromSuperlayer() }
            wasActive = input.active
        }
    }
}
