import XCTest
@testable import ChatOSCore

final class ConversationHistoryStoreTests: XCTestCase {
    func testPartialHistoryKeepsCachedTurnsAndOlderCursorUntilTheTranscriptRecovers() async {
        let store = ConversationHistoryStore()
        let session = "session-a"
        let cached = turn(id: "1", sequence: 1)
        await store.mergeCachedTurns([cached], sessionID: session)
        var page = HistoryPage(
            turns: [turn(id: "2", sequence: 2)], olderCursor: "older", hasOlder: true,
            snapshotRevision: 3, requestGeneration: 2, unavailableTurnIDs: ["1"]
        )
        await store.mergePage(page, sessionID: session)
        let partial = await store.snapshot(sessionID: session)
        XCTAssertEqual(partial.turns.map(\.id), ["1", "2"])
        XCTAssertEqual(partial.unavailableTurnCount, 1)
        XCTAssertEqual(partial.olderCursor, "older")
        page.turns = [cached]
        page.unavailableTurnIDs = []
        await store.mergePage(page, sessionID: session, origin: .live)
        page.requestGeneration = 1
        await store.mergePage(page, sessionID: session)
        let live = await store.snapshot(sessionID: session)
        XCTAssertEqual(live.unavailableTurnCount, 1)
        page.requestGeneration = 3
        await store.mergePage(page, sessionID: session)
        let recovered = await store.snapshot(sessionID: session)
        XCTAssertEqual(recovered.unavailableTurnCount, 0)
    }

    func testDiscardOptimisticTurnNeverDeletesPersistedTurn() async {
        let store = ConversationHistoryStore()
        let optimistic = turn(
            id: "optimistic",
            sessionID: "session-a",
            sequence: 1,
            revision: 0
        )
        let persisted = turn(
            id: "persisted",
            sessionID: "session-a",
            sequence: 2,
            revision: 1
        )
        await store.mergeCachedTurns([optimistic, persisted], sessionID: "session-a")

        await store.discardOptimisticTurn(sessionID: "session-a", turnID: optimistic.id)
        await store.discardOptimisticTurn(sessionID: "session-a", turnID: persisted.id)

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(snapshot.turns.map(\.id), ["persisted"])
    }

    func testPageMergeNeverReplacesAlreadyLoadedTurns() async {
        let store = ConversationHistoryStore()
        await store.mergeCachedTurns(
            [turn(id: "1", sequence: 1), turn(id: "2", sequence: 2)],
            sessionID: "session-a"
        )

        await store.mergePage(
            HistoryPage(
                turns: [turn(id: "2", sequence: 2, revision: 2), turn(id: "3", sequence: 3)],
                olderCursor: "cursor-a",
                hasOlder: true,
                snapshotRevision: 10,
                requestGeneration: 1
            ),
            sessionID: "session-a"
        )

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(snapshot.turns.map(\.id), ["1", "2", "3"])
        XCTAssertEqual(snapshot.turns[1].revision, 2)
    }

    func testOlderRevisionCannotOverwriteNewerTurn() async {
        let store = ConversationHistoryStore()
        await store.mergeCachedTurns(
            [turn(id: "1", sequence: 1, revision: 8, assistantText: "new")],
            sessionID: "session-a"
        )
        await store.mergeCachedTurns(
            [turn(id: "1", sequence: 1, revision: 3, assistantText: "old")],
            sessionID: "session-a"
        )

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(snapshot.turns.first?.revision, 8)
        XCTAssertEqual(snapshot.turns.first?.finalAssistantMessage?.text, "new")
    }

    func testStalePageGenerationCannotMoveCursorBackward() async {
        let store = ConversationHistoryStore()
        await store.mergePage(
            HistoryPage(
                turns: [turn(id: "2", sequence: 2)],
                olderCursor: "new-cursor",
                hasOlder: true,
                snapshotRevision: 9,
                requestGeneration: 12
            ),
            sessionID: "session-a"
        )
        await store.mergePage(
            HistoryPage(
                turns: [turn(id: "1", sequence: 1)],
                olderCursor: "stale-cursor",
                hasOlder: false,
                snapshotRevision: 4,
                requestGeneration: 8
            ),
            sessionID: "session-a"
        )

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(snapshot.turns.map(\.id), ["1", "2"])
        XCTAssertEqual(snapshot.olderCursor, "new-cursor")
        XCTAssertTrue(snapshot.hasOlder)
    }

