import SwiftUI

struct ProviderSiteIcon: Hashable {
    let id: UUID
    let origins: [URL]
    init(_ remote: RemoteModel) {
        id = remote.id
        origins = ProviderHomepage.origins(for: remote)
    }
}

@MainActor private final class SiteImage: ObservableObject {
    @Published var result: (ProviderSiteIcon, NSImage)?
    // 同一来源在供应商卡片和多个路由中共享已解码的图标。失败不驻留，避免屏蔽后续成功。
    private static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 128
        return cache
    }()

    func load(_ source: ProviderSiteIcon) async {
        guard !source.origins.isEmpty, result?.0 != source else { return }
        let key = source.origins.map(\.absoluteString).joined(separator: "\n") as NSString
        do {
            for attempt in 0..<60 {
                try Task.checkCancellation()
                if let image = Self.images.object(forKey: key) {
                    result = (source, image)
                    return
                }
                let data = try await CoreTransport.shared.request("/api/v1/provider-icon", method: "POST", body: JSONEncoder().encode(source.id))
                let reply = try JSONDecoder().decode(ProviderIconReply.self, from: data)
                if !reply.pending {
                    if let png = reply.png, png.count <= 65536, !Task.isCancelled,
                       let image = Self.images.object(forKey: key) ?? NSImage(data: png) {
                        Self.images.setObject(image, forKey: key)
                        result = (source, image)
                    }
                    return
                }
                try await Task.sleep(nanoseconds: attempt < 3 ? 500_000_000 : 2_000_000_000)
            }
        } catch { /* Offline and older cores use the same monogram. */ }
    }
}

struct ProviderSiteGlyph: View {
    @Environment(\.settingsPageActive) private var pageActive
    let label: String
    let source: ProviderSiteIcon?
    @StateObject private var icon = SiteImage()

    var body: some View {
        Group {
            if let (key, image) = icon.result, key == source {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 4).fill(AppDesign.monogram(label))
                    Text(String(label.prefix(1)).uppercased()).font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.6)
                }
            }
        }.task(id: pageActive ? source : nil) { if pageActive, let source { await icon.load(source) } }
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}
