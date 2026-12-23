import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import ChatOSWorkerRuntime
import Foundation
import XCTest

extension LocalAgentGroupChatSchedulerTests {
    func testConversationDrainRefillsCapacityBeforeSlowIndependentDeliveryFinishes() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-agent-conversation-rolling-window-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = NativeAgentGroupChatService(
            databaseURL: folder.appendingPathComponent("chat.db")
        )
        let store = try await service.store()
        let room = try await store.createRoom(
            ownerUserID: "alice",
            projectID: "conversation-rolling-project",
            draft: .init(name: "会话滚动补位项目")
        )
        var agentIDs: [String] = []
        for index in 0..<3 {
            let agent = try await store.createAgent(
                ownerUserID: "alice",
                draft: .init(
                    name: "同房间 Agent \(index)",
                    rolePrompt: "独立处理同一房间内分配给自己的消息。",
                    modelConfigID: "conversation-rolling-model"
                )
            )
            agentIDs.append(agent.id)
            _ = try await store.addMember(
                ownerUserID: "alice",
                roomID: room.id,
                agentID: agent.id,
                draft: .init(role: "并行成员 \(index)")
            )
        }
        let post = try await store.postMessage(
            ownerUserID: "alice",
            roomID: room.id,
            draft: .init(
                senderKind: .human,
                senderID: "alice",
                content: "请三个 Agent 独立处理",
                mentionedAgentIDs: agentIDs
            ),
            limits: .init()
        )
        XCTAssertEqual(post.deliveries.count, 3)

        let probe = RecoveryRollingWindowProbe()
        let settingsSuite = "local-agent-conversation-rolling-window-tests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: settingsSuite) }
        let scheduler = LocalAgentGroupChatScheduler(
            service: service,
            services: SchedulerRollingWindowServices(
                probe: probe,
                expectedConfigID: "conversation-rolling-model"
            ),
            settings: .init(suiteName: settingsSuite),
            maximumConcurrentExecutions: 2,
            now: { 1_000 }
        )

        let drainTask = Task {
            try await scheduler.drainProject(
                ownerUserID: "alice",
                projectID: "conversation-rolling-project",
                maximumRuns: 3
            )
        }
        await probe.waitUntilFirstStarts()

