import ChatOSCore
import Foundation

public actor ChatOSAPIClient {
    public struct Configuration: Sendable {
        public var baseURL: URL
        public var clientSurface: String

        public init(
            baseURL: URL,
            clientSurface: String = "local-connector-desktop"
        ) {
            self.baseURL = baseURL
            self.clientSurface = clientSurface
        }
    }

    private let configuration: Configuration
    private let transport: any HTTPTransport
    private let credentialStore: (any CredentialStoring)?
    private let decoder: JSONDecoder
    private var accessToken: String?
    private var authenticationSessionID = UUID()
    private var authenticationRefresh: AuthenticationRefresh?

    private struct AuthenticationRefresh: Sendable {
        let id: UUID
        let rejectedAccessToken: String
        let authenticationSessionID: UUID
        let task: Task<HTTPResponse, Error>
    }

    private struct RefreshAccessTokenResponse: Decodable, Sendable {
        let token: String
    }

    public init(
        configuration: Configuration,
        accessToken: String? = nil,
        credentialStore: (any CredentialStoring)? = nil,
        transport: any HTTPTransport = URLSessionHTTPTransport()
    ) {
        self.configuration = configuration
        self.accessToken = accessToken?.trimmedNonEmpty
        self.credentialStore = credentialStore
        self.transport = transport
        self.decoder = JSONDecoder()
    }

    public func setAccessToken(_ token: String?) async throws {
        authenticationSessionID = UUID()
        authenticationRefresh = nil
        accessToken = token?.trimmedNonEmpty
        if let accessToken {
            try await credentialStore?.saveAccessToken(accessToken)
        } else {
            try await credentialStore?.deleteAccessToken()
        }
    }

    public func currentAccessToken() -> String? {
        accessToken
    }

    func currentAuthenticationSessionID() throws -> UUID {
        guard accessToken != nil else { throw ChatOSAPIError.unauthorized }
        return authenticationSessionID
    }

    enum Service { case userService, memoryEngine, localConnector }

    public func deviceHistory(owner: String, cursor: Data?) async throws -> Data {
        guard DeviceMemoryMode.enabled else { throw ChatOSAPIError.invalidResponse }
        let session = try currentAuthenticationSessionID()
        var payload: [String: Any] = ["owner": owner]
        if let cursor { payload["cursor"] = try JSONSerialization.jsonObject(with: cursor) }
        let reply: JSONValue = try await request(
            "/device-history", method: "POST", body: JSONSerialization.data(withJSONObject: payload),
            service: .memoryEngine, expectedAuthenticationSessionID: session
        )
        return try JSONEncoder().encode(reply)
    }

    /// Only the signed, ciphertext-only Host packet crosses the network.
    public func exchangeDeviceMemory(packet: String) async throws -> Data {
        guard DeviceMemoryMode.enabled, packet.utf8.count <= 14 * 1_024 * 1_024 else {
            throw ChatOSAPIError.invalidResponse
        }
        let session = try currentAuthenticationSessionID()
        let reply: JSONValue = try await request(
            "/device-sync", method: "POST", body: Data(packet.utf8),
            service: .memoryEngine, expectedAuthenticationSessionID: session
        )
        return try JSONEncoder().encode(reply)
    }

    func request<Response: Decodable & Sendable>(
        _ endpoint: String,
        method: String = "GET",
        body: Data? = nil,
        additionalHeaders: [String: String] = [:],
        timeoutInterval: TimeInterval? = nil,
        service: Service,
        expectedAuthenticationSessionID: UUID? = nil,
        allowAuthenticationRecovery: Bool = true
    ) async throws -> Response {
        if let expectedAuthenticationSessionID {
            guard accessToken != nil, expectedAuthenticationSessionID == authenticationSessionID else { throw ChatOSAPIError.unauthorized }
        }
        guard let url = makeURL(endpoint: endpoint, service: service) else {
            throw ChatOSAPIError.invalidEndpoint
        }

        let requestAccessToken = accessToken
        let requestAuthenticationSessionID = authenticationSessionID
        var headers = [
            "Accept": "application/json",
            "Content-Type": "application/json",
            "X-Chatos-Client-Surface": configuration.clientSurface,
        ]
        if let requestAccessToken {
            headers["Authorization"] = "Bearer \(requestAccessToken)"
        }
        additionalHeaders.forEach { headers[$0] = $1 }

        let syncPacket = service == .memoryEngine && endpoint == "/device-sync"
        let responseLimit = (syncPacket ? 14 : 8) * 1_024 * 1_024
        let response = try await transport.send(
            HTTPRequest(
                url: url,
                method: method,
                headers: headers,
                body: body,
                timeoutInterval: timeoutInterval,
                maximumResponseBytes: responseLimit
            )
        )
        if let expectedAuthenticationSessionID, expectedAuthenticationSessionID != authenticationSessionID {
            throw ChatOSAPIError.unauthorized
        }
        if response.statusCode == 401 {
            if allowAuthenticationRecovery,
               let requestAccessToken,
               try await refreshAuthenticationIfPossible(
                   rejectedAccessToken: requestAccessToken,
                   requestAuthenticationSessionID: requestAuthenticationSessionID
               ) {
                return try await request(
                    endpoint,
                    method: method,
                    body: body,
                    additionalHeaders: additionalHeaders,
                    timeoutInterval: timeoutInterval,
                    service: service,
                    expectedAuthenticationSessionID: expectedAuthenticationSessionID,
                    allowAuthenticationRecovery: false
                )
            }
            // Only the user service is authoritative for the desktop login session. Memory is an
            // optional downstream service and can reject a request because of its own rollout,
            // scope, or transient authentication state. Treating that response as a global
            // logout deletes a still-valid user credential and signs the whole app out.
            if service == .userService,
               let requestAccessToken,
               accessToken == requestAccessToken,
               authenticationSessionID == requestAuthenticationSessionID {
                accessToken = nil
                authenticationSessionID = UUID()
                try? await credentialStore?.deleteAccessToken()
                NotificationCenter.default.post(
                    name: .chatOSAuthenticationDidExpire,
                    object: nil
                )
            }
            throw ChatOSAPIError.unauthorized
        }
        if let refreshedToken = response.headers["x-access-token"]?.trimmedNonEmpty,
           accessToken == requestAccessToken,
           authenticationSessionID == requestAuthenticationSessionID {
            accessToken = refreshedToken
            try await credentialStore?.saveAccessToken(refreshedToken)
        }
        guard (200..<300).contains(response.statusCode) else {
            let payload = APIErrorPayload.decode(
                response.body,
                statusCode: response.statusCode
            )
            if payload.code != nil || payload.challengePrompt != nil {
                throw ChatOSAPIError.serverDetail(
                    statusCode: response.statusCode,
                    message: payload.resolvedMessage,
                    code: payload.code,
                    challengePrompt: payload.challengePrompt
                )
            }
            throw ChatOSAPIError.server(
                statusCode: response.statusCode,
                message: payload.resolvedMessage
            )
        }

        if service == .memoryEngine, response.body.count > responseLimit { throw ChatOSAPIError.invalidResponse }

        do {
            if response.body.isEmpty, Response.self == EmptyResponse.self,
               let empty = EmptyResponse() as? Response {
                return empty
            }
            return try decoder.decode(Response.self, from: response.body)
        } catch {
            throw ChatOSAPIError.decoding(error.localizedDescription)
        }
    }

    /// A Memory 401 may mean that the short-lived User Service JWT expired while the desktop app
    /// remained open. Refresh through the authoritative User Service once, share that operation
    /// across concurrent failures, and then retry the original request exactly once.
    private func refreshAuthenticationIfPossible(
        rejectedAccessToken: String,
        requestAuthenticationSessionID: UUID
    ) async throws -> Bool {
        guard authenticationSessionID == requestAuthenticationSessionID else { return false }
        guard accessToken == rejectedAccessToken else {
            return accessToken != nil
        }
        guard let url = makeURL(endpoint: "/auth/refresh", service: .userService) else {
            throw ChatOSAPIError.invalidEndpoint
        }

        let operation: AuthenticationRefresh
        if let active = authenticationRefresh,
           active.rejectedAccessToken == rejectedAccessToken,
           active.authenticationSessionID == requestAuthenticationSessionID {
            operation = active
        } else {
            let transport = self.transport
            let refreshRequest = HTTPRequest(
                url: url,
                method: "POST",
                headers: [
                    "Accept": "application/json",
                    "Content-Type": "application/json",
                    "X-Chatos-Client-Surface": configuration.clientSurface,
                    "Authorization": "Bearer \(rejectedAccessToken)",
                ],
                timeoutInterval: 30,
                maximumResponseBytes: 64 * 1_024
            )
            operation = AuthenticationRefresh(
                id: UUID(),
                rejectedAccessToken: rejectedAccessToken,
                authenticationSessionID: requestAuthenticationSessionID,
                task: Task { try await transport.send(refreshRequest) }
            )
            authenticationRefresh = operation
        }

        let response: HTTPResponse
        do {
            response = try await operation.task.value
        } catch {
            if authenticationRefresh?.id == operation.id { authenticationRefresh = nil }
            throw error
        }
        if authenticationRefresh?.id == operation.id { authenticationRefresh = nil }

        // Login/logout may have happened while the refresh request was in flight. Never let an old
        // response overwrite or expire the newer authentication session.
        guard authenticationSessionID == requestAuthenticationSessionID else { return false }
        guard accessToken == rejectedAccessToken else { return accessToken != nil }
        if response.statusCode == 401 {
            accessToken = nil
            authenticationSessionID = UUID()
            try? await credentialStore?.deleteAccessToken()
            NotificationCenter.default.post(name: .chatOSAuthenticationDidExpire, object: nil)
            throw ChatOSAPIError.unauthorized
        }
        guard (200..<300).contains(response.statusCode) else {
            let payload = APIErrorPayload.decode(response.body, statusCode: response.statusCode)
            throw ChatOSAPIError.server(
                statusCode: response.statusCode,
                message: payload.resolvedMessage
            )
        }
        let refreshed: RefreshAccessTokenResponse
        do {
            refreshed = try decoder.decode(RefreshAccessTokenResponse.self, from: response.body)
        } catch {
            throw ChatOSAPIError.decoding(error.localizedDescription)
        }
        guard let token = refreshed.token.trimmedNonEmpty else {
            throw ChatOSAPIError.invalidResponse
        }
        accessToken = token
        try await credentialStore?.saveAccessToken(token)
        return true
    }

    func requestVoid(
        _ endpoint: String,
        method: String,
        service: Service
    ) async throws {
        let _: EmptyResponse = try await request(endpoint, method: method, service: service)
    }

    private func makeURL(endpoint: String, service: Service) -> URL? {
        guard var components = URLComponents(
            url: configuration.baseURL,
            resolvingAgainstBaseURL: false
        ), components.query == nil, components.fragment == nil,
           components.user == nil, components.password == nil else { return nil }
        let prefix = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let servicePath = switch service {
        case .userService: "/api/user"
        case .memoryEngine: "/api/memory"
        case .localConnector: "/api/local"
        }
        components.path = (prefix.isEmpty ? "" : "/" + prefix) + servicePath
        guard let baseURL = components.url else { return nil }
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanedEndpoint = endpoint.hasPrefix("/") ? endpoint : "/\(endpoint)"
        return URL(string: base + cleanedEndpoint)
    }
}

