@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class NativeLocalAgentConversationCommandTests: XCTestCase {
    func testCompanionConversationTextBoundsOversizedMessages() {
        let oversized = String(repeating: "内容", count: 15_000)
        let result = NativeLocalConnectorService.conversationText(.string(oversized))

        XCTAssertLessThan(result.count, oversized.count)
        XCTAssertTrue(result.hasPrefix(String(oversized.prefix(20_000))))
        XCTAssertTrue(result.hasSuffix("请在桌面端查看完整内容）"))
    }

    func testRequirementSurveyNoticeHasNoInternalIDsOrRawAnswers() {
        let pending = LocalAgentJSONValue.object([
            "type": .string("requirement_survey_status"), "survey_title": .string("明确 MVP 目标"),
            "status": .string("open"), "survey_id": .string("internal-id"),
        ])
        XCTAssertTrue(pending.conversationDisplayText.contains("明确 MVP 目标"))
        XCTAssertTrue(pending.conversationDisplayText.contains("请在此填写并提交"))
        XCTAssertFalse(pending.conversationDisplayText.contains("internal-id"))
        let resolved = LocalAgentJSONValue.object([
            "type": .string("requirement_survey_status"), "survey_title": .string("明确 MVP 目标"),
            "status": .string("resolved"),
        ])
        XCTAssertTrue(resolved.conversationDisplayText.contains("已提交"))
        let planWaiting = LocalAgentJSONValue.object([
            "type": .string("requirement_survey_status"), "survey_title": .string("明确 MVP 目标"),
            "status": .string("plan_waiting"),
            "plan_revision": .number(2),
        ])
        XCTAssertTrue(planWaiting.conversationDisplayText.contains("第 2 版待你确认"))
        XCTAssertTrue(planWaiting.conversationDisplayText.contains("审阅并确认"))
        let planConfirmed = LocalAgentJSONValue.object([
            "type": .string("requirement_survey_status"), "survey_title": .string("明确 MVP 目标"),
            "status": .string("plan_confirmed"),
        ])
        XCTAssertTrue(planConfirmed.conversationDisplayText.contains("方案已确认"))
        let cancelled = LocalAgentJSONValue.object([
            "type": .string("requirement_survey_status"), "survey_title": .string("明确 MVP 目标"),
            "status": .string("cancelled"),
        ])
        XCTAssertTrue(cancelled.conversationDisplayText.contains("已取消"))
        XCTAssertFalse(cancelled.conversationDisplayText.contains("填写并提交"))
    }

    func testRevisedPlanNoticeReplacesThePreviousVersionAndOffersReviewUntilConfirmed() throws {
        func notice(revision: Int, status: String) throws -> LocalAgentConversationMessageRecord {
            let data = try JSONSerialization.data(withJSONObject: [
                "message_id": "plan-review-status:1", "conversation_id": "conversation-1",
                "turn_id": "turn-1", "ordinal": revision + 1, "role": "assistant",
                "content": ["type": "requirement_survey_status", "survey_title": "实施方案",
                            "status": status, "plan_revision": revision],
                "metadata": ["kind": "requirement_survey_status", "survey_id": "survey-1"],
                "created_at_unix_ms": 1_000,
            ])
            return try JSONDecoder().decode(LocalAgentConversationMessageRecord.self, from: data)
        }
        let first = try notice(revision: 1, status: "plan_waiting")
        let revised = try notice(revision: 2, status: "plan_waiting")
        let confirmed = try notice(revision: 2, status: "plan_confirmed")
        XCTAssertEqual(revised.planReviewSurveyID, "survey-1")
        XCTAssertNil(confirmed.planReviewSurveyID)
        XCTAssertEqual(confirmed.requirementActionID, "survey-1")
        XCTAssertNotEqual(first.replyProjections(sourceUserMessageID: "original").first?.messageID,
                          revised.replyProjections(sourceUserMessageID: "original").first?.messageID)
        XCTAssertEqual(first.replyReplacementKey, revised.replyReplacementKey)
        XCTAssertEqual(revised.replyProjections(sourceUserMessageID: "original").first?.messageID,
                       confirmed.replyProjections(sourceUserMessageID: "original").first?.messageID)
    }

    func testSharedProjectionMatchesOriginalMacTimelineAndKeepsNativeActions() async throws {
        let host = ConversationCommandHostStub()
        let service = NativeLocalAgentConversationService(
            host: host,
            attachmentRootURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            runtimeSettings: NativeLocalAgentConversationRuntimeSettingsService(host: host)
        )
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../contracts/local-agent/v54/fixtures/conversation-presentation-success.json")
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let result = try XCTUnwrap(envelope["result"] as? [String: Any])
        var page = try XCTUnwrap(result["page"] as? [String: Any])
        func decode(_ input: [String: Any]) throws -> LocalAgentConversationHistoryPage {
            try JSONDecoder().decode(LocalAgentConversationHistoryPage.self, from: JSONSerialization.data(withJSONObject: input))
        }
        page["active_task_turn_ids"] = ["turn-1"]
        let projected = try decode(page)
        XCTAssertEqual(projected.nextBeforeCursor, "opaque-page-2")
        XCTAssertNil(projected.unavailableTurnIDs)
        XCTAssertEqual(projected.pendingTurnIDs, ["turn-1"])
        page.removeValue(forKey: "pending_turn_ids")
        XCTAssertNil(try decode(page).pendingTurnIDs)
        page["unavailable_turn_ids"] = ["damaged"]
        XCTAssertEqual(try decode(page).unavailableTurnIDs, ["damaged"])
        let turns = await service.mapTurns(projected)
        page.removeValue(forKey: "visible_replies")
        let original = await service.mapTurns(try decode(page))
        XCTAssertEqual(turns, original)
        XCTAssertEqual(turns.map(\.hasStoredTaskGraph), [true, false])
        XCTAssertEqual(turns.map(\.hasActiveTaskGraph), [true, false])
        page.removeValue(forKey: "active_task_turn_ids")
        page.removeValue(forKey: "task_graph_turn_ids")
        let legacy = await service.mapTurns(try decode(page))
        XCTAssertTrue(legacy.allSatisfy { $0.hasStoredTaskGraph == nil && $0.hasActiveTaskGraph == nil })
        let turn = try XCTUnwrap(turns.first)
        XCTAssertEqual(turn.assistantReplies.map(\.id), [
            "callback", "latest-main", "delivery", "legacy::task-A", "legacy::task-B", "review:2",
        ])
        XCTAssertEqual(turn.assistantReplies.compactMap { $0.taskCallback?.taskID }, ["task-1", "task-A", "task-B"])
        XCTAssertEqual(turn.assistantReplies.last?.planReviewSurveyID, "survey-1")
        XCTAssertEqual(turn.additionalUserMessages.first?.attachments.first?.id, "attachment-1")

        // A present but empty projection is authoritative, even with raw audit rows.
        page["visible_replies"] = []
        let empty = await service.mapTurns(try decode(page))
        XCTAssertTrue(empty.allSatisfy { $0.assistantReplies.isEmpty })
    }

    func testRoutingHintClassifiesWritebacksIndependentlyOfEventName() {
        let event = LocalAgentEventRecord(
            cursor: 1, eventID: "event", runID: "run", eventType: "future_event",
            payload: .object(["conversation_change": .string("writeback")]), createdAtUnixMs: 100
        )
        XCTAssertEqual(NativeLocalAgentConversationService.conversationChange(event), "writeback")
    }

    func testHistoryMapsEverySameTurnUserMessageIncludingAttachmentOnlyGuidance() async throws {
        let host = ConversationCommandHostStub()
        let service = NativeLocalAgentConversationService(
            host: host,
            attachmentRootURL: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString),
            runtimeSettings: NativeLocalAgentConversationRuntimeSettingsService(host: host)
        )
        func message(_ id: String, _ ordinal: Int, _ role: String, _ content: String) -> [String: Any] {
            ["message_id": id, "conversation_id": "conversation-1", "turn_id": "turn-1",
             "ordinal": ordinal, "role": role, "content": content, "metadata": [:],
             "created_at_unix_ms": ordinal * 1_000]
        }
        let data = try JSONSerialization.data(withJSONObject: [
            "conversation": ["conversation_id": "conversation-1", "owner_user_id": "user-1",
                             "title": "Test", "version": 4, "created_at_unix_ms": 1, "updated_at_unix_ms": 4_000],
            "turns": [["turn_id": "turn-1", "conversation_id": "conversation-1",
                       "user_message_id": "original", "run_id": "run-1", "status": "running",
                       "created_at_unix_ms": 1_000, "updated_at_unix_ms": 4_000]],
            // Deliberately unsorted: mapping must use storage ordinals.
            "messages": [message("attachment-only", 4, "user", ""), message("guidance", 3, "user", "别发布"),
                         message("original", 1, "user", "原要求"), message("reply", 2, "assistant", "已开始")],
            "attachments": [["attachment_id": "attachment-1", "conversation_id": "conversation-1",
                             "turn_id": "turn-1", "message_id": "attachment-only", "ordinal": 1,
                             "display_name": "brief.txt", "media_type": "text/plain", "byte_size": 1,
                             "sha256": String(repeating: "a", count: 64),
                             "authorized_local_ref": "local-attachment:00000000-0000-0000-0000-000000000001",
                             "metadata": [:], "created_at_unix_ms": 4_000]],
        ])
        let page = try JSONDecoder().decode(LocalAgentConversationHistoryPage.self, from: data)
        let mapped = await service.mapTurns(page)
        let turn = try XCTUnwrap(mapped.first)
        XCTAssertEqual(turn.userMessage.id, "original")
        XCTAssertEqual(turn.additionalUserMessages.map(\.id), ["guidance", "attachment-only"])
        XCTAssertEqual(turn.additionalUserMessages.first?.text, "别发布")
        XCTAssertEqual(turn.additionalUserMessages.map(\.storageOrdinal), [3, 4])
        XCTAssertEqual(turn.additionalUserMessages.last?.attachments.first?.id, "attachment-1")
        XCTAssertTrue(
            turn.additionalUserMessages.last?.attachments.first?.localURL?.isFileURL == true
        )
        XCTAssertTrue(turn.userMessage.attachments.isEmpty)
        XCTAssertEqual(turn.resolvedMessageTaskLookup.sourceUserMessageID, "original")
        let refreshed = await service.mapTurns(page)
        XCTAssertEqual(refreshed, mapped)
    }

    func testHistoryKeepsIncompleteTurnSoTaskCallbacksAreNotLost() async throws {
        let host = ConversationCommandHostStub()
        let service = NativeLocalAgentConversationService(
            host: host,
            attachmentRootURL: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent(UUID().uuidString),
            runtimeSettings: NativeLocalAgentConversationRuntimeSettingsService(host: host)
        )
        let data = try JSONSerialization.data(withJSONObject: [
            "conversation": [
                "conversation_id": "conversation-1", "owner_user_id": "user-1",
                "title": "Test", "version": 1,
                "created_at_unix_ms": 1, "updated_at_unix_ms": 2,
            ],
            "turns": [[
                "turn_id": "turn-1", "conversation_id": "conversation-1",
                "user_message_id": "missing-user", "run_id": "run-1",
                "status": "succeeded", "created_at_unix_ms": 1,
                "updated_at_unix_ms": 2,
            ]],
            "messages": [[
                "message_id": "assistant-1", "conversation_id": "conversation-1",
                "turn_id": "turn-1", "ordinal": 2, "role": "assistant",
                "content": "orphaned reply", "metadata": [:],
                "created_at_unix_ms": 2,
            ]],
            "attachments": [],
        ])
        let page = try JSONDecoder().decode(LocalAgentConversationHistoryPage.self, from: data)

        let mapped = await service.mapTurns(page)

        XCTAssertEqual(mapped.count, 1)
        XCTAssertEqual(mapped[0].userMessage.id, "missing-user")
        XCTAssertEqual(mapped[0].userMessage.text, "")
        XCTAssertEqual(mapped[0].finalAssistantMessage?.text, "orphaned reply")
    }

    func testCreateConversationPersistsTypedProjectBinding() async throws {
        let host = ConversationCommandHostStub()
        let client = NativeLocalAgentConversationClient(host: host)
        let detail = try await client.create(
            ownerUserID: "user-1",
            conversationID: "conversation-project-1",
            title: "Project 1",
            resource: .init(kind: .project, resourceID: "project-1")
        )

        XCTAssertEqual(detail.conversation.resource?.kind, .project)
        XCTAssertEqual(detail.conversation.resource?.resourceID, "project-1")
        let command = try await host.lastCommandObject()
        guard case let .object(resource) = command["resource"] else {
            return XCTFail("Expected typed resource binding")
        }
        XCTAssertEqual(resource["kind"], .string("project"))
        XCTAssertEqual(resource["resource_id"], .string("project-1"))
    }

    func testStartTurnEncodesCompleteVersionedCommand() async throws {
        let host = ConversationCommandHostStub()
        let client = NativeLocalAgentConversationClient(host: host)
        let result = try await client.startTurn(.init(
            ownerUserID: "user-1",
            conversationID: "conversation-1",
            expectedConversationVersion: 3,
            turnID: "turn-1",
            messageID: "message-1",
            runID: "run-1",
            message: "Inspect the project",
            messageMetadata: .object(["source": .string("main_chat")]),
            modelConfigRef: "model-1",
            modelConfigRevision: "model-revision-1",
            capabilityPolicyRevision: "capability-revision-1",
            maxIterations: 12
        ))

        XCTAssertEqual(result.turn.runID, "run-1")
        let command = try await host.lastCommandObject()
        XCTAssertEqual(command["type"], .string("start_conversation_turn"))
        XCTAssertEqual(command["owner_user_id"], .string("user-1"))
        XCTAssertEqual(command["expected_conversation_version"], .number(3))
        XCTAssertEqual(command["model_config_revision"], .string("model-revision-1"))
        XCTAssertEqual(command["max_iterations"], .number(12))
    }

    func testStartTurnEncodesAtomicConversationSeed() async throws {
        let host = ConversationCommandHostStub()
        let client = NativeLocalAgentConversationClient(host: host)
        _ = try await client.startTurn(.init(
            ownerUserID: "user-1",
            conversationID: "conversation-1",
            expectedConversationVersion: 1,
            conversationIfMissing: .init(
                title: "Project 1 · First task"
            ),
            turnID: "turn-1",
            messageID: "message-1",
            runID: "run-1",
            message: "Inspect the project",
            modelConfigRef: "model-1",
            modelConfigRevision: "model-revision-1",
            capabilityPolicyRevision: "capability-revision-1"
        ))

        let command = try await host.lastCommandObject()
        guard case let .object(seed) = command["conversation_if_missing"] else {
            return XCTFail("Expected an atomic conversation seed")
        }
        XCTAssertEqual(seed["conversation_id"], .string("conversation-1"))
        XCTAssertEqual(seed["owner_user_id"], .string("user-1"))
        XCTAssertEqual(seed["title"], .string("Project 1 · First task"))
        XCTAssertNil(seed["resource"])
    }

    func testCancelTurnUsesExpectedVersionsAndReason() async throws {
        let host = ConversationCommandHostStub()
        let client = NativeLocalAgentConversationClient(host: host)
        let result = try await client.cancelTurn(
            ownerUserID: "user-1",
            conversationID: "conversation-1",
            expectedConversationVersion: 4,
            turnID: "turn-1",
            expectedRunVersion: 7,
            reason: "user requested stop"
        )

        XCTAssertEqual(result.turn.status, "cancelled")
        let command = try await host.lastCommandObject()
        XCTAssertEqual(command["type"], .string("cancel_conversation_turn"))
        XCTAssertEqual(command["expected_run_version"], .number(7))
        XCTAssertEqual(command["reason"], .string("user requested stop"))
    }

    func testConversationEventFilterIgnoresOtherRunsAndFindsNewTurns() {
        let unrelated = LocalAgentEventRecord(
            cursor: 1,
            eventID: "event-unrelated",
            runID: "run-other",
            eventType: "run_succeeded",
            payload: .object(["conversation_id": .string("conversation-other")]),
            createdAtUnixMs: 1
        )
        XCTAssertFalse(NativeLocalAgentConversationService.eventsAffectConversation(
            [unrelated],
            conversationID: "conversation-1",
            knownRunIDs: ["run-1"]
        ))

        let knownRun = LocalAgentEventRecord(
            cursor: 2,
            eventID: "event-known",
            runID: "run-1",
            eventType: "run_succeeded",
            payload: nil,
            createdAtUnixMs: 2
        )
        XCTAssertTrue(NativeLocalAgentConversationService.eventsAffectConversation(
            [knownRun],
            conversationID: "conversation-1",
            knownRunIDs: ["run-1"]
        ))

        let newTurn = LocalAgentEventRecord(
            cursor: 3,
            eventID: "event-new-turn",
            runID: "run-2",
            eventType: "conversation_turn_started",
            payload: .object(["conversation_id": .string("conversation-1")]),
            createdAtUnixMs: 3
        )
        XCTAssertTrue(NativeLocalAgentConversationService.eventsAffectConversation(
            [newTurn],
            conversationID: "conversation-1",
            knownRunIDs: ["run-1"]
        ))
    }

    func testSharedRoutingUsesTheCurrentConversationAndAppliesLateTerminalWrites() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../contracts/local-agent/v53/fixtures/conversation-routing-success.json")
        struct Page: Decodable {
            struct Result: Decodable { let events: [LocalAgentEventRecord] }
            let result: Result
        }
        let events = try JSONDecoder().decode(Page.self, from: Data(contentsOf: url)).result.events
        let changed = try XCTUnwrap(NativeLocalAgentConversationService.projectedHistoryUpdate(
            events, conversationID: "c", observedVersion: 6
        ))
        XCTAssertEqual(changed.version, 7)
        XCTAssertEqual(changed.signal?.localHistoryTurnIDs, ["one", "three", "four"])
        let late = try XCTUnwrap(NativeLocalAgentConversationService.projectedHistoryUpdate(
            events, conversationID: "c", observedVersion: 7
        ))
        XCTAssertEqual(late.signal?.localHistoryTurnIDs, ["three", "four"])
        for index in [0, 2, 5] {
            let page = try XCTUnwrap(NativeLocalAgentConversationService.projectedHistoryUpdate(
                [events[index]], conversationID: "c", observedVersion: 6
            ))
            XCTAssertNil(page.signal)
        }
        XCTAssertEqual(NativeLocalAgentConversationService.taskGraphSignal(
            events, conversationID: "c"
        )?.taskGraphTurnIDs, ["two"])
        let unknown = LocalAgentEventRecord(
            cursor: 7, eventID: "unmapped", runID: "callback", eventType: "task_graph_written_back",
            payload: .object([
                "conversation_id": .string("c"), "conversation_version": .number(7),
                "history_refresh": .string("always")
            ]), createdAtUnixMs: 1006
        )
        let mixed = try XCTUnwrap(NativeLocalAgentConversationService.projectedHistoryUpdate(
            events + [unknown], conversationID: "c", observedVersion: 7
        ))
        XCTAssertEqual(mixed.signal?.localHistoryTurnIDs, [])
        let legacy = LocalAgentEventRecord(
            cursor: 1, eventID: "e", runID: "r", eventType: "run_succeeded", payload: nil, createdAtUnixMs: 1
        )
        XCTAssertNil(NativeLocalAgentConversationService.projectedHistoryUpdate(
            [legacy], conversationID: "c", observedVersion: 6
        ))
    }

    func testContextHeaderIsOptInAndScoped() async throws {
        let host = ConversationCommandHostStub()
        let client = NativeLocalAgentConversationClient(host: host)
        _ = try await client.context(ownerUserID: "user-1", conversationID: "conversation-project-1")
        let full = try await host.lastCommandObject()
        XCTAssertNil(full["header_only"])
        _ = try await client.context(ownerUserID: "user-1", conversationID: "conversation-project-1", headerOnly: true)
        let header = try await host.lastCommandObject()
        XCTAssertEqual(header["header_only"], .bool(true))
        do {
            _ = try await client.context(ownerUserID: "other", conversationID: "conversation-project-1", headerOnly: true)
            XCTFail("foreign context must be rejected")
        } catch NativeLocalAgentHostError.invalidResponse {}
    }

    func testTaskActivityIsCoalescedAndScopedWithoutAChatWriteback() throws {
        func event(_ turn: String, conversation: String = "session-1") -> LocalAgentEventRecord {
            .init(
                cursor: 1, eventID: turn, runID: "task-run", eventType: "run_claimed",
                payload: .object([
                    "conversation_id": .string(conversation), "task_turn_id": .string(turn),
                    "conversation_change": .string("other"),
                ]),
                createdAtUnixMs: 1
            )
        }
        let signal = try XCTUnwrap(NativeLocalAgentConversationService.taskGraphSignal(
            [event("turn-1"), event("turn-1"), event("turn-2"), event("foreign", conversation: "other")],
            conversationID: "session-1"
        ))
        XCTAssertEqual(signal.taskGraphTurnIDs, ["turn-1", "turn-2"])
        XCTAssertNil(signal.localHistoryTurnIDs)
        XCTAssertNil(NativeLocalAgentConversationService.taskGraphSignal(
            [event(" "), event("foreign", conversation: "other")], conversationID: "session-1"
        ))
    }

    func testTaskAskUserEventCreatesConversationPromptRealtimeSignal() throws {
        let event = LocalAgentEventRecord(
            cursor: 8,
            eventID: "event-ask-user",
            runID: "task-run-1",
            eventType: "user_input_requested",
            payload: .object([
                "conversation_id": .string("conversation-1"),
                "turn_id": .string("turn-1"),
                "prompt": .object(["title": .string("请补充信息")]),
            ]),
            createdAtUnixMs: 1_000
        )

        let signal = try XCTUnwrap(
            NativeLocalAgentConversationService.askUserPromptSignals(
                [event],
                conversationID: "conversation-1"
            ).first
        )

        XCTAssertEqual(signal.eventID, "event-ask-user")
        XCTAssertEqual(signal.eventSequence, 8)
        XCTAssertEqual(signal.sessionID, "conversation-1")
        XCTAssertEqual(signal.turnID, "turn-1")
        XCTAssertEqual(signal.askUserPromptUpdate?.promptID, "local-ask:task-run-1")
        XCTAssertEqual(signal.askUserPromptUpdate?.status, .pending)
        XCTAssertTrue(NativeLocalAgentConversationService.askUserPromptSignals(
            [event],
            conversationID: "conversation-other"
        ).isEmpty)
    }

    func testMemoryTranscriptSyncEventForcesExactConversationReconcile() throws {
        let event = LocalAgentEventRecord(
            cursor: 9,
            eventID: "event-memory-synced",
            runID: "run-1",
            eventType: "memory_transcript_record_synced",
            payload: .object([
                "conversation_id": .string("conversation-1"),
                "memory_record_id": .string("assistant-1"),
            ]),
            createdAtUnixMs: 2_000
        )

        let signal = try XCTUnwrap(
            NativeLocalAgentConversationService.memoryTranscriptSyncSignal(
                [event],
                conversationID: "conversation-1"
            )
        )
        XCTAssertEqual(signal.eventID, "event-memory-synced")
        XCTAssertEqual(signal.eventSequence, 9)
        XCTAssertEqual(signal.sessionID, "conversation-1")
        XCTAssertEqual(signal.kind, .reconcile)
        XCTAssertEqual(signal.eventName, "memory_transcript_record_synced")
        XCTAssertNil(NativeLocalAgentConversationService.memoryTranscriptSyncSignal(
            [event],
            conversationID: "conversation-other"
        ))
    }
}

