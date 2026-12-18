import Foundation

public enum LocalAgentTeamAssetCategory: String, Codable, Sendable, CaseIterable {
    case overview
    case currentProgress = "current_progress"
    case techStack = "tech_stack"
    case architecture
    case conventions
    case decision
    case reference
}

public enum LocalAgentTeamAssetStatus: String, Codable, Sendable {
    case active, archived
}

/// Versioned Markdown maintained by a team's explicit project manager. Agent identifiers are kept
/// for audit only and are replaced with run-scoped references at the model boundary.
public struct LocalAgentTeamAsset: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let ownerUserID: String
    public let teamRoomID: String
    public let category: LocalAgentTeamAssetCategory
    public let title: String
    public let markdown: String
    public let revision: Int
    public let status: LocalAgentTeamAssetStatus
    public let createdByAgentID: String?
    public let updatedByAgentID: String?
    public let createdAtUnixMs: Int64
    public let updatedAtUnixMs: Int64

    public init(
        id: String,
        ownerUserID: String,
        teamRoomID: String,
        category: LocalAgentTeamAssetCategory,
        title: String,
        markdown: String,
        revision: Int,
        status: LocalAgentTeamAssetStatus = .active,
        createdByAgentID: String? = nil,
        updatedByAgentID: String? = nil,
        createdAtUnixMs: Int64,
        updatedAtUnixMs: Int64
    ) {
        self.id = id
        self.ownerUserID = ownerUserID
        self.teamRoomID = teamRoomID
        self.category = category
        self.title = title
        self.markdown = markdown
        self.revision = revision
        self.status = status
        self.createdByAgentID = createdByAgentID
        self.updatedByAgentID = updatedByAgentID
        self.createdAtUnixMs = createdAtUnixMs
        self.updatedAtUnixMs = updatedAtUnixMs
    }

    public func validate() throws {
        try AgentGroupChatValidation.identifier(id, field: "teamAssetID")
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(teamRoomID, field: "teamID")
        try AgentGroupChatValidation.text(title, field: "teamAssetTitle", maximumLength: 240)
        try AgentGroupChatValidation.markdown(
            markdown,
            field: "teamAssetMarkdown",
            maximumLength: 128_000
        )
        if let createdByAgentID {
            try AgentGroupChatValidation.identifier(createdByAgentID, field: "createdByAgentID")
        }
        if let updatedByAgentID {
            try AgentGroupChatValidation.identifier(updatedByAgentID, field: "updatedByAgentID")
        }
        guard revision > 0 else { throw AgentGroupChatError.invalidField("teamAssetRevision") }
        try AgentGroupChatValidation.timestamps(createdAtUnixMs, updatedAtUnixMs)
    }
}

public struct LocalAgentTeamAssetRevision: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(assetID):\(revision)" }
    public let assetID: String
    public let revision: Int
    public let title: String
    public let markdown: String
    public let editorAgentID: String?
    public let createdAtUnixMs: Int64

    public init(
        assetID: String,
        revision: Int,
        title: String,
        markdown: String,
        editorAgentID: String?,
        createdAtUnixMs: Int64
    ) {
        self.assetID = assetID
        self.revision = revision
        self.title = title
        self.markdown = markdown
        self.editorAgentID = editorAgentID
        self.createdAtUnixMs = createdAtUnixMs
    }
}

public struct LocalAgentTodoTeamAssetSnapshot: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(todoID):\(assetID):\(revision)" }
    public let todoID: String
    public let assetID: String
    public let teamRoomID: String
    public let category: LocalAgentTeamAssetCategory
    public let title: String
    public let markdown: String
    public let revision: Int
    public let capturedAtUnixMs: Int64

    public init(
        todoID: String,
        assetID: String,
        teamRoomID: String,
        category: LocalAgentTeamAssetCategory,
        title: String,
        markdown: String,
        revision: Int,
        capturedAtUnixMs: Int64
    ) {
        self.todoID = todoID
        self.assetID = assetID
        self.teamRoomID = teamRoomID
        self.category = category
        self.title = title
        self.markdown = markdown
        self.revision = revision
        self.capturedAtUnixMs = capturedAtUnixMs
    }
}

/// A Todo executor can propose durable knowledge without receiving permission to mutate the
/// team's shared assets. The explicit project manager reviews the full replacement Markdown and
/// decides whether to apply it with the normal revision-checked team asset tools.
public struct LocalAgentTeamAssetUpdateSuggestion: Codable, Sendable, Equatable {
    public let category: LocalAgentTeamAssetCategory
    public let title: String
    public let markdown: String
    public let rationale: String

    public init(
        category: LocalAgentTeamAssetCategory,
        title: String,
        markdown: String,
        rationale: String
    ) {
        self.category = category
        self.title = title
        self.markdown = markdown
        self.rationale = rationale
    }

