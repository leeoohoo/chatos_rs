import ChatOSCore
import Foundation
import XCTest
@testable import ChatOSApp

final class ConversationGuidanceTimelineTests: XCTestCase {
    func testGuidanceGetsIndependentStableBubbleBetweenReplies() {
        let turn = sampleTurn()
        let items = build(turn)
        XCTAssertEqual(items.map(\.id), [
            "turn-1", "turn-turn-1-reply-reply-1", "turn-turn-1-user-guidance-1",
            "turn-turn-1-user-guidance-2", "turn-turn-1-reply-reply-2"
        ])
        XCTAssertEqual(Set(items.map(\.id)).count, items.count)
        XCTAssertEqual(build(turn).map(\.id), items.map(\.id))
        guard case let .additionalUser(_, message) = items[2] else {
            return XCTFail("Expected separate guidance bubble")
        }
        XCTAssertEqual(message.text, "追加要求")
    }

    func testGuidanceShowsBeforeAnyReplyAndKeepsAttachmentOnlyMessage() {
        var turn = sampleTurn()
        turn.assistantReplies = []
        let items = build(turn)
        XCTAssertEqual(items.count, 3)
        guard case let .additionalUser(_, message) = items[2] else {
            return XCTFail("Expected attachment-only guidance bubble")
        }
        XCTAssertEqual(message.text, "")
        XCTAssertEqual(message.attachments.first?.id, "attachment-1")
    }

    func testGuidanceAfterFinalReplyIsNotDropped() {
        var turn = sampleTurn()
        turn.assistantReplies = Array(turn.assistantReplies.prefix(1))
        XCTAssertEqual(build(turn).last?.id, "turn-turn-1-user-guidance-2")
    }

    func testStorageOrdinalsDisambiguateSameTimestampWrites() {
        var turn = sampleTurn()
        turn.userMessage.storageOrdinal = 1
        for index in turn.additionalUserMessages.indices {
            turn.additionalUserMessages[index].storageOrdinal = UInt64(index + 3)
            turn.additionalUserMessages[index].createdAt = .distantPast
        }
        for index in turn.assistantReplies.indices {
            turn.assistantReplies[index].message.storageOrdinal = index == 0 ? 2 : 5
            turn.assistantReplies[index].message.createdAt = .distantPast
        }
        XCTAssertEqual(build(turn).map(\.id), [
            "turn-1", "turn-turn-1-reply-reply-1", "turn-turn-1-user-guidance-1",
            "turn-turn-1-user-guidance-2", "turn-turn-1-reply-reply-2"
        ])
    }

    func testMessagesFromOverlappingTurnsAreMergedByGlobalStorageOrdinal() {
        func message(
            _ id: String,
            _ ordinal: UInt64,
            _ role: ChatMessage.Role,
            _ text: String
        ) -> ChatMessage {
            .init(
                id: id,
                role: role,
                text: text,
                createdAt: Date(timeIntervalSince1970: Double(ordinal)),
                storageOrdinal: ordinal
            )
        }
        let longRunningTurn = ConversationTurn(
            id: "turn-1", sessionID: "session-1", sequence: 1, revision: 1,
            userMessage: message("user-1", 1, .user, "开始长任务"),
            additionalUserMessages: [message("late-guidance", 6, .user, "确认了")],
            assistantReplies: [.init(message: message("delivery", 3, .assistant, "阶段交付"))],
            status: .streaming, startedAt: Date(timeIntervalSince1970: 1)
        )
        let newerTurn = ConversationTurn(
            id: "turn-2", sessionID: "session-1", sequence: 4, revision: 1,
            userMessage: message("user-2", 4, .user, "做设计图"),
            assistantReplies: [.init(message: message("reply-2", 5, .assistant, "已开始"))],
            status: .streaming, startedAt: Date(timeIntervalSince1970: 4)
        )

        let items = ConversationTimelineItem.build(
            turns: [longRunningTurn, newerTurn],
            promptsByTurnID: [:],
            unattachedPrompts: []
        )

        XCTAssertEqual(items.map(\.id), [
            "turn-1", "turn-turn-1-reply-delivery", "turn-2",
            "turn-turn-2-reply-reply-2", "turn-turn-1-user-late-guidance",
        ])
    }

