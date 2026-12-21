import ChatOSAgentRuntime
import ChatOSCore
import CryptoKit
import Foundation
import SQLite3

public enum DirectMemoryPartition {
    /// A selection of multiple projects must not share the plain chat partition.
    public static func projectID(_ ids: Set<String>) -> String? {
        guard ids.count > 1 else { return ids.first }
        let key = ids.sorted().map { "\($0.utf8.count):\($0)" }.joined()
        return "selection-" + SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct DirectChatMemory: Sendable {
    let store: SQLiteAgentGroupChatStore
    let service: any AgentMemoryServicing
    let scope: AgentMemoryScope
    let room: String
    let agent: String
    let projects: [ProjectAgentMessageProject]

    static let callMarker = "[voice_call]"
    static let summaryPrefix = "[voice_summary] "

    // The outbox contains references, never a second transcript. Import with
    // immutable IDs, then acknowledge only the specific rows accepted by the Host.
    func flush(before trigger: String? = nil, rootMessageID: String? = nil) async throws {
        while true {
            try Task.checkCancellation()
            let batch = try await store.pendingDirectMemory(
                owner: scope.tenantID, room: room, agent: agent, projects: projects,
                before: trigger, rootMessageID: rootMessageID
            )
            guard !batch.isEmpty else { return }
            let records = batch.flatMap(\.entries)
            if !records.isEmpty { try await service.sync(records, reconciling: true) }
            try await store.acknowledgeDirectMemory(owner: scope.tenantID, sequences: batch.map(\.sequence))
        }
    }

    func recall(model: any AgentModelClient, query: String, fixed: [AgentMessage]) async throws -> [LocalAgentVoiceHistory] {
        guard let capability = model.memoryCapabilitySnapshot else { throw AgentRuntimeError.modelConfigurationUnavailable }
        let budget = capability.contextWindowTokens == 0 ? 8_192 :
            min(8_192, capability.contextWindowTokens - capability.outputReserveTokens
                - (try AgentContextBudget.estimate(messages: fixed, tools: [])))
        guard budget > 0 else { return [] }
        let context = try await service.compose(.init(
            modelCapability: capability, queryText: query,
            currentTurnID: scope.runID.uuidString, availableMemoryTokens: budget
        ))
        return LocalAgentVoiceHistory.project(context)
    }
}

extension SQLiteAgentGroupChatStore {
    struct DirectMemoryBatchItem: Sendable {
        let sequence: Int64
        let entries: [AgentMemoryEntry]
    }

    func pendingDirectMemory(owner: String, room: String, agent: String,
                             projects: [ProjectAgentMessageProject], before trigger: String?,
                             rootMessageID: String? = nil) throws -> [DirectMemoryBatchItem] {
        _ = try activeDirectProfile(owner: owner, room: room, agent: agent)
        let projectIDs = projects.map(\.id)
        let ids = try encodeStrings(projectIDs)
        let partition = DirectMemoryPartition.projectID(Set(projectIDs))
        // Limit to 16 items because a summary produces a complete two-record
        // turn. Host import accepts at most 32 records per transaction.
        return try query("""
            SELECT q.sequence, m.id, m.root_message_id, m.sender_kind, m.causation_id, m.content, m.created_at_unix_ms
            FROM local_agent_direct_memory_queue q JOIN project_agent_messages m
              ON m.owner_user_id = q.owner_user_id AND m.id = q.message_id
            WHERE q.owner_user_id = ?1 AND m.room_id = ?2 AND m.voice_call_id IS NULL
              AND ((m.sender_kind = 'human' AND m.sender_id = ?1) OR (m.sender_kind = 'agent' AND m.sender_id = ?3))
              AND (?5 IS NULL OR m.rowid < (
                SELECT rowid FROM project_agent_messages WHERE owner_user_id = ?1 AND id = ?5 AND room_id = ?2
              ))
              AND (?6 IS NULL OR m.root_message_id = ?6)
              AND CASE WHEN json_valid(m.project_selection_json) THEN
                json_type(m.project_selection_json) = 'array'
                AND json_array_length(m.project_selection_json) = json_array_length(?4)
                AND NOT EXISTS (
                    SELECT value FROM json_each(?4)
                    EXCEPT
                    SELECT CASE WHEN type = 'object' THEN json_extract(value, '$.id') END
                    FROM json_each(m.project_selection_json)
                )
              END
            ORDER BY q.sequence LIMIT 16
            """, [.text(owner), .text(room), .text(agent), .text(ids), .optionalText(trigger), .optionalText(rootMessageID)]) { row in
            let sequence = sqlite3_column_int64(row, 0)
            let human = Self.string(row, 3) == "human"
            let summary = !human && Self.string(row, 4).hasPrefix("voice-summary-")
            let content = Self.string(row, 5).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty, !VoicePrivacy.sensitive(content),
                  let id = UUID(uuidString: Self.string(row, summary ? 1 : 2)) else {
                return .init(sequence: sequence, entries: [])
            }
            let scope = try AgentMemoryScope(tenantID: owner, agentID: agent, projectID: partition,
                                             runID: id, runtimeScope: "direct-message")
            let ms = sqlite3_column_int64(row, 6)
            func entry(_ role: AgentMessage.Role, _ text: String, _ index: Int, offset: Int64 = 0) -> AgentMemoryEntry {
                .init(id: scope.recordID(at: index), index: index, message: .init(role: role, content: text),
                      createdAt: Date(timeIntervalSince1970: Double(ms + offset) / 1000),
                      conversationTurnID: id.uuidString)
            }
            // A structural marker, not a quotation. Complete turns are eligible
            // for the device summary worker without keeping any spoken lines.
            if summary {
                return .init(sequence: sequence, entries: [
                    entry(.user, DirectChatMemory.callMarker, 0, offset: -1),
                    entry(.assistant, DirectChatMemory.summaryPrefix + content, 1)
                ])
            }
            return .init(sequence: sequence, entries: [entry(human ? .user : .assistant, content, Int(sequence))])
        }
    }

    func acknowledgeDirectMemory(owner: String, sequences: [Int64]) throws {
        guard !sequences.isEmpty else { return }
        let slots = Array(repeating: "?", count: sequences.count).joined(separator: ",")
        try execute("DELETE FROM local_agent_direct_memory_queue WHERE owner_user_id = ? AND sequence IN (\(slots))",
                    [.text(owner)] + sequences.map(Value.integer))
    }
}