    public func validate() throws {
        try AgentGroupChatValidation.text(
            title,
            field: "teamAssetSuggestionTitle",
            maximumLength: 240
        )
        try AgentGroupChatValidation.markdown(
            markdown,
            field: "teamAssetSuggestionMarkdown",
            maximumLength: 128_000
        )
        try AgentGroupChatValidation.text(
            rationale,
            field: "teamAssetSuggestionRationale",
            maximumLength: 4_000
        )
    }
}

public enum LocalAgentTeamAssetReviewStatus: String, Codable, Sendable, CaseIterable {
    case pending
    case applied
    case rejected
}

/// Durable review state for one executor-proposed team knowledge update. The candidate remains
/// attached to its Todo event; this record tracks the project manager's explicit decision.
public struct LocalAgentTeamAssetReview: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let ownerUserID: String
    public let teamRoomID: String
    public let todoID: String
    public let todoEventID: String
    public let suggestionIndex: Int
    public let sourceAgentID: String
    public let suggestion: LocalAgentTeamAssetUpdateSuggestion
    public let status: LocalAgentTeamAssetReviewStatus
    public let resolvedAssetID: String?
    public let resolvedAssetRevision: Int?
    public let reviewedByAgentID: String?
    public let reviewReason: String
    public let createdAtUnixMs: Int64
    public let updatedAtUnixMs: Int64

    public init(
        id: String,
        ownerUserID: String,
        teamRoomID: String,
        todoID: String,
        todoEventID: String,
        suggestionIndex: Int,
        sourceAgentID: String,
        suggestion: LocalAgentTeamAssetUpdateSuggestion,
        status: LocalAgentTeamAssetReviewStatus = .pending,
        resolvedAssetID: String? = nil,
        resolvedAssetRevision: Int? = nil,
        reviewedByAgentID: String? = nil,
        reviewReason: String = "",
        createdAtUnixMs: Int64,
        updatedAtUnixMs: Int64
    ) {
        self.id = id
        self.ownerUserID = ownerUserID
        self.teamRoomID = teamRoomID
        self.todoID = todoID
        self.todoEventID = todoEventID
        self.suggestionIndex = suggestionIndex
        self.sourceAgentID = sourceAgentID
        self.suggestion = suggestion
        self.status = status
        self.resolvedAssetID = resolvedAssetID
        self.resolvedAssetRevision = resolvedAssetRevision
        self.reviewedByAgentID = reviewedByAgentID
        self.reviewReason = reviewReason
        self.createdAtUnixMs = createdAtUnixMs
        self.updatedAtUnixMs = updatedAtUnixMs
    }

    public func validate() throws {
        try AgentGroupChatValidation.identifier(id, field: "teamAssetReviewID")
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(teamRoomID, field: "teamRoomID")
        try AgentGroupChatValidation.identifier(todoID, field: "todoID")
        try AgentGroupChatValidation.identifier(todoEventID, field: "todoEventID")
        try AgentGroupChatValidation.identifier(sourceAgentID, field: "sourceAgentID")
        try suggestion.validate()
        guard suggestionIndex >= 0 else {
            throw AgentGroupChatError.invalidField("teamAssetReviewSuggestionIndex")
        }
        if let resolvedAssetID {
            try AgentGroupChatValidation.identifier(resolvedAssetID, field: "resolvedAssetID")
        }
        if let resolvedAssetRevision, resolvedAssetRevision <= 0 {
            throw AgentGroupChatError.invalidField("resolvedAssetRevision")
        }
        if let reviewedByAgentID {
            try AgentGroupChatValidation.identifier(
                reviewedByAgentID,
                field: "reviewedByAgentID"
            )
        }
        try AgentGroupChatValidation.optionalText(
            reviewReason,
            field: "teamAssetReviewReason",
            maximumLength: 4_000
        )
        switch status {
        case .pending:
            guard resolvedAssetID == nil, resolvedAssetRevision == nil,
                  reviewedByAgentID == nil, reviewReason.isEmpty else {
                throw AgentGroupChatError.invalidField("teamAssetReviewResolution")
            }
        case .applied:
            guard resolvedAssetID != nil, resolvedAssetRevision != nil,
                  reviewedByAgentID != nil else {
                throw AgentGroupChatError.invalidField("teamAssetReviewResolution")
            }
        case .rejected:
            guard resolvedAssetID == nil, resolvedAssetRevision == nil,
                  reviewedByAgentID != nil, !reviewReason.isEmpty else {
                throw AgentGroupChatError.invalidField("teamAssetReviewResolution")
            }
        }
        try AgentGroupChatValidation.timestamps(createdAtUnixMs, updatedAtUnixMs)
    }
}
