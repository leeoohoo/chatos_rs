import ChatOSCore
import Foundation

public struct LocalAgentConversationRecord: Decodable, Sendable, Equatable {
    public let conversationID: String
    public let ownerUserID: String
    public let title: String
    public let resource: LocalAgentConversationResourceBinding?
    public let version: UInt64
    public let createdAtUnixMs: Int64
    public let updatedAtUnixMs: Int64

    private enum CodingKeys: String, CodingKey {
        case conversationID = "conversation_id"
        case ownerUserID = "owner_user_id"
        case title, resource, version
        case createdAtUnixMs = "created_at_unix_ms"
        case updatedAtUnixMs = "updated_at_unix_ms"
    }
}

public struct LocalAgentConversationResourceBinding: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case contact
        case project
    }

    public let kind: Kind
    public let resourceID: String

    public init(kind: Kind, resourceID: String) {
        self.kind = kind
        self.resourceID = resourceID
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case resourceID = "resource_id"
    }
}

public struct LocalAgentConversationTurnRecord: Decodable, Sendable, Equatable {
    public let turnID: String
    public let conversationID: String
    public let userMessageID: String
    public let runID: String
    public let status: String
    public let createdAtUnixMs: Int64
    public let updatedAtUnixMs: Int64

    private enum CodingKeys: String, CodingKey {
        case turnID = "turn_id"
        case conversationID = "conversation_id"
        case userMessageID = "user_message_id"
        case runID = "run_id"
        case status
        case createdAtUnixMs = "created_at_unix_ms"
        case updatedAtUnixMs = "updated_at_unix_ms"
    }
}

public enum LocalAgentJSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([LocalAgentJSONValue])
    case object([String: LocalAgentJSONValue])

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let decoded = try? value.decode(Bool.self) { self = .bool(decoded) }
        else if let decoded = try? value.decode(Double.self) { self = .number(decoded) }
        else if let decoded = try? value.decode(String.self) { self = .string(decoded) }
        else if let decoded = try? value.decode([LocalAgentJSONValue].self) { self = .array(decoded) }
        else { self = .object(try value.decode([String: LocalAgentJSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case let .bool(decoded): try value.encode(decoded)
        case let .number(decoded): try value.encode(decoded)
        case let .string(decoded): try value.encode(decoded)
        case let .array(decoded): try value.encode(decoded)
        case let .object(decoded): try value.encode(decoded)
        }
    }
}

extension LocalAgentJSONValue {
    var conversationDisplayText: String {
        Self.displayText(from: self)
    }

    private static func displayText(from value: LocalAgentJSONValue) -> String {
        switch value {
        case .null:
            return ""
        case let .bool(value):
            return String(value)
        case let .number(value):
            return String(value)
        case let .string(value):
            return value
        case let .array(values):
            return values.map(displayText).filter { !$0.isEmpty }.joined(separator: "\n")
        case let .object(values):
            if case .string("requirement_survey_status")? = values["type"],
               let title = values["survey_title"]?.trimmedString {
                if values["status"] == .string("plan_waiting") || values["status"] == .string("plan_confirmed") {
                    let version: String
                    if case let .number(rawRevision)? = values["plan_revision"],
                       let revision = UInt64(exactly: rawRevision) {
                        version = "第 \(revision) 版"
                    } else {
                        version = ""
                    }
                    if values["status"] == .string("plan_waiting") {
                        return "方案\(version)待你确认：\(title)。请审阅并确认本版方案。"
                    }
                    return "方案\(version)已确认：\(title)。"
                }
                if values["status"] == .string("resolved") {
                    return "需求调研已提交：\(title)。将根据你的回答整理需求与后续方案。"
                }
                if values["status"] == .string("cancelled") {
                    return "需求调研已取消：\(title)。本轮不再等待填写。"
                }
                return "已发起需求调研：\(title)。请在此填写并提交，帮助我了解你的目标和想法。"
            }
            if case .string("task_graph_terminal")? = values["type"],
               let delivery = values["delivery_text"]?.trimmedString {
                return delivery
            }
            if case .string("task_graph_terminal")? = values["type"],
               let summaryValue = values["summary"] {
                let summary = displayText(from: summaryValue)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !summary.isEmpty { return summary }
            }
            if case .string("task_graph_terminal")? = values["type"],
               case let .array(tasks)? = values["tasks"] {
                return taskGraphText(tasks)
            }
            return firstNonemptyText(in: values)
        }
    }

    private static func firstNonemptyText(
        in values: [String: LocalAgentJSONValue]
    ) -> String {
        for key in ["text", "content", "report", "answer", "error", "message"] {
            guard let value = values[key] else { continue }
            let text = displayText(from: value)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return key == "error" ? ModelFailureSummary.detail(text) : text }
        }
        return ""
    }

    private static func taskGraphText(_ tasks: [LocalAgentJSONValue]) -> String {
        let rendered = tasks.compactMap { task -> (title: String, body: String)? in
            guard case let .object(values) = task else { return nil }
            let title = values["title"].map(displayText) ?? ""
            let status = values["status"].map(displayText) ?? ""
            let body = values["terminal_outcome"].map(displayText) ?? ""
            let fallback = [title, status].filter { !$0.isEmpty }.joined(separator: ": ")
            return (title, body.isEmpty ? fallback : body)
        }
        if rendered.count == 1 { return rendered[0].body }
        return rendered.map { item in
            item.title.isEmpty ? item.body : "### \(item.title)\n\n\(item.body)"
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n\n")
    }
}

public struct LocalAgentConversationMessageRecord: Decodable, Sendable, Equatable {
    public let messageID: String
    public let conversationID: String
    public let turnID: String
    public let ordinal: UInt64
    public let role: String
    public let content: LocalAgentJSONValue
    public let metadata: LocalAgentJSONValue
    public let createdAtUnixMs: Int64

    private enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case conversationID = "conversation_id"
        case turnID = "turn_id"
        case ordinal, role, content, metadata
        case createdAtUnixMs = "created_at_unix_ms"
    }
}

