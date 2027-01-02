import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentGroupChatSchedulerTests {
    private func managerFixture(_ folder: URL) async throws -> (
        NativeAgentGroupChatService, LocalAgentProfile, ProjectAgentRoom, ProjectAgentRoom
    ) {
        let service = NativeAgentGroupChatService(databaseURL: folder.appendingPathComponent("chat.db"))
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(name: "单沟通层", rolePrompt: "处理全部会话消息。", modelConfigID: "fast-lane-model")
        )
        let team = try await store.createRoom(
            ownerUserID: "alice", projectID: "manager-serial", draft: .init(name: "团队")
        )
        _ = try await store.addMember(
            ownerUserID: "alice", roomID: team.id, agentID: agent.id, draft: .init(role: "沟通者")
        )
        let direct = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        return (service, agent, team, direct)
    }

    func testUnavailableManagerResumesFailedModelRequestWithOriginalReceipts() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("manager-unavailable-\(UUID())")
        let suite = "manager-retry-\(UUID())"
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let (service, _, _, direct) = try await managerFixture(folder)
        let store = try await service.store()
        let post = try await store.postMessage(
            ownerUserID: "alice", roomID: direct.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "继续沟通"), limits: .init()
        )
        let deliveryID = try XCTUnwrap(post.deliveries.first?.id)
        let services = UnavailableManagerServices()
        let scheduler = LocalAgentGroupChatScheduler(
            service: service, services: services, settings: .init(suiteName: suite),
            runtime: AgentRuntime(retrySleeper: { _ in })
        )
        let initial = try await scheduler.drainCommunication(ownerUserID: "alice", roomID: direct.id, maximumRuns: 1)
        XCTAssertEqual(initial.first?.outcome, .failed)
        let persisted = try await store.run(ownerUserID: "alice", deliveryID: deliveryID)
        var saved = try XCTUnwrap(persisted)
        XCTAssertTrue(saved.canRetryUnavailableModel)
        XCTAssertEqual(saved.checkpoint.modelCalls, 4)
        let receipt = try XCTUnwrap(saved.checkpoint.receipts["read-once"])
        saved.events[saved.events.count - 2].kind = "model_request_failed"
        XCTAssertTrue(saved.canRetryUnavailableModel, "Older HTTP 503 history must also be recoverable")
        var unsafe = saved
        unsafe.checkpoint.inFlightCallID = "uncertain"
        XCTAssertFalse(unsafe.canRetryUnavailableModel)
        unsafe = saved
        unsafe.checkpoint.pendingCalls = [.init(id: "pending", name: "send", arguments: "{}")]
        XCTAssertFalse(unsafe.canRetryUnavailableModel)
        unsafe = saved
        unsafe.checkpoint.stopReason = AgentRuntimeError.provider(403).localizedDescription
        XCTAssertFalse(unsafe.canRetryUnavailableModel)
        try await store.saveRun(saved)
        let resumed = try await scheduler.retryInterruptedDelivery(
            ownerUserID: "alice", projectID: direct.projectID, deliveryID: deliveryID
        )
        XCTAssertEqual(resumed.outcome, .completed, resumed.detail ?? "")
        let completed = try await store.run(ownerUserID: "alice", deliveryID: deliveryID)
        XCTAssertEqual(completed?.id, saved.id)
        XCTAssertEqual(completed?.checkpoint.receipts["read-once"], receipt)
        XCTAssertEqual(completed?.events.filter { $0.kind == "model_retry_authorized" }.count, 1)
        XCTAssertEqual(completed?.events.filter { $0.kind == "tool_started" &&
            $0.detail == LocalAgentChatToolProvider.readAllUnreadToolName }.count, 1)
        do {
            _ = try await scheduler.retryInterruptedDelivery(
                ownerUserID: "alice", projectID: direct.projectID, deliveryID: deliveryID
            )
            XCTFail("A completed run must never be restarted")
        } catch AgentGroupChatError.conflict {}
    }

    func testTimedOutManagerOnlyRetriesTheDisplayedFailureAndKeepsCompletedTools() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("manager-timeout-\(UUID())")
        let suite = "manager-timeout-\(UUID())"
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let (service, _, _, direct) = try await managerFixture(folder)
        let store = try await service.store()
        let post = try await store.postMessage(ownerUserID: "alice", roomID: direct.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Hello"))
        let delivery = try XCTUnwrap(post.deliveries.first)
        let worker = LocalAgentGroupChatScheduler(service: service,
            services: UnavailableManagerServices(model: .init(failure: .timeout)), settings: .init(suiteName: suite),
            runtime: AgentRuntime(retrySleeper: { _ in }))
        let changes = await service.changes(ownerUserID: "alice", roomID: direct.id)
        let initial = try await worker.drainCommunication(ownerUserID: "alice", roomID: direct.id, maximumRuns: 1)
        let event = try XCTUnwrap(initial.first?.modelFailureID)
        let persisted = try await store.run(ownerUserID: "alice", deliveryID: delivery.id)
        let saved = try XCTUnwrap(persisted)
        XCTAssertEqual(saved.events.suffix(2).map(\.kind), ["model_request_timeout", "stopped"])
        XCTAssertTrue(saved.canRetryUnavailableModel)
        XCTAssertEqual(saved.events.last?.id, event)
        let sentinel = UUID()
        await service.publishChange(.init(ownerUserID: "alice", roomID: direct.id, runID: sentinel, kind: .roomUpdated))
        var failure: LocalAgentGroupChatScheduler.DeliveryAttemptReceipt?
        for await change in changes where change.kind == .roomUpdated {
            if change.runID == sentinel { break }
            if let receipt = change.modelFailure { failure = receipt }
        }
        XCTAssertEqual(failure?.modelFailureID, event)
        do {
            _ = try await worker.retryInterruptedDelivery(ownerUserID: "alice", projectID: direct.projectID,
                deliveryID: delivery.id, expectedModelFailureID: UUID())
            XCTFail("A stale retry must not restart the delivery")
        } catch AgentGroupChatError.conflict {}
        let retryChanges = await service.changes(ownerUserID: "alice", roomID: direct.id)
        let resumed = try await worker.retryInterruptedDelivery(ownerUserID: "alice", projectID: direct.projectID,
            deliveryID: delivery.id, expectedModelFailureID: event)
        XCTAssertEqual(resumed.outcome, .completed, resumed.detail ?? "")
        await service.publishChange(.init(ownerUserID: "alice", roomID: direct.id, runID: sentinel, kind: .roomUpdated))
        var sawClaim = false
        for await change in retryChanges {
            if change.runID == sentinel { break }
            if change.kind == .deliveryClaimed, change.runID == saved.id { sawClaim = true }
        }
        XCTAssertTrue(sawClaim)
        let completed = try await store.run(ownerUserID: "alice", deliveryID: delivery.id)
        XCTAssertEqual(completed?.id, saved.id)
        XCTAssertEqual(completed?.checkpoint.receipts["read-once"], saved.checkpoint.receipts["read-once"])
        XCTAssertEqual(completed?.events.filter { $0.kind == "tool_started" &&
            $0.detail == LocalAgentChatToolProvider.readAllUnreadToolName }.count, 1)
    }

    func testPausingMidReplyKeepsDirectMessagesOutOfTeamInboxAndResumesSameRun() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("manager-pause-\(UUID())")
        let suite = "manager-pause-\(UUID())"
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let (service, agent, team, direct) = try await managerFixture(folder)
        let store = try await service.store()
        let post = try await store.postMessage(ownerUserID: "alice", roomID: direct.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Start"
        ))
        let id = try XCTUnwrap(post.deliveries.first?.id)
        let probe = CommunicationFastLaneProbe(holdsFirstManagerCall: true)
        let scheduler = LocalAgentGroupChatScheduler(
            service: service, services: PausingManagerServices(probe: probe),
            settings: .init(suiteName: suite), maximumConcurrentExecutions: 3
        )
        let first = Task { try await scheduler.drainCommunication(ownerUserID: "alice", roomID: direct.id, maximumRuns: 1) }
        await probe.waitUntilManagerStarts()
        let later = try await store.postMessage(ownerUserID: "alice", roomID: direct.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Later"
        ))
        try await store.setDirectRoomPaused(ownerUserID: "alice", roomID: direct.id, paused: true)
        await probe.releaseManager()
        let results = try await first.value
        XCTAssertEqual(results.first?.outcome, .suspended)
        let saved = try await store.run(ownerUserID: "alice", deliveryID: id)
        XCTAssertEqual(saved?.checkpoint.pausedByUser, true)
        let held = try await scheduler.drainCommunications(ownerUserID: "alice", maximumRuns: 1)
        XCTAssertTrue(held.isEmpty)
        let other = try await store.postMessage(ownerUserID: "alice", roomID: team.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Team", mentionedAgentIDs: [agent.id]
        ))
        let unread = try await store.listAllUnreadMessages(ownerUserID: "alice", agentID: agent.id)
        XCTAssertFalse(unread.flatMap(\.messages).contains { $0.id == later.message.id })
        let teamResults = try await scheduler.drainCommunications(ownerUserID: "alice", maximumRuns: 1)
        XCTAssertEqual(teamResults.first?.deliveryID, other.deliveries.first?.id)
        XCTAssertEqual(teamResults.first?.outcome, .completed)
        try await store.setDirectRoomPaused(ownerUserID: "alice", roomID: direct.id, paused: false)
        let available = try await store.listAllUnreadMessages(ownerUserID: "alice", agentID: agent.id)
        XCTAssertTrue(available.flatMap(\.messages).contains { $0.id == later.message.id })
        let resumed = try await scheduler.drainCommunications(ownerUserID: "alice", maximumRuns: 1)
        XCTAssertEqual(resumed.first?.deliveryID, id)
        XCTAssertEqual(resumed.first?.outcome, .completed, resumed.first?.detail ?? "")
        let done = try await store.run(ownerUserID: "alice", deliveryID: id)
        XCTAssertEqual(done?.id, saved?.id)
        XCTAssertNil(done?.checkpoint.pausedByUser)
    }

    func testRunningManagerReceivesCrossRoomMessagesWithoutStartingAnotherManager() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("manager-inbox-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (service, agent, team, direct) = try await managerFixture(folder)
        let store = try await service.store()
        _ = try await store.postMessage(
            ownerUserID: "alice", roomID: team.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "开始处理", mentionedAgentIDs: [agent.id]), limits: .init()
        )
        let probe = CommunicationFastLaneProbe(holdsFirstManagerCall: true)
        let suite = "manager-inbox-\(UUID())"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let scheduler = LocalAgentGroupChatScheduler(
            service: service, services: CommunicationFastLaneServices(probe: probe),
            settings: .init(suiteName: suite), maximumConcurrentExecutions: 3
        )
        let first = Task { try await scheduler.drainCommunication(ownerUserID: "alice", roomID: team.id, maximumRuns: 1) }
        await probe.waitUntilManagerStarts() // The current run has already read its inbox.
        let arrival = try await store.postMessage(
            ownerUserID: "alice", roomID: direct.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "运行中发来的新消息"), limits: .init()
        )
        let blocked = try await scheduler.drainCommunication(ownerUserID: "alice", roomID: direct.id, maximumRuns: 1)
        let callsWhileBlocked = await probe.managerCalls()
        let unreadWhileRunning = try await store.listAllUnreadMessages(ownerUserID: "alice", agentID: agent.id)
        let pending = try await store.delivery(ownerUserID: "alice", deliveryID: XCTUnwrap(arrival.deliveries.first).id)
        await probe.releaseManager()
        let firstResults = try await first.value

        XCTAssertTrue(blocked.isEmpty)
        XCTAssertEqual(callsWhileBlocked, 1)
        XCTAssertEqual(pending?.status, .pending)
        XCTAssertTrue(unreadWhileRunning.flatMap(\.messages).contains { $0.id == arrival.message.id })
        XCTAssertEqual(firstResults.first?.outcome, .completed)
        // Finishing an older inbox snapshot must not acknowledge a later arrival.
        let unreadAfterCompletion = try await store.listAllUnreadMessages(ownerUserID: "alice", agentID: agent.id)
        XCTAssertTrue(unreadAfterCompletion.flatMap(\.messages).contains { $0.id == arrival.message.id })
        let next = try await scheduler.drainCommunications(ownerUserID: "alice", maximumRuns: 1)
        XCTAssertEqual(next.first?.deliveryID, arrival.deliveries.first?.id)
        XCTAssertEqual(next.first?.outcome, .completed)
        let unreadAfterNext = try await store.listAllUnreadMessages(ownerUserID: "alice", agentID: agent.id)
        XCTAssertFalse(unreadAfterNext.flatMap(\.messages).contains { $0.id == arrival.message.id })
    }

    func testManualAndAutomaticRecoveryCannotStartSecondManagerOrClearReviewMarker() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("manager-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (service, agent, team, direct) = try await managerFixture(folder)
        let store = try await service.store()
        let oldPost = try await store.postMessage(
            ownerUserID: "alice", roomID: direct.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "原先暂停的私聊"), limits: .init()
        )
        let claimed = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 100)
        let oldDelivery = try XCTUnwrap(claimed)
        let runID = UUID()
        let context = try LocalAgentChatRunContext(
            ownerUserID: "alice", projectID: direct.projectID, roomID: direct.id, agentID: agent.id,
            deliveryID: oldDelivery.id, triggerMessageID: oldPost.message.id, rootMessageID: oldPost.message.rootMessageID,
            runID: runID.uuidString.lowercased(), hopCount: 0
        )
        var checkpoint = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: context), messages: [
            .init(role: .system, content: "system"), .init(role: .user, content: "恢复原运行"),
        ])
        checkpoint.id = runID
        var saved = try LocalAgentGroupChatRun(
            id: runID, context: context, modelConfigID: "fast-lane-model", policy: .init(), checkpoint: checkpoint,
            createdAtUnixMs: 100, updatedAtUnixMs: 100
        )
        try await store.saveRun(saved)
        _ = try await store.failDelivery(ownerUserID: "alice", deliveryID: oldDelivery.id, error: "fixture pause", nowUnixMs: 101)
        _ = try await store.postMessage(
            ownerUserID: "alice", roomID: team.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "当前沟通", mentionedAgentIDs: [agent.id]), limits: .init()
        )
        let probe = CommunicationFastLaneProbe(holdsFirstManagerCall: true)
        let suite = "manager-recovery-\(UUID())"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let services = CommunicationFastLaneServices(probe: probe)
        let scheduler = LocalAgentGroupChatScheduler(service: service, services: services, settings: .init(suiteName: suite), maximumConcurrentExecutions: 3)
        // A second scheduler facade must share ownership with the original one.
        let otherScheduler = LocalAgentGroupChatScheduler(service: service, services: services, settings: .init(suiteName: suite), maximumConcurrentExecutions: 3)
        let current = Task { try await scheduler.drainCommunication(ownerUserID: "alice", roomID: team.id, maximumRuns: 1) }
        await probe.waitUntilManagerStarts()
        // Recreate two durable running records left by the previous cross-room implementation.
        _ = try await store.reactivateManagerDeliveryForReview(ownerUserID: "alice", deliveryID: oldDelivery.id, nowUnixMs: 102)
        let manual = try await otherScheduler.resumeDelivery(ownerUserID: "alice", projectID: direct.projectID, deliveryID: oldDelivery.id)
        let recovered = try await otherScheduler.recoverInterruptedRuns(store: store, ownerUserID: "alice", maximumRuns: 3)
        let unchanged = try await store.run(ownerUserID: "alice", deliveryID: oldDelivery.id)
        let uncertain = AgentToolCall(id: "uncertain-send", name: LocalAgentChatToolProvider.sendMessageToolName, arguments: #"{"content":"原步骤"}"#)
        saved.checkpoint.messages.append(.init(role: .assistant, toolCalls: [uncertain]))
        saved.checkpoint.pendingCalls = [uncertain]
        saved.checkpoint.inFlightCallID = uncertain.id
        saved.checkpoint.status = .needsReview
        try await store.saveRun(saved)
        let review = try await otherScheduler.retryInterruptedDelivery(ownerUserID: "alice", projectID: direct.projectID, deliveryID: oldDelivery.id)
        let stillReviewed = try await store.run(ownerUserID: "alice", deliveryID: oldDelivery.id)
        let calls = await probe.managerCalls()
        await probe.releaseManager()
        _ = try await current.value

        XCTAssertEqual(manual.outcome, .suspended)
        XCTAssertTrue(recovered.isEmpty)
        XCTAssertEqual(unchanged?.checkpoint, checkpoint)
        XCTAssertEqual(review.outcome, .suspended)
        XCTAssertEqual(stillReviewed?.checkpoint.inFlightCallID, uncertain.id)
        XCTAssertEqual(stillReviewed?.checkpoint.status, .needsReview)
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(stillReviewed?.events.isEmpty == true)
    }

    func testScopedManagersShareOnlyTheirOwnRoomAcrossClaimsAndRecovery() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("manager-independent-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (service, agent, _, direct) = try await managerFixture(folder)
        let store = try await service.store()
        let other = try PostgresAgentGroupChatStore(databaseURL: folder.appendingPathComponent("chat.db"))
        let group = try await store.createGroupChat(ownerUserID: "alice", name: "群", agentIDs: [agent.id])
        for room in [direct, group, group] {
            _ = try await store.postMessage(
                ownerUserID: "alice", roomID: room.id,
                draft: .init(senderKind: .human, senderID: "alice", content: "并行", mentionedAgentIDs: [agent.id],
                             selectedProjects: []), limits: .init()
            )
        }
        let registry = service.activeDeliveryRegistry
        for (db, room) in [(store, direct), (other, group)] {
            let claim = try await db.claimNextDelivery(ownerUserID: "alice", roomID: room.id, agentID: agent.id,
                                                        lane: .manager, nowUnixMs: 100)
            let delivery = try XCTUnwrap(claim)
            let scoped = try await db.usesScopedInbox(delivery)
            let acquisition = await registry.acquire(deliveryID: delivery.id, ownerUserID: "alice", agentID: agent.id,
                                                     lane: .manager, roomID: room.id, scoped: scoped)
            XCTAssertEqual(acquisition, .acquired)
        }
        let pending = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, lane: .manager, nowUnixMs: 101)
        XCTAssertNil(pending)
        let sameRoom = await registry.acquire(deliveryID: "recovery", ownerUserID: "alice", agentID: agent.id,
                                              lane: .manager, roomID: group.id, scoped: true)
        XCTAssertEqual(sameRoom, .managerActive)
    }

    func testIndependentDatabaseConnectionsCannotClaimTwoManagersAcrossRooms() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("manager-atomic-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (service, agent, team, direct) = try await managerFixture(folder)
        let firstStore = try await service.store()
        let secondStore = try PostgresAgentGroupChatStore(databaseURL: folder.appendingPathComponent("chat.db"))
        for room in [team, direct] {
            _ = try await firstStore.postMessage(
                ownerUserID: "alice", roomID: room.id,
                draft: .init(senderKind: .human, senderID: "alice", content: "同时唤醒", mentionedAgentIDs: [agent.id]), limits: .init()
            )
        }
        async let teamClaim = firstStore.claimNextDelivery(ownerUserID: "alice", roomID: team.id, agentID: agent.id, lane: .manager, nowUnixMs: 100)
        async let directClaim = secondStore.claimNextDelivery(ownerUserID: "alice", roomID: direct.id, agentID: agent.id, lane: .manager, nowUnixMs: 100)
        let claims = try await [teamClaim, directClaim].compactMap { $0 }
        XCTAssertEqual(claims.count, 1)
        let held = try XCTUnwrap(claims.first)
        _ = try await firstStore.failDelivery(ownerUserID: "alice", deliveryID: held.id, error: "finished fixture", nowUnixMs: 101)
        let next = try await secondStore.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, lane: .manager, nowUnixMs: 102)
        XCTAssertNotNil(next)
        XCTAssertNotEqual(next?.roomID, held.roomID)
    }

    func testManagerHandoffReturnsUnstartedClaimToQueue() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("manager-handoff-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (service, agent, _, direct) = try await managerFixture(folder)
        let store = try await service.store()
        let arrival = try await store.postMessage(
            ownerUserID: "alice", roomID: direct.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "紧接着到达的消息"), limits: .init()
        )
        let ownership = await service.activeDeliveryRegistry.acquire(deliveryID: "finishing-previous-cycle", ownerUserID: "alice", agentID: agent.id, lane: .manager, roomID: direct.id)
        XCTAssertEqual(ownership, .acquired)
        let suite = "manager-handoff-\(UUID())"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let scheduler = LocalAgentGroupChatScheduler(service: service, services: CommunicationFastLaneServices(probe: CommunicationFastLaneProbe()), settings: .init(suiteName: suite))
        let blocked = try await scheduler.drainCommunications(ownerUserID: "alice", maximumRuns: 1)
        let pending = try await store.delivery(ownerUserID: "alice", deliveryID: XCTUnwrap(arrival.deliveries.first).id)
        let noRun = try await store.run(ownerUserID: "alice", deliveryID: XCTUnwrap(arrival.deliveries.first).id)
        await service.activeDeliveryRegistry.unregister(deliveryID: "finishing-previous-cycle")
        let next = try await scheduler.drainCommunications(ownerUserID: "alice", maximumRuns: 1)
        XCTAssertTrue(blocked.isEmpty)
        XCTAssertEqual(pending?.status, .pending)
        XCTAssertNil(noRun)
        XCTAssertEqual(next.first?.outcome, .completed)
    }

    func testUnrecoverablePausedManagerReleasesLaneForNextMessage() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("manager-paused-lane-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (service, agent, _, direct) = try await managerFixture(folder)
        let store = try await service.store()
        let firstPost = try await store.postMessage(
            ownerUserID: "alice", roomID: direct.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "旧消息"),
            limits: .init()
        )
        let firstClaim = try await store.claimNextDelivery(
            ownerUserID: "alice", agentID: agent.id, lane: .manager, nowUnixMs: 100
        )
        let firstDelivery = try XCTUnwrap(firstClaim)
        let runID = UUID()
        let context = try LocalAgentChatRunContext(
            ownerUserID: "alice", projectID: direct.projectID, roomID: direct.id,
            agentID: agent.id, deliveryID: firstDelivery.id,
            triggerMessageID: firstPost.message.id,
            rootMessageID: firstPost.message.rootMessageID,
            runID: runID.uuidString.lowercased(), hopCount: 0
        )
        var checkpoint = AgentRunCheckpoint(
            scope: LocalAgentGroupChatRun.runtimeScope(for: context),
            messages: [.init(role: .system, content: "system"), .init(role: .user, content: "旧消息")]
        )
        checkpoint.id = runID
        checkpoint.status = .paused
        checkpoint.stopReason = AgentRuntimeError.timeout.localizedDescription
        try await store.saveRun(try LocalAgentGroupChatRun(
            id: runID, context: context, modelConfigID: "fast-lane-model",
            policy: .init(), checkpoint: checkpoint,
            createdAtUnixMs: 100, updatedAtUnixMs: 200
        ))
        let nextPost = try await store.postMessage(
            ownerUserID: "alice", roomID: direct.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "新消息"),
            limits: .init()
        )
        let suite = "manager-paused-lane-\(UUID())"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let scheduler = LocalAgentGroupChatScheduler(
            service: service,
            services: CommunicationFastLaneServices(probe: CommunicationFastLaneProbe()),
            settings: .init(suiteName: suite)
        )

        let results = try await scheduler.drainAccount(ownerUserID: "alice", maximumRuns: 2)

        let released = try await store.delivery(
            ownerUserID: "alice", deliveryID: firstDelivery.id
        )
        let completed = try await store.delivery(
            ownerUserID: "alice", deliveryID: try XCTUnwrap(nextPost.deliveries.first).id
        )
        XCTAssertEqual(released?.status, .failed)
        XCTAssertEqual(completed?.status, .completed)
        XCTAssertTrue(results.contains { $0.deliveryID == firstDelivery.id && $0.outcome == .failed })
        XCTAssertTrue(results.contains {
            $0.deliveryID == nextPost.deliveries.first?.id && $0.outcome == .completed
        })
    }

    func testFreshUnrecoverablePausedManagerFailsDeliveryImmediately() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("manager-fresh-pause-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (service, _, _, direct) = try await managerFixture(folder)
        let store = try await service.store()
        let post = try await store.postMessage(
            ownerUserID: "alice", roomID: direct.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "会超时的消息"),
            limits: .init()
        )
        let delivery = try XCTUnwrap(post.deliveries.first)
        let suite = "manager-fresh-pause-\(UUID())"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let scheduler = LocalAgentGroupChatScheduler(
            service: service,
            services: CommunicationFastLaneServices(probe: CommunicationFastLaneProbe()),
            settings: .init(suiteName: suite),
            runtime: PausedManagerRuntime()
        )

        let results = try await scheduler.drainConversation(
            ownerUserID: "alice", roomID: direct.id, maximumRuns: 1
        )

        let storedDelivery = try await store.delivery(
            ownerUserID: "alice", deliveryID: delivery.id
        )
        let storedRun = try await store.run(ownerUserID: "alice", deliveryID: delivery.id)
        XCTAssertEqual(results.first?.outcome, .suspended)
        XCTAssertEqual(storedRun?.checkpoint.status, .paused)
        XCTAssertEqual(storedDelivery?.status, .failed)
    }
}

