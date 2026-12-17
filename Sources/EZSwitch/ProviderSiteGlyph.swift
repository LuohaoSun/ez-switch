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

    func load(_ source: ProviderSiteIcon) async {
        guard !source.origins.isEmpty, result?.0 != source else { return }
        do {
            for attempt in 0..<60 {
                try Task.checkCancellation()
                let data = try await CoreTransport.shared.request("/api/v1/provider-icon", method: "POST", body: JSONEncoder().encode(source.id))
                let reply = try JSONDecoder().decode(ProviderIconReply.self, from: data)
                if !reply.pending {
                    if let png = reply.png, png.count <= 65536, let image = NSImage(data: png), !Task.isCancelled {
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
    let label: String
    let source: ProviderSiteIcon?
    @StateObject private var icon = SiteImage()

    var body: some View {
        Group {
            if let (key, image) = icon.result, key == source {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                let hue = label.utf8.reduce(0) { ($0 * 31 + Int($1)) % 360 }
                ZStack {
                    RoundedRectangle(cornerRadius: 4).fill(Color(hue: Double(hue) / 360, saturation: 0.6, brightness: 0.68))
                    Text(String(label.prefix(1)).uppercased()).font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.6)
                }
            }
        }.task(id: source) { if let source { await icon.load(source) } }
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}
