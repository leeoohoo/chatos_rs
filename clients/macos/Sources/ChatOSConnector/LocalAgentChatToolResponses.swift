import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension LocalAgentChatToolProvider {
    struct MemberResponse: Encodable {
        let agentReference: String
        let name: String
        let role: String
        let responsibility: String
        let isProjectManager: Bool

        enum CodingKeys: String, CodingKey {
            case agentReference = "agent_ref"
            case name, role, responsibility
            case isProjectManager = "is_project_manager"
        }
    }

    struct BootstrapResponse: Encodable {
        let agent: MemberResponse
        let conversationReference: String
        let roomName: String
        let roomGoal: String
        let trigger: MessageResponse
        let unread: MessagePageResponse
        let members: [MemberResponse]

        enum CodingKeys: String, CodingKey {
            case agent
            case conversationReference = "conversation_ref"
            case roomName = "room_name"
            case roomGoal = "room_goal"
            case trigger, unread, members
        }
    }

    struct MarkReadResponse: Encodable {
        let throughMessageReference: String
        let hasUnread: Bool
        let nextUnreadMessageReference: String?

        enum CodingKeys: String, CodingKey {
            case throughMessageReference = "through_message_ref"
            case hasUnread = "has_unread"
            case nextUnreadMessageReference = "next_unread_message_ref"
        }
    }

    struct AttachmentResponse: Codable {
        let attachmentReference: String
        let name: String
        let mimeType: String
        let size: Int
        let kind: String

        enum CodingKeys: String, CodingKey {
            case attachmentReference = "attachment_ref"
            case name
            case mimeType = "mime_type"
            case size, kind
        }
    }

    struct DocumentCreateResponse: Encodable {
        let documentReference: String
        let name: String
        let title: String
        let size: Int
        let mimeType: String
        let sha256: String
        let instruction: String

        enum CodingKeys: String, CodingKey {
            case documentReference = "document_ref"
            case name, title, size
            case mimeType = "mime_type"
            case sha256, instruction
        }
    }

    struct MessageResponse: Codable {
        let messageReference: String
        let sender: String
        let senderAgentReference: String?
        let content: String
        let replyToMessageReference: String?
        let attachments: [AttachmentResponse]
        let createdAtUnixMs: Int64
        let historyConversation: String?
        let historyConversationReference: String?
        let historyProjectAssigned: Bool?
        let historyProjectNames: [String]?

        enum CodingKeys: String, CodingKey {
            case messageReference = "message_ref"
            case sender
            case senderAgentReference = "sender_agent_ref"
            case content
            case replyToMessageReference = "reply_to_message_ref"
            case attachments
            case createdAtUnixMs = "created_at_unix_ms"
            case historyConversation = "conversation"
            case historyConversationReference = "conversation_ref"
            case historyProjectAssigned = "project_assigned"
            case historyProjectNames = "project_names"
        }
    }

    struct MessagePageResponse: Encodable {
        let messages: [MessageResponse]
        let nextCursorReference: String?
        let hasMore: Bool
        let readThroughReference: String?
        var nextCursor: String? = nil
        var conversations: [HistoryConversation]? = nil

        enum CodingKeys: String, CodingKey {
            case messages, conversations
            case nextCursor = "next_cursor"
            case nextCursorReference = "next_before_message_ref"
            case hasMore = "has_more"
            case readThroughReference = "read_through_message_ref"
        }
    }

    struct HistoryConversation: Encodable {
        let name: String
        let reference: String

        enum CodingKeys: String, CodingKey {
            case name
            case reference = "conversation_ref"
        }
    }

    struct InboxResponse: Codable {
        let conversations: [InboxConversationResponse]
        let messageCount: Int
        let markedRead: Bool
        let hasMore: Bool?
        let wakeContext: InboxWakeContext?

        enum CodingKeys: String, CodingKey {
            case conversations
            case messageCount = "message_count"
            case markedRead = "marked_read"
            case hasMore = "has_more"
            case wakeContext = "wake_context"
        }
    }

    struct InboxWakeContext: Codable {
        let trigger: MessageResponse
        let recentHistory: [MessageResponse]
        let recentTasks: [DirectTaskInboxItem]?
        let quotedMessage: MessageResponse?
        let voiceContext: String?

        enum CodingKeys: String, CodingKey {
            case trigger
            case recentHistory = "recent_history"
            case recentTasks = "recent_tasks"
            case quotedMessage = "quoted_message"
            case voiceContext = "voice_context"
        }
    }

    struct InboxConversationResponse: Codable {
        let name: String
        let kind: String
        let messages: [InboxMessageResponse]
        let conversationReference: String?

        enum CodingKeys: String, CodingKey {
            case name, kind, messages
            case conversationReference = "conversation_ref"
        }
    }

    struct InboxMessageResponse: Codable {
        let messageReference: String
        let sender: String
        let content: String
        let attachments: [AttachmentResponse]
        let createdAtUnixMs: Int64

        enum CodingKeys: String, CodingKey {
            case messageReference = "message_ref"
            case sender, content, attachments
            case createdAtUnixMs = "created_at_unix_ms"
        }
    }

    struct WorkspaceSnapshotResponse: Encodable {
        let agents: [WorkspaceAgentResponse]
        let teams: [WorkspaceTeamResponse]
        let teamScope: String

        enum CodingKeys: String, CodingKey {
            case agents, teams
            case teamScope = "team_scope"
        }
    }

    struct WorkspaceAgentResponse: Encodable {
        let agentReference: String
        let name: String
        let isCurrentAgent: Bool
        let teams: [String]

        enum CodingKeys: String, CodingKey {
            case agentReference = "agent_ref"
            case name
            case isCurrentAgent = "is_current_agent"
            case teams
        }
    }

    struct WorkspaceTeamResponse: Encodable {
        let teamReference: String
        let conversationReference: String?
        let isCurrentAgentMember: Bool
        let projectReference: String
        let name: String
        let goal: String
        let hasProjectManager: Bool
        let projectManager: String?
        let members: [WorkspaceTeamMemberResponse]

        enum CodingKeys: String, CodingKey {
            case teamReference = "team_ref"
            case conversationReference = "conversation_ref"
            case isCurrentAgentMember = "is_current_agent_member"
            case projectReference = "project_ref"
            case name, goal
            case hasProjectManager = "has_project_manager"
            case projectManager = "project_manager"
            case members
        }
    }

    struct WorkspaceTeamMemberResponse: Encodable {
        let agentReference: String
        let name: String
        let role: String
        let responsibility: String
        let isProjectManager: Bool

        enum CodingKeys: String, CodingKey {
            case agentReference = "agent_ref"
            case name, role, responsibility
            case isProjectManager = "is_project_manager"
        }
    }

    struct TodoResponse: Encodable {
        let todoReference: String
        let team: String
        let assignee: String
        let assignedToCurrentAgent: Bool
        let title: String
        let detail: String
        let objective: String
        let scope: String
        let expectedOutputs: [String]
        let acceptanceCriteria: [String]
        let acceptanceChecks: [TodoAcceptanceCheckResponse]
        let constraints: [String]
        let priority: Int
        let status: String
        let blockedReason: String
        let result: String
        let builtinCapabilities: [String]
        let plugins: [String]
        let sources: [TodoSourceReferenceResponse]
        let dependencies: [TodoDependencyResponse]
        let updatedAtUnixMs: Int64

        enum CodingKeys: String, CodingKey {
            case todoReference = "todo_ref"
            case team, assignee
            case assignedToCurrentAgent = "assigned_to_current_agent"
            case title, detail, objective, scope, constraints, priority, status
            case expectedOutputs = "expected_outputs"
            case acceptanceCriteria = "acceptance_criteria"
            case acceptanceChecks = "acceptance_checks"
            case blockedReason = "blocked_reason"
            case result
            case builtinCapabilities = "builtin_capabilities"
            case plugins
            case sources, dependencies
            case updatedAtUnixMs = "updated_at_unix_ms"
        }
    }

    struct TodoScheduleStateResponse: Encodable {
        let state: String
        let runningTodo: TodoResponse?
        let readyTodo: TodoResponse?

        enum CodingKeys: String, CodingKey {
            case state
            case runningTodo = "running_todo"
            case readyTodo = "ready_todo"
        }
    }

    struct TodoStartNextResponse: Encodable {
        let status: String
        let todo: TodoResponse?
    }

    struct TeamAssetSummaryResponse: Encodable {
        let assetReference: String
        let category: String
        let title: String
        let revision: Int
        let updatedAtUnixMs: Int64

        enum CodingKeys: String, CodingKey {
            case assetReference = "asset_ref"
            case category, title, revision
            case updatedAtUnixMs = "updated_at_unix_ms"
        }
    }

    struct TeamAssetDetailResponse: Encodable {
        let assetReference: String
        let category: String
        let title: String
        let markdown: String
        let revision: Int
        let updatedAtUnixMs: Int64

        enum CodingKeys: String, CodingKey {
            case assetReference = "asset_ref"
            case category, title, markdown, revision
            case updatedAtUnixMs = "updated_at_unix_ms"
        }
    }

    struct TeamAssetReviewResponse: Encodable {
        let reviewReference: String
        let teamReference: String
        let todoReference: String
        let sourceAgentReference: String
        let sourceTodoTitle: String
        let category: String
        let title: String
        let markdown: String
        let rationale: String
        let status: String
        let resolvedAssetReference: String?
        let reviewReason: String
        let createdAtUnixMs: Int64

        enum CodingKeys: String, CodingKey {
            case reviewReference = "review_ref"
            case teamReference = "team_ref"
            case todoReference = "todo_ref"
            case sourceAgentReference = "source_agent_ref"
            case sourceTodoTitle = "source_todo_title"
            case category, title, markdown, rationale, status
            case resolvedAssetReference = "resolved_asset_ref"
            case reviewReason = "review_reason"
            case createdAtUnixMs = "created_at_unix_ms"
        }
    }

    struct TodoDependencyResponse: Encodable {
        let todoReference: String
        let title: String
        let assignee: String
        let status: String
        let blockedReason: String
        let result: String

        enum CodingKeys: String, CodingKey {
            case todoReference = "todo_ref"
            case title, assignee, status
            case blockedReason = "blocked_reason"
            case result
        }
    }

    struct TodoSourceReferenceResponse: Encodable {
        let messageReference: String
        let relation: String

        enum CodingKeys: String, CodingKey {
            case messageReference = "message_ref"
            case relation
        }
    }

    struct TodoTeamOptionResponse: Encodable {
        let teamReference: String
        let name: String
        let goal: String
        let assignees: [TodoAssigneeOptionResponse]

        enum CodingKeys: String, CodingKey {
            case teamReference = "team_ref"
            case name, goal, assignees
        }
    }

    struct TodoAssigneeOptionResponse: Encodable {
        let assigneeReference: String
        let name: String
        let role: String
        let responsibility: String
        let allowedPluginReferences: [String]
        let isProjectManager: Bool

        enum CodingKeys: String, CodingKey {
            case assigneeReference = "assignee_ref"
            case name, role, responsibility
            case allowedPluginReferences = "allowed_plugin_refs"
            case isProjectManager = "is_project_manager"
        }
    }

    struct TodoDependencyOptionResponse: Encodable {
        let todoReference: String
        let title: String
        let assignee: String
        let status: String
        let blockedReason: String
        let result: String

        enum CodingKeys: String, CodingKey {
            case todoReference = "todo_ref"
            case title, assignee, status
            case blockedReason = "blocked_reason"
            case result
        }
    }

    struct TodoPluginOptionResponse: Encodable {
        let pluginReference: String
        let name: String
        let description: String

        enum CodingKeys: String, CodingKey {
            case pluginReference = "plugin_ref"
            case name, description
        }
    }

    struct TodoExecutionOptionsResponse: Encodable {
        let teams: [TodoTeamOptionResponse]
        let builtinCapabilities: [String]
        let plugins: [TodoPluginOptionResponse]

        enum CodingKeys: String, CodingKey {
            case teams
            case builtinCapabilities = "builtin_capabilities"
            case plugins
        }
    }

    struct TodoSourceMessageResponse: Encodable {
        let relation: String
        let content: String
        let attachments: [AttachmentResponse]
        let createdAtUnixMs: Int64

        enum CodingKeys: String, CodingKey {
            case relation, content, attachments
            case createdAtUnixMs = "created_at_unix_ms"
        }
    }

    struct TodoExecutionContextResponse: Encodable {
        let title: String
        let detail: String
        let objective: String
        let scope: String
        let expectedOutputs: [String]
        let acceptanceCriteria: [String]
        let acceptanceChecks: [TodoAcceptanceCheckResponse]
        let constraints: [String]
        let priority: Int
        let builtinCapabilities: [String]
        let plugins: [String]
        let sourceMessages: [TodoSourceMessageResponse]
        let prerequisites: [TodoDependencyResponse]
        let teamAssets: [TeamAssetSummaryResponse]
        let progress: [TodoProgressResponse]

        enum CodingKeys: String, CodingKey {
            case title, detail, objective, scope, constraints, priority
            case expectedOutputs = "expected_outputs"
            case acceptanceCriteria = "acceptance_criteria"
            case acceptanceChecks = "acceptance_checks"
            case builtinCapabilities = "builtin_capabilities"
            case plugins, prerequisites
            case sourceMessages = "source_messages"
            case teamAssets = "team_assets"
            case progress
        }
    }

    struct TodoAcceptanceCheckResponse: Encodable {
        let criterionIndex: Int
        let criterion: String
        let status: String
        let evidence: String
        let blockedReason: String
        let requiresHuman: Bool
        let updatedAtUnixMs: Int64

        init(check: LocalAgentTodoAcceptanceCheck) {
            criterionIndex = check.position
            criterion = check.criterion
            status = check.status.rawValue
            evidence = check.evidence
            blockedReason = check.blockedReason
            requiresHuman = check.requiresHuman
            updatedAtUnixMs = check.updatedAtUnixMs
        }

        enum CodingKeys: String, CodingKey {
            case criterionIndex = "criterion_index"
            case criterion, status, evidence
            case blockedReason = "blocked_reason"
            case requiresHuman = "requires_human"
            case updatedAtUnixMs = "updated_at_unix_ms"
        }
    }

    struct TodoProgressResponse: Encodable {
        let sequence: Int64
        let kind: String
        let stage: String
        let detail: String
        let assetUpdateSuggestions: [LocalAgentTeamAssetUpdateSuggestion]
        let createdAtUnixMs: Int64

        init(progress: LocalAgentTodoProgress) {
            sequence = progress.sequence
            kind = progress.kind.rawValue
            stage = progress.stage
            detail = progress.detail
            assetUpdateSuggestions = progress.assetUpdateSuggestions
            createdAtUnixMs = progress.createdAtUnixMs
        }

        enum CodingKeys: String, CodingKey {
            case sequence, kind, stage, detail
            case assetUpdateSuggestions = "asset_update_suggestions"
            case createdAtUnixMs = "created_at_unix_ms"
        }
    }

    struct StructuredToolFailure: Encodable {
        struct Detail: Encodable {
            let code: String
            let field: String?
            let message: String
            let retryable: Bool
            let nextTool: String?

            enum CodingKeys: String, CodingKey {
                case code, field, message, retryable
                case nextTool = "next_tool"
            }
        }

        let ok = false
        let error: Detail
        var conversations: [HistoryConversation]? = nil
    }

    struct ProposalAcknowledgement: Encodable {
        let type: String
        let status: String
        let subject: String
    }

    struct AgentDeletionResponse: Encodable {
        let status: String
        let subject: String
        let alreadyArchived: Bool

        enum CodingKeys: String, CodingKey {
            case status, subject
            case alreadyArchived = "already_archived"
        }
    }

    struct SendResponse: Encodable {
        let messageReference: String
        let completed: Bool
        let spawnedDeliveryCount: Int
        let routingStopReason: String?

        enum CodingKeys: String, CodingKey {
            case messageReference = "message_ref"
            case completed
            case spawnedDeliveryCount = "spawned_delivery_count"
            case routingStopReason = "routing_stop_reason"
        }
    }

    enum DocumentDraftResolution {
        case ready(references: [String], drafts: [ProjectAgentMessageAttachmentDraft])
        case failure(AgentToolOutcome)
    }

}