private struct PausedManagerRuntime: AgentRuntimeExecuting {
    func executeRun(
        checkpoint: AgentRunCheckpoint,
        scope: String,
        policy: AgentRunPolicy,
        model: any AgentModelClient,
        tools: [AgentToolDefinition],
        execute: @escaping AgentRuntime.Executor,
        completionCheck: @escaping AgentRuntime.CompletionCheck,
        incompletionReminder: @escaping AgentRuntime.IncompletionReminder,
        contextProvider: (any AgentContextProviding)?,
        shouldPause: @escaping @Sendable () async -> Bool,
        record: @escaping AgentRuntime.Recorder
    ) async throws -> AgentRunCheckpoint {
        var paused = checkpoint
        paused.status = .paused
        paused.stopReason = AgentRuntimeError.timeout.localizedDescription
        return paused
    }
}

// Keep the scripted model's position for the suspended call. A fresh script would
// reissue the already-committed inbox read with the same tool call ID.
private actor PausingManagerServices: AgentServiceProviding {
    let probe: CommunicationFastLaneProbe
    let directModel: CommunicationFastLaneModel
    let memoryRegistry = SchedulerTestMemoryRegistry()

    init(probe: CommunicationFastLaneProbe) {
        self.probe = probe
        directModel = CommunicationFastLaneModel(probe: probe)
    }

    func makeAgentModel(configID: String, policy: AgentRunPolicy) async throws -> any AgentModelClient {
        if await probe.managerCalls() == 1 { return CommunicationFastLaneModel(probe: probe) }
        return directModel
    }

    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        await memoryRegistry.memory(for: scope)
    }
}

