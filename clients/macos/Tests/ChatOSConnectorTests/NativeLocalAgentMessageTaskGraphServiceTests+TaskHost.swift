@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

actor LocalTaskHostStub: LocalAgentHostClientServicing {
    private var commands: [Data] = []
    private var lifecycle: [String] = []
    private let runEvidence: Data?
    private let runError: String?
    private let retryPrerequisiteConflict: Bool

    init(runError: String? = nil, retryPrerequisiteConflict: Bool = false, runEvidence: Data? = nil) {
        self.runEvidence = runEvidence
        self.runError = runError
        self.retryPrerequisiteConflict = retryPrerequisiteConflict
    }

    func start(ownerUserID: String) async throws {}
    func stop() async {}

    func request(command: Data) async throws -> Data {
        commands.append(command)
        let object = try JSONSerialization.jsonObject(with: command) as? [String: Any]
        lifecycle.append("command:\(object?["type"] as? String ?? "unknown")")
        switch object?["type"] as? String {
        case "get_task_run_evidence":
            guard let runEvidence else { throw CocoaError(.featureUnsupported) }
            return runEvidence
        case "get_message_task_graph":
            return try json(["type": "message_task_graph", "graph": messageGraph()])
        case "list_task_graphs":
            return try json([
                "type": "task_graphs",
                "page": [
                    "graphs": [[
                        "graph_id": "graph-1",
                        "source_entity_type": "conversation_turn",
                        "source_entity_id": "turn-1",
                        "updated_at_unix_ms": 3,
                    ]],
                    "next_before_updated_at_unix_ms": NSNull(),
                    "next_before_graph_id": NSNull(),
                ],
            ])
        case "get_task_graph", "get_task_graph_for_task", "cancel_task", "restart_task":
            return try json(["type": "task_graph", "graph": graph()])
        case "retry_task":
            if retryPrerequisiteConflict {
                throw NativeLocalAgentHostError.hostError(
                    code: "conflict",
                    message: "storage conflict: task prerequisites are not satisfied: task-2",
                    retryable: false
                )
            }
            return try json(["type": "task_graph", "graph": graph()])
        case "get_run":
            return try json([
                "type": "run",
                "run": run(id: object?["run_id"] as? String ?? "run-task-2"),
            ])
        case "get_model_config_snapshot":
            return try json([
                "type": "model_config_snapshot",
                "snapshot": [
                    "owner_user_id": "user-1",
                    "model_config_ref": "model-1",
                    "model_config_revision": "revision-1",
                    "model_capability_revision": "capability-v1",
                    "context_window_tokens": 200_000,
                    "output_reserve_tokens": 30_000,
                    "protocol_overhead_estimator_id": "responses-json-v1",
                    "credential_ref": "env:MODEL_1_API_KEY",
                    "base_url": "https://api.example.test/v1",
                    "model": "gpt-6-sol",
                    "provider": "gpt",
                    "supports_responses": true,
                    "thinking_level": "medium",
                    "include_prompt_cache_retention": false,
                ],
            ])
        case "get_task_runs":
            let taskID = object?["task_id"] as? String ?? "task-1"
            return try json([
                "type": "task_runs",
                "task_id": taskID,
                "runs": taskID == "task-2" ? [run()] : [],
            ])
        case "get_run_capability_disclosures":
            return try json([
                "type": "run_capability_disclosures",
                "run_id": "run-task-2",
                "disclosures": [[
                    "plugin_option": "plugin_1",
                    "tool_option": "tool_1",
                    "tool_name": "document_create",
                    "provider_id": "plugin:plugin-document",
                    "schema_sha256": String(repeating: "a", count: 64),
                ]],
            ])
        case "list_events":
            if object?["run_id"] as? String == "run-task-2-previous" {
                let rawEvents = object?["event_type"] == nil ? [
                    event(cursor: 1, type: "run_succeeded",
                          payload: ["message": "Previous execution event"], runID: "run-task-2-previous")
                ] : []
                return try json(["type": "events", "events": rawEvents, "next_cursor": rawEvents.count])
            }
            if let runError {
                let filter = object?["event_type"] as? String
                let events = filter == nil || filter == "run_needs_review"
                    ? [event(cursor: 2, type: "run_needs_review", payload: [
                        "reason": "Local Agent profile step failed",
                        "detail": ["error": runError],
                    ])] : []
                return try json(["type": "events", "events": events, "next_cursor": 2])
            }
            let filter = object?["event_type"] as? String
            if filter == "tool_batch_requested" {
                return try json([
                    "type": "events",
                    "events": [
                        event(
                            cursor: 1,
                            type: "tool_batch_requested",
                            payload: [
                                "tool_calls": [
                                    [
                                        "call_id": "call-plugin",
                                        "tool_name": "capability_invoke",
                                        "arguments": [
                                            "plugin_option": "plugin_1",
                                            "tool_option": "tool_1",
                                            "arguments": [:],
                                        ],
                                    ],
                                    [
                                        "call_id": "call-list",
                                        "tool_name": "list_dir",
                                        "arguments": ["path": "."],
                                    ],
                                ],
                            ]
                        ),
                    ],
                    "next_cursor": 1,
                ])
            }
            return try json([
                "type": "events",
                "events": [
                    event(
                        cursor: 1,
                        type: "tool_batch_completed",
                        payload: [
                            "type": "tool_results",
                            "invocations": [
                                [
                                    "call_id": "call-list",
                                    "tool_name": "list_dir",
                                    "execution_route": "platform",
                                    "status": "succeeded",
                                    "arguments": ["path": "."],
                                ],
                                [
                                    "call_id": "call-plugin",
                                    "tool_name": "capability_invoke",
                                    "execution_route": "platform",
                                    "status": "succeeded",
                                ],
                                [
                                    "tool_name": "task_run_process_record_process",
                                    "status": "succeeded",
                                    "arguments": [
                                        "operation": "append",
                                        "heading": "检查项目结构",
                                        "content": "已确认入口和运行方式。",
                                    ],
                                ],
                            ],
                        ]
                    ),
                ],
                "next_cursor": 1,
            ])
        default:
            throw CocoaError(.featureUnsupported)
        }
    }

    func lastCommand() throws -> [String: LocalAgentJSONValue] {
        guard let data = commands.last else { throw CocoaError(.fileNoSuchFile) }
        let value = try JSONDecoder().decode(LocalAgentJSONValue.self, from: data)
        guard case let .object(object) = value else { throw CocoaError(.fileReadCorruptFile) }
        return object
    }

    func recordedCommands() throws -> [[String: LocalAgentJSONValue]] {
        try commands.map { data in
            let value = try JSONDecoder().decode(LocalAgentJSONValue.self, from: data)
            guard case let .object(object) = value else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return object
        }
    }

    func recordRelease(_ runID: String) {
        lifecycle.append("release:\(runID)")
    }

    func recordWake() {
        lifecycle.append("wake")
    }

    func recordedLifecycle() -> [String] {
        lifecycle
    }

    private func graph() -> [String: Any] {
        [
            "graph_id": "graph-1",
            "owner_user_id": "user-1",
            "source_entity_type": "conversation_turn",
            "source_entity_id": "turn-1",
            "status": "running",
            "tasks": [
                task("task-1", version: 1, clientRef: "research"),
                task("task-2", version: 2, clientRef: "implement"),
                task(
                    "task-3",
                    version: 1,
                    clientRef: "review",
                    contextRefs: ["research"]
                ),
            ],
            "dependencies": [[
                "task_id": "task-2",
                "prerequisite_task_id": "task-1",
            ]],
            "created_at_unix_ms": 1,
        ]
    }

    private func messageGraph() -> [String: Any] {
        let tasks = [
            task("task-1", version: 1, clientRef: "research"),
            task("task-2", version: 2, clientRef: "implement"),
            task(
                "task-3",
                version: 1,
                clientRef: "review",
                contextRefs: ["research"]
            ),
        ]
        return [
            "root_task_ids": ["task-1", "task-2", "task-3"],
            "nodes": tasks.map { task -> [String: Any] in
                var node: [String: Any] = [
                    "task": task,
                    "depth": 0,
                    "is_root": true,
                    "is_current_message": true,
                ]
                if runEvidence != nil {
                    node["latest_run"] = task["active_run_id"] as? String == nil ? NSNull() : run()
                }
                return node
            },
            "edges": [
                [
                    "source_task_id": "task-1",
                    "target_task_id": "task-2",
                    "kind": "prerequisite",
                ],
                [
                    "source_task_id": "task-1",
                    "target_task_id": "task-3",
                    "kind": "context",
                ],
            ],
            "source_conversation_id": "conversation-1",
            "source_turn_id": "turn-1",
            "source_user_message_id": "message-1",
        ]
    }

    private func task(
        _ id: String,
        version: Int,
        clientRef: String,
        contextRefs: [String] = []
    ) -> [String: Any] {
        let runtimeSettings: Any = id == "task-2"
            ? [
                "selected_thinking_level": "high",
                "reasoning_enabled": true,
            ]
            : NSNull()
        return [
            "graph_id": "graph-1",
            "owner_user_id": "user-1",
            "source_entity_type": "conversation_turn",
            "source_entity_id": "turn-1",
            "task_id": id,
            "title": id,
            "run_evidence_version": runEvidence == nil ? NSNull() : 1,
            "model_config_ref": "model-1",
            "model_config_revision": "revision-1",
            "input": [
                "objective": "Ship locally",
                "acceptance_criteria": runEvidence == nil ? [] : ["构建项目", "部署服务", "检查日志"],
                "runtime_settings": runtimeSettings,
                "tool_options": [
                    "plugin_hints": [[
                        "plugin_key": "document",
                        "component_key": "document-mcp",
                    ]],
                    "release_snapshots": [[
                        "plugin_id": "plugin-document",
                        "plugin_key": "document",
                        "component_key": "document-mcp",
                    ]],
                ],
                "input_payload": [
                    "execution_client_ref": clientRef,
                    "dependency_context_refs": contextRefs,
                ],
            ],
            "status": id == "task-1" ? "succeeded" : "running",
            "active_run_id": id == "task-2" ? "run-task-2" : NSNull(),
            "version": version,
            "created_at_unix_ms": 1,
            "updated_at_unix_ms": 2,
        ]
    }

    private func run(id: String = "run-task-2") -> [String: Any] {
        [
            "run_id": id,
            "owner_user_id": "user-1",
            "owner_entity_type": "task",
            "owner_entity_id": "task-2",
            "profile_key": "task_execution",
            "capability_policy_revision": "policy-1",
            "input": [:],
            "status": runError == nil ? "succeeded" : "needs_review",
            "version": 3,
            "terminal_outcome": runError == nil ? [
                "content": "Completed locally",
                "reasoning": "private model output",
            ] : NSNull(),
            "created_at_unix_ms": 1,
            "updated_at_unix_ms": 2,
        ]
    }

    private func event(
        cursor: Int,
        type: String,
        payload: [String: Any],
        runID: String = "run-task-2"
    ) -> [String: Any] {
        [
            "cursor": cursor,
            "event_id": "event-\(cursor)",
            "run_id": runID,
            "event_type": type,
            "payload": payload,
            "created_at_unix_ms": cursor,
        ]
    }

    private func json(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value)
    }
}
