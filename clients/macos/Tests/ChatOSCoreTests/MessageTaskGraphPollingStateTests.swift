import ChatOSCore
import Foundation
import Testing

struct MessageTaskGraphPollingStateTests {
    @Test
    func emptyGraphRecoveryStopsAfterThreeAttempts() {
        var state = MessageTaskGraphPollingState()
        let graph = emptyGraph

        let isAwaiting = state.observe(graph: graph, expectsTaskGraph: true)
        let initialRemaining = state.emptyGraphRetryAttemptsRemaining
        let firstRetry = state.recordEmptyGraphRetry(expectsTaskGraph: true, graph: graph)
        let secondRetry = state.recordEmptyGraphRetry(expectsTaskGraph: true, graph: graph)
        let thirdRetry = state.recordEmptyGraphRetry(expectsTaskGraph: true, graph: graph)

        #expect(isAwaiting)
        #expect(initialRemaining == 3)
        #expect(firstRetry == true)
        #expect(secondRetry == true)
        #expect(thirdRetry == false)
        #expect(state.emptyGraphRetryAttemptsRemaining == 0)
        #expect(!state.shouldPoll(graph: graph, expectsTaskGraph: true))
    }

    @Test
    func hostPolicyControlsRecoveryWithoutReplenishingTheBudget() throws {
        var graph = emptyGraph
        let data = Data("""
            {"has_active_tasks":false,"realtime_interval_ms":37000,"fallback_interval_ms":1500,
             "empty_retry_interval_ms":700,"empty_retry_limit":1}
            """.utf8)
        graph.refreshPolicy = try JSONDecoder().decode(MessageTaskGraphRefreshPolicy.self, from: data)
        var state = MessageTaskGraphPollingState()
        let started = state.observe(graph: graph, expectsTaskGraph: true)
        #expect(started)
        #expect(state.emptyGraphRetryAttemptsRemaining == 1)
        #expect(!state.shouldPoll(graph: graph, expectsTaskGraph: false))
        #expect(MessageTaskGraphPollingState.interval(
            isEmptyGraphRetry: true, hasActiveRealtimeStream: true, policy: graph.refreshPolicy
        ) == .milliseconds(700))
        let retry = state.recordEmptyGraphRetry(expectsTaskGraph: true, graph: graph)
        let repeated = state.observe(graph: graph, expectsTaskGraph: true)
        let reset = state.resetRetryBudgetIfNeeded(expectsTaskGraph: true, graph: graph)
        #expect(retry == false)
        #expect(!repeated)
        #expect(reset == true)
        #expect(state.emptyGraphRetryAttemptsRemaining == 1)
    }

    @Test
    func explicitRefreshRestoresEmptyGraphBudgetOnlyWhenExpected() {
        var state = MessageTaskGraphPollingState(emptyGraphRetryAttemptsRemaining: 0)

        let ignoredReset = state.resetRetryBudgetIfNeeded(
            expectsTaskGraph: false,
            graph: emptyGraph
        )
        #expect(ignoredReset == nil)
        #expect(state.emptyGraphRetryAttemptsRemaining == 0)
        let appliedReset = state.resetRetryBudgetIfNeeded(
            expectsTaskGraph: true,
            graph: emptyGraph
        )
        #expect(appliedReset == true)
        #expect(state.emptyGraphRetryAttemptsRemaining == 3)
    }

    @Test
    func populatedGraphStopsRecoveryButPollsWhileTaskIsActive() {
        var state = MessageTaskGraphPollingState()
        let running = graph(status: "running")

        let isAwaiting = state.observe(graph: running, expectsTaskGraph: true)
        #expect(!isAwaiting)
        #expect(state.emptyGraphRetryAttemptsRemaining == 0)
        #expect(state.shouldPoll(graph: running, expectsTaskGraph: true))
        #expect(!state.shouldPoll(
            graph: graph(status: "completed"),
            expectsTaskGraph: true
        ))
    }

    @Test
    func pollingIntervalsPreserveMacPerformancePolicy() {
        #expect(MessageTaskGraphPollingState.interval(
            isEmptyGraphRetry: true,
            hasActiveRealtimeStream: true
        ) == .milliseconds(600))
        #expect(MessageTaskGraphPollingState.interval(
            isEmptyGraphRetry: false,
            hasActiveRealtimeStream: false
        ) == .seconds(2))
        #expect(MessageTaskGraphPollingState.interval(
            isEmptyGraphRetry: false,
            hasActiveRealtimeStream: true
        ) == .seconds(60))
    }

    @Test
    func restartingPollingRejectsPreviousSession() {
        var state = MessageTaskGraphPollingState()

        let old = state.startSession()
        let current = state.startSession()

        #expect(current.generation == old.generation + 1)
        #expect(!state.accepts(old))
        #expect(state.accepts(current))
    }

    @Test
    func stoppingPollingRejectsLateRefreshAndOldFinishCannotStopNewSession() {
        var state = MessageTaskGraphPollingState()
        let old = state.startSession()
        state.stop()
        let current = state.startSession()

        let oldFinished = state.finish(old)

        #expect(!oldFinished)
        #expect(!state.accepts(old))
        #expect(state.accepts(current))
    }

    private var emptyGraph: MessageTaskGraphSnapshot {
        MessageTaskGraphSnapshot(rootTaskIDs: [], nodes: [], edges: [])
    }

    private func graph(status: String) -> MessageTaskGraphSnapshot {
        MessageTaskGraphSnapshot(
            rootTaskIDs: ["task-1"],
            nodes: [
                MessageTaskGraphNode(
                    task: MessageTask(id: "task-1", title: "Task", status: status),
                    depth: 0,
                    isRoot: true,
                    isCurrentMessage: true
                ),
            ],
            edges: []
        )
    }
}
