import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// A snapshot is taken *after* asynchronous memory and grant resolution.
/// journal is append-only. compact contains the same current work and the
/// most recent complete call/output batch for rebuilding a bounded window.
package struct VoiceSnapshot: Sendable {
    let journal: [AgentMessage]
    package let compact: [AgentMessage]
    package let recent: [AgentMessage]
    let digest: String
    let trigger: String
    let draft: String
    let speaking: Bool

    package init(journal: [AgentMessage], compact: [AgentMessage], recent: [AgentMessage],
                 digest: String, trigger: String, draft: String, speaking: Bool) {
        self.journal = journal
        self.compact = compact
        self.recent = recent
        self.digest = digest
        self.trigger = trigger
        self.draft = draft
        self.speaking = speaking
    }

    package static func facts<T: Encodable>(_ data: T) throws -> AgentMessage {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return AgentMessage(role: .system, content: AgentMessage.voiceFactsMarker + String(decoding: try encoder.encode(data), as: UTF8.self))
    }

    private struct Wake: Encodable {
        let trigger: String
        let userSpeaking: Bool
        let unheardDraft: String
        let analysis: String?
    }

    package func wakeMessage(analysis: String? = nil) throws -> AgentMessage {
        try Self.facts(Wake(trigger: trigger, userSpeaking: speaking, unheardDraft: draft, analysis: analysis))
    }

    /// Place the current facts before the newly submitted utterance. Keep
    /// the exact same order in the journal and the request for prefix reuse.
    /// Do not reissue an old user message on an asynchronous wake.
    package func recordingWake(analysis: String? = nil, in source: [AgentMessage]? = nil) throws -> [AgentMessage] {
        var messages = source ?? journal
        let wake = try wakeMessage(analysis: analysis)
        if analysis == nil, trigger.split(separator: ",").contains("user"),
           let index = messages.lastIndex(where: { $0.role == .user && $0.attachmentItems.isEmpty }) {
            let utterance = messages.remove(at: index)
            messages += [wake, utterance]
        } else { messages.append(wake) }
        return messages
    }

    func assemble(system: AgentMessage, history: [LocalAgentVoiceHistory], analysis: String?,
                  tools: [AgentToolDefinition], budget: Int) throws -> [AgentMessage] {
        var history = history
        var prefix = [system]
        if !history.isEmpty { prefix.append(try Self.facts(["history": history])) }
        let normal = try prefix + recordingWake(analysis: analysis)
        func fits(_ input: [AgentMessage]) throws -> Bool {
            try AgentContextBudget.estimate(messages: input, tools: tools)
                + input.reduce(0) { $0 + ($1.responseOutputJSON?.count ?? 0) / 4 } <= budget
        }
        if try fits(normal) { return normal }
        // Never split a tool batch, drop a live operation, or orphan the
        // newest correction. Remove old recall before touching this call.
        var turns = recent
        while true {
            var input = [system]
            if !history.isEmpty { input.append(try Self.facts(["history": history])) }
            if !digest.isEmpty { input.append(try Self.facts(["earlier": digest])) }
            input += try recordingWake(analysis: analysis, in: turns + compact)
            if try fits(input) { return input }
            if !history.isEmpty { history.removeFirst() }
            else if turns.count > 1, turns.dropFirst().contains(where: { $0.role == .user }) { turns.removeFirst() }
            else { throw AgentContextError.budgetExceeded }
        }
    }
}

extension LocalAgentVoiceSession {
    package var liveTools: [AgentToolDefinition] { access?.definitions ?? [] }

