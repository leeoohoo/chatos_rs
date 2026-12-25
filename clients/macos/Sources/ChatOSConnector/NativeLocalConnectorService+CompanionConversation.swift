import ChatOSCore
import Foundation

extension NativeLocalConnectorService {
    private static let companionMessageMaximumCharacters = 20_000

    func companionConversation(
        _ request: CompanionConversationRequest,
        ownerUserID: String
    ) async throws -> NativeJSONValue {
        let detail = try await requireCompanionConversationClient().snapshot(
            owner: ownerUserID, conversation: request.conversationID, includeCount: true
        )
        guard let count = detail.message_count else { throw NativeLocalAgentHostError.invalidResponse }
        let active = detail.active_turn
        return .object([
            "id": .string(detail.conversation.conversationID),
            "title": .string(detail.conversation.title),
            "status": .string(active?.status ?? "idle"),
            "message_count": .number(Double(count)),
            "updated_at": .string(Self.iso8601(detail.conversation.updatedAtUnixMs)),
        ])
    }

    func companionConversationHistory(
        _ request: CompanionConversationHistoryRequest,
        ownerUserID: String
    ) async throws -> NativeJSONValue {
        let page = try await requireCompanionConversationClient().history(
            ownerUserID: ownerUserID,
            conversationID: request.conversationID,
            beforeCursor: request.beforeCursor,
            limit: UInt32(min(100, max(1, request.limit ?? 40)))
        )
        // Host commits phone revisions with their user message.
        let items = page.messages.sorted { $0.ordinal < $1.ordinal }.map { message in
            var value: [String: NativeJSONValue] = [
                "id": .string(message.messageID),
                "role": .string(message.role),
                "content": .string(Self.conversationText(message.content)),
                "revision": .number(Double(page.conversation.version)),
                "sequence_no": .number(Double(message.ordinal)),
                "created_at": .string(Self.iso8601(message.createdAtUnixMs)),
            ]
            if let source = message.metadata.stringValue(for: "source") {
                value["message_source"] = .string(source)
            }
            // Read the Host callback first and keep flat metadata from older conversations.
            if let taskID = message.callbackTaskID
                ?? message.metadata.stringValue(for: "task_id") {
                value["message_mode"] = .string("local_task_callback")
                value["task_id"] = .string(taskID)
            }
            return NativeJSONValue.object(value)
        }
        var response: [String: NativeJSONValue] = [
            "items": .array(items),
            "has_more": .bool(page.nextBeforeCursor != nil),
            "snapshot_revision": .number(Double(page.conversation.version)),
        ]
        if let next = page.nextBeforeCursor {
            response["next_before"] = .string(next)
        }
        return .object(response)
    }

    func companionConversationState(
        _ request: CompanionConversationRequest,
        ownerUserID: String
    ) async throws -> NativeJSONValue {
        let detail = try await requireCompanionConversationClient().snapshot(
            owner: ownerUserID, conversation: request.conversationID
        )
        guard let active = detail.active_turn else { return .null }
        return .object([
            "turn_id": .string(active.turnID),
            "conversation_turn_id": .string(active.turnID),
            "status": .string(active.status),
            "active_in_runtime": .bool(true),
        ])
    }

    func sendCompanionConversationTurn(
        _ request: CompanionConversationTurnRequest,
        ownerUserID: String,
        guidance: Bool
    ) async throws -> NativeJSONValue {
        guard let service = companionConversationService else {
            throw NativeCompanionRelayError.localAgentRuntimeUnavailable
        }
        var command = ConversationSendCommand(
            sessionID: request.conversationID,
            turnID: request.turnID,
            content: request.content
        )
        command.companionMessageID = request.clientMessageID
        // Legacy requests can only recover a receipt. Never let a target
        // fall through to sendGuidance or sendNewTurn, even with an old Relay.
        if let target = request.reviewTaskID {
            command.companionReviewTaskID = target
            guard !target.isEmpty, request.clientMessageID != nil, state.user?.id == ownerUserID,
                  let existing = try await requireCompanionConversationClient().snapshot(
                    owner: ownerUserID, conversation: request.conversationID, messageID: command.localMessageID
                  ).message, state.user?.id == ownerUserID,
                  Self.matchesCompanionRetry(existing, command: command, guidance: guidance)
            else { throw NativeCompanionRelayError.legacyRevision }
            return .object(["accepted": .bool(true), "conversation_id": .string(request.conversationID),
                            "turn_id": .string(command.turnID), "user_message_id": .string(existing.messageID),
                            "message_id": .string(existing.messageID)])
        }
        guard state.user?.id == ownerUserID else { throw NativeCompanionRelayError.invalidContext }
        let acknowledgment: ConversationCommandAck
        do {
            acknowledgment = try await (guidance
                ? service.sendGuidance(command)
                : service.sendNewTurn(command))
        } catch {
            // Postgres rejects a second insert of the same user message atomically. If
            // the first receipt was lost, acknowledge only an exact persisted match.
            guard request.clientMessageID != nil, state.user?.id == ownerUserID,
                  let detail = try? await requireCompanionConversationClient().snapshot(
                    owner: ownerUserID, conversation: request.conversationID, messageID: command.localMessageID
                  ),
                  let existing = detail.message,
                  Self.matchesCompanionRetry(existing, command: command, guidance: guidance)
            else { throw error }
            acknowledgment = .init(accepted: true, turnID: command.turnID, userMessageID: existing.messageID)
        }
        var response: [String: NativeJSONValue] = [
            "accepted": .bool(acknowledgment.accepted),
            "conversation_id": .string(request.conversationID),
            "turn_id": .string(acknowledgment.turnID),
        ]
        if let messageID = acknowledgment.userMessageID {
            response["user_message_id"] = .string(messageID)
            response["message_id"] = .string(messageID)
        }
        return .object(response)
    }

