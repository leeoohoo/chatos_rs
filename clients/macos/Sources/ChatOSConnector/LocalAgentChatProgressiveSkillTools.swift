import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension LocalAgentChatToolProvider {
    struct ProductSkillActivationResponse: Encodable {
        let activated = true
        let skillRef: String
        let kind = "operational"
        let name: String
        let role: String
        let description: String
        let instructions: String
        let resources: [String]

        enum CodingKeys: String, CodingKey {
            case activated
            case skillRef = "skill_ref"
            case kind, name, role, description, instructions, resources
        }
    }

    struct ProductSkillResourcePageResponse: Encodable {
        let skillRef: String
        let relativePath: String
        let content: String
        let offset: Int
        let nextOffset: Int?
        let truncated: Bool

        enum CodingKeys: String, CodingKey {
            case skillRef = "skill_ref"
            case relativePath = "relative_path"
            case content, offset
            case nextOffset = "next_offset"
            case truncated
        }
    }

    func activateAgentSkill(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let arguments = try Self.arguments(call)
        let skillRef = try Self.requiredString(arguments, key: "skill_ref")
        guard ProductToolSkillSession.recognizes(skillRef: skillRef) else {
            throw AgentGroupChatError.invalidField("skill_ref")
        }
        let activation = try await productSkills.activate(skillRef: skillRef)
        var outcome = try Self.outcome(ProductSkillActivationResponse(
            skillRef: activation.skillRef,
            name: activation.document.descriptor.name,
            role: activation.document.descriptor.role.rawValue,
            description: activation.document.description,
            instructions: activation.document.instructions,
            resources: activation.document.resourcePaths
        ))
        outcome.hasSkillResources = !activation.document.resourcePaths.isEmpty
        return outcome
    }

    func readAgentSkillResource(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let arguments = try Self.arguments(call)
        let skillRef = try Self.requiredString(arguments, key: "skill_ref")
        guard ProductToolSkillSession.recognizes(skillRef: skillRef) else {
            throw AgentGroupChatError.invalidField("skill_ref")
        }
        let path = try Self.requiredString(arguments, key: "relative_path")
        let offset = Int(try Self.optionalInteger(arguments, key: "offset") ?? 0)
        let maxChars = Int(
            try Self.optionalInteger(arguments, key: "max_chars")
                ?? Int64(ProgressiveSkillFileLoader.maximumPageCharacters)
        )
        let page = try await productSkills.readResource(
            skillRef: skillRef,
            relativePath: path,
            offset: offset,
            maximumCharacters: maxChars
        )
        return try Self.outcome(ProductSkillResourcePageResponse(
            skillRef: skillRef,
            relativePath: path,
            content: page.content,
            offset: page.offset,
            nextOffset: page.nextOffset,
            truncated: page.truncated
        ))
    }
}
