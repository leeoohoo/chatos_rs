import Foundation

public enum NativeDesignScoutIdentity {
    public static let pluginID = "1f310b49-58be-4eda-937a-d450d9bcde7f"
    public static let marketplaceKey = "chatos-web-design-scout@chatos-marketplace"
    public static let componentKey = "design-scout-mcp"
    public static let applicationKey = "design-scout-settings"
    public static let metadataKey = "chatos/designContext"
    public static let bridgeCapabilities = ["host.design.allowPreview", "host.design.closePreview", "host.design.chat"]
}

public struct PluginDesignSelection: Codable, Sendable, Equatable {
    public let id: String
    public let revision: String
    public let version: String
    public let target: String?

    public init(id: String, revision: String, version: String, target: String?) {
        self.id = id
        self.revision = revision
        self.version = version
        self.target = target
    }

    public var isValid: Bool {
        UUID(uuidString: id) != nil && UUID(uuidString: revision) != nil
            && ["draft", "delivered"].contains(version)
            && (target?.utf8.count ?? 0) <= 2_048
    }
}

public struct ConversationSendCommand: Sendable, Equatable {
    /// A companion retry reuses the same message key, even across relay connections.
    public var companionMessageID: UUID?
    public var companionReviewTaskID: String?
    public var localMessageID: String {
        if let companionMessageID { return "message_companion_" + companionMessageID.uuidString.lowercased() }
        return "message_" + UUID().uuidString.lowercased()
    }
    public var sessionID: String
    public var turnID: String
    public var content: String
    public var attachments: [ConversationAttachmentDraft]
    public var reasoningEnabled: Bool?
    public var explicitCapabilitySelection: ConversationExplicitCapabilitySelection?
    public var pluginDesignSelection: PluginDesignSelection?

    public init(
        sessionID: String,
        turnID: String,
        content: String,
        attachments: [ConversationAttachmentDraft] = [],
        reasoningEnabled: Bool? = nil,
        explicitCapabilitySelection: ConversationExplicitCapabilitySelection? = nil,
        pluginDesignSelection: PluginDesignSelection? = nil
    ) {
        self.sessionID = sessionID
        self.turnID = turnID
        self.content = content
        self.attachments = attachments
        self.reasoningEnabled = reasoningEnabled
        self.explicitCapabilitySelection = explicitCapabilitySelection
        self.pluginDesignSelection = pluginDesignSelection
    }
}

public struct ConversationCommandAck: Sendable, Equatable {
    public var accepted: Bool
    public var turnID: String
    public var userMessageID: String?

    public init(accepted: Bool, turnID: String, userMessageID: String?) {
        self.accepted = accepted
        self.turnID = turnID
        self.userMessageID = userMessageID
    }
}

public enum ConversationCommandError: Error, Sendable, Equatable {
    case guidanceTargetInactive
}

extension ConversationCommandError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .guidanceTargetInactive:
            "当前执行轮次已经结束，将作为一条新消息发送。"
        }
    }
}

public protocol ConversationCommandServicing: Sendable {
    func sendNewTurn(_ command: ConversationSendCommand) async throws -> ConversationCommandAck
    func sendGuidance(_ command: ConversationSendCommand) async throws -> ConversationCommandAck
    func stopTurn(conversationID: String, turnID: String?) async throws
}
