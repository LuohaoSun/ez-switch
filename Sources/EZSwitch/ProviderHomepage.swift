import Foundation
import CryptoKit

enum ProviderHomepage {
    static func normalized(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 2048,
              text.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !text.contains("\\") else { return nil }
        let value = text.contains("://") ? text : "https://" + text
        guard var parts = URLComponents(string: value), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              let host = parts.url?.host?.lowercased(), !host.isEmpty,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              host == "localhost" || host.contains(".") || host.contains(":"),
              !host.contains(".."), !host.hasPrefix("."),
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-:[]".contains($0)) }) else { return nil }
        parts.scheme = scheme
        parts.host = host
        return parts.url?.absoluteString
    }

    /// Never copy API paths, credentials or query parameters into icon requests.
    static func origins(for model: RemoteModel) -> [URL] {
        var urls: [URL] = []
        func add(_ value: String) {
            guard let url = URL(string: value), let host = ProviderIconFetcher.validatedHost(of: url),
                  let origin = URL(string: "https://" + host), !urls.contains(origin) else { return }
            urls.append(origin)
        }
        if let site = model.homepage { add(site) }
        for kind in EndpointKind.allCases where model.apiEndpoints[kind].enabled {
            add(model.apiEndpoints[kind].baseURL)
            if urls.count == 2 { break }
        }
        return urls
    }
}

struct ProviderIconReply: Codable, Sendable {
    let png: Data?
    var pending = false
}

/// One bounded queue per Core. Polling keeps slow websites off management connections.
actor ProviderIconCache {
    typealias Fetch = @Sendable (URL) async -> Data?
    private let directory: URL
    private let fetch: Fetch
    private var loading: Set<URL> = []
    private var failures: [URL: Date] = [:]

    init(directory: URL, fetch: @escaping Fetch = { await ProviderIconFetcher.fetch(from: $0) }) {
        self.directory = directory
        self.fetch = fetch
    }

    func lookup(_ origins: [URL], now: Date = Date()) -> ProviderIconReply {
        for url in origins {
            let key = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
            let file = directory.appendingPathComponent(key)
            if let until = failures[url], until > now { continue }
            if let attributes = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]),
               attributes.isRegularFile == true, attributes.isSymbolicLink != true,
               let size = attributes.fileSize, size <= 65536, let date = attributes.contentModificationDate,
               now.timeIntervalSince(date) < (size == 0 ? 1 : 30) * 86400 {
                if size == 0 { continue }
                if let data = try? Data(contentsOf: file) { return ProviderIconReply(png: data) }
            }
            if !loading.contains(url), loading.count < 4 {
                loading.insert(url)
                Task {
                    let bytes = await fetch(url)
                    defer { loading.remove(url) }
                    do {
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        try (bytes ?? Data()).write(to: file, options: .atomic)
                    } catch {
                        failures[url] = Date().addingTimeInterval(60)
                    }
                }
            }
            return ProviderIconReply(png: nil, pending: true)
        }
        return ProviderIconReply(png: nil)
    }
}
