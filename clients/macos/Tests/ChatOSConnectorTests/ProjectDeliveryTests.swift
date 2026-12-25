@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class ProjectDeliveryTests: XCTestCase {
    func testDeliveryRowsPreserveOwnerProjectAndOneBasedEvidence() throws {
        let page = try JSONDecoder().decode(LocalAgentTaskGraphPage.self, from: Data("""
        {"graphs":[],"delivery_tasks":[{"graph_id":"g","task_id":"t","title":"提交结果","owner_user_id":"a",
         "input":{"project_id":"p","acceptance_criteria":["姓名","电话"],"followup_review_state":"held"},
         "status":"pending","version":3,"updated_at_unix_ms":2}]}
        """.utf8))
        let row = try XCTUnwrap(page.deliveryTasks?.first)
        let item = try XCTUnwrap(NativeLocalAgentMessageTaskGraphService.delivery(row, owner: "a", project: "p"))
        XCTAssertEqual(item.stage, .decision)
        var blocked = row
        blocked.displayStatus = "result_blocked"
        let projection = NativeLocalAgentMessageTaskGraphService.delivery(blocked, owner: "a", project: "p")
        XCTAssertEqual(projection?.execution, .blocked)
        XCTAssertNil(NativeLocalAgentMessageTaskGraphService.delivery(row, owner: "b", project: "p"))
        XCTAssertNil(NativeLocalAgentMessageTaskGraphService.delivery(row, owner: "a", project: "q"))
        let lines = item.criteria.enumerated().map { index, criterion in
            ProjectDelivery.evidenceLine(.init(criterionIndex: index, status: .passed, evidence: criterion))
        }
        XCTAssertEqual(lines, ["#1 · passed · 姓名", "#2 · passed · 电话"])
    }

    func testTemplateIsAtomicAndDoesNotGrantExtraPermissions() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("chat.db")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let room = try await store.createDeliveryTeam(
            ownerUserID: "a", projectID: "p", draft: .init(name: "team"), modelConfigID: "model"
        )
        XCTAssertEqual(room.projectManagerAgentID, room.defaultAgentID)
        let members = try await store.listMembers(ownerUserID: "a", roomID: room.id)
        XCTAssertEqual(members.count, 4)
        do {
            _ = try await store.createDeliveryTeam(
                ownerUserID: "a", projectID: "p", draft: .init(name: "again"), modelConfigID: "model"
            )
            XCTFail("Duplicate room")
        } catch { XCTAssertEqual(error as? AgentGroupChatError, .conflict) }
        let agents = try await store.listAgents(ownerUserID: "a")
        XCTAssertEqual(Set(agents.map(\.id)), Set(members.map(\.agentID)))
        XCTAssertTrue(agents.allSatisfy {
            !$0.draft.heartbeatEnabled && $0.draft.defaultSkillIDs.isEmpty && $0.draft.permissionIDs.isEmpty &&
            $0.draft.defaultPluginIDs.isEmpty && $0.draft.modelConfigID == "model"
        })
    }

    func testTemplateReplayPinArchiveAndReusePreserveIdentity() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("db")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        func create(_ key: String, reuse: Bool = false) async throws -> ProjectAgentRoom {
            try await store.createDeliveryTeam(ownerUserID: "a", projectID: "p", draft: .init(name: "Sales"),
                                               modelConfigID: "m", requestKey: key, reuseArchived: reuse)
        }
        let room = try await create("one")
        let replay = try await create("one")
        XCTAssertEqual(replay.id, room.id)
        let manager = try XCTUnwrap(room.projectManagerAgentID)
        let initial = try await store.agentDirectory(owner: "a")
        XCTAssertEqual(initial[manager]?.teams, ["Sales"])
        try await store.pinAgent(owner: "a", id: manager, pinned: true)
        _ = try await store.archiveRoom(ownerUserID: "a", roomID: room.id, nowUnixMs: 200)
        let archived = try await store.agentDirectory(owner: "a")
        XCTAssertEqual(archived.values.filter(\.collapsed).count, 3)
        XCTAssertEqual(archived[manager]?.pinned, true)
        let rebuilt = try await create("two", reuse: true)
        XCTAssertNotEqual(rebuilt.id, room.id)
        XCTAssertEqual(rebuilt.projectManagerAgentID, manager)
        let after = try await store.agentDirectory(owner: "a")
        XCTAssertEqual(Set(initial.keys), Set(after.keys))
        XCTAssertFalse(after.values.contains(where: \.collapsed))
        let foreign = try await store.agentDirectory(owner: "other")
        XCTAssertTrue(foreign.isEmpty)
    }

    func testRevisionReviewSurvivesReopenAndRejectsStaleApprovals() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("chat.db")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let room = try await store.createDeliveryTeam(
            ownerUserID: "a", projectID: "p", draft: .init(name: "team"), modelConfigID: "model"
        )
        let manager = try XCTUnwrap(room.projectManagerAgentID)
        let members = try await store.listMembers(ownerUserID: "a", roomID: room.id)
        let worker = try XCTUnwrap(members.first(where: { $0.agentID != manager })?.agentID)
        let asset = try await store.upsertTeamAsset(
            ownerUserID: "a", teamRoomID: room.id, assetID: nil, editorAgentID: manager, category: .decision,
            title: "导出字段", markdown: "姓名和电话", expectedRevision: nil, nowUnixMs: 100
        )
        let todo = try await store.createAgentTodo(
            ownerUserID: "a", agentID: worker, requestKey: "export",
            draft: .init(title: "导出", teamRoomID: room.id, creatorAgentID: manager), nowUnixMs: 101
        )
        _ = try await store.startNextReadyAgentTodo(ownerUserID: "a", agentID: worker, nowUnixMs: 102)
        func first(_ db: PostgresAgentGroupChatStore) async throws -> ProjectDelivery {
            let values = try await db.teamDeliveryPage(owner: "a", project: "p").items
            return try XCTUnwrap(values.first)
        }
        let running = try await first(store)
        XCTAssertEqual(running.stage, .working)
        XCTAssertFalse(running.canApprove)
        _ = try await store.updateAgentTodo(ownerUserID: "a", agentID: worker, todoID: todo.id,
                                             update: .init(status: .completed, result: "v1"), nowUnixMs: 104)
        let ready = try await first(store)
        XCTAssertEqual(ready.stage, .ready)
        XCTAssertEqual(ready.stage.rawValue, "已完成")
        _ = try await store.upsertTeamAsset(
            ownerUserID: "a", teamRoomID: room.id, assetID: asset.id, editorAgentID: manager, category: .decision,
            title: "导出字段", markdown: "只允许姓名", expectedRevision: 1, nowUnixMs: 105
        )
        do {
            try await store.reviewDelivery(ownerUserID: "a", projectID: "p", item: ready, approve: true, note: "old")
            XCTFail("Stale sheet")
        } catch { XCTAssertEqual(error as? AgentGroupChatError, .conflict) }
        let changed = try await first(store)
        XCTAssertEqual(changed.execution, .ready)
        XCTAssertEqual(changed.stage, .review)
        XCTAssertEqual(changed.changedAssets, ["导出字段 · v1 → v2"])
        try await store.reviewDelivery(ownerUserID: "a", projectID: "p", item: changed, approve: true, note: "checked CSV v2")
        let reopened = try PostgresAgentGroupChatStore(databaseURL: url)
        let approved = try await first(reopened)
        XCTAssertEqual(approved.execution, .ready)
        XCTAssertEqual(approved.stage, .delivered)
        try await reopened.reviewDelivery(ownerUserID: "a", projectID: "p", item: approved, approve: false, note: "禁用发布")
        let revised = try await first(store)
        XCTAssertEqual(revised.execution, .ready)
        XCTAssertEqual(revised.stage, .review)
        XCTAssertEqual(revised.reviews.map(\.note), ["checked CSV v2", "禁用发布"])
        do {
            try await store.reviewDelivery(ownerUserID: "a", projectID: "p", item: approved, approve: false, note: "dup")
            XCTFail("Stale review")
        } catch { XCTAssertEqual(error as? AgentGroupChatError, .conflict) }
        XCTAssertEqual(revised.requirementVersion, 2)
        let next = try await store.dispatchTeamRevision(owner: "a", project: "p", item: revised)
        let replay = try await reopened.dispatchTeamRevision(owner: "a", project: "p", item: revised)
        XCTAssertEqual(next, replay)
        let all = try await store.projectTeamDeliveries(owner: "a", project: "p")
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all.filter { $0.matches(nil) }.map(\.todoID), [next])
        XCTAssertEqual(all.filter { $0.matches(.history) }.map(\.todoID), [todo.id])
        XCTAssertFalse(all.contains { $0.matches(.review) })
        XCTAssertEqual(all.first { $0.todoID == todo.id }?.successorID, next)
        XCTAssertEqual(all.first { $0.todoID == next }?.agentID, worker)
        XCTAssertEqual(all.first { $0.todoID == next }?.requestID, revised.requestID)
        XCTAssertEqual(all.first { $0.todoID == next }?.parentID, revised.id)
        XCTAssertEqual(all.first { $0.todoID == next }?.parentRequirement, 2)
        let parent = try XCTUnwrap(all.first { $0.todoID == next })
        let service = NativeLocalAgentMessageTaskGraphService(host: DirectTaskHostStub(projectID: "p"))
        await service.configure(ownerUserID: "a")
        let recipients = try await store.deliveryRecipients(owner: "a", project: "p")
        let member = try XCTUnwrap(recipients.first { $0.id != worker })
        let key = UUID().uuidString
        func append(_ text: String, _ db: PostgresAgentGroupChatStore) async throws -> String {
            try await service.appendDeliveryWork(owner: "a", project: "p", source: parent, recipient: member,
                                                 text: text, operation: key, store: db)
        }
        let appended = try await append("只预览", store)
        let repeated = try await append("只预览", reopened)
        XCTAssertEqual(appended, repeated)
        do {
            _ = try await append("不同要求", store)
            XCTFail("Reused operation ID")
        } catch { XCTAssertEqual(error as? AgentGroupChatError, .conflict) }
        let linked = try await store.projectTeamDeliveries(owner: "a", project: "p")
        XCTAssertEqual(linked.count, 3)
        let child = try XCTUnwrap(linked.first { $0.todoID == appended })
        XCTAssertEqual(child.title, "只预览")
        XCTAssertEqual(child.parentID, parent.id)
        XCTAssertEqual(child.requestID, revised.requestID)
        XCTAssertEqual(child.agentID, member.id)
        let other = try await store.teamDeliveryPage(owner: "b", project: "p").items
        XCTAssertTrue(other.isEmpty)
        do {
            try await store.reviewDelivery(ownerUserID: "b", projectID: "p", item: revised, approve: true, note: "x")
            XCTFail("Wrong account")
        } catch { XCTAssertEqual(error as? AgentGroupChatError, .permissionDenied) }
    }
}