struct LocalAgentConversationReplyProjection: Sendable, Equatable {
    let messageID: String
    let text: String
    let taskCallback: TaskExecutionCallbackReference?
}

extension LocalAgentConversationMessageRecord {
    private var planReviewRevision: UInt64? {
        guard metadata.objectValue?["kind"] == .string("requirement_survey_status"),
              content.objectValue?["type"] == .string("requirement_survey_status"),
              case let .number(revision)? = content.objectValue?["plan_revision"] else { return nil }
        return UInt64(exactly: revision)
    }

    var requirementActionID: String? {
        guard role == "assistant", metadata.objectValue?["kind"] == .string("requirement_survey_status"),
              content.objectValue?["type"] == .string("requirement_survey_status"),
              let status = content.objectValue?["status"]?.trimmedString,
              ["open", "resolved", "plan_waiting", "plan_confirmed"].contains(status) else { return nil }
        return metadata.objectValue?["survey_id"]?.trimmedString
    }

    var planReviewSurveyID: String? {
        guard role == "assistant",
              content.objectValue?["type"] == .string("requirement_survey_status"),
              content.objectValue?["status"] == .string("plan_waiting"),
              metadata.objectValue?["kind"] == .string("requirement_survey_status") else { return nil }
        return metadata.objectValue?["survey_id"]?.trimmedString
    }

    var timelineOrdinal: UInt64? {
        guard let value = metadata.objectValue?["ui_history_local_ordinal"] else { return ordinal }
        return value.stringValue.flatMap(UInt64.init)
    }

    var replyReplacementKey: String? {
        if let graphID = taskGraphTerminalGraphID { return "graph:\(graphID)" }
        if planReviewRevision != nil { return "plan-review:\(messageID)" }
        return mainRunTerminalRunID.map { "run:\($0)" }
    }