    func testLatestRefreshDoesNotResetCursorAfterLoadingOlderPage() async {
        let store = ConversationHistoryStore()
        await store.mergePage(
            HistoryPage(
                turns: [turn(id: "11", sequence: 11), turn(id: "12", sequence: 12)],
                olderCursor: "turn-11",
                hasOlder: true,
                snapshotRevision: 1,
                requestGeneration: 1
            ),
            sessionID: "session-a",
            origin: .latest
        )
        await store.mergePage(
            HistoryPage(
                turns: [turn(id: "9", sequence: 9), turn(id: "10", sequence: 10)],
                olderCursor: "turn-9",
                hasOlder: true,
                snapshotRevision: 2,
                requestGeneration: 2
            ),
            sessionID: "session-a",
            origin: .older
        )
        await store.mergePage(
            HistoryPage(
                turns: [turn(id: "12", sequence: 12, revision: 2)],
                olderCursor: "turn-11",
                hasOlder: true,
                snapshotRevision: 3,
                requestGeneration: 3
            ),
            sessionID: "session-a",
            origin: .latest
        )

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(snapshot.olderCursor, "turn-9")
        XCTAssertTrue(snapshot.hasOlder)
        XCTAssertEqual(snapshot.turns.map(\.id), ["9", "10", "11", "12"])
        XCTAssertEqual(snapshot.turns.last?.revision, 2)
    }

    func testPagesWithoutGlobalSequenceRemainChronologicalAfterLoadingOlder() async {
        let store = ConversationHistoryStore()

        // Older gateways omit sequence_no, so each mapped page independently receives
        // the same 1...N fallback values. Those duplicate values must not interleave pages.
        await store.mergePage(
            HistoryPage(
                turns: [
                    turn(id: "latest-1", sequence: 1, timestamp: 300),
                    turn(id: "latest-2", sequence: 2, timestamp: 400),
                ],
                olderCursor: "older-page",
                hasOlder: true,
                snapshotRevision: 1,
                requestGeneration: 1
            ),
            sessionID: "session-a",
            origin: .latest
        )
        await store.mergePage(
            HistoryPage(
                turns: [
                    turn(id: "older-1", sequence: 1, timestamp: 100),
                    turn(id: "older-2", sequence: 2, timestamp: 200),
                ],
                olderCursor: nil,
                hasOlder: false,
                snapshotRevision: 2,
                requestGeneration: 2
            ),
            sessionID: "session-a",
            origin: .older
        )

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(
            snapshot.turns.map(\.id),
            ["older-1", "older-2", "latest-1", "latest-2"]
        )
    }

    func testMissingCreationTimesFallBackToServerSequence() async {
        let store = ConversationHistoryStore()
        await store.mergeCachedTurns(
            [
                turn(
                    id: "second",
                    sequence: 2,
                    timestamp: Date.distantPast.timeIntervalSince1970
                ),
                turn(
                    id: "first",
                    sequence: 1,
                    timestamp: Date.distantPast.timeIntervalSince1970
                ),
            ],
            sessionID: "session-a"
        )

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(snapshot.turns.map(\.id), ["first", "second"])
    }

    func testSessionViewportAndUnreadStateAreIsolated() async {
        let store = ConversationHistoryStore()
        await store.setViewportAnchor(
            ViewportAnchor(turnID: "a-1", relativeOffset: 18, isPinnedToBottom: false),
            sessionID: "session-a"
        )
        await store.applyRealtime(
            RealtimeTurnEvent(
                eventID: "event-1",
                eventSequence: 1,
                turn: turn(id: "a-2", sessionID: "session-a", sequence: 2)
            ),
            userIsReadingOlderContent: true
        )
        await store.applyRealtime(
            RealtimeTurnEvent(
                eventID: "event-1",
                eventSequence: 1,
                turn: turn(id: "a-2", sessionID: "session-a", sequence: 2)
            ),
            userIsReadingOlderContent: true
        )

        let first = await store.snapshot(sessionID: "session-a")
        let second = await store.snapshot(sessionID: "session-b")
        XCTAssertEqual(first.viewportAnchor?.turnID, "a-1")
        XCTAssertEqual(first.unreadNewerCount, 1)
        XCTAssertNil(second.viewportAnchor)
        XCTAssertEqual(second.unreadNewerCount, 0)
    }