extension ProjectDeliveryTests {
    func testCompanionRetryRequiresSameMessageTurnContentAndMode() {
        var command = ConversationSendCommand(sessionID: "session", turnID: "turn", content: "不要发布")
        command.companionMessageID = UUID()
        let message = LocalAgentConversationMessageRecord(
            messageID: command.localMessageID, conversationID: "session", turnID: "turn", ordinal: 2,
            role: "user", content: .object(["text": .string(command.content)]), metadata: .object(["source": .string("native_guidance")]),
            createdAtUnixMs: 100
        )
        XCTAssertTrue(NativeLocalConnectorService.matchesCompanionRetry(message, command: command, guidance: true))
        XCTAssertFalse(NativeLocalConnectorService.matchesCompanionRetry(message, command: command, guidance: false))
        command.companionReviewTaskID = "other-target"
        XCTAssertFalse(NativeLocalConnectorService.matchesCompanionRetry(message, command: command, guidance: true))
        command.companionReviewTaskID = nil
        command.content = "另一条指令"
        XCTAssertFalse(NativeLocalConnectorService.matchesCompanionRetry(message, command: command, guidance: true))
        command.content = "不要发布"
        command.turnID = "new"
        XCTAssertFalse(NativeLocalConnectorService.matchesCompanionRetry(message, command: command, guidance: true))
    }