    var mainRunTerminalRunID: String? {
        guard let metadataObject = metadata.objectValue,
              metadataObject["task_runner_async"] == nil else { return nil }
        return metadataObject["run_id"]?.trimmedString
    }

    var taskGraphTerminalGraphID: String? {
        guard let contentObject = content.objectValue,
              contentObject["type"]?.stringValue == "task_graph_terminal" else { return nil }
        return metadata.objectValue?["graph_id"]?.trimmedString
            ?? contentObject["graph_id"]?.trimmedString
    }

    func replyProjections(sourceUserMessageID: String) -> [LocalAgentConversationReplyProjection] {
        if let callback = taskCallbackReference(sourceUserMessageID: sourceUserMessageID) {
            return [LocalAgentConversationReplyProjection(
                messageID: messageID,
                text: content.conversationDisplayText,
                taskCallback: callback
            )]
        }
        guard let contentObject = content.objectValue,
              contentObject["type"]?.stringValue == "task_graph_terminal",
              let tasks = contentObject["tasks"]?.arrayValue else {
            let displayID = planReviewRevision.map { "\(messageID):\($0)" } ?? messageID
            return [LocalAgentConversationReplyProjection(
                messageID: displayID,
                text: content.conversationDisplayText,
                taskCallback: nil
            )]
        }
        if let summary = contentObject["delivery_text"]?.trimmedString
            ?? contentObject["summary"]?.trimmedString {
            return [LocalAgentConversationReplyProjection(
                messageID: messageID,
                text: summary,
                taskCallback: nil
            )]
        }
        let callbacks = tasks.compactMap { task -> LocalAgentConversationReplyProjection? in
            guard let callback = graphTaskCallback(task, sourceUserMessageID: sourceUserMessageID),
                  let values = task.objectValue else { return nil }
            let text = values["terminal_outcome"]?.conversationDisplayText
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallback = values["title"]?.trimmedString ?? callback.taskID
            return LocalAgentConversationReplyProjection(
                messageID: "\(messageID)::\(callback.taskID)",
                text: text.isEmpty ? fallback : text,
                taskCallback: callback
            )
        }
        return callbacks.isEmpty
            ? [LocalAgentConversationReplyProjection(
                messageID: messageID,
                text: content.conversationDisplayText,
                taskCallback: nil
            )]
            : callbacks
    }

    func projectedReply(
        _ reply: LocalAgentVisibleReply,
        sourceUserMessageID: String
    ) -> LocalAgentConversationReplyProjection {
        let callback: TaskExecutionCallbackReference?
        if let index = reply.taskIndex,
           let tasks = content.objectValue?["tasks"]?.arrayValue,
           tasks.indices.contains(index) {
            callback = graphTaskCallback(tasks[index], sourceUserMessageID: sourceUserMessageID)
        } else {
            callback = taskCallbackReference(sourceUserMessageID: sourceUserMessageID)
        }
        return LocalAgentConversationReplyProjection(
            messageID: reply.displayID,
            text: reply.text ?? content.stringValue ?? "",
            taskCallback: callback
        )
    }

    private func graphTaskCallback(
        _ task: LocalAgentJSONValue,
        sourceUserMessageID: String
    ) -> TaskExecutionCallbackReference? {
        guard let values = task.objectValue,
              let taskID = values["task_id"]?.trimmedString else { return nil }
        let status = values["status"]?.trimmedString
        let displayStatus = values["display_status"]?.trimmedString
        return TaskExecutionCallbackReference(
            taskID: taskID,
            event: Self.terminalEvent(status),
            status: Self.callbackStatus(displayStatus ?? status),
            sourceSessionID: conversationID,
            sourceTurnID: turnID,
            sourceUserMessageID: sourceUserMessageID
        )
    }

    var callbackTaskID: String? {
        metadata.objectValue?["task_runner_async"]?.objectValue?["task_id"]?.trimmedString
    }

