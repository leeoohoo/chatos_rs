import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// The App owns the authorized catalog. The Worker receives a separate projection for model calls.
actor LocalAgentCommunicationToolDisclosure {
    static let coreNames = [
        LocalAgentChatToolProvider.inboxToolName,
        LocalAgentChatToolProvider.sendMessageToolName,
        LocalAgentChatToolProvider.createMediaToolName,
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
    private let index: CommunicationCapabilityIndex
    private let hasSearch: Bool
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
        self.index = .init(registry.definitions)
        self.hasSearch = registry.definitions.contains {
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
            return "- \(ref) · \(skill.description) · \(names.sorted().map(index.label).joined(separator: ", "))"
        }
        return """
        <!-- chatos-product-skill-router -->
        \(chat.prompt(.directory, values: ["inbox_tool": chat.inboxToolForRun]))
        \(lines.joined(separator: "\n"))
        """
    }

    func restore(refreshHistory: Bool = false) async throws -> AgentToolVisibility {
        // A handoff is a hint, never a grant. Rebuild every opened group from
        // the current run's catalog. Older checkpoints stored just one group.
        if visibility.containsPrivateNotes == true { await chat.managerInboxSession.markPrivate() }
        let saved = visibility.openedNames
        var refs = visibility.openedSkillRefs ?? []
        if let last = visibility.skillRef, !refs.contains(last) { refs.append(last) }
        visibility.skillRef = nil
        visibility.openedNames = []
        visibility.openedSkillRefs = []
        visibility.hasSkillResources = false
        for savedRef in refs {
            let ref = currentSkillRef(savedRef)
            guard let allowed = toolsBySkill[ref] else { continue }
            let call = try activationCall(id: "restore-visibility", ref: ref)
            let answer = try await registry.execute(call)
            guard !answer.isError else { continue }
            let names = saved.filter { allowed.contains($0) && index.tools[$0]?.unavailableReason == nil }
            try await activateRequiredSkills(for: names)
            remember(ref, names: names, resources: answer.hasSkillResources == true)
        }
        try await refresh()
        if refreshHistory, visibility.names.contains(LocalAgentChatToolProvider.readMessagesToolName),
           skillsByTool[LocalAgentChatToolProvider.readMessagesToolName]?.contains(where: {
               toolsBySkill[$0]?.contains(LocalAgentChatToolProvider.workspaceSnapshotToolName) == true
           }) == true {
            // The next call obtains current-run references; successful execution restores the normal tools.
            visibility.names = [LocalAgentChatToolProvider.workspaceSnapshotToolName]
        }
        return visibility
    }

    func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        var outcome: AgentToolOutcome
        if visibility.containsPrivateNotes == true, try await !permittedWithPrivateNotes(call) {
            outcome = .failure(chat.prompt(.feedbackPrivateNotes))
        } else if let required = visibility.requiredName, call.name != required {
            outcome = .failure(chat.prompt(.feedbackRequiredTool, values: ["tool": required]))
        } else if call.name == LocalAgentChatToolProvider.inboxToolName, chat.context.selectedProjects != nil,
                  !visibility.names.contains(call.name), await chat.managerInboxSession.completionReceipt().didRead {
            // A parallel batch can contain multiple reads of the same immutable delivery.
            outcome = AgentToolOutcome(#"{"conversations":[],"message_count":0,"has_more":false,"marked_read":false}"#,
                                       madeProgress: false)
        } else if call.name == LocalAgentChatToolProvider.agentSkillActivateToolName {
            outcome = try await open(call)
        } else {
            if hasSearch, call.name == Broker.invokeToolName {
                let capture = PluginChatImageCapture()
                outcome = try await PluginChatImageCapture.$current.withValue(capture) {
                    try await registry.execute(call)
                }
                outcome = await chat.withPluginImageReferences(outcome, originals: capture.images)
            } else {
                outcome = try await registry.execute(call)
            }
            if call.name == LocalAgentTaskTools.getTaskName, !outcome.isError,
               index.tools[call.name]?.providerID == ProductToolProviderID.agentTasks,
               let data = try? JSONDecoder().decode(NativeJSONValue.self, from: Data(outcome.content.utf8)),
               let facts = data.jsonObject {
                // A tool result can reveal an existing action, never authorize
                // or execute one. Ignore arbitrary names and free-form reports.
                let actions = [
                    (LocalAgentTaskTools.guideTaskName, facts["can_append_context"] == .bool(true)),
                    (LocalAgentTaskTools.retryTaskName, facts["retryable"] == .bool(true)),
                    (LocalAgentTaskTools.startTaskName, facts["follow_up_tool"] == .string(LocalAgentTaskTools.startTaskName))
                ]
                for (name, available) in actions where available {
                    guard let tool = index.tools[name], tool.unavailableReason == nil,
                          tool.providerID == ProductToolProviderID.agentTasks, tool.effect == .write,
                          tool.skillBindingID == ProductToolSkillBindingID.agentTasks,
                          let ref = skillsByTool[name]?.first else { continue }
                    try await activateRequiredSkills(for: [name])
                    remember(ref, names: [name], resources: false)
                }
            }
            if call.name == LocalAgentChatToolProvider.proposeMemberToolName, !outcome.isError {
                visibility.needsStaffVerification = true
            }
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
                visibility.needsStaffVerification = nil
            }
            if index.tools[call.name]?.providerID == ProductToolProviderID.notepad, !outcome.isError {
                visibility.containsPrivateNotes = true
                await chat.managerInboxSession.markPrivate()
                pluginTools.removeAll()
            }
            if hasSearch, !outcome.isError {
                if call.name == Broker.searchToolName {
                    outcome = try index.search(call, plugins: outcome, visible: visibility.names,
                                               skills: skills, bySkill: toolsBySkill)
                }
                updatePluginTools(after: call, outcome: outcome)
            }
        }
        try await refresh()
        // Give a rejected reference a chance to obtain fresh run-bound handles.
        if outcome.isError, visibility.requiredName == nil,
           outcome.content.contains(#""next_tool":"chat_read_inbox""#),
           !visibility.names.contains(chat.inboxToolForRun) {
            visibility.names.append(chat.inboxToolForRun)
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
            // Discovery of a different capability does not expire a live
            // broker handle. The broker still checks each invocation.
            if response?.jsonObject?["matches"]?.jsonArray?.isEmpty == false {
                pluginTools.insert(Broker.describeToolName)
            }
        case Broker.describeToolName:
            let response = try? JSONDecoder().decode(NativeJSONValue.self, from: Data(outcome.content.utf8))
            if response?.jsonObject?["view"]?.jsonString == "tool" {
                pluginTools.formUnion([Broker.invokeToolName, Broker.SkillToolNames.agentGroupChat.activate])
            }
        case Broker.SkillToolNames.agentGroupChat.activate:
            pluginTools.insert(Broker.SkillToolNames.agentGroupChat.readResource)
        default: break
        }
    }

    private func permittedWithPrivateNotes(_ call: AgentToolCall) async throws -> Bool {
        if call.name == LocalAgentChatToolProvider.sendMessageToolName {
            let args = try LocalAgentChatToolProvider.arguments(call)
            guard args["team_ref"] == nil, args["target_agent_ref"] == nil else { return false }
            if let ref = args["reply_to_message_ref"] as? String {
                return await chat.references.messageAuthority(reference: ref)?.roomID == chat.context.roomID
            }
            return true
        }
        return availableWithPrivateNotes(call.name)
    }

    private func availableWithPrivateNotes(_ name: String) -> Bool {
        guard name != LocalAgentChatToolProvider.createMediaToolName, let tool = index.tools[name] else { return false }
        return Self.coreNames.contains(name) || tool.providerID == ProductToolProviderID.notepad
            || (tool.effect == .readOnly && tool.providerID == ProductToolProviderID.localAgentChat)
            || (tool.effect == .readOnly && tool.providerID == ProductToolProviderID.agentTasks)
            || name == Broker.searchToolName
    }

    // A resumed private run retains the directory frozen into its original checkpoint.
    // Resolve the old name only when this registry actually provides private task tools.
    private func currentSkillRef(_ ref: String) -> String {
        guard ref == "product-skill:chatos-async-task-orchestration", skills[ref] == nil,
              let direct = skillsByTool[LocalAgentTaskTools.startTaskName]?.first else { return ref }
        return direct
    }

    private func open(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let args = try LocalAgentChatToolProvider.arguments(call)
        let requestedRef = try LocalAgentChatToolProvider.requiredString(args, key: "skill_ref")
        let ref = currentSkillRef(requestedRef)
        var seen = Set<String>()
        let requested = try LocalAgentChatToolProvider.optionalStringArray(args, key: "tool_names")
            .filter { seen.insert($0).inserted }
        let allowed = toolsBySkill[ref] ?? []
        guard requested.allSatisfy(allowed.contains) else {
            return .failure(chat.prompt(.feedbackSkillScope))
        }
        var opening = requested.isEmpty && allowed.count == 1 ? allowed : requested
        // Listing, locating and reading a project file share one read grant.
        // Only group these tools when the actual registered provider matches.
        if chat.context.messageTools.contains(.projectRead), !allowed.isEmpty,
           allowed.allSatisfy({ name in
               guard let tool = index.tools[name] else { return false }
               return LocalAgentDirectProjectTools.readToolNames.contains(name)
                   && tool.providerID == ProductToolProviderID.projectRead
                   && tool.skillBindingID == ProductToolSkillBindingID.projectRead
                   && tool.effect == .readOnly
           }) {
            opening = Array(Set(requested + allowed.filter { index.tools[$0]?.unavailableReason == nil })).sorted()
        }
        if let denied = opening.first(where: { index.tools[$0]?.unavailableReason != nil }) {
            return .failure(index.label(denied))
        }
        if visibility.containsPrivateNotes == true, !opening.allSatisfy(availableWithPrivateNotes) {
            return .failure(chat.prompt(.feedbackPrivateNotes))
        }
        if visibility.openedSkillRefs?.contains(ref) == true, !opening.isEmpty,
           opening.allSatisfy(visibility.openedNames.contains) {
            return AgentToolOutcome(#"{"activated":true,"already_open":true}"#, madeProgress: false)
        }
        let activation = ref == requestedRef ? call : try activationCall(id: call.id, ref: ref)
        let outcome = try await registry.execute(activation)
        if !outcome.isError {
            try await activateRequiredSkills(for: opening)
            remember(ref, names: opening, resources: outcome.hasSkillResources == true)
        }
        return outcome
    }

    private func remember(_ ref: String, names: [String], resources: Bool) {
        visibility.skillRef = ref
        var refs = visibility.openedSkillRefs ?? []
        if !refs.contains(ref) { refs.append(ref) }
        visibility.openedSkillRefs = refs
        visibility.openedNames = Array(Set(visibility.openedNames + names)).sorted()
        visibility.hasSkillResources = visibility.hasSkillResources || resources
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
        visibility.hasAttachmentDraft = await chat.references.hasAttachmentDraft
        var current = Set(Self.coreNames + visibility.openedNames)
        // Keep the staffing skill open, but replace creation with its read-only verification
        // step until a fresh snapshot succeeds. Calls already in a batch are deduped by the store.
        let create = LocalAgentChatToolProvider.proposeMemberToolName
        let snapshot = LocalAgentChatToolProvider.workspaceSnapshotToolName
        if visibility.needsStaffVerification == true || current.contains(create),
           let tool = index.tools[snapshot], tool.providerID == ProductToolProviderID.localAgentChat,
           tool.effect == .readOnly, tool.unavailableReason == nil {
            try await activateRequiredSkills(for: [snapshot])
            current.insert(snapshot)
            if visibility.needsStaffVerification == true { current.remove(create) }
        }
        // Repeated bad references cannot be fixed by retrying the same read.
        // Offer a fresh directory before allowing another history request.
        if rejectedHistoryReads >= 2, current.contains(LocalAgentChatToolProvider.readMessagesToolName) {
            current.remove(LocalAgentChatToolProvider.readMessagesToolName)
            current.insert(LocalAgentChatToolProvider.workspaceSnapshotToolName)
        }
        if hasSearch {
            current.insert(Broker.searchToolName)
            current.formUnion(pluginTools)
        }
        if visibility.hasSkillResources { current.insert(LocalAgentChatToolProvider.agentSkillReadResourceToolName) }
        if chat.context.messageTools.contains(.tasks) {
            // A manager can inspect a live receipt without opening a write tool.
            let lookup = LocalAgentTaskTools.getTaskName
            if let tool = index.tools[lookup], tool.providerID == ProductToolProviderID.agentTasks,
               tool.skillBindingID == ProductToolSkillBindingID.agentTasks,
               tool.effect == .readOnly, tool.unavailableReason == nil {
                try await activateRequiredSkills(for: [lookup])
                current.insert(lookup)
                if current.contains(LocalAgentTaskTools.startTaskName) {
                    for name in [LocalAgentTaskTools.cancelTaskName, LocalAgentTaskTools.guideTaskName] {
                        guard let action = index.tools[name], action.providerID == tool.providerID,
                              action.skillBindingID == tool.skillBindingID, action.effect == .write,
                              action.unavailableReason == nil else { continue }
                        current.insert(name)
                    }
                }
            }
        } else if chat.context.selectedProjects == nil {
            let context = chat.context
            let start = LocalAgentChatToolProvider.todoStartNextToolName
            let reviews = LocalAgentChatToolProvider.teamAssetReviewListToolName
            let status = try await chat.store.agentTodoScheduleState(
                ownerUserID: context.ownerUserID, agentID: context.agentID, projectIDs: context.projectFilter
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
        // Project deliveries use a frozen input set. A new message starts a
        // new delivery. Live task status is available via agent_project_get_task.
        if chat.context.selectedProjects != nil, await chat.managerInboxSession.completionReceipt().didRead {
            current.remove(chat.inboxToolForRun)
        }
        if visibility.containsPrivateNotes == true { current = current.filter(availableWithPrivateNotes) }
        visibility.names = registry.definitions.map(\.name).filter(current.contains)
    }
}