    func testDifferentEventIDForSameRevisionDoesNotCreateUnreadNoise() async {
        let store = ConversationHistoryStore()
        let stableTurn = turn(id: "1", sequence: 1, revision: 3)

        await store.applyRealtime(
            RealtimeTurnEvent(eventID: "event-1", eventSequence: 1, turn: stableTurn),
            userIsReadingOlderContent: true
        )
        await store.applyRealtime(
            RealtimeTurnEvent(eventID: "event-2", eventSequence: 2, turn: stableTurn),
            userIsReadingOlderContent: true
        )

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(snapshot.turns.count, 1)
        XCTAssertEqual(snapshot.unreadNewerCount, 1)
    }

    func testRealtimeEventDeduplicationWindowStaysBounded() async {
        let store = ConversationHistoryStore()
        let stableTurn = turn(id: "1", sequence: 1, revision: 3)

        for index in 0..<5_000 {
            await store.applyRealtime(
                RealtimeTurnEvent(
                    eventID: "event-\(index)",
                    eventSequence: Int64(index + 1),
                    turn: stableTurn
                ),
                userIsReadingOlderContent: false
            )
        }

        let retained = await store.retainedRealtimeEventIDCount(sessionID: "session-a")
        XCTAssertLessThanOrEqual(retained, 4_096)
        XCTAssertGreaterThanOrEqual(retained, 3_072)
    }

    func testLatestPageReconciliationDoesNotCreateUnreadWhenViewportIsNotPinned() async {
        let store = ConversationHistoryStore()
        await store.mergeCachedTurns(
            [turn(id: "1", sequence: 1, revision: 1)],
            sessionID: "session-a"
        )
        await store.setViewportAnchor(
            ViewportAnchor(turnID: "1", relativeOffset: 0, isPinnedToBottom: false),
            sessionID: "session-a"
        )

        await store.mergePage(
            HistoryPage(
                turns: [turn(id: "1", sequence: 1, revision: 2)],
                olderCursor: nil,
                hasOlder: false,
                snapshotRevision: 2,
                requestGeneration: 1
            ),
            sessionID: "session-a",
            origin: .latest
        )

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(snapshot.unreadNewerCount, 0)
    }

    func testSubsequentLatestPageCountsOnlyNewTurnsWhenViewportIsNotPinned() async {
        let store = ConversationHistoryStore()
        await store.mergePage(
            HistoryPage(
                turns: [turn(id: "1", sequence: 1, revision: 1)],
                olderCursor: nil,
                hasOlder: false,
                snapshotRevision: 1,
                requestGeneration: 1
            ),
            sessionID: "session-a",
            origin: .latest
        )
        await store.setViewportAnchor(
            ViewportAnchor(turnID: "1", relativeOffset: 0, isPinnedToBottom: false),
            sessionID: "session-a"
        )

        await store.mergePage(
            HistoryPage(
                turns: [
                    turn(id: "1", sequence: 1, revision: 2),
                    turn(id: "2", sequence: 2, revision: 1),
                ],
                olderCursor: nil,
                hasOlder: false,
                snapshotRevision: 2,
                requestGeneration: 2
            ),
            sessionID: "session-a",
            origin: .latest
        )

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(snapshot.unreadNewerCount, 1)
    }

    func testSubsequentLatestPageDoesNotCountRevisionOnlyUpdate() async {
        let store = ConversationHistoryStore()
        await store.mergePage(
            HistoryPage(
                turns: [turn(id: "1", sequence: 1, revision: 1)],
                olderCursor: nil,
                hasOlder: false,
                snapshotRevision: 1,
                requestGeneration: 1
            ),
            sessionID: "session-a",
            origin: .latest
        )
        await store.setViewportAnchor(
            ViewportAnchor(turnID: "1", relativeOffset: 0, isPinnedToBottom: false),
            sessionID: "session-a"
        )

        await store.mergePage(
            HistoryPage(
                turns: [turn(id: "1", sequence: 1, revision: 2)],
                olderCursor: nil,
                hasOlder: false,
                snapshotRevision: 2,
                requestGeneration: 2
            ),
            sessionID: "session-a",
            origin: .latest
        )

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(snapshot.unreadNewerCount, 0)
    }