    func testMessageDeliveryRequiresBothProjectAndOwnerAndDoesNotAutoApprove() async throws {
        let task = LocalAgentTaskRecord(
            graphID: "g", ownerUserID: "a", sourceEntityType: "conversation_turn", sourceEntityID: "turn",
            taskID: "t", title: "提交结果", modelConfigRef: "m", modelConfigRevision: nil,
            input: .object(["project_id": .string("p"), "expected_outputs": .array([.string("readme.md")])]),
            status: "succeeded", displayStatus: nil, runEvidenceVersion: nil, activeRunID: nil, terminalRunID: nil,
            resultSummary: "完成", version: 3, createdAtUnixMs: 1, updatedAtUnixMs: 2
        )
        let project = NativeLocalAgentMessageTaskGraphService.delivery(task, owner: "a", project: "p")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("chat.db")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let item = try XCTUnwrap(project)
        // The legacy journal may already contain the change and a newer approval.
        try await store.execute("""
            INSERT INTO local_project_delivery_reviews VALUES
            ('a','p','task:t',1,'wechat:m1',0,'手机变更',10),
            ('a','p','task:t',2,'3|',1,'重新检查通过',11)
            """)
        let legacy = try await store.legacyTaskReviews(owner: "a", project: "p", tasks: [item])
        var merged = try XCTUnwrap(legacy.first)
        try merged.appendHostReviews([.init(id: 5, task_version: 3, created_at_unix_ms: 10,
            task_id: "t", note: "手机变更", approved: false, message_id: "m1")])
        XCTAssertEqual(merged.stage, .delivered)
        XCTAssertEqual(merged.reviewHead, 5)
        XCTAssertEqual(merged.reviews.count, 2)
        try merged.appendHostReviews([.init(id: 6, task_version: 3, created_at_unix_ms: 12,
            task_id: "t", note: "新要求", approved: false, message_id: "m2")])
        XCTAssertEqual(merged.stage, .review)
        XCTAssertEqual(merged.reviews.count, 3)
        do {
            try await store.reviewDelivery(ownerUserID: "a", projectID: "p", item: merged, approve: true, note: "old")
            XCTFail("Conversation decisions must be checked by the Host")
        } catch { XCTAssertEqual(error as? AgentGroupChatError, .conflict) }
        XCTAssertEqual(project?.stage, .ready)
        XCTAssertEqual(project?.outputs, ["readme.md"])
        XCTAssertNil(NativeLocalAgentMessageTaskGraphService.delivery(task, owner: "a", project: "other"))
        XCTAssertNil(NativeLocalAgentMessageTaskGraphService.delivery(task, owner: "other", project: "p"))
    }

