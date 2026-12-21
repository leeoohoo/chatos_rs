@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class NativeLocalAgentMessageTaskGraphServiceTests: XCTestCase {
    func testExecutionInterruptionHasLocalizedReasonWithoutTreatingItAsModelOutput() {
        let reason = NativeLocalAgentMessageTaskGraphService.executionError(.object([
            "reason_code": .string("execution_interrupted"), "error": .string("internal English diagnostic")
        ]))
        XCTAssertEqual(reason, NSLocalizedString("任务执行意外中断，无法确认当前步骤的结果。请先检查执行记录，再决定是否重试，避免重复操作。", comment: ""))
        XCTAssertEqual(NativeLocalAgentMessageTaskGraphService.executionError(.object([
            "reason": .string("Missing required input")
        ])), "Missing required input")
        XCTAssertNil(NativeLocalAgentMessageTaskGraphService.executionError(.object([
            "content": .string("Normal final response")
        ])))
    }

    func testFollowupGateHasVisibleStatusWithoutChangingTerminalTaskFact() throws {
        for (status, review, expected) in [
            ("running", "pending", "reviewing_followup"),
            ("pending", "held", "waiting_confirmation"),
            ("running", "released", "running"),
            ("cancelled", "pending", "cancelled"),
        ] {
            let json: [String: Any] = [
                "graph_id": "graph", "owner_user_id": "user", "source_entity_type": "conversation_turn",
                "source_entity_id": "turn", "task_id": "task", "title": "Task",
                "model_config_ref": "model", "input": ["followup_review_state": review],
                "status": status, "version": 1, "created_at_unix_ms": 1, "updated_at_unix_ms": 2,
            ]
            let task = try JSONDecoder().decode(LocalAgentTaskRecord.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertEqual(NativeLocalAgentMessageTaskGraphService.taskDisplayStatus(task), expected)
        }
    }

    func testMapsTurnTaskGraphAndCancelsWithCurrentVersion() async throws {
        let host = LocalTaskHostStub()
        let service = NativeLocalAgentMessageTaskGraphService(
            host: host,
            afterCancel: { runID in
                await host.recordRelease(runID)
            }
        )
        await service.configure(ownerUserID: "user-1")
        let lookup = MessageTaskLookup(
            sessionID: "conversation-1",
            turnID: "turn-1",
            sourceUserMessageID: "message-1"
        )

        let graph = try await service.fetchGraph(messageID: "message-1", lookup: lookup)
        XCTAssertEqual(graph.rootTaskIDs, ["task-1", "task-2", "task-3"])
        XCTAssertEqual(graph.nodes.map(\.task.id), ["task-1", "task-2", "task-3"])
        XCTAssertEqual(graph.nodes.map(\.depth), [0, 0, 0])
        XCTAssertEqual(graph.edges.first?.sourceID, "task-1")
        XCTAssertEqual(graph.edges.first?.targetID, "task-2")
        XCTAssertEqual(graph.edges.first?.kind, "prerequisite")
        XCTAssertEqual(graph.edges.last?.sourceID, "task-1")
        XCTAssertEqual(graph.edges.last?.targetID, "task-3")
        XCTAssertEqual(graph.edges.last?.kind, "context")
        XCTAssertEqual(graph.nodes[0].task.executionClientRef, "research")
        XCTAssertEqual(graph.nodes[2].task.dependencyContextRefs, ["research"])
        let recordedCommands = try await host.recordedCommands()
        let listCommand = try XCTUnwrap(recordedCommands.first)
        XCTAssertEqual(listCommand["type"], .string("get_message_task_graph"))
        XCTAssertEqual(listCommand["source_conversation_id"], .string("conversation-1"))
        XCTAssertEqual(listCommand["source_turn_id"], .string("turn-1"))

        let task = try await service.fetchTask(
            messageID: "message-1",
            taskID: "task-2",
            lookup: lookup
        )
        XCTAssertEqual(task.objective, "Ship locally")
        XCTAssertEqual(task.prerequisiteTaskIDs, ["task-1"])
        XCTAssertEqual(task.defaultModelConfig?.displayName, "gpt/gpt-6-sol")
        XCTAssertEqual(task.thinkingLevel, "high")
        XCTAssertEqual(task.lastRun?.resultSummary, "Completed locally")
        XCTAssertEqual(task.lastRun?.reportContent, "Completed locally")
        XCTAssertTrue(task.processLog?.contains("检查项目结构") == true)
        XCTAssertTrue(task.processLog?.contains("已确认入口和运行方式。") == true)
        XCTAssertFalse(task.processLog?.contains("list_dir") == true)
        XCTAssertFalse(task.processLog?.contains("private model output") == true)
        let toolUsageData = try XCTUnwrap(task.taskToolStateJSON?.data(using: .utf8))
        let toolUsage = try XCTUnwrap(
            JSONSerialization.jsonObject(with: toolUsageData) as? [String: Any]
        )
        let plugins = try XCTUnwrap(toolUsage["plugins"] as? [[String: Any]])
        XCTAssertEqual(plugins.first?["display_name"] as? String, "Document")
        XCTAssertEqual(plugins.first?["call_count"] as? Int, 1)
        let tools = try XCTUnwrap(toolUsage["tools"] as? [[String: Any]])
        XCTAssertTrue(tools.contains { $0["plugin_name"] as? String == "Document" })
        XCTAssertTrue(tools.contains { $0["name"] as? String == "list_dir" })

        let defaultThinkingTask = try await service.fetchTask(
            messageID: "message-1",
            taskID: "task-1",
            lookup: lookup
        )
        XCTAssertEqual(defaultThinkingTask.defaultModelConfig?.displayName, "gpt/gpt-6-sol")
        XCTAssertEqual(defaultThinkingTask.thinkingLevel, "medium")

        try await service.cancelTask(
            messageID: "message-1",
            taskID: "task-2",
            lookup: lookup,
            reason: "stop"
        )
        let command = try await host.lastCommand()
        XCTAssertEqual(command["type"], .string("cancel_task"))
        XCTAssertEqual(command["task_id"], .string("task-2"))
        XCTAssertEqual(command["expected_version"], .number(2))
        let lifecycle = await host.recordedLifecycle()
        XCTAssertEqual(Array(lifecycle.suffix(2)), ["command:cancel_task", "release:run-task-2"])
    }

    func testGraphPropagatesBlockedDeliveryToDependentPresentationAndLoadsRunsConcurrently() async throws {
        let host = BlockedDependencyTaskHostStub()
        let service = NativeLocalAgentMessageTaskGraphService(host: host)
        await service.configure(ownerUserID: "user-1")

        let graph = try await service.fetchGraph(
            messageID: "message-1",
            lookup: .init(
                sessionID: "conversation-1",
                turnID: "turn-1",
                sourceUserMessageID: "message-1"
            )
        )

        XCTAssertEqual(graph.nodes[0].task.status, "succeeded")
        XCTAssertEqual(graph.nodes[0].task.lastRun?.status, "succeeded")
        XCTAssertEqual(graph.nodes[0].task.presentationStatus, .resultBlocked)
        XCTAssertEqual(graph.nodes[1].task.presentationStatus, .dependencyBlocked)
        XCTAssertEqual(graph.nodes[1].task.prerequisiteTasks.first?.resultStatus, "blocked")
        XCTAssertEqual(graph.nodes[1].task.prerequisiteTasks.first?.displayStatus, "result_blocked")
        let maximumConcurrentRunRequests = await host.maximumConcurrentRunRequests()
        XCTAssertGreaterThanOrEqual(maximumConcurrentRunRequests, 2)

        _ = try await service.fetchGraph(messageID: "message-1", lookup: .init(
            sessionID: "conversation-1",
            turnID: "turn-1",
            sourceUserMessageID: "message-1"
        ))
        let totalRunRequests = await host.totalRunRequests()
        XCTAssertEqual(totalRunRequests, 2,
                       "Look up the two linked Runs once and skip the unstarted dependent")
    }

    func testTransientLinkedRunLookupRetriesBeforeCachingTheResult() async throws {
        let host = BlockedDependencyTaskHostStub(failFirstLinkedRunRequest: true)
        let service = NativeLocalAgentMessageTaskGraphService(host: host)
        await service.configure(ownerUserID: "user-1")
        let lookup = MessageTaskLookup(
            sessionID: "conversation-1",
            turnID: "turn-1",
            sourceUserMessageID: "message-1"
        )

        _ = try await service.fetchGraph(messageID: "message-1", lookup: lookup)
        _ = try await service.fetchGraph(messageID: "message-1", lookup: lookup)
        _ = try await service.fetchGraph(messageID: "message-1", lookup: lookup)

        let totalRunRequests = await host.totalRunRequests()
        XCTAssertEqual(totalRunRequests, 3,
                       "A failed lookup retries, then the returned Run is cached")
    }

    func testEmbeddedLatestRunsRemoveTaskGraphNPlusOneRequests() async throws {
        let host = BlockedDependencyTaskHostStub(embedLatestRuns: true)
        let service = NativeLocalAgentMessageTaskGraphService(host: host)
        await service.configure(ownerUserID: "user-1")
        let lookup = MessageTaskLookup(
            sessionID: "conversation-1",
            turnID: "turn-1",
            sourceUserMessageID: "message-1"
        )

        let graph = try await service.fetchGraph(messageID: "message-1", lookup: lookup)

        XCTAssertEqual(graph.nodes[0].task.presentationStatus, .resultBlocked)
        XCTAssertEqual(graph.nodes[1].task.presentationStatus, .dependencyBlocked)
        let totalRunRequests = await host.totalRunRequests()
        XCTAssertEqual(totalRunRequests, 0)
    }

    func testEmbeddedActiveRunsLoadPluginActivityInOneBatch() async throws {
        let host = BlockedDependencyTaskHostStub(
            embedLatestRuns: true,
            embedActiveRuns: true
        )
        let probe = PluginActivityBatchProbe()
        let service = NativeLocalAgentMessageTaskGraphService(
            host: host,
            pluginActivities: { runIDs in
                await probe.load(runIDs)
            }
        )
        await service.configure(ownerUserID: "user-1")

        let graph = try await service.fetchGraph(
            messageID: "message-1",
            lookup: .init(
                sessionID: "conversation-1",
                turnID: "turn-1",
                sourceUserMessageID: "message-1"
            )
        )

        let activityRequests = await probe.requests()
        let totalRunRequests = await host.totalRunRequests()
        XCTAssertEqual(activityRequests, [["run-task-1", "run-task-2"]])
        XCTAssertEqual(graph.nodes[0].task.lastRun?.activity?.operation, "batched-plugin")
        XCTAssertEqual(graph.nodes[1].task.lastRun?.activity?.operation, "batched-plugin")
        XCTAssertEqual(totalRunRequests, 0)
    }

    func testRetryPersistsAdditionalInstructionInLocalCommand() async throws {
        let host = LocalTaskHostStub()
        let service = NativeLocalAgentMessageTaskGraphService(
            host: host,
            beforeRetry: { runID in
                await host.recordRelease(runID)
            },
            afterRetry: {
                await host.recordWake()
            }
        )
        await service.configure(ownerUserID: "user-1")

        _ = try await service.retryRun(
            messageID: "message-1",
            taskID: "task-2",
            lookup: .init(turnID: "turn-1"),
            instruction: "Use the local fallback"
        )

        let command = try await host.lastCommand()
        let lifecycle = await host.recordedLifecycle()
        XCTAssertEqual(command["type"], .string("retry_task"))
        XCTAssertEqual(command["retry_instruction"], .string("Use the local fallback"))
        XCTAssertEqual(
            Array(lifecycle.suffix(3)),
            ["release:run-task-2", "command:retry_task", "wake"]
        )
    }

    func testRetryDoesNotRequireAnActiveOrHistoricalRun() async throws {
        let host = LocalTaskHostStub()
        let service = NativeLocalAgentMessageTaskGraphService(
            host: host,
            afterRetry: {
                await host.recordWake()
            }
        )
        await service.configure(ownerUserID: "user-1")

        _ = try await service.retryRun(
            messageID: "message-1",
            taskID: "task-1",
            lookup: .init(turnID: "turn-1"),
            instruction: nil
        )

        let command = try await host.lastCommand()
        let lifecycle = await host.recordedLifecycle()
        XCTAssertEqual(command["type"], .string("retry_task"))
        XCTAssertEqual(command["task_id"], .string("task-1"))
        XCTAssertEqual(Array(lifecycle.suffix(2)), ["command:retry_task", "wake"])
    }

    func testRetryLocalizesUnsatisfiedPrerequisiteConflict() async throws {
        let host = LocalTaskHostStub(retryPrerequisiteConflict: true)
        let service = NativeLocalAgentMessageTaskGraphService(host: host)
        await service.configure(ownerUserID: "user-1")

        do {
            _ = try await service.retryRun(
                messageID: "message-1",
                taskID: "task-2",
                lookup: .init(turnID: "turn-1"),
                instruction: nil
            )
            XCTFail("Expected the prerequisite conflict to remain visible")
        } catch {
            XCTAssertEqual(error.localizedDescription, "该任务尚未启动，必须先处理未满足的前置任务。")
        }
    }

    func testRestartRunningTaskReleasesOldPluginAfterDurableResetAndWakesScheduler() async throws {
        let host = LocalTaskHostStub()
        let service = NativeLocalAgentMessageTaskGraphService(
            host: host,
            afterRetry: {
                await host.recordWake()
            },
            afterCancel: { runID in
                await host.recordRelease(runID)
            }
        )
        await service.configure(ownerUserID: "user-1")

        let restarted = try await service.restartTask(
            messageID: "message-1",
            taskID: "task-2",
            lookup: MessageTaskLookup(
                sessionID: "conversation-1",
                turnID: "turn-1",
                sourceUserMessageID: "message-1"
            ),
            reason: "recover after verifying side effects"
        )

        let command = try await host.lastCommand()
        XCTAssertEqual(command["type"], .string("restart_task"))
        XCTAssertEqual(command["task_id"], .string("task-2"))
        XCTAssertEqual(command["expected_version"], .number(2))
        XCTAssertEqual(command["reason"], .string("recover after verifying side effects"))
        XCTAssertEqual(restarted.taskID, "task-2")
        let lifecycle = await host.recordedLifecycle()
        XCTAssertEqual(
            Array(lifecycle.suffix(3)),
            ["command:restart_task", "release:run-task-2", "wake"]
        )
    }

    func testTaskClientRestartsWithCurrentVersionAndReason() async throws {
        let host = LocalTaskHostStub()
        let client = NativeLocalAgentTaskClient(host: host)

        _ = try await client.restart(
            ownerUserID: "user-1",
            taskID: "task-2",
            expectedVersion: 2,
            reason: "restart from the beginning"
        )

        let command = try await host.lastCommand()
        XCTAssertEqual(command["type"], .string("restart_task"))
        XCTAssertEqual(command["owner_user_id"], .string("user-1"))
        XCTAssertEqual(command["task_id"], .string("task-2"))
        XCTAssertEqual(command["expected_version"], .number(2))
        XCTAssertEqual(command["reason"], .string("restart from the beginning"))
    }

    func testPrivateTaskProcessReadsTheSelectedRunAndItsEvents() async throws {
        let host = LocalTaskHostStub()
        let service = NativeLocalAgentMessageTaskGraphService(host: host)
        await service.configure(ownerUserID: "user-1")

        let runID = "run-task-2-previous"
        let task = try await service.fetchTaskProcess(
            taskID: "task-2",
            runID: runID,
            lookup: .init(sessionID: "conversation-1")
        )

        XCTAssertEqual(task.id, "task-2")
        XCTAssertEqual(task.prerequisiteTaskIDs, ["task-1"])
        XCTAssertEqual(task.lastRun?.id, runID)
        XCTAssertEqual(task.status, "succeeded")
        XCTAssertTrue(task.processLog?.contains("Previous execution event") == true)
        XCTAssertFalse(task.processLog?.contains("检查项目结构") == true)

        let commands = try await host.recordedCommands()
        let taskQueries = commands.filter {
            [.string("get_task_graph_for_task"), .string("get_message_task_graph"),
             .string("get_task_graph"), .string("list_task_graphs")].contains($0["type"])
        }
        XCTAssertEqual(taskQueries.count, 1)
        XCTAssertEqual(taskQueries.first?["type"], .string("get_task_graph_for_task"))
        XCTAssertEqual(taskQueries.first?["owner_user_id"], .string("user-1"))
        XCTAssertEqual(taskQueries.first?["task_id"], .string("task-2"))
        let runQueries = commands.filter { $0["type"] == .string("get_run") }
        XCTAssertEqual(runQueries.map { $0["run_id"] }, [.string(runID)])
        XCTAssertFalse(commands.contains { $0["type"] == .string("get_task_runs") })
        let eventQueries = commands.filter { $0["type"] == .string("list_events") }
        XCTAssertFalse(eventQueries.isEmpty)
        XCTAssertTrue(eventQueries.allSatisfy { $0["run_id"] == .string(runID) })
        XCTAssertTrue(eventQueries.contains { $0["newest_first"] == .bool(true) })
    }

    func testRunDetailsRequestNewestEventsWithLookAhead() async throws {
        let host = LocalTaskHostStub()
        let service = NativeLocalAgentMessageTaskGraphService(host: host)
        await service.configure(ownerUserID: "user-1")

        let detail = try await service.fetchRun(
            messageID: "message-1",
            runID: "run-task-2",
            lookup: .init(
                sessionID: "conversation-1",
                turnID: "turn-1",
                sourceUserMessageID: "message-1"
            ),
            includeEvents: true,
            eventLimit: 40,
            eventOffset: 0
        )

        XCTAssertEqual(detail.events.map(\.id), ["event-1"])
        let commands = try await host.recordedCommands()
        let eventCommand = try XCTUnwrap(commands.last(where: {
            $0["type"] == .string("list_events")
                && $0["newest_first"] == .bool(true)
        }))
        XCTAssertEqual(eventCommand["after_cursor"], .number(0))
        XCTAssertEqual(eventCommand["limit"], .number(41))
    }

    func testProcessLogHonorsReplaceClearAndSuccessfulInvocationsOnly() throws {
        let inspection: [String: Any] = [
            "cursor": 6,
            "event_id": "event-6",
            "run_id": "run-task-2",
            "event_type": "tool_batch_completed",
            "payload": ["invocations": [[
                "tool_name": "process_wait", "status": "succeeded",
                "terminal_inspection": "checkpoint",
            ]]],
            "created_at_unix_ms": 6,
        ]
        let events = try JSONDecoder().decode(
            [LocalAgentEventRecord].self,
            from: JSONSerialization.data(withJSONObject: [
                processEvent(cursor: 1, operation: "append", content: "first"),
                processEvent(cursor: 2, operation: "replace", content: "replacement"),
                processEvent(
                    cursor: 3,
                    operation: "append",
                    content: "failed entry",
                    status: "failed"
                ),
                processEvent(cursor: 4, operation: "clear", content: NSNull()),
                processEvent(cursor: 5, operation: "append", content: "final milestone"),
                inspection,
                processEvent(cursor: 7, operation: "replace", content: "continued verification"),
            ])
        )

        let log = NativeLocalAgentMessageTaskGraphService.processLog(from: events)

        let service = NativeLocalAgentMessageTaskGraphService.self
        XCTAssertNil(service.processLog(from: [events[5]], for: .directChat))
        XCTAssertEqual(service.processLog(from: Array(events.prefix(6)), for: .directChat), "final milestone")
        XCTAssertEqual(service.processLog(from: events, for: .directChat), "continued verification")
        XCTAssertTrue(service.processLog(from: [events[4]])?.hasPrefix("[1970-01-01T") == true)
        XCTAssertTrue(log?.contains("continued verification") == true)
        XCTAssertTrue(log?.contains("终端状态已交回 Agent") == true)
        XCTAssertFalse(log?.contains("final milestone") == true)
        XCTAssertFalse(log?.contains("first") == true)
        XCTAssertFalse(log?.contains("replacement") == true)
        XCTAssertFalse(log?.contains("failed entry") == true)
    }

    func testAcceptanceProgressUsesLatestSuccessfulCheckPerCriterion() throws {
        let events = try JSONDecoder().decode(
            [LocalAgentEventRecord].self,
            from: JSONSerialization.data(withJSONObject: [
                processEvent(
                    cursor: 1,
                    operation: "append",
                    content: "checking",
                    acceptanceChecks: [[
                        "criterion_index": 0,
                        "status": "in_progress",
                        "evidence": "Running the focused test",
                    ]]
                ),
                processEvent(
                    cursor: 2,
                    operation: "append",
                    content: "verified",
                    acceptanceChecks: [[
                        "criterion_index": 0,
                        "status": "passed",
                        "evidence": "Focused test passed",
                    ], [
                        "criterion_index": 1,
                        "status": "blocked",
                        "evidence": "User must connect a real device",
                    ]]
                ),
                processEvent(
                    cursor: 3,
                    operation: "append",
                    content: "ignored",
                    status: "failed",
                    acceptanceChecks: [[
                        "criterion_index": 1,
                        "status": "passed",
                        "evidence": "Must not override successful history",
                    ]]
                ),
            ])
        )

        let progress = NativeLocalAgentMessageTaskGraphService.acceptanceProgress(from: events)

        XCTAssertEqual(progress.map(\.criterionIndex), [0, 1])
        XCTAssertEqual(progress.map(\.status), [.passed, .blocked])
        XCTAssertEqual(progress[0].evidence, "Focused test passed")
    }

    func testNeedsReviewErrorSurfacesLatestToolFailure() throws {
        let events = try JSONDecoder().decode(
            [LocalAgentEventRecord].self,
            from: JSONSerialization.data(withJSONObject: [
                invocationEvent(cursor: 1, status: "needs_review", error: "older failure"),
                invocationEvent(cursor: 2, status: "failed", error: "ordinary failure"),
                invocationEvent(
                    cursor: 3,
                    status: "needs_review",
                    error: "文本匹配数量不符合预期：期望 4，实际 3"
                ),
            ])
        )

        XCTAssertEqual(
            NativeLocalAgentMessageTaskGraphService.needsReviewError(from: events),
            "文本匹配数量不符合预期：期望 4，实际 3"
        )
    }

    func testRunDetailsFetchAndDisplayRunLevelFailure() async throws {
        let failure = "storage conflict: Memory record id was reused"
        let host = LocalTaskHostStub(runError: failure)
        let service = NativeLocalAgentMessageTaskGraphService(host: host)
        await service.configure(ownerUserID: "user-1")
        let detail = try await service.fetchRun(
            messageID: "message-1", runID: "run-task-2", lookup: .init(turnID: "turn-1"),
            includeEvents: true, eventLimit: 40, eventOffset: 0
        )
        XCTAssertEqual(detail.run.errorMessage, failure)
        XCTAssertEqual(detail.task.lastRun?.errorMessage, failure)
        XCTAssertEqual(detail.events.first?.message, failure)
        let commands = try await host.recordedCommands()
        XCTAssertTrue(commands.contains {
            $0["type"] == .string("list_events") && $0["event_type"] == .string("run_needs_review")
        })
    }

    func testNeedsReviewErrorSurfacesRunFailureWithNoFailedTools() throws {
        let events = try JSONDecoder().decode(
            [LocalAgentEventRecord].self,
            from: JSONSerialization.data(withJSONObject: [
                invocationEvent(cursor: 1, status: "succeeded", error: ""),
                [
                    "cursor": 2, "event_id": "run-failure", "run_id": "run-task-2",
                    "event_type": "run_needs_review",
                    "payload": [
                        "reason": "Local Agent profile step failed",
                        "detail": ["error": "storage conflict: Memory record id was reused"],
                    ],
                    "created_at_unix_ms": 2,
                ],
            ])
        )
        XCTAssertEqual(
            NativeLocalAgentMessageTaskGraphService.needsReviewError(from: events),
            "storage conflict: Memory record id was reused"
        )
    }

    func testNeedsReviewGenericRunReasonDoesNotHideConcreteToolError() throws {
        let events = try JSONDecoder().decode(
            [LocalAgentEventRecord].self,
            from: JSONSerialization.data(withJSONObject: [
                invocationEvent(cursor: 1, status: "needs_review", error: "specific tool error"),
                [
                    "cursor": 2, "event_id": "run-failure", "run_id": "run-task-2",
                    "event_type": "run_needs_review",
                    "payload": ["reason": "Tool needs review", "detail": ["error": "  "]],
                    "created_at_unix_ms": 2,
                ],
            ])
        )
        XCTAssertEqual(
            NativeLocalAgentMessageTaskGraphService.needsReviewError(from: events),
            "specific tool error"
        )
        XCTAssertEqual(
            NativeLocalAgentMessageTaskGraphService.needsReviewError(from: [events[1]]),
            "Tool needs review"
        )
    }

    private func processEvent(
        cursor: Int,
        operation: String,
        content: Any,
        status: String = "succeeded",
        acceptanceChecks: [[String: Any]] = []
    ) -> [String: Any] {
        [
            "cursor": cursor,
            "event_id": "event-\(cursor)",
            "run_id": "run-task-2",
            "event_type": "tool_batch_completed",
            "payload": [
                "invocations": [[
                    "tool_name": "task_run_process_record_process",
                    "status": status,
                    "arguments": [
                        "operation": operation,
                        "content": content,
                        "acceptance_checks": acceptanceChecks,
                    ],
                ]],
            ],
            "created_at_unix_ms": cursor,
        ]
    }

    private func invocationEvent(cursor: Int, status: String, error: String) -> [String: Any] {
        [
            "cursor": cursor,
            "event_id": "invocation-event-\(cursor)",
            "run_id": "run-task-2",
            "event_type": "tool_invocation_completed",
            "payload": ["status": status, "error": error],
            "created_at_unix_ms": cursor,
        ]
    }
}
