import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentGroupChatSchedulerTests {
    func testCompletedPrerequisiteResumesOriginalTodoAfterMemoryComposeTimeout() async throws {
        try await verifyTodoWakeupRecovery(legacyFailure: false)
    }

    func testFailedLegacyTodoWakeupCanBeRetriedWithoutCreatingAnotherRun() async throws {
        try await verifyTodoWakeupRecovery(legacyFailure: true)
    }

    func testTodoWakeupStopsAfterThreeAutomaticRetriesAndCanBeRetriedExplicitly() async throws {
        try await verifyTodoWakeupRecovery(legacyFailure: false, exhaustRetries: true)
    }

    private func verifyTodoWakeupRecovery(legacyFailure: Bool, exhaustRetries: Bool = false) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("todo-wakeup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let databaseURL = folder.appendingPathComponent("chat.db")
        let service = NativeAgentGroupChatService(databaseURL: databaseURL)
        let store = try await service.store()
        let manager = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "项目经理", rolePrompt: "推进后续任务。", modelConfigID: "model-1",
                professionKey: "project_manager"
            )
        )
        let worker = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(name: "提案负责人", rolePrompt: "交付提案。", modelConfigID: "model-1")
        )
        let room = try await store.createManagedRoom(
            ownerUserID: "alice", projectID: "wakeup-project", draft: .init(name: "创作组"),
            projectManagerAgentID: manager.id
        )
        _ = try await store.addMember(
            ownerUserID: "alice", roomID: room.id, agentID: worker.id, draft: .init(role: "策划")
        )
        let proposal = try await store.createAgentTodo(
            ownerUserID: "alice", agentID: worker.id, requestKey: "proposal",
            draft: .init(title: "提交提案", teamRoomID: room.id), nowUnixMs: 100
        )
        let followup = try await store.createAgentTodo(
            ownerUserID: "alice", agentID: manager.id, requestKey: "followup",
            draft: .init(
                title: "正式需求调研", teamRoomID: room.id,
                dependencies: [.init(prerequisiteTodoID: proposal.id, prerequisiteAgentID: worker.id)]
            ),
            nowUnixMs: 110
        )
        let earlyWakeups = try await store.enqueueReadyDependentAgentTodos(
            ownerUserID: "alice", prerequisiteTodoID: proposal.id, nowUnixMs: 115
        )
        XCTAssertTrue(earlyWakeups.isEmpty)
        _ = try await store.updateAgentTodo(
            ownerUserID: "alice", agentID: worker.id, todoID: proposal.id,
            update: .init(status: .inProgress), nowUnixMs: 116
        )
        _ = try await store.updateAgentTodo(
            ownerUserID: "alice", agentID: worker.id, todoID: proposal.id,
            update: .init(status: .completed, result: "提案已交付。"), nowUnixMs: 120
        )
        let wakeups = try await store.enqueueReadyDependentAgentTodos(
            ownerUserID: "alice", prerequisiteTodoID: proposal.id, nowUnixMs: 120
        )
        let wakeup = try XCTUnwrap(wakeups.first)
        XCTAssertEqual(wakeup.targetAgentID, manager.id)
        let queuedStates = try await store.todoWakeupStates(ownerUserID: "alice", teamRoomID: room.id)
        XCTAssertEqual(queuedStates[followup.id], .queued)

        let services = TodoWakeupTestServices(memoryFailures: exhaustRetries ? 4 : 1)
        let suite = "todo-wakeup-\(UUID())"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AgentSettingsStore(suiteName: suite)
        let scheduler = LocalAgentGroupChatScheduler(
            service: service, services: services, settings: settings, progressiveCommunication: true,
            now: { 1_000 }
        )
        let first = try await scheduler.drainAccount(ownerUserID: "alice", maximumRuns: 1)
        XCTAssertEqual(first.map(\.outcome), [.suspended])
        let paused = try await store.run(ownerUserID: "alice", deliveryID: wakeup.id)
        var run = try XCTUnwrap(paused)
        XCTAssertEqual(run.checkpoint.modelCalls, 0)
        XCTAssertEqual(run.checkpoint.contextFailure, .transientCompose)
        XCTAssertEqual(run.contextRetryAtUnixMs, 6_000)
        XCTAssertTrue(run.events.contains { $0.kind == "memory_synced" })

        let beforeRetry = try await scheduler.drainAccount(ownerUserID: "alice", maximumRuns: 1)
        XCTAssertTrue(beforeRetry.isEmpty)
        let initialStates = try await store.todoWakeupStates(ownerUserID: "alice", teamRoomID: room.id)
        XCTAssertEqual(initialStates[followup.id], .retrying)

        let restarted = NativeAgentGroupChatService(databaseURL: databaseURL)
        let restartedStore = try await restarted.store()
        let recovery = LocalAgentGroupChatScheduler(
            service: restarted, services: services, settings: settings, progressiveCommunication: true,
            now: { exhaustRetries ? 66_003 : 6_001 }
        )
        if exhaustRetries {
            let retryTimes: [Int64] = [6_001, 21_001, 66_001]
            for retryTime in retryTimes {
                let retry = LocalAgentGroupChatScheduler(
                    service: restarted, services: services, settings: settings,
                    progressiveCommunication: true, now: { retryTime }
                )
                let attempts = try await retry.drainCommunications(ownerUserID: "alice", maximumRuns: 1)
                XCTAssertEqual(attempts.map(\.outcome), [.suspended])
            }
            let terminal = LocalAgentGroupChatScheduler(
                service: restarted, services: services, settings: settings,
                progressiveCommunication: true, now: { 66_002 }
            )
            let terminalAttempts = try await terminal.drainCommunications(ownerUserID: "alice", maximumRuns: 1)
            XCTAssertEqual(terminalAttempts.map(\.outcome), [.failed])
            let failedRun = try await restartedStore.run(ownerUserID: "alice", deliveryID: wakeup.id)
            let states = try await restartedStore.todoWakeupStates(ownerUserID: "alice", teamRoomID: room.id)
            XCTAssertEqual(failedRun?.id, run.id)
            XCTAssertEqual(failedRun?.checkpoint.modelCalls, 0)
            XCTAssertEqual(states[followup.id], .failed)
            try await terminal.retryTodoWakeup(ownerUserID: "alice", teamRoomID: room.id, todoID: followup.id)
        } else if legacyFailure {
            run.checkpoint.contextFailure = nil
            run.checkpoint.stopReason = "请求超时。"
            run.contextRetryAtUnixMs = nil
            try await restartedStore.saveRun(run)
            _ = try await restartedStore.failDelivery(
                ownerUserID: "alice", deliveryID: wakeup.id, error: "请求超时。", nowUnixMs: 1_001
            )
            let failedStates = try await restartedStore.todoWakeupStates(ownerUserID: "alice", teamRoomID: room.id)
            XCTAssertEqual(failedStates[followup.id], .failed)
            try await recovery.retryTodoWakeup(ownerUserID: "alice", teamRoomID: room.id, todoID: followup.id)
            let requeued = try await restartedStore.delivery(ownerUserID: "alice", deliveryID: wakeup.id)
            XCTAssertEqual(requeued?.status, .pending)
        }
        let completed = try await recovery.drainCommunications(ownerUserID: "alice", maximumRuns: 1)
        XCTAssertEqual(completed.map(\.deliveryID), [wakeup.id])
        XCTAssertEqual(completed.map(\.outcome), [.completed])
        let resumed = try await restartedStore.run(ownerUserID: "alice", deliveryID: wakeup.id)
        XCTAssertEqual(resumed?.id, run.id)
        XCTAssertEqual(resumed?.checkpoint.receipts["start-followup"]?.isError, false)
        XCTAssertNil(resumed?.contextRetryAtUnixMs)
        let todos = try await restartedStore.listTeamTodos(ownerUserID: "alice", teamRoomID: room.id, includeTerminal: true)
        XCTAssertEqual(todos.first { $0.id == proposal.id }?.status, .completed)
        XCTAssertEqual(todos.first { $0.id == followup.id }?.status, .inProgress)
        let statesAfterRetry = try await restartedStore.todoWakeupStates(ownerUserID: "alice", teamRoomID: room.id)
        XCTAssertTrue(statesAfterRetry.isEmpty)
        let duplicate = try await restartedStore.startNextReadyAgentTodo(
            ownerUserID: "alice", agentID: manager.id, nowUnixMs: 6_002
        )
        XCTAssertNil(duplicate)
    }
}

