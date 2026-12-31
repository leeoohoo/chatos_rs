import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentDirectProjectCommunicationTests {
    func exerciseRecovery(
        host: DirectTaskHostStub, service: NativeLocalAgentDirectProjectTasks, store: PostgresAgentGroupChatStore,
        context: LocalAgentChatRunContext, registry: AgentToolProviderRegistry, graphID: String
    ) async throws {
        let owner = context.ownerUserID
        func read() async throws -> [String: LocalAgentJSONValue] {
            let result = try await registry.execute(.init(
                id: "read-status", name: LocalAgentTaskTools.getTaskName,
                arguments: #"{"task_ref":"\#(graphID)"}"#
            ))
            XCTAssertFalse(result.isError, result.content)
            return try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: Data(result.content.utf8))
        }
        await host.block("user_action_required", version: 3)
        try await service.drain(ownerUserID: owner)
        let first = await host.retries
        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(first.first?.contains("inspect output files") == true)
        let retry = try await read()
        XCTAssertEqual(retry["version"], .number(4))
        XCTAssertEqual(retry["status"], .string("ready"))
        XCTAssertEqual(retry["result_delivery"], .string("automatic_wake"))
        XCTAssertEqual(retry["remote_bound"], .bool(false))
        XCTAssertEqual(retry["capabilities"], .array([.string("project_read"), .string("terminal")]))
        let started = try await store.listMessages(ownerUserID: owner, roomID: context.roomID).compactMap(DirectTaskNotice.init)
        XCTAssertEqual(started.last?.stateHint, .retrying)
        XCTAssertFalse(started.contains { $0.kind == .blocked })
        await host.block("replan_required", nextMethod: "check the local endpoint", version: 5)
        try await service.drain(ownerUserID: owner)
        let second = await host.retries
        XCTAssertEqual(second.count, 2)
        XCTAssertTrue(second.last?.contains("check the local endpoint") == true)
        let replanned = try await read()
        XCTAssertEqual(replanned["status"], .string("ready"))
        XCTAssertEqual(replanned["version"], .number(6))
        await host.block("retry_with_changed_method", nextMethod: "INSPECT  output files", version: 7)
        for _ in 0..<2 { try await service.drain(ownerUserID: owner, reconcileFinished: true) }
        let attempts = await host.retries
        XCTAssertEqual(attempts, second)
        let ended = try await store.listMessages(ownerUserID: owner, roomID: context.roomID).compactMap(DirectTaskNotice.init)
        XCTAssertEqual(ended.filter { $0.kind == .blocked }.map(\.text), ["Saved changes. CLI unavailable, validation pending."])
        let checked = try await read()
        XCTAssertEqual(checked["version"], .number(7))
        XCTAssertEqual(checked["retryable"], .bool(false))
        XCTAssertNil(checked["result_delivery"])
        await host.block("user_action_required", question: "Which account?", version: 8)
        try await service.drain(ownerUserID: owner, reconcileFinished: true)
        let question = try await store.listMessages(ownerUserID: owner, roomID: context.roomID).compactMap(DirectTaskNotice.init)
        XCTAssertEqual(question.last?.stateHint, .userInput)
        XCTAssertTrue(question.last?.text.contains("Which account?") == true)
        // The earlier block is superseded. The only queued result is v8,
        // and reading it must not consume the later user response.
        let projects = try XCTUnwrap(context.selectedProjects)
        var current = try await claimResult(context, store: store)
        let result = try await store.directTaskResult(current)
        XCTAssertEqual(result?.detail, "Which account?")
        let archived = try await store.directTaskArchive(ownerUserID: owner, agentID: context.agentID)
        let blocked = try XCTUnwrap(archived.first { $0.id == graphID })
        XCTAssertTrue(blocked.isTerminal)
        XCTAssertFalse(blocked.canCancel)
        let refreshed = try await service.refreshBlockedActivities(archived, owner: owner, agent: context.agentID)
        let active = try XCTUnwrap(refreshed.first { $0.id == graphID })
        XCTAssertTrue(active.canCancel)
        XCTAssertEqual(active.version, 8)
        let pending = try await store.hasPendingDeliveries(ownerUserID: owner)
        XCTAssertFalse(pending)
        func nextMessage(_ selected: [ProjectAgentMessageProject]) async throws -> LocalAgentChatRunContext {
            _ = try await store.completeManagerCycleDelivery(
                ownerUserID: owner, deliveryID: current.deliveryID, agentID: current.agentID,
                readThroughMessageIDsByRoom: [current.roomID: current.triggerMessageID], nowUnixMs: 200
            )
            let next = try await store.postMessage(ownerUserID: owner, roomID: current.roomID, draft: .init(
                senderKind: .human, senderID: owner, content: "Use the test account and continue", selectedProjects: selected
            ))
            let delivery = try await store.claimNextDelivery(ownerUserID: owner, agentID: current.agentID, nowUnixMs: 300)
            let id = UUID()
            let fresh = try LocalAgentChatRunContext(
                ownerUserID: owner, projectID: current.projectID, roomID: current.roomID, agentID: current.agentID,
                deliveryID: XCTUnwrap(delivery).id, triggerMessageID: next.message.id, rootMessageID: next.message.id,
                runID: id.uuidString.lowercased(), hopCount: 0, selectedProjects: selected
            )
            var checkpoint = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: fresh), messages: [])
            checkpoint.id = id
            checkpoint.toolVisibility = AgentToolVisibility(names: LocalAgentCommunicationToolDisclosure.coreNames)
            try await store.saveRun(.init(id: id, context: fresh, modelConfigID: "model", policy: .init(),
                                          checkpoint: checkpoint, createdAtUnixMs: 300, updatedAtUnixMs: 300))
            return fresh
        }
        func resume(_ version: Int) async throws -> AgentToolOutcome {
            try await service.manage(context: current, call: .init(
                id: "retry", name: LocalAgentTaskTools.retryTaskName,
                arguments: #"{"task_ref":"\#(graphID)","version":\#(version),"instruction":"use test account"}"#
            ))
        }
        current = try await nextMessage([projects[0]])
        let outside = try await resume(8)
        XCTAssertTrue(outside.isError)
        let other = try await service.manage(context: current, call: .init(
            id: "outside", name: LocalAgentTaskTools.getTaskName, arguments: #"{"task_ref":"\#(graphID)"}"#
        ))
        XCTAssertFalse(other.isError, other.content)
        let metadata = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: Data(other.content.utf8))
        XCTAssertEqual(metadata["control_only"], .bool(true))
        XCTAssertEqual(metadata["cancellable"], .bool(true))
        XCTAssertEqual(metadata["retryable"], .bool(false))
        XCTAssertEqual(metadata["version"], .number(8))
        for key in ["progress", "result", "objective_preview", "project_slot", "remote_target", "evidence", "user_question"] {
            XCTAssertNil(metadata[key], key)
        }
        current = try await nextMessage([projects[1]])
        let stale = try await resume(7)
        XCTAssertTrue(stale.isError)
        let resumed = try await resume(8)
        XCTAssertFalse(resumed.isError, resumed.content)
        let retryFacts = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: Data(resumed.content.utf8))
        XCTAssertEqual(retryFacts["result_delivery"], .string("automatic_wake"))
        XCTAssertEqual(retryFacts["same_request"], .bool(false))
        let repeated = try await resume(8)
        XCTAssertTrue(repeated.isError)
        await host.block("unknown_side_effects_needs_review", version: 10)
        let unsafe = try await resume(10)
        XCTAssertTrue(unsafe.isError)
        await host.block("replan_required", review: true, version: 11)
        let review = try await resume(11)
        XCTAssertTrue(review.isError)
        await host.forgetGraph()
        func lookup() async throws -> AgentToolOutcome {
            try await service.manage(context: current, call: .init(
                id: "archived", name: LocalAgentTaskTools.getTaskName,
                arguments: #"{"task_ref":"\#(graphID)"}"#
            ))
        }
        let staleArchive = try await lookup()
        XCTAssertTrue(staleArchive.isError, "A retry superseded the old report")
        let saved = try await store.directTaskRequest(ownerUserID: owner, graphID: graphID)
        _ = try await store.publishDirectTaskResult(
            XCTUnwrap(saved), status: "succeeded", version: 12, content: "**Recovered · 已完成**\n\nFinal report"
        )
        let report = try await lookup()
        XCTAssertFalse(report.isError, report.content)
        let archive = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: Data(report.content.utf8))
        XCTAssertEqual(archive["archived"], .bool(true))
        XCTAssertEqual(archive["result"], .string("Final report"))
        XCTAssertEqual(archive["retryable"], .bool(false))
        let cannotRecreate = try await resume(12)
        XCTAssertTrue(cannotRecreate.isError)
        let total = await host.retries
        XCTAssertEqual(total, second + ["use test account"])
        let graphs = await host.creates
        XCTAssertEqual(graphs, 1)
    }

    func claimResult(
        _ context: LocalAgentChatRunContext, store: PostgresAgentGroupChatStore
    ) async throws -> LocalAgentChatRunContext {
        _ = try await store.completeManagerCycleDelivery(
            ownerUserID: context.ownerUserID, deliveryID: context.deliveryID, agentID: context.agentID,
            readThroughMessageIDsByRoom: [context.roomID: context.triggerMessageID], nowUnixMs: 150
        )
        let claimed = try await store.claimNextDelivery(
            ownerUserID: context.ownerUserID, agentID: context.agentID, nowUnixMs: 160
        )
        let delivery = try XCTUnwrap(claimed)
        XCTAssertEqual(delivery.triggerKind, .directTaskResult)
        XCTAssertEqual(delivery.messageID, context.triggerMessageID)
        let id = UUID()
        let fresh = try LocalAgentChatRunContext(
            ownerUserID: context.ownerUserID, projectID: context.projectID, roomID: context.roomID, agentID: context.agentID,
            deliveryID: delivery.id, triggerMessageID: delivery.messageID, rootMessageID: delivery.rootMessageID,
            runID: id.uuidString.lowercased(), hopCount: delivery.hopCount, selectedProjects: context.selectedProjects
        )
        var checkpoint = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: fresh), messages: [])
        checkpoint.id = id
        checkpoint.toolVisibility = AgentToolVisibility(names: LocalAgentCommunicationToolDisclosure.coreNames)
        try await store.saveRun(.init(id: id, context: fresh, modelConfigID: "model", policy: .init(),
                                      checkpoint: checkpoint, createdAtUnixMs: 160, updatedAtUnixMs: 160))
        return fresh
    }
}
