import CryptoKit
import Foundation

public struct RequirementPageCursor: Codable, Sendable, Equatable {
    public let pending: Bool
    public let updated_at_unix_ms: Int64
    public let survey_id: String
}

public struct RequirementSummary: Decodable, Sendable, Equatable, Identifiable {
    public struct TaskLink: Decodable, Sendable, Equatable {
        public let task_id, title, status: String
        public let revision: UInt64
    }
    public var id: String { survey_id }
    public let survey_id, project_resource_id, source_conversation_id, title, phase: String
    public let source_task_id, team_id, plan_id, plan_survey_id, markdown_sha256, confirmation_effect: String?
    public let revision, binding_version: UInt64?
    public let updated_at_unix_ms: Int64
    public let pending, can_revise, resumed: Bool
    public let tasks: [TaskLink]
    public let evidence_ids: [String]

    public func matches(_ plan: LocalAgentHostRequirementPlan) -> Bool {
        guard plan.planID == plan_id, plan.revision == revision, plan.sourceSurveyID == plan_survey_id,
              plan.projectResourceID == project_resource_id, evidence_ids.contains(survey_id),
              evidence_ids.contains(plan.sourceSurveyID) else { return false }
        guard let markdown_sha256 else { return phase != "review" }
        let hash = SHA256.hash(data: Data(plan.markdown.utf8))
        return hash.map { String(format: "%02x", $0) }.joined() == markdown_sha256
    }
}

public struct RequirementPage: Decodable, Sendable {
    public let items: [RequirementSummary]
    public let pending_count: Int
    public let next_cursor: RequirementPageCursor?
}

extension NativeLocalAgentRequirementSurveyClient {
    public func inbox(owner: String, project: String? = nil, conversation: String? = nil,
                      task: String? = nil, run: String? = nil, survey: String? = nil, pending: Bool = false, includeRemoved: Bool = false,
                      cursor: RequirementPageCursor? = nil, limit: Int = 30) async throws -> RequirementPage {
        struct Query: Encodable {
            let type = "list_requirement_items"
            let owner_user_id: String
            let project_resource_id, source_conversation_id, source_task_id, source_run_id, survey_id: String?
            let pending_only, include_removed: Bool
            let cursor: RequirementPageCursor?
            let limit: Int
        }
        struct Response: Decodable { let type: String; let page: RequirementPage }
        let result: Response = try await host.request(Query(
            owner_user_id: owner, project_resource_id: project, source_conversation_id: conversation,
            source_task_id: task, source_run_id: run, survey_id: survey, pending_only: pending, include_removed: includeRemoved, cursor: cursor, limit: limit
        ))
        let page = result.page
        guard result.type == "requirement_items", page.items.count <= limit, page.pending_count >= 0,
              page.items.allSatisfy({ item in
                  (project == nil || project == item.project_resource_id)
                      && (conversation == nil || conversation == item.source_conversation_id)
                      && (task == nil || task == item.source_task_id)
                      && (survey == nil || survey == item.id) && (!pending || item.pending)
              }) else { throw NativeLocalAgentHostError.invalidResponse }
        return page
    }

    public func revise(owner: String, survey: LocalAgentHostRequirementSurvey, plan: LocalAgentHostRequirementPlan,
                       item: RequirementSummary, instruction: String) async throws {
        struct Request: Encodable {
            let type = "revise_requirement_plan"
            let transition = "planning"
            let owner_user_id, project_resource_id, source_conversation_id, plan_id: String
            let expected_revision, expected_binding_version: UInt64
            let expected_markdown_sha256, revision_instruction: String
        }
        struct Response: Decodable {
            struct Receipt: Decodable {
                let transitioned: Bool
                let plan_id, state: String
                let revision: UInt64
            }
            let type: String
            let receipt: Receipt
        }
        guard item.can_revise, item.matches(plan), item.id == survey.id, plan.ownerUserID == owner,
              survey.ownerUserID == owner, let hash = item.markdown_sha256,
              let binding = item.binding_version else { throw NativeLocalAgentHostError.invalidResponse }
        let response: Response = try await host.request(Request(
            owner_user_id: owner, project_resource_id: plan.projectResourceID,
            source_conversation_id: plan.sourceConversationID, plan_id: plan.planID,
            expected_revision: plan.revision, expected_binding_version: binding,
            expected_markdown_sha256: hash, revision_instruction: instruction
        ))
        guard response.type == "requirement_revision_requested", response.receipt.transitioned,
              response.receipt.state == "planning", response.receipt.plan_id == plan.planID,
              response.receipt.revision == plan.revision else { throw NativeLocalAgentHostError.invalidResponse }
    }
}
