import ChatOSAgentRuntime
import ChatOSCore
import CryptoKit
import Foundation

public enum DirectMemoryPartition {
    /// A selection of multiple projects must not share the plain chat partition.
    public static func projectID(_ ids: Set<String>) -> String? {
        guard ids.count > 1 else { return ids.first }
        let key = ids.sorted().map { "\($0.utf8.count):\($0)" }.joined()
        return "selection-" + SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct DirectChatMemory: Sendable {
    let store: PostgresAgentGroupChatStore
    let service: any AgentMemoryServicing
    let scope: AgentMemoryScope
    let room: String
    let agent: String
    let projects: [ProjectAgentMessageProject]

    static let callMarker = "[voice_call]"
    static let summaryPrefix = "[voice_summary] "

    // Keep only complete paragraphs preceding a sensitive section. Do not
    // recover text following a credential label (it may be a multiline value).
    static func safeText(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard VoicePrivacy.sensitive(trimmed) else { return trimmed }
        let prefix = trimmed.components(separatedBy: "\n\n").prefix { !VoicePrivacy.sensitive($0) }
            .joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty, !prefix.contains("```") else { return nil }
        return prefix
    }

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

extension PostgresAgentGroupChatStore {
    struct DirectMemoryBatchItem: Sendable {
        let sequence: Int64
        let entries: [AgentMemoryEntry]
    }

    func pendingDirectMemory(owner: String, room: String, agent: String,
                             projects: [ProjectAgentMessageProject], before trigger: String?,
                             rootMessageID: String? = nil, replayAfter: Int64? = nil) throws -> [DirectMemoryBatchItem] {
        _ = try activeDirectProfile(owner: owner, room: room, agent: agent)
        let projectIDs = projects.map(\.id)
        let ids = try encodeStrings(projectIDs)
        let partition = DirectMemoryPartition.projectID(Set(projectIDs))
        // Limit to 16 items because a summary produces a complete two-record
        // turn. Host import accepts at most 32 records per transaction.
        let order = replayAfter == nil ? "q.sequence" : "m.insertion_order"
        let queue = replayAfter == nil ? """
            JOIN local_agent_direct_memory_queue q ON m.owner_user_id = q.owner_user_id AND m.id = q.message_id
            """ : ""
        return try query("""
            SELECT \(order), m.id, m.root_message_id, m.sender_kind, m.causation_id, m.content, m.created_at_unix_ms
            FROM project_agent_messages m \(queue)
            WHERE m.owner_user_id = ?1 AND m.room_id = ?2 AND m.voice_call_id IS NULL
              AND m.insertion_order > ?7
              AND COALESCE(m.causation_id,'') NOT LIKE 'agent-direct-graph-%'
              AND COALESCE(m.causation_id,'') NOT LIKE 'voice-task-%'
              AND ((m.sender_kind = 'human' AND m.sender_id = ?1) OR (m.sender_kind = 'agent' AND m.sender_id = ?3))
              AND (?5::text IS NULL OR m.insertion_order < (
                SELECT insertion_order FROM project_agent_messages WHERE owner_user_id = ?1 AND id = ?5 AND room_id = ?2
              ))
              AND (?6::text IS NULL OR m.root_message_id = ?6)
              AND CASE WHEN m.project_selection_json IS JSON THEN
                json_typeof(m.project_selection_json::json) = 'array'
                AND json_array_length(m.project_selection_json::json) = json_array_length(?4::json)
                AND NOT EXISTS (
                    SELECT value FROM json_array_elements_text(?4::json)
                    EXCEPT
                    SELECT value->>'id'
                    FROM json_array_elements(m.project_selection_json::json)
                )
              END
            ORDER BY \(order) LIMIT 16
            """, [.text(owner), .text(room), .text(agent), .text(ids), .optionalText(trigger),
                  .optionalText(rootMessageID), .integer(replayAfter ?? 0)]) { row in
            let sequence = row.integer(0)
            let human = Self.string(row, 3) == "human"
            let summary = !human && Self.string(row, 4).hasPrefix("voice-summary-")
            guard let content = DirectChatMemory.safeText(Self.string(row, 5)),
                  let id = UUID(uuidString: Self.string(row, summary ? 1 : 2)) else {
                return .init(sequence: sequence, entries: [])
            }
            let scope = try AgentMemoryScope(tenantID: owner, agentID: agent, projectID: partition,
                                             runID: id, runtimeScope: "direct-message")
            let ms = row.integer(6)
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
            // Reserve a disjoint index range for historical imports. The Host
            // reconciles existing outbox records by the original turn and timestamp.
            let index = Int(sequence) + (replayAfter == nil ? 0 : 1 << 48)
            return .init(sequence: sequence, entries: [entry(human ? .user : .assistant, content, index)])
        }
    }

    func acknowledgeDirectMemory(owner: String, sequences: [Int64]) throws {
        guard !sequences.isEmpty else { return }
        let slots = Array(repeating: "?", count: sequences.count).joined(separator: ",")
        try execute("DELETE FROM local_agent_direct_memory_queue WHERE owner_user_id = ? AND sequence IN (\(slots))",
                    [.text(owner)] + sequences.map(Value.integer))
    }
}

extension NativeDeviceAgentMemory {
    public func restoreDirectHistory(store: PostgresAgentGroupChatStore, room: String, agent: String,
                                     projects: [ProjectAgentMessageProject]) async throws {
        guard scope.subjectID == "agent:" + agent,
              scope.threadID == "client-agent:agent:" + agent,
              scope.projectSubjectID == DirectMemoryPartition.projectID(Set(projects.map(\.id))).map({ "project:" + $0 })
        else { throw AgentRuntimeError.scopeMismatch }
        var cursor: Int64 = 0
        while true {
            try Task.checkCancellation()
            let batch = try await store.pendingDirectMemory(owner: scope.tenantID, room: room, agent: agent,
                projects: projects, before: nil, replayAfter: cursor)
            guard let last = batch.last else { return }
            let entries = batch.flatMap(\.entries)
            if !entries.isEmpty { try await sync(entries, reconciling: true) }
            cursor = last.sequence
        }
    }
}