        var thirdStarted = false
        for _ in 0..<100 {
            if await probe.hasThirdStarted() {
                thirdStarted = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(
            thirdStarted,
            "a released conversation slot must refill before the unrelated slow delivery finishes"
        )
        await probe.releaseFirst()
        let results = try await drainTask.value

        XCTAssertEqual(Set(results.map(\.deliveryID)), Set(post.deliveries.map(\.id)))
        XCTAssertTrue(results.allSatisfy { $0.outcome == .completed })
        let maximumConcurrentCalls = await probe.maximumConcurrentCalls()
        XCTAssertEqual(maximumConcurrentCalls, 2)
    }

    func testAccountPassStartsFreshDeliveryWhileInterruptedRunIsStillRecovering() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-agent-recovery-fresh-fairness-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = NativeAgentGroupChatService(
            databaseURL: folder.appendingPathComponent("chat.db")
        )
        let store = try await service.store()

        let recoveringAgent = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "恢复中的 Agent",
                rolePrompt: "恢复中断任务。",
                modelConfigID: "mixed-account-model"
            )
        )
        let recoveringRoom = try await store.openHumanAgentDirect(
            ownerUserID: "alice",
            agentID: recoveringAgent.id
        )
        let recoveringPost = try await store.postMessage(
            ownerUserID: "alice",
            roomID: recoveringRoom.id,
            draft: .init(
                senderKind: .human,
                senderID: "alice",
                content: "恢复这条中断消息"
            ),
            limits: .init()
        )
        let recoveringDeliveryValue = try await store.claimNextDelivery(
            ownerUserID: "alice",
            roomID: recoveringRoom.id,
            agentID: recoveringAgent.id,
            nowUnixMs: 100
        )
        let recoveringDelivery = try XCTUnwrap(recoveringDeliveryValue)
        let runID = UUID()
        let context = try LocalAgentChatRunContext(
            ownerUserID: "alice",
            projectID: recoveringRoom.projectID,
            roomID: recoveringRoom.id,
            agentID: recoveringAgent.id,
            deliveryID: recoveringDelivery.id,
            triggerMessageID: recoveringDelivery.messageID,
            rootMessageID: recoveringDelivery.rootMessageID,
            runID: runID.uuidString.lowercased(),
            hopCount: recoveringDelivery.hopCount
        )
        var checkpoint = AgentRunCheckpoint(
            scope: LocalAgentGroupChatRun.runtimeScope(for: context),
            messages: [
                .init(role: .system, content: "system"),
                .init(role: .user, content: recoveringPost.message.content),
            ]
        )
        checkpoint.id = runID
        checkpoint.status = .ready
        try await store.saveRun(try LocalAgentGroupChatRun(
            id: runID,
            context: context,
            modelConfigID: recoveringAgent.draft.modelConfigID,
            policy: .init(),
            checkpoint: checkpoint,
            createdAtUnixMs: 100,
            updatedAtUnixMs: 100
        ))

        let freshAgent = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "新任务 Agent",
                rolePrompt: "处理新的后台任务。",
                modelConfigID: "mixed-account-model"
            )
        )
        let freshRoom = try await store.openHumanAgentDirect(
            ownerUserID: "alice",
            agentID: freshAgent.id
        )
        let freshPost = try await store.postMessage(
            ownerUserID: "alice",
            roomID: freshRoom.id,
            draft: .init(
                senderKind: .human,
                senderID: "alice",
                content: "不要等待恢复任务，立即处理"
            ),
            limits: .init()
        )
        let freshDelivery = try XCTUnwrap(freshPost.deliveries.first)

        let probe = RecoveryRollingWindowProbe()
        let settingsSuite = "local-agent-recovery-fresh-fairness-tests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: settingsSuite) }
        let scheduler = LocalAgentGroupChatScheduler(
            service: service,
            services: SchedulerRollingWindowServices(
                probe: probe,
                expectedConfigID: "mixed-account-model"
            ),
            settings: .init(suiteName: settingsSuite),
            maximumConcurrentExecutions: 2,
            now: { 1_000 }
        )

        let drainTask = Task {
            try await scheduler.drainAccount(ownerUserID: "alice", maximumRuns: 2)
        }
        await probe.waitUntilFirstStarts()

        var secondStarted = false
        for _ in 0..<100 {
            if await probe.hasSecondStarted() {
                secondStarted = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(
            secondStarted,
            "fresh background work must start before an unrelated interrupted run finishes recovery"
        )
        await probe.releaseFirst()
        let results = try await drainTask.value

        XCTAssertEqual(
            Set(results.map(\.deliveryID)),
            Set([recoveringDelivery.id, freshDelivery.id])
        )
        XCTAssertTrue(results.allSatisfy { $0.outcome == .completed })
        let maximumConcurrentCalls = await probe.maximumConcurrentCalls()
        XCTAssertEqual(maximumConcurrentCalls, 2)
    }

    func testSchedulerRunsOneAgentsTodosAcrossIndependentTeamsConcurrently() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-agent-cross-team-executors-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = NativeAgentGroupChatService(
            databaseURL: folder.appendingPathComponent("chat.db")
        )
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "跨项目执行 Agent",
                rolePrompt: "独立处理不同项目任务。",
                modelConfigID: "lane-model"
            )
        )
        var todos: [LocalAgentTodo] = []
        for index in 0..<2 {
            let room = try await store.createRoom(
                ownerUserID: "alice",
                projectID: "cross-team-project-\(index)",
                draft: .init(name: "并行团队 \(index)")
            )
            _ = try await store.addMember(
                ownerUserID: "alice",
                roomID: room.id,
                agentID: agent.id,
                draft: .init(role: "执行者")
            )
            todos.append(try await store.createAgentTodo(
                ownerUserID: "alice",
                agentID: agent.id,
                requestKey: "cross-team-todo-\(index)",
                draft: .init(title: "并行任务 \(index)", teamRoomID: room.id),
                nowUnixMs: Int64(100 + index)
            ))
        }
        var deliveries: [ProjectAgentDelivery] = []
        for index in 0..<2 {
            let delivery = try await store.startNextReadyAgentTodo(
                ownerUserID: "alice",
                agentID: agent.id,
                nowUnixMs: Int64(200 + index)
            )
            deliveries.append(try XCTUnwrap(delivery))
        }
        XCTAssertEqual(Set(deliveries.compactMap(\.todoID)), Set(todos.map(\.id)))

        let probe = SchedulerConcurrencyProbe()
        let settingsSuite = "local-agent-cross-team-executor-tests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: settingsSuite) }
        let scheduler = LocalAgentGroupChatScheduler(
            service: service,
            services: LaneSchedulerTestServices(probe: probe),
            settings: .init(suiteName: settingsSuite),
            maximumConcurrentExecutions: 2,
            now: { 1_000 }
        )

        let results = try await scheduler.drainAccount(
            ownerUserID: "alice",
            maximumRuns: 2
        )

        XCTAssertEqual(Set(results.map(\.deliveryID)), Set(deliveries.map(\.id)))
        XCTAssertTrue(results.allSatisfy { $0.outcome == .completed })
        let maximumConcurrentCalls = await probe.maximumConcurrentCalls()
        XCTAssertGreaterThanOrEqual(maximumConcurrentCalls, 2)
        for todo in todos {
            let stored = try await store.agentTodo(
                ownerUserID: "alice",
                agentID: agent.id,
                todoID: todo.id
            )
            XCTAssertEqual(stored?.status, .completed)
        }
    }

    func testLaterCrossTeamExecutorStartsWhileEarlierAccountDrainIsStillRunning() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-agent-late-cross-team-executor-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = NativeAgentGroupChatService(
            databaseURL: folder.appendingPathComponent("chat.db")
        )
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "动态并行 Agent",
                rolePrompt: "后到的独立任务不能等待前一个项目。",
                modelConfigID: "cross-team-isolation-model"
            )
        )
        var todos: [LocalAgentTodo] = []
        for index in 0..<2 {
            let room = try await store.createRoom(
                ownerUserID: "alice",
                projectID: "late-cross-team-project-\(index)",
                draft: .init(name: "动态并行团队 \(index)")
            )
            _ = try await store.addMember(
                ownerUserID: "alice",
                roomID: room.id,
                agentID: agent.id,
                draft: .init(role: "执行者")
            )
            todos.append(try await store.createAgentTodo(
                ownerUserID: "alice",
                agentID: agent.id,
                requestKey: "late-cross-team-todo-\(index)",
                draft: .init(title: "动态并行任务 \(index)", teamRoomID: room.id),
                nowUnixMs: Int64(100 + index)
            ))
        }
        let firstDeliveryValue = try await store.startNextReadyAgentTodo(
            ownerUserID: "alice",
            agentID: agent.id,
            nowUnixMs: 200
        )
        let firstDelivery = try XCTUnwrap(firstDeliveryValue)
        let probe = CrossTeamExecutorIsolationProbe()
        let settingsSuite = "local-agent-late-cross-team-tests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: settingsSuite) }
        let scheduler = LocalAgentGroupChatScheduler(
            service: service,
            services: CrossTeamExecutorIsolationServices(probe: probe),
            settings: .init(suiteName: settingsSuite),
            maximumConcurrentExecutions: 2,
            now: { 1_000 }
        )

        let firstDrain = Task {
            try await scheduler.drainAccount(ownerUserID: "alice", maximumRuns: 1)
        }
        await probe.waitUntilFirstStarts()
        let secondDeliveryValue = try await store.startNextReadyAgentTodo(
            ownerUserID: "alice",
            agentID: agent.id,
            nowUnixMs: 201
        )
        let secondDelivery = try XCTUnwrap(secondDeliveryValue)
        let secondDrain = Task {
            try await scheduler.drainAccount(ownerUserID: "alice", maximumRuns: 1)
        }

        var secondStarted = false
        for _ in 0..<100 {
            if await probe.hasSecondStarted() {
                secondStarted = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(secondStarted, "later independent executor must not wait for the first run")
        guard secondStarted else {
            await probe.releaseFirst()
            _ = try await firstDrain.value
            secondDrain.cancel()
            _ = try? await secondDrain.value
            return
        }

        let secondResults = try await secondDrain.value
        XCTAssertEqual(secondResults.map(\.deliveryID), [secondDelivery.id])
        let firstStillRunning = try await store.delivery(
            ownerUserID: "alice",
            deliveryID: firstDelivery.id
        )
        XCTAssertEqual(firstStillRunning?.status, .running)

        await probe.releaseFirst()
        let firstResults = try await firstDrain.value
        XCTAssertEqual(firstResults.map(\.deliveryID), [firstDelivery.id])
        XCTAssertEqual(Set([firstDelivery.todoID, secondDelivery.todoID].compactMap { $0 }), Set(todos.map(\.id)))
        for todo in todos {
            let stored = try await store.agentTodo(ownerUserID: "alice", agentID: agent.id, todoID: todo.id)
            XCTAssertEqual(stored?.status, .completed)
            XCTAssertEqual(stored?.result, "独立项目任务已完成。")
        }
    }
}
