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
        XCTAssertTrue(pending.conversationDisplayText.contains("需求调研”填写并提交"))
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
        XCTAssertNotEqual(first.replyProjections(sourceUserMessageID: "original").first?.messageID,
                          revised.replyProjections(sourceUserMessageID: "original").first?.messageID)
        XCTAssertEqual(first.replyReplacementKey, revised.replyReplacementKey)
        XCTAssertEqual(revised.replyProjections(sourceUserMessageID: "original").first?.messageID,
                       confirmed.replyProjections(sourceUserMessageID: "original").first?.messageID)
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

    func testTaskGraphTerminalDisplaysTheTaskExecutionFinalContent() {
        let value = LocalAgentJSONValue.object([
            "type": .string("task_graph_terminal"),
            "status": .string("succeeded"),
            "tasks": .array([
                .object([
                    "title": .string("Inspect project"),
                    "status": .string("succeeded"),
                    "terminal_outcome": .object([
                        "content": .string("This is a local finance management application."),
                        "reasoning": .string("internal details must not be displayed"),
                    ]),
                ]),
            ]),
        ])

        XCTAssertEqual(
            value.conversationDisplayText,
            "This is a local finance management application."
        )
        XCTAssertFalse(value.conversationDisplayText.contains("internal details"))
    }

    func testTaskGraphTerminalFormatsMultipleTaskResultsWithTitles() {
        let value = LocalAgentJSONValue.object([
            "type": .string("task_graph_terminal"),
            "tasks": .array([
                .object([
                    "title": .string("Research"),
                    "status": .string("succeeded"),
                    "terminal_outcome": .object(["content": .string("Found the cause.")]),
                ]),
                .object([
                    "title": .string("Review"),
                    "status": .string("failed"),
                    "terminal_outcome": .object(["error": .string("Build failed.")]),
                ]),
            ]),
        ])

        XCTAssertEqual(
            value.conversationDisplayText,
            "### Research\n\nFound the cause.\n\n### Review\n\nBuild failed."
        )
    }

    func testTaskExecutionCallbackMetadataRestoresTaskReplyActions() throws {
        let message = LocalAgentConversationMessageRecord(
            messageID: "task_runner_callback::message-1::task-1::run-1",
            conversationID: "conversation-1",
            turnID: "turn-1",
            ordinal: 2,
            role: "assistant",
            content: .string("我已经处理完了。"),
            metadata: .object([
                "kind": .string("task_execution_callback"),
                "task_runner_async": .object([
                    "message_kind": .string("task_lifecycle_update"),
                    "event": .string("task.completed"),
                    "task_id": .string("task-1"),
                    "run_id": .string("run-1"),
                    "status": .string("succeeded"),
                    "source_session_id": .string("conversation-1"),
                    "source_turn_id": .string("turn-1"),
                    "source_user_message_id": .string("message-1"),
                ]),
            ]),
            createdAtUnixMs: 2
        )

        let reply = try XCTUnwrap(message.replyProjections(sourceUserMessageID: "message-1").first)
        XCTAssertEqual(reply.messageID, message.messageID)
        XCTAssertEqual(reply.text, "我已经处理完了。")
        XCTAssertEqual(reply.taskCallback?.taskID, "task-1")
        XCTAssertEqual(reply.taskCallback?.runID, "run-1")
        XCTAssertEqual(reply.taskCallback?.event, "task.completed")
        XCTAssertEqual(reply.taskCallback?.status, "completed")
        XCTAssertEqual(reply.taskCallback?.sourceSessionID, "conversation-1")
        XCTAssertEqual(reply.taskCallback?.sourceTurnID, "turn-1")
        XCTAssertEqual(reply.taskCallback?.sourceUserMessageID, "message-1")
    }

    func testTaskCallbackPrefersEvidenceDispositionOverCoarseFailedStatus() throws {
        let message = LocalAgentConversationMessageRecord(
            messageID: "task_runner_callback::message-1::task-1::run-1",
            conversationID: "conversation-1",
            turnID: "turn-1",
            ordinal: 2,
            role: "assistant",
            content: .string("我完成了一部分，但还有内容未核验。"),
            metadata: .object([
                "kind": .string("task_execution_callback"),
                "task_runner_async": .object([
                    "event": .string("task.failed"),
                    "task_id": .string("task-1"),
                    "status": .string("failed"),
                    "display_status": .string("evidence_incomplete"),
                ]),
            ]),
            createdAtUnixMs: 2
        )
        let reply = try XCTUnwrap(message.replyProjections(sourceUserMessageID: "message-1").first)
        XCTAssertEqual(reply.taskCallback?.event, "task.failed")
        XCTAssertEqual(reply.taskCallback?.status, "evidence_incomplete")
    }

    func testTaskCallbackPreservesBlockedDeliveryInsteadOfGreenCompletion() throws {
        let message = LocalAgentConversationMessageRecord(
            messageID: "task_runner_callback::message-1::task-1::run-1",
            conversationID: "conversation-1",
            turnID: "turn-1",
            ordinal: 2,
            role: "assistant",
            content: .string("执行已经结束，但方案没有成功写入。"),
            metadata: .object([
                "kind": .string("task_execution_callback"),
                "task_runner_async": .object([
                    "event": .string("task.completed"),
                    "task_id": .string("task-1"),
                    "status": .string("succeeded"),
                    "display_status": .string("result_blocked"),
                ]),
            ]),
            createdAtUnixMs: 2
        )

        let reply = try XCTUnwrap(message.replyProjections(sourceUserMessageID: "message-1").first)
        XCTAssertEqual(reply.taskCallback?.event, "task.completed")
        XCTAssertEqual(reply.taskCallback?.status, "result_blocked")
    }

    func testLegacyTaskGraphTerminalExpandsIntoIndependentTaskCallbacks() {
        let message = LocalAgentConversationMessageRecord(
            messageID: "task-graph:graph-1:1",
            conversationID: "conversation-1",
            turnID: "turn-1",
            ordinal: 2,
            role: "assistant",
            content: .object([
                "type": .string("task_graph_terminal"),
                "tasks": .array([
                    .object([
                        "task_id": .string("task-1"),
                        "title": .string("Research"),
                        "status": .string("succeeded"),
                        "terminal_outcome": .object([
                            "content": .string("Found the cause."),
                            "reasoning": .string("must stay hidden"),
                        ]),
                    ]),
                    .object([
                        "task_id": .string("task-2"),
                        "title": .string("Review"),
                        "status": .string("failed"),
                        "terminal_outcome": .object([
                            "error": .string("Build failed."),
                        ]),
                    ]),
                ]),
            ]),
            metadata: .object(["kind": .string("task_graph_terminal")]),
            createdAtUnixMs: 2
        )

        let replies = message.replyProjections(sourceUserMessageID: "message-1")
        XCTAssertEqual(replies.count, 2)
        XCTAssertEqual(replies.map(\.text), ["Found the cause.", "Build failed."])
        XCTAssertEqual(replies.map(\.taskCallback?.taskID), ["task-1", "task-2"])
        XCTAssertEqual(replies.map(\.taskCallback?.event), ["task.completed", "task.failed"])
        XCTAssertEqual(replies.map(\.taskCallback?.status), ["completed", "failed"])
        XCTAssertTrue(replies.allSatisfy { !$0.text.contains("must stay hidden") })
        XCTAssertTrue(replies.allSatisfy {
            $0.taskCallback?.sourceUserMessageID == "message-1"
                && $0.taskCallback?.sourceTurnID == "turn-1"
        })
    }

    func testAggregatedTaskGraphTerminalStaysOneMainChatReply() throws {
        let message = LocalAgentConversationMessageRecord(
            messageID: "task-graph:graph-2:1",
            conversationID: "conversation-1",
            turnID: "turn-1",
            ordinal: 2,
            role: "assistant",
            content: .object([
                "type": .string("task_graph_terminal"),
                "notification_policy": .string("graph_summary"),
                "summary": .string("全部 2 个任务均已完成。\n\n- 实现 [成功]\n- 验证 [成功]"),
                "tasks": .array([
                    .object([
                        "task_id": .string("task-1"),
                        "title": .string("实现"),
                        "status": .string("succeeded"),
                    ]),
                    .object([
                        "task_id": .string("task-2"),
                        "title": .string("验证"),
                        "status": .string("succeeded"),
                    ]),
                ]),
            ]),
            metadata: .object([
                "kind": .string("task_graph_terminal"),
                "notification_policy": .string("graph_summary"),
            ]),
            createdAtUnixMs: 2
        )

        XCTAssertEqual(message.content.conversationDisplayText, "全部 2 个任务均已完成。\n\n- 实现 [成功]\n- 验证 [成功]")
        let replies = message.replyProjections(sourceUserMessageID: "message-1")
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies[0].messageID, message.messageID)
        XCTAssertNil(replies[0].taskCallback)
        XCTAssertEqual(replies[0].text, message.content.conversationDisplayText)
    }

    func testProgressSummaryPrefersCompleteDeliveryOverPreviewAndStaysOneReply() throws {
        let full = "# 完整报告\n\n" + String(repeating: "验证证据，不应截断。\n", count: 1800)
            + "\n```python\nprint('ok')\n```\n最终结论"
        let message = LocalAgentConversationMessageRecord(
            messageID: "task-graph:progress:1", conversationID: "conversation-1", turnID: "turn-1",
            ordinal: 5, role: "assistant",
            content: .object([
                "type": .string("task_graph_terminal"),
                "notification_policy": .string("progress_summary"),
                "summary": .string("短预览"), "delivery_text": .string(full),
                "tasks": .array([.object(["task_id": .string("final"), "title": .string("综合")])]),
            ]),
            metadata: .object(["kind": .string("task_graph_terminal")]), createdAtUnixMs: 3
        )
        XCTAssertEqual(message.content.conversationDisplayText, full)
        let replies = message.replyProjections(sourceUserMessageID: "message-1")
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies[0].text, full)
        XCTAssertNil(replies[0].taskCallback)
        XCTAssertEqual(replies[0].messageID, message.messageID)
    }

    func testConversationKeepsOnlyLatestTerminalGenerationForEachTaskGraph() {
        func message(
            id: String,
            ordinal: UInt64,
            graphID: String? = nil,
            summary: String
        ) -> LocalAgentConversationMessageRecord {
            let content: LocalAgentJSONValue
            let metadata: LocalAgentJSONValue
            if let graphID {
                content = .object([
                    "type": .string("task_graph_terminal"),
                    "graph_id": .string(graphID),
                    "summary": .string(summary),
                ])
                metadata = .object([
                    "kind": .string("task_graph_terminal"),
                    "graph_id": .string(graphID),
                ])
            } else {
                content = .string(summary)
                metadata = .object([:])
            }
            return LocalAgentConversationMessageRecord(
                messageID: id,
                conversationID: "conversation-1",
                turnID: "turn-1",
                ordinal: ordinal,
                role: "assistant",
                content: content,
                metadata: metadata,
                createdAtUnixMs: Int64(ordinal) * 1_000
            )
        }

        let visible = NativeLocalAgentConversationService.coalescingTaskGraphTerminalMessages([
            message(id: "graph-a-1", ordinal: 2, graphID: "graph-a", summary: "旧阻塞总结"),
            message(id: "handoff", ordinal: 3, summary: "正在继续处理"),
            message(id: "graph-b-1", ordinal: 4, graphID: "graph-b", summary: "另一任务总结"),
            message(id: "graph-a-2", ordinal: 5, graphID: "graph-a", summary: "最新取消总结"),
        ])

        XCTAssertEqual(visible.map(\.messageID), ["handoff", "graph-b-1", "graph-a-2"])
        XCTAssertEqual(visible.map(\.content.conversationDisplayText), [
            "正在继续处理", "另一任务总结", "最新取消总结",
        ])
    }

    func testEmptyDeliveryFallsBackToLegacySummary() {
        let value = LocalAgentJSONValue.object([
            "type": .string("task_graph_terminal"), "delivery_text": .string(" \n "),
            "summary": .string("旧汇总"), "tasks": .array([]),
        ])
        XCTAssertEqual(value.conversationDisplayText, "旧汇总")
    }

    func testResumedMainRunShowsOnlyItsNewestTerminalGeneration() {
        func message(id: String, ordinal: UInt64, runID: String?, callback: Bool = false)
            -> LocalAgentConversationMessageRecord {
            var metadata: [String: LocalAgentJSONValue] = [:]
            if let runID { metadata["run_id"] = .string(runID) }
            if callback {
                metadata["task_runner_async"] = .object(["task_id": .string("task-1")])
            }
            return .init(
                messageID: id,
                conversationID: "conversation-1",
                turnID: "turn-1",
                ordinal: ordinal,
                role: "assistant",
                content: .string(id),
                metadata: .object(metadata),
                createdAtUnixMs: Int64(ordinal) * 1_000
            )
        }

        let visible = NativeLocalAgentConversationService.coalescingMainRunTerminalMessages([
            message(id: "old-handoff", ordinal: 2, runID: "run-1"),
            message(id: "callback", ordinal: 3, runID: "task-run", callback: true),
            message(id: "new-handoff", ordinal: 4, runID: "run-1"),
        ])
        XCTAssertEqual(visible.map(\.messageID), ["callback", "new-handoff"])
    }

    func testRepliesFollowDurableOrderInsteadOfForcingMainChatBeforeCallbacks() {
        let date = Date(timeIntervalSince1970: 1)
        let callback: (String, String, UInt64) -> ConversationAssistantReply = { id, status, ordinal in
            ConversationAssistantReply(
                message: .init(
                    id: id, role: .assistant, text: id, createdAt: date,
                    storageOrdinal: ordinal
                ),
                taskCallback: .init(taskID: id, status: status)
            )
        }
        let handoff = ConversationAssistantReply(
            message: .init(
                id: "handoff",
                role: .assistant,
                text: "我已经安排任务，完成后会回复。",
                createdAt: date,
                storageOrdinal: 4
            )
        )

        let ordered = NativeLocalAgentConversationService.orderedConversationReplies([
            callback("task-running", "running", 2),
            callback("task-cancelled", "cancelled", 3),
            handoff,
            callback("task-completed", "completed", 5),
        ])

        XCTAssertEqual(
            ordered.map(\.id),
            ["task-running", "task-cancelled", "handoff", "task-completed"]
        )
        XCTAssertNil(ordered[2].taskCallback)
    }

    func testGraphDeliveryFollowsProgressAndRetryGenerationsKeepDurableOrder() {
        let date = Date(timeIntervalSince1970: 1)
        let plain: (String, UInt64) -> ConversationAssistantReply = { id, ordinal in
            .init(message: .init(
                id: id, role: .assistant, text: id, createdAt: date,
                storageOrdinal: ordinal
            ))
        }
        let progress: (String, UInt64) -> ConversationAssistantReply = { id, ordinal in
            .init(message: .init(
                id: id, role: .assistant, text: id, createdAt: date,
                storageOrdinal: ordinal
            ),
                  taskCallback: .init(taskID: id, status: "completed"))
        }
        let replies = [progress("first-run", 2), plain("handoff", 1), plain("task-graph:graph:1", 3),
                       progress("retry-run", 4), plain("task-graph:graph:2", 5)]
        let ordered = NativeLocalAgentConversationService.orderedConversationReplies(replies)
        XCTAssertEqual(ordered.map(\.id), ["handoff", "first-run", "task-graph:graph:1", "retry-run", "task-graph:graph:2"])
        XCTAssertNil(ordered.last?.taskCallback)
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
        if commandType == "create_conversation" {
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