    nonisolated static func matchesCompanionRetry(
        _ message: LocalAgentConversationMessageRecord, command: ConversationSendCommand, guidance: Bool
    ) -> Bool {
        command.companionMessageID != nil && message.messageID == command.localMessageID &&
            message.role == "user" && message.turnID == command.turnID &&
            message.conversationID == command.sessionID && message.content.conversationDisplayText == command.content &&
            message.metadata.stringValue(for: "companion_review_task_id") == command.companionReviewTaskID &&
            (message.metadata.stringValue(for: "source") == "native_guidance") == guidance
    }

    func companionMessageTasks(
        _ request: CompanionMessageTasksRequest,
        ownerUserID: String
    ) async throws -> NativeJSONValue {
        guard let service = companionMessageTaskService else {
            throw NativeCompanionRelayError.localAgentRuntimeUnavailable
        }
        let location = try await service.locateTaskMessage(
            owner: ownerUserID, conversation: request.conversationID, message: request.messageID
        )
        let lookup = MessageTaskLookup(
            sessionID: request.conversationID, turnID: location.turn_id,
            sourceUserMessageID: location.user_message_id
        )
        let read = try await service.readWorkspaceGraph(messageID: location.user_message_id, lookup: lookup)
        let selected = read.graph.nodes.map(\.task).filter {
            request.taskID == nil || $0.id == request.taskID
        }
        var tasks: [NativeJSONValue] = []
        for task in selected {
            try Task.checkCancellation()
            // Lists already contain the latest Run projection. Only expand
            // evidence for an explicitly selected task, reusing this graph.
            var detail = task
            if request.taskID != nil, let inspector = read.inspector {
                detail = try await inspector.fetchTask(
                    messageID: location.user_message_id, taskID: task.id, lookup: lookup
                )
            }
            let canRevise = location.is_project && !["cancelled", "superseded"].contains(detail.status ?? "")
            var value = Self.companionTask(detail, canRevise: false)
            if request.taskChangeV2 == true, canRevise, TaskChangeCommand.enabled,
               case var .object(fields) = value,
               let target = try? await service.deliverySnapshot(.init(
                owner_user_id: ownerUserID, task_id: task.id, source_message_id: location.user_message_id,
                conversation_id: request.conversationID
               )), target.state != "cancelled" {
                fields["can_request_revision"] = .bool(true)
                fields["revision"] = .object([
                    "source_message_id": .string(location.user_message_id),
                    "expected_task_version": .string(String(target.task_version)),
                    "expected_requirement_version": .string(String(target.requirement_version)),
                    "expected_review_id": .string(String(target.review_id)),
                    "can_dispatch": .bool(target.can_dispatch)
                ])
                value = .object(fields)
            }
            tasks.append(value)
        }
        return .object(["items": .array(tasks)])
    }

    func requireCompanionConversationClient() throws -> NativeLocalAgentConversationClient {
        guard let companionConversationClient else {
            throw NativeCompanionRelayError.localAgentRuntimeUnavailable
        }
        return companionConversationClient
    }

    nonisolated static func companionTask(_ task: MessageTask, canRevise: Bool = false) -> NativeJSONValue {
        var value: [String: NativeJSONValue] = [
            "id": .string(task.id),
            "can_request_revision": .bool(canRevise),
            "title": .string(task.title),
            "tags": .array(task.tags.map(NativeJSONValue.string)),
        ]
        value.set("description", task.description)
        value.set("objective", task.objective)
        value.set("status", task.status)
        value.set("result_summary", task.resultSummary)
        value.set("process_log", task.processLog)
        value.set("created_at", task.createdAt.map(iso8601))
        value.set("updated_at", task.updatedAt.map(iso8601))
        if let priority = task.priority { value["priority"] = .number(Double(priority)) }
        if let run = task.lastRun {
            var lastRun: [String: NativeJSONValue] = ["id": .string(run.id)]
            lastRun.set("status", run.status)
            lastRun.set("model_phase_status", run.modelPhaseStatus)
            lastRun.set("result_summary", run.resultSummary)
            lastRun.set("error_message", run.errorMessage)
            lastRun.set("started_at", run.startedAt.map(iso8601))
            lastRun.set("finished_at", run.finishedAt.map(iso8601))
            if let report = run.reportContent {
                lastRun["report"] = .object(["content": .string(report)])
            }
            value["last_run"] = .object(lastRun)
        }
        return .object(value)
    }

