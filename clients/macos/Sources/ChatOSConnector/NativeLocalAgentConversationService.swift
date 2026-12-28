import ChatOSCore
import Foundation

public actor NativeLocalAgentConversationService:
    ConversationCommandServicing,
    ConversationRemoteServicing,
    ConversationRealtimeStreaming
{
    private struct Context: Sendable {
        let ownerUserID: String
        let capabilitiesByModelConfigRef: [String: LocalAgentCapabilityPolicySnapshot]
        let pluginInstallerCapabilitiesByModelConfigRef: [
            String: LocalAgentCapabilityPolicySnapshot
        ]
    }

    private let client: NativeLocalAgentConversationClient
    private let runtimeClient: NativeLocalAgentRuntimeClient
    private let eventHub: NativeLocalAgentEventHub
    private let attachmentVault: NativeLocalAgentAttachmentVault
    private let runtimeSettings: NativeLocalAgentConversationRuntimeSettingsService
    private let platformToolWorker: NativeLocalAgentPlatformToolWorker?
    private var context: Context?
    private var accountGeneration: UInt64 = 0

    public init(
        host: any LocalAgentHostClientServicing,
        attachmentRootURL: URL,
        runtimeSettings: NativeLocalAgentConversationRuntimeSettingsService,
        platformToolWorker: NativeLocalAgentPlatformToolWorker? = nil,
        eventHub: NativeLocalAgentEventHub? = nil
    ) {
        self.client = NativeLocalAgentConversationClient(host: host)
        self.runtimeClient = NativeLocalAgentRuntimeClient(host: host)
        self.eventHub = eventHub ?? NativeLocalAgentEventHub(host: host)
        self.attachmentVault = NativeLocalAgentAttachmentVault(rootURL: attachmentRootURL)
        self.runtimeSettings = runtimeSettings
        self.platformToolWorker = platformToolWorker
    }

    public func configure(
        ownerUserID: String,
        bootstrap: NativeLocalAgentBootstrapResult
    ) async throws {
        guard !bootstrap.modelSnapshots.isEmpty,
              bootstrap.capabilitySnapshot.ownerUserID == ownerUserID,
              bootstrap.modelSnapshots.allSatisfy({ snapshot in
                  bootstrap.capabilitySnapshot(forModelConfigRef: snapshot.modelConfigRef)?
                      .ownerUserID == ownerUserID
                      && bootstrap.pluginInstallerCapabilitySnapshot(
                          forModelConfigRef: snapshot.modelConfigRef
                      )?.ownerUserID == ownerUserID
              }) else {
            throw NativeLocalAgentConversationServiceError.notConfigured
        }
        if context?.ownerUserID != ownerUserID { accountGeneration &+= 1 }
        context = .init(
            ownerUserID: ownerUserID,
            capabilitiesByModelConfigRef: bootstrap.capabilitySnapshotsByModelConfigRef,
            pluginInstallerCapabilitiesByModelConfigRef:
                bootstrap.pluginInstallerCapabilitySnapshotsByModelConfigRef
        )
        await eventHub.configure(ownerUserID: ownerUserID)
    }

    public func reset() async {
        let owner = context?.ownerUserID
        accountGeneration &+= 1
        context = nil
        if let owner { await NativeDesignScoutBindings.shared.release(owner: owner) }
        await eventHub.reset()
    }

    public func sendNewTurn(
        _ command: ConversationSendCommand
    ) async throws -> ConversationCommandAck {
        let context = try requireContext()
        let runtimeSelection = try await runtimeSettings.resolveSelection(
            sessionID: command.sessionID
        )
        let conversation = try await ensureConversation(
            ownerUserID: context.ownerUserID,
            conversationID: command.sessionID
        )
        let isPluginInstallerConversation = Self.usesPluginInstallerCapability(
            for: conversation.conversation.resource
        )
        let agentIdentity = try Self.conversationAgentIdentity(
            for: conversation.conversation.resource
        )
        let capabilityMap = isPluginInstallerConversation
            ? context.pluginInstallerCapabilitiesByModelConfigRef
            : context.capabilitiesByModelConfigRef
        guard let capability = capabilityMap[runtimeSelection.modelSnapshot.modelConfigRef] else {
            throw NativeLocalAgentConversationServiceError.notConfigured
        }
        let messageID = command.localMessageID
        let attachments = try await attachmentVault.authorizeInWorker(
            command.attachments,
            ownerUserID: context.ownerUserID,
            conversationID: command.sessionID
        )
        var messageMetadata: [String: LocalAgentJSONValue] = [
            "source": .string(
                isPluginInstallerConversation
                    ? "native_plugin_installer_chat"
                    : "native_main_chat"
            ),
            "prompt_language": .string(ChatOSLanguage.promptLanguage(for: context.ownerUserID).rawValue),
            "reasoning_enabled": .bool(command.reasoningEnabled ?? false),
            "agent_id": .string(agentIdentity.id),
        ]
        if let taskID = command.companionReviewTaskID {
            messageMetadata["companion_review_task_id"] = .string(taskID)
        }
        if let name = agentIdentity.name {
            messageMetadata["agent_name"] = .string(name)
        }
        if conversation.conversation.resource?.kind == .project {
            let projectName = conversation.conversation.title.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if !projectName.isEmpty {
                messageMetadata["project_name"] = .string(projectName)
            }
        }
        if let selection = command.explicitCapabilitySelection {
            var explicitSelection: [String: LocalAgentJSONValue] = [
                "kind": .string(selection.kind.rawValue),
                "display_name": .string(selection.displayName),
            ]
            if let pluginKey = selection.pluginKey {
                explicitSelection["plugin_key"] = .string(pluginKey)
            }
            if let componentKey = selection.componentKey {
                explicitSelection["component_key"] = .string(componentKey)
            }
            messageMetadata["explicit_capability_selection"] = .object(explicitSelection)
        }
        let runID = "run_\(UUID().uuidString.lowercased())"
        let project = conversation.conversation.resource.flatMap { $0.kind == .project ? $0.resourceID : nil }
        let designBindingKey = project.map {
            NativeDesignScoutBindings.Key(owner: context.ownerUserID, project: $0, run: runID)
        }
        if let selection = command.pluginDesignSelection {
            guard selection.isValid,
                  command.explicitCapabilitySelection?.pluginKey == NativeDesignScoutIdentity.marketplaceKey,
                  command.explicitCapabilitySelection?.componentKey == NativeDesignScoutIdentity.componentKey,
                  let designBindingKey else {
                throw NativeLocalAgentConversationServiceError.notConfigured
            }
            await NativeDesignScoutBindings.shared.set(selection, for: designBindingKey)
        }
        if let designBindingKey,
           command.explicitCapabilitySelection?.pluginKey == NativeDesignScoutIdentity.marketplaceKey {
            let scoped = command.explicitCapabilitySelection?.componentKey == NativeDesignScoutIdentity.componentKey
            await NativeDesignScoutBindings.shared.setAssets(.init(
                attachments: attachments, vault: attachmentVault, client: client,
                owner: context.ownerUserID, conversation: command.sessionID,
                historyScope: scoped ? .init(key: designBindingKey, turnID: command.turnID, messageID: messageID) : nil
            ), for: designBindingKey)
        }
        let request = LocalAgentConversationTurnStartInput(
            ownerUserID: context.ownerUserID,
            conversationID: command.sessionID,
            expectedConversationVersion: conversation.conversation.version,
            turnID: command.turnID,
            messageID: messageID,
            runID: runID,
            message: command.content,
            messageMetadata: .object(messageMetadata),
            attachments: attachments,
            modelConfigRef: runtimeSelection.modelSnapshot.modelConfigRef,
            modelConfigRevision: runtimeSelection.modelSnapshot.modelConfigRevision,
            capabilityPolicyRevision: capability.capabilityPolicyRevision
        )
        let result: LocalAgentConversationTurnMutation
        do {
            result = try await client.startTurn(request)
        } catch {
            if designBindingKey != nil { await NativeDesignScoutBindings.shared.release(runID: runID) }
            throw error
        }
        await platformToolWorker?.wake()
        return .init(
            accepted: true,
            turnID: result.turn.turnID,
            userMessageID: result.message?.messageID ?? messageID
        )
    }

    static func usesPluginInstallerCapability(
        for resource: LocalAgentConversationResourceBinding?
    ) -> Bool {
        resource == .init(
            kind: .contact,
            resourceID: WorkspaceSystemContact.pluginInstallerID
        )
    }

    static func conversationAgentIdentity(
        for resource: LocalAgentConversationResourceBinding?
    ) throws -> (id: String, name: String?) {
        guard let resource else {
            throw NativeLocalAgentConversationServiceError.missingAgentIdentity
        }
        switch resource.kind {
        case .project:
            return (
                NativeLocalAgentWorkspaceService.mainContact.agentID,
                NativeLocalAgentWorkspaceService.mainContact.name
            )
        case .contact:
            if resource.resourceID == NativeLocalAgentWorkspaceService.mainContact.id {
                return (
                    NativeLocalAgentWorkspaceService.mainContact.agentID,
                    NativeLocalAgentWorkspaceService.mainContact.name
                )
            }
            if resource.resourceID == NativeLocalAgentWorkspaceService.pluginInstallerContact.id {
                return (
                    NativeLocalAgentWorkspaceService.pluginInstallerContact.agentID,
                    NativeLocalAgentWorkspaceService.pluginInstallerContact.name
                )
            }
            throw NativeLocalAgentConversationServiceError.missingAgentIdentity
        }
    }

    public func sendGuidance(
        _ command: ConversationSendCommand
    ) async throws -> ConversationCommandAck {
        let context = try requireContext()
        let detail = try await client.context(
            ownerUserID: context.ownerUserID,
            conversationID: command.sessionID
        )
        guard detail.turns.contains(where: {
            $0.turnID == command.turnID && $0.status == "running"
        }) else {
            throw ConversationCommandError.guidanceTargetInactive
        }
        let messageID = command.localMessageID
        let attachments = try await attachmentVault.authorizeInWorker(
            command.attachments,
            ownerUserID: context.ownerUserID,
            conversationID: command.sessionID
        )
        var metadata: [String: LocalAgentJSONValue] = ["source": .string("native_guidance")]
        if let taskID = command.companionReviewTaskID { metadata["companion_review_task_id"] = .string(taskID) }
        let result = try await client.guideTurn(.init(
            ownerUserID: context.ownerUserID,
            conversationID: command.sessionID,
            expectedConversationVersion: detail.conversation.version,
            turnID: command.turnID,
            expectedRunVersion: nil,
            messageID: messageID,
            message: command.content,
            messageMetadata: .object(metadata),
            attachments: attachments
        ))
        await platformToolWorker?.wake()
        return .init(
            accepted: true,
            turnID: result.turn.turnID,
            userMessageID: result.message?.messageID ?? messageID
        )
    }

    public func stopTurn(conversationID: String, turnID: String?) async throws {
        let context = try requireContext()
        let detail = try await client.context(
            ownerUserID: context.ownerUserID,
            conversationID: conversationID
        )
        let target: LocalAgentConversationTurnRecord?
        if let turnID {
            // A stale pet card must never cancel a different, newer Turn.
            target = detail.turns.first(where: { $0.turnID == turnID })
        } else {
            target = detail.turns.last(where: { $0.status == "running" })
        }
        guard let target else { return }
        var expectedRunVersion: UInt64?
        if target.status != "running" {
            // NeedsReview reconciles the visible Turn to failed, while its Run
            // remains cancellable. Match the Host's reviewed-Turn action gate.
            guard target.status == "failed" else { return }
            let run = try await runtimeClient.run(
                ownerUserID: context.ownerUserID,
                runID: target.runID
            )
            guard run.status == "needs_review" else { return }
            guard run.ownerEntityType == "conversation_turn",
                  run.ownerEntityID == target.turnID else {
                throw NativeLocalAgentHostError.invalidResponse
            }
            expectedRunVersion = run.version
        }
        _ = try await client.cancelTurn(
            ownerUserID: context.ownerUserID,
            conversationID: conversationID,
            expectedConversationVersion: detail.conversation.version,
            turnID: target.turnID,
            expectedRunVersion: expectedRunVersion,
            reason: "user requested stop"
        )
    }

    public func fetchHistory(_ query: ConversationHistoryQuery) async throws -> HistoryPage {
        let context = try requireContext()
        let generation = accountGeneration
        let before = query.before
        let page: LocalAgentConversationHistoryPage
        do {
            page = try await client.history(
                ownerUserID: context.ownerUserID,
                conversationID: query.sessionID,
                beforeCursor: before,
                limit: UInt32(max(1, min(100, query.limit))),
                localTurnIDs: query.localTurnIDs
            )
        } catch let error as NativeLocalAgentHostError {
            guard generation == accountGeneration else { throw CancellationError() }
            if Self.isNotFound(error) {
                guard query.localTurnIDs == nil else { throw ConversationHistoryRefreshError.notFound }
                _ = try await client.create(
                    ownerUserID: context.ownerUserID,
                    conversationID: query.sessionID,
                    title: "Conversation"
                )
                page = try await client.history(
                    ownerUserID: context.ownerUserID,
                    conversationID: query.sessionID,
                    beforeCursor: before,
                    limit: UInt32(max(1, min(100, query.limit)))
                )
            } else {
                throw error
            }
        }
        guard generation == accountGeneration else { throw CancellationError() }
        return HistoryPage(
            turns: mapTurns(page),
            olderCursor: page.nextBeforeCursor,
            hasOlder: page.nextBeforeCursor != nil,
            snapshotRevision: Int64(clamping: page.conversation.version),
            requestGeneration: query.requestGeneration,
            unavailableTurnIDs: page.unavailableTurnIDs ?? [],
            pendingTurnIDs: page.pendingTurnIDs
        )
    }

    public func issueWebSocketTicket() async throws -> String {
        throw NativeLocalAgentConversationServiceError.realtimeUnavailable
    }

    public func events(
        sessionID: String
    ) async -> AsyncThrowingStream<ConversationRealtimeSignal, Error> {
        guard let context else {
            return AsyncThrowingStream { continuation in
                continuation.finish(
                    throwing: NativeLocalAgentConversationServiceError.notConfigured
                )
            }
        }
        let client = client
        let updates = await eventHub.updates()
        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let observation = Task {
                var observedVersion: UInt64?
                var observedRunIDs: Set<String> = []
                let reconciliation = Self.reconcileSignal(sessionID: sessionID)
                func publish(_ signal: ConversationRealtimeSignal) {
                    if case .dropped = continuation.yield(signal) {
                        continuation.yield(reconciliation)
                    }
                }

                for await update in updates {
                    guard !Task.isCancelled else { break }
                    guard update.ownerUserID == context.ownerUserID else { continue }
                    var matchingEvents: [LocalAgentEventRecord] = []
                    if case let .events(events) = update.kind {
                        matchingEvents = events.filter {
                            observedRunIDs.contains($0.runID)
                                || Self.routingValue("conversation_id", in: $0) == sessionID
                        }
                        guard !matchingEvents.isEmpty else { continue }
                        for signal in Self.askUserPromptSignals(matchingEvents, conversationID: sessionID) {
                            publish(signal)
                        }
                        if let signal = Self.memoryTranscriptSyncSignal(matchingEvents, conversationID: sessionID) {
                            publish(signal)
                        }

                        if let signal = Self.taskGraphSignal(matchingEvents, conversationID: sessionID) {
                            publish(signal)
                        }
                        if let page = Self.projectedHistoryUpdate(
                            matchingEvents, conversationID: sessionID, observedVersion: observedVersion
                        ) {
                            observedVersion = page.version
                            if let signal = page.signal { publish(signal) }
                            continue
                        }

                        // Compatibility with v53 Hosts predating versioned routing.
                        let writebacks = matchingEvents.filter(Self.isConversationWriteback)
                        if let signal = Self.localHistorySignal(writebacks, conversationID: sessionID) {
                            publish(signal)
                        }

                        matchingEvents.removeAll {
                            Self.isConversationWriteback($0)
                                || Self.conversationChange($0) == "transcript"
                                || (Self.conversationChange($0) == "other"
                                    && Self.taskTurnID($0, conversationID: sessionID) != nil)
                        }
                        guard !matchingEvents.isEmpty else { continue }
                    }

                    do {
                        let detail = try await client.context(
                            ownerUserID: context.ownerUserID,
                            conversationID: sessionID,
                            headerOnly: true
                        )
                        observedRunIDs = Set(detail.turns.map(\.runID))
                        let version = detail.conversation.version
                        if matchingEvents.isEmpty {
                            // Subscription startup and event-cursor recovery both need catch-up.
                            observedVersion = version
                            publish(Self.reconcileSignal(sessionID: sessionID, detail: detail))
                        } else if observedVersion != version {
                            observedVersion = version
                            // The version can include commits from later event pages.
                            // Reconcile the local timeline when the changed Turns are unknown.
                            publish(.init(
                                eventID: "local-\(sessionID)-\(version)",
                                eventSequence: Int64(clamping: version),
                                sessionID: sessionID,
                                turnID: nil,
                                kind: .reconcile,
                                eventName: "local_conversation_changed",
                                timestamp: Self.timestamp(
                                    unixMilliseconds: detail.conversation.updatedAtUnixMs
                                ),
                                localHistoryTurnIDs: []
                            ))
                        }
                    } catch let error as NativeLocalAgentHostError where Self.isNotFound(error) {
                        // The conversation can be created after its view becomes active.
                        continue
                    } catch is CancellationError {
                        break
                    } catch {
                        continuation.finish(throwing: error)
                        return
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in observation.cancel() }
        }
    }

    private static func reconcileSignal(
        sessionID: String,
        detail: LocalAgentConversationDetail? = nil
    ) -> ConversationRealtimeSignal {
        .init(
            eventID: "local-reconcile-\(sessionID)",
            eventSequence: Int64(clamping: detail?.conversation.version ?? 0),
            sessionID: sessionID,
            turnID: nil,
            kind: .reconcile,
            eventName: "local_conversation_reconcile",
            timestamp: detail.map { timestamp(unixMilliseconds: $0.conversation.updatedAtUnixMs) }
                ?? ISO8601DateFormatter().string(from: Date()),
            localHistoryTurnIDs: []
        )
    }

    private func ensureConversation(
        ownerUserID: String,
        conversationID: String
    ) async throws -> LocalAgentConversationDetail {
        do {
            return try await client.context(
                ownerUserID: ownerUserID,
                conversationID: conversationID,
                headerOnly: true
            )
        } catch let error as NativeLocalAgentHostError {
            guard case let .hostError(code, _, _) = error, code == "not_found" else {
                throw error
            }
            return try await client.create(
                ownerUserID: ownerUserID,
                conversationID: conversationID,
                title: "Conversation"
            )
        }
    }

    private func requireContext() throws -> Context {
        guard let context else {
            throw NativeLocalAgentConversationServiceError.notConfigured
        }
        return context
    }

    private static func isNotFound(_ error: NativeLocalAgentHostError) -> Bool {
        if case let .hostError(code, _, _) = error {
            return code == "not_found"
        }
        return false
    }

    static func conversationChange(_ event: LocalAgentEventRecord) -> String? {
        if let change = routingValue("conversation_change", in: event) { return change }
        // Older v53 hosts have no routing hint. Keep prompt and transcript
        // notifications and conservatively reconcile turn-scoped updates.
        if event.eventType == "user_input_requested" { return "prompt" }
        if event.eventType == "memory_transcript_record_synced" { return "transcript" }
        return routingValue("turn_id", in: event) == nil ? nil : "writeback"
    }

    private static func isConversationWriteback(_ event: LocalAgentEventRecord) -> Bool {
        conversationChange(event) == "writeback"
    }

    static func routingValue(_ key: String, in event: LocalAgentEventRecord) -> String? {
        guard case let .object(payload)? = event.payload,
              case let .string(value)? = payload[key] else { return nil }
        return value
    }

    static func eventsAffectConversation(
        _ events: [LocalAgentEventRecord],
        conversationID: String,
        knownRunIDs: Set<String>
    ) -> Bool {
        events.contains {
            knownRunIDs.contains($0.runID) || routingValue("conversation_id", in: $0) == conversationID
        }
    }

    private static func taskTurnID(_ event: LocalAgentEventRecord, conversationID: String) -> String? {
        guard routingValue("conversation_id", in: event) == conversationID,
              let turn = routingValue("task_turn_id", in: event)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !turn.isEmpty else { return nil }
        return turn
    }

    static func taskGraphSignal(
        _ events: [LocalAgentEventRecord],
        conversationID: String
    ) -> ConversationRealtimeSignal? {
        var turns = Set<String>()
        var last: LocalAgentEventRecord?
        for event in events {
            guard let turn = taskTurnID(event, conversationID: conversationID) else { continue }
            turns.insert(turn)
            last = event
        }
        guard let last else { return nil }
        return .init(
            eventID: last.eventID, eventSequence: last.cursor, sessionID: conversationID,
            turnID: nil, kind: .updated, eventName: last.eventType,
            timestamp: timestamp(unixMilliseconds: last.createdAtUnixMs),
            taskGraphTurnIDs: turns
        )
    }

    static func askUserPromptSignals(
        _ events: [LocalAgentEventRecord],
        conversationID: String
    ) -> [ConversationRealtimeSignal] {
        events.compactMap { event in
            guard conversationChange(event) == "prompt",
                  case let .object(payload)? = event.payload,
                  case let .string(eventConversationID)? = payload["conversation_id"],
                  eventConversationID == conversationID else { return nil }
            let turnID: String? = if case let .string(value)? = payload["turn_id"] {
                value
            } else {
                nil
            }
            return ConversationRealtimeSignal(
                eventID: event.eventID,
                eventSequence: event.cursor,
                sessionID: conversationID,
                turnID: turnID,
                kind: .updated,
                eventName: event.eventType,
                timestamp: timestamp(unixMilliseconds: event.createdAtUnixMs),
                askUserPromptUpdate: AskUserPromptRealtimeUpdate(
                    promptID: "local-ask:\(event.runID)",
                    sessionID: conversationID,
                    turnID: turnID,
                    action: "created",
                    status: .pending
                )
            )
        }
    }

    static func memoryTranscriptSyncSignal(
        _ events: [LocalAgentEventRecord],
        conversationID: String
    ) -> ConversationRealtimeSignal? {
        guard let event = events.last(where: { event in
            guard conversationChange(event) == "transcript",
                  case let .object(payload)? = event.payload,
                  case let .string(eventConversationID)? = payload["conversation_id"] else {
                return false
            }
            return eventConversationID == conversationID
        }) else { return nil }
        return ConversationRealtimeSignal(
            eventID: event.eventID,
            eventSequence: event.cursor,
            sessionID: conversationID,
            turnID: nil,
            kind: .reconcile,
            eventName: event.eventType,
            timestamp: timestamp(unixMilliseconds: event.createdAtUnixMs)
        )
    }

    static func timestamp(unixMilliseconds: Int64) -> String {
        ISO8601DateFormatter().string(
            from: Date(timeIntervalSince1970: Double(unixMilliseconds) / 1_000)
        )
    }

    func mapTurns(_ page: LocalAgentConversationHistoryPage) -> [ConversationTurn] {
        let messagesByTurn = Dictionary(grouping: page.messages, by: \.turnID)
        let attachmentsByMessage = Dictionary(grouping: page.attachments, by: \.messageID)
        let repliesByTurn = Self.projectedRepliesByTurn(page)
        return page.turns.compactMap { turn in
            let messages = (messagesByTurn[turn.turnID] ?? []).sorted { $0.ordinal < $1.ordinal }
            let user = messages.first(where: { $0.role == "user" })
            let additionalUsers = messages.filter { $0.role == "user" }.dropFirst().map { message in
                mapMessage(
                    message,
                    fallbackID: message.messageID,
                    attachments: attachmentsByMessage[message.messageID] ?? [],
                    ownerUserID: page.conversation.ownerUserID,
                    conversationID: turn.conversationID
                )
            }
            let userMessage = mapMessage(
                user,
                fallbackID: turn.userMessageID,
                attachments: attachmentsByMessage[turn.userMessageID] ?? [],
                ownerUserID: page.conversation.ownerUserID,
                conversationID: turn.conversationID
            )
            let projected = repliesByTurn.map { $0[turn.turnID] ?? [] }
                ?? Self.legacyReplies(messages, sourceUserMessageID: turn.userMessageID)
            let mappedReplies = projected.map { item in
                ConversationAssistantReply(
                    message: mapMessage(
                        item.record,
                        fallbackID: item.reply.messageID,
                        attachments: attachmentsByMessage[item.record.messageID] ?? [],
                        ownerUserID: page.conversation.ownerUserID,
                        conversationID: turn.conversationID,
                        projectedText: item.reply.text
                    ),
                    taskCallback: item.reply.taskCallback,
                    replacementKey: item.replacementKey,
                    planReviewSurveyID: item.record.planReviewSurveyID,
                    requirementActionID: item.record.requirementActionID
                )
            }
            let replies = repliesByTurn == nil ? Self.orderedConversationReplies(mappedReplies) : mappedReplies
            let finalReplies = replies.filter { $0.taskCallback == nil }
            let status = mapStatus(turn.status)
            return ConversationTurn(
                id: turn.turnID,
                sessionID: turn.conversationID,
                sequence: Int64(clamping: userMessage.storageOrdinal ?? 0),
                revision: Int64(clamping: page.conversation.version),
                userMessage: userMessage,
                additionalUserMessages: additionalUsers,
                processEvents: [TurnProcessEvent(
                    id: "local-process:\(turn.runID):\(turn.updatedAtUnixMs)",
                    title: processTitle(status),
                    status: status
                )],
                finalAssistantMessage: finalReplies.last?.message,
                assistantReplies: replies,
                messageTaskLookup: MessageTaskLookup(
                    sessionID: turn.conversationID,
                    turnID: turn.turnID,
                    sourceUserMessageID: userMessage.id
                ),
                isTaskGraphAvailable: true,
                hasStoredTaskGraph: page.taskGraphTurnIDs?.contains(turn.turnID),
                hasActiveTaskGraph: page.activeTaskTurnIDs?.contains(turn.turnID),
                status: status,
                startedAt: Date(timeIntervalSince1970: Double(turn.createdAtUnixMs) / 1_000),
                completedAt: status == .streaming ? nil
                    : Date(timeIntervalSince1970: Double(turn.updatedAtUnixMs) / 1_000)
            )
        }
    }

    private func mapMessage(
        _ message: LocalAgentConversationMessageRecord?,
        fallbackID: String,
        attachments: [LocalAgentConversationAttachmentRecord],
        ownerUserID: String,
        conversationID: String,
        projectedText: String? = nil
    ) -> ChatMessage {
        ChatMessage(
            id: projectedText == nil ? (message?.messageID ?? fallbackID) : fallbackID,
            role: message?.role == "assistant" ? .assistant : .user,
            text: projectedText ?? message?.content.conversationDisplayText ?? "",
            createdAt: Date(
                timeIntervalSince1970: Double(message?.createdAtUnixMs ?? 0) / 1_000
            ),
            attachments: attachments.map {
                ConversationAttachmentReference(
                    id: $0.attachmentID,
                    name: $0.displayName,
                    mimeType: $0.mediaType,
                    size: Int(clamping: $0.byteSize),
                    kind: $0.mediaType.hasPrefix("image/") ? .image : .file,
                    sha256: $0.sha256,
                    localURL: try? attachmentVault.previewURL(
                        $0,
                        ownerUserID: ownerUserID,
                        conversationID: conversationID
                    )
                )
            },
            storageOrdinal: message?.timelineOrdinal
        )
    }

    private func mapStatus(_ value: String) -> TurnStatus {
        switch value {
        case "running": .streaming
        case "succeeded": .completed
        case "cancelled": .cancelled
        default: .failed
        }
    }

    private func processTitle(_ status: TurnStatus) -> String {
        switch status {
        case .queued: "执行等待中"
        case .streaming: "执行进行中"
        case .completed: "执行已完成"
        case .failed: "执行失败"
        case .cancelled: "执行已取消"
        }
    }
}

public enum NativeLocalAgentConversationServiceError: LocalizedError {
    case notConfigured
    case missingAgentIdentity
    case invalidCursor
    case realtimeUnavailable

    public var errorDescription: String? {
        switch self {
        case .notConfigured: "Local Agent conversation service is not configured."
        case .missingAgentIdentity: "Local Agent conversation is missing its Agent identity."
        case .invalidCursor: "Local Agent conversation history cursor is invalid."
        case .realtimeUnavailable: "Local Agent realtime uses local refresh, not WebSocket tickets."
        }
    }
}
