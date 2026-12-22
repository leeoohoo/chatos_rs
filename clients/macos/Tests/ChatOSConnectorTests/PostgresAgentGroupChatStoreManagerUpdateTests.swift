@testable import ChatOSConnector
import ChatOSAgentRuntime
import ChatOSCore
import Foundation
import XCTest

extension PostgresAgentGroupChatStoreTests {
    private func deliveryTeam(_ store: PostgresAgentGroupChatStore) async throws -> (String, String, String) {
        let room = try await store.createDeliveryTeam(
            ownerUserID: "a", projectID: "p", draft: .init(name: "team"), modelConfigID: "test"
        )
        let manager = try XCTUnwrap(room.projectManagerAgentID)
        let members = try await store.listMembers(ownerUserID: "a", roomID: room.id)
        let worker = try XCTUnwrap(members.first { $0.agentID != manager }?.agentID)
        return (room.id, manager, worker)
    }

    func testReopenedTodoArchivesEvidenceAndRequiresNewChecksAndSnapshot() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let (room, manager, worker) = try await deliveryTeam(store)
        let asset = try await store.upsertTeamAsset(
            ownerUserID: "a", teamRoomID: room, assetID: nil, editorAgentID: manager,
            category: .decision, title: "字段", markdown: "v1 姓名和电话", expectedRevision: nil, nowUnixMs: 100
        )
        let todo = try await store.createAgentTodo(
            ownerUserID: "a", agentID: worker, requestKey: "export",
            draft: .init(title: "复核报表", detail: "姓名和电话", teamRoomID: room, creatorAgentID: manager), nowUnixMs: 101
        )
        let batch = try await store.enqueuePendingAgentTodos(ownerUserID: "a", nowUnixMs: 102)
        let first = try XCTUnwrap(batch.first)
        _ = try await store.claimNextDelivery(ownerUserID: "a", agentID: worker, nowUnixMs: 103)
        _ = try await store.updateAgentTodoAcceptanceCheck(
            ownerUserID: "a", agentID: worker, todoID: todo.id, position: 1, status: .passed,
            evidence: "v1 已复核", blockedReason: "", requiresHuman: false, nowUnixMs: 104
        )
        _ = try await store.updateAgentTodo(
            ownerUserID: "a", agentID: worker, todoID: todo.id,
            update: .init(status: .completed, result: "v1"), nowUnixMs: 105
        )
        _ = try await store.completeHeartbeatDelivery(ownerUserID: "a", deliveryID: first.id, nowUnixMs: 106)
        _ = try await store.upsertTeamAsset(
            ownerUserID: "a", teamRoomID: room, assetID: asset.id, editorAgentID: manager,
            category: .decision, title: "字段", markdown: "v2 只留姓名", expectedRevision: 1, nowUnixMs: 107
        )
        let reopened = try await store.updateAgentTodo(
            ownerUserID: "a", agentID: worker, todoID: todo.id,
            update: .init(detail: "只留姓名", status: .pending), nowUnixMs: 108
        )
        XCTAssertEqual(reopened.executionContract.scope, "只留姓名")
        XCTAssertEqual(reopened.result, "")
        XCTAssertEqual(reopened.acceptanceChecks.map(\.status), [.pending])
        XCTAssertEqual(reopened.acceptanceChecks.map(\.evidence), [""])
        XCTAssertFalse(AgentExecutionAcceptanceGate.canComplete(reopened.acceptanceChecks.map(\.gateCheck)))
        XCTAssertEqual(try postgresInt(url, sql: """
            SELECT COUNT(*) FROM local_agent_todo_attempt_history
            WHERE todo_json LIKE '%v1 已复核%' AND snapshots_json LIKE '%v1 姓名和电话%'
            """), 1)
        let secondBatch = try await store.enqueuePendingAgentTodos(ownerUserID: "a", nowUnixMs: 109)
        let second = try XCTUnwrap(secondBatch.first)
        XCTAssertNotEqual(first.id, second.id)
        let snapshots = try await store.listTodoTeamAssetSnapshots(ownerUserID: "a", todoID: todo.id)
        XCTAssertEqual(snapshots.map(\.revision), [2])
        _ = try await store.claimNextDelivery(ownerUserID: "a", agentID: worker, nowUnixMs: 110)
        _ = try await store.updateAgentTodoAcceptanceCheck(
            ownerUserID: "a", agentID: worker, todoID: todo.id, position: 1, status: .passed,
            evidence: "已核实只剩姓名", blockedReason: "", requiresHuman: false, nowUnixMs: 111
        )
        let current = try await store.todoForDelivery(ownerUserID: "a", deliveryID: second.id)
        XCTAssertTrue(AgentExecutionAcceptanceGate.canComplete(try XCTUnwrap(current).acceptanceChecks.map(\.gateCheck)))
    }

    func testFailedRunResumesUntilRequirementsChange() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let (room, manager, worker) = try await deliveryTeam(store)
        let todo = try await store.createAgentTodo(
            ownerUserID: "a", agentID: worker, requestKey: "retry",
            draft: .init(title: "复核报表", teamRoomID: room, creatorAgentID: manager), nowUnixMs: 101
        )
        let firstBatch = try await store.enqueuePendingAgentTodos(ownerUserID: "a", nowUnixMs: 102)
        let first = try XCTUnwrap(firstBatch.first)
        _ = try await store.claimNextDelivery(ownerUserID: "a", agentID: worker, nowUnixMs: 103)
        _ = try await store.updateAgentTodoAcceptanceCheck(
            ownerUserID: "a", agentID: worker, todoID: todo.id, position: 1, status: .passed,
            evidence: "已核实", blockedReason: "", requiresHuman: false, nowUnixMs: 104
        )
        _ = try await store.failDelivery(ownerUserID: "a", deliveryID: first.id, error: "timeout", nowUnixMs: 105)
        let retry = try await store.updateAgentTodo(
            ownerUserID: "a", agentID: worker, todoID: todo.id, update: .init(status: .pending), nowUnixMs: 106
        )
        XCTAssertEqual(retry.acceptanceChecks.map(\.evidence), ["已核实"])
        let resumed = try await store.startNextReadyAgentTodo(ownerUserID: "a", agentID: worker, nowUnixMs: 107)
        XCTAssertEqual(resumed?.id, first.id)
        _ = try await store.claimNextDelivery(ownerUserID: "a", agentID: worker, nowUnixMs: 108)
        _ = try await store.failDelivery(ownerUserID: "a", deliveryID: first.id, error: "timeout", nowUnixMs: 109)
        let revised = try await store.updateAgentTodo(
            ownerUserID: "a", agentID: worker, todoID: todo.id,
            update: .init(detail: "改查二月报表", status: .pending), nowUnixMs: 110
        )
        XCTAssertEqual(revised.acceptanceChecks.map(\.status), [.pending])
        let restarted = try await store.startNextReadyAgentTodo(ownerUserID: "a", agentID: worker, nowUnixMs: 111)
        XCTAssertNotEqual(try XCTUnwrap(restarted).id, first.id)
    }

    func testManagerDependencyCycleRollsBackFieldsSourcesAndCancellation() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let (room, manager, worker) = try await deliveryTeam(store)
        let a = try await store.createAgentTodo(
            ownerUserID: "a", agentID: worker, requestKey: "first",
            draft: .init(title: "A", teamRoomID: room, creatorAgentID: manager), nowUnixMs: 101
        )
        let b = try await store.createAgentTodo(
            ownerUserID: "a", agentID: worker, requestKey: "second",
            draft: .init(title: "B", teamRoomID: room, dependencies: [
                .init(prerequisiteTodoID: a.id, prerequisiteAgentID: worker)
            ], creatorAgentID: manager), nowUnixMs: 102
        )
        let message = try await store.postMessage(
            ownerUserID: "a", roomID: room,
            draft: .init(senderKind: .human, senderID: "a", content: "修改要求", mentionedAgentIDs: [manager])
        ).message
        let sources = [LocalAgentTodoSourceDraft(roomID: room, messageID: message.id, relation: .updated)]
        let change = LocalAgentTodoUpdate(title: "改名", priority: 99, status: .cancelled)
        do {
            _ = try await store.applyManagerTodoUpdate(
                expected: a, manager: manager, runID: "test", update: change, sources: sources,
                dependencies: [.init(prerequisiteTodoID: b.id, prerequisiteAgentID: worker)], nowUnixMs: 103
            )
            XCTFail("Cycle was accepted")
        } catch AgentGroupChatError.invalidField("todoDependencyCycle") {}
        let original = try await store.agentTodo(ownerUserID: "a", agentID: worker, todoID: a.id)
        XCTAssertEqual(original, a)
        let links = try await store.listAgentTodoSources(ownerUserID: "a", agentID: worker, todoID: a.id)
        XCTAssertTrue(links.isEmpty)
        let deps = try await store.listTodoDependencies(ownerUserID: "a", todoIDs: [a.id, b.id])
        XCTAssertEqual(deps.map(\.todoID), [b.id])
        XCTAssertEqual(deps.map(\.prerequisiteTodoID), [a.id])
        let before = try await store.listAgentTodoProgress(ownerUserID: "a", agentID: worker, todoID: a.id, limit: 10)
        XCTAssertFalse(before.contains { $0.kind == .cancelled })
        let updated = try await store.applyManagerTodoUpdate(
            expected: a, manager: manager, runID: "test", update: change, sources: sources, dependencies: [], nowUnixMs: 104
        )
        XCTAssertEqual(updated.status, .cancelled)
        XCTAssertEqual(updated.title, "改名")
        XCTAssertEqual(updated.priority, 99)
        XCTAssertEqual(updated.executionContract.objective, "改名")
        XCTAssertEqual(updated.executionContract.expectedOutputs, ["改名"])
        let after = try await store.listAgentTodoSources(ownerUserID: "a", agentID: worker, todoID: a.id)
        XCTAssertEqual(after.map(\.messageID), [message.id])
        let events = try await store.listAgentTodoProgress(ownerUserID: "a", agentID: worker, todoID: a.id, limit: 10)
        XCTAssertEqual(events.filter { $0.kind == .cancelled }.count, 1)
    }
}
