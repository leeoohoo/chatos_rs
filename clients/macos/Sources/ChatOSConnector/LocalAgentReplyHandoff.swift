import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// Only an input projection. Never add this data to the run's messages, tool
/// queue, Memory transcript or durable history. References belong to the new vault.
struct LocalAgentReplyHandoff: Sendable {
    var sourceIDs: [String] = []
    var prefix: [AgentMessage] = []
    var visibility: AgentToolVisibility?
    var capability: AgentModelCapabilitySnapshot?
    var instructions: [AgentMessage] = []
    fileprivate var facts = ReplyFacts()
    var draft = ""
    var documents: [LocalAgentRunReferenceVault.UnsentDraft] = []
    var users: [AgentMessage] = []
    var unresolved: [String] = []

    mutating func bindDrafts(to vault: LocalAgentRunReferenceVault, room: String) async {
        for document in documents {
            if let fresh = try? await vault.createDocument(name: document.name, title: document.title,
                                                           data: document.data, sourceRoomID: room) {
                facts.unsentDocumentRefs.append(fresh.reference)
            }
        }
        documents.removeAll()
    }

    func project(_ prepared: AgentPreparedContext, tools: [AgentToolDefinition],
                 model: AgentModelCapabilitySnapshot) throws -> [AgentMessage] {
        let checkpoint = prepared.checkpoint
        let fresh = prepared.messages
        guard !sourceIDs.isEmpty, !users.isEmpty else { return fresh }
        // A superseding message reopens the previously drained inbox. This
        // change alone does not invalidate the earlier message prefix. Continue
        // comparing every grant, skill, privacy flag and required tool.
        var comparable = checkpoint.toolVisibility
        let inbox = LocalAgentChatToolProvider.inboxToolName
        if visibility?.names.contains(inbox) == false {
            comparable?.names.removeAll { $0 == inbox }
        }
        let canReuse = checkpoint.modelCalls == 0 && model == capability && !prefix.isEmpty
            && comparable == visibility
            && checkpoint.messages.filter({ $0.role == .system }) == instructions
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(facts)
        var tail = [AgentMessage(role: .system, content: AgentMessage.previousTurnMarker + String(decoding: data, as: UTF8.self))]
        if !draft.isEmpty {
            tail.append(.init(role: .assistant, content: draft))
        }
        var inputs = users
        if canReuse {
            inputs[inputs.count - 1].attachments = checkpoint.messages.first(where: { $0.role == .user })?.attachments
        }
        func fits(_ projection: [AgentMessage]) throws -> Bool {
            if model.contextWindowTokens <= 0 { return true }
            return try AgentContextBudget.estimate(messages: projection, tools: tools)
                <= model.contextWindowTokens - model.outputReserveTokens
        }
        // Recomposition must keep the new live tool exchanges AFTER the new input.
        let boundary = fresh.firstIndex { $0.role == .assistant || $0.role == .tool }
        let cut = checkpoint.modelCalls == 0 ? fresh.endIndex :
            (fresh.lastIndex { $0.role == .user }.map { index in
                fresh[index...].firstIndex { $0.role == .assistant || $0.role == .tool } ?? fresh.endIndex
            } ?? boundary ?? fresh.endIndex)
        func rebuild() -> [AgentMessage] {
            Array(fresh[..<cut]) + tail + inputs + Array(fresh[cut...])
        }
        if canReuse {
            if try fits(prefix + tail + inputs) { return prefix + tail + inputs }
            tail.removeAll { $0.role == .assistant }
            if try fits(prefix + tail + inputs) { return prefix + tail + inputs }
            inputs[inputs.count - 1].attachments = nil
        }
        if try fits(rebuild()) { return rebuild() }
        tail.removeAll { $0.role == .assistant }
        // Full prior inputs remain available via the scoped inbox.
        while inputs.count > 1, try !fits(rebuild()) { inputs.removeFirst() }
        return rebuild()
    }
}