private actor ConversationCommandHostStub: LocalAgentHostClientServicing {
    private var commands: [Data] = []

    func start(ownerUserID: String) async throws {}

    func stop() async {}

    func request(command: Data) async throws -> Data {
        commands.append(command)
        let value = try JSONSerialization.jsonObject(with: command) as? [String: Any]
        let commandType = value?["type"] as? String
        if commandType == "create_conversation" || commandType == "get_conversation_context" {
            let resource = value?["resource"] ?? NSNull()
            let response: [String: Any] = [
                "type": "conversation",
                "conversation": [
                    "conversation": [
                        "conversation_id": "conversation-project-1",
                        "owner_user_id": "user-1",
                        "title": "Project 1",
                        "resource": resource,
                        "version": 1,
                        "created_at_unix_ms": 1,
                        "updated_at_unix_ms": 1,
                    ],
                    "turns": [],
                    "messages": [],
                    "attachments": [],
                ],
            ]
            return try JSONSerialization.data(withJSONObject: response)
        }
        let cancelled = commandType == "cancel_conversation_turn"
        let responseType = commandType == "start_conversation_turn"
            ? "conversation_turn_started"
            : "conversation_turn_updated"
        let message: Any = cancelled ? NSNull() : [
            "message_id": "message-1",
            "conversation_id": "conversation-1",
            "turn_id": "turn-1",
            "ordinal": 1,
            "role": "user",
            "content": ["text": "Inspect the project"],
            "metadata": [:],
            "created_at_unix_ms": 1,
        ]
        let response: [String: Any] = [
            "type": responseType,
            "result": [
                "conversation": [
                    "conversation_id": "conversation-1",
                    "owner_user_id": "user-1",
                    "title": "Local conversation",
                    "version": cancelled ? 5 : 4,
                    "created_at_unix_ms": 1,
                    "updated_at_unix_ms": 2,
                ],
                "turn": [
                    "turn_id": "turn-1",
                    "conversation_id": "conversation-1",
                    "user_message_id": "message-1",
                    "run_id": "run-1",
                    "status": cancelled ? "cancelled" : "running",
                    "created_at_unix_ms": 1,
                    "updated_at_unix_ms": 2,
                ],
                "message": message,
                "attachments": [],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: response)
    }

    func lastCommandObject() throws -> [String: LocalAgentJSONValue] {
        guard let command = commands.last else {
            throw CocoaError(.fileNoSuchFile)
        }
        let value = try JSONDecoder().decode(LocalAgentJSONValue.self, from: command)
        guard case let .object(object) = value else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return object
    }
}
