@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension NativeLocalAgentConversationCommandTests {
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