    func testSubsequentLatestPageCountsNewReplyOnExistingTurn() async {
        let store = ConversationHistoryStore()
        let original = turn(id: "1", sequence: 1, revision: 1)
        await store.mergePage(
            HistoryPage(
                turns: [original],
                olderCursor: nil,
                hasOlder: false,
                snapshotRevision: 1,
                requestGeneration: 1
            ),
            sessionID: "session-a",
            origin: .latest
        )
        await store.setViewportAnchor(
            ViewportAnchor(turnID: "1", relativeOffset: 0, isPinnedToBottom: false),
            sessionID: "session-a"
        )

        var updated = original
        updated.revision = 2
        updated.assistantReplies = [
            ConversationAssistantReply(message: original.finalAssistantMessage!),
            ConversationAssistantReply(
                message: ChatMessage(
                    id: "task-callback-1",
                    role: .assistant,
                    text: "任务已完成",
                    createdAt: Date(timeIntervalSince1970: 2)
                )
            ),
        ]
        await store.mergePage(
            HistoryPage(
                turns: [updated],
                olderCursor: nil,
                hasOlder: false,
                snapshotRevision: 2,
                requestGeneration: 2
            ),
            sessionID: "session-a",
            origin: .latest
        )

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(snapshot.unreadNewerCount, 1)
    }

    func testLatestPageUpdateStaysReadWhenViewportIsPinned() async {
        let store = ConversationHistoryStore()
        await store.mergeCachedTurns(
            [turn(id: "1", sequence: 1, revision: 1)],
            sessionID: "session-a"
        )
        await store.setViewportAnchor(
            ViewportAnchor(turnID: "1", relativeOffset: 0, isPinnedToBottom: true),
            sessionID: "session-a"
        )

        await store.mergePage(
            HistoryPage(
                turns: [turn(id: "1", sequence: 1, revision: 2)],
                olderCursor: nil,
                hasOlder: false,
                snapshotRevision: 2,
                requestGeneration: 1
            ),
            sessionID: "session-a",
            origin: .latest
        )

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(snapshot.unreadNewerCount, 0)
    }

    func testEqualRevisionCannotOverwriteAcceptedTurn() async {
        let store = ConversationHistoryStore()
        await store.mergeCachedTurns(
            [turn(id: "1", sequence: 1, revision: 5, assistantText: "accepted")],
            sessionID: "session-a"
        )
        await store.mergeCachedTurns(
            [turn(id: "1", sequence: 1, revision: 5, assistantText: "conflicting replay")],
            sessionID: "session-a"
        )

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(snapshot.turns.first?.finalAssistantMessage?.text, "accepted")
    }

    func testLatestPageCanAddTaskCallbackWithoutHigherTurnRevision() async {
        let store = ConversationHistoryStore()
        let original = turn(id: "1", sequence: 1, revision: 5)
        await store.mergeCachedTurns([original], sessionID: "session-a")

        var completed = original
        completed.assistantReplies.append(
            ConversationAssistantReply(
                message: ChatMessage(
                    id: "task-callback-1",
                    role: .assistant,
                    text: "任务已完成",
                    createdAt: Date(timeIntervalSince1970: 2)
                ),
                taskCallback: TaskExecutionCallbackReference(
                    taskID: "task-1",
                    runID: "run-1",
                    event: "task.completed",
                    status: "succeeded"
                )
            )
        )
        await store.mergePage(
            HistoryPage(
                turns: [completed],
                olderCursor: nil,
                hasOlder: false,
                snapshotRevision: 5,
                requestGeneration: 1
            ),
            sessionID: "session-a",
            origin: .latest
        )

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(snapshot.turns.first?.revision, 5)
        XCTAssertEqual(snapshot.turns.first?.assistantReplies.count, 1)
        XCTAssertEqual(snapshot.turns.first?.assistantReplies.first?.taskCallback?.taskID, "task-1")
    }