private struct UnavailableManagerServices: AgentServiceProviding {
    let model: UnavailableManagerModel
    init(model: UnavailableManagerModel = .init()) { self.model = model }
    let registry = SchedulerTestMemoryRegistry()
    func makeAgentModel(configID: String, policy: AgentRunPolicy) async throws -> any AgentModelClient { model }
    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        await registry.memory(for: scope)
    }
}

private actor UnavailableManagerModel: MemoryCapableTestModel {
    let failure: AgentRuntimeError
    init(failure: AgentRuntimeError = .provider(503)) { self.failure = failure }
    private var count = 0

    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) throws -> AgentMessage {
        count += 1
        switch count {
        case 1:
            return .init(role: .assistant, toolCalls: [.init(
                id: "read-once", name: LocalAgentChatToolProvider.readAllUnreadToolName, arguments: "{}"
            )])
        case 2...4:
            throw failure
        case 5:
            return .init(role: .assistant, toolCalls: [.init(
                id: "send-once", name: LocalAgentChatToolProvider.sendMessageToolName,
                arguments: #"{"content":"继续处理完成。"}"#
            )])
        default:
            return .init(role: .assistant, toolCalls: [.init(
                id: "done", name: LocalAgentChatToolProvider.completeManagerCycleToolName, arguments: "{}"
            )])
        }
    }
}
