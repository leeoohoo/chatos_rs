@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class CompanionConversationHistoryTests: XCTestCase {
    func testHistoryPreservesTaskEntryFromSharedHostFixture() async throws {
        let clients = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let fixture = clients.appendingPathComponent("contracts/local-agent/v53/fixtures/conversation-history-success.json")
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? [String: Any])
        let result = try XCTUnwrap(envelope["result"] as? [String: Any])
        let host = FixtureHost(response: try JSONSerialization.data(withJSONObject: result))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let connector = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!,
                                 stateURL: folder.appendingPathComponent("state.json")),
            ticketProvider: PostgresAgentGroupChatStoreTests.NoNetworkTicketProvider()
        )
        await connector.setLocalAgentCompanionServices(host: host, conversation: nil, messageTasks: nil, askUser: nil)
        let response = try await connector.companionConversationHistory(
            .init(conversationID: "conversation-1", beforeCursor: nil, limit: 10), ownerUserID: "user-1"
        )
        guard case .object(let payload) = response, case .array(let items) = payload["items"],
              case .object(let callback) = items.last else { return XCTFail("Missing callback") }
        XCTAssertEqual(callback["id"], .string("message-assistant-1"))
        XCTAssertEqual(callback["task_id"], .string("task-1"))
        XCTAssertEqual(callback["message_mode"], .string("local_task_callback"))
    }

    func testLostReceiptQueriesOneUserMessageAndRejectsMismatchedIdentity() async throws {
        let host = FixtureHost(response: Data("""
            {"type":"conversation_snapshot","snapshot":{
              "conversation":{"conversation_id":"chat","owner_user_id":"owner","title":"Chat","version":2,
                              "created_at_unix_ms":1,"updated_at_unix_ms":2},
              "message":{"conversation_id":"chat","turn_id":"turn","message_id":"m1","ordinal":1,
                         "role":"user","content":{"text":"hello"},"metadata":{},"created_at_unix_ms":2}}}
            """.utf8))
        let client = NativeLocalAgentConversationClient(host: host)
        let snapshot = try await client.snapshot(owner: "owner", conversation: "chat", messageID: "m1")
        XCTAssertEqual(snapshot.message?.messageID, "m1")
        let command = await host.lastCommand
        let query = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: XCTUnwrap(command))
        XCTAssertEqual(query["type"], .string("get_conversation_snapshot"))
        XCTAssertEqual(query["message_id"], .string("m1"))
        XCTAssertEqual(query["include_message_count"], .bool(false))
        for (owner, conversation, message) in [
            ("other", "chat", "m1"), ("owner", "other", "m1"), ("owner", "chat", "other"),
        ] {
            do {
                _ = try await client.snapshot(owner: owner, conversation: conversation, messageID: message)
                XCTFail("Accepted mismatched receipt")
            } catch NativeLocalAgentHostError.invalidResponse {}
        }
    }
}

private actor FixtureHost: LocalAgentHostClientServicing {
    let response: Data
    private(set) var lastCommand: Data?
    init(response: Data) { self.response = response }
    func start(ownerUserID: String) async throws {}
    func stop() async {}
    func request(command: Data) async throws -> Data {
        lastCommand = command
        return response
    }
}
