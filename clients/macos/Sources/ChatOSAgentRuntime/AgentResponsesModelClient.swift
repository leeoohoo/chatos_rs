import ChatOSModelCapabilities
import Foundation

/// Official OpenAI Responses adapter for native Agents.
///
/// The adapter uses OpenAI's stateless input-array chaining. Every successful
/// response carries its exact `response.output` into the next request, including
/// encrypted reasoning and compaction items.
public actor AgentResponsesModelClient: AgentModelClient {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)
    public typealias StreamTransport = @Sendable (URLRequest) async throws -> AgentHTTPStreamResponse
    private nonisolated let rust: AgentRustModelPipe?
    public nonisolated var usesServerSideCompaction: Bool {
        compactionThreshold != nil && (rust == nil || rust?.provider == "openai_responses" || rust?.provider == "auto_responses")
    }
    public nonisolated var usesRuntimeCompaction: Bool { rust != nil && !usesServerSideCompaction }
    public nonisolated var memoryCapabilitySnapshot: AgentModelCapabilitySnapshot? { capabilitySnapshot }

    private let endpoint: URL
    private let model: String
    private let apiKey: String
    private let thinking: String?
    private let maximumOutputTokens: Int?
    private let temperature: Double?
    private let promptCacheKey: String?
    private nonisolated let compactionThreshold: Int?
    private nonisolated let capabilitySnapshot: AgentModelCapabilitySnapshot?
    private let httpTransport: AgentModelHTTPTransport
    fileprivate struct ParsedResponse {
        let id: String
        let message: AgentMessage
    }

    public init(
        baseURL: URL, model: String, apiKey: String, thinking: String? = nil,
        maximumOutputTokens: Int? = nil, temperature: Double? = nil,
        promptCacheKey: String? = nil,
        compactionThreshold: Int? = nil,
        capabilitySnapshot: AgentModelCapabilitySnapshot? = nil,
        provider: String? = nil,
        transport: Transport? = nil,
        streamTransport: StreamTransport? = nil
    ) throws {
        guard ["http", "https"].contains(baseURL.scheme?.lowercased() ?? ""),
              baseURL.host != nil, baseURL.user == nil, baseURL.password == nil,
              !apiKey.isEmpty, !model.isEmpty,
              compactionThreshold.map({ $0 > 0 }) ?? true else {
            throw AgentRuntimeError.invalidResponse
        }
        if AgentRustModelPipe.enabled(provider), let provider {
            guard let capabilitySnapshot else { throw AgentRuntimeError.modelConfigurationUnavailable }
            self.rust = AgentRustModelPipe(provider: provider, baseURL: baseURL, apiKey: apiKey,
                thinking: thinking, threshold: compactionThreshold, capability: capabilitySnapshot)
        } else {
            self.rust = nil
        }
        var endpoint = baseURL
        if endpoint.path.hasSuffix("/chat/completions") {
            endpoint.deleteLastPathComponent()
            endpoint.deleteLastPathComponent()
        } else if endpoint.path.hasSuffix("/responses") {
            endpoint.deleteLastPathComponent()
        }
        endpoint.appendPathComponent("responses")
        self.endpoint = endpoint
        self.model = model
        self.apiKey = apiKey
        self.thinking = thinking
        self.maximumOutputTokens = maximumOutputTokens
        self.temperature = temperature
        self.promptCacheKey = promptCacheKey?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty
        self.compactionThreshold = compactionThreshold
        self.capabilitySnapshot = capabilitySnapshot
        self.httpTransport = AgentModelHTTPTransport(data: transport, stream: streamTransport)
    }

    public nonisolated static func shouldUse(
        provider: String?, baseURL: URL
    ) -> Bool {
        _ = provider
        return ["http", "https"].contains(baseURL.scheme?.lowercased() ?? "")
            && baseURL.host != nil && baseURL.user == nil && baseURL.password == nil
    }

    public func complete(
        messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval
    ) async throws -> AgentMessage {
        let prepared = try request(
            messages: messages,
            tools: tools,
            timeout: timeout,
            stream: false
        )
        defer { prepared.bodyFile?.removeIfNeeded() }
        if let rust {
            let data = try await rust.send(prepared, timeout: timeout) { _ in }
            return try Self.decodeResponse(data).message
        }
        let (data, status) = try await httpTransport.send(
            prepared.request,
            bodyFile: prepared.bodyFile
        )
        try validate(status: status, errorBody: data)
        return try Self.decodeResponse(data).message
    }

    public func stream(
        messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval,
        onEvent: @escaping @Sendable (AgentModelStreamEvent) async -> Void
    ) async throws -> AgentMessage {
        let prepared = try request(
            messages: messages,
            tools: tools,
            timeout: timeout,
            stream: true
        )
        defer { prepared.bodyFile?.removeIfNeeded() }
        if let rust {
            let data = try await rust.send(prepared, timeout: timeout, onEvent: onEvent)
            let message = try Self.decodeResponse(data).message
            for (index, call) in message.toolCalls.enumerated() where AgentReplyControl.current == nil {
                await onEvent(.toolCallDelta(index: index, id: call.id, name: call.name, argumentsDelta: call.arguments))
            }
            await onEvent(.completed)
            return message
        }
        let response = try await httpTransport.openStream(
            prepared.request,
            bodyFile: prepared.bodyFile
        )
        await onEvent(.responseCreated)
        if !(200..<300).contains(response.statusCode) {
            var body = Data()
            for try await chunk in response.body {
                await onEvent(.activity(bytes: chunk.count))
                guard body.count + chunk.count <= 2 * 1_024 * 1_024 else {
                    throw AgentRuntimeError.invalidResponse
                }
                body.append(chunk)
            }
            try validate(status: response.statusCode, errorBody: body)
        }
        if let contentType = response.headers["content-type"]?.lowercased(),
           !contentType.contains("text/event-stream") {
            throw AgentRuntimeError.responsesStreamUnexpectedContentType
        }

        var parser = ResponsesSSEParser()
        for try await chunk in response.body {
            try Task.checkCancellation()
            await onEvent(.activity(bytes: chunk.count))
            for event in try parser.append(chunk) { await onEvent(event) }
        }
        let parsed = try parser.finish()
        await onEvent(.completed)
        return parsed.message
    }

    private func request(
        messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval,
        stream: Bool
    ) throws -> AgentPreparedModelRequest {
        var sources: [AgentModelRequestBodyFileWriter.Source] = []
        var payload: [String: Any] = [
            "model": model,
            "input": try Self.inputItems(messages, sources: &sources,
                                         hoistsSystem: rust?.provider == "anthropic_messages" || rust?.provider == "gemini_generate_content"),
            "stream": stream,
            "store": false,
        ]
        if let promptCacheKey { payload["prompt_cache_key"] = promptCacheKey }
        if let compactionThreshold, usesServerSideCompaction {
            payload["context_management"] = [[
                "type": "compaction",
                "compact_threshold": compactionThreshold,
            ]]
        }
        if !tools.isEmpty {
            payload["tools"] = try tools.map(Self.responseTool)
        }
        if let maximumOutputTokens { payload["max_output_tokens"] = maximumOutputTokens }
        if let temperature { payload["temperature"] = temperature }
        if let effort = ModelReasoningCapabilities.requestEffort(model: model, selected: thinking) {
            payload["reasoning"] = ["effort": effort]
            payload["include"] = ["reasoning.encrypted_content"]
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(stream ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        if sources.isEmpty {
            request.httpBody = try JSONSerialization.data(withJSONObject: payload)
            return .init(request: request, bodyFile: nil)
        }
        let bodyFile = try AgentModelRequestBodyFileWriter.write(
            payload: payload,
            sources: sources
        )
        request.setValue(String(bodyFile.byteCount), forHTTPHeaderField: "Content-Length")
        return .init(request: request, bodyFile: bodyFile)
    }

    private static func inputItems(
        _ messages: [AgentMessage],
        sources: inout [AgentModelRequestBodyFileWriter.Source], hoistsSystem: Bool
    ) throws -> [[String: Any]] {
        // Stop at the newest compaction before reading older text attachments or
        // registering binary sources whose placeholders would be discarded.
        var items: [[String: Any]] = []
        history: for message in messages.reversed() {
            switch message.role {
            case .system, .user:
                if message.attachmentItems.isEmpty {
                    // These native transports merge system messages at the front.
                    // Keep per-turn facts at the tail without changing static instructions.
                    let tail = hoistsSystem && message.role == .system && (message.content.hasPrefix(AgentMessage.previousTurnMarker)
                        || message.content.hasPrefix(AgentMessage.voiceFactsMarker))
                    items.append(["role": tail ? "user" : message.role.rawValue, "content": message.content])
                } else {
                    items.append([
                        "role": message.role.rawValue,
                        "content": try inputContent(message, sources: &sources),
                    ])
                }
            case .assistant:
                if let raw = message.responseOutputJSON {
                    guard let output = try JSONSerialization.jsonObject(with: raw) as? [[String: Any]] else {
                        throw AgentRuntimeError.invalidResponse
                    }
                    for item in output.reversed() {
                        if item["type"] as? String == "chatos_compacted_input" {
                            guard let effective = item["items"] as? [[String: Any]], !effective.isEmpty else {
                                throw AgentRuntimeError.invalidResponse
                            }
                            items.append(contentsOf: effective.reversed())
                            break history
                        }
                        items.append(item)
                        if item["type"] as? String == "compaction" { break history }
                    }
                } else {
                    for call in message.toolCalls.reversed() {
                        items.append([
                            "type": "function_call",
                            "call_id": call.id,
                            "name": call.name,
                            "arguments": call.arguments,
                        ])
                    }
                    if !message.content.isEmpty {
                        items.append(["role": "assistant", "content": message.content])
                    }
                }
            case .tool:
                guard let callID = message.toolCallID, !callID.isEmpty else {
                    throw AgentRuntimeError.invalidResponse
                }
                items.append([
                    "type": "function_call_output",
                    "call_id": callID,
                    "output": message.content,
                ])
            }
        }
        guard !items.isEmpty else { throw AgentRuntimeError.invalidResponse }
        items.reverse()
        return items
    }

    private static func inputContent(
        _ message: AgentMessage,
        sources: inout [AgentModelRequestBodyFileWriter.Source]
    ) throws -> [[String: Any]] {
        var content: [[String: Any]] = []
        if !message.content.isEmpty {
            content.append(["type": "input_text", "text": message.content])
        }
        for attachment in message.attachmentItems {
            switch attachment.kind {
            case .image:
                let placeholder = "chatos-agent-source-\(UUID().uuidString.lowercased())"
                sources.append(.init(
                    placeholder: placeholder,
                    url: attachment.localFileURL,
                    mimeType: attachment.mimeType
                ))
                content.append([
                    "type": "input_image",
                    "image_url": placeholder,
                    "detail": "auto",
                ])
            case .file where attachment.mimeType == "application/pdf":
                let placeholder = "chatos-agent-source-\(UUID().uuidString.lowercased())"
                sources.append(.init(
                    placeholder: placeholder,
                    url: attachment.localFileURL,
                    mimeType: attachment.mimeType
                ))
                content.append([
                    "type": "input_file",
                    "filename": attachment.name,
                    "file_data": placeholder,
                ])
            case .file, .audio:
                if let preview = try AgentAttachmentDataLoader.textPreview(
                    attachment.localFileURL
                ) {
                    content.append([
                        "type": "input_text",
                        "text": "<attachment name=\"\(attachment.name)\" mime_type=\"\(attachment.mimeType)\">\n\(boundedText(preview))\n</attachment>",
                    ])
                } else {
                    content.append([
                        "type": "input_text",
                        "text": "[附件：\(attachment.name)，类型 \(attachment.mimeType)。需要时通过 Relay 的附件读取工具处理。]",
                    ])
                }
            }
        }
        return content
    }

    private static func boundedText(_ preview: AgentAttachmentDataLoader.TextPreview) -> String {
        preview.isTruncated
            ? preview.text + "\n[附件内容已截断；可通过 Relay 分段读取]"
            : preview.text
    }

    private static func hasOptionalArguments(_ value: Any?) -> Bool {
        guard let schema = value as? [String: Any] else { return false }
        if let properties = schema["properties"] as? [String: Any] {
            let required = Set(schema["required"] as? [String] ?? [])
            if properties.contains(where: { !required.contains($0.key) || hasOptionalArguments($0.value) }) {
                return true
            }
        }
        return hasOptionalArguments(schema["items"])
    }

    private static func responseTool(_ tool: AgentToolDefinition) throws -> [String: Any] {
        var result: [String: Any] = [
            "type": "function",
            "name": tool.name,
            "description": tool.description,
            "parameters": try JSONSerialization.jsonObject(with: tool.modelSchema ?? tool.schema),
        ]
        // Responses may otherwise promote optional defaults to required arguments.
        if tool.modelSchema != nil || hasOptionalArguments(result["parameters"]) { result["strict"] = false }
        return result
    }

    private static func decodeResponse(_ data: Data) throws -> ParsedResponse {
        guard data.count <= 2 * 1_024 * 1_024,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AgentRuntimeError.invalidResponse
        }
        return try decodeResponse(root)
    }

    fileprivate static func decodeResponse(_ root: [String: Any]) throws -> ParsedResponse {
        let status = root["status"] as? String
        if status == "incomplete" {
            let details = root["incomplete_details"] as? [String: Any]
            throw AgentRuntimeError.responsesIncomplete(
                safeProtocolToken(details?["reason"], fallback: "unknown")
            )
        }
        if status == "failed" {
            throw AgentRuntimeError.responsesFailed(responseErrorCode(root))
        }
        guard let id = root["id"] as? String, !id.isEmpty,
              (status ?? "completed") == "completed",
              let output = root["output"] as? [[String: Any]] else {
            throw AgentRuntimeError.invalidResponsesEnvelope
        }
        var content = ""
        var calls: [AgentToolCall] = []
        for item in output {
            switch item["type"] as? String {
            case "message":
                for part in item["content"] as? [[String: Any]] ?? [] {
                    if ["output_text", "text"].contains(part["type"] as? String ?? ""),
                       let text = part["text"] as? String {
                        content += text
                    }
                }
            case "function_call":
                guard let callID = (item["call_id"] as? String) ?? (item["id"] as? String),
                      !callID.isEmpty,
                      let name = item["name"] as? String, !name.isEmpty,
                      let arguments = item["arguments"] as? String else {
                    throw AgentRuntimeError.invalidResponsesFunctionCall
                }
                calls.append(.init(id: callID, name: name, arguments: arguments))
            default:
                continue // reasoning and encrypted compaction items are provider-owned state.
            }
        }
        let outputJSON = try JSONSerialization.data(withJSONObject: output)
        let usage = decodeUsage(root["usage"] as? [String: Any])
        return .init(id: id, message: .init(
            role: .assistant, content: content, toolCalls: calls,
            responseOutputJSON: outputJSON, usage: usage
        ))
    }

    fileprivate static func safeProtocolToken(_ value: Any?, fallback: String) -> String {
        guard let value = value as? String, !value.isEmpty, value.count <= 80,
              value.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-")).contains($0)
              }) else { return fallback }
        return value
    }

    fileprivate static func responseErrorCode(_ event: [String: Any]) -> String {
        let error = event["error"] as? [String: Any]
        return [event["code"], error?["code"], error?["type"]].lazy
            .map { safeProtocolToken($0, fallback: "unknown") }
            .first { $0.lowercased() != "unknown" } ?? "unknown"
    }

    private func validate(status: Int, errorBody data: Data) throws {
        guard !(200..<300).contains(status) else { return }
        if data.count <= 2 * 1_024 * 1_024,
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = root["error"] as? [String: Any] {
            let code = (error["code"] as? String ?? "").lowercased()
            let type = (error["type"] as? String ?? "").lowercased()
            if [code, type].contains(where: {
                $0 == "context_length_exceeded" || $0 == "context_window_exceeded"
            }) {
                throw AgentRuntimeError.contextOverflow
            }
        }
        throw AgentRuntimeError.provider(status)
    }

    private static func decodeUsage(_ usage: [String: Any]?) -> AgentUsage? {
        guard let usage else { return nil }
        let details = usage["input_tokens_details"] as? [String: Any]
        return AgentUsage(
            inputTokens: usage["input_tokens"] as? Int ?? 0,
            cachedTokens: details?["cached_tokens"] as? Int ?? 0,
            outputTokens: usage["output_tokens"] as? Int ?? 0,
            requests: 1
        )
    }

}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

