import Foundation

struct FallbackDiagnostics {
    static let bodyLimit = 64 * 1024

    // 不使用 localizedDescription 或 userInfo，它们可能包含请求 URL 和参数。
    static func transport(_ error: Error) -> String {
        let ns = error as NSError
        let code = "\(ns.domain)(\(ns.code))"
        guard ns.domain == NSURLErrorDomain else { return code }
        let message: String
        switch URLError.Code(rawValue: ns.code) {
        case .timedOut: message = "请求超时"
        case .cannotFindHost, .dnsLookupFailed: message = "无法解析服务器地址"
        case .cannotConnectToHost: message = "无法连接服务器"
        case .networkConnectionLost: message = "网络连接中断"
        case .notConnectedToInternet: message = "网络不可用"
        case .secureConnectionFailed: message = "无法建立安全连接"
        default: return code
        }
        return "\(message)（\(code)）"
    }

    static func readErrorBody(_ upstream: UpstreamResponse) async -> Data {
        await withTaskGroup(of: Data?.self) { group in
            group.addTask {
                var data = Data()
                do {
                    for try await chunk in upstream.body {
                        let count = min(chunk.readableBytes, bodyLimit - data.count)
                        if let bytes = chunk.getBytes(at: chunk.readerIndex, length: count) {
                            data.append(contentsOf: bytes)
                        }
                        if data.count == bodyLimit { break }
                    }
                } catch {}
                return data
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                return nil
            }
            for await result in group {
                group.cancelAll()
                // 超时时读取任务会结束迭代，仍可返回已经收到的部分。
                if let result { return result }
            }
            return Data()
        }
    }
}