    package func decide(
        query: String, analysis: String? = nil, isolated: Bool = false,
        snapshot: @MainActor @Sendable () throws -> VoiceSnapshot,
        onText: @escaping @Sendable (String) async -> Void
    ) async throws -> AgentMessage {
        guard !closed, let access, let memory else { throw AgentContextError.unavailable }
        try await authorize()
        let tools = analysis == nil ? liveTools : []
        var instructions = LocalAgentPromptCatalog.render(.voiceLive, language: language, values: [
            "agent_name": profile.draft.name, "role_prompt": LocalAgentRoleContext.current(profile.draft.rolePrompt)
        ]) + access.instructions
        if analysis != nil { instructions = LocalAgentPromptCatalog.render(.voiceAnalysis, language: language) }
        let slots = route.projects.enumerated().map { "\($0.offset + 1): \($0.element.label(in: route.projects))" }
        let system = AgentMessage(role: .system, content: instructions + "\nproject_slots=" + String(decoding: try JSONEncoder().encode(slots), as: UTF8.self))
        // Independent reconstruction of outgoing arguments must never
        // receive private recall, generated speech or the proposed payload.
        let history = isolated ? [] : try await memory.recall(model: model, query: query, fixed: [system])
        try await access.verify()
        let state = try await snapshot()
        try Task.checkCancellation()
        guard !closed, let capability = model.memoryCapabilitySnapshot else { throw CancellationError() }
        let limit = capability.contextWindowTokens == 0 ? 16_384 : capability.contextWindowTokens - capability.outputReserveTokens
        let input = try state.assemble(system: system, history: history, analysis: analysis, tools: tools, budget: limit)
        let timeout = min(policy.requestTimeoutSeconds, policy.runTimeoutSeconds)
        let result = try await model.stream(messages: input, tools: tools, timeout: Double(isolated ? min(timeout, 10) : (analysis == nil ? timeout : min(30, timeout)))) { event in
            if case let .textDelta(text) = event, analysis == nil, !Task.isCancelled { await onText(text) }
        }
        account(result.usage, analysis: analysis != nil || isolated)
        try await authorize()
        try await access.verify()
        guard !closed, result.role == .assistant, analysis == nil || result.toolCalls.isEmpty,
              !result.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !result.toolCalls.isEmpty,
              result.toolCalls.allSatisfy({ !$0.id.isEmpty }),
              Set(result.toolCalls.map(\.id)).count == result.toolCalls.count else {
            throw AgentRuntimeError.invalidResponse
        }
        return result
    }

    package func performVoiceTool(_ call: AgentToolCall, user: String, operation: UUID = UUID()) async throws -> AgentToolOutcome {
        guard !closed, let access, let definition = liveTools.first(where: { $0.name == call.name }) else {
            throw AgentGroupChatError.permissionDenied
        }
        try AgentSchemaValidator.validate(arguments: call.arguments, schema: definition.schema)
        try await authorize()
        guard !closed else { throw CancellationError() }
        if definition.effect == .write {
            let arguments = try LocalAgentChatToolProvider.arguments(call)
            let quote = try LocalAgentChatToolProvider.requiredString(arguments, key: "authorization")
            guard call.name.hasPrefix("notepad_"), !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  user.contains(quote), !VoicePrivacy.sensitive(call.arguments) else { throw AgentGroupChatError.permissionDenied }
        }
        if call.name == LocalAgentTaskTools.getTaskName {
            try await access.verify()
            let args = try LocalAgentChatToolProvider.arguments(call)
            let graphID = try LocalAgentChatToolProvider.requiredString(args, key: "task_ref")
            guard let directTasks, let request = try await store.directTaskRequest(ownerUserID: route.owner, graphID: graphID),
                  request.graphID == graphID, request.source.roomID == route.room, request.source.agentID == route.agent,
                  request.source.ownerUserID == route.owner, request.source.selectedProjects == route.projects,
                  try await store.activeDirectTaskProfile(request) != nil else { throw AgentGroupChatError.permissionDenied }
            let graph = try await directTasks.ensureGraph(request, createIfMissing: false)
            var facts = await directTasks.taskFacts(request, task: graph.tasks[0], context: request.source)
            facts.removeValue(forKey: "instruction")
            facts.removeValue(forKey: "same_request")
            if let notice = try await store.publishedDirectTaskNotice(request, version: graph.tasks[0].version),
               !VoicePrivacy.sensitive(notice.text) { facts["result"] = .string(String(notice.text.prefix(3000))) }
            return try LocalAgentChatToolProvider.outcome(facts)
        }
        guard definition.effect == .write else { return try await access.perform(call, operation: nil) }
        // Retry only ambiguous transport failures. A replay with the same
        // operation UUID returns the original receipt even after a restart.
        var uncertain = false
        for delay in [0, 150, 500] {
            do {
                if delay > 0 {
                    try await Task.sleep(for: .milliseconds(delay))
                    try await authorize()
                    guard !closed else { throw CancellationError() }
                }
                let receipt = try await access.perform(call, operation: operation)
                if uncertain && receipt.isError { break }
                return receipt
            } catch let error as NativeLocalAgentHostError {
                switch error {
                case .notRunning, .requestTimedOut, .invalidFrame, .invalidResponse: uncertain = true
                default: throw error
                }
            } catch is DecodingError { uncertain = true }
            catch {
                // Cancellation during backoff suppresses the retry but
                // cannot prove the first write was withdrawn.
                if uncertain { break }
                throw error
            }
        }
        throw AgentGroupChatError.storage("Voice write receipt unavailable")
    }