    private func taskCallbackReference(
        sourceUserMessageID: String
    ) -> TaskExecutionCallbackReference? {
        guard let metadataObject = metadata.objectValue,
              let taskRunner = metadataObject["task_runner_async"]?.objectValue,
              let taskID = callbackTaskID else { return nil }
        let event = taskRunner["event"]?.trimmedString
        let status = taskRunner["display_status"]?.trimmedString
            ?? taskRunner["status"]?.trimmedString
        return TaskExecutionCallbackReference(
            taskID: taskID,
            runID: taskRunner["run_id"]?.trimmedString,
            event: event,
            status: Self.callbackStatus(status, event: event),
            sourceSessionID: taskRunner["source_session_id"]?.trimmedString ?? conversationID,
            sourceTurnID: taskRunner["source_turn_id"]?.trimmedString ?? turnID,
            sourceUserMessageID: taskRunner["source_user_message_id"]?.trimmedString
                ?? sourceUserMessageID
        )
    }

    private static func callbackStatus(_ status: String?, event: String? = nil) -> String? {
        switch status?.lowercased() {
        case "execution_failed", "acceptance_failed", "evidence_incomplete",
             "result_blocked", "dependency_blocked": return status?.lowercased()
        case "completed", "succeeded", "success", "done": return "completed"
        case "failed", "error": return "failed"
        case "blocked": return "blocked"
        case "cancelled", "canceled", "stopped": return "cancelled"
        case "running", "processing", "in_progress": return "running"
        default: break
        }
        switch event?.lowercased() {
        case "task.completed": return "completed"
        case "task.failed": return "failed"
        case "task.blocked": return "blocked"
        case "task.cancelled", "task.canceled": return "cancelled"
        case "task.run.started", "task.started": return "running"
        default: return status
        }
    }

    private static func terminalEvent(_ status: String?) -> String? {
        switch status?.lowercased() {
        case "completed", "succeeded", "success", "done": "task.completed"
        case "failed", "error": "task.failed"
        case "blocked": "task.blocked"
        case "cancelled", "canceled", "stopped": "task.cancelled"
        default: nil
        }
    }
}

private extension LocalAgentJSONValue {
    var objectValue: [String: LocalAgentJSONValue]? {
        guard case let .object(value) = self else { return nil }
        return value
    }

    var arrayValue: [LocalAgentJSONValue]? {
        guard case let .array(value) = self else { return nil }
        return value
    }

    var stringValue: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }

    var trimmedString: String? {
        guard let stringValue else { return nil }
        let value = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

public struct LocalAgentConversationAttachmentRecord: Decodable, Sendable, Equatable {
    public let attachmentID: String
    public let conversationID: String
    public let turnID: String
    public let messageID: String
    public let ordinal: UInt64
    public let displayName: String
    public let mediaType: String
    public let byteSize: UInt64
    public let sha256: String
    public let authorizedLocalRef: String
    public let metadata: LocalAgentJSONValue
    public let createdAtUnixMs: Int64

    private enum CodingKeys: String, CodingKey {
        case attachmentID = "attachment_id"
        case conversationID = "conversation_id"
        case turnID = "turn_id"
        case messageID = "message_id"
        case ordinal
        case displayName = "display_name"
        case mediaType = "media_type"
        case byteSize = "byte_size"
        case sha256
        case authorizedLocalRef = "authorized_local_ref"
        case metadata
        case createdAtUnixMs = "created_at_unix_ms"
    }
}

public struct LocalAgentConversationDetail: Decodable, Sendable, Equatable {
    public let conversation: LocalAgentConversationRecord
    public let turns: [LocalAgentConversationTurnRecord]
    public let messages: [LocalAgentConversationMessageRecord]
    public let attachments: [LocalAgentConversationAttachmentRecord]
}

public struct LocalAgentConversationPage: Decodable, Sendable, Equatable {
    public let conversations: [LocalAgentConversationRecord]
    public let nextBeforeUpdatedAtUnixMs: Int64?
    public let nextBeforeConversationID: String?

    private enum CodingKeys: String, CodingKey {
        case conversations
        case nextBeforeUpdatedAtUnixMs = "next_before_updated_at_unix_ms"
        case nextBeforeConversationID = "next_before_conversation_id"
    }
}

struct LocalAgentVisibleReply: Decodable, Sendable, Equatable {
    let messageID: String
    let displayID: String
    let replacementKey: String?
    let text: String?
    let taskIndex: Int?

    private enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case displayID = "display_id"
        case replacementKey = "replacement_key"
        case text
        case taskIndex = "task_index"
    }
}

