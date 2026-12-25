import Foundation
import XCTest
@testable import ChatOSAgentRuntime

final class AgentResponsesReasoningTests: XCTestCase {
    func testOptionalPagingDoesNotExposeLegacyParametersOrRequirePlaceholders() async throws {
        let client = try AgentResponsesModelClient(
            baseURL: XCTUnwrap(URL(string: "https://example.test/v1")), model: "test", apiKey: "test-only",
            transport: { request in
                let data = try XCTUnwrap(request.httpBody)
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
                XCTAssertEqual(tools[0]["strict"] as? Bool, false)
                let parameters = try XCTUnwrap(tools[0]["parameters"] as? [String: Any])
                let properties = try XCTUnwrap(parameters["properties"] as? [String: Any])
                XCTAssertEqual(Set(properties.keys), ["cursor"])
                XCTAssertEqual(tools[1]["strict"] as? Bool, false)
                XCTAssertNil(tools[2]["strict"])
                return (Data(#"{"id":"response","status":"completed","output":[]}"#.utf8), 200)
            }
        )
        let legacy = Data(#"{"type":"object","properties":{"old":{"type":"string"},"cursor":{"type":"string"}}}"#.utf8)
        var history = AgentToolDefinition(name: "history", description: "history", schema: legacy)
        history.modelSchema = Data(#"{"type":"object","properties":{"cursor":{"type":"string"}}}"#.utf8)
        _ = try await client.complete(messages: [.init(role: .user, content: "read")],
                                      tools: [history, .init(name: "other", description: "other", schema: legacy),
                                              .init(name: "required", description: "required", schema: Data(
                                                #"{"type":"object","properties":{"id":{"type":"string"}},"required":["id"]}"#.utf8
                                              ))], timeout: 5)
    }

    func testKnownModelRepairsLegacyEffortsAndPreservesSupportedValues() async throws {
        for (selected, expected) in [("none", "low"), ("minimal", "low"), ("low", "low"),
                                      ("medium", "medium"), ("high", "high"), ("xhigh", "xhigh"), ("max", "max")] {
            let client = try AgentResponsesModelClient(
                baseURL: URL(string: "https://example.test/v1")!, model: "gpt-6.1-sol",
                apiKey: "test-only", thinking: selected, transport: { request in
                    let body = try XCTUnwrap(request.httpBody)
                    let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                    XCTAssertEqual((payload["reasoning"] as? [String: String])?["effort"], expected)
                    return (Data(#"{"id":"response","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"你好"}]}]}"#.utf8), 200)
                }
            )
            let result = try await client.complete(messages: [.init(role: .user, content: "你好")], tools: [], timeout: 10)
            XCTAssertEqual(result.content, "你好")
        }
    }
}