    func testRecordingPendingTodoHoldsBothSchedulersAndPreservesContractOnDispatch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try PostgresAgentGroupChatStore(databaseURL: root.appendingPathComponent("chat.pgstore"))
        let room = try await store.createDeliveryTeam(ownerUserID: "a", projectID: "p", draft: .init(name: "team"),
                                                      modelConfigID: "m")
        let manager = try XCTUnwrap(room.projectManagerAgentID)
        let recipients = try await store.deliveryRecipients(owner: "a", project: "p")
        let agent = try XCTUnwrap(recipients.first?.id)
        let todo = try await store.createAgentTodo(ownerUserID: "a", agentID: agent, requestKey: "first",
            draft: .init(title: "Export", detail: "CSV", teamRoomID: room.id, creatorAgentID: manager), nowUnixMs: 10)
        let list = try await store.projectTeamDeliveries(owner: "a", project: "p")
        let item = try XCTUnwrap(list.first)
        let held = try await store.reviewDelivery(ownerUserID: "a", projectID: "p", item: item, approve: false,
                                                 note: "Only names", operationID: "change")
        let replay = try await store.reviewDelivery(ownerUserID: "a", projectID: "p", item: item, approve: false,
                                                   note: "Only names", operationID: "change")
        XCTAssertEqual(held, replay)
        XCTAssertTrue(held.canDispatch)
        let batch = try await store.enqueuePendingAgentTodos(ownerUserID: "a", nowUnixMs: 20)
        let individual = try await store.startNextReadyAgentTodo(ownerUserID: "a", agentID: agent, nowUnixMs: 21)
        XCTAssertTrue(batch.isEmpty)
        XCTAssertNil(individual)
        let id = try await store.dispatchTeamRevision(owner: "a", project: "p", item: held)
        XCTAssertEqual(id, todo.id)
        let latest = try await store.agentTodo(ownerUserID: "a", agentID: agent, todoID: id)
        XCTAssertEqual(latest?.status, .pending)
        XCTAssertTrue(latest?.executionContract.scope.contains("Only names") == true)
        let started = try await store.startNextReadyAgentTodo(ownerUserID: "a", agentID: agent,
                                                             nowUnixMs: try XCTUnwrap(latest?.updatedAtUnixMs) + 1)
        XCTAssertEqual(started?.todoID, id)
    }

    func testTeamDeliveryPaginationWithTiesAndSingleItemReview() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("c.db")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let room = try await store.createDeliveryTeam(
            ownerUserID: "a", projectID: "p", draft: .init(name: "team"), modelConfigID: "model"
        )
        let manager = try XCTUnwrap(room.projectManagerAgentID)
        let members = try await store.listMembers(ownerUserID: "a", roomID: room.id)
        let worker = try XCTUnwrap(members.first(where: { $0.agentID != manager })?.agentID)
        for index in 0..<101 {
            _ = try await store.createAgentTodo(
                ownerUserID: "a", agentID: worker, requestKey: "req-\(index)",
                draft: .init(title: "todo-\(index)", teamRoomID: room.id, creatorAgentID: manager), nowUnixMs: 101
            )
        }
        let first = try await store.teamDeliveryPage(owner: "a", project: "p")
        let second = try await store.teamDeliveryPage(owner: "a", project: "p", before: first.next)
        let third = try await store.teamDeliveryPage(owner: "a", project: "p", before: second.next)
        XCTAssertEqual([first.items.count, second.items.count, third.items.count], [40, 40, 21])
        XCTAssertNil(third.next)
        XCTAssertEqual(Set((first.items + second.items + third.items).map(\.id)).count, 101)
        let target = try XCTUnwrap(third.items.last)
        try await store.reviewDelivery(ownerUserID: "a", projectID: "p", item: target, approve: false, note: "new")
        let updated = try await store.teamDelivery(owner: "a", project: "p", item: target)
        XCTAssertEqual(updated.reviews.map(\.note), ["new"])
        let complete = try await store.projectTeamDeliveries(owner: "a", project: "p")
        XCTAssertEqual(complete.count, 101)
        XCTAssertEqual(complete.filter { $0.matches(.review) }.map(\.id), [target.id])
        let host = ProjectIndexFixture()
        let service = NativeLocalAgentMessageTaskGraphService(host: host)
        await service.configure(ownerUserID: "a")
        let tasks = try await service.projectDeliveries(owner: "a", project: "p", store: store)
        XCTAssertEqual(tasks.count, 21)
        XCTAssertEqual(Set((tasks + complete).filter { $0.matches(.review) }.map(\.id)), ["task:t01", target.id])
        await host.changeDuringReview()
        do {
            _ = try await service.projectDeliveries(owner: "a", project: "p", store: store)
            XCTFail("Mixed snapshot")
        } catch { XCTAssertEqual(error as? AgentGroupChatError, .conflict) }
    }
}

