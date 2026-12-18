import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// A narrow projection for native runs. The structured tool exchanges and
/// provider continuation remain in the native checkpoint.
public struct NativeDeviceAgentMemory: AgentMemoryServicing {
    private let host: any LocalAgentHostClientServicing
    private let scope: AgentMemoryScope
    public let usesDeviceMemory = true

    public init(host: any LocalAgentHostClientServicing, scope: AgentMemoryScope) {
        self.host = host
        self.scope = scope
    }

    private struct Message: Encodable {
        let run_id: String
        let index: Int
        let turn_id, role, content, created_at: String
    }
    private struct Operation: Encodable {
        let kind: String
        var records: [Message]?
        var current_turn_id: String?
        var revision: String?
        var budget: Int?
    }
    private struct Command: Encodable {
        let type = "device_agent_memory"
        let tenant_id, source_id, thread_id, subject_id: String
        let project_subject_id: String?
        let operation: Operation
    }
    private struct Response: Decodable {
        struct Context: Decodable {
            struct Block: Decodable { let block_type, text: String }
            struct Record: Decodable {
                let id, role, content, tenant_id, source_id, thread_id: String
            }
            struct Metadata: Decodable {
                struct Budget: Decodable { let total: Int }
                let recent_record_count: Int
                let budget_used: Budget
                let model_capability_revision: String
                let needs_compaction: Bool?
                let candidate_count_by_pool: [String: Int]?
            }
            let thread_id: String
            let blocks: [Block]
            let recent_records: [Record]
            let meta: Metadata
        }
        let type, thread_id: String
        let context: Context?
    }

    @discardableResult
    private func send(_ operation: Operation) async throws -> Response {
        let response: Response = try await host.request(Command(
            tenant_id: scope.tenantID, source_id: scope.sourceID, thread_id: scope.threadID,
            subject_id: scope.subjectID, project_subject_id: scope.projectSubjectID, operation: operation
        ))
        guard response.type == "device_agent_memory", response.thread_id == scope.threadID else {
            throw AgentRuntimeError.scopeMismatch
        }
        return response
    }

    public func ensureThread() async throws { try await send(.init(kind: "ensure")) }
    public func flushSummary() async throws { try await send(.init(kind: "request_summary")) }

    public func sync(_ entries: [AgentMemoryEntry], reconciling: Bool) async throws {
        guard (1...32).contains(entries.count), Set(entries.map(\.id)).count == entries.count else {
            throw AgentContextError.invalidHistory
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let records = try entries.compactMap { entry -> Message? in
            guard scope.acceptsRecord(id: entry.id, index: entry.index),
                  let location = scope.recordLocation(for: entry.id) else { throw AgentContextError.invalidHistory }
            let message = entry.message
            guard [.user, .assistant].contains(message.role), message.toolCalls.isEmpty,
                  message.toolCallID == nil, entry.toolExchange == nil else { return nil }
            return Message(
                run_id: location.runID.uuidString, index: entry.index, turn_id: entry.conversationTurnID,
                role: message.role.rawValue, content: message.content,
                created_at: formatter.string(from: entry.createdAt)
            )
        }
        // Replaying an identical import is idempotent. A conflicting immutable ID
        // rolls back the entire batch in the Host.
        if !records.isEmpty { try await send(.init(kind: "import", records: records)) }
    }

    public func compose(_ request: AgentMemoryComposeRequest) async throws -> AgentMemoryContext {
        let response = try await send(.init(
            kind: "compose", current_turn_id: request.currentTurnID,
            revision: request.modelCapability.revision,
            // The device compose IPC bounds its own response, never the live model request.
            budget: min(request.availableMemoryTokens, AgentMemoryComposeRequest.maximumBridgeTokens)
        ))
        guard let context = response.context, context.thread_id == scope.threadID,
              context.meta.model_capability_revision == request.modelCapability.revision,
              context.meta.recent_record_count == context.recent_records.count,
              (0...request.availableMemoryTokens).contains(context.meta.budget_used.total) else {
            throw AgentRuntimeError.scopeMismatch
        }
        return try .init(
            blocks: context.blocks.map { .init(blockType: $0.block_type, text: $0.text) },
            recentRecords: context.recent_records.map { record in
                guard record.tenant_id == scope.tenantID, record.source_id == scope.sourceID,
                      record.thread_id == scope.threadID, scope.recordLocation(for: record.id) != nil,
                      let role = AgentMessage.Role(rawValue: record.role), [.assistant, .user].contains(role)
                else { throw AgentRuntimeError.scopeMismatch }
                return .init(id: record.id, message: .init(role: role, content: record.content))
            },
            needsCompaction: context.meta.needs_compaction ?? false,
            budgetUsedTokens: context.meta.budget_used.total,
            pendingRecordCount: context.meta.candidate_count_by_pool?["raw_tail"]
        )
    }
}