    func testRepliesWithinTurnUseStorageOrdinalNotPresentationCategory() {
        func message(_ id: String, _ ordinal: UInt64) -> ChatMessage {
            .init(
                id: id, role: .assistant, text: id,
                createdAt: Date(timeIntervalSince1970: 1), storageOrdinal: ordinal
            )
        }
        var turn = sampleTurn()
        turn.userMessage.storageOrdinal = 1
        turn.additionalUserMessages = []
        turn.assistantReplies = [
            .init(message: message("handoff", 3)),
            .init(
                message: message("task-callback", 2),
                taskCallback: .init(taskID: "task-1", status: "cancelled")
            ),
        ]

        XCTAssertEqual(build(turn).map(\.id), [
            "turn-1", "turn-turn-1-reply-task-callback", "turn-turn-1-reply-handoff",
        ])
    }

    func testOptimisticTurnUsesTimestampUntilHostAssignsGlobalOrdinal() {
        func message(
            _ id: String,
            _ time: Double,
            _ role: ChatMessage.Role,
            _ ordinal: UInt64? = nil
        ) -> ChatMessage {
            .init(
                id: id, role: role, text: id,
                createdAt: Date(timeIntervalSince1970: time), storageOrdinal: ordinal
            )
        }
        let persisted = ConversationTurn(
            id: "persisted", sessionID: "session-1", sequence: 1, revision: 3,
            userMessage: message("user-1", 1, .user, 1),
            assistantReplies: [
                .init(message: message("reply-1", 2, .assistant, 20)),
                .init(message: message("reply-2", 3, .assistant, 21)),
            ],
            status: .completed, startedAt: Date(timeIntervalSince1970: 1)
        )
        let optimistic = ConversationTurn(
            id: "optimistic", sessionID: "session-1", sequence: 2, revision: 0,
            userMessage: message("optimistic-user", 4, .user),
            status: .streaming, startedAt: Date(timeIntervalSince1970: 4)
        )

        let items = ConversationTimelineItem.build(
            turns: [persisted, optimistic],
            promptsByTurnID: [:],
            unattachedPrompts: []
        )

        XCTAssertEqual(items.map(\.id), [
            "persisted", "turn-persisted-reply-reply-1",
            "turn-persisted-reply-reply-2", "optimistic",
        ])
    }

    private func build(_ turn: ConversationTurn) -> [ConversationTimelineItem] {
        ConversationTimelineItem.build(turns: [turn], promptsByTurnID: [:], unattachedPrompts: [])
    }

    private func sampleTurn() -> ConversationTurn {
        func message(_ id: String, _ time: Double, _ role: ChatMessage.Role, _ text: String) -> ChatMessage {
            .init(id: id, role: role, text: text, createdAt: Date(timeIntervalSince1970: time))
        }
        var attachmentOnly = message("guidance-2", 3, .user, "")
        attachmentOnly.attachments = [
            .init(id: "attachment-1", name: "brief.txt", mimeType: "text/plain", size: 1, kind: .file)
        ]
        return ConversationTurn(
            id: "turn-1", sessionID: "session-1", sequence: 1, revision: 2,
            userMessage: message("user-1", 1, .user, "原要求"),
            additionalUserMessages: [message("guidance-1", 3, .user, "追加要求"), attachmentOnly],
            assistantReplies: [
                .init(message: message("reply-1", 2, .assistant, "第一条回复")),
                .init(message: message("reply-2", 4, .assistant, "追加后回复"))
            ],
            status: .streaming, startedAt: Date(timeIntervalSince1970: 1)
        )
    }
}
