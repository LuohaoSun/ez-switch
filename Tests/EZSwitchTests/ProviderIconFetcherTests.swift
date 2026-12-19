import Foundation
import Darwin
import CoreGraphics
import ImageIO
import Testing
@testable import EZSwitch

/// 安全网站图标抓取：全部通过注入的解析器 / 传输层驱动，不发任何真实网络请求、不启动 curl。
@Suite("Provider icon fetcher")
struct ProviderIconFetcherTests {
    typealias Fetcher = ProviderIconFetcher

    // MARK: - 输入校验

    @Test func acceptsOnlyPublicHTTPSOrigins() {
        func host(_ s: String) -> String? { URL(string: s).flatMap(Fetcher.validatedHost(of:)) }
        #expect(host("https://example.com") == "example.com")
        // path / query 被忽略，host 归一化为小写。
        #expect(host("https://API.Example.com/v1/chat?key=SECRET") == "api.example.com")
        #expect(host("https://xn--fiq228c.com/") == "xn--fiq228c.com")

        for bad in [
            "http://example.com", "ftp://example.com", "file:///etc/passwd",
            "https://example.com:443", "https://example.com:8443",
            "https://user:pw@example.com", "https://user@example.com", "https://@example.com",
            "https://localhost", "https://foo.localhost", "https://printer.local", "https://router.lan",
            "https://nas.home.arpa", "https://intranet", "https://server.internal",
            "https://127.0.0.1", "https://10.0.0.1", "https://[::1]", "https://0x7f.1", "https://2130706433",
            "https://127.0.0.0x1", "https://example.com.", "https://exa_mple.com", "https://exa%00mple.com", "https://exa%2Fmple.com",
            "https://-a.example.com", "https://a..example.com",
        ] {
            #expect(host(bad) == nil, "应拒绝 \(bad)")
        }
    }

    // MARK: - IP 分类

    @Test func classifiesPublicAndSpecialAddresses() {
        for text in ["8.8.8.8", "1.1.1.1", "93.184.216.34", "172.15.255.255", "172.32.0.1", "100.63.255.255",
                     "100.128.0.1", "198.17.255.255", "198.20.0.1", "223.255.255.255",
                     "2606:4700:4700::1111", "2a00:1450:4001:81b::200e", "64:ff9b::808:808"] {
            #expect(ip(text).isPublic, "应为公网 \(text)")
        }
        for text in ["0.0.0.0", "10.1.2.3", "100.64.0.1", "100.127.255.255", "127.0.0.1", "127.255.255.254",
                     "169.254.169.254", "172.16.0.1", "172.31.255.255", "192.168.1.1", "192.0.0.1", "192.0.2.1",
                     "192.88.99.1", "198.18.0.1", "198.19.255.255", "198.51.100.1", "203.0.113.1", "224.0.0.1",
                     "240.0.0.1", "255.255.255.255",
                     "::", "::1", "fe80::1", "fc00::1", "fd12:3456::1", "ff02::1", "100::1", "2001:db8::1",
                     "2002::1", "2001::1", "3fff::1", "64:ff9b::7f00:1", "64:ff9b::a00:1", "::ffff:127.0.0.1",
                     "::ffff:8.8.8.8"] {
            #expect(!ip(text).isPublic, "应拒绝 \(text)")
        }
    }

    // MARK: - curl 参数

    @Test func curlArgumentsAreLockedDown() {
        let r = Fetcher.Request(host: "api.example.com", pins: ["93.184.216.34", "2606:4700::1111"],
                                path: "/favicon.ico", accept: "image/*", maxBody: 1000, timeout: 4.2)
        let args = Fetcher.curlArguments(for: r)
        func value(after flag: String) -> String? { args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }

        #expect(args.first == "-q")  // 必须第一个：跳过 .curlrc
        #expect(value(after: "--resolve") == "api.example.com:443:93.184.216.34,[2606:4700::1111]")
        #expect(value(after: "--url") == "https://api.example.com/favicon.ico")
        #expect(value(after: "--proto") == "=https")
        #expect(value(after: "--noproxy") == "*")
        #expect(value(after: "--max-redirs") == "0")
        #expect(value(after: "--max-time") == "5")
        #expect(value(after: "--connect-timeout") == "4")
        #expect(args.contains("--globoff"))
        for flag in ["-L", "--location", "-b", "--cookie", "-c", "--cookie-jar", "-x", "--proxy", "-k", "--insecure",
                     "--compressed", "-K", "--config", "-n", "--netrc", "--resolve-all"] {
            #expect(!args.contains(flag), "不应出现 \(flag)")
        }
        #expect(args.allSatisfy { !$0.contains("?") && !$0.lowercased().hasPrefix("cookie") && !$0.lowercased().hasPrefix("authorization") })
    }

