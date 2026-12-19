import Foundation
import Darwin
import CoreGraphics
import ImageIO

/// 安全抓取站点图标：输入主页或 API origin，输出重编码后的 64×64 PNG（纯 `Data`，不用 NSImage，Core 进程可调用）。
///
/// 安全边界：
/// - 只接受 `https://<公网域名>`：拒绝 userinfo、显式端口、IP 字面量、localhost / 单标签 / 内网保留后缀。
///   只取 origin，输入的 path / query / fragment 一律不发送（API key 不会外泄）。
/// - 先用 getaddrinfo 解析并要求**全部**地址为公网，再用 `curl --resolve` 把后续所有请求固定到已校验 IP（防 DNS 重绑定）。
/// - curl 以绝对路径直接 exec（不经 shell）：`-q` 禁读配置、空环境、`--noproxy *`、无 cookie、不跟随重定向、
///   不请求压缩；严格连接/总超时；响应体另在进程内限字节，超限即杀进程。
/// - 优先同源图标，其次为网页声明的 HTTPS CDN 图标，最后回退本站 `/favicon.ico`。每个域名独立校验并固定地址。
/// - 仅 PNG / JPEG / GIF / ICO（魔数 + ImageIO 类型双重确认），先限尺寸再解码，重新编码为 64px PNG，永不原样返回上游字节。
///
/// 缓存与并发限制由调用方负责。
enum ProviderIconFetcher {
    static let outputEdge = 64
    static let minSourceEdge = 16
    static let maxSourceEdge = 2048
    static let maxHTMLBytes = 256 * 1024
    static let maxIconBytes = 512 * 1024
    static let maxHeaderBytes = 16 * 1024
    static let maxPins = 4
    static let maxIconAttempts = 4
    static let dnsTimeout: TimeInterval = 4
    static let requestTimeout: TimeInterval = 5
    static let totalBudget: TimeInterval = 12
    static let userAgent = "EZSwitch-IconFetcher/1.0"
    static let curlPath = "/usr/bin/curl"

    typealias Resolver = @Sendable (String) async -> [IPAddress]?
    typealias Transport = @Sendable (Request) async -> Response?

    /// 一次发往已固定 IP 的 HTTPS GET；`path` 不含 query。
    struct Request: Equatable, Sendable {
        let host: String
        let pins: [String]
        let path: String
        let accept: String
        let maxBody: Int
        let timeout: TimeInterval
    }

    struct Response: Equatable, Sendable {
        let status: Int
        let contentType: String?
        let body: Data
        /// 响应体超过 `maxBody` 被截断。
        let truncated: Bool
    }

    static func fetch(from url: URL) async -> Data? {
        await fetch(from: url, resolver: systemResolver, transport: curlTransport)
    }

    /// 可注入解析与传输，供测试覆盖整条流程而不触网。
    static func fetch(from url: URL, resolver: Resolver, transport: Transport) async -> Data? {
        guard let host = validatedHost(of: url) else { return nil }
        let deadline = Date().addingTimeInterval(totalBudget)
        var resolved: [String: [String]] = [:]

        func get(_ target: IconTarget, accept: String, maxBody: Int) async -> Response? {
            if resolved[target.host] == nil {
                guard !Task.isCancelled, deadline.timeIntervalSinceNow >= 1 else { return nil }
                let addresses = await resolver(target.host) ?? []
                resolved[target.host] = addresses.allSatisfy(\.isPublic) ? addresses.prefix(maxPins).map(\.text) : []
            }
            let remaining = deadline.timeIntervalSinceNow
            guard !Task.isCancelled, remaining >= 1, let pins = resolved[target.host], !pins.isEmpty else { return nil }
            let request = Request(host: target.host, pins: pins, path: target.path, accept: accept,
                                  maxBody: maxBody, timeout: min(requestTimeout, remaining))
            return await transport(request)
        }

        var paths: [IconTarget] = []
        if let page = await get(IconTarget(host: host, path: "/"), accept: "text/html,application/xhtml+xml", maxBody: maxHTMLBytes),
           page.status == 200, isHTML(page.contentType) {
            paths = iconPaths(inHTML: String(decoding: page.body, as: UTF8.self), host: host)
        }
        paths = Array(paths.prefix(maxIconAttempts))
        let fallback = IconTarget(host: host, path: "/favicon.ico")
        if !paths.contains(fallback) { paths.append(fallback) }

        for path in paths {
            if let icon = await get(path, accept: "image/png,image/x-icon,image/*;q=0.8", maxBody: maxIconBytes),
               icon.status == 200, !icon.truncated, let png = sanitize(icon.body) {
                return png
            }
        }
        return nil
    }

