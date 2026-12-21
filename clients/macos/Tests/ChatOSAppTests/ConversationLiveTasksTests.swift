import ChatOSCore
import XCTest
@testable import ChatOSApp

@MainActor
final class ConversationLiveTasksTests: XCTestCase {
    func testParallelSilentRunsAreVisibleAndHandOffToTheDurableReply() async throws {
        let service = ParallelChatGraph()
        var turn = ConversationRemoteServiceStub.turn(revision: 11)
        turn.hasStoredTaskGraph = true
        turn.hasActiveTaskGraph = true
        turn.messageTaskLookup = turn.resolvedMessageTaskLookup
        let store = ConversationHistoryStore()
        await store.mergeCachedTurns([turn], sessionID: turn.sessionID)
        let model = ConversationSessionViewModel(
            sessionID: turn.sessionID, initialTurns: [turn], historyStore: store, messageTaskGraphService: service
        )
        model.activate()
        defer { model.deactivate() }
        for _ in 0..<100 where model.liveTasks.cards[turn.id]?.count != 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let cards = try XCTUnwrap(model.liveTasks.cards[turn.id])
        XCTAssertEqual(cards.map(\.taskID), ["a", "b", "c"])
        XCTAssertEqual(cards.last?.activity?.kind, .waitingDependency)
        XCTAssertEqual(model.unreadNewerCount, 0)
        func replies() -> [ConversationAssistantReply] {
            model.timelineItems.compactMap {
                guard case .reply(_, let reply) = $0, reply.taskCallback != nil else { return nil }
                return reply
            }
        }
        XCTAssertEqual(replies().count, 3)
        let stored = await store.snapshot(sessionID: turn.sessionID)
        XCTAssertEqual(stored.turns.first?.assistantReplies, turn.assistantReplies)
        var result = cards[1].reply(for: turn)
        result.taskCallback?.event = "task.completed"
        result.taskCallback?.status = "completed"
        result.message.text = "full result"
        turn.assistantReplies.append(result)
        func apply() {
            model.applyHistorySnapshot(.init(sessionID: turn.sessionID, turns: [turn], olderCursor: nil,
                hasOlder: false, snapshotRevision: 12, viewportAnchor: nil, unreadNewerCount: 0,
                presentationSequence: 100))
        }
        apply()
        let matching = replies().filter { $0.taskCallback?.taskID == "b" }
        XCTAssertEqual(matching, [result])
        XCTAssertNil(model.liveTasks.card(for: result, turnID: turn.id))
        XCTAssertEqual(replies().count, 3)
        let reads = await service.reads
        XCTAssertEqual(reads, 1)
        turn.hasActiveTaskGraph = false
        apply()
        XCTAssertEqual(replies(), [result])
        XCTAssertTrue(model.liveTasks.cards.isEmpty)
    }

    func testRetryDoesNotHideBehindAnEarlierRun() {
        var turn = ConversationRemoteServiceStub.turn(revision: 1)
        let newer = ConversationLiveCard(.init(id: "a", title: "A", status: "running", lastRunID: "run-2"))
        var previous = newer.reply(for: turn)
        previous.taskCallback?.runID = "run-1"
        previous.message = .init(id: "old", role: .assistant, text: "earlier", createdAt: turn.startedAt)
        turn.assistantReplies = [previous]
        let items = ConversationTimelineItem.build(turns: [turn], promptsByTurnID: [:], unattachedPrompts: [],
                                                   liveTasks: [turn.id: [newer]])
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(Set(items.map(\.id)).count, 3)
    }
}

private actor ParallelChatGraph: MessageTaskGraphServicing {
    private(set) var reads = 0
    func fetchGraph(messageID: String, lookup: MessageTaskLookup?) async throws -> MessageTaskGraphSnapshot {
        reads += 1
        let nodes = ["a", "b", "c", "other"].map { id in
            let waiting = id == "c"
            let task = MessageTask(
                id: id, title: id, status: waiting ? "pending" : "running", lastRunID: waiting ? nil : "run-\(id)",
                prerequisiteTasks: waiting ? [.init(id: "a", title: "A", status: "running")] : []
            )
            return MessageTaskGraphNode(task: task, depth: 0, isRoot: true, isCurrentMessage: id != "other")
        }
        return .init(rootTaskIDs: ["a", "b", "c"], nodes: nodes, edges: [])
    }
    func fetchTask(messageID: String, taskID: String, lookup: MessageTaskLookup?) async throws -> MessageTask {
        throw CancellationError()
    }
    func fetchRun(messageID: String, runID: String, lookup: MessageTaskLookup?, includeEvents: Bool,
                  eventLimit: Int, eventOffset: Int) async throws -> MessageTaskRunDetail { throw CancellationError() }
    func retryRun(messageID: String, taskID: String, lookup: MessageTaskLookup?,
                  instruction: String?) async throws -> MessageTaskRun { throw CancellationError() }
    func cancelTask(messageID: String, taskID: String, lookup: MessageTaskLookup?, reason: String?) async throws {}
}
