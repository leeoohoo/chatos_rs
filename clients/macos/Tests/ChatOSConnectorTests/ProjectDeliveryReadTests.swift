@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class ProjectDeliveryReadTests: XCTestCase {
    func testDeliveryListUsesOneCommandOrFallsBackToGraphForOlderHost() async throws {
        for legacy in [false, true] {
            let host = ReadHost(legacy: legacy)
            let service = NativeLocalAgentMessageTaskGraphService(host: host)
            await service.configure(ownerUserID: "user")
            let page = try await service.deliveryPage(ownerUserID: "user", projectID: "p")
            XCTAssertEqual(page.items.map(\.id), ["task:task"])
            XCTAssertEqual(page.items.map(\.stage), [.decision])
            XCTAssertEqual(page.beforeID, "graph")
            XCTAssertEqual(page.beforeTimestamp, 3)
            let calls = await host.calls
            XCTAssertEqual(calls, legacy ? ["list_task_graphs", "get_task_graph"] : ["list_task_graphs"])
        }
    }

    func testCompanionPollUsesTurnContextWithoutMessagesOrAttachments() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let connector = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!,
                                 stateURL: folder.appendingPathComponent("state.json")),
            ticketProvider: SQLiteAgentGroupChatStoreTests.NoNetworkTicketProvider()
        )
        let host = ReadHost(legacy: false)
        await connector.setLocalAgentCompanionServices(host: host, conversation: nil, messageTasks: nil, askUser: nil)
        let result = try await connector.companionConversationState(.init(conversationID: "chat"), ownerUserID: "user")
        XCTAssertEqual(result, .object([
            "turn_id": .string("turn"), "conversation_turn_id": .string("turn"),
            "status": .string("running"), "active_in_runtime": .bool(true)
        ]))
        let calls = await host.calls
        XCTAssertEqual(calls, ["get_conversation_context"])
    }
}

private actor ReadHost: LocalAgentHostClientServicing {
    let legacy: Bool
    private(set) var calls = [String]()

    init(legacy: Bool) { self.legacy = legacy }
    func start(ownerUserID: String) async throws {}
    func stop() async {}

    func request(command: Data) async throws -> Data {
        let params = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: command)
        guard case .string(let kind) = params["type"] else { throw NativeLocalAgentHostError.invalidResponse }
        calls.append(kind)
        let graph: [String: Any] = [
            "graph_id": "graph", "owner_user_id": "user", "source_entity_type": "conversation_turn",
            "source_entity_id": "turn", "updated_at_unix_ms": 3, "created_at_unix_ms": 1, "status": "pending"
        ]
        let row = graph.merging([
            "task_id": "task", "title": "任务", "version": 1, "model_config_ref": "model",
            "input": ["project_id": "p", "followup_review_state": "held"]
        ]) { _, new in new }
        switch kind {
        case "list_task_graphs":
            XCTAssertEqual(params["project_id"], .string("p"))
            var page: [String: Any] = [
                "graphs": [graph], "next_before_updated_at_unix_ms": 3, "next_before_graph_id": "graph"
            ]
            if !legacy { page["delivery_tasks"] = [row] }
            return try JSONSerialization.data(withJSONObject: ["type": "task_graphs", "page": page])
        case "get_task_graph":
            var detail = graph
            detail["dependencies"] = []
            detail["tasks"] = [row]
            return try JSONSerialization.data(withJSONObject: ["type": "task_graph", "graph": detail])
        case "get_conversation_context":
            XCTAssertNil(params["header_only"])
            return Data("""
                {"type":"conversation","conversation":{
                  "conversation":{"conversation_id":"chat","owner_user_id":"user","title":"Chat","version":1,
                                  "created_at_unix_ms":1,"updated_at_unix_ms":2},
                  "turns":[{"turn_id":"turn","conversation_id":"chat","user_message_id":"msg","run_id":"run",
                            "status":"running","created_at_unix_ms":1,"updated_at_unix_ms":2}],
                  "messages":[],"attachments":[]}}
                """.utf8)
        default:
            throw NativeLocalAgentHostError.invalidResponse
        }
    }
}
