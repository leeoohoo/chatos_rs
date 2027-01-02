import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentDirectTaskTests {
    func verifyControl(
        _ source: LocalAgentChatRunContext, store: PostgresAgentGroupChatStore,
        tasks: NativeLocalAgentDirectProjectTasks, client: NativeLocalAgentTaskClient,
        connector: NativeLocalConnectorService,
        replace: [String], stop: String, keep: String
    ) async throws -> LocalAgentChatRunContext {
        let owner = source.ownerUserID, room = source.roomID, agent = source.agentID
        func reply(_ turn: LocalAgentChatRunContext, _ key: String, _ text: String) async throws -> ProjectAgentMessage {
            let identity = LocalAgentChatToolProvider.sendIdentity(
                context: turn, call: .init(id: key, name: "chat_send_message", arguments: text)
            )
            return try await store.postMessage(ownerUserID: owner, roomID: room, draft: .init(
                senderKind: .agent, senderID: agent, content: text, replyToMessageID: turn.triggerMessageID,
                sourceRunID: turn.runID, causationID: turn.deliveryID, rootMessageID: turn.rootMessageID,
                selectedProjects: [], sendIdentity: identity
            )).message
        }
        let first = try await reply(source, "call-1", "正在核实")
        let duplicate = try await reply(source, "call-2", "正在核实")
        XCTAssertEqual(first.id, duplicate.id)
        let distinct = try await reply(source, "call-3", "另一条进度")
        XCTAssertNotEqual(first.id, distinct.id)
        do {
            _ = try await reply(source, "call-2", "不同内容")
            XCTFail("A deduplicated call ID must still enforce its signature")
        } catch AgentGroupChatError.conflict {}
        _ = try await store.completeDelivery(ownerUserID: owner, deliveryID: source.deliveryID,
                                             responseMessageID: first.id, nowUnixMs: 200)
        func newTurn(_ content: String, at time: Int64) async throws -> LocalAgentChatRunContext {
            let item = try await store.postMessage(ownerUserID: owner, roomID: room, draft: .init(
                senderKind: .human, senderID: owner, content: content, selectedProjects: []
            ))
            let claimed = try await store.claimNextDelivery(ownerUserID: owner, agentID: agent, nowUnixMs: time)
            let delivery = try XCTUnwrap(claimed)
            XCTAssertEqual(delivery.messageID, item.message.id)
            let id = UUID()
            let context = try LocalAgentChatRunContext(
                ownerUserID: owner, projectID: source.projectID, roomID: room, agentID: agent,
                deliveryID: delivery.id, triggerMessageID: item.message.id, rootMessageID: item.message.id,
                runID: id.uuidString.lowercased(), hopCount: 0, selectedProjects: []
            )
            var checkpoint = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: context), messages: [])
            checkpoint.id = id
            checkpoint.toolVisibility = AgentToolVisibility(names: LocalAgentCommunicationToolDisclosure.coreNames)
            try await store.saveRun(.init(id: id, context: context, modelConfigID: "model", policy: .init(),
                                          checkpoint: checkpoint, createdAtUnixMs: time, updatedAtUnixMs: time))
            return context
        }
        let context = try await newTurn("取消旧检查，改为只保留 18362，读文档的任务继续。", at: 300)
        let nextReply = try await reply(context, "call-1", "正在核实")
        XCTAssertNotEqual(first.id, nextReply.id)
        let tools = LocalAgentTaskTools(context: context, connector: connector,
                                                 productSkills: ProductToolSkillSession(), taskService: tasks)
        func current(_ ref: String) async throws -> LocalAgentTaskRecord {
            try await client.graph(ownerUserID: owner, graphID: ref).tasks[0]
        }
        func cancel(_ ref: String, version: UInt64) async throws -> AgentToolOutcome {
            try await tools.execute(.init(id: UUID().uuidString, name: "agent_project_cancel_task",
                arguments: #"{"task_ref":"\#(ref)","version":\#(version)}"#))
        }
        let lookup = try await tools.execute(.init(id: "query", name: "agent_project_get_task",
                                                  arguments: #"{"task_ref":"\#(stop)"}"#))
        XCTAssertTrue(lookup.content.contains(#""cancellable":true"#), lookup.content)
        let old = try await current(stop)
        let stale = try await cancel(stop, version: old.version + 1)
        XCTAssertTrue(stale.isError)
        let unchanged = try await current(stop)
        XCTAssertEqual(unchanged, old)
        let stopped = try await cancel(stop, version: old.version)
        XCTAssertFalse(stopped.isError, stopped.content)
        XCTAssertTrue(stopped.content.contains(#""cancellation_verified":true"#))
        let repeated = try await cancel(stop, version: old.version)
        XCTAssertFalse(repeated.isError, repeated.content)
        let start = LocalAgentTaskTools.startTaskName
        let missing = try await tools.execute(.init(id: "missing", name: start,
            arguments: #"{"title":"18362","objective":"Keep 18362"}"#))
        XCTAssertTrue(missing.isError, missing.content)
        XCTAssertTrue(missing.content.contains(keep), missing.content)
        var pairs: [[String: Any]] = []
        for ref in replace {
            let task = try await current(ref)
            pairs.append(["task_ref": ref, "version": task.version])
        }
        let args: [String: Any] = ["title": "18362", "objective": "Keep 18362", "replaces": pairs, "keep_task_refs": [keep]]
        let call = AgentToolCall(id: "change", name: start,
            arguments: String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self))
        let changed = try await tools.execute(call)
        XCTAssertFalse(changed.isError, changed.content)
        XCTAssertTrue(changed.content.contains("verified_cancellations"), changed.content)
        let newID = try directTaskReference(changed.content)
        let new = try await current(newID)
        for ref in replace {
            let cancelled = try await current(ref)
            XCTAssertEqual(cancelled.status, "cancelled")
            XCTAssertEqual(cancelled.replacementTaskIDs, [new.taskID])
        }
        let own = try await cancel(newID, version: new.version)
        XCTAssertTrue(own.isError)
        let retained = try await current(keep)
        XCTAssertEqual(retained.status, "ready")
        try await tasks.setPaused(true, ownerUserID: owner, roomID: room)
        let activities = try await tasks.activity(ownerUserID: owner, agentID: agent, includeHistory: false)
        let selected = try XCTUnwrap(activities.first { $0.id == keep })
        XCTAssertEqual(selected.version, retained.version)
        do {
            try await tasks.cancelActivity(ownerUserID: owner, agentID: "other", activity: selected)
            XCTFail("A different agent cannot cancel this task")
        } catch AgentGroupChatError.permissionDenied {}
        var outdated = selected
        outdated.version = retained.version + 1
        do {
            try await tasks.cancelActivity(ownerUserID: owner, agentID: agent, activity: outdated)
            XCTFail("Stale cards cannot cancel tasks")
        } catch AgentGroupChatError.conflict {}
        try await tasks.cancelActivity(ownerUserID: owner, agentID: agent, activity: selected)
        let paused = try await tasks.executionState(ownerUserID: owner, roomID: room)
        XCTAssertEqual(paused, .paused)
        let live = try await current(newID)
        XCTAssertEqual(live.status, "ready")
        for _ in 0..<2 { try await tasks.drain(ownerUserID: owner, reconcileFinished: true) }
        let history = try await store.listMessages(ownerUserID: owner, roomID: room)
        XCTAssertEqual(history.filter { $0.content == "正在核实" }.count, 2)
        XCTAssertEqual(history.filter { $0.senderKind == .agent && $0.content.contains("已取消") }.count, 4)
        _ = try await store.completeDelivery(ownerUserID: owner, deliveryID: context.deliveryID,
                                             responseMessageID: nextReply.id, nowUnixMs: 400)
        try await tasks.setPaused(false, ownerUserID: owner, roomID: room)
        return try await newTurn("能上线就上线，有问题你自己修", at: 500)
    }
}
