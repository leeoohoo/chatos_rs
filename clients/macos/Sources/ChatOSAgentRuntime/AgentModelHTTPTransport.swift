import ChatOSNetworking
import Foundation

struct AgentModelHTTPTransport: Sendable {
    typealias DataTransport = @Sendable (URLRequest) async throws -> (Data, Int)
    typealias StreamTransport = @Sendable (URLRequest) async throws -> AgentHTTPStreamResponse
    private typealias FileTransport = @Sendable (
        URLRequest,
        AgentModelRequestBodyFile
    ) async throws -> (Data, Int)
    private typealias FileStreamTransport = @Sendable (
        URLRequest,
        AgentModelRequestBodyFile
    ) async throws -> AgentHTTPStreamResponse

    private let data: DataTransport
    private let stream: StreamTransport
    private let file: FileTransport
    private let fileStream: FileStreamTransport

    init(data override: DataTransport?, stream streamOverride: StreamTransport?) {
        let data: DataTransport = override ?? { request in
            let (data, response) = try await BoundedURLSessionDataLoader.load(
                request: request,
                maximumBytes: 2 * 1_024 * 1_024
            )
            guard let response = response as? HTTPURLResponse else {
                throw AgentRuntimeError.invalidResponse
            }
            return try Self.checked(data, response: response)
        }
        self.data = data
        self.file = if override == nil {
            AgentModelRequestBodyTransport.upload
        } else {
            { request, bodyFile in
                try await data(AgentModelRequestBodyTransport.materialize(
                    request: request,
                    bodyFile: bodyFile
                ))
            }
        }

        let stream = streamOverride ?? AgentURLSessionStream.open
        self.stream = stream
        self.fileStream = if streamOverride == nil {
            AgentModelRequestBodyTransport.stream
        } else {
            { request, bodyFile in
                try await stream(AgentModelRequestBodyTransport.materialize(
                    request: request,
                    bodyFile: bodyFile
                ))
            }
        }
    }

    func send(
        _ request: URLRequest,
        bodyFile: AgentModelRequestBodyFile?
    ) async throws -> Data {
        let result: (Data, Int)
        if let bodyFile { result = try await file(request, bodyFile) }
        else { result = try await data(request) }
        // Injected transports return only a status and body.
        try Self.validate(status: result.1, errorBody: result.0, retryAfter: nil)
        return result.0
    }

    func openStream(
        _ request: URLRequest,
        bodyFile: AgentModelRequestBodyFile?
    ) async throws -> AgentHTTPStreamResponse {
        if let bodyFile { return try await fileStream(request, bodyFile) }
        return try await stream(request)
    }

    static func checked(_ data: Data, response: HTTPURLResponse) throws -> (Data, Int) {
        if !(200..<300).contains(response.statusCode) {
            let delay = retryDelay(response.value(forHTTPHeaderField: "Retry-After"),
                                   date: response.value(forHTTPHeaderField: "Date"))
            try validate(status: response.statusCode, errorBody: data, retryAfter: delay)
        }
        return (data, response.statusCode)
    }

    static func validate(_ response: AgentHTTPStreamResponse,
                         onEvent: @escaping @Sendable (AgentModelStreamEvent) async -> Void) async throws {
        guard !(200..<300).contains(response.statusCode) else { return }
        try Task.checkCancellation()
        if [401, 402, 403].contains(response.statusCode) {
            // A broken response body must not turn a refusal into a network retry.
            try validate(status: response.statusCode, errorBody: Data(), retryAfter: nil)
        }
        func header(_ key: String) -> String? {
            response.headers.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
        }
        let limit = 2 * 1_024 * 1_024
        var body = Data()
        do {
            for try await chunk in response.body {
                try Task.checkCancellation()
                await onEvent(.activity(bytes: chunk.count))
                body.append(chunk.prefix(limit - body.count))
                if body.count >= limit { break }
            }
        } catch {
            // The server already refused this request. A truncated diagnostic
            // cannot invalidate the status or shorten the Retry-After interval.
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
        }
        try Task.checkCancellation()
        try validate(status: response.statusCode, errorBody: body,
                     retryAfter: retryDelay(header("Retry-After"), date: header("Date")))
    }

    static func retryDelay(_ value: String?, date: String?) -> Int? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if let seconds = Int(value), seconds >= 0 { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        guard let target = formatter.date(from: value) else { return nil }
        return max(0, Int(ceil(target.timeIntervalSince(date.flatMap(formatter.date) ?? Date()))))
    }

    private static func validate(status: Int, errorBody data: Data, retryAfter: Int?) throws {
        guard !(200..<300).contains(status) else { return }
        var fields = [String]()
        if data.count <= 2 * 1_024 * 1_024,
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let error = (root["error"] as? [String: Any]) ?? root
            fields = ["code", "type"].compactMap { (error[$0] as? String)?.lowercased() }
            if let text = (error["message"] as? String ?? root["error"] as? String)?.lowercased(),
               !text.contains("<html"), !text.contains("<!doctype html") {
                fields.append(text)
            }
        } else if let text = String(data: data.prefix(16_384), encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") {
            fields = [text.lowercased()]
        }
        let evidence = fields.joined(separator: " ")
        let quota = ["insufficient_quota", "quota_exceeded", "insufficient_balance", "insufficient quota",
                     "insufficient balance", "exceeded your current quota", "billing_hard_limit", "billing_not_active",
                     "credit balance", "余额不足", "额度不足"]
        let auth = ["invalid_api_key", "invalid api key", "incorrect api key", "authentication_error", "invalid token", "unauthorized"]
        if status == 401 || status == 403 || (status != 402 && auth.contains(where: evidence.contains)) {
            throw AgentRuntimeError.providerRejected("模型服务拒绝了请求（HTTP \(status)），请检查凭证和访问权限。")
        }
        if status == 402 || quota.contains(where: evidence.contains) {
            throw AgentRuntimeError.providerRejected("当前模型额度或余额不足（HTTP \(status)）。")
        }
        if fields.contains("context_length_exceeded") || fields.contains("context_window_exceeded") {
            throw AgentRuntimeError.contextOverflow
        }
        let error = safeProviderFailureDetail(status: status, evidence: evidence)
            .map { AgentRuntimeError.providerDetail(status, $0) } ?? .provider(status)
        throw error.respectingRetryAfter(retryAfter)
    }

    /// Provider bodies are untrusted and can echo request data, so only expose a bounded set of
    /// recognized operational categories instead of displaying the raw upstream message.
    private static func safeProviderFailureDetail(status: Int, evidence: String) -> String? {
        if evidence.contains("overloaded") || evidence.contains("server_is_overloaded") {
            if evidence.contains("auth_unavailable") || evidence.contains("no auth available") {
                return "中转服务暂时没有可用的上游授权；最后一个上游模型处于过载状态，请稍后重试。"
            }
            return "上游模型当前过载，请稍后重试。"
        }
        if evidence.contains("auth_unavailable") || evidence.contains("no auth available") {
            return "中转服务暂时没有可用的上游授权，请检查该模型的渠道状态。"
        }
        if status == 429 || evidence.contains("rate_limit") || evidence.contains("too many requests") {
            return "模型服务当前限流，请稍后重试。"
        }
        if AgentRuntimeError.unavailableHTTPStatuses.contains(status) {
            return "模型服务暂时不可用，请稍后重试。"
        }
        return nil
    }
}