    // MARK: - 响应解析

    @Test func parsesCurlHeaderOutput() {
        let ok = raw("HTTP/1.1 200 OK\r\nContent-Type: Text/HTML; charset=utf-8\r\n\r\n<html>")
        let r = Fetcher.parseResponse(ok, maxBody: 100)
        #expect(r?.status == 200)
        #expect(r?.contentType == "Text/HTML; charset=utf-8")
        #expect(r?.body == Data("<html>".utf8))
        #expect(r?.truncated == false)

        // 1xx 中间响应被跳过。
        let interim = raw("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Type: image/png\r\n\r\nabc")
        #expect(Fetcher.parseResponse(interim, maxBody: 100)?.body == Data("abc".utf8))

        // 超限截断并标记。
        let big = raw("HTTP/1.1 200 OK\r\n\r\n0123456789")
        let t = Fetcher.parseResponse(big, maxBody: 4)
        #expect(t?.truncated == true)
        #expect(t?.body == Data("0123".utf8))

        // 3xx 原样返回状态码（不跟随）。
        #expect(Fetcher.parseResponse(raw("HTTP/1.1 301 Moved\r\nLocation: https://evil.test/\r\n\r\n"), maxBody: 10)?.status == 301)

        // 被压缩 / 无头部终止 / 头部过大 / 非 HTTP：一律拒绝。
        #expect(Fetcher.parseResponse(raw("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\nx"), maxBody: 10) == nil)
        #expect(Fetcher.parseResponse(raw("HTTP/1.1 200 OK\r\nContent-Type: image/png\r\n"), maxBody: 10) == nil)
        #expect(Fetcher.parseResponse(raw("HTTP/1.1 200 OK\r\nX: " + String(repeating: "a", count: 20_000) + "\r\n\r\n"), maxBody: 10) == nil)
        #expect(Fetcher.parseResponse(raw("garbage\r\n\r\nbody"), maxBody: 10) == nil)
    }

    // MARK: - HTML 图标发现

    @Test func ranksSameOriginIconsAndDropsUnsafeOnes() {
        let html = """
        <!DOCTYPE html><html><head>
        <!-- <link rel="icon" href="/commented.png"> -->
        <LINK REL="Shortcut Icon" HREF='/favicon-32.png' SIZES='32x32'>
        <link rel="apple-touch-icon" href="/touch.png?v=3&key=SECRET#frag">
        <link rel=icon href=/big.png sizes="512x512">
        <link rel="icon" href="//api.example.com/proto-relative.png" sizes="64x64">
        <link rel="icon" href="https://api.example.com/abs.png" sizes="96x96">
        <link rel="icon" type="image/svg+xml" href="/vector.svg">
        <link rel="mask-icon" href="/mask.png">
        <link rel="icon" href="https://cdn.other.com/x.png">
        <link rel="icon" href="https://api.example.com:8443/port.png">
        <link rel="icon" href="https://user:pw@api.example.com/userinfo.png">
        <link rel="icon" href="data:image/png;base64,AAAA">
        <link rel="icon" href="javascript:alert(1)">
        <link rel="icon" href="">
        <link rel="stylesheet" href="/style.css">
        </head><body><link rel="icon" href="/in-body.png"></body></html>
        """
        let paths = Fetcher.iconPaths(inHTML: html, host: "api.example.com")
        // 64 最优 → 96 → 180(touch) → 512 → 32（≥64 越近越好，<64 越大越好）。
        #expect(paths.map(\.path) == ["/proto-relative.png", "/abs.png", "/touch.png", "/big.png", "/favicon-32.png", "/x.png"])
        #expect(paths.last?.host == "cdn.other.com")
    }

    @Test func iconTargetsDropQueriesAndValidateHosts() {
        for href in ["icons/a.png?x=1", "/icons/a.png", "HTTPS://EXAMPLE.COM/icons/a.png"] {
            #expect(Fetcher.iconTarget(href, host: "example.com") == .init(host: "example.com", path: "/icons/a.png"))
        }
        for href in ["http://example.com/a.png", "//localhost/a.png", "//127.0.0.1/a.png", "//cdn.org:443/a", "//user@cdn.org/a", "/", "   "] {
            #expect(Fetcher.iconTarget(href, host: "example.com") == nil)
        }
    }

