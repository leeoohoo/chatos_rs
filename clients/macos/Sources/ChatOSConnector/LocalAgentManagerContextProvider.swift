import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// The shared tool-observation boundary, including Worker callbacks, schema rejections and
/// tool_result_read. The raw tool receipt is already durable before this read-only snapshot.
struct LocalAgentManagerContextProvider: AgentContextProviding {
    let base: any AgentContextProviding
    let store: PostgresAgentGroupChatStore
    let context: LocalAgentChatRunContext
    let inboxSession: LocalAgentManagerInboxSession
    var readToolName = LocalAgentChatToolProvider.readAllUnreadToolName

    var handoff: LocalAgentReplyHandoff?
    var catalog: [AgentToolDefinition] = []

    var scope: AgentMemoryScope { base.scope }

    func prepare(
        checkpoint initial: AgentRunCheckpoint,
        tools: [AgentToolDefinition],
        modelCapability: AgentModelCapabilitySnapshot,
        deadline: Date,
        synchronizeOnly: Bool,
        shouldPause: @escaping @Sendable () async -> Bool,
        record: @escaping AgentRuntime.Recorder
    ) async throws -> AgentPreparedContext {
        var checkpoint = initial
        if checkpoint.messages.last?.role == .tool, context.selectedProjects == nil {
            let receipt = await inboxSession.completionReceipt()
            let state: String
            do {
                let hasNew = try await store.hasNewInboxMessages(
                    ownerUserID: context.ownerUserID, agentID: context.agentID,
                    readThrough: receipt.readThrough
                )
                state = #"{"inbox":{"status":"available","has_new_messages":\#(hasNew),"read_tool":"\#(readToolName)"}}"#
            } catch {
                // A failed status read must never turn a completed write into an uncertain write
                // or falsely tell the model that the inbox is empty.
                state = #"{"inbox":{"status":"unavailable","has_new_messages":null,"read_tool":"\#(readToolName)"}}"#
            }
            checkpoint.messages.append(.init(role: .system, content: """
            \(AgentRuntime.runtimeStateMarker)
            \(state)
            Latest Agent-wide inbox snapshot. If true or unavailable, call \(readToolName) before continuing. If false, do not poll again. For earlier discussion use chat_read_messages, not the unread inbox. Reading does not confirm processing.
            """))
        }
        let prepared = try await base.prepare(
            checkpoint: checkpoint, tools: tools, modelCapability: modelCapability,
            deadline: deadline, synchronizeOnly: synchronizeOnly, shouldPause: shouldPause, record: record
        )
        guard !synchronizeOnly, let handoff else { return prepared }
        let projected = try handoff.project(prepared, tools: tools, model: modelCapability)
        await store.rememberReplyProjection(prepared, context: context, model: modelCapability,
                                            catalog: catalog, handoff: handoff, projected: projected)
        return .init(checkpoint: prepared.checkpoint, messages: projected)
    }

    func finalizeMemory() async throws { try await base.finalizeMemory() }
}
