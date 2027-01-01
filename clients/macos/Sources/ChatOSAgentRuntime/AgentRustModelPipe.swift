import Foundation

/// One request per child. Credentials only travel in the first stdin record.
/// The request body (including any file-backed attachments) contains no key.
struct AgentRustModelPipe: Sendable {
    let provider: String
    let baseURL: URL
    let apiKey: String
    let thinking: String?
    let threshold: Int?
    let capability: AgentModelCapabilitySnapshot

    static func enabled(_ provider: String?) -> Bool {
        guard let provider else { return false }
        // Older catalogs sometimes used vendor labels on a Responses gateway.
        // Only a transport key can select a native vendor endpoint.
        return ["auto_responses", "openai_responses", "responses_compatible", "openai_compatible",
                "chat_compatible", "deepseek_chat", "deepseek_responses",
                "kimi_chat", "kimi_responses", "glm_chat", "glm_responses", "anthropic_messages", "gemini_generate_content",
                "deepseek", "kimi", "glm"].contains(provider)
    }

    private struct Header: Encodable {
        let provider: String
        let base_url: String
        let api_key: String
        let thinking: String?
        let threshold: Int?
        let revision: String
        let window: Int
        let reserve: Int
        let estimator: String
        let tool_deltas: Bool
        let timeout_ms: Int
    }

    func send(_ request: AgentPreparedModelRequest, timeout: TimeInterval,
              onEvent: @escaping @Sendable (AgentModelStreamEvent) async -> Void) async throws -> Data {
        let environment = ProcessInfo.processInfo.environment
        let configured = environment["CHATOS_LOCAL_AGENT_HOST_PATH"].flatMap {
            $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil
        }
        let bundled = Bundle.main.url(forAuxiliaryExecutable: "chatos_local_agent_host")
        let sibling = Bundle.main.executableURL?.deletingLastPathComponent()
            .appendingPathComponent("chatos_local_agent_host")
        guard let executable = configured ?? bundled ?? sibling,
              FileManager.default.isExecutableFile(atPath: executable.path),
              timeout.isFinite, timeout > 0 else { throw AgentRuntimeError.modelConfigurationUnavailable }

        let header = Header(provider: provider, base_url: baseURL.absoluteString, api_key: apiKey,
                            thinking: thinking, threshold: threshold, revision: capability.revision,
                            window: capability.contextWindowTokens, reserve: capability.outputReserveTokens,
                            estimator: capability.protocolOverheadEstimatorID,
                            tool_deltas: AgentReplyControl.current != nil,
                            timeout_ms: max(1, Int(min(timeout, 7200) * 1000)))
        let credentials = try JSONEncoder().encode(header)
        let process = Process()
        let input = Pipe(), output = Pipe()
        process.executableURL = executable
        process.arguments = ["--model-request-stdio"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            try? output.fileHandleForReading.close()
        }
        return try await withTaskCancellationHandler {
            try await Task.detached {
                let writer = input.fileHandleForWriting
                defer { try? writer.close() }
                try writer.write(contentsOf: credentials)
                try writer.write(contentsOf: Data([10]))
                if let file = request.bodyFile {
                    let source = try FileHandle(forReadingFrom: file.url)
                    defer { try? source.close() }
                    while let chunk = try source.read(upToCount: 65536), !chunk.isEmpty {
                        try writer.write(contentsOf: chunk)
                    }
                } else if let data = request.request.httpBody {
                    try writer.write(contentsOf: data)
                }
            }.value
            // Finishing stdin only hands the request to Rust. Wait for the
            // provider's HTTP headers and count body bytes, not IPC JSON.
            for try await line in output.fileHandleForReading.bytes.lines {
                try Task.checkCancellation()
                let data = Data(line.utf8)
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw AgentRuntimeError.invalidResponse
                }
                if let error = object["error"] as? String {
                    switch error {
                    case "timeout": throw AgentRuntimeError.timeout
                    case "context_overflow": throw AgentRuntimeError.contextOverflow
                    case "retryable":
                        let ms = object["retry_after_ms"] as? Int
                        let seconds = ms.map { $0 / 1000 + ($0 % 1000 > 0 ? 1 : 0) }
                        throw AgentRuntimeError.retryableModelRequest(object["retry_kind"] as? String)
                            .respectingRetryAfter(seconds)
                    case "insufficient_quota": throw AgentRuntimeError.providerRejected("当前模型额度或余额不足。")
                    case "authentication_error": throw AgentRuntimeError.providerRejected("模型服务拒绝了请求，请检查凭证和访问权限。")
                    default: throw AgentRuntimeError.responsesFailed(error)
                    }
                }
                if object["headers"] as? Bool == true { await onEvent(.responseCreated) }
                if object["activity"] as? Bool == true {
                    await onEvent(.activity(bytes: object["bytes"] as? Int ?? 0))
                }
                if let delta = object["delta"] as? String { await onEvent(.textDelta(delta)) }
                if let delta = object["tool_delta"] as? [String: Any], let index = delta["index"] as? Int {
                    await onEvent(.toolCallDelta(index: index, id: nil, name: delta["name"] as? String,
                                                 argumentsDelta: delta["arguments"] as? String ?? ""))
                }
                if object["status"] as? String == "completed" { return data }
            }
            try Task.checkCancellation()
            throw AgentRuntimeError.responsesStreamMissingCompletion
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