    nonisolated static func companionAskUserPrompt(
        _ prompt: AskUserPrompt
    ) -> NativeJSONValue {
        let fields = prompt.fields.map { field in
            NativeJSONValue.object([
                "key": .string(field.key),
                "label": .string(field.label),
                "description": field.description.map(NativeJSONValue.string) ?? .null,
                "placeholder": field.placeholder.map(NativeJSONValue.string) ?? .null,
                "default_value": .string(field.defaultValue),
                "required": .bool(field.isRequired),
                "multiline": .bool(field.isMultiline),
                "secret": .bool(field.isSecret),
            ])
        }
        let choice: NativeJSONValue = prompt.choice.map { choice in
            .object([
                "multiple": .bool(choice.allowsMultiple),
                "options": .array(choice.options.map { option in
                    .object([
                        "value": .string(option.value),
                        "label": .string(option.label),
                        "description": option.description.map(NativeJSONValue.string) ?? .null,
                    ])
                }),
                "default": .array(choice.defaultSelection.map(NativeJSONValue.string)),
                "min_selections": .number(Double(choice.minimumSelectionCount)),
                "max_selections": .number(Double(choice.maximumSelectionCount)),
            ])
        } ?? .null
        let timestamp = iso8601(prompt.updatedAt ?? prompt.createdAt ?? Date())
        return .object([
            "id": .string(prompt.id),
            "conversation_id": .string(prompt.sessionID),
            "conversation_turn_id": .string(prompt.turnID),
            "kind": .string(prompt.kind),
            "status": .string(prompt.status.rawValue),
            "prompt": .object([
                "title": .string(prompt.title),
                "message": .string(prompt.message),
                "allow_cancel": .bool(prompt.allowsCancel),
                "payload": .object(["fields": .array(fields), "choice": choice]),
            ]),
            "created_at": .string(iso8601(prompt.createdAt ?? Date())),
            "updated_at": .string(timestamp),
        ])
    }

    nonisolated static func askUserSelection(
        _ selection: CompanionAskUserSelection?
    ) -> AskUserSelection? {
        switch selection {
        case let .single(value): .single(value)
        case let .multiple(values): .multiple(values)
        case nil: nil
        }
    }

    nonisolated static func conversationText(_ value: LocalAgentJSONValue) -> String {
        let text = value.conversationDisplayText
        guard text.count > companionMessageMaximumCharacters else { return text }
        return String(text.prefix(companionMessageMaximumCharacters))
            + "\n\n…（内容过长，已在小程序中截断，请在桌面端查看完整内容）"
    }

    nonisolated static func iso8601(_ unixMilliseconds: Int64) -> String {
        iso8601(Date(timeIntervalSince1970: Double(unixMilliseconds) / 1_000))
    }

    nonisolated static func iso8601(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}

extension Dictionary where Key == String, Value == NativeJSONValue {
    mutating func set(_ key: String, _ value: String?) {
        if let value { self[key] = .string(value) }
    }
}

extension LocalAgentJSONValue {
    func stringValue(for key: String) -> String? {
        guard case let .object(values) = self,
              case let .string(value)? = values[key],
              !value.isEmpty else { return nil }
        return value
    }
}

extension NativeLocalAgentConversationClient {
    struct ConversationSnapshot: Decodable, Sendable {
        let conversation: LocalAgentConversationRecord
        let message_count: UInt64?
        let active_turn: LocalAgentConversationTurnRecord?
        let message: LocalAgentConversationMessageRecord?
    }

    func snapshot(owner: String, conversation: String, includeCount: Bool = false,
                  messageID: String? = nil) async throws -> ConversationSnapshot {
        struct Query: Encodable, Sendable {
            let type = "get_conversation_snapshot"
            let owner_user_id, conversation_id: String
            let include_message_count: Bool
            let message_id: String?
        }
        struct Response: Decodable, Sendable {
            let type: String
            let snapshot: ConversationSnapshot
        }
        let response: Response = try await host.request(Query(
            owner_user_id: owner, conversation_id: conversation,
            include_message_count: includeCount, message_id: messageID
        ))
        let result = response.snapshot
        guard response.type == "conversation_snapshot",
              result.conversation.ownerUserID == owner, result.conversation.conversationID == conversation,
              result.active_turn.map({ $0.conversationID == conversation && $0.status == "running" }) ?? true,
              result.message.map({ $0.conversationID == conversation && $0.messageID == messageID && $0.role == "user" }) ?? true
        else { throw NativeLocalAgentHostError.invalidResponse }
        return result
    }
}
