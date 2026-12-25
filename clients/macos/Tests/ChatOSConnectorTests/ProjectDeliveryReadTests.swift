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

    func testCompanionTaskListAndSelectionReuseOneMessageGraph() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let connector = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!,
                                 stateURL: folder.appendingPathComponent("state.json")),
            ticketProvider: PostgresAgentGroupChatStoreTests.NoNetworkTicketProvider()
        )
        let host = ReadHost(legacy: false)
        let service = NativeLocalAgentMessageTaskGraphService(host: host)
        await service.configure(ownerUserID: "user")
        await connector.setLocalAgentCompanionServices(host: host, conversation: nil, messageTasks: service, askUser: nil)
        for id in [nil, "task"] as [String?] {
            let result = try await connector.companionMessageTasks(
                .init(conversationID: "chat", messageID: "callback", taskID: id), ownerUserID: "user"
            )
            guard case .object(let body) = result, case .array(let items) = body["items"],
                  case .object(let first) = items.first else { return XCTFail("Missing task") }
            XCTAssertEqual(first["id"], .string("task"))
            XCTAssertEqual(first["can_request_revision"], .bool(false), "Old relay cannot carry targeted changes")
        }
        let calls = await host.calls
        XCTAssertEqual(calls, ["locate_task_message", "get_message_task_graph",
                               "locate_task_message", "get_message_task_graph"])
    }

    func testCompanionCardPreservesOriginalMessageAndInt64Versions() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let connector = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!,
                                 stateURL: folder.appendingPathComponent("state.json")),
            ticketProvider: PostgresAgentGroupChatStoreTests.NoNetworkTicketProvider()
        )
        let host = ReadHost(legacy: false)
        let service = NativeLocalAgentMessageTaskGraphService(host: host)
        await service.configure(ownerUserID: "user")
        await connector.setLocalAgentCompanionServices(host: host, conversation: nil, messageTasks: service, askUser: nil)
        let value = try await connector.companionMessageTasks(
            .init(conversationID: "chat", messageID: "callback", taskID: "task", taskChangeV2: true), ownerUserID: "user"
        )
        guard case .object(let body) = value, case .array(let items) = body["items"],
              case .object(let first) = items.first, case .object(let revision) = first["revision"]
        else { return XCTFail("Missing change target") }
        XCTAssertEqual(first["can_request_revision"], .bool(true))
        XCTAssertEqual(revision["expected_task_version"], .string(String(Int64.max)))
        XCTAssertEqual(revision["expected_review_id"], .string(String(Int64.max)))
        XCTAssertEqual(revision["source_message_id"], .string("msg"))
    }

    func testDisableChangesPreservesReceiptLookupAndRejectsNewSubmissions() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(previous.merging(["ChatOSDisableTaskChanges": true]) { _, new in new },
                                   forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        XCTAssertFalse(ProjectDelivery.changesEnabled)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let stateURL = folder.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "user", username: "user", displayName: nil, role: "user")
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let connector = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!, stateURL: stateURL),
            ticketProvider: PostgresAgentGroupChatStoreTests.NoNetworkTicketProvider()
        )
        let host = ReadHost(legacy: false)
        let service = NativeLocalAgentMessageTaskGraphService(host: host)
        await service.configure(ownerUserID: "user")
        await connector.setLocalAgentCompanionServices(host: host, conversation: nil, messageTasks: service, askUser: nil)
        let request = CompanionChange(conversation_id: "chat", task_id: "task", source_message_id: "msg",
            operation_id: UUID(), mode: "dispatch", content: "Only names", expected_task_version: "1",
            expected_requirement_version: "1", expected_review_id: "0")
        do {
            _ = try await connector.companionChange(request, owner: "user", read: false)
            XCTFail("Disabled submission")
        } catch NativeCompanionRelayError.unsupportedRequest {}
        let result = try await connector.companionChange(request, owner: "user", read: true)
        guard case .object(let receipt) = result else { return XCTFail("Missing receipt") }
        XCTAssertEqual(receipt["state"], .string("queued"))
        let calls = await host.calls
        XCTAssertEqual(calls.filter { $0 != "set_active_plugin_hook_bundles" }, ["get_delivery_target"])
    }

    func testDeliveryReviewSendsTaskVersionAndLastReviewAcrossPages() async throws {
        let host = ReadHost(legacy: false)
        let service = NativeLocalAgentMessageTaskGraphService(host: host)
        await service.configure(ownerUserID: "user")
        let page = try await service.deliveryPage(ownerUserID: "user", projectID: "p")
        let loaded = try await service.applyingTaskReviews(owner: "user", project: "p", items: page.items)
        let item = try XCTUnwrap(loaded.first)
        XCTAssertEqual(item.reviewHead, 9)
        XCTAssertEqual(item.reviews.count, 2)
        let saved = try await service.reviewTaskDelivery(item, approve: false, note: " change ")
        XCTAssertEqual(saved.reviewHead, 10)
        XCTAssertEqual(saved.reviews.last?.note, "change")
        let delta = try await service.applyingTaskReviews(owner: "user", project: "p", items: [saved])
        XCTAssertEqual(delta, [saved])
        let calls = await host.calls
        XCTAssertEqual(calls, ["list_task_graphs", "list_task_reviews", "list_task_reviews",
                               "get_task_graph_for_task", "review_task_delivery", "list_task_reviews"])
    }

    func testCompanionPollUsesTurnContextWithoutMessagesOrAttachments() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let connector = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!,
                                 stateURL: folder.appendingPathComponent("state.json")),
            ticketProvider: PostgresAgentGroupChatStoreTests.NoNetworkTicketProvider()
        )
        let host = ReadHost(legacy: false)
        await connector.setLocalAgentCompanionServices(host: host, conversation: nil, messageTasks: nil, askUser: nil)
        let result = try await connector.companionConversationState(.init(conversationID: "chat"), ownerUserID: "user")
        XCTAssertEqual(result, .object([
            "turn_id": .string("turn"), "conversation_turn_id": .string("turn"),
            "status": .string("running"), "active_in_runtime": .bool(true)
        ]))
        let summary = try await connector.companionConversation(.init(conversationID: "chat"), ownerUserID: "user")
        guard case .object(let data) = summary else { return XCTFail("Missing header") }
        XCTAssertEqual(data["message_count"], .number(8192))
        let calls = await host.calls
        XCTAssertEqual(calls, ["get_conversation_snapshot", "get_conversation_snapshot"])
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
        case "locate_task_message":
            XCTAssertEqual(params["message_id"], .string("callback"))
            return Data("""
                {"type":"task_message_location","location":{"user_message_id":"msg","turn_id":"turn","is_project":true}}
                """.utf8)
        case "get_delivery_target":
            XCTAssertEqual(params["source_message_id"], .string("msg"))
            XCTAssertEqual(params["conversation_id"], .string("chat"))
            if case let .string(op)? = params["operation_id"] {
                return Data("""
                    {"type":"delivery_target","target":{"request_id":"request","task_id":"task","project_id":"p",
                     "operation_id":"\(op)","task_version":2,"review_id":1,"requirement_version":2,
                     "can_dispatch":true,"state":"queued"}}
                    """.utf8)
            }
            return Data("""
                {"type":"delivery_target","target":{"request_id":"request","task_id":"task","project_id":"p",
                 "task_version":9223372036854775807,"review_id":9223372036854775807,"requirement_version":2,
                 "can_dispatch":false,"state":"current"}}
                """.utf8)
        case "get_message_task_graph":
            XCTAssertEqual(params["source_user_message_id"], .string("msg"))
            let messageGraph: [String: Any] = [
                "source_conversation_id": "chat", "source_turn_id": "turn", "source_user_message_id": "msg",
                "root_task_ids": ["task"], "nodes": [["task": row, "latest_run": NSNull(), "depth": 0,
                                                     "is_root": true, "is_current_message": true]], "edges": []
            ]
            return try JSONSerialization.data(withJSONObject: ["type": "message_task_graph", "graph": messageGraph])
        case "list_task_reviews":
            XCTAssertEqual(params["task_ids"], .array([.string("task")]))
            if params["after_id"] == .number(10) {
                return Data(#"{"type":"task_reviews","page":{"reviews":[]}}"#.utf8)
            }
            let first = params["after_id"] == .number(0)
            if !first { XCTAssertEqual(params["after_id"], .number(7)) }
            let review: [String: Any] = ["id": first ? 7 : 9, "task_id": "task", "task_version": 1,
                                        "created_at_unix_ms": 4, "approved": false, "note": "earlier"]
            var page: [String: Any] = ["reviews": [review]]
            if first { page["next_after_id"] = 7 }
            return try JSONSerialization.data(withJSONObject: ["type": "task_reviews", "page": page])
        case "review_task_delivery":
            XCTAssertEqual(params["expected_version"], .number(1))
            XCTAssertEqual(params["expected_review_id"], .number(9))
            XCTAssertEqual(params["note"], .string("change"))
            return Data("""
                {"type":"task_delivery_reviewed","review":{"task_id":"task","id":10,"task_version":1,
                   "created_at_unix_ms":5,"approved":false,"note":"change"}}
                """.utf8)
        case "get_task_graph", "get_task_graph_for_task":
            var detail = graph
            detail["dependencies"] = []
            detail["tasks"] = [row]
            return try JSONSerialization.data(withJSONObject: ["type": "task_graph", "graph": detail])
        case "get_conversation_snapshot":
            XCTAssertEqual(params["include_message_count"], .bool(calls.count == 2))
            XCTAssertNil(params["message_id"])
            return Data("""
                {"type":"conversation_snapshot","snapshot":{
                  "conversation":{"conversation_id":"chat","owner_user_id":"user","title":"Chat","version":1,
                                  "created_at_unix_ms":1,"updated_at_unix_ms":2},
                  "active_turn":{"turn_id":"turn","conversation_id":"chat","user_message_id":"msg","run_id":"run",
                            "status":"running","created_at_unix_ms":1,"updated_at_unix_ms":2},
                  "message_count":8192}}
                """.utf8)
        default:
            throw NativeLocalAgentHostError.invalidResponse
        }
    }
}