public struct LocalAgentConversationHistoryPage: Decodable, Sendable, Equatable {
    let visibleReplies: [LocalAgentVisibleReply]?
    let taskGraphTurnIDs: Set<String>?
    let activeTaskTurnIDs: Set<String>?
    let pendingTurnIDs: Set<String>?
    let unavailableTurnIDs: Set<String>?
    public let conversation: LocalAgentConversationRecord
    public let turns: [LocalAgentConversationTurnRecord]
    public let messages: [LocalAgentConversationMessageRecord]
    public let attachments: [LocalAgentConversationAttachmentRecord]
    public let nextBeforeCursor: String?

    private enum CodingKeys: String, CodingKey {
        case conversation, turns, messages, attachments
        case nextBeforeCursor = "next_before_cursor"
        case visibleReplies = "visible_replies"
        case taskGraphTurnIDs = "task_graph_turn_ids"
        case activeTaskTurnIDs = "active_task_turn_ids"
        case pendingTurnIDs = "pending_turn_ids"
        case unavailableTurnIDs = "unavailable_turn_ids"
    }
}

public struct NativeLocalAgentConversationClient: Sendable {
    let host: any LocalAgentHostClientServicing

    public init(host: any LocalAgentHostClientServicing) {
        self.host = host
    }

    public func create(
        ownerUserID: String,
        conversationID: String,
        title: String,
        resource: LocalAgentConversationResourceBinding? = nil
    ) async throws -> LocalAgentConversationDetail {
        let response: ConversationResult = try await host.request(CreateCommand(
            type: "create_conversation",
            conversationID: conversationID,
            ownerUserID: ownerUserID,
            title: title,
            resource: resource
        ))
        try Self.require(response.type, expected: "conversation")
        return response.conversation
    }

    public func get(
        ownerUserID: String,
        conversationID: String
    ) async throws -> LocalAgentConversationDetail {
        let response: ConversationResult = try await host.request(GetCommand(
            type: "get_conversation",
            ownerUserID: ownerUserID,
            conversationID: conversationID
        ))
        try Self.require(response.type, expected: "conversation")
        return response.conversation
    }

    public func context(
        ownerUserID: String,
        conversationID: String,
        headerOnly: Bool = false
    ) async throws -> LocalAgentConversationDetail {
        let response: ConversationResult = try await host.request(GetCommand(
            type: "get_conversation_context",
            ownerUserID: ownerUserID,
            conversationID: conversationID,
            headerOnly: headerOnly ? true : nil
        ))
        try Self.require(response.type, expected: "conversation")
        guard response.conversation.conversation.ownerUserID == ownerUserID,
              response.conversation.conversation.conversationID == conversationID else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        return response.conversation
    }

    public func attachment(
        ownerUserID: String,
        conversationID: String,
        authorizedLocalRef: String
    ) async throws -> LocalAgentConversationAttachmentRecord? {
        let response: ConversationAttachmentResult = try await host.request(
            AttachmentCommand(
                type: "get_conversation_attachment",
                ownerUserID: ownerUserID,
                conversationID: conversationID,
                authorizedLocalRef: authorizedLocalRef
            )
        )
        try Self.require(response.type, expected: "conversation_attachment")
        return response.attachment
    }