private struct ResponsesSSEParser {
    private var buffer = Data()
    private var terminal: AgentResponsesModelClient.ParsedResponse?
    private var parsedEvents = 0

    mutating func append(_ data: Data) throws -> [AgentModelStreamEvent] {
        guard buffer.count + data.count <= 2 * 1_024 * 1_024 else {
            throw AgentRuntimeError.invalidResponse
        }
        buffer.append(data)
        var output: [AgentModelStreamEvent] = []
        while let delimiter = delimiterRange() {
            let packet = buffer.subdata(in: 0..<delimiter.lowerBound)
            buffer.removeSubrange(0..<delimiter.upperBound)
            output += try consume(packet)
        }
        return output
    }

    mutating func finish() throws -> AgentResponsesModelClient.ParsedResponse {
        if !buffer.isEmpty {
            _ = try consume(buffer)
            buffer.removeAll()
        }
        guard let terminal else { throw AgentRuntimeError.responsesStreamMissingCompletion }
        return terminal
    }

    private mutating func consume(_ packet: Data) throws -> [AgentModelStreamEvent] {
        let values = String(decoding: packet, as: UTF8.self)
            .split(whereSeparator: \Character.isNewline)
            .compactMap { line -> String? in
                let value = line.trimmingCharacters(in: .whitespaces)
                guard value.hasPrefix("data:") else { return nil }
                return String(value.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            }
        guard !values.isEmpty else { return [] }
        let dataText = values.joined(separator: "\n")
        if dataText == "[DONE]" { return [] }
        guard let data = dataText.data(using: .utf8),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = root["type"] as? String else {
            throw AgentRuntimeError.invalidResponsesEnvelope
        }
        parsedEvents += 1
        guard parsedEvents <= 100_000 else { throw AgentRuntimeError.invalidResponse }
        switch type {
        case "response.output_text.delta":
            guard let delta = root["delta"] as? String else { return [] }
            return delta.isEmpty ? [] : [.textDelta(delta)]
        case "response.output_item.added":
            guard let item = root["item"] as? [String: Any],
                  item["type"] as? String == "function_call" else { return [] }
            let index = root["output_index"] as? Int ?? 0
            return [.toolCallDelta(
                index: index,
                id: (item["call_id"] as? String) ?? (item["id"] as? String),
                name: item["name"] as? String,
                argumentsDelta: item["arguments"] as? String ?? ""
            )]
        case "response.function_call_arguments.delta":
            return [.toolCallDelta(
                index: root["output_index"] as? Int ?? 0,
                id: nil,
                name: nil,
                argumentsDelta: root["delta"] as? String ?? ""
            )]
        case "response.completed":
            guard let response = root["response"] as? [String: Any] else {
                throw AgentRuntimeError.invalidResponsesEnvelope
            }
            terminal = try AgentResponsesModelClient.decodeResponse(response)
            return []
        case "response.incomplete":
            let response = root["response"] as? [String: Any]
            let details = response?["incomplete_details"] as? [String: Any]
            throw AgentRuntimeError.responsesIncomplete(
                AgentResponsesModelClient.safeProtocolToken(
                    details?["reason"], fallback: "unknown"
                )
            )
        case "response.failed":
            let response = root["response"] as? [String: Any]
            throw AgentRuntimeError.responsesFailed(AgentResponsesModelClient.responseErrorCode(response ?? root))
        case "error":
            throw AgentRuntimeError.responsesStreamError(AgentResponsesModelClient.responseErrorCode(root))
        default:
            return []
        }
    }

    private func delimiterRange() -> Range<Data.Index>? {
        let lf = buffer.range(of: Data([10, 10]))
        let crlf = buffer.range(of: Data([13, 10, 13, 10]))
        switch (lf, crlf) {
        case let (.some(a), .some(b)): return a.lowerBound < b.lowerBound ? a : b
        case let (.some(a), .none): return a
        case let (.none, .some(b)): return b
        case (.none, .none): return nil
        }
    }
}