/// Copy-on-write snapshot of already prepared input. It never contains a
/// handoff, pending call, account token or an upload handle.
struct LocalAgentReplySnapshot: Sendable {
    let catalog: [AgentToolDefinition]
    let capability: AgentModelCapabilitySnapshot
    let instructions: [AgentMessage]
    let base: [AgentMessage]
    let checkpointCount: Int
    let inherited: Bool
    let unresolved: [String]
    var requestCount = 0
    var visibility: AgentToolVisibility?
    var draft: AgentReplyDraft?
    var documents: [LocalAgentRunReferenceVault.UnsentDraft] = []
    var expires: Date?
}

private struct ReplyFacts: Encodable {
    struct Dispatch: Encodable {
        let graphID: String
        let publishedStatus: String?
        let publishedVersion: String?
    }
    var successful: [String: Int] = [:]
    var failed: [String: Int] = [:]
    var unconfirmed: [String: Int] = [:]
    var notStarted: [String: Int] = [:]
    var unfinishedCalls = 0
    var sentMessages = 0
    var registeredTasks: [Dispatch] = []
    var unsentDocumentRefs: [String] = []
    var backgroundResultWakes = 0
    var draftIsIncomplete = false
    let previousReferencesAreHistorical = true

    mutating func add(_ checkpoint: AgentRunCheckpoint, knownNames: Set<String>) {
        var seen = Set<String>()
        for call in checkpoint.messages.flatMap(\.toolCalls) where seen.insert(call.id).inserted {
            // Tool names come from model output. Never interpolate arbitrary text
            // from a rejected name, a receipt, or tool arguments into system.
            let name = knownNames.contains(call.name) ? call.name : "unknown"
            if let receipt = checkpoint.receipts[call.id] {
                if receipt.isError { failed[name, default: 0] += 1 }
                else { successful[name, default: 0] += 1 }
            } else if checkpoint.inFlightCallID == call.id {
                unconfirmed[name, default: 0] += 1
            } else { notStarted[name, default: 0] += 1 }
        }
    }
}

extension PostgresAgentGroupChatStore {
    func replySources(_ context: LocalAgentChatRunContext) throws -> [(id: String, message: String, result: Bool)] {
        try query("""
            SELECT id, message_id, trigger_kind FROM project_agent_deliveries
            WHERE owner_user_id=? AND room_id=? AND target_agent_id=? AND superseded_by=? AND status='superseded'
            ORDER BY insertion_order
            """, [.text(context.ownerUserID), .text(context.roomID), .text(context.agentID), .text(context.deliveryID)]) {
                (Self.string($0, 0), Self.string($0, 1), Self.string($0, 2) == "direct_task_result")
            }
    }

    func replyInputs(_ context: LocalAgentChatRunContext) throws -> [ProjectAgentMessage] {
        guard let projects = context.selectedProjects else { return [] }
        let messages = try replySources(context).filter { !$0.result }.map(\.message)
        return try messages.map { id in
            guard let message = try readMessage(ownerUserID: context.ownerUserID, messageID: id),
                  message.roomID == context.roomID, message.senderKind == .human,
                  let scope = message.selectedProjects, Set(scope.map(\.id)) == Set(projects.map(\.id))
            else { throw AgentGroupChatError.conflict }
            return message
        }
    }