    package func delegate(_ call: AgentToolCall, user: String, operation: UUID, handoff: String? = nil, revision: VoiceRevision? = nil) async throws -> AgentGroupChatIdempotentPostResult {
        guard !closed, let access, let definition = liveTools.first(where: { $0.name == call.name }),
              [LocalAgentTaskTools.startTaskName, LocalAgentTaskTools.retryTaskName].contains(call.name)
        else { throw AgentGroupChatError.permissionDenied }
        try AgentSchemaValidator.validate(arguments: call.arguments, schema: definition.schema)
        try await access.verify()
        let args = try LocalAgentChatToolProvider.arguments(call)
        let quote = try LocalAgentChatToolProvider.requiredString(args, key: "authorization")
        guard !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, user.contains(quote),
              !VoicePrivacy.sensitive(call.arguments), !VoicePrivacy.sensitive(user) else { throw AgentGroupChatError.permissionDenied }
        if let slot = try LocalAgentChatToolProvider.optionalInteger(args, key: "project_slot"),
           !(slot > 0 && slot <= route.projects.count) { throw AgentGroupChatError.invalidField("project_slot") }
        if call.name == LocalAgentTaskTools.retryTaskName {
            // A stale retry must not become a fresh request to the manager.
            let ref = try LocalAgentChatToolProvider.requiredString(args, key: "task_ref")
            guard let directTasks, let request = try await store.directTaskRequest(ownerUserID: route.owner, graphID: ref),
                  request.graphID == ref, request.source.ownerUserID == route.owner, request.source.roomID == route.room,
                  request.source.agentID == route.agent, request.source.selectedProjects == route.projects,
                  let expected = try LocalAgentChatToolProvider.optionalInteger(args, key: "version"),
                  try await directTasks.canResume(request, store: store) else { throw AgentGroupChatError.permissionDenied }
            let graph = try await directTasks.ensureGraph(request, createIfMissing: false)
            guard let task = graph.tasks.first, task.version == UInt64(exactly: expected),
                  task.activeRunID == nil, AgentTaskState.allowsRetry(task.status) else { throw AgentGroupChatError.conflict }
        }
        var reference = call.name + "\n" + call.arguments
        if let handoff {
            guard !VoicePrivacy.sensitive(handoff) else { throw AgentGroupChatError.permissionDenied }
            reference += "\n" + handoff
        }
        if let revision { reference = try revision.reference(reference) }
        guard reference.count <= 12_000 else { throw AgentGroupChatError.invalidField("voice_context") }
        return try await submitTask(user, utterance: operation, reference: reference, durableReplies: true)
    }
}