    @Test func crossOriginIconUsesItsOwnPinsAndOmitsQueries() async {
        let stub = Stub(routes: ["/": html(#"<link rel="shortcut icon" href="//cdn.other.com/site/favicon.ico?t=123#x">"#),
                                 "/site/favicon.ico": png(makeICO([image(32, 32, red: 255)]))])
        let result = await Fetcher.fetch(from: URL(string: "https://example.com/path?key=SECRET")!, resolver: {
            [ip($0 == "example.com" ? "93.184.216.34" : "1.1.1.1")]
        }, transport: stub.transport)
        #expect(result.flatMap(size(of:))?.0 == 64)
        #expect(stub.paths == ["/", "/site/favicon.ico"])
        #expect(stub.requests.last?.host == "cdn.other.com")
        #expect(stub.requests.last?.pins == ["1.1.1.1"])
    }

    @Test func blockedCDNDoesNotSuppressSamePathOnOrigin() async {
        let stub = Stub(routes: ["/": html(#"<link rel="icon" href="https://cdn.other.com/favicon.ico">"#),
                                 "/favicon.ico": png(image(32, 32, blue: 255))])
        let result = await Fetcher.fetch(from: URL(string: "https://example.com")!, resolver: {
            $0 == "example.com" ? [ip("93.184.216.34")] : [ip("1.1.1.1"), ip("10.0.0.1")]
        }, transport: stub.transport)
        #expect(result != nil)
        #expect(stub.requests.map(\.host) == ["example.com", "example.com"])
        #expect(stub.paths == ["/", "/favicon.ico"])
    }

    @Test func deniedCDNFallsBackToOriginalHost() async {
        let stub = Stub(routes: ["/": html(#"<link rel="icon" href="https://cdn.other.com/site.ico">"#),
                                 "/site.ico": .init(status: 403, contentType: nil, body: Data(), truncated: false),
                                 "/favicon.ico": png(image(32, 32, blue: 255))])
        let result = await Fetcher.fetch(from: URL(string: "https://example.com")!, resolver: stub.resolver, transport: stub.transport)
        #expect(result != nil)
        #expect(stub.requests.map(\.host) == ["example.com", "cdn.other.com", "example.com"])
    }

    // MARK: - 图像净化

    @Test func reencodesToSquare64PNGWithoutUpstreamBytes() throws {
        let marker = "UPSTREAM-SECRET-MARKER"
        var source = image(200, 100, red: 255)
        source.append(Data(marker.utf8))  // IEND 之后的尾随数据
        let out = try #require(Fetcher.sanitize(source))

        #expect(Array(out.prefix(8)) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        #expect(out.range(of: Data(marker.utf8)) == nil)
        #expect(size(of: out)?.0 == 64 && size(of: out)?.1 == 64)
        // 200×100 等比缩放居中：中心为红色，上下留透明边。
        let center = try #require(pixel(out, 32, 32)), edge = try #require(pixel(out, 32, 2))
        #expect(center.r > 200 && center.g < 50 && center.b < 50 && center.a == 255)
        #expect(edge.a == 0)
    }

    @Test func acceptsJPEGAndUpscalesSmallIcons() throws {
        let jpeg = try #require(Fetcher.sanitize(image(128, 128, green: 255, type: "public.jpeg")))
        #expect(size(of: jpeg)?.0 == 64)
        let small = try #require(Fetcher.sanitize(image(16, 16, blue: 255)))
        #expect(size(of: small)?.0 == 64 && size(of: small)?.1 == 64)
    }

    @Test func picksBestFrameFromICO() throws {
        let ico = makeICO([image(16, 16, red: 255), image(48, 48, blue: 255)])
        let out = try #require(Fetcher.sanitize(ico))
        let c = try #require(pixel(out, 32, 32))
        #expect(c.b > 200 && c.r < 50)  // 选中 48px 蓝色而非 16px 红色
    }

    @Test func rejectsUnsafeOrOversizedImages() {
        #expect(Fetcher.sanitize(image(Fetcher.maxSourceEdge + 1, 16, red: 255)) == nil)   // 过宽
        #expect(Fetcher.sanitize(image(16, Fetcher.maxSourceEdge + 1, red: 255)) == nil)   // 过高
        #expect(Fetcher.sanitize(image(8, 8, red: 255)) == nil)                            // 过小（像素追踪）
        #expect(Fetcher.sanitize(Data("<svg xmlns='http://www.w3.org/2000/svg'><script>1</script></svg>".utf8)) == nil)
        #expect(Fetcher.sanitize(Data("<!doctype html><html></html>".utf8)) == nil)
        #expect(Fetcher.sanitize(image(32, 32, red: 255, type: "public.tiff")) == nil)     // 不在白名单
        #expect(Fetcher.sanitize(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 7, count: 64)) == nil)
        #expect(Fetcher.sanitize(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 0, count: Fetcher.maxIconBytes)) == nil)
        #expect(Fetcher.sanitize(Data()) == nil)
    }

    // MARK: - 完整流程（注入解析 / 传输）

    @Test func prefersHTMLIconOnSameOriginAndNeverSendsQueryOrKey() async {
        let stub = Stub(routes: [
            "/": html(#"""
                <link rel="icon" href="https://cdn.other.com/x.png" sizes="64x64">
                <link rel="icon" href="/small.png" sizes="16x16">
                <link rel="apple-touch-icon" href="/touch.png?v=3&key=SECRET">
                """#),
            "/touch.png": png(image(180, 180, red: 255)),
            "/small.png": png(image(16, 16, red: 255)),
        ])
        let out = await Fetcher.fetch(from: URL(string: "https://API.Example.com/v1/chat?key=SECRET")!,
                                      resolver: stub.resolver, transport: stub.transport)
        #expect(out.flatMap(size(of:))?.0 == 64)
        #expect(stub.paths == ["/", "/touch.png"])
        #expect(stub.requests.allSatisfy { $0.host == "api.example.com" && $0.pins == ["93.184.216.34", "2606:4700:4700::1111"] })
        #expect(!stub.requests.contains { "\($0)".contains("SECRET") })
        #expect(stub.requests.allSatisfy { $0.maxBody <= max(Fetcher.maxHTMLBytes, Fetcher.maxIconBytes) && $0.timeout <= Fetcher.requestTimeout })
    }

    @Test func fallsBackToFaviconICOWhenHTMLIconsFail() async {
        let stub = Stub(routes: [
            "/": html(#"<link rel="icon" href="/bad.png"><link rel="icon" href="/missing.png" sizes="32x32">"#),
            "/bad.png": png(Data("not an image".utf8)),
            "/favicon.ico": png(makeICO([image(32, 32, blue: 255)])),
        ])
        let out = await Fetcher.fetch(from: URL(string: "https://example.com")!, resolver: stub.resolver, transport: stub.transport)
        #expect(out != nil)
        #expect(stub.paths == ["/", "/bad.png", "/missing.png", "/favicon.ico"])
    }

    @Test func usesFaviconICODirectlyWhenHomepageIsUnavailable() async {
        let stub = Stub(routes: ["/favicon.ico": png(image(32, 32, red: 255))])
        let out = await Fetcher.fetch(from: URL(string: "https://example.com/some/page")!, resolver: stub.resolver, transport: stub.transport)
        #expect(out != nil)
        #expect(stub.paths == ["/", "/favicon.ico"])
    }

    @Test func doesNotFollowRedirectsOrAcceptTruncatedIcons() async {
        let redirect = Fetcher.Response(status: 301, contentType: "text/html", body: Data(), truncated: false)
        let redirected = Stub(routes: ["/": redirect, "/favicon.ico": redirect])
        #expect(await Fetcher.fetch(from: URL(string: "https://example.com")!, resolver: redirected.resolver, transport: redirected.transport) == nil)
        #expect(redirected.paths == ["/", "/favicon.ico"])

        let truncated = Stub(routes: ["/favicon.ico": Fetcher.Response(status: 200, contentType: "image/png",
                                                                       body: image(32, 32, red: 255), truncated: true)])
        #expect(await Fetcher.fetch(from: URL(string: "https://example.com")!, resolver: truncated.resolver, transport: truncated.transport) == nil)
    }

    @Test func boundsNumberOfIconAttempts() async {
        let links = (1...10).map { #"<link rel="icon" href="/i\#($0).png" sizes="\#(32 + $0)x\#(32 + $0)">"# }.joined()
        let stub = Stub(routes: ["/": html(links)])
        #expect(await Fetcher.fetch(from: URL(string: "https://example.com")!, resolver: stub.resolver, transport: stub.transport) == nil)
        #expect(stub.paths.count == 1 + Fetcher.maxIconAttempts + 1)
        #expect(stub.paths.last == "/favicon.ico")
    }

    @Test func refusesNonPublicResolutionWithoutAnyRequest() async {
        for addresses in [["10.0.0.5"], ["127.0.0.1"], ["93.184.216.34", "192.168.1.1"], ["::1"], ["fe80::1"], []] {
            let stub = Stub(routes: ["/favicon.ico": png(image(32, 32, red: 255))], addresses: addresses)
            #expect(await Fetcher.fetch(from: URL(string: "https://rebind.example.com")!,
                                        resolver: stub.resolver, transport: stub.transport) == nil)
            #expect(stub.paths.isEmpty, "解析到 \(addresses) 时不得发请求")
        }
    }

    @Test func rejectsInvalidInputBeforeResolvingOrRequesting() async {
        for text in ["http://example.com", "https://example.com:8443", "https://u:p@example.com", "https://localhost", "https://192.168.1.1"] {
            let stub = Stub(routes: ["/favicon.ico": png(image(32, 32, red: 255))])
            #expect(await Fetcher.fetch(from: URL(string: text)!, resolver: stub.resolver, transport: stub.transport) == nil)
            #expect(stub.resolved.isEmpty && stub.paths.isEmpty, "\(text) 不应触发解析或请求")
        }
    }
}

// MARK: - 测试辅助

private func ip(_ text: String) -> ProviderIconFetcher.IPAddress {
    var buffer = [UInt8](repeating: 0, count: 16)
    if inet_pton(AF_INET, text, &buffer) == 1 { return .init(bytes: Array(buffer.prefix(4))) }
    precondition(inet_pton(AF_INET6, text, &buffer) == 1, "bad ip \(text)")
    return .init(bytes: buffer)
}

private func raw(_ text: String) -> Data { Data(text.utf8) }

private func html(_ links: String) -> ProviderIconFetcher.Response {
    .init(status: 200, contentType: "text/html; charset=utf-8",
          body: Data("<html><head>\(links)</head><body></body></html>".utf8), truncated: false)
}

private func png(_ data: Data) -> ProviderIconFetcher.Response {
    .init(status: 200, contentType: "image/png", body: data, truncated: false)
}

/// 记录请求并按路径回放响应；缺失路径返回 404。
private final class Stub: @unchecked Sendable {
    private let lock = NSLock()
    private let routes: [String: ProviderIconFetcher.Response]
    private let addresses: [String]
    private var _requests: [ProviderIconFetcher.Request] = []
    private var _resolved: [String] = []

    init(routes: [String: ProviderIconFetcher.Response], addresses: [String] = ["93.184.216.34", "2606:4700:4700::1111"]) {
        self.routes = routes
        self.addresses = addresses
    }

    var requests: [ProviderIconFetcher.Request] { lock.lock(); defer { lock.unlock() }; return _requests }
    var paths: [String] { requests.map(\.path) }
    var resolved: [String] { lock.lock(); defer { lock.unlock() }; return _resolved }

    // 加锁放在同步方法里，避免在 async 闭包内直接调用 NSLock。
    private func record(host: String) { lock.lock(); _resolved.append(host); lock.unlock() }
    private func record(request: ProviderIconFetcher.Request) { lock.lock(); _requests.append(request); lock.unlock() }

    var resolver: ProviderIconFetcher.Resolver {
        { [self] host in
            record(host: host)
            return addresses.map(ip)
        }
    }

    var transport: ProviderIconFetcher.Transport {
        { [self] request in
            record(request: request)
            return routes[request.path] ?? .init(status: 404, contentType: "text/plain", body: Data(), truncated: false)
        }
    }
}

private func image(_ w: Int, _ h: Int, red: UInt8 = 0, green: UInt8 = 0, blue: UInt8 = 0, type: String = "public.png") -> Data {
    let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(red: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: w, height: h))
    let output = NSMutableData()
    let destination = CGImageDestinationCreateWithData(output, type as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    let finalized = CGImageDestinationFinalize(destination)
    precondition(finalized)
    return output as Data
}

/// 手工拼 ICO（每帧内嵌 PNG）。
private func makeICO(_ frames: [Data]) -> Data {
    func le(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8((v >> (8 * $0)) & 0xFF) } }
    var out = Data([0, 0, 1, 0] + le(frames.count, 2))
    var offset = 6 + 16 * frames.count
    for frame in frames {
        let (w, h) = size(of: frame) ?? (0, 0)
        out.append(contentsOf: [UInt8(w % 256), UInt8(h % 256), 0, 0] + le(1, 2) + le(32, 2) + le(frame.count, 4) + le(offset, 4))
        offset += frame.count
    }
    frames.forEach { out.append($0) }
    return out
}

private func size(of data: Data) -> (Int, Int)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
    return (w, h)
}

private func pixel(_ data: Data, _ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let base = context.data else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let p = base.assumingMemoryBound(to: UInt8.self) + (y * image.width + x) * 4  // 缓冲区首行即图像顶行
    return (p[0], p[1], p[2], p[3])
}