    func testLateLiveReadCannotRestoreAlreadyDeliveredPendingStatus() async {
        let store = ConversationHistoryStore()
        var page = HistoryPage(
            turns: [turn(id: "1", sequence: 1)], olderCursor: nil, hasOlder: false,
            snapshotRevision: 5, requestGeneration: 2, pendingTurnIDs: []
        )
        await store.mergePage(page, sessionID: "session-a")
        page.requestGeneration = 1
        page.pendingTurnIDs = ["1"]
        await store.mergePage(page, sessionID: "session-a", origin: .live)
        let latest = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(latest.pendingTurnCount, 0)
        page.requestGeneration = 3
        page.pendingTurnIDs = nil
        await store.mergePage(page, sessionID: "session-a")
        let unknown = await store.snapshot(sessionID: "session-a")
        XCTAssertNil(unknown.pendingTurnCount)
    }

    func testStaleLatestPageCannotReplaceEqualRevisionSnapshot() async {
        let store = ConversationHistoryStore()
        await store.mergePage(
            HistoryPage(
                turns: [turn(id: "1", sequence: 1, revision: 5, assistantText: "new")],
                olderCursor: nil,
                hasOlder: false,
                snapshotRevision: 5,
                requestGeneration: 2
            ),
            sessionID: "session-a",
            origin: .latest
        )
        await store.mergePage(
            HistoryPage(
                turns: [turn(id: "1", sequence: 1, revision: 5, assistantText: "stale")],
                olderCursor: nil,
                hasOlder: false,
                snapshotRevision: 5,
                requestGeneration: 1
            ),
            sessionID: "session-a",
            origin: .latest
        )

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(snapshot.turns.first?.finalAssistantMessage?.text, "new")
    }

    func testTurnFromAnotherSessionCannotLeakIntoSnapshot() async {
        let store = ConversationHistoryStore()
        await store.mergeCachedTurns(
            [turn(id: "foreign", sessionID: "session-b", sequence: 1)],
            sessionID: "session-a"
        )

        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertTrue(snapshot.turns.isEmpty)
    }

    func testBackfillAndReplacementGenerationsDoNotInflateUnreadCount() async {
        let store = ConversationHistoryStore()
        var current = turn(id: "current", sequence: 3)
        current.assistantReplies = [.init(message: current.finalAssistantMessage!, replacementKey: "graph:one")]
        await store.mergePage(.init(turns: [current], olderCursor: nil, hasOlder: false,
                                    snapshotRevision: 1, requestGeneration: 1), sessionID: "session-a")
        await store.setViewportAnchor(.init(turnID: current.id, relativeOffset: 0, isPinnedToBottom: false),
                                      sessionID: "session-a")
        current.revision += 1
        current.assistantReplies = [.init(message: .init(id: "v2", role: .assistant, text: "updated", createdAt: Date()),
                                          replacementKey: "graph:one")]
        await store.mergePage(.init(turns: [turn(id: "older", sequence: 1), current], olderCursor: nil, hasOlder: false,
                                    snapshotRevision: 2, requestGeneration: 2), sessionID: "session-a")
        let snapshot = await store.snapshot(sessionID: "session-a")
        XCTAssertEqual(snapshot.turns.count, 2)
        XCTAssertEqual(snapshot.unreadNewerCount, 0)
    }

    private func turn(
        id: String,
        sessionID: String = "session-a",
        sequence: Int64,
        revision: Int64 = 1,
        assistantText: String = "assistant",
        timestamp: TimeInterval? = nil
    ) -> ConversationTurn {
        let date = timestamp.map(Date.init(timeIntervalSince1970:))
            ?? Date(timeIntervalSince1970: TimeInterval(sequence))
        return ConversationTurn(
            id: id,
            sessionID: sessionID,
            sequence: sequence,
            revision: revision,
            userMessage: ChatMessage(id: "user-\(id)", role: .user, text: "user", createdAt: date),
            finalAssistantMessage: ChatMessage(
                id: "assistant-\(id)",
                role: .assistant,
                text: assistantText,
                createdAt: date
            ),
            status: .completed,
            startedAt: date,
            completedAt: date
        )
    }

}
