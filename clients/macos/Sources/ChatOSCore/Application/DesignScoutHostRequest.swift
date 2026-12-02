import Foundation

public enum DesignScoutHostRequest {
    public static func isPreviewGrant(_ url: URL) -> Bool {
        guard isLoopback(url), url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/.preview/") else { return false }
        let token = url.path.dropFirst("/.preview/".count)
        return token.utf8.count == 43 && token.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    public static func sameOrigin(_ left: URL, _ right: URL) -> Bool {
        left.scheme == right.scheme && left.host == right.host && left.port == right.port
            && left.user == nil && left.password == nil
    }

    public static func post(
        _ operation: String,
        body: Data,
        launch: LocalConnectorPluginApplicationLaunch
    ) async throws -> Data {
        guard launch.application.pluginID.caseInsensitiveCompare(NativeDesignScoutIdentity.pluginID) == .orderedSame,
              launch.application.componentKey == NativeDesignScoutIdentity.applicationKey,
              isLoopback(launch.url), let token = launch.authenticationToken, !token.isEmpty,
              let url = URL(string: "/api/design/" + operation, relativeTo: launch.url)?.absoluteURL,
              sameOrigin(url, launch.url) else {
            throw Failure(message: "Web Design Scout 的本地项目服务不可用。")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: LocalConnectorPluginApplicationLaunch.authenticationHeaderName)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard data.count <= 64_000, let http = response as? HTTPURLResponse,
              200..<300 ~= http.statusCode else {
            let reply = try? JSONDecoder().decode(ErrorReply.self, from: data)
            throw Failure(message: reply?.error.message ?? "Web Design Scout 无法验证当前设计，请刷新后重试。")
        }
        return data
    }

    private static func isLoopback(_ url: URL) -> Bool {
        url.scheme == "http" && url.host == "127.0.0.1" && url.port != nil
            && url.user == nil && url.password == nil
    }

    private struct ErrorReply: Decodable {
        struct Detail: Decodable { let message: String }
        let error: Detail
    }

    public struct Failure: LocalizedError {
        let message: String
        public var errorDescription: String? { message }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
