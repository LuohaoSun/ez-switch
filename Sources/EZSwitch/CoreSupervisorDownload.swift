import Foundation

// 外部包下载。管理器在调用前已校验 https + host 白名单 + SHA-256 格式；
// 下载完成后还会再校验 SHA-256、Mach-O、代码签名和 `--version`，下载器本身不被信任。

protocol CoreDownloading: Sendable {
    /// 把 `url` 的内容写入 `destination`（目录由调用方创建，位于私有 staging 内）。
    func download(from url: URL, allowedHosts: Set<String>, to destination: URL, maxBytes: Int64) async throws
}

struct URLSessionCoreDownloader: CoreDownloading {
    func download(from url: URL, allowedHosts: Set<String>, to destination: URL, maxBytes: Int64) async throws {
        guard CoreRemotePolicy.isAllowed(url, allowedHosts: allowedHosts) else {
            throw CoreSupervisorError.remoteRejected("下载地址不在白名单内")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue("EZSwitch-CoreUpdater", forHTTPHeaderField: "User-Agent")
        let guardDelegate = CoreRedirectGuard(allowedHosts: allowedHosts)
        let (temporary, response) = try await session.download(for: request, delegate: guardDelegate)
        defer { try? FileManager.default.removeItem(at: temporary) }

        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw CoreSupervisorError.downloadFailed("服务器返回了无效响应")
        }
        if let finalURL = http.url, !CoreRemotePolicy.isAllowed(finalURL, allowedHosts: allowedHosts) {
            throw CoreSupervisorError.remoteRejected("下载被重定向到白名单之外")
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: temporary.path)[.size] as? Int64) ?? 0
        guard size > 0, size <= maxBytes else {
            throw CoreSupervisorError.downloadFailed("文件大小超出限制")
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }
}

/// 重定向只能落在同样满足 https + 白名单的地址上。
private final class CoreRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let allowedHosts: Set<String>

    init(allowedHosts: Set<String>) { self.allowedHosts = allowedHosts }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        if let url = request.url, CoreRemotePolicy.isAllowed(url, allowedHosts: allowedHosts) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}
