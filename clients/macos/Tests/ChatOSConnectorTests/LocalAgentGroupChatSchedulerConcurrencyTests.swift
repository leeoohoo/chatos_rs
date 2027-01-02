import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import ChatOSWorkerRuntime
import Foundation
import XCTest

extension LocalAgentGroupChatSchedulerTests {
    func testSharedMachineCapacityQueuesAgentBeforeDeliveryClaim() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-agent-shared-machine-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = NativeAgentGroupChatService(
            databaseURL: folder.appendingPathComponent("chat.db")
        )
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "共享资源 Agent",
                rolePrompt: "验证 claim 前准入。",
                modelConfigID: "parallel-model"
            )
        )
        let room = try await store.openHumanAgentDirect(
            ownerUserID: "alice",
            agentID: agent.id
        )
        let post = try await store.postMessage(
            ownerUserID: "alice",
            roomID: room.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "等待共享额度"),
            limits: .init()
        )
        let delivery = try XCTUnwrap(post.deliveries.first)

        let machineGovernor = ClientMachineResourceGovernor(budget: .init(
            availableResourceUnits: 2,
            reservedHostResourceUnits: 2,
            maximumAgentRuns: 1,
            maximumMediaWorkers: 2,
            maximumCodeReadWorkers: 2
        ))
        let media = try await machineGovernor.acquire(context: .init(
            kind: .mediaWorker,
            priority: .interactive,
            operation: "occupied-media"
        ))
        let codeRead = try await machineGovernor.acquire(context: .init(
            kind: .codeReadWorker,
            priority: .interactive,
            operation: "occupied-code-read"
        ))
        let settingsSuite = "local-agent-shared-machine-tests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: settingsSuite) }
        let scheduler = LocalAgentGroupChatScheduler(
            service: service,
            services: ParallelSchedulerTestServices(probe: SchedulerConcurrencyProbe()),
            settings: .init(suiteName: settingsSuite),
            maximumConcurrentExecutions: 1,
            machineResourceGovernor: machineGovernor
        )
        let drain = Task {
            try await scheduler.drainCommunications(ownerUserID: "alice", maximumRuns: 1)
        }
        for _ in 0..<200 {
            let snapshot = await machineGovernor.snapshot()
            if snapshot.queued.contains(where: { $0.kind == .agentRun }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        var snapshot = await machineGovernor.snapshot()
        XCTAssertEqual(snapshot.queued.filter { $0.kind == .agentRun }.count, 1)
        let unclaimed = try await store.delivery(
            ownerUserID: "alice",
            deliveryID: delivery.id
        )
        XCTAssertEqual(unclaimed?.status, .pending)
        XCTAssertEqual(snapshot.queued.first?.priority, .background)
        // Both drains see the same pending delivery. With one slot the visible
        // room must claim it first and the heartbeat must never duplicate it.
        let foreground = Task {
            try await scheduler.drainCommunication(ownerUserID: "alice", roomID: room.id, maximumRuns: 1)
        }
        for _ in 0..<200 {
            if await machineGovernor.snapshot().queued.count == 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        snapshot = await machineGovernor.snapshot()
        XCTAssertEqual(snapshot.queued.map(\.priority), [.background, .interactive])
        await media.releaseAndWait()
        await codeRead.releaseAndWait()
        let results = try await foreground.value
        let background = try await drain.value
        XCTAssertTrue(background.isEmpty)
        XCTAssertEqual(results.first?.deliveryID, delivery.id)
        XCTAssertEqual(results.first?.outcome, .completed)
        snapshot = await machineGovernor.snapshot()
        XCTAssertTrue(snapshot.active.isEmpty)
        XCTAssertTrue(snapshot.queued.isEmpty)
    }

    func testSchedulerRunsDifferentAgentsConcurrentlyButClaimsOneDeliveryPerAgent() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-agent-parallel-scheduler-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let nativeService = NativeAgentGroupChatService(
            databaseURL: folder.appendingPathComponent("chat.db")
        )
        let store = try await nativeService.store()
        let first = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(name: "架构师", rolePrompt: "负责架构。", modelConfigID: "parallel-model")
        )
        let second = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(name: "客户端", rolePrompt: "负责客户端。", modelConfigID: "parallel-model")
        )
        let room = try await store.createRoom(
            ownerUserID: "alice",
            projectID: "project-parallel",
            draft: .init(name: "并行项目群")
        )
        for agent in [first, second] {
            _ = try await store.addMember(
                ownerUserID: "alice",
                roomID: room.id,
                agentID: agent.id,
                draft: .init(role: agent.draft.name)
            )
        }
        let post = try await store.postMessage(
            ownerUserID: "alice",
            roomID: room.id,
            draft: .init(
                senderKind: .human,
                senderID: "alice",
                content: "请并行处理",
                mentionedAgentIDs: [first.id, second.id]
            ),
            limits: .init()
        )
        XCTAssertEqual(post.deliveries.count, 2)

        let probe = SchedulerConcurrencyProbe()
        let settingsSuite = "local-agent-parallel-scheduler-tests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: settingsSuite) }
        let scheduler = LocalAgentGroupChatScheduler(
            service: nativeService,
            services: ParallelSchedulerTestServices(probe: probe),
            settings: .init(suiteName: settingsSuite),
            maximumConcurrentExecutions: 2
        )
        let results = try await scheduler.drainProject(
            ownerUserID: "alice",
            projectID: "project-parallel",
            maximumRuns: 2
        )

        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(Set(results.map(\.agentID)), Set([first.id, second.id]))
        XCTAssertTrue(results.allSatisfy { $0.outcome == .completed })
        let maximumConcurrentCalls = await probe.maximumConcurrentCalls()
        XCTAssertGreaterThanOrEqual(maximumConcurrentCalls, 2)
        for delivery in post.deliveries {
            let stored = try await store.delivery(
                ownerUserID: "alice",
                deliveryID: delivery.id
            )
            XCTAssertEqual(stored?.status, .completed)
        }
    }

    func testSchedulerRunsIndependentInboxesOfOneAgentConcurrently() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("parallel-inboxes-\(UUID())")
        let suite = "parallel-inboxes-\(UUID())"
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let service = NativeAgentGroupChatService(databaseURL: folder.appendingPathComponent("chat.db"))
        let store = try await service.store()
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "Concurrent", rolePrompt: "Respond", modelConfigID: "parallel-model"
        ))
        let direct = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let group = try await store.createGroupChat(ownerUserID: "alice", name: "Group", agentIDs: [agent.id])
        for room in [direct, group] {
            _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .human, senderID: "alice", content: room.id, mentionedAgentIDs: [agent.id], selectedProjects: []
            ))
        }
        let probe = SchedulerConcurrencyProbe()
        let scheduler = LocalAgentGroupChatScheduler(service: service, services: ParallelSchedulerTestServices(probe: probe),
            settings: .init(suiteName: suite), maximumConcurrentExecutions: 2)
        let results = try await scheduler.drainCommunications(ownerUserID: "alice", maximumRuns: 2)
        XCTAssertEqual(results.count, 2)
        XCTAssertTrue(results.allSatisfy { $0.outcome == .completed }, "\(results)")
        let peak = await probe.maximumConcurrentCalls()
        XCTAssertEqual(peak, 2)
    }

    func testSchedulerSerializesOneAgentsManagerAcrossRooms() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-agent-cross-room-scheduler-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = NativeAgentGroupChatService(
            databaseURL: folder.appendingPathComponent("chat.db")
        )
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "跨会话 Agent",
                rolePrompt: "独立处理不同会话。",
                modelConfigID: "parallel-model"
            )
        )
        let team = try await store.createRoom(
            ownerUserID: "alice",
            projectID: "cross-room-project",
            draft: .init(name: "跨会话项目")
        )
        _ = try await store.addMember(
            ownerUserID: "alice",
            roomID: team.id,
            agentID: agent.id,
            draft: .init(role: "执行者")
        )
        let direct = try await store.openHumanAgentDirect(
            ownerUserID: "alice",
            agentID: agent.id
        )
        let teamPost = try await store.postMessage(
            ownerUserID: "alice",
            roomID: team.id,
            draft: .init(
                senderKind: .human,
                senderID: "alice",
                content: "处理项目会话",
                mentionedAgentIDs: [agent.id]
            ),
            limits: .init()
        )
        let directPost = try await store.postMessage(
            ownerUserID: "alice",
            roomID: direct.id,
            draft: .init(
                senderKind: .human,
                senderID: "alice",
                content: "同时处理私聊会话"
            ),
            limits: .init()
        )

        let probe = SchedulerConcurrencyProbe()
        let settingsSuite = "local-agent-cross-room-scheduler-tests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: settingsSuite) }
        let scheduler = LocalAgentGroupChatScheduler(
            service: service,
            services: ParallelSchedulerTestServices(probe: probe),
            settings: .init(suiteName: settingsSuite),
            maximumConcurrentExecutions: 2
        )

        let results = try await scheduler.drainCommunications(
            ownerUserID: "alice",
            maximumRuns: 2
        )

        let expectedDeliveryIDs = Set((teamPost.deliveries + directPost.deliveries).map(\.id))
        XCTAssertEqual(results.count, 1)
        XCTAssertTrue(Set(results.map(\.deliveryID)).isSubset(of: expectedDeliveryIDs))
        for id in expectedDeliveryIDs {
            let covered = try await store.delivery(ownerUserID: "alice", deliveryID: id)
            XCTAssertEqual(covered?.status, .completed)
        }
        XCTAssertTrue(results.allSatisfy { $0.outcome == .completed })
        let maximumConcurrentCalls = await probe.maximumConcurrentCalls()
        XCTAssertEqual(maximumConcurrentCalls, 1)
    }

    func testRecoveryRefillsCapacityBeforeSlowIndependentRunFinishes() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-agent-parallel-recovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = NativeAgentGroupChatService(
            databaseURL: folder.appendingPathComponent("chat.db")
        )
        let store = try await service.store()
        var expectedDeliveryIDs = Set<String>()
        for index in 0..<3 {
            let agent = try await store.createAgent(
                ownerUserID: "alice",
                draft: .init(
                    name: "恢复 Agent \(index)",
                    rolePrompt: "独立恢复不同会话。",
                    modelConfigID: "recovery-parallel-model"
                )
            )
            let room = try await store.openHumanAgentDirect(
                ownerUserID: "alice",
                agentID: agent.id
            )
            let post = try await store.postMessage(
                ownerUserID: "alice",
                roomID: room.id,
                draft: .init(
                    senderKind: .human,
                    senderID: "alice",
                    content: "恢复独立会话 \(index)"
                ),
                limits: .init()
            )
            let claimedValue = try await store.claimNextDelivery(
                ownerUserID: "alice",
                roomID: room.id,
                agentID: agent.id,
                nowUnixMs: Int64(100 + index)
            )
            let delivery = try XCTUnwrap(claimedValue)
            expectedDeliveryIDs.insert(delivery.id)
            let runID = UUID()
            let context = try LocalAgentChatRunContext(
                ownerUserID: "alice",
                projectID: room.projectID,
                roomID: room.id,
                agentID: agent.id,
                deliveryID: delivery.id,
                triggerMessageID: delivery.messageID,
                rootMessageID: delivery.rootMessageID,
                runID: runID.uuidString.lowercased(),
                hopCount: delivery.hopCount
            )
            var checkpoint = AgentRunCheckpoint(
                scope: LocalAgentGroupChatRun.runtimeScope(for: context),
                messages: [
                    .init(role: .system, content: "system"),
                    .init(role: .user, content: post.message.content),
                ]
            )
            checkpoint.id = runID
            checkpoint.status = .ready
            try await store.saveRun(try LocalAgentGroupChatRun(
                id: runID,
                context: context,
                modelConfigID: agent.draft.modelConfigID,
                policy: .init(),
                checkpoint: checkpoint,
                createdAtUnixMs: Int64(100 + index),
                updatedAtUnixMs: Int64(100 + index)
            ))
        }

        let probe = RecoveryRollingWindowProbe()
        let settingsSuite = "local-agent-parallel-recovery-tests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: settingsSuite) }
        let scheduler = LocalAgentGroupChatScheduler(
            service: service,
            services: SchedulerRollingWindowServices(
                probe: probe,
                expectedConfigID: "recovery-parallel-model"
            ),
            settings: .init(suiteName: settingsSuite),
            maximumConcurrentExecutions: 2,
            now: { 1_000 }
        )

        let recoveryTask = Task {
            try await scheduler.recoverInterruptedRuns(
                store: store,
                ownerUserID: "alice",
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
            "a released recovery slot must refill before the unrelated slow run finishes"
        )
        await probe.releaseFirst()
        let results = try await recoveryTask.value

        XCTAssertEqual(Set(results.map(\.deliveryID)), expectedDeliveryIDs)
        XCTAssertTrue(results.allSatisfy { $0.outcome == .completed })
        let maximumConcurrentCalls = await probe.maximumConcurrentCalls()
        XCTAssertEqual(maximumConcurrentCalls, 2)
    }

    func testAccountDrainRefillsCapacityBeforeSlowIndependentDeliveryFinishes() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-agent-account-rolling-window-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = NativeAgentGroupChatService(
            databaseURL: folder.appendingPathComponent("chat.db")
        )
        let store = try await service.store()
        var expectedDeliveryIDs = Set<String>()
        for index in 0..<3 {
            let agent = try await store.createAgent(
                ownerUserID: "alice",
                draft: .init(
                    name: "滚动调度 Agent \(index)",
                    rolePrompt: "独立处理新消息。",
                    modelConfigID: "fresh-rolling-model"
                )
            )
            let room = try await store.openHumanAgentDirect(
                ownerUserID: "alice",
                agentID: agent.id
            )
            let post = try await store.postMessage(
                ownerUserID: "alice",
                roomID: room.id,
                draft: .init(
                    senderKind: .human,
                    senderID: "alice",
                    content: "独立新消息 \(index)"
                ),
                limits: .init()
            )
            expectedDeliveryIDs.formUnion(post.deliveries.map(\.id))
        }

        let probe = RecoveryRollingWindowProbe()
        let settingsSuite = "local-agent-account-rolling-window-tests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: settingsSuite) }
        let scheduler = LocalAgentGroupChatScheduler(
            service: service,
            services: SchedulerRollingWindowServices(
                probe: probe,
                expectedConfigID: "fresh-rolling-model"
            ),
            settings: .init(suiteName: settingsSuite),
            maximumConcurrentExecutions: 2,
            now: { 1_000 }
        )

        let drainTask = Task {
            try await scheduler.drainCommunications(
                ownerUserID: "alice",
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
            "a released account-drain slot must refill before the unrelated slow delivery finishes"
        )
        await probe.releaseFirst()
        let results = try await drainTask.value

        XCTAssertEqual(Set(results.map(\.deliveryID)), expectedDeliveryIDs)
        XCTAssertTrue(results.allSatisfy { $0.outcome == .completed })
        let maximumConcurrentCalls = await probe.maximumConcurrentCalls()
        XCTAssertEqual(maximumConcurrentCalls, 2)
    }
}