    func replyHandoff(run: LocalAgentGroupChatRun, catalog: [AgentToolDefinition]) throws -> LocalAgentReplyHandoff {
        let context = run.context
        let owner = context.ownerUserID
        var handoff = LocalAgentReplyHandoff()
        var facts = ReplyFacts()
        let knownNames = Set(catalog.map(\.name)).union([AgentRuntime.toolResultReadToolName])
        for source in try replySources(context) {
            handoff.sourceIDs.append(source.id)
            if source.result { facts.backgroundResultWakes += 1 }
            facts.sentMessages += Int(try scalarInt64("""
                SELECT count(*) FROM project_agent_messages WHERE owner_user_id=? AND causation_id=? AND sender_kind='agent'
                """, [.text(owner), .text(source.id)]))
            facts.registeredTasks += try query("""
                SELECT graph_id, published_status, published_task_version FROM local_agent_direct_task_dispatches
                WHERE owner_user_id=? AND (
                    request_json::json #>> '{source,deliveryID}'=? OR EXISTS (
                        SELECT 1 FROM project_agent_deliveries d
                        WHERE d.owner_user_id=? AND d.id=? AND d.trigger_kind='direct_task_result'
                          AND d.deduplication_key='direct-task-result:' || graph_id || ':' || published_task_version::text
                    )
                )
                ORDER BY graph_id
                """, [.text(owner), .text(source.id), .text(owner), .text(source.id)]) {
                    ReplyFacts.Dispatch(graphID: Self.string($0, 0), publishedStatus: $0.text(1), publishedVersion: $0.text(2))
                }
            guard let old = try readRun(ownerUserID: owner, deliveryID: source.id) else { continue }
            facts.add(old.checkpoint, knownNames: knownNames)
            if old.checkpoint.inFlightCallID != nil { handoff.unresolved.append(source.id) }
            guard let saved = replySnapshots[source.id], let expires = saved.expires, expires > Date(),
                  old.modelConfigID == run.modelConfigID, old.profileUpdatedAtUnixMs == run.profileUpdatedAtUnixMs,
                  old.context.selectedProjects == context.selectedProjects,
                  old.checkpoint.instructionBundles == run.checkpoint.instructionBundles,
                  old.checkpoint.toolVisibility?.containsPrivateNotes != true,
                  saved.catalog == catalog else { continue }
            if catalog.contains(where: { $0.name == LocalAgentChatToolProvider.createDocumentToolName && $0.unavailableReason == nil }) {
                handoff.documents += saved.documents
            }
            if let draft = saved.draft {
                facts.unfinishedCalls += draft.generatedCalls
                if !draft.text.isEmpty {
                    handoff.draft = try encodeJSON(["type": "untrusted_incomplete_assistant_draft", "excerpt": draft.text])
                    facts.draftIsIncomplete = true
                }
            }
            guard !source.result, saved.requestCount >= saved.checkpointCount,
                  saved.requestCount <= old.checkpoint.messages.count, !saved.base.isEmpty,
                  saved.visibility?.requiredName == nil, old.checkpoint.hasPagedToolResults != true,
                  old.checkpoint.receipts.values.allSatisfy({ $0.modelImage == nil }) else { continue }
            let prefix = saved.inherited ? saved.base
                : saved.base + old.checkpoint.messages[saved.checkpointCount..<saved.requestCount]
            guard prefix.allSatisfy({ message in
                message.attachmentItems.isEmpty && message.responseOutputJSON?.range(of: Data("compaction".utf8)) == nil
                    && message.responseOutputJSON?.range(of: Data("chatos_compacted_input".utf8)) == nil
            }) else { continue }
            handoff.prefix = prefix
            handoff.instructions = saved.instructions
            handoff.capability = saved.capability
            handoff.visibility = saved.visibility
            // A new delivery can reuse opened tools, but its next reply must not
            // be corrected against the interrupted delivery's submission receipts.
            handoff.visibility?.pendingTaskStatuses = nil
        }
        var seenTasks = Set<String>()
        facts.registeredTasks = facts.registeredTasks.filter { seenTasks.insert($0.graphID).inserted }
        handoff.facts = facts
        return handoff
    }

    func retainDrafts(_ documents: [LocalAgentRunReferenceVault.UnsentDraft], for delivery: String) {
        replySnapshots[delivery]?.documents = documents
    }

    func rememberReplyProjection(_ prepared: AgentPreparedContext, context: LocalAgentChatRunContext,
                                 model: AgentModelCapabilitySnapshot, catalog: [AgentToolDefinition],
                                 handoff: LocalAgentReplyHandoff, projected: [AgentMessage]) {
        guard activeReplies[context.deliveryID]?.isInterrupted == false else { return }
        // Another interruption can keep the original stable portion but must
        // never inherit a previous facts block, draft or new-run tool references.
        let inherited = !handoff.sourceIDs.isEmpty
        let prefix = projected.starts(with: handoff.prefix) ? handoff.prefix : []
        replySnapshots[context.deliveryID] = .init(
            catalog: catalog, capability: model, instructions: prepared.checkpoint.messages.filter { $0.role == .system },
            base: inherited ? prefix : prepared.messages, checkpointCount: prepared.checkpoint.messages.count,
            inherited: inherited, unresolved: handoff.unresolved
        )
        for source in handoff.sourceIDs { replySnapshots.removeValue(forKey: source) }
    }
}