private struct EmptyResponse: Decodable, Sendable {}

private struct APIErrorPayload: Decodable {
    var message: String?
    var error: String?
    var detail: String?
    var code: String?
    var challengePrompt: String?

    enum CodingKeys: String, CodingKey {
        case message, error, detail, code
        case challengePrompt = "challenge_prompt"
    }

    var resolvedMessage: String {
        if let message { return message }
        if let error,
           error == "register via user_service failed"
            || error == "send register verification code via user_service failed",
           let detail {
            return detail
        }
        return error ?? detail ?? "Request failed"
    }

    static func decode(_ data: Data, statusCode: Int) -> Self {
        if let payload = try? JSONDecoder().decode(Self.self, from: data) {
            return payload
        }

        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let nested = object["error"] as? [String: Any] {
            return .init(
                message: nested["message"] as? String,
                error: nil,
                detail: nil,
                code: nested["code"] as? String,
                challengePrompt: nested["challenge_prompt"] as? String
            )
        }

        let rawText = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if rawText.localizedCaseInsensitiveContains("<html")
            || rawText.localizedCaseInsensitiveContains("<!doctype") {
            return .init(message: friendlyGatewayMessage(statusCode: statusCode))
        }
        return .init(message: rawText.isEmpty ? friendlyGatewayMessage(statusCode: statusCode) : rawText)
    }

    private static func friendlyGatewayMessage(statusCode: Int) -> String {
        switch statusCode {
        case 502:
            "服务网关暂时无法连接后端，请稍后重试。"
        case 503:
            "服务正在启动或暂时不可用，请稍后重试。"
        case 504:
            "服务响应超时，请稍后重试。"
        default:
            "服务器请求失败，请稍后重试。"
        }
    }
}

private extension String {
    var trimmedNonEmpty: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
