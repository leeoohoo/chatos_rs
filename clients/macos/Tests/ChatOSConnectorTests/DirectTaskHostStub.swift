@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

func directTaskReference(_ content: String) throws -> String {
    struct Receipt: Decodable { let task_ref: String }
    return try JSONDecoder().decode(Receipt.self, from: Data(content.utf8)).task_ref
}

let directTaskModel = LocalAgentModelConfigSnapshot(
    ownerUserID: "alice", modelConfigRef: "model", modelConfigRevision: "model-rev",
    modelCapabilityRevision: "model-cap", contextWindowTokens: 16_000, outputReserveTokens: 2_000,
    protocolOverheadEstimatorID: "chatos-v1", credentialRef: "fixture",
    baseURL: "http://127.0.0.1:1", model: "fixture", provider: "fixture", supportsResponses: true
)

struct DirectTaskTicketProvider: LocalConnectorPairingTicketProviding {
    func issueLocalConnectorPairingTicket() async throws -> String { "unused" }
}

actor DirectTaskHostStub: LocalAgentHostClientServicing {
    let projectID: String
    let readOnly: Bool
    private var graph: [String: Any]?
    private var priorCompletedGraph: [String: Any]?
    private var activitySizes: [Int] = []
    private var runStatus = "waiting_tool_result"
    private var currentCheck: Bool?
    private var held = false
    private var inFlight: Bool?
    private var roomDraining = false

    func setActivity(run: String, held: Bool, inFlight: Bool?, roomDraining: Bool = true) {
        runStatus = run
        self.held = held
        self.inFlight = inFlight
        self.roomDraining = roomDraining
    }

    func takeActivitySizes() -> [Int] {
        defer { activitySizes.removeAll() }
        return activitySizes
    }
    private(set) var graphReads = 0
    private(set) var creates = 0
    private(set) var retries: [String] = []
    private(set) var resumeSources: [String] = []
    private var blocker: [String: String]?
    private var pastBlockers: [[String: String]] = []
    private var review = false
    func cancelBlocked(version: UInt64) {
        guard var graph, var tasks = graph["tasks"] as? [[String: Any]] else { return }
        tasks[0]["status"] = "cancelled"
        tasks[0]["cancel_reason"] = "用户从全局宠物面板取消任务"
        tasks[0].removeValue(forKey: "terminal_run_id")
        tasks[0]["version"] = version
        graph["status"] = "cancelled"
        graph["tasks"] = tasks
        self.graph = graph
    }

    func block(_ classification: String, question: String? = nil, review: Bool = false,
               nextMethod: String? = "inspect output files", evidence: String = "CLI unavailable",
               fingerprint: String? = "same-missing-dependency", currentCheck: Bool? = nil, version: UInt64) {
        guard var graph, var tasks = graph["tasks"] as? [[String: Any]] else { return }
        self.review = review
        self.currentCheck = currentCheck
        blocker = ["classification": classification, "evidence": evidence, "previous_method": "CLI"]
        blocker?["next_method"] = nextMethod
        blocker?["failure_fingerprint"] = fingerprint
        blocker?["user_question"] = question
        if question != nil { blocker?["user_action_kind"] = "decision" }
        tasks[0]["status"] = "blocked"
        tasks[0].removeValue(forKey: "active_run_id")
        tasks[0]["terminal_run_id"] = "task-run"
        tasks[0]["version"] = version
        graph["status"] = "failed"
        graph["tasks"] = tasks
        self.graph = graph
    }

    private var nextGraphRead: (@Sendable () async throws -> Void)?

    func onNextGraphRead(_ callback: @escaping @Sendable () async throws -> Void) {
        nextGraphRead = callback
    }

    init(projectID: String, readOnly: Bool = false) {
        self.projectID = projectID
        self.readOnly = readOnly
    }
    func start(ownerUserID: String) async throws {}
    func stop() async {}

    func forgetGraph() { graph = nil }

    private var historyUnavailable = false
    func loseRunHistory() { historyUnavailable = true }

    func startRunning() {
        guard var graph, var tasks = graph["tasks"] as? [[String: Any]] else { return }
        tasks[0]["status"] = "running"
        tasks[0]["active_run_id"] = "task-run"
        graph["tasks"] = tasks
        self.graph = graph
    }

    func finish(summary: String = "Verified in Beta", version: UInt64 = 3) {
        guard var graph, var tasks = graph["tasks"] as? [[String: Any]] else { return }
        tasks[0]["status"] = "succeeded"
        tasks[0].removeValue(forKey: "active_run_id")
        tasks[0]["terminal_run_id"] = "task-run"
        tasks[0]["result_summary"] = summary
        tasks[0]["version"] = version
        graph["status"] = "succeeded"
        graph["tasks"] = tasks
        self.graph = graph
    }

    func request(command: Data) async throws -> Data {
        let input = try XCTUnwrap(JSONSerialization.jsonObject(with: command) as? [String: Any])
        let result: [String: Any]
        switch input["type"] as? String {
        case "list_remote_connections":
            result = ["type": "remote_connections", "connections": [[
                "connection_id": "saved-server", "owner_user_id": "alice", "name": "stage",
                "host": "stage.invalid", "port": 22, "username": "fixture", "authentication_type": "password",
                "has_password": true, "has_private_key_path": false, "has_certificate_path": false,
                "host_key_policy": "strict", "local_connector_device_id": "test-device",
                "local_connector_workspace_id": "test-space", "jump_enabled": false,
                "has_jump_private_key_path": false, "has_jump_certificate_path": false, "has_jump_password": false,
                "version": 7, "updated_at_unix_ms": 1
            ]]]
        case "list_conversations":
            result = ["type": "conversations", "page": ["conversations": [[
                "conversation_id": "beta-workspace", "owner_user_id": "alice", "title": "Beta",
                "resource": ["kind": "project", "resource_id": projectID],
                "version": 1, "created_at_unix_ms": 1, "updated_at_unix_ms": 1,
            ]]]]
        case "list_latest_model_config_snapshots":
            result = ["type": "model_config_snapshots", "snapshots": [
                try JSONSerialization.jsonObject(with: JSONEncoder().encode(directTaskModel))
            ]]
        case "get_latest_capability_policy_snapshot":
            let cap = LocalAgentCapabilityPolicySnapshot(ownerUserID: "alice", profileKey: "task_execution", capabilityPolicyRevision: "cap")
            result = ["type": "capability_policy_snapshot", "snapshot": try JSONSerialization.jsonObject(with: JSONEncoder().encode(cap))]
        case "direct_room_pause":
            XCTAssertNil(input["paused"], "Activity refresh must never change the pause")
            result = ["type": "direct_room_pause", "paused": true, "draining": roomDraining]
        case "batch_direct_activity":
            let requested = try XCTUnwrap(input["targets"] as? [[String: Any]])
            XCTAssertTrue((1...64).contains(requested.count))
            activitySizes.append(requested.count)
            let tasks = try XCTUnwrap(graph?["tasks"] as? [[String: Any]])
            var row = try XCTUnwrap(tasks.first)
            row["held"] = held
            row["operation_in_flight"] = inFlight
            row["run_id"] = row["active_run_id"] ?? row["terminal_run_id"]
            row["run_status"] = runStatus
            result = ["type": "direct_activities", "items": [row]]
        case "get_task_graph", "get_task_graph_for_task":
            graphReads += 1
            if let priorCompletedGraph, let id = input["graph_id"] as? String, id == priorCompletedGraph["graph_id"] as? String {
                result = ["type": "task_graph", "graph": priorCompletedGraph]
                break
            }
            guard let graph, input["graph_id"] == nil || input["graph_id"] as? String == graph["graph_id"] as? String else {
                throw NativeLocalAgentHostError.hostError(code: "not_found", message: "Graph absent", retryable: false)
            }
            result = ["type": "task_graph", "graph": graph]
            if let callback = nextGraphRead {
                nextGraphRead = nil
                try await callback()
            }
        case "cancel_task":
            var saved = try XCTUnwrap(graph)
            var tasks = try XCTUnwrap(saved["tasks"] as? [[String: Any]])
            let version = try XCTUnwrap(input["expected_version"] as? UInt64)
            XCTAssertEqual(input["task_id"] as? String, tasks[0]["task_id"] as? String)
            XCTAssertEqual(version, (tasks[0]["version"] as? NSNumber)?.uint64Value)
            XCTAssertNil(tasks[0]["active_run_id"])
            tasks[0].removeValue(forKey: "terminal_run_id")
            tasks[0]["status"] = "cancelled"
            tasks[0]["version"] = version + 1
            tasks[0]["cancel_reason"] = input["reason"]
            saved["status"] = "cancelled"
            saved["tasks"] = tasks
            graph = saved
            result = ["type": "task_graph", "graph": saved]
        case "retry_task":
            var saved = try XCTUnwrap(graph)
            var tasks = try XCTUnwrap(saved["tasks"] as? [[String: Any]])
            var original = try XCTUnwrap(tasks[0]["input"] as? [String: Any])
            let version = try XCTUnwrap(input["expected_version"] as? UInt64)
            XCTAssertEqual(version, tasks[0]["version"] as? UInt64)
            XCTAssertEqual(input["task_id"] as? String, tasks[0]["task_id"] as? String)
            XCTAssertEqual(tasks[0]["status"] as? String, "blocked")
            pastBlockers.append(try XCTUnwrap(blocker))
            retries.append(try XCTUnwrap(input["retry_instruction"] as? String))
            if let message = input["resume_message"] as? [String: Any] {
                let source = try XCTUnwrap(message["source"] as? [String: Any])
                resumeSources.append(try XCTUnwrap(source["content"] as? String))
            }
            original["retry_instructions"] = retries
            tasks[0]["input"] = original
            tasks[0]["version"] = version + 1
            tasks[0]["status"] = "ready"
            tasks[0].removeValue(forKey: "terminal_run_id")
            saved["tasks"] = tasks
            saved["status"] = "pending"
            graph = saved
            result = ["type": "task_graph", "graph": saved]
        case "create_direct_project_task_graph":
            creates += 1
            let specs = try XCTUnwrap(input["tasks"] as? [[String: Any]])
            var task = try XCTUnwrap(specs.first)
            let taskInput = try XCTUnwrap(task["input"] as? [String: Any])
            let expected = readOnly && creates == 2 ? "Export Beta report" : "Verify Beta"
            XCTAssertEqual(taskInput["objective"] as? String, expected)
            XCTAssertTrue((taskInput["prompt"] as? String)?.contains("try the existing script") == true)
            XCTAssertEqual(taskInput["project_id"] as? String, projectID)
            XCTAssertEqual(taskInput["source_conversation_id"] as? String, "beta-workspace")
            let remote = taskInput["remote_connection_id"] as? String
            if let remote { XCTAssertEqual(remote, "saved-server") }
            XCTAssertEqual((taskInput["tool_options"] as? [String: Any])?["enabled_builtin_kinds"] as? [String],
                readOnly ? ["CodeMaintainerRead"] : remote == nil ? ["CodeMaintainerRead", "TerminalController"] :
                    ["CodeMaintainerRead", "RemoteConnectionController", "TerminalController"])
            let graphID = try XCTUnwrap(input["graph_id"] as? String)
            let source = try XCTUnwrap(input["source_entity_id"] as? String)
            task["graph_id"] = graphID
            task["owner_user_id"] = "alice"
            task["source_entity_type"] = "agent_direct_message"
            task["source_entity_id"] = source
            task["status"] = "ready"
            task["version"] = 1
            task["created_at_unix_ms"] = 1
            task["updated_at_unix_ms"] = 1
            let saved: [String: Any] = [
                "graph_id": graphID, "owner_user_id": "alice", "source_entity_type": "agent_direct_message",
                "source_entity_id": source, "status": "pending", "tasks": [task], "dependencies": [], "created_at_unix_ms": 1,
            ]
            if graph?["status"] as? String == "succeeded" { priorCompletedGraph = graph }
            graph = saved
            result = ["type": "task_graph", "graph": saved]
        case "get_task_run_evidence":
            if blocker?["user_question"] != nil {
                XCTFail("Waiting for input must not launch a plugin-catalog recovery check")
            }
            throw NativeLocalAgentHostError.invalidResponse
        case "get_run", "get_task_runs":
            let tasks = try XCTUnwrap(graph?["tasks"] as? [[String: Any]])
            let task = try XCTUnwrap(tasks.first)
            var record: [String: Any] = [
                "run_id": "task-run", "owner_user_id": "alice", "owner_entity_type": "task",
                "owner_entity_id": task["task_id"] as? String ?? "", "profile_key": "task_execution",
                "capability_policy_revision": "cap", "input": task["input"] ?? [:], "version": 1,
                "status": runStatus, "created_at_unix_ms": 2, "updated_at_unix_ms": 3,
                "iteration": 3, "max_iterations": 600,
            ]
            if let blocker {
                record["status"] = review ? "needs_review" : "succeeded"
                var report: [String: Any] = ["result_status": "blocked", "blocker": blocker]
                report["current_check"] = currentCheck
                record["terminal_outcome"] = ["content": "Saved changes. CLI unavailable, validation pending.",
                    "task_acceptance": report]
            }
            if input["type"] as? String == "get_task_runs" {
                if historyUnavailable { throw NativeLocalAgentHostError.invalidResponse }
                let history = pastBlockers.enumerated().reversed().map { index, past in
                    var earlier = record
                    earlier["run_id"] = "older-\(index)"
                    earlier["terminal_outcome"] = ["task_acceptance": ["blocker": past]]
                    return earlier
                }
                result = ["type": "task_runs", "task_id": input["task_id"] as? String ?? "", "runs": [record] + history]
            } else {
                result = ["type": "run", "run": record]
            }
        case "list_events":
            XCTAssertEqual(input["run_id"] as? String, "task-run")
            if (input["after_cursor"] as? Int64 ?? 0) < 17 {
                result = ["type": "events", "next_cursor": 17, "events": [[
                    "cursor": 17, "event_id": "progress", "run_id": "task-run",
                    "event_type": "tool_batch_completed", "created_at_unix_ms": 2,
                    "payload": ["invocations": [[
                        "tool_name": "task_run_process_record_process", "status": "succeeded",
                        "arguments": ["operation": "append", "content": "Read Beta file"],
                    ]]]
                ]]]
            } else {
                result = ["type": "events", "next_cursor": 17, "events": []]
            }
        default:
            throw NativeLocalAgentHostError.invalidResponse
        }
        return try JSONSerialization.data(withJSONObject: result)
    }
}