    public func list(
        ownerUserID: String,
        beforeUpdatedAtUnixMs: Int64? = nil,
        beforeConversationID: String? = nil,
        limit: UInt32 = 100
    ) async throws -> LocalAgentConversationPage {
        let response: ConversationsResult = try await host.request(ListCommand(
            type: "list_conversations",
            ownerUserID: ownerUserID,
            beforeUpdatedAtUnixMs: beforeUpdatedAtUnixMs,
            beforeConversationID: beforeConversationID,
            limit: limit
        ))
        try Self.require(response.type, expected: "conversations")
        return response.page
    }

    public func history(
        ownerUserID: String,
        conversationID: String,
        beforeCursor: String? = nil,
        limit: UInt32 = 100,
        localTurnIDs: [String]? = nil
    ) async throws -> LocalAgentConversationHistoryPage {
        let response: HistoryResult = try await host.request(HistoryCommand(
            type: "get_conversation_history",
            ownerUserID: ownerUserID,
            conversationID: conversationID,
            beforeCursor: beforeCursor,
            limit: limit,
            localTurnIDs: localTurnIDs
        ))
        try Self.require(response.type, expected: "conversation_history")
        let page = response.page
        guard page.conversation.ownerUserID == ownerUserID,
              page.conversation.conversationID == conversationID,
              page.turns.allSatisfy({ $0.conversationID == conversationID }),
              page.messages.allSatisfy({ $0.conversationID == conversationID }),
              page.attachments.allSatisfy({ $0.conversationID == conversationID }) else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        return page
    }

    private static func require(_ actual: String, expected: String) throws {
        guard actual == expected else { throw NativeLocalAgentHostError.invalidResponse }
    }
}

private struct CreateCommand: Encodable, Sendable {
    let type: String
    let conversationID: String
    let ownerUserID: String
    let title: String
    let resource: LocalAgentConversationResourceBinding?

    private enum CodingKeys: String, CodingKey {
        case type, title, resource
        case conversationID = "conversation_id"
        case ownerUserID = "owner_user_id"
    }
}

private struct GetCommand: Encodable, Sendable {
    let type: String
    let ownerUserID: String
    let conversationID: String
    var headerOnly: Bool? = nil

    private enum CodingKeys: String, CodingKey {
        case type
        case headerOnly = "header_only"
        case ownerUserID = "owner_user_id"
        case conversationID = "conversation_id"
    }
}

private struct AttachmentCommand: Encodable, Sendable {
    let type: String
    let ownerUserID: String
    let conversationID: String
    let authorizedLocalRef: String

    private enum CodingKeys: String, CodingKey {
        case type
        case ownerUserID = "owner_user_id"
        case conversationID = "conversation_id"
        case authorizedLocalRef = "authorized_local_ref"
    }
}

private struct ListCommand: Encodable, Sendable {
    let type: String
    let ownerUserID: String
    let beforeUpdatedAtUnixMs: Int64?
    let beforeConversationID: String?
    let limit: UInt32

    private enum CodingKeys: String, CodingKey {
        case type, limit
        case ownerUserID = "owner_user_id"
        case beforeUpdatedAtUnixMs = "before_updated_at_unix_ms"
        case beforeConversationID = "before_conversation_id"
    }
}

private struct HistoryCommand: Encodable, Sendable {
    let type: String
    let ownerUserID: String
    let conversationID: String
    let beforeCursor: String?
    let limit: UInt32
    let localTurnIDs: [String]?

    private enum CodingKeys: String, CodingKey {
        case type, limit
        case ownerUserID = "owner_user_id"
        case conversationID = "conversation_id"
        case beforeCursor = "before_cursor"
        case localTurnIDs = "local_turn_ids"
    }
}

private struct ConversationResult: Decodable, Sendable {
    let type: String
    let conversation: LocalAgentConversationDetail
}

private struct ConversationAttachmentResult: Decodable, Sendable {
    let type: String
    let attachment: LocalAgentConversationAttachmentRecord?
}

private struct ConversationsResult: Decodable, Sendable {
    let type: String
    let page: LocalAgentConversationPage
}

private struct HistoryResult: Decodable, Sendable {
    let type: String
    let page: LocalAgentConversationHistoryPage
}
