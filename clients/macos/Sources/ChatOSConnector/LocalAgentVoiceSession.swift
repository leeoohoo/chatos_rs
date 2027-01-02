import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// Only work which actually needs the Agent enters its durable delivery queue.
/// The voice route exists while the call is open. Later task results and files
/// remain accessible in the ordinary conversation.
struct VoiceTaskRoute: Sendable {
    let id: UUID
    let owner: String
    let room: String
    let agent: String
    let projects: [ProjectAgentMessageProject]
    let replies: AsyncStream<ProjectAgentMessage>.Continuation
    var reference: String?
    var liveContext: String?
    var durableReplies = false
}

extension PostgresAgentGroupChatStore {
    func activeDirectProfile(owner: String, room: String, agent: String) throws -> LocalAgentProfile {
        guard let direct = try readRoom(ownerUserID: owner, roomID: room),
              direct.status == .active, direct.conversationKind == .humanAgentDirect,
              direct.defaultAgentID == agent,
              try AgentConversationRepository.activeMemberIDs(
                database, ownerUserID: owner, roomID: room, preparedStatement: recordPreparedStatement
              ) == [agent],
              let profile = try readAgent(ownerUserID: owner, agentID: agent),
              profile.status == .active else { throw AgentGroupChatError.permissionDenied }
        return profile
    }

    func voiceRoute(owner: String, room: String, draft: ProjectAgentMessageDraft) -> VoiceTaskRoute? {
        let isRequest = draft.senderKind == .human
        guard let key = isRequest ? draft.causationID : draft.rootMessageID,
              let route = voiceTaskRoutes[key], route.owner == owner, route.room == room,
              isRequest ? draft.senderID == owner : (draft.senderKind == .agent && draft.senderID == route.agent)
        else { return nil }
        guard !isRequest, let key = draft.causationID, key.hasPrefix("agent-direct-graph-") else {
            return draft.selectedProjects == route.projects ? route : nil
        }
        // A graph receipt must match its persisted dispatch even when both
        // selections are empty. Multi-project receipts carry one bound slot.
        let graph = key.split(separator: "-").prefix(4).joined(separator: "-")
        guard let request = try? directTaskRequest(ownerUserID: owner, graphID: graph),
              request.graphID == graph, request.matchesSelection, request.source.ownerUserID == owner,
              request.source.runID == draft.sourceRunID, request.source.triggerMessageID == draft.rootMessageID,
              request.source.triggerMessageID == draft.replyToMessageID,
              request.source.roomID == room, request.source.agentID == route.agent,
              request.source.selectedProjects == route.projects,
              draft.selectedProjects == (request.project.map { [$0] } ?? []) else { return nil }
        return route
    }

    func submitVoiceTask(_ text: String, utterance: UUID, route: VoiceTaskRoute,
                         modelID: String) throws -> AgentGroupChatIdempotentPostResult {
        try Task.checkCancellation()
        guard try activeDirectProfile(owner: route.owner, room: route.room, agent: route.agent)
            .draft.modelConfigID == modelID else { throw AgentGroupChatError.conflict }
        let key = "voice-task-\(route.id)-\(utterance)"
        // The actor performs registration and commit without a suspension point.
        voiceTaskRoutes[key] = route
        defer { voiceTaskRoutes[key] = nil }
        let post: AgentGroupChatIdempotentPostResult
        do {
            post = try postMessageIdempotently(
                ownerUserID: route.owner, roomID: route.room,
                draft: .init(senderKind: .human, senderID: route.owner, content: text,
                             causationID: key, selectedProjects: route.projects)
            )
        } catch {
            // A lost commit acknowledgement is not permission to create a
            // second request. Recover only this exact persisted operation.
            if route.durableReplies, let found = try? recoverVoiceTask(key, text: text, route: route) { return found }
            throw error
        }
        if route.durableReplies && (post.deduplicated || post.deliveries.isEmpty) {
            return try recoverVoiceTask(key, text: text, route: route)
        }
        if !post.deduplicated { voiceTaskRoutes[post.message.id] = route }
        return post
    }

