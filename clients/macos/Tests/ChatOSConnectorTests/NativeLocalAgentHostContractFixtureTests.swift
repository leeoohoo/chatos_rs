@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class NativeLocalAgentHostContractFixtureTests: XCTestCase {
    func testSharedTaskChangeEnvelopes() throws {
        struct Request: Decodable { let command: TaskChangeCommand }
        struct Success: Decodable { let receipt: TaskChangeSnapshot }
        let command = try JSONDecoder().decode(Request.self, from: fixture("request-task-change.json")).command
        XCTAssertEqual(command.source_message_id, "message-A")
        let reply = try JSONDecoder().decode(ContractEnvelope<Success>.self, from: fixture("task-change-success.json"))
        XCTAssertEqual(reply.protocolVersion, NativeLocalAgentHostProtocol.version)
        let receipt = try XCTUnwrap(reply.result?.receipt)
        XCTAssertEqual(receipt.task_id, command.task_id)
        XCTAssertEqual(receipt.operation_id, command.operation_id)
        XCTAssertEqual(receipt.requirement_version, try XCTUnwrap(command.expected_requirement_version) + 1)
        let failure = try JSONDecoder.localAgent.decode(
            NativeLocalAgentHealthResponse.self, from: fixture("task-change-conflict.json")
        )
        XCTAssertFalse(failure.ok)
        XCTAssertEqual(failure.error?.code, "conflict")
        XCTAssertEqual(failure.error?.retryable, false)
    }

    func testSharedHealthRequestMatchesSwiftWireDTO() throws {
        let data = try fixture("health-request.json")
        let request = try JSONDecoder.localAgent.decode(
            NativeLocalAgentHealthRequest.self,
            from: data
        )
        XCTAssertEqual(request.protocolVersion, NativeLocalAgentHostProtocol.version)
        XCTAssertEqual(request.commandId, "contract-health-1")
        XCTAssertEqual(request.command.type, "health")
        let encoded = try JSONEncoder.localAgent.encode(request)
        XCTAssertEqual(try normalized(encoded), try normalized(data))
    }

    func testSharedHealthResponsesMatchSwiftWireDTO() throws {
        let success = try JSONDecoder.localAgent.decode(
            NativeLocalAgentHealthResponse.self,
            from: fixture("health-success.json")
        )
        XCTAssertTrue(success.ok)
        XCTAssertNil(success.error)
        XCTAssertEqual(success.result?.type, "health")
        XCTAssertEqual(success.result?.service, "chatos-local-agent-host")
        XCTAssertEqual(success.result?.storageReady, true)
        XCTAssertEqual(success.result?.recoveredClaims, 0)
        XCTAssertEqual(success.result?.maxFrameBytes, LocalAgentHostFrameCodec.maximumFrameBytes)
        XCTAssertEqual(success.result?.maxMessageBytes, LocalAgentHostFrameCodec.maximumMessageBytes)
        XCTAssertEqual(success.result?.scheduler.maximumConcurrentWorkItems, 4)
        XCTAssertEqual(success.result?.scheduler.effectiveMaximumConcurrentWorkItems, 3)
        XCTAssertEqual(success.result?.scheduler.pressureLevel, .elevated)
        XCTAssertEqual(success.result?.scheduler.activeWorkItems, 2)
        XCTAssertEqual(success.result?.scheduler.idleWorkers, 2)
        XCTAssertEqual(success.result?.scheduler.queuedReadyWorkItems, 3)
        XCTAssertEqual(success.result?.scheduler.memoryWorkerErrors, 0)

        let failure = try JSONDecoder.localAgent.decode(
            NativeLocalAgentHealthResponse.self,
            from: fixture("health-failure.json")
        )
        XCTAssertFalse(failure.ok)
        XCTAssertNil(failure.result)
        XCTAssertEqual(failure.error?.code, "storage_unavailable")
        XCTAssertEqual(failure.error?.retryable, true)
    }

    func testSharedConversationRunFixturesMatchSwiftWireDTOs() throws {
        let historyEnvelope = try JSONDecoder().decode(
            ContractEnvelope<ConversationHistoryFixtureResult>.self,
            from: fixture("conversation-history-success.json")
        )
        let history = try XCTUnwrap(historyEnvelope.result?.page)
        XCTAssertEqual(historyEnvelope.protocolVersion, NativeLocalAgentHostProtocol.version)
        XCTAssertEqual(history.conversation.conversationID, "conversation-1")
        XCTAssertEqual(history.turns.first?.runID, "run-1")
        XCTAssertEqual(history.messages.first?.messageID, "message-user-1")
        XCTAssertEqual(
            history.attachments.first?.authorizedLocalRef,
            "local-attachment:authority-1"
        )
        XCTAssertNil(history.nextBeforeCursor)

        let graphEnvelope = try JSONDecoder().decode(
            ContractEnvelope<MessageTaskGraphFixtureResult>.self,
            from: fixture("message-task-graph-success.json")
        )
        let graph = try XCTUnwrap(graphEnvelope.result?.graph)
        XCTAssertEqual(graph.sourceConversationID, history.conversation.conversationID)
        XCTAssertEqual(graph.sourceTurnID, history.turns.first?.turnID)
        XCTAssertEqual(graph.sourceUserMessageID, history.messages.first?.messageID)
        XCTAssertEqual(graph.nodes.first?.task.activeRunID, "run-1")
        let task = try XCTUnwrap(graph.nodes.first?.task)
        XCTAssertEqual(task.status, "running")
        XCTAssertEqual(task.displayStatus, "reviewing_followup")
        XCTAssertEqual(NativeLocalAgentMessageTaskGraphService.taskDisplayStatus(task), task.displayStatus)
        XCTAssertEqual(graph.nodes.first?.latestRun?.runID, "run-1")
        XCTAssertEqual(graph.nodes.first?.hasEmbeddedLatestRun, true)

        let eventsEnvelope = try JSONDecoder().decode(
            ContractEnvelope<RunEventsFixtureResult>.self,
            from: fixture("run-events-latest-success.json")
        )
        let eventsResult = try XCTUnwrap(eventsEnvelope.result)
        XCTAssertEqual(eventsResult.events.map(\.runID), ["run-1", "run-1", "run-1"])
        XCTAssertEqual(eventsResult.events.map(\.cursor), [103, 102, 101])
        XCTAssertEqual(eventsResult.nextCursor, eventsResult.events.last?.cursor)
    }

    func testTaskGraphProjectionMatchesMacRulesAndExpiresWithRunEvidence() async throws {
        let envelope = try JSONDecoder().decode(
            ContractEnvelope<MessageTaskGraphFixtureResult>.self,
            from: fixture("message-task-graph-success.json")
        )
        let graph = try XCTUnwrap(envelope.result?.graph)
        let service = NativeLocalAgentMessageTaskGraphService(host: LocalTaskHostStub())
        let snapshot = await service.mapMessageGraph(
            graph, messageID: "message-user-1", lookup: nil, pendingApprovals: []
        )
        let policy = try XCTUnwrap(snapshot.refreshPolicy)
        XCTAssertEqual(policy.hasActiveTasks, snapshot.nodes.contains { $0.task.isActive })
        XCTAssertEqual(policy.emptyRetryLimit, 0)
        for (empty, realtime) in [(true, true), (false, true), (false, false)] {
            XCTAssertEqual(
                MessageTaskGraphPollingState.interval(
                    isEmptyGraphRetry: empty, hasActiveRealtimeStream: realtime, policy: policy
                ),
                MessageTaskGraphPollingState.interval(isEmptyGraphRetry: empty, hasActiveRealtimeStream: realtime)
            )
        }
        for node in snapshot.nodes {
            let task = node.task
            let projection = try XCTUnwrap(task.hostPresentation)
            var legacy = task
            legacy.hostPresentation = nil
            XCTAssertEqual(task.presentationStatus, legacy.presentationStatus, task.id)
            XCTAssertEqual(projection.canRetry, legacy.canRetryExecution, task.id)
            XCTAssertEqual(projection.canCancel, legacy.isActive, task.id)
            XCTAssertEqual(projection.canForceRestart, MessageTaskRecoveryPolicy.canForceRestart(legacy), task.id)
        }

        let interrupted = try XCTUnwrap(snapshot.nodes.first { $0.task.id == "task-2" }?.task)
        XCTAssertTrue(MessageTaskRecoveryPolicy.canForceRestart(interrupted))
        let node = try XCTUnwrap(graph.nodes.first { $0.task.taskID == interrupted.id })
        let summary = try XCTUnwrap(node.latestRun)
        var run = await service.mapRun(summary)
        let original = await service.matchingPresentation(for: node, run: run)
        XCTAssertEqual(original, interrupted.hostPresentation)
        run.errorMessage = "Validation failed"
        let updated = await service.matchingPresentation(for: node, run: run)
        XCTAssertNil(updated)
        let changed = interrupted.merging(run: run)
        XCTAssertNil(changed.hostPresentation)
        XCTAssertFalse(MessageTaskRecoveryPolicy.canForceRestart(changed))

        let historical = MessageTaskRun(id: "older", taskID: interrupted.id, status: "succeeded")
        let prior = await service.matchingPresentation(for: node, run: historical)
        XCTAssertNil(prior)
        XCTAssertNil(interrupted.merging(run: historical).hostPresentation)
        var unblocked = snapshot.nodes[3].task
        XCTAssertFalse(unblocked.canRetryExecution)
        unblocked.prerequisiteTaskIDs = []
        XCTAssertTrue(unblocked.canRetryExecution)
    }

    func testWorkspaceRefreshReadsGraphRunAndEvidenceOnceAndExpiresOnReset() async throws {
        let response = try JSONSerialization.jsonObject(
            with: fixture("task-run-evidence-success.json")
        ) as? [String: Any]
        let host = LocalTaskHostStub(runEvidence: try JSONSerialization.data(
            withJSONObject: XCTUnwrap(response?["result"])
        ))
        let service = NativeLocalAgentMessageTaskGraphService(host: host)
        await service.configure(ownerUserID: "user-1")
        let lookup = MessageTaskLookup(sessionID: "conversation-1", turnID: "turn-1", sourceUserMessageID: "message-1")
        let useCase = MessageTaskGraphUseCase(graphService: service)
        let read = try await useCase.readWorkspaceGraph(messageID: "message-1", lookup: lookup, preservingStable: nil)
        let reader = try XCTUnwrap(read.inspector)
        let task = try await useCase.loadTask(
            messageID: "message-1", taskID: "task-2", lookup: lookup, reader: reader
        )
        let refresh = MessageTaskInspectorRefreshUseCase(graphService: reader)
        let update = try await refresh.refreshSection(.run, messageID: "message-1", lookup: lookup, task: task)
        guard case let .run(selected, detail) = update else { return XCTFail("Missing run") }
        XCTAssertEqual(selected.id, "task-2")
        XCTAssertEqual(detail.run.id, "run-task-2")
        XCTAssertEqual(detail.task.hostAcceptance, task.hostAcceptance)
        XCTAssertFalse(detail.events.isEmpty)
        let commands = try await host.recordedCommands()
        for name in ["get_message_task_graph", "get_run", "get_task_run_evidence", "list_events"] {
            XCTAssertEqual(commands.filter { $0["type"] == .string(name) }.count, 1, name)
        }
        _ = try await useCase.readWorkspaceGraph(messageID: "message-1", lookup: lookup, preservingStable: read.graph)
        let next = try await host.recordedCommands()
        XCTAssertEqual(next.filter { $0["type"] == .string("get_message_task_graph") }.count, 2)
        await service.reset()
        await service.configure(ownerUserID: "user-1")
        do {
            _ = try await refresh.refreshSection(.detail, messageID: "message-1", lookup: lookup, task: task)
            XCTFail("A prior account session cannot supply cached evidence")
        } catch is CancellationError {}
    }

    func testTaskEvidenceMatchesMacRulesWithoutReadingRawToolPages() async throws {
        struct Source: Decodable {
            let input: LocalAgentJSONValue
            let requested: [LocalAgentEventRecord]
            let completed: [LocalAgentEventRecord]
            let disclosures: Set<LocalRunCapabilityDisclosure>
        }
        let source = try JSONDecoder().decode(Source.self, from: fixture("task-run-evidence-source.json"))
        let response = try JSONSerialization.jsonObject(
            with: fixture("task-run-evidence-success.json")
        ) as? [String: Any]
        let host = LocalTaskHostStub(runEvidence: try JSONSerialization.data(
            withJSONObject: XCTUnwrap(response?["result"])
        ))
        let service = NativeLocalAgentMessageTaskGraphService(host: host)
        await service.configure(ownerUserID: "user-1")
        let task = try await service.fetchTask(
            messageID: "message-1", taskID: "task-2",
            lookup: .init(sessionID: "conversation-1", turnID: "turn-1")
        )
        typealias Legacy = NativeLocalAgentMessageTaskGraphService
        XCTAssertEqual(task.processLog, Legacy.processLog(from: source.completed))
        XCTAssertEqual(task.acceptanceProgress, Legacy.acceptanceProgress(from: source.completed))
        XCTAssertEqual(task.hostAcceptance?.passed, 1)
        XCTAssertEqual(task.hostAcceptance?.applicable, 2)
        let usage = Legacy.legacyToolUsageJSON(
            taskInput: source.input, requested: source.requested,
            completedEvents: source.completed, disclosures: source.disclosures
        )
        XCTAssertEqual(
            try normalized(XCTUnwrap(task.taskToolStateJSON?.data(using: .utf8))),
            try normalized(XCTUnwrap(usage?.data(using: .utf8)))
        )
        let commands = await host.recordedLifecycle()
        XCTAssertEqual(commands.filter { $0 == "command:get_task_run_evidence" }.count, 1)
        XCTAssertFalse(commands.contains("command:list_events"))
        XCTAssertFalse(commands.contains("command:get_run_capability_disclosures"))

        do {
            _ = try await NativeLocalAgentTaskClient(host: host).taskRunEvidence(
                ownerUserID: "user-1", taskID: "task-2", runID: "another-run"
            )
            XCTFail("Wrong Run evidence was accepted")
        } catch NativeLocalAgentHostError.invalidResponse {}
    }

    func testSharedHookHistoryFixtureContainsOnlySafeDiagnostics() throws {
        let envelope = try JSONDecoder().decode(
            ContractEnvelope<HookHistoryFixtureResult>.self,
            from: fixture("plugin-hook-invocations-success.json")
        )
        let result = try XCTUnwrap(envelope.result)
        let invocation = try XCTUnwrap(result.page.invocations.first)
        XCTAssertEqual(invocation.invocationID, "invocation-1")
        XCTAssertEqual(invocation.eventType, "SessionStart")
        XCTAssertTrue(invocation.isAsync)
        XCTAssertEqual(invocation.durationMs, 12)

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: fixture("plugin-hook-invocations-success.json")
            ) as? [String: Any]
        )
        let resultObject = try XCTUnwrap(object["result"] as? [String: Any])
        let pageObject = try XCTUnwrap(resultObject["page"] as? [String: Any])
        let invocations = try XCTUnwrap(pageObject["invocations"] as? [[String: Any]])
        let diagnostic = try XCTUnwrap(invocations.first)
        for forbidden in [
            "payload_json", "subject_id", "stdout_sha256", "stderr_sha256",
            "stderr_summary", "additional_context",
        ] {
            XCTAssertNil(diagnostic[forbidden], "leaked field: \(forbidden)")
        }
    }

    private func fixture(_ name: String) throws -> Data {
        let clients = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try Data(contentsOf: clients
            .appendingPathComponent("contracts/local-agent/v54/fixtures")
            .appendingPathComponent(name))
    }

    private func normalized(_ data: Data) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: JSONSerialization.jsonObject(with: data),
            options: [.sortedKeys]
        )
    }
}

private struct ContractEnvelope<Result: Decodable>: Decodable {
    let protocolVersion: Int
    let result: Result?

    private enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case result
    }
}

private struct ConversationHistoryFixtureResult: Decodable {
    let type: String
    let page: LocalAgentConversationHistoryPage
}

private struct MessageTaskGraphFixtureResult: Decodable {
    let type: String
    let graph: LocalAgentMessageTaskGraph
}

private struct RunEventsFixtureResult: Decodable {
    let type: String
    let events: [LocalAgentEventRecord]
    let nextCursor: Int64

    private enum CodingKeys: String, CodingKey {
        case type, events
        case nextCursor = "next_cursor"
    }
}

private struct HookHistoryFixtureResult: Decodable {
    let type: String
    let page: HookHistoryFixturePage
}

private struct HookHistoryFixturePage: Decodable {
    let invocations: [HookHistoryFixtureInvocation]
}

private struct HookHistoryFixtureInvocation: Decodable {
    let invocationID: String
    let eventType: String
    let isAsync: Bool
    let durationMs: UInt64

    private enum CodingKeys: String, CodingKey {
        case invocationID = "invocation_id"
        case eventType = "event_type"
        case isAsync = "is_async"
        case durationMs = "duration_ms"
    }
}
