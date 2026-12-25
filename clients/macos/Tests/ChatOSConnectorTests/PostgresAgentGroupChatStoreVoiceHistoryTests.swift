@testable import ChatOSConnector
import ChatOSCore
import ChatOSAgentRuntime
import Foundation
import XCTest

extension PostgresAgentGroupChatStoreTests {
    func testVoiceSummariesAreAcknowledgedOnceAcrossReopens() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let agent = try await makeAgent(store, name: "Tutor")
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        for cause in [nil, "voice-summary-\(UUID())"] {
            _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .agent, senderID: agent.id, content: cause == nil ? "旧私聊" : "练习过点餐",
                causationID: cause, selectedProjects: []
            ))
        }
        try executePostgres(url, sql: """
            DELETE FROM local_agent_direct_memory_queue
            WHERE message_id IN (SELECT id FROM project_agent_messages WHERE causation_id IS NULL)
            """)
        let updated = try PostgresAgentGroupChatStore(databaseURL: url)
        let rows = try await updated.pendingDirectMemory(
            owner: "alice", room: room.id, agent: agent.id, projects: [], before: nil
        )
        XCTAssertEqual(rows.flatMap(\.entries).map(\.message.content), ["[voice_call]", "[voice_summary] 练习过点餐"])
        try await updated.acknowledgeDirectMemory(owner: "alice", sequences: rows.map(\.sequence))
        let reopened = try PostgresAgentGroupChatStore(databaseURL: url)
        let pending = try await reopened.testDirectMemory(owner: "alice", room: room.id, agent: agent.id, projects: [])
        XCTAssertTrue(pending.isEmpty)
    }

    func testCompletedDirectTurnExportDoesNotPullInLaterUserRequests() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let agent = try await makeAgent(store, name: "Tutor")
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let first = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "第一条", selectedProjects: []
        )).message
        let next = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "第二条", selectedProjects: []
        )).message
        _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .agent, senderID: agent.id, content: "第一条回复", rootMessageID: first.id, selectedProjects: []
        ))
        let previous = try await store.pendingDirectMemory(
            owner: "alice", room: room.id, agent: agent.id, projects: [], before: next.id
        )
        XCTAssertEqual(previous.flatMap(\.entries).map(\.message.content), ["第一条"])
        let finished = try await store.pendingDirectMemory(
            owner: "alice", room: room.id, agent: agent.id, projects: [], before: nil, rootMessageID: first.id
        )
        XCTAssertEqual(finished.flatMap(\.entries).map(\.message.content), ["第一条", "第一条回复"])
    }

    func testDirectHistoryReplayPagesInOriginalScopeAndExcludesCredentialsAndReceipts() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let agent = try await makeAgent(store, name: "Tutor")
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let project = ProjectAgentMessageProject(id: "p", name: "Alpha")
        for index in 1...17 {
            _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .human, senderID: "alice", content: "消息 \(index)", selectedProjects: [project]))
        }
        for (cause, body) in [("agent-direct-graph-x", "不要导入"), ("reply", "已完成核对。\n\npassword: hidden\nmore")] {
            _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .agent, senderID: agent.id, content: body, causationID: cause, selectedProjects: [project]))
        }
        _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "另一个范围", selectedProjects: []))
        try executePostgres(url, sql: "DELETE FROM local_agent_direct_memory_queue")
        let first = try await store.pendingDirectMemory(owner: "alice", room: room.id, agent: agent.id,
            projects: [project], before: nil, replayAfter: 0)
        XCTAssertEqual(first.count, 16)
        let second = try await store.pendingDirectMemory(owner: "alice", room: room.id, agent: agent.id,
            projects: [project], before: nil, replayAfter: try XCTUnwrap(first.last?.sequence))
        XCTAssertEqual(second.flatMap(\.entries).map(\.message.content), ["消息 17", "已完成核对。"])
        XCTAssertNil(DirectChatMemory.safeText("password: hidden\n\nsecret"))
    }

    func testMemoryProjectSelectionIsStableAndDistinctFromPlainAndSingleProjectChats() {
        XCTAssertNil(DirectMemoryPartition.projectID([]))
        XCTAssertEqual(DirectMemoryPartition.projectID(["a"]), "a")
        let key = DirectMemoryPartition.projectID(["a", "bc"])
        XCTAssertNotNil(key)
        XCTAssertEqual(key, DirectMemoryPartition.projectID(["bc", "a"]))
        XCTAssertNotEqual(key, DirectMemoryPartition.projectID(["ab", "c"]))
        XCTAssertNotEqual(key, DirectMemoryPartition.projectID(["a"]))
    }

    func testVoiceHistoryRequiresSameOwnerAgentAndExactProjectSet() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let agent = try await makeAgent(store, name: "Tutor")
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let a = ProjectAgentMessageProject(id: "a", name: "Same")
        let b = ProjectAgentMessageProject(id: "b", name: "Same")
        let selections: [[ProjectAgentMessageProject]?] = [[a, b], [a], [b], [], nil]
        for (index, selection) in selections.enumerated() {
            _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .agent, senderID: agent.id, content: "lesson-\(index)",
                causationID: "voice-summary-\(UUID())", selectedProjects: selection
            ))
        }
        for (index, projects) in [[b, a], [a], [b], []].enumerated() {
            let start = try await store.testDirectMemory(owner: "alice", room: room.id, agent: agent.id, projects: projects)
            XCTAssertEqual(start.map(\.text), ["lesson-\(index)"])
        }
        let other = try await makeAgent(store, name: "Other tutor")
        for (owner, id) in [("bob", agent.id), ("alice", other.id)] {
            do {
                _ = try await store.testDirectMemory(owner: owner, room: room.id, agent: id, projects: [a, b])
                XCTFail("Mismatched owner or agent must not access the conversation")
            } catch AgentGroupChatError.permissionDenied {}
        }
        let otherRoom = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: other.id)
        let start = try await store.testDirectMemory(owner: "alice", room: otherRoom.id, agent: other.id, projects: [a, b])
        XCTAssertTrue(start.isEmpty)
    }

    func testVoiceHistorySkipsHiddenSensitiveAndUnscopedMessages() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let agent = try await makeAgent(store, name: "Tutor")
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let drafts: [ProjectAgentMessageDraft] = [
            .init(senderKind: .human, senderID: "alice", content: "语音通话摘要", selectedProjects: []),
            .init(senderKind: .agent, senderID: agent.id, content: "练习点餐", selectedProjects: []),
            .init(senderKind: .agent, senderID: agent.id, content: "旧的未标记消息"),
            .init(senderKind: .agent, senderID: agent.id, content: "后台回复", selectedProjects: []),
            .init(senderKind: .system, senderID: "system", content: "通知", selectedProjects: []),
            .init(senderKind: .agent, senderID: agent.id, content: "进度", causationID: "agent-direct-graph-x", selectedProjects: []),
            .init(senderKind: .human, senderID: "alice", content: "我的密码", selectedProjects: []),
            .init(senderKind: .agent, senderID: agent.id, content: "API Key", causationID: "voice-summary-x", selectedProjects: []),
            .init(senderKind: .agent, senderID: agent.id, content: "无效范围", selectedProjects: [])
        ]
        for draft in drafts {
            _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: draft)
        }
        try await store.execute("UPDATE project_agent_messages SET voice_call_id = 'call' WHERE content = '后台回复'")
        try await store.execute("UPDATE project_agent_messages SET project_selection_json = '{' WHERE content = '无效范围'")
        let start = try await store.testDirectMemory(owner: "alice", room: room.id, agent: agent.id, projects: [])
        XCTAssertEqual(start.count, 2)
        XCTAssertEqual(start.first { $0.kind == .user }?.text, "语音通话摘要")
        XCTAssertEqual(start.first { $0.kind == .agent }?.text, "练习点餐")
    }

    func testVoiceHistoryReservesRecentSummariesEvenAfterManyTexts() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let agent = try await makeAgent(store, name: "Tutor")
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let other = ProjectAgentMessageProject(id: "other", name: "Other")
        for index in 0..<26 {
            let isSummary = index % 13 < 5
            let post = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .agent, senderID: agent.id, content: "\(index) " + String(repeating: "文", count: 900) + "结尾",
                causationID: isSummary ? "voice-summary-\(UUID())" : nil, selectedProjects: index < 13 ? [] : [other]
            ))
            try await store.execute("UPDATE project_agent_messages SET created_at_unix_ms = ? WHERE id = ?",
                                    [.integer(Int64(index) * 1_000), .text(post.message.id)])
        }
        let start = try await store.testDirectMemory(owner: "alice", room: room.id, agent: agent.id, projects: [])
        XCTAssertEqual(start.map { String($0.text.prefix { $0 != " " }) }, ["1", "2", "3", "4", "7", "8", "9", "10", "11", "12"])
        XCTAssertTrue(start.prefix(4).allSatisfy { $0.kind == .summary && $0.text.count == 800 })
        XCTAssertTrue(start.suffix(6).allSatisfy { $0.kind == .agent && $0.text.count == 200 })
        XCTAssertTrue(start.allSatisfy { $0.text.hasSuffix("结尾") })
    }
}

private extension PostgresAgentGroupChatStore {
    func testDirectMemory(owner: String, room: String, agent: String, projects: [ProjectAgentMessageProject]) throws -> [LocalAgentVoiceHistory] {
        let batch = try pendingDirectMemory(owner: owner, room: room, agent: agent, projects: projects, before: nil)
        let records = batch.flatMap(\.entries).sorted { $0.createdAt < $1.createdAt }
        return LocalAgentVoiceHistory.project(.init(blocks: [], recentRecords: records.map {
            .init(id: $0.id, message: $0.message)
        }))
    }
}
