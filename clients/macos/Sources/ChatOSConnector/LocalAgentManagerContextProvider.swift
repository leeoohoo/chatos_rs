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

    var liveContextTools: [String] {
        guard context.selectedProjects != nil, context.messageTools.contains(.tasks) else { return [] }
        return [LocalAgentChatToolProvider.sendMessageToolName, LocalAgentChatToolProvider.completeManagerCycleToolName]
    }

    func liveContext(beforeModel: Bool) async -> AgentLiveContext? {
        guard !liveContextTools.isEmpty else { return nil }
        do {
            let latest = try await store.latestTaskReceiptOrder(context)
            guard let first = await inboxSession.firstReceiptOrder else {
                await inboxSession.startObserving(after: latest)
                return .init()
            }
            guard latest > first else { return .init() }
            guard try await store.hasMessageGrant(.tasks, context: context) else { return nil }
            let items = try await store.directTaskInbox(context, afterOrder: first) ?? []
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(["task_updates": items])
            if beforeModel {
                // A post-inference check is not proof that a model saw this result.
                await inboxSession.observeSuccesses(Set(items.compactMap {
                    $0.sameRequest == true && $0.completeSuccessReceipt ? $0.receiptID : nil
                }))
            }
            return .init(content: items.isEmpty ? nil : String(decoding: data, as: UTF8.self),
                         revisions: Set(items.compactMap { $0.finished ? $0.receiptID : nil }))
        } catch {
            // Observations are best effort. The durable wake remains the fallback.
            if beforeModel { await inboxSession.observeSuccesses([]) }
            return nil
        }
    }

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
        if let last = checkpoint.messages.last, last.role == .tool, context.selectedProjects == nil {
            let receipt = await inboxSession.completionReceipt()
            let state: String
            do {
                let hasNew = try await store.hasNewInboxMessages(
                    ownerUserID: context.ownerUserID, agentID: context.agentID,
                    readThrough: receipt.readThrough
                )
                if receipt.didRead, var visibility = checkpoint.toolVisibility, visibility.requiredName == nil,
                   readToolName == LocalAgentChatToolProvider.inboxToolName {
                    // One live observation drives both the model prompt and the
                    // tools it can call, including after a worker callback.
                    if !hasNew && !last.content.contains(#""next_tool":"chat_read_inbox""#) {
                        visibility.names.removeAll { $0 == readToolName }
                    } else if !visibility.names.contains(readToolName) {
                        visibility.names.append(readToolName)
                    }
                    checkpoint.toolVisibility = visibility
                }
                state = #"{"inbox":{"status":"available","has_new_messages":\#(hasNew),"read_tool":"\#(readToolName)"}}"#
            } catch {
                // A failed status read must never turn a completed write into an uncertain write
                // or falsely tell the model that the inbox is empty.
                if var visibility = checkpoint.toolVisibility, visibility.requiredName == nil,
                   readToolName == LocalAgentChatToolProvider.inboxToolName, !visibility.names.contains(readToolName) {
                    visibility.names.append(readToolName)
                    checkpoint.toolVisibility = visibility
                }
                state = #"{"inbox":{"status":"unavailable","has_new_messages":null,"read_tool":"\#(readToolName)"}}"#
            }
            let instructions = LocalAgentPromptCatalog.render(
                .inboxUpdate, language: checkpoint.agentPromptLanguage, values: ["inbox_tool": readToolName]
            )
            checkpoint.messages.append(.init(role: .system, content: """
            \(AgentRuntime.runtimeStateMarker)
            \(state)
            \(instructions)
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
