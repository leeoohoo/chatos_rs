@testable import ChatOSConnector
import Foundation
import XCTest

extension LocalAgentDirectProjectCommunicationTests {
    func verifyPauseActivity(_ store: PostgresAgentGroupChatStore, _ tasks: NativeLocalAgentDirectProjectTasks,
                             _ host: DirectTaskHostStub, context: LocalAgentChatRunContext, taskID: String) async throws {
        let inspector = NativeLocalAgentMessageTaskGraphService(host: host)
        await inspector.configure(ownerUserID: context.ownerUserID)
        try await store.setDirectRoomPaused(ownerUserID: context.ownerUserID, roomID: context.roomID, paused: true)
        func row() async throws -> LocalAgentDirectTaskActivity {
            let rows = try await tasks.activity(ownerUserID: context.ownerUserID, agentID: context.agentID)
            return try XCTUnwrap(rows.first)
        }
        for run in ["model_running", "waiting_tool_result"] {
            for inFlight: Bool? in [true, nil] {
                await host.setActivity(run: run, held: true, inFlight: inFlight)
                let current = try await row()
                XCTAssertEqual(current.runStatus, "pausing")
                XCTAssertNil(current.activity?.detail)
                let live = try await inspector.fetchTaskProcess(taskID: taskID, runID: "task-run", lookup: nil)
                XCTAssertEqual(live.lastRun?.activity?.kind, run == "model_running" ? .runningModel : .waitingTool)
            }
        }
        // With a per-task claim check, another operation in the room can still be running.
        for inFlight: Bool? in [false, nil] {
            await host.setActivity(run: "waiting_tool_result", held: true, inFlight: inFlight,
                                   roomDraining: inFlight != nil)
            let paused = try await row()
            XCTAssertEqual(paused.runStatus, "paused")
            XCTAssertNil(paused.activity?.detail)
            let stopped = try await inspector.fetchTaskProcess(taskID: taskID, runID: "task-run", lookup: nil)
            XCTAssertEqual(stopped.lastRun?.status, "waiting_tool_result")
            XCTAssertEqual(stopped.lastRun?.activity?.kind, .paused)
        }
        // A single task may be released while the room remains held.
        await host.setActivity(run: "model_running", held: false, inFlight: true)
        let released = try await row()
        XCTAssertEqual(released.runStatus, "model_running")
        await host.finish()
        await host.setActivity(run: "succeeded", held: true, inFlight: false)
        let finished = try await row()
        XCTAssertEqual(finished.runStatus, "succeeded")
        XCTAssertTrue(finished.isTerminal)
    }

    func verifyActivityBatchSizes(_ store: PostgresAgentGroupChatStore, _ tasks: NativeLocalAgentDirectProjectTasks,
                                  _ host: DirectTaskHostStub, agent: String) async throws {
        _ = await host.takeActivitySizes()
        for count in [1, 10, 30, 31] {
            try await store.seedActivityRows(count, agent: agent, history: true)
            let rows = try await tasks.activity(ownerUserID: "alice", agentID: agent, includeHistory: false)
            XCTAssertTrue(rows.isEmpty)
            let sizes = await host.takeActivitySizes()
            XCTAssertEqual(sizes, [])
        }
        for count in [1, 64, 65] {
            try await store.seedActivityRows(count, agent: agent, history: false)
            let rows = try await tasks.activity(ownerUserID: "alice", agentID: agent, includeHistory: false)
            XCTAssertEqual(rows.count, count)
            let sizes = await host.takeActivitySizes()
            XCTAssertEqual(sizes, count <= 64 ? [count] : [64, 1])
            XCTAssertTrue(rows.allSatisfy { $0.taskStatus == "unavailable" })
        }
        try await store.seedActivityRows(0, agent: agent, history: true)
    }
}

private extension PostgresAgentGroupChatStore {
    func seedActivityRows(_ count: Int, agent: String, history: Bool) throws {
        try execute("DELETE FROM local_agent_direct_task_dispatches WHERE owner_user_id='alice' AND graph_id LIKE 'batch-%'", [])
        guard count > 0 else { return }
        let originals = try directTaskRequests(ownerUserID: "alice", agentID: agent, includeHistory: true)
        let original = try XCTUnwrap(originals.first?.0)
        // Each extra row points at a missing graph. Include a malformed legacy
        // request with a valid source so it also reaches the decoder.
        try execute("""
            INSERT INTO local_agent_direct_task_dispatches(owner_user_id,graph_id,request_json,published_status,finished)
            SELECT 'alice','batch-'||n,
              CASE WHEN n=0 THEN (request_json::jsonb - 'signature')::text
                   ELSE jsonb_set(request_json::jsonb,'{graphID}',to_jsonb('agent-direct-graph-test-'||n))::text END,
              'ready',?
            FROM local_agent_direct_task_dispatches CROSS JOIN generate_series(0,?) n
            WHERE owner_user_id='alice' AND graph_id=?
            """, [.integer(history ? 1 : 0), .integer(Int64(history ? count-1 : count)), .text(original.graphID)])
    }
}