    private func recoverVoiceTask(_ key: String, text: String, route: VoiceTaskRoute) throws -> AgentGroupChatIdempotentPostResult {
        let rows = try query("""
            SELECT m.id, d.id, m.voice_task_reference FROM project_agent_messages m
            JOIN project_agent_deliveries d ON d.owner_user_id = m.owner_user_id
                AND d.room_id = m.room_id AND d.message_id = m.id AND d.root_message_id = m.id
            WHERE m.owner_user_id = ? AND m.room_id = ? AND m.voice_call_id = ?
              AND m.causation_id = ? AND d.target_agent_id = ?
            """, [.text(route.owner), .text(route.room), .text(route.id.uuidString), .text(key), .text(route.agent)]) {
                (Self.string($0, 0), Self.string($0, 1), Self.optionalString($0, 2))
            }
        guard rows.count == 1, let (root, id, reference) = rows.first, reference == route.reference,
              let message = try readMessage(ownerUserID: route.owner, messageID: root),
              message.senderKind == .human, message.senderID == route.owner,
              message.content == text, message.selectedProjects == route.projects,
              let item = try delivery(ownerUserID: route.owner, deliveryID: id) else {
            throw AgentGroupChatError.conflict
        }
        voiceTaskRoutes[root] = route
        return .init(message: message, deliveries: [item], deduplicated: true)
    }

    func closeVoiceRoute(_ route: VoiceTaskRoute) {
        voiceTaskRoutes = voiceTaskRoutes.filter { $0.value.id != route.id }
        route.replies.finish()
    }

    func saveVoiceSummary(_ content: String, route: VoiceTaskRoute, modelID: String) throws -> ProjectAgentMessage {
        guard try activeDirectProfile(owner: route.owner, room: route.room, agent: route.agent)
            .draft.modelConfigID == modelID else { throw AgentGroupChatError.conflict }
        // The sole active Agent is the sender. No human post, wake-up, or reply cycle.
        return try postMessageIdempotently(
            ownerUserID: route.owner, roomID: route.room,
            draft: .init(senderKind: .agent, senderID: route.agent, content: content,
                         causationID: "voice-summary-\(route.id)", selectedProjects: route.projects)
        ).message
    }
}

extension LocalAgentGroupChatScheduler {
    public func openVoiceSession(owner: String, room: String, agent: String,
                                 projects: [ProjectAgentMessageProject]) async throws -> LocalAgentVoiceSession {
        let store = try await service.store()
        try ProjectAgentMessageProject.validate(projects)
        let profile = try await store.activeDirectProfile(owner: owner, room: room, agent: agent)
        let policy = try settings.load().global
        try policy.validate()
        let model = try await services.makeAgentModel(
            configID: profile.draft.modelConfigID, policy: policy, thinkingLevel: profile.draft.thinkingLevel
        )
        let scope = try AgentMemoryScope(
            tenantID: owner, agentID: agent, agentName: profile.draft.name,
            projectID: DirectMemoryPartition.projectID(Set(projects.map(\.id))), runID: UUID(), runtimeScope: "voice"
        )
        let memory = try await services.makeAgentMemory(scope: scope)
        guard memory.usesDeviceMemory else { throw AgentContextError.unavailable }
        let direct = DirectChatMemory(store: store, service: memory, scope: scope, room: room, agent: agent, projects: projects)
        try await memory.ensureThread()
        try await direct.flush()
        let history = try await direct.recall(model: model, query: "语音通话", fixed: [])
        try Task.checkCancellation()
        let access = try await VoiceToolAccess(
            owner: owner, room: room, profile: profile, projects: projects, store: store,
            connector: directPluginConnector, projectService: voiceProjects, notepad: voiceNotepad,
            plugins: directPluginConnector == nil ? [] : (try? await todoPluginCatalogProvider(owner)) ?? []
        )
        return LocalAgentVoiceSession(service: service, store: store, profile: profile, room: room,
                                      projects: projects, model: model, policy: policy, directTasks: directProjectTasks,
                                      memory: direct, initialMemoryCount: history.count, access: access)
    }
}

