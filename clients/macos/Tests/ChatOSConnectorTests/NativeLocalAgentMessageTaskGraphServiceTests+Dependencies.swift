@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

actor BlockedDependencyTaskHostStub: LocalAgentHostClientServicing {
    private var activeRunRequests = 0
    private var maximumRunRequests = 0
    private var runRequests = 0
    private let failFirstLinkedRunRequest: Bool
    private let embedLatestRuns: Bool
    private let embedActiveRuns: Bool
    private var didFailLinkedRunRequest = false

    init(
        failFirstLinkedRunRequest: Bool = false,
        embedLatestRuns: Bool = false,
        embedActiveRuns: Bool = false
    ) {
        self.failFirstLinkedRunRequest = failFirstLinkedRunRequest
        self.embedLatestRuns = embedLatestRuns
        self.embedActiveRuns = embedActiveRuns
    }

    func start(ownerUserID: String) async throws {}
    func stop() async {}

    func maximumConcurrentRunRequests() -> Int { maximumRunRequests }
    func totalRunRequests() -> Int { runRequests }

    func request(command: Data) async throws -> Data {
        let object = try JSONSerialization.jsonObject(with: command) as? [String: Any]
        switch object?["type"] as? String {
        case "get_message_task_graph":
            return try json([
                "type": "message_task_graph",
                "graph": [
                    "root_task_ids": ["task-1"],
                    "nodes": [
                        node(
                            task(id: "task-1", status: embedActiveRuns ? "running" : "succeeded"),
                            latestRun: embedActiveRuns
                                ? activeRun(taskID: "task-1") : terminalRun(taskID: "task-1"),
                            depth: 0,
                            root: true
                        ),
                        node(
                            task(id: "task-2", status: embedActiveRuns ? "running" : "blocked"),
                            latestRun: embedActiveRuns
                                ? activeRun(taskID: "task-2") : nil,
                            depth: 1,
                            root: false
                        ),
                        node(
                            task(id: "task-3", status: "succeeded"),
                            latestRun: terminalRun(taskID: "task-3"),
                            depth: 0,
                            root: true
                        ),
                    ],
                    "edges": [[
                        "source_task_id": "task-1",
                        "target_task_id": "task-2",
                        "kind": "prerequisite",
                    ]],
                    "source_conversation_id": "conversation-1",
                    "source_turn_id": "turn-1",
                    "source_user_message_id": "message-1",
                ],
            ])
        case "get_run":
            runRequests += 1
            activeRunRequests += 1
            maximumRunRequests = max(maximumRunRequests, activeRunRequests)
            try await Task.sleep(for: .milliseconds(30))
            activeRunRequests -= 1
            let runID = object?["run_id"] as? String ?? ""
            if runID == "run-task-3", failFirstLinkedRunRequest, !didFailLinkedRunRequest {
                didFailLinkedRunRequest = true
                throw URLError(.networkConnectionLost)
            }
            switch runID {
            case "run-task-1": return try json(["type": "run", "run": terminalRun(taskID: "task-1")])
            case "run-task-3": return try json(["type": "run", "run": terminalRun(taskID: "task-3")])
            default: throw CocoaError(.featureUnsupported)
            }
        default:
            throw CocoaError(.featureUnsupported)
        }
    }

    private func node(
        _ task: [String: Any],
        latestRun: [String: Any]?,
        depth: Int,
        root: Bool
    ) -> [String: Any] {
        var node: [String: Any] = [
            "task": task,
            "depth": depth,
            "is_root": root,
            "is_current_message": true,
        ]
        if embedLatestRuns {
            node["latest_run"] = latestRun ?? NSNull()
        }
        return node
    }

    private func task(id: String, status: String) -> [String: Any] {
        [
            "graph_id": "graph-1",
            "owner_user_id": "user-1",
            "source_entity_type": "conversation_turn",
            "source_entity_id": "turn-1",
            "task_id": id,
            "title": id == "task-1" ? "Create plan" : "Implement plan",
            "model_config_ref": "model-1",
            "input": ["objective": "Ship the plan"],
            "status": status,
            "active_run_id": status == "running" ? "run-\(id)" : NSNull(),
            "terminal_run_id": status == "succeeded" ? "run-\(id)" : NSNull(),
            "version": 1,
            "created_at_unix_ms": 1,
            "updated_at_unix_ms": 2,
        ]
    }

    private func terminalRun(taskID: String) -> [String: Any] {
        [
            "run_id": "run-\(taskID)",
            "owner_user_id": "user-1",
            "owner_entity_type": "task",
            "owner_entity_id": taskID,
            "profile_key": "task_execution",
            "capability_policy_revision": "policy-1",
            "input": [:],
            "status": "succeeded",
            "version": 1,
            "terminal_outcome": [
                "content": "Planning could not be saved.",
                "task_acceptance": [
                    "result_status": "blocked",
                    "reason": "The saved revision did not change.",
                ],
            ],
            "created_at_unix_ms": 1,
            "updated_at_unix_ms": 2,
        ]
    }

    private func activeRun(taskID: String) -> [String: Any] {
        [
            "run_id": "run-\(taskID)",
            "owner_entity_id": taskID,
            "status": "waiting_tool_result",
            "terminal_outcome": NSNull(),
            "created_at_unix_ms": 1,
            "updated_at_unix_ms": 2,
        ]
    }

    private func json(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value)
    }
}

actor PluginActivityBatchProbe {
    private var batches: [[String]] = []

    func load(_ runIDs: Set<String>) -> [String: MessageTaskRunActivity] {
        batches.append(runIDs.sorted())
        return Dictionary(uniqueKeysWithValues: runIDs.map { runID in
            (runID, MessageTaskRunActivity(kind: .waitingTool, operation: "batched-plugin"))
        })
    }

    func requests() -> [[String]] { batches }
}
