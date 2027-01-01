import Foundation
import XCTest
@testable import ChatOSAgentRuntime

final class AgentChatModelClientTests: XCTestCase {
    // scripts/verify_model_providers.py --swift supplies the loopback fixtures.
    func testNativeWorkerRenewsInactivityWindowWhileOnlyToolArgumentsStream() async throws {
        let client = try loopbackResponsesClient("slow-tool")
        let events = StreamEventCollector()
        let message = try await withAgentInactivityTimeout(seconds: 1) { markActivity in
            try await client.stream(messages: [.init(role: .user, content: "test")],
                                    tools: runtimeTestTools, timeout: 1) { event in
                markActivity()
                await events.append(event)
            }
        }
        XCTAssertEqual(message.toolCalls, [.init(id: "call", name: "work", arguments: #"{"step":1}"#)])
        let captured = await events.values
        XCTAssertEqual(captured.first, .responseCreated)
        XCTAssertEqual(captured.last, .completed)
        let sizes = captured.compactMap { event -> Int? in
            if case let .activity(bytes) = event { return bytes }
            return nil
        }
        XCTAssertGreaterThan(sizes.count, 2)
        XCTAssertGreaterThan(sizes.reduce(0, +), 1000)
    }

    func testNativeWorkerTimesOutOnSilenceAndReportsOnlyReceivedHeaders() async throws {
        for profile in ["silent-headers", "silent-tool"] {
            let client = try loopbackResponsesClient(profile)
            let events = StreamEventCollector()
            do {
                _ = try await client.stream(messages: [.init(role: .user, content: "test")],
                                            tools: runtimeTestTools, timeout: 0.5) { await events.append($0) }
                XCTFail("An unfinished tool must not become executable")
            } catch AgentRuntimeError.timeout {}
            let captured = await events.values
            if profile == "silent-headers" {
                XCTAssertTrue(captured.isEmpty)
            } else {
                XCTAssertEqual(captured.first, .responseCreated)
                XCTAssertTrue(captured.dropFirst().allSatisfy {
                    if case .activity = $0 { return true }
                    return false
                })
            }
        }
    }

    private func loopbackResponsesClient(_ profile: String) throws -> AgentResponsesModelClient {
        guard let port = ProcessInfo.processInfo.environment["CHATOS_TEST_MODEL_PORT"].flatMap(UInt16.init)
        else { throw XCTSkip("requires loopback model fixture") }
        let budget = try AgentModelCapabilitySnapshot(revision: "device-v2-0", contextWindowTokens: 0,
            outputReserveTokens: 0, protocolOverheadEstimatorID: "responses-json-v1", tokenizerID: nil)
        return try AgentResponsesModelClient(
            baseURL: XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/\(profile)")),
            model: "demo", apiKey: "mock-secret", capabilitySnapshot: budget, provider: "auto_responses"
        )
    }

    func testNativeWorkerResumesSignedToolCallsThroughRust() async throws {
        guard let port = ProcessInfo.processInfo.environment["CHATOS_TEST_MODEL_PORT"],
              let portNumber = UInt16(port) else { throw XCTSkip("requires loopback model fixture") }
        let budget = try AgentModelCapabilitySnapshot(revision: "device-v2-3000", contextWindowTokens: 3000,
            outputReserveTokens: 0, protocolOverheadEstimatorID: "json", tokenizerID: nil)
        for (profile, model) in [("anthropic_messages", "demo"), ("anthropic_messages", "claude-sonnet-4-6"),
                                 ("gemini_generate_content", "demo"), ("deepseek_chat", "demo")] {
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(portNumber)/\(profile)"))
            let config = try AgentWorkerModelTransportConfiguration.responses(.init(
                baseURL: url, model: model, apiKey: "mock-secret-\(profile)", thinking: nil,
                maximumOutputTokens: profile == "anthropic_messages" ? 12_345 : nil, temperature: nil,
                provider: profile, capability: budget))
            XCTAssertFalse(config.usesServerSideCompaction)
            let client = try config.makeModelClient()
            XCTAssertTrue(client.usesRuntimeCompaction)
            var history: [AgentMessage] = [.init(role: .user, content: "older"),
                .init(role: .assistant, content: String(repeating: "a", count: 9000)),
                .init(role: .user, content: "inspect")]
            let tools = [AgentToolDefinition(name: "read", description: "test", schema: Data(#"{"type":"object"}"#.utf8))]
            let first = try await client.complete(messages: history, tools: tools, timeout: 20)
            let transcript = try AgentMessage.memoryResponseOutput(XCTUnwrap(first.responseOutputJSON))
            let text = String(decoding: transcript, as: UTF8.self)
            XCTAssertFalse(text.contains("chatos_native"))
            XCTAssertFalse(text.contains("chatos_compacted_input"))
            XCTAssertFalse(text.contains("compaction"))
            XCTAssertTrue(text.contains("function_call"))
            let call = try XCTUnwrap(first.toolCalls.first)
            XCTAssertEqual(call.name, "read")
            history.append(first)
            history.append(.init(role: .tool, content: "file-result", toolCallID: call.id))
            let restored = try JSONDecoder().decode([AgentMessage].self, from: JSONEncoder().encode(history))
            let next = try config.makeModelClient()
            let last = try await next.stream(messages: restored, tools: tools, timeout: 20) { _ in }
            XCTAssertEqual(last.content, "ok")
        }
    }

    func testNativeWorkerPreservesSafeRetryCategoryInsteadOfInventingHTTPStatus() async throws {
        guard let port = ProcessInfo.processInfo.environment["CHATOS_TEST_MODEL_PORT"],
              let number = UInt16(port) else { throw XCTSkip("requires loopback model fixture") }
        let budget = try AgentModelCapabilitySnapshot(revision: "device-v2-3000", contextWindowTokens: 3000,
            outputReserveTokens: 0, protocolOverheadEstimatorID: "json", tokenizerID: nil)
        for (status, category) in [(429, "上游限流"), (500, "上游服务暂不可用"), (503, "上游服务暂不可用"),
                                   (520, "上游服务暂不可用"), (529, "上游服务暂不可用")] {
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(number)/error-\(status)"))
            let config = try AgentWorkerModelTransportConfiguration.responses(.init(
                baseURL: url, model: "demo", apiKey: "mock-secret", thinking: nil,
                maximumOutputTokens: nil, temperature: nil, provider: "openai_responses", capability: budget))
            do {
                _ = try await config.makeModelClient().complete(
                    messages: [.init(role: .user, content: "test")], tools: [], timeout: 5
                )
                XCTFail("Expected a transient model error")
            } catch let error as AgentRuntimeError {
                guard case .retryableModelRequest(let reason) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(reason, category)
                XCTAssertTrue(AgentRuntimeError.isTransient(error))
                XCTAssertFalse(error.localizedDescription.contains("private-provider-detail"))
            }
        }
    }

    func testNativeAndRustRequestsRespectCooldownAndRejectPermanentErrors() async throws {
        guard let port = ProcessInfo.processInfo.environment["CHATOS_TEST_MODEL_PORT"].flatMap(UInt16.init)
        else { throw XCTSkip("requires loopback model fixture") }
        for (profile, retryable, wait, reason) in [
            ("cooldown", true, 45 as Int?, "上游"), ("rate-page", true, nil, "限流"),
            ("auth-timeout", false, nil, "凭证"), ("quota", false, nil, "额度"),
        ] {
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/\(profile)"))
            let clients: [any AgentModelClient] = try [
                loopbackResponsesClient(profile),
                AgentChatModelClient(baseURL: url, model: "demo", apiKey: "mock-secret"),
                AgentResponsesModelClient(baseURL: url, model: "demo", apiKey: "mock-secret"),
            ]
            for client in clients {
                for stream in [true, false] {
                    let messages = [AgentMessage(role: .user, content: "test")]
                    let label = "\(profile) \(type(of: client)) stream=\(stream)"
                    do {
                        if stream {
                            _ = try await client.stream(messages: messages, tools: [], timeout: 5) { _ in }
                        } else {
                            _ = try await client.complete(messages: messages, tools: [], timeout: 5)
                        }
                        XCTFail("Expected a provider failure for \(label)")
                    } catch let error as AgentRuntimeError {
                        XCTAssertEqual(AgentRuntimeError.isTransient(error), retryable, label)
                        XCTAssertEqual(AgentRuntimeError.minimumRetryDelay(error), wait, label)
                        XCTAssertTrue(error.localizedDescription.contains(reason), "\(label) \(error)")
                        XCTAssertFalse(error.localizedDescription.contains("private-provider-detail"))
                    }
                }
            }
        }
    }

    func testRetryAfterUsesServerClockAndIgnoresInvalidHints() {
        let now = "Fri, 01 Jan 2027 12:00:00 GMT"
        XCTAssertEqual(AgentModelHTTPTransport.retryDelay("Fri, 01 Jan 2027 12:00:45 GMT", date: now), 45)
        XCTAssertEqual(AgentModelHTTPTransport.retryDelay(" 155 ", date: nil), 155)
        XCTAssertNil(AgentModelHTTPTransport.retryDelay("later", date: now))
        XCTAssertNil(AgentModelHTTPTransport.retryDelay("-1", date: now))
    }

    func testToolFreeRequestsDoNotAdvertiseToolCalling() async throws {
        let responses = try AgentResponsesModelClient(
            baseURL: URL(string: "https://api.openai.com/v1")!,
            model: "gpt-test",
            apiKey: "secret",
            transport: { request in
                let payload = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody))
                        as? [String: Any]
                )
                XCTAssertNil(payload["tools"])
                XCTAssertNil(payload["tool_choice"])
                return (Data(#"{"id":"resp","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"done"}]}]}"#.utf8), 200)
            }
        )
        _ = try await responses.complete(
            messages: [.init(role: .user, content: "translate")],
            tools: [],
            timeout: 20
        )

        let chat = try AgentChatModelClient(
            baseURL: URL(string: "https://model.example/v1")!,
            model: "gpt-test",
            apiKey: "secret",
            transport: { request in
                let payload = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody))
                        as? [String: Any]
                )
                XCTAssertNil(payload["tools"])
                XCTAssertNil(payload["tool_choice"])
                return (Data(#"{"choices":[{"finish_reason":"stop","message":{"content":"done"}}]}"#.utf8), 200)
            }
        )
        _ = try await chat.complete(
            messages: [.init(role: .user, content: "translate")],
            tools: [],
            timeout: 20
        )
    }

    func testTextAttachmentsUseBoundedPreviewInBothAdapters() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-model-text-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try Data(
            repeating: 0x61,
            count: AgentAttachmentDataLoader.maximumTextPreviewBytes + 256 * 1_024
        ).write(to: fileURL)
        let message = AgentMessage(
            role: .user,
            attachments: [.init(
                name: "notes.txt",
                mimeType: "text/plain",
                kind: .file,
                localFileURL: fileURL
            )]
        )

        let responses = try AgentResponsesModelClient(
            baseURL: URL(string: "https://api.openai.com/v1")!,
            model: "gpt-test",
            apiKey: "secret",
            transport: { request in
                let payload = try Self.body(request)
                let input = try XCTUnwrap(payload["input"] as? [[String: Any]])
                let content = try XCTUnwrap(input.first?["content"] as? [[String: Any]])
                let text = try XCTUnwrap(content.first?["text"] as? String)
                XCTAssertTrue(text.contains("附件内容已截断"))
                XCTAssertFalse(text.contains("data:"))
                XCTAssertLessThan(text.utf8.count, 600 * 1_024)
                return (
                    Data(#"{"id":"resp","status":"completed","output":[]}"#.utf8),
                    200
                )
            }
        )
        _ = try await responses.complete(messages: [message], tools: [], timeout: 20)

        let chat = try AgentChatModelClient(
            baseURL: URL(string: "https://model.example/v1")!,
            model: "gpt-test",
            apiKey: "secret",
            transport: { request in
                let payload = try Self.body(request)
                let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
                let content = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
                let text = try XCTUnwrap(content.first?["text"] as? String)
                XCTAssertTrue(text.contains("附件内容已截断"))
                XCTAssertFalse(text.contains("data:"))
                XCTAssertLessThan(text.utf8.count, 600 * 1_024)
                return (
                    Data(#"{"choices":[{"finish_reason":"stop","message":{"content":"done"}}]}"#.utf8),
                    200
                )
            }
        )
        _ = try await chat.complete(messages: [message], tools: [], timeout: 20)
    }

    func testBinaryAttachmentsUseFileBackedBodiesInBothAdapters() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "agent-model-binary-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let image = Data(repeating: 0x7f, count: 160 * 1_024 + 1)
        let pdf = Data("%PDF-1.7\nmodel fixture".utf8)
        let imageURL = root.appendingPathComponent("image.png")
        let pdfURL = root.appendingPathComponent("document.pdf")
        try image.write(to: imageURL)
        try pdf.write(to: pdfURL)
        let attachments: [AgentMessageAttachment] = [
            .init(
                name: "image.png",
                mimeType: "image/png",
                kind: .image,
                localFileURL: imageURL
            ),
            .init(
                name: "document.pdf",
                mimeType: "application/pdf",
                kind: .file,
                localFileURL: pdfURL
            ),
        ]

        let responses = try AgentResponsesModelClient(
            baseURL: URL(string: "https://api.openai.com/v1")!,
            model: "gpt-test",
            apiKey: "secret",
            transport: { request in
                XCTAssertNotNil(request.value(forHTTPHeaderField: "Content-Length"))
                let payload = try Self.body(request)
                let input = try XCTUnwrap(payload["input"] as? [[String: Any]])
                let content = try XCTUnwrap(input.first?["content"] as? [[String: Any]])
                XCTAssertEqual(
                    content[0]["image_url"] as? String,
                    "data:image/png;base64,\(image.base64EncodedString())"
                )
                XCTAssertEqual(
                    content[1]["file_data"] as? String,
                    "data:application/pdf;base64,\(pdf.base64EncodedString())"
                )
                return (
                    Data(#"{"id":"resp","status":"completed","output":[]}"#.utf8),
                    200
                )
            }
        )
        _ = try await responses.complete(
            messages: [.init(role: .user, attachments: attachments)],
            tools: [],
            timeout: 20
        )

        let chat = try AgentChatModelClient(
            baseURL: URL(string: "https://model.example/v1")!,
            model: "gpt-test",
            apiKey: "secret",
            transport: { request in
                XCTAssertNotNil(request.value(forHTTPHeaderField: "Content-Length"))
                let payload = try Self.body(request)
                let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
                let content = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
                let imagePart = try XCTUnwrap(content.first?["image_url"] as? [String: Any])
                XCTAssertEqual(
                    imagePart["url"] as? String,
                    "data:image/png;base64,\(image.base64EncodedString())"
                )
                XCTAssertTrue((content[1]["text"] as? String)?.contains("%PDF-1.7") == true)
                return (
                    Data(#"{"choices":[{"finish_reason":"stop","message":{"content":"done"}}]}"#.utf8),
                    200
                )
            }
        )
        _ = try await chat.complete(
            messages: [.init(role: .user, attachments: attachments)],
            tools: [],
            timeout: 20
        )
    }

    func testResponsesUsesCompactionAndStatelessFullOutputContinuation() async throws {
        let recorder = ResponsesTransportRecorder()
        let client = try AgentResponsesModelClient(
            baseURL: URL(string: "https://api.openai.com/v1/chat/completions")!,
            model: "gpt-test", apiKey: "secret", maximumOutputTokens: 1_200,
            temperature: 0, compactionThreshold: 170_000,
            transport: { request in try await recorder.send(request) }
        )
        let initial: [AgentMessage] = [
            .init(role: .system, content: "Use tools"),
            .init(role: .user, content: "Start"),
        ]
        let first = try await client.complete(
            messages: initial, tools: runtimeTestTools, timeout: 20
        )
        let second = try await client.complete(
            messages: initial + [first, .init(role: .tool, content: "done", toolCallID: "call_1")],
            tools: runtimeTestTools, timeout: 20
        )

        XCTAssertEqual(second.toolCalls.first?.name, "finish")
        let requests = await recorder.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].url?.absoluteString, "https://api.openai.com/v1/responses")
        let firstBody = try Self.body(requests[0])
        XCTAssertEqual(firstBody["max_output_tokens"] as? Int, 1_200)
        XCTAssertNil(firstBody["max_tokens"])
        XCTAssertEqual(
            ((firstBody["context_management"] as? [[String: Any]])?.first?["compact_threshold"] as? Int),
            170_000
        )
        XCTAssertEqual(
            ((firstBody["tools"] as? [[String: Any]])?.first?["name"] as? String),
            "work"
        )
        let secondBody = try Self.body(requests[1])
        XCTAssertNil(secondBody["previous_response_id"])
        let history = try XCTUnwrap(secondBody["input"] as? [[String: Any]])
        XCTAssertEqual(history.count, 4)
        XCTAssertEqual(history[2]["type"] as? String, "function_call")
        XCTAssertEqual(history[2]["call_id"] as? String, "call_1")
        XCTAssertEqual(history[3]["type"] as? String, "function_call_output")
        XCTAssertEqual(history[3]["call_id"] as? String, "call_1")
        XCTAssertNil(secondBody["prompt_cache_key"])
    }

    func testImageRequestContinuesAfterStreamedCompactionAndToolCall() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = Data(repeating: 0x5a, count: 256 * 1_024 + 1)
        try image.write(to: url)
        let user = AgentMessage(role: .user, content: "查看截图", attachments: [
            .init(name: "screen.png", mimeType: "image/png", kind: .image, localFileURL: url),
        ])
        let client = try AgentResponsesModelClient(
            baseURL: URL(string: "https://model.example/v1")!, model: "test", apiKey: "secret",
            transport: { request in
                let input = try XCTUnwrap(Self.body(request)["input"] as? [[String: Any]])
                XCTAssertEqual(input.compactMap { $0["type"] as? String },
                               ["compaction", "function_call", "function_call_output"])
                XCTAssertEqual(input.count, 3)
                XCTAssertEqual(input.first?["encrypted_content"] as? String, "state")
                XCTAssertEqual(input.last?["call_id"] as? String, "call_1")
                XCTAssertNil(request.value(forHTTPHeaderField: "Content-Length"))
                return (Data(#"{"id":"resp_2","output":[]}"#.utf8), 200)
            },
            streamTransport: { request in
                let input = try XCTUnwrap(Self.body(request)["input"] as? [[String: Any]])
                let content = try XCTUnwrap(input.first?["content"] as? [[String: Any]])
                XCTAssertEqual(content.last?["image_url"] as? String,
                               "data:image/png;base64,\(image.base64EncodedString())")
                let sse = """
                data: {"type":"response.completed","response":{"id":"resp_1","status":"completed","output":[{"type":"compaction","encrypted_content":"state"},{"type":"function_call","call_id":"call_1","name":"work","arguments":"{}"}]}}

                """
                return .init(statusCode: 200, body: AsyncThrowingStream { stream in
                    stream.yield(Data(sse.utf8))
                    stream.finish()
                })
            }
        )
        let reply = try await client.stream(messages: [user], tools: runtimeTestTools,
                                            timeout: 20, onEvent: { _ in })
        let tool = AgentMessage(role: .tool, content: "done", toolCallID: "call_1")
        _ = try await client.complete(messages: [user, reply, tool], tools: runtimeTestTools, timeout: 20)
    }

    func testOnlyAttachmentsAfterLatestCompactionAreRead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let imageURL = root.appendingPathComponent("new.png")
        let image = Data("new image".utf8)
        try image.write(to: imageURL)
        let history: [AgentMessage] = [
            .init(role: .user, attachments: [
                .init(name: "expired.txt", mimeType: "text/plain", kind: .file,
                      localFileURL: root.appendingPathComponent("expired.txt")),
            ]),
            .init(role: .assistant, content: "", toolCalls: [], responseOutputJSON: Data(
                #"[{"type":"compaction","encrypted_content":"old"}]"#.utf8
            ), usage: nil),
            .init(role: .user, content: "previous"),
            .init(role: .assistant, content: "", toolCalls: [], responseOutputJSON: Data(
                #"[{"type":"reasoning"},{"type":"compaction","encrypted_content":"latest"}]"#.utf8
            ), usage: nil),
            .init(role: .user, attachments: [
                .init(name: "new.png", mimeType: "image/png", kind: .image, localFileURL: imageURL),
            ]),
        ]
        let client = try AgentResponsesModelClient(
            baseURL: URL(string: "https://model.example/v1")!, model: "test", apiKey: "secret",
            transport: { request in
                let input = try XCTUnwrap(Self.body(request)["input"] as? [[String: Any]])
                XCTAssertEqual(input.count, 2)
                XCTAssertEqual(input.first?["encrypted_content"] as? String, "latest")
                let content = try XCTUnwrap(input.last?["content"] as? [[String: Any]])
                XCTAssertEqual(content.first?["image_url"] as? String,
                               "data:image/png;base64,\(image.base64EncodedString())")
                return (Data(#"{"id":"resp","output":[]}"#.utf8), 200)
            }
        )
        _ = try await client.complete(messages: history, tools: [], timeout: 20)
    }

    func testEverySafeGatewaySelectsResponsesCompaction() {
        XCTAssertTrue(AgentResponsesModelClient.shouldUse(
            provider: "openai", baseURL: URL(string: "https://api.openai.com/v1")!
        ))
        XCTAssertTrue(AgentResponsesModelClient.shouldUse(
            provider: "openai", baseURL: URL(string: "https://relay.example/v1")!
        ))
        XCTAssertTrue(AgentResponsesModelClient.shouldUse(
            provider: "deepseek", baseURL: URL(string: "https://api.openai.com/v1")!
        ))
    }

    func testResponsesStreamingRequiresCompletedEventAndReturnsAuthoritativeToolCall() async throws {
        let sse = """
        data: {"type":"response.created","response":{"id":"resp_stream"}}

        data: {"type":"response.output_text.delta","delta":"checking"}

        data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_stream","name":"finish","arguments":""}}

        data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":"{}"}

        data: {"type":"response.completed","response":{"id":"resp_stream","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"checking"}]},{"type":"function_call","call_id":"call_stream","name":"finish","arguments":"{}"}]}}

        """
        let client = try AgentResponsesModelClient(
            baseURL: URL(string: "https://api.openai.com/v1")!, model: "gpt-test", apiKey: "secret",
            streamTransport: { _ in
                let pair = AsyncThrowingStream<Data, Error>.makeStream()
                pair.continuation.yield(Data(sse.utf8)); pair.continuation.finish()
                return .init(statusCode: 200, body: pair.stream)
            }
        )
        let events = StreamEventCollector()
        let message = try await client.stream(
            messages: [.init(role: .user, content: "finish")], tools: runtimeTestTools,
            timeout: 20, onEvent: { await events.append($0) }
        )
        XCTAssertEqual(message.content, "checking")
        XCTAssertEqual(
            message.toolCalls,
            [.init(id: "call_stream", name: "finish", arguments: "{}")]
        )
        let captured = await events.values
        XCTAssertEqual(captured.first, .responseCreated)
        XCTAssertEqual(captured.last, .completed)
        XCTAssertTrue(captured.contains { event in
            if case let .activity(bytes) = event { return bytes > 0 }
            return false
        })
        XCTAssertTrue(captured.contains(.textDelta("checking")))
    }

    func testResponsesStreamingReportsOfficialTerminalFailuresPrecisely() async throws {
        let cases: [(String, String, Bool)] = [
            (
                #"data: {"type":"response.incomplete","response":{"id":"resp_1","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}}"# + "\n\n",
                "OpenAI Responses 明确返回 response.incomplete（原因：max_output_tokens）", false
            ),
            (
                #"data: {"type":"response.failed","response":{"id":"resp_2","status":"failed","error":{"code":"server_error","message":"do-not-display-this-value"}}}"# + "\n\n",
                "OpenAI Responses 明确返回 response.failed（代码：server_error）", true
            ),
            (
                #"data: {"type":"error","code":"rate_limit_exceeded","message":"do-not-display-this-value","param":null,"sequence_number":1}"# + "\n\n",
                "OpenAI Responses 数据流返回 error 事件（代码：rate_limit_exceeded）", true
            ),
            (
                #"data: {"type":"error","error":{"type":"engine_overloaded_error","message":"do-not-display-this-value"}}"# + "\n\n",
                "OpenAI Responses 数据流返回 error 事件（代码：engine_overloaded_error）", true
            ),
            (
                #"data: {"type":"error","error":{"code":"invalid_api_key","type":"server_error","message":"do-not-display-this-value"}}"# + "\n\n",
                "OpenAI Responses 数据流返回 error 事件（代码：invalid_api_key）", false
            ),
        ]
        for (sse, expectedPrefix, transient) in cases {
            let client = try responsesStreamingClient(sse: sse)
            do {
                _ = try await client.stream(
                    messages: [.init(role: .user, content: "test")],
                    tools: runtimeTestTools,
                    timeout: 20,
                    onEvent: { _ in }
                )
                XCTFail("Official failure terminal must stop the run")
            } catch {
                XCTAssertTrue(error.localizedDescription.hasPrefix(expectedPrefix))
                XCTAssertTrue(error.localizedDescription.contains("该次模型响应中的工具调用未执行"))
                XCTAssertFalse(error.localizedDescription.contains("do-not-display-this-value"))
                XCTAssertEqual(AgentRuntimeError.isTransient(error), transient)
            }
        }
    }

    func testResponsesStreamingRejectsMissingCompletionAndInvalidFunctionCall() async throws {
        let missingCompletion = try responsesStreamingClient(sse: """
        data: {"type":"response.created","response":{"id":"resp_partial","status":"in_progress"}}

        """)
        do {
            _ = try await missingCompletion.stream(
                messages: [.init(role: .user, content: "test")], tools: runtimeTestTools,
                timeout: 20, onEvent: { _ in }
            )
            XCTFail("A stream without response.completed must fail")
        } catch {
            guard case AgentRuntimeError.responsesStreamMissingCompletion = error else {
                return XCTFail("Expected missing completion, got \(error)")
            }
        }

        let invalidCall = try responsesStreamingClient(sse: """
        data: {"type":"response.completed","response":{"id":"resp_invalid","status":"completed","output":[{"type":"function_call","name":"finish","arguments":"{}"}]}}

        """)
        do {
            _ = try await invalidCall.stream(
                messages: [.init(role: .user, content: "test")], tools: runtimeTestTools,
                timeout: 20, onEvent: { _ in }
            )
            XCTFail("A function call without call_id must fail")
        } catch {
            guard case AgentRuntimeError.invalidResponsesFunctionCall = error else {
                return XCTFail("Expected invalid function call, got \(error)")
            }
        }
    }

    func testResponsesStreamingRejectsNonSSESuccessBody() async throws {
        let client = try AgentResponsesModelClient(
            baseURL: URL(string: "https://api.openai.com/v1")!,
            model: "gpt-test",
            apiKey: "secret",
            streamTransport: { _ in
                let pair = AsyncThrowingStream<Data, Error>.makeStream()
                pair.continuation.yield(Data(#"{"id":"resp_json","status":"completed","output":[]}"#.utf8))
                pair.continuation.finish()
                return .init(
                    statusCode: 200,
                    headers: ["content-type": "application/json"],
                    body: pair.stream
                )
            }
        )
        do {
            _ = try await client.stream(
                messages: [.init(role: .user, content: "test")], tools: runtimeTestTools,
                timeout: 20, onEvent: { _ in }
            )
            XCTFail("A streaming request must receive SSE")
        } catch {
            guard case AgentRuntimeError.responsesStreamUnexpectedContentType = error else {
                return XCTFail("Expected content type failure, got \(error)")
            }
        }
    }

    func testWireAdapterKeepsToolCallIDsAndHonorsOutputReserve() async throws {
        let client = try AgentChatModelClient(baseURL: URL(string: "https://model.example/prefix/v1/responses")!, model: "test", apiKey: "secret",
            maximumOutputTokens: 1_200, temperature: 0, transport: { request in
                XCTAssertEqual(request.url?.absoluteString, "https://model.example/prefix/v1/chat/completions")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                XCTAssertEqual(payload["max_tokens"] as? Int, 1_200)
                XCTAssertNil(payload["tool_choice"])
                let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
                XCTAssertEqual(messages.last?["tool_call_id"] as? String, "original")
                return (Data(#"{"choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[{"id":"next","function":{"name":"finish","arguments":"{}"}}]}}]}"#.utf8), 200)
            })
        let result = try await client.complete(messages: [.init(role: .assistant, toolCalls: [.init(id: "original", name: "work", arguments: "{}")]),
                                                          .init(role: .tool, content: "result", toolCallID: "original")], tools: runtimeTestTools, timeout: 20)
        XCTAssertEqual(result.toolCalls.first?.id, "next")
    }

    func testOverflowIsRecognizedButOther400ErrorsAreNotRetriedAsCompaction() async throws {
        for code in ["context_length_exceeded", "invalid_model"] {
            let client = try AgentChatModelClient(baseURL: URL(string: "https://model.example/v1")!, model: "test", apiKey: "secret", transport: { _ in
                (Data("{\"error\":{\"code\":\"\(code)\"}}".utf8), 400)
            })
            do { _ = try await client.complete(messages: [], tools: [], timeout: 1); XCTFail("Should fail") }
            catch {
                if code == "context_length_exceeded" {
                    guard case AgentRuntimeError.contextOverflow = error else { return XCTFail("Expected overflow") }
                } else {
                    guard case AgentRuntimeError.provider(400) = error else { return XCTFail("Keep unrelated provider error") }
                }
            }
        }
    }

    func testSafeProviderFailureReasonExplainsOverloadedRelayWithoutEchoingRawBody() async throws {
        let rawSecret = "do-not-display-this-value"
        let body = Data(#"{"error":{"type":"server_error","code":"internal_server_error","message":"auth_unavailable: no auth available; server_is_overloaded: Our servers are currently overloaded. do-not-display-this-value"}}"#.utf8)
        let client = try AgentChatModelClient(
            baseURL: URL(string: "https://model.example/v1")!, model: "test", apiKey: "secret",
            transport: { _ in (body, 503) }
        )
        do {
            _ = try await client.complete(messages: [], tools: [], timeout: 1)
            XCTFail("Should fail")
        } catch {
            guard case AgentRuntimeError.providerDetail(503, let detail) = error else {
                return XCTFail("Expected a categorized provider failure")
            }
            XCTAssertTrue(detail.contains("上游模型处于过载状态"))
            XCTAssertFalse(error.localizedDescription.contains(rawSecret))
        }
    }

    func testTruncatedOutputCannotBecomeToolExecution() async throws {
        let client = try AgentChatModelClient(baseURL: URL(string: "https://model.example/v1")!, model: "test", apiKey: "secret", transport: { _ in
            (Data(#"{"choices":[{"finish_reason":"length","message":{"tool_calls":[]}}]}"#.utf8), 200)
        })
        do { _ = try await client.complete(messages: [], tools: [], timeout: 1); XCTFail("Reject truncated output") }
        catch { guard case AgentRuntimeError.invalidResponse = error else { return XCTFail("Expected invalid output") } }
    }

    func testStreamingReassemblesTextAndFragmentedToolArguments() async throws {
        let imageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-stream-image-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: imageURL) }
        let image = Data(repeating: 0x5a, count: 80 * 1_024 + 1)
        try image.write(to: imageURL)
        let raw = """
        data: {"choices":[{"delta":{"content":"正在分析"}}]}

        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"story_finish","arguments":"{\\\"ok\\\":"}}]}}]}

        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"true}"}}]},"finish_reason":"tool_calls"}]}

        data: [DONE]

        """
        let bytes = Data(raw.utf8)
        let cuts = [7, 31, 83, 127, bytes.count].filter { $0 < bytes.count } + [bytes.count]
        var start = 0
        let chunks = cuts.map { end -> Data in defer { start = end }; return bytes.subdata(in: start..<end) }
        let events = StreamEventCollector()
        let client = try AgentChatModelClient(baseURL: URL(string: "https://model.example/v1")!, model: "test", apiKey: "secret",
            transport: { _ in throw AgentRuntimeError.invalidResponse }, streamTransport: { request in
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                XCTAssertEqual(payload["stream"] as? Bool, true)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
                XCTAssertNotNil(request.value(forHTTPHeaderField: "Content-Length"))
                let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
                let content = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
                let imagePart = try XCTUnwrap(content.last?["image_url"] as? [String: Any])
                XCTAssertEqual(
                    imagePart["url"] as? String,
                    "data:image/png;base64,\(image.base64EncodedString())"
                )
                let pair = AsyncThrowingStream<Data, Error>.makeStream()
                for chunk in chunks { pair.continuation.yield(chunk) }
                pair.continuation.finish()
                return AgentHTTPStreamResponse(statusCode: 200, body: pair.stream)
            })
        let message = try await client.stream(messages: [AgentMessage(
            role: .user,
            content: "规划",
            attachments: [.init(
                name: "image.png",
                mimeType: "image/png",
                kind: .image,
                localFileURL: imageURL
            )]
        )], tools: runtimeTestTools,
                                              timeout: 10, onEvent: { await events.append($0) })
        XCTAssertEqual(message.content, "正在分析")
        XCTAssertEqual(message.toolCalls, [AgentToolCall(id: "call_1", name: "story_finish", arguments: #"{"ok":true}"#)])
        let captured = await events.values
        XCTAssertEqual(captured.first, .responseCreated)
        XCTAssertEqual(captured.last, .completed)
        XCTAssertTrue(captured.contains(.textDelta("正在分析")))
    }

    func testIncompleteStreamNeverReturnsExecutableToolCall() async throws {
        let client = try AgentChatModelClient(baseURL: URL(string: "https://model.example/v1")!, model: "test", apiKey: "secret",
            streamTransport: { _ in
                let pair = AsyncThrowingStream<Data, Error>.makeStream()
                let partial = #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"paid","function":{"name":"generate","arguments":"{"}}]}}]}"# + "\n\n"
                pair.continuation.yield(Data(partial.utf8)); pair.continuation.finish()
                return AgentHTTPStreamResponse(statusCode: 200, body: pair.stream)
            })
        do {
            _ = try await client.stream(messages: [], tools: [], timeout: 10, onEvent: { _ in })
            XCTFail("An interrupted stream cannot execute a partially assembled tool call")
        } catch { guard case AgentRuntimeError.invalidResponse = error else { return XCTFail("Expected invalid stream") } }
    }

    private static func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    private func responsesStreamingClient(sse: String) throws -> AgentResponsesModelClient {
        try AgentResponsesModelClient(
            baseURL: URL(string: "https://api.openai.com/v1")!,
            model: "gpt-test",
            apiKey: "secret",
            streamTransport: { _ in
                let pair = AsyncThrowingStream<Data, Error>.makeStream()
                pair.continuation.yield(Data(sse.utf8))
                pair.continuation.finish()
                return .init(
                    statusCode: 200,
                    headers: ["content-type": "text/event-stream"],
                    body: pair.stream
                )
            }
        )
    }
}

private actor ResponsesTransportRecorder {
    var requests: [URLRequest] = []
    func send(_ request: URLRequest) throws -> (Data, Int) {
        requests.append(request)
        let call = requests.count == 1 ? ("resp_1", "call_1", "work") : ("resp_2", "call_2", "finish")
        let body: [String: Any] = [
            "id": call.0,
            "status": "completed",
            "output": [[
                "type": "function_call",
                "call_id": call.1,
                "name": call.2,
                "arguments": "{}",
            ]],
        ]
        return (try JSONSerialization.data(withJSONObject: body), 200)
    }
}

private actor StreamEventCollector {
    var values: [AgentModelStreamEvent] = []
    func append(_ value: AgentModelStreamEvent) { values.append(value) }
}