/// Voice shares the Agent’s device Memory. Only a finished summary is exported.
public actor LocalAgentVoiceSession {
    public nonisolated let replies: AsyncStream<ProjectAgentMessage>
    let access: VoiceToolAccess?
    let route: VoiceTaskRoute
    private let service: NativeAgentGroupChatService
    let store: PostgresAgentGroupChatStore
    let profile: LocalAgentProfile
    let model: any AgentModelClient
    let policy: AgentRunPolicy
    let directTasks: NativeLocalAgentDirectProjectTasks?
    let memory: DirectChatMemory?
    public nonisolated let initialMemoryCount: Int
    private(set) var closed = false
    private var saved: ProjectAgentMessage?
    // Numeric only. Keep main-turn and background-analysis cache accounting
    // separate because their instructions and available tools differ.
    package private(set) var dialogueUsage = AgentUsage()
    package private(set) var analysisUsage = AgentUsage()

    func account(_ usage: AgentUsage?, analysis: Bool) {
        guard let usage else { return }
        var total = analysis ? analysisUsage : dialogueUsage
        total.inputTokens += usage.inputTokens
        total.cachedTokens += usage.cachedTokens
        total.outputTokens += usage.outputTokens
        total.requests += 1
        if analysis { analysisUsage = total } else { dialogueUsage = total }
    }
    public var hasSavedSummary: Bool { saved != nil }

    init(service: NativeAgentGroupChatService, store: PostgresAgentGroupChatStore, profile: LocalAgentProfile,
         room: String, projects: [ProjectAgentMessageProject], model: any AgentModelClient, policy: AgentRunPolicy,
         directTasks: NativeLocalAgentDirectProjectTasks? = nil, memory: DirectChatMemory? = nil,
         initialMemoryCount: Int = 0, access: VoiceToolAccess? = nil) {
        self.access = access
        self.service = service
        self.store = store
        self.profile = profile
        self.model = model
        self.policy = policy
        self.directTasks = directTasks
        self.memory = memory
        self.initialMemoryCount = initialMemoryCount
        let channel = AsyncStream.makeStream(of: ProjectAgentMessage.self)
        replies = channel.stream
        route = VoiceTaskRoute(id: UUID(), owner: profile.ownerUserID, room: room, agent: profile.id,
                               projects: projects, replies: channel.continuation)
    }

    func authorize() async throws {
        try Task.checkCancellation()
        try await model.validateWorkerTransportAuthorization()
        let current = try await store.activeDirectProfile(owner: route.owner, room: route.room, agent: route.agent)
        guard current.draft.modelConfigID == profile.draft.modelConfigID else { throw AgentGroupChatError.conflict }
        try Task.checkCancellation()
    }

    public func submitTask(
        _ text: String, utterance: UUID, reference: String? = nil, liveContext: String? = nil, durableReplies: Bool = false
    ) async throws -> AgentGroupChatIdempotentPostResult {
        try await authorize()
        guard !closed else { throw CancellationError() }
        var task = route
        task.durableReplies = durableReplies
        task.reference = reference.map { String($0.prefix(durableReplies ? 12_000 : 400)) }
        task.liveContext = liveContext.map { String($0.prefix(400)) }
        return try await store.submitVoiceTask(text, utterance: utterance, route: task,
                                               modelID: profile.draft.modelConfigID)
    }

    public func close() async {
        closed = true
        await store.closeVoiceRoute(route)
    }

    public func taskStatus(_ delivery: ProjectAgentDelivery, cancelPending: Bool = false,
                           cancelProject: Bool = false) async throws -> VoiceTaskStatus {
        if cancelPending { try await authorize() }
        guard !closed else { throw CancellationError() }
        let state = try await store.voiceTaskStatus(delivery, route: route, modelID: profile.draft.modelConfigID,
                                                    cancelPending: cancelPending)
        guard state == .completed || state == .running else { return state }
        let attempts = try await store.voicePublications(delivery, route: route, activeOnly: false)
        let active = attempts.filter { !$0.finished }
        // The manager may have finished before its delegated tasks were cancelled.
        guard !active.isEmpty else {
            return !attempts.isEmpty && attempts.allSatisfy { $0.status == "cancelled" } ? .cancelled : state
        }
        // Only an explicit, reviewed cancellation may stop a delegated project.
        // An interruption, query correction or ambiguous "算了" never does so.
        if cancelPending, cancelProject, active.count == 1, let directTasks {
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            return try await directTasks.cancelVoiceProject(active[0].request)
        }
        return .running
    }

    private struct CallContext: Encodable {
        let history: [LocalAgentVoiceHistory]
        let earlier: String
        let work: String
    }

    var language: ChatOSLanguage { .promptLanguage(for: profile.ownerUserID) }

    public func answer(_ turns: [AgentMessage], digest: String = "", work: String = "",
                       onText: @escaping @Sendable (String) async -> Void) async throws -> String? {
        guard !closed, turns.last?.role == .user else { throw CancellationError() }
        let instructions = LocalAgentPromptCatalog.render(.voice, language: language, values: [
            "agent_name": profile.draft.name, "role_prompt": AgentIdentitySnapshot(profile).role,
        ])
        var recent = [AgentMessage]()
        var remaining = 12_000
        for turn in turns.suffix(40).reversed() {
            guard remaining > 0 else { break }
            let content = String(turn.content.prefix(remaining))
            recent.append(.init(role: turn.role, content: content))
            remaining -= content.count
        }
        guard let memory, let question = turns.last else { throw AgentContextError.unavailable }
        try await authorize()
        var history = try await memory.recall(
            model: model, query: question.content,
            fixed: [.init(role: .system, content: instructions + digest + work)] + recent
        )
        guard !closed else { throw CancellationError() }
        // JSON escaping and field names add overhead beyond the engine's
        // estimate. Keep the live question and notes ahead of older memories.
        while !history.isEmpty || !digest.isEmpty || !work.isEmpty {
            let context = CallContext(history: history, earlier: digest, work: work)
            let data = try JSONEncoder().encode(["call_context": context])
            let background = AgentMessage(role: .user, content: String(decoding: data, as: UTF8.self))
            if !history.isEmpty, let capability = model.memoryCapabilitySnapshot, capability.contextWindowTokens > 0,
               try AgentContextBudget.estimate(
                   messages: [.init(role: .system, content: instructions), background] + recent, tools: []
               ) > capability.contextWindowTokens - capability.outputReserveTokens {
                history.removeFirst()
                continue
            }
            recent.append(background)
            break
        }
        let text = try await request(instructions, turns: recent.reversed(), onText: onText)
        guard !closed else { throw CancellationError() }
        if text == "<AGENT>" { return nil }
        guard !text.contains("<AGENT>") else { throw AgentRuntimeError.invalidResponse }
        return text
    }

    public func remember(_ turns: [AgentMessage], previous: String) async throws -> String {
        guard !closed else { throw CancellationError() }
        let instructions = LocalAgentPromptCatalog.render(.voiceDigest, language: language)
        let lines = turns.map { [$0.role.rawValue: $0.content] }
        let data = try JSONEncoder().encode([["previous": previous]] + lines)
        let text = try await request(instructions, turns: [.init(role: .user, content: String(decoding: data, as: UTF8.self))]) { _ in }
        return String(text.prefix(900))
    }

    public func describeResult(_ result: String, question: String) async throws -> String {
        guard !closed else { throw CancellationError() }
        let instructions = LocalAgentPromptCatalog.render(.voiceResult, language: language)
        let data = try JSONEncoder().encode(["question": question, "result": result])
        return try await request(instructions, turns: [.init(role: .user, content: String(decoding: data, as: UTF8.self))]) { _ in }
    }

    private func request(_ instructions: String, turns: [AgentMessage],
                         onText: @escaping @Sendable (String) async -> Void) async throws -> String {
        try await authorize()
        let input = [AgentMessage(role: .system, content: instructions)] + turns.map {
            AgentMessage(role: $0.role == .assistant ? .assistant : .user, content: $0.content)
        }
        let response = try await model.stream(
            messages: input, tools: [], timeout: Double(min(policy.requestTimeoutSeconds, policy.runTimeoutSeconds))
        ) { event in
            if case let .textDelta(text) = event, !Task.isCancelled { await onText(text) }
        }
        try await authorize()
        let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard response.role == .assistant, response.toolCalls.isEmpty, !text.isEmpty else {
            throw AgentRuntimeError.invalidResponse
        }
        return text
    }

    /// Compress long calls in order. The running digest is local and never
    /// published separately, even if a later request is interrupted.
    public func summarize(_ turns: [AgentMessage], title: String) async throws -> ProjectAgentMessage? {
        guard closed, turns.contains(where: { $0.role == .user }) else { return nil }
        guard let memory else { throw AgentContextError.unavailable }
        if let saved {
            try await memory.flush(rootMessageID: saved.rootMessageID)
            return saved
        }
        let prompt = LocalAgentPromptCatalog.render(.voiceSummary, language: language)
        var digest = ""
        var batch = ""
        let batchSize = 12_000
        func reduce(_ part: String, previous: String) async throws -> String {
            let data = try JSONEncoder().encode(["previous_summary": previous, "conversation": part])
            return try await request(prompt, turns: [.init(role: .user, content: String(decoding: data, as: UTF8.self))]) { _ in }
        }
        for turn in turns {
            var line = ((turn.role == .user ? "User: " : "Agent: ") + turn.content + "\n")[...]
            while !line.isEmpty {
                let part = line.prefix(batchSize - batch.count)
                batch += part
                line.removeFirst(part.count)
                if batch.count == batchSize {
                    digest = try await reduce(batch, previous: digest)
                    batch = ""
                }
            }
        }
        if !batch.isEmpty { digest = try await reduce(batch, previous: digest) }
        try Task.checkCancellation()
        let result = try await store.saveVoiceSummary("\(title)\n\(digest)", route: route, modelID: profile.draft.modelConfigID)
        saved = result
        await service.publishChange(.init(ownerUserID: route.owner, roomID: route.room, agentID: route.agent, kind: .roomUpdated))
        try await memory.flush(rootMessageID: result.rootMessageID)
        return result
    }
}
