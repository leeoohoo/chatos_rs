import ChatOSCore
import ChatOSConnector
import Foundation
import XCTest

final class AgentCommunicationSequenceTests: XCTestCase {
    private func databaseURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-message-sequence-\(UUID().uuidString)")
            .appendingPathComponent("group-chat.db")
    }

    func testMultipleDocumentFreeMessagesCrossingLimitProduceOnePrivacySafeSignal() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let fingerprint = String(repeating: "a", count: 64)

        try await store.recordAgentMessageSent(
            ownerUserID: "owner-a",
            runFingerprint: fingerprint,
            characterCount: 1_200,
            documentCount: 0,
            nowUnixMs: 1_000
        )
        try await store.recordAgentMessageSent(
            ownerUserID: "owner-a",
            runFingerprint: fingerprint,
            characterCount: 900,
            documentCount: 0,
            nowUnixMs: 2_000
        )
        try await store.recordAgentMessageSent(
            ownerUserID: "owner-a",
            runFingerprint: fingerprint,
            characterCount: 100,
            documentCount: 0,
            nowUnixMs: 3_000
        )

        let snapshot = try await store.agentCommunicationMetricSnapshot(ownerUserID: "owner-a")
        let metric = try XCTUnwrap(snapshot.first { $0.name == "message_sequence" })
        XCTAssertEqual(metric.dimension, "possible_limit_bypass")
        XCTAssertEqual(metric.count, 1)
        XCTAssertEqual(metric.totalValue, 2)
        XCTAssertEqual(metric.maximumValue, 2)

        let db = try DesktopPostgres(at: url, component: "agent_group_chat",
            schema: DesktopPostgres.schemaResource("AgentGroupChat"))
        let entries = try db.run("SELECT run_fingerprint,character_count,document_count FROM local_agent_message_sequence_events ORDER BY sequence")
        let rows = entries.count
        for entry in entries {
            XCTAssertEqual(entry.text(0), fingerprint)
            XCTAssertGreaterThan(entry.integer(1), 0)
            XCTAssertEqual(entry.integer(2), 0)
        }
        XCTAssertEqual(rows, 3)
    }

    func testDocumentOrExpiredWindowDoesNotFlagMessageSequence() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let withDocument = String(repeating: "b", count: 64)
        try await store.recordAgentMessageSent(
            ownerUserID: "owner-a",
            runFingerprint: withDocument,
            characterCount: 1_200,
            documentCount: 1,
            nowUnixMs: 1_000
        )
        try await store.recordAgentMessageSent(
            ownerUserID: "owner-a",
            runFingerprint: withDocument,
            characterCount: 900,
            documentCount: 0,
            nowUnixMs: 2_000
        )

        let expiredWindow = String(repeating: "c", count: 64)
        try await store.recordAgentMessageSent(
            ownerUserID: "owner-a",
            runFingerprint: expiredWindow,
            characterCount: 1_200,
            documentCount: 0,
            nowUnixMs: 1_000
        )
        try await store.recordAgentMessageSent(
            ownerUserID: "owner-a",
            runFingerprint: expiredWindow,
            characterCount: 900,
            documentCount: 0,
            nowUnixMs: 302_000
        )

        let snapshot = try await store.agentCommunicationMetricSnapshot(ownerUserID: "owner-a")
        XCTAssertFalse(snapshot.contains { $0.name == "message_sequence" })
    }
}