private struct TodoWakeupTestServices: AgentServiceProviding {
    private let memory: TodoWakeupTestMemory
    private let model = TodoWakeupTestModel()

    init(memoryFailures: Int) {
        memory = TodoWakeupTestMemory(failures: memoryFailures)
    }

    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing { memory }

    func makeAgentModel(configID: String, policy: AgentRunPolicy) async throws -> any AgentModelClient { model }
}

private actor TodoWakeupTestMemory: AgentMemoryServicing {
    private var failures: Int
    private let history = SchedulerTestMemory()

    init(failures: Int) {
        self.failures = failures
    }

    func ensureThread() async throws {}

    func sync(_ entries: [AgentMemoryEntry], reconciling: Bool) async throws {
        try await history.sync(entries, reconciling: reconciling)
    }

    func compose(_ request: AgentMemoryComposeRequest) async throws -> AgentMemoryContext {
        if failures > 0 {
            failures -= 1
            throw URLError(.timedOut)
        }
        return try await history.compose(request)
    }
}

private actor TodoWakeupTestModel: MemoryCapableTestModel {
    private var turns = 0

    func complete(
        messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval
    ) async throws -> AgentMessage {
        turns += 1
        let call: AgentToolCall
        switch turns {
        case 1:
            call = .init(id: "read-ready-notification", name: LocalAgentChatToolProvider.inboxToolName, arguments: "{}")
            XCTAssertEqual(tools.map(\.name), [call.name])
        case 2:
            call = .init(id: "start-followup", name: LocalAgentChatToolProvider.todoStartNextToolName, arguments: "{}")
            XCTAssertEqual(tools.map(\.name), [call.name])
        default:
            call = .init(id: "finish-handoff", name: LocalAgentChatToolProvider.completeManagerCycleToolName, arguments: "{}")
        }
        XCTAssertTrue(tools.contains { $0.name == call.name })
        return .init(role: .assistant, toolCalls: [call])
    }
}