private actor ProjectIndexFixture: LocalAgentHostClientServicing {
    private var stale = false
    func changeDuringReview() { stale = true }
    func start(ownerUserID: String) async throws {}
    func stop() async {}

    func request(command: Data) async throws -> Data {
        let query = try XCTUnwrap(JSONSerialization.jsonObject(with: command) as? [String: Any])
        XCTAssertEqual(query["owner_user_id"] as? String, "a")
        XCTAssertEqual(query["project_id"] as? String, "p")
        if query["type"] as? String == "list_task_reviews" {
            return Data("""
                {"type":"task_reviews","page":{"reviews":[{"task_id":"t01","id":7,"task_version":1,
                 "created_at_unix_ms":500,"approved":false,"note":"Only names"}]}}
                """.utf8)
        }
        XCTAssertEqual(query["type"] as? String, "list_project_deliveries")
        let after = query["after_task_id"] as? String
        if after != nil { XCTAssertEqual(query["snapshot"] as? Int, 12) }
        let range = after == nil ? 1..<21 : (after == "t20" ? 21..<22 : 22..<22)
        let rows: [[String: Any]] = range.map { n in
            ["graph_id": "g\(n)", "owner_user_id": "a", "task_id": String(format: "t%02d", n),
             "title": "Export", "input": ["project_id": "p", "source_conversation_id": "c"],
             "version": 1, "status": "succeeded", "updated_at_unix_ms": n]
        }
        var page: [String: Any] = ["items": rows, "snapshot": stale && rows.isEmpty ? 13 : 12]
        if after == nil { page["next_after_task_id"] = "t20" }
        return try JSONSerialization.data(withJSONObject: ["type": "project_deliveries", "page": page])
    }
}
