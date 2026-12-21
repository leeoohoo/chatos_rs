import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// The App owns the authorized catalog. The Worker receives a separate projection for model calls.
actor LocalAgentCommunicationToolDisclosure {
    static let coreNames = [
        LocalAgentChatToolProvider.inboxToolName,
        LocalAgentChatToolProvider.sendMessageToolName,
        LocalAgentChatToolProvider.completeManagerCycleToolName,
        LocalAgentChatToolProvider.agentSkillActivateToolName,
    ]

    private let registry: AgentToolProviderRegistry
    private let chat: LocalAgentChatToolProvider
    private let toolsBySkill: [String: [String]]
    private let skills: [String: ProductToolSkillDescriptor]
    private let skillsByTool: [String: [String]]
    private let isReadyWakeup: Bool
    private typealias Broker = NativeAgentCapabilityBrokerToolCatalog
    private let hasPluginSearch: Bool
    private var pluginTools: Set<String> = []
    private var visibility: AgentToolVisibility
    private var rejectedHistoryReads = 0
    private var failedPageQuery: Data?
    private var didResetPage = false

    init(
        registry: AgentToolProviderRegistry, chat: LocalAgentChatToolProvider,
        saved: AgentToolVisibility, isReadyWakeup: Bool = false
    ) async throws {
        self.registry = registry
        self.chat = chat
        self.isReadyWakeup = isReadyWakeup
        self.hasPluginSearch = chat.context.selectedProjects != nil && registry.definitions.contains {
            $0.providerID == ProductToolProviderID.capabilityBroker && $0.name == Broker.searchToolName
        }
        var toolsBySkill: [String: [String]] = [:]
        var skills: [String: ProductToolSkillDescriptor] = [:]
        var skillsByTool: [String: [String]] = [:]
        for definition in registry.definitions where !Self.coreNames.contains(definition.name)
            && definition.name != LocalAgentChatToolProvider.agentSkillReadResourceToolName {
            // The broker has its own progressive disclosure. Do not list its call schemas
            // in the product Skill directory or allow agent_skill_activate to open them.
            if definition.providerID == ProductToolProviderID.capabilityBroker { continue }
            guard let providerID = definition.providerID, let bindingID = definition.skillBindingID else {
                continue
            }
            let descriptors = try await chat.productSkills.descriptors(providerID: providerID, skillBindingID: bindingID)
            skillsByTool[definition.name] = descriptors.map(\.skillRef)
            for descriptor in descriptors {
                skills[descriptor.skillRef] = descriptor
                toolsBySkill[descriptor.skillRef, default: []].append(definition.name)
            }
        }
        self.toolsBySkill = toolsBySkill
        self.skills = skills
        self.skillsByTool = skillsByTool
        self.visibility = saved
    }

    func directory() -> String {
        let lines = skills.keys.sorted().compactMap { ref -> String? in
            guard let skill = skills[ref], let names = toolsBySkill[ref] else { return nil }
            return "- \(ref) · \(skill.description) · \(names.sorted().joined(separator: ", "))"
        }
        return """
        <!-- chatos-product-skill-router -->
        Use chat_read_inbox to read the current communication scope, chat_send_message to send, and agent_cycle_complete to finish. Use only tools present in the current request. The directory below gives names, not callable schemas. Call agent_skill_activate with the listed skill_ref and the exact tool_names you need to make those tools available on the next model request. If an older Skill mentions chat_read_all_unread or chat_heartbeat_complete, the current communication tools are chat_read_inbox and agent_cycle_complete. Task readiness is reflected by the presence of todo_start_next. When a message refers to earlier conversation or a handoff, activate chat_read_messages under the Relay context Skill. Use scope=accessible to look beyond the current chat and inspect the original messages before answering whether something was received. The unread inbox and Memory summaries cover different parts of the record. Team work and personnel tools should be opened only for the relevant request.
        \(lines.joined(separator: "\n"))
        """
    }

    func restore(refreshHistory: Bool = false) async throws -> AgentToolVisibility {
        if let ref = visibility.skillRef {
            let call = try activationCall(id: "restore-visibility", ref: ref)
            let answer = try await registry.execute(call)
            if answer.isError {
                visibility.skillRef = nil
                visibility.openedNames = []
                visibility.hasSkillResources = false
            } else {
                let allowed = toolsBySkill[ref] ?? []
                visibility.openedNames = visibility.openedNames.filter { allowed.contains($0) }
                try await activateRequiredSkills(for: visibility.openedNames)
                visibility.hasSkillResources = answer.hasSkillResources == true
            }
        }
        try await refresh()
        if refreshHistory, visibility.names.contains(LocalAgentChatToolProvider.readMessagesToolName),
           let ref = visibility.skillRef,
           toolsBySkill[ref]?.contains(LocalAgentChatToolProvider.workspaceSnapshotToolName) == true {
            // The next call obtains current-run references; successful execution restores the normal tools.
            visibility.names = [LocalAgentChatToolProvider.workspaceSnapshotToolName]
        }
        return visibility
    }

    func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        var outcome: AgentToolOutcome
        if let required = visibility.requiredName, call.name != required {
            outcome = .failure("当前先完成待办调度，请调用 \(required)。")
        } else if call.name == LocalAgentChatToolProvider.agentSkillActivateToolName {
            outcome = try await open(call)
            if !outcome.isError { pluginTools.removeAll() }
        } else {
            outcome = try await registry.execute(call)
            if call.name == LocalAgentChatToolProvider.readMessagesToolName {
                // A bad page token needs a fresh first page, not a new team directory.
                let failure = outcome.isError ? HistoryReadFailure(outcome.content) : nil
                rejectedHistoryReads = failure == .conversation ? rejectedHistoryReads + 1 : 0
                if failure == .pagination || failure == .conflict, !didResetPage {
                    if let reset = try await recoverRepeatedPageError(call) { outcome = reset }
                } else {
                    failedPageQuery = nil
                }
            } else if call.name == LocalAgentChatToolProvider.workspaceSnapshotToolName, !outcome.isError {
                rejectedHistoryReads = 0
            }
            if hasPluginSearch, !outcome.isError {
                updatePluginTools(after: call, outcome: outcome)
            }
        }
        try await refresh()
        // Suppress only the next poll of a drained inbox. Any other operation
        // rebuilds visibility, and paginated or mandatory reads stay available.
        if call.name == LocalAgentChatToolProvider.inboxToolName, !outcome.isError,
           visibility.requiredName == nil, !outcome.madeProgress {
            visibility.names.removeAll { $0 == LocalAgentChatToolProvider.inboxToolName }
        }
        outcome.toolVisibility = visibility
        return outcome
    }

    /// Retry once from page one, retaining every filter and rechecking authorization.
    /// Never interpret a failed continuation as proof that all messages were read.
    private func recoverRepeatedPageError(_ call: AgentToolCall) async throws -> AgentToolOutcome? {
        var args = try LocalAgentChatToolProvider.arguments(call)
        args.removeValue(forKey: "cursor")
        args.removeValue(forKey: "before_message_ref")
        let page = try JSONSerialization.data(withJSONObject: args, options: .sortedKeys)
        guard page == failedPageQuery else {
            failedPageQuery = page
            return nil
        }
        didResetPage = true
        var request = call
        request.arguments = String(decoding: page, as: UTF8.self)
        var result = try await registry.execute(request)
        if !result.isError, var body = try JSONSerialization.jsonObject(with: Data(result.content.utf8)) as? [String: Any] {
            body["pagination_reset"] = "翻页失败，已按原查询重新读取第一页。如有更多记录，只使用本页的 next_cursor 继续。"
            let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
            result.content = String(decoding: data, as: UTF8.self)
        }
        return result
    }

    private func updatePluginTools(after call: AgentToolCall, outcome: AgentToolOutcome) {
        switch call.name {
        case Broker.searchToolName:
            let response = try? JSONDecoder().decode(NativeJSONValue.self, from: Data(outcome.content.utf8))
            pluginTools = response?.jsonObject?["matches"]?.jsonArray?.isEmpty == false
                ? [Broker.describeToolName] : []
        case Broker.describeToolName:
            let response = try? JSONDecoder().decode(NativeJSONValue.self, from: Data(outcome.content.utf8))
            if response?.jsonObject?["view"]?.jsonString == "tool" {
                pluginTools.formUnion([Broker.invokeToolName, Broker.SkillToolNames.agentGroupChat.activate])
            }
        case Broker.SkillToolNames.agentGroupChat.activate:
            pluginTools.insert(Broker.SkillToolNames.agentGroupChat.readResource)
        case LocalAgentChatToolProvider.sendMessageToolName:
            pluginTools.removeAll()
        default: break
        }
    }

    private func open(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let args = try LocalAgentChatToolProvider.arguments(call)
        let ref = try LocalAgentChatToolProvider.requiredString(args, key: "skill_ref")
        let requested = try LocalAgentChatToolProvider.optionalStringArray(args, key: "tool_names")
        let allowed = toolsBySkill[ref] ?? []
        guard requested.allSatisfy(allowed.contains) else {
            return .failure("只能打开目录中属于该能力的工具。")
        }
        let outcome = try await registry.execute(call)
        if !outcome.isError {
            let opening = requested.isEmpty && allowed.count == 1 ? allowed : requested
            try await activateRequiredSkills(for: opening)
            visibility.skillRef = ref
            visibility.openedNames = opening
            visibility.hasSkillResources = outcome.hasSkillResources == true
        }
        return outcome
    }

    private func activationCall(id: String, ref: String) throws -> AgentToolCall {
        let data = try JSONEncoder().encode(["skill_ref": ref])
        return .init(id: id, name: LocalAgentChatToolProvider.agentSkillActivateToolName,
                     arguments: String(decoding: data, as: UTF8.self))
    }

    private func activateRequiredSkills(for toolNames: [String]) async throws {
        for ref in Set(toolNames.flatMap { skillsByTool[$0] ?? [] }).sorted() {
            _ = try await chat.productSkills.activate(skillRef: ref)
        }
    }

    private func refresh() async throws {
        visibility.requiredName = nil
        var current = Set(Self.coreNames + visibility.openedNames)
        // Repeated bad references cannot be fixed by retrying the same read.
        // Offer a fresh directory before allowing another history request.
        if rejectedHistoryReads >= 2, current.contains(LocalAgentChatToolProvider.readMessagesToolName) {
            current.remove(LocalAgentChatToolProvider.readMessagesToolName)
            current.insert(LocalAgentChatToolProvider.workspaceSnapshotToolName)
        }
        if hasPluginSearch {
            current.insert(Broker.searchToolName)
            current.formUnion(pluginTools)
        }
        if visibility.hasSkillResources { current.insert(LocalAgentChatToolProvider.agentSkillReadResourceToolName) }
        if chat.context.selectedProjects == nil {
            let context = chat.context
            let start = LocalAgentChatToolProvider.todoStartNextToolName
            let reviews = LocalAgentChatToolProvider.teamAssetReviewListToolName
            let status = try await chat.store.agentTodoScheduleState(
                ownerUserID: context.ownerUserID, agentID: context.agentID
            )
            if status.readyTodo != nil {
                try await activateRequiredSkills(for: [start])
                if isReadyWakeup {
                    let read = await chat.managerInboxSession.completionReceipt().didRead
                    let required = read ? start : chat.inboxToolForRun
                    visibility.requiredName = required
                    visibility.names = [required]
                    return
                }
                current.insert(start)
            }
            if skillsByTool[reviews] != nil, let pending = try? await chat.store.listTeamAssetReviews(
                ownerUserID: context.ownerUserID, teamRoomID: nil, reviewerAgentID: context.agentID,
                status: .pending, limit: 1
            ), !pending.isEmpty, (try? await activateRequiredSkills(for: [reviews])) != nil {
                current.insert(reviews)
            }
        }
        visibility.names = registry.definitions.map(\.name).filter(current.contains)
    }
}