    // MARK: - 输入校验

    /// 仅 `https://<公网域名>`；返回小写 host。path / query / fragment 被忽略（调用方永远只用 origin）。
    static func validatedHost(of url: URL) -> String? {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme?.lowercased() == "https",
              c.percentEncodedUser == nil, c.percentEncodedPassword == nil, c.port == nil,
              let host = url.host?.lowercased(),   // URL.host 为 ASCII/punycode 规范形式
              isPublicHostname(host) else { return nil }
        return host
    }

    private static let reservedSuffixes: Set<String> = [
        "localhost", "local", "localdomain", "internal", "intranet", "lan", "home", "corp",
        "private", "test", "invalid", "example", "arpa", "onion", "alt",
    ]

    /// 严格 ASCII 域名（IDN 须为 punycode）：≥2 个标签，TLD 为纯字母或 `xn--`（顺带排除 `1.2.3.4`、`0x7f.1` 等数字写法），
    /// 且不在本地/内网保留后缀内。DNS 层面的内网指向由解析后的 IP 校验兜底。
    static func isPublicHostname(_ host: String) -> Bool {
        guard host.utf8.count <= 253 else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard (1...63).contains(label.utf8.count),
                  label.utf8.allSatisfy({ ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 }),
                  label.first != "-", label.last != "-" else { return false }
        }
        let tld = labels[labels.count - 1]
        guard tld.hasPrefix("xn--") || tld.utf8.allSatisfy({ $0 >= 97 && $0 <= 122 }) else { return false }
        return !reservedSuffixes.contains(String(tld))
    }

    // MARK: - DNS

    struct IPAddress: Equatable, Sendable {
        /// 网络字节序：4（IPv4）或 16（IPv6）字节。
        let bytes: [UInt8]

        var text: String {
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let family = bytes.count == 4 ? AF_INET : AF_INET6
            return inet_ntop(family, bytes, &buffer, socklen_t(buffer.count)).map { String(cString: $0) } ?? ""
        }

        /// 仅全球可路由单播；任何特殊用途 / 私网 / 环回 / 链路本地 / 组播 / 文档 / 保留段都为 false。
        var isPublic: Bool {
            switch bytes.count {
            case 4:
                return !Self.blockedV4.contains { Self.matches(bytes, $0.prefix, $0.bits) }
            case 16:
                // NAT64（DNS64 网络上的合成地址）：按内嵌 IPv4 判断。
                if Self.matches(bytes, Self.nat64, 96) { return IPAddress(bytes: Array(bytes[12...])).isPublic }
                // 其余只放行全球单播 2000::/3，再剔除其中的特殊段。
                guard Self.matches(bytes, [0x20], 3) else { return false }
                return !Self.blockedV6.contains { Self.matches(bytes, $0.prefix, $0.bits) }
            default:
                return false
            }
        }

        private static let blockedV4: [(prefix: [UInt8], bits: Int)] = [
            ([0], 8), ([10], 8), ([100, 64], 10), ([127], 8), ([169, 254], 16), ([172, 16], 12),
            ([192, 0, 0], 24), ([192, 0, 2], 24), ([192, 88, 99], 24), ([192, 168], 16),
            ([198, 18], 15), ([198, 51, 100], 24), ([203, 0, 113], 24), ([224], 4), ([240], 4),
        ]
        private static let blockedV6: [(prefix: [UInt8], bits: Int)] = [
            ([0x20, 0x01, 0x00], 23),          // 2001::/23 IETF 协议分配（含 Teredo）
            ([0x20, 0x01, 0x0d, 0xb8], 32),    // 2001:db8::/32 文档
            ([0x20, 0x02], 16),                // 2002::/16 6to4
            ([0x3f, 0xff, 0x00], 20),          // 3fff::/20 文档
        ]
        private static let nat64: [UInt8] = [0x00, 0x64, 0xff, 0x9b] + [UInt8](repeating: 0, count: 8)

        /// `prefix` 须至少覆盖 `bits` 位所需的字节数。
        private static func matches(_ bytes: [UInt8], _ prefix: [UInt8], _ bits: Int) -> Bool {
            for i in 0..<(bits / 8) where bytes[i] != prefix[i] { return false }
            let rest = bits % 8
            if rest == 0 { return true }
            let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - rest))
            return bytes[bits / 8] & mask == prefix[bits / 8] & mask
        }
    }

    /// 阻塞式系统解析（须在后台线程调用）；去重、最多 8 个。
    static func resolveBlocking(_ host: String) -> [IPAddress]? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var head: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "443", &hints, &head) == 0, let first = head else { return nil }
        defer { freeaddrinfo(first) }
        var result: [IPAddress] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let entry = cursor, result.count < 8 {
            var bytes: [UInt8]?
            if let sa = entry.pointee.ai_addr {
                switch entry.pointee.ai_family {
                case AF_INET:
                    bytes = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                        withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) }
                    }
                case AF_INET6:
                    bytes = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                        withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) }
                    }
                default: break
                }
            }
            if let bytes, !result.contains(where: { $0.bytes == bytes }) { result.append(IPAddress(bytes: bytes)) }
            cursor = entry.pointee.ai_next
        }
        return result.isEmpty ? nil : result
    }

    private static let systemResolver: Resolver = { host in
        await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            DispatchQueue.global(qos: .utility).async { once.resume(resolveBlocking(host)) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + dnsTimeout) { once.resume(nil) }
        }
    }

    private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Never>?
        init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }
        func resume(_ value: T) {
            lock.lock()
            let c = continuation
            continuation = nil
            lock.unlock()
            c?.resume(returning: value)
        }
    }

    // MARK: - curl 传输

    /// 固定参数列表；`-q` 必须是第一个参数才会跳过 `.curlrc`。
    static func curlArguments(for r: Request) -> [String] {
        let total = Int(r.timeout.rounded(.up))
        let pins = r.pins.map { $0.contains(":") ? "[\($0)]" : $0 }.joined(separator: ",")
        return [
            "-q", "-s", "-i", "--globoff", "--http1.1", "--tlsv1.2",
            "--proto", "=https", "--max-redirs", "0", "--noproxy", "*",
            "--connect-timeout", String(min(4, total)), "--max-time", String(total),
            "--resolve", "\(r.host):443:\(pins)",
            "-A", userAgent, "-H", "Accept: \(r.accept)",
            "--url", "https://\(r.host)\(r.path)",
        ]
    }

    private static let curlTransport: Transport = { request in
        let job = CurlJob()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async { continuation.resume(returning: job.run(request)) }
            }
        } onCancel: { job.cancel() }
    }

    private final class CurlJob: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false

        func cancel() {
            lock.lock()
            cancelled = true
            let p = process
            lock.unlock()
            if let p, p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }

        func run(_ r: Request) -> Response? {
            let p = Process()
            let output = Pipe()
            p.executableURL = URL(fileURLWithPath: curlPath)
            p.arguments = curlArguments(for: r)
            p.environment = [:]
            p.currentDirectoryURL = URL(fileURLWithPath: "/")
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = output
            p.standardError = FileHandle.nullDevice

            lock.lock()
            guard !cancelled, (try? p.run()) != nil else { lock.unlock(); return nil }
            process = p
            lock.unlock()

            let pid = p.processIdentifier
            let watchdog = DispatchWorkItem { if p.isRunning { kill(pid, SIGKILL) } }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + r.timeout + 2, execute: watchdog)

            let limit = maxHeaderBytes + r.maxBody + 1
            let reader = output.fileHandleForReading
            var raw = Data()
            while raw.count < limit,
                  let chunk = try? reader.read(upToCount: min(65536, limit - raw.count)), !chunk.isEmpty {
                raw.append(chunk)
            }
            let overflow = raw.count >= limit
            if overflow, p.isRunning { kill(pid, SIGKILL) }
            p.waitUntilExit()
            watchdog.cancel()
            try? reader.close()

            guard overflow || (p.terminationReason == .exit && p.terminationStatus == 0) else { return nil }
            return parseResponse(raw, maxBody: r.maxBody)
        }
    }

    /// 解析 `curl -i` 输出：跳过 1xx，要求未压缩，响应体超限则截断并标记。
    static func parseResponse(_ raw: Data, maxBody: Int) -> Response? {
        var rest = raw
        while true {
            guard let end = rest.range(of: Data("\r\n\r\n".utf8)), end.lowerBound <= maxHeaderBytes else { return nil }
            let head = String(decoding: rest[..<end.lowerBound], as: UTF8.self)
            rest = Data(rest[end.upperBound...])
            let lines = head.components(separatedBy: "\r\n")
            let statusParts = lines[0].split(separator: " ")
            guard statusParts.count >= 2, statusParts[0].hasPrefix("HTTP/"), let status = Int(statusParts[1]) else { return nil }
            if (100..<200).contains(status) { continue }

            var contentType: String?
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if name == "content-type" { contentType = value }
                if name == "content-encoding", !value.isEmpty, value.lowercased() != "identity" { return nil }
            }
            let truncated = rest.count > maxBody
            return Response(status: status, contentType: contentType,
                            body: truncated ? rest.prefix(maxBody) : rest, truncated: truncated)
        }
    }

    static func isHTML(_ contentType: String?) -> Bool {
        guard let type = contentType?.lowercased() else { return false }
        return type.hasPrefix("text/html") || type.hasPrefix("application/xhtml+xml")
    }

    // MARK: - HTML 图标发现

    private static let linkTag = try! NSRegularExpression(pattern: "<link\\b[^>]*>", options: [.caseInsensitive])
    private static let attribute = try! NSRegularExpression(
        pattern: "([a-zA-Z_:][-a-zA-Z0-9_:.]*)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'>]+))")
    private static let comment = try! NSRegularExpression(pattern: "<!--.*?-->", options: [.dotMatchesLineSeparators])

    struct IconTarget: Hashable {
        let host: String
        let path: String
    }

    static func iconPaths(inHTML html: String, host: String) -> [IconTarget] {
        var text = html
        if let head = text.range(of: "</head>", options: .caseInsensitive) { text = String(text[..<head.lowerBound]) }
        text = comment.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")

        var found: [(path: IconTarget, score: Int)] = []
        var seen = Set<IconTarget>()
        for match in linkTag.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let tagRange = Range(match.range, in: text) else { continue }
            let tag = String(text[tagRange])
            var attrs: [String: String] = [:]
            for m in attribute.matches(in: tag, range: NSRange(tag.startIndex..., in: tag)) {
                guard let nameRange = Range(m.range(at: 1), in: tag) else { continue }
                let valueRange = (2...4).lazy.compactMap { Range(m.range(at: $0), in: tag) }.first
                attrs[tag[nameRange].lowercased()] = valueRange.map { String(tag[$0]) } ?? ""
            }
            let rel = Set((attrs["rel"] ?? "").lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
            let isTouch = !rel.isDisjoint(with: ["apple-touch-icon", "apple-touch-icon-precomposed"])
            guard isTouch || rel.contains("icon"),
                  !(attrs["type"] ?? "").lowercased().contains("svg"),
                  let href = attrs["href"], let path = iconTarget(href, host: host),
                  !path.path.lowercased().hasSuffix(".svg"), seen.insert(path).inserted else { continue }
            let declared = declaredEdge(attrs["sizes"])
            found.append((path, rankScore(edge: declared ?? (isTouch ? 180 : 48))))
        }
        // 同源优先，避免已有可用图标时额外访问第三方。
        return found.enumerated()
            .sorted { lhs, rhs in
                let local = lhs.element.path.host == host
                if local != (rhs.element.path.host == host) { return local }
                return lhs.element.score != rhs.element.score ? lhs.element.score > rhs.element.score : lhs.offset < rhs.offset
            }
            .map(\.element.path)
    }

    /// ≥64 越接近 64 越好，<64 越大越好。
    static func rankScore(edge: Int) -> Int { edge >= outputEdge ? 1000 - edge : edge }

    private static func declaredEdge(_ sizes: String?) -> Int? {
        sizes?.lowercased().split(whereSeparator: \.isWhitespace).compactMap { token -> Int? in
            let parts = token.split(separator: "x")
            guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return nil }
            return max(w, h)
        }.max()
    }

    /// 解析相对路径、协议相对链接或绝对 HTTPS 链接，丢弃 query 与 fragment。
    static func iconTarget(_ href: String, host: String) -> IconTarget? {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\\"), let base = URL(string: "https://\(host)/"),
              let url = URL(string: trimmed, relativeTo: base)?.absoluteURL,
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let targetHost = validatedHost(of: url) else { return nil }
        let path = c.percentEncodedPath
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/%+@:,=".utf8)
        guard path.hasPrefix("/"), path != "/", path.utf8.count <= 512, path.utf8.allSatisfy(allowed.contains) else { return nil }
        return IconTarget(host: targetHost, path: path)
    }

    // MARK: - 图像净化

    private enum ImageKind {
        case png, jpeg, gif, ico

        init?(magic data: Data) {
            let b = [UInt8](data.prefix(8))
            if b.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { self = .png }
            else if b.starts(with: [0xFF, 0xD8, 0xFF]) { self = .jpeg }
            else if b.starts(with: Array("GIF87a".utf8)) || b.starts(with: Array("GIF89a".utf8)) { self = .gif }
            else if b.starts(with: [0x00, 0x00, 0x01, 0x00]) { self = .ico }
            else { return nil }
        }

        var uti: String {
            switch self {
            case .png: return "public.png"
            case .jpeg: return "public.jpeg"
            case .gif: return "com.compuserve.gif"
            case .ico: return "com.microsoft.ico"
            }
        }
    }

    /// 校验并重编码为 64×64 PNG（透明底、等比居中、sRGB、无元数据）；任何不合规返回 nil。
    static func sanitize(_ data: Data) -> Data? {
        guard data.count >= 16, data.count <= maxIconBytes, let kind = ImageKind(magic: data),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == kind.uti else { return nil }

        // 先只读头部尺寸再解码（防解压炸弹）；ICO 多尺寸时选最接近 64 的一张，其余格式只取首帧。
        var best: (index: Int, score: Int)?
        let frames = min(CGImageSourceGetCount(source), kind == .ico ? 32 : 1)
        for index in 0..<frames {
            guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
                  (1...maxSourceEdge).contains(w), (1...maxSourceEdge).contains(h), max(w, h) >= minSourceEdge else { continue }
            let score = rankScore(edge: max(w, h))
            if best == nil || score > best!.score { best = (index, score) }
        }
        guard let chosen = best else { return nil }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: outputEdge,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, chosen.index, thumbnailOptions as CFDictionary),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: outputEdge, height: outputEdge, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }

        let w = CGFloat(image.width), h = CGFloat(image.height), edge = CGFloat(outputEdge)
        let scale = min(edge / w, edge / h)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: (edge - w * scale) / 2, y: (edge - h * scale) / 2, width: w * scale, height: h * scale))

        let output = NSMutableData()
        guard let rendered = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, rendered, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
