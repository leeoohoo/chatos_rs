import ChatOSCore
import Foundation

public struct LocalAgentHostRequirementPlan: Codable, Sendable, Equatable {
    public let planID: String
    public let revision: UInt64
    public let ownerUserID: String
    public let projectResourceID: String
    public let sourceConversationID: String
    public let sourceSurveyID: String
    public let sourceRunID: String
    public let title: String
    public let markdown: String
    public let createdAtUnixMs: Int64
    public let confirmedAtUnixMs: Int64?

    fileprivate func confirms(_ reviewed: Self) -> Bool {
        confirmedAtUnixMs != nil && planID == reviewed.planID && revision == reviewed.revision
            && ownerUserID == reviewed.ownerUserID && projectResourceID == reviewed.projectResourceID
            && sourceSurveyID == reviewed.sourceSurveyID && sourceRunID == reviewed.sourceRunID
            && sourceConversationID == reviewed.sourceConversationID && createdAtUnixMs == reviewed.createdAtUnixMs
            && title == reviewed.title && markdown.utf8.elementsEqual(reviewed.markdown.utf8)
    }

    private enum CodingKeys: String, CodingKey {
        case revision, title, markdown
        case planID = "plan_id", ownerUserID = "owner_user_id", projectResourceID = "project_resource_id"
        case sourceConversationID = "source_conversation_id", sourceSurveyID = "source_survey_id", sourceRunID = "source_run_id"
        case createdAtUnixMs = "created_at_unix_ms", confirmedAtUnixMs = "confirmed_at_unix_ms"
    }
}

public struct NativeLocalAgentRequirementPlanClient: Sendable {
    private let host: any LocalAgentHostClientServicing
    public init(host: any LocalAgentHostClientServicing) { self.host = host }

    public func get(ownerUserID: String, survey: LocalAgentHostRequirementSurvey, revision: UInt64? = nil) async throws -> LocalAgentHostRequirementPlan? {
        guard survey.ownerUserID == ownerUserID else { throw NativeLocalAgentHostError.invalidResponse }
        let result: PlanResult = try await host.request(PlanCommand(
            type: "get_requirement_plan", ownerUserID: ownerUserID, surveyID: survey.id, revision: revision
        ))
        guard result.type == "requirement_plan" else { throw NativeLocalAgentHostError.invalidResponse }
        if let plan = result.plan {
            try await validate(plan, ownerUserID: ownerUserID, survey: survey)
            guard revision == nil || revision == plan.revision else { throw NativeLocalAgentHostError.invalidResponse }
        }
        return result.plan
    }

    /// Explicitly adopt an older successful survey reply. Reading never creates
    /// a proposal, and importing a proposal is not confirmation or execution.
    public func saveSourceReply(ownerUserID: String, survey: LocalAgentHostRequirementSurvey, markdown: String) async throws -> LocalAgentHostRequirementPlan {
        guard survey.ownerUserID == ownerUserID, survey.status == .resolved else { throw NativeLocalAgentHostError.invalidResponse }
        let reply = try await NativeLocalAgentRequirementSurveyClient(host: host).followUp(ownerUserID: ownerUserID, survey: survey)
        guard reply == .completed(markdown) else { throw NativeLocalAgentHostError.invalidResponse }
        let result: PlanResult = try await host.request(PlanCommand(
            type: "save_requirement_plan", ownerUserID: ownerUserID, surveyID: survey.id,
            sourceRunID: survey.sourceRunID, expectedRevision: 0, markdown: markdown
        ))
        guard result.type == "requirement_plan", let plan = result.plan else { throw NativeLocalAgentHostError.invalidResponse }
        try await validate(plan, ownerUserID: ownerUserID, survey: survey)
        guard plan.revision == 1, plan.sourceRunID == survey.sourceRunID,
              plan.sourceConversationID == survey.sourceConversationID,
              plan.markdown == markdown.trimmingCharacters(in: .whitespacesAndNewlines), plan.confirmedAtUnixMs == nil else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        return plan
    }

    /// Human-only UI command. No corresponding model tool is advertised.
    public func confirm(ownerUserID: String, survey: LocalAgentHostRequirementSurvey, plan: LocalAgentHostRequirementPlan, item: RequirementSummary? = nil) async throws -> LocalAgentHostRequirementPlan {
        try await validate(plan, ownerUserID: ownerUserID, survey: survey)
        if let item {
            guard item.id == survey.id, item.matches(plan), item.phase == "review",
                  item.markdown_sha256 != nil, item.binding_version != nil else { throw NativeLocalAgentHostError.invalidResponse }
        }
        let result: PlanResult = try await host.request(PlanCommand(
            type: "confirm_requirement_plan", ownerUserID: ownerUserID, surveyID: survey.id, expectedRevision: plan.revision,
            expectedMarkdownSHA256: item?.markdown_sha256, expectedBindingVersion: item?.binding_version
        ))
        guard result.type == "requirement_plan", let confirmed = result.plan else { throw NativeLocalAgentHostError.invalidResponse }
        try await validate(confirmed, ownerUserID: ownerUserID, survey: survey)
        guard confirmed.confirms(plan) else { throw NativeLocalAgentHostError.invalidResponse }
        return confirmed
    }

    /// A write can commit even when its response is lost. Re-read the exact revision before
    /// surfacing failure so the UI never asks the user to confirm an already confirmed plan.
    public func confirmReconciled(ownerUserID: String, survey: LocalAgentHostRequirementSurvey, plan: LocalAgentHostRequirementPlan, item: RequirementSummary? = nil) async throws -> LocalAgentHostRequirementPlan {
        do {
            return try await confirm(ownerUserID: ownerUserID, survey: survey, plan: plan, item: item)
        } catch {
            if let current = try? await get(ownerUserID: ownerUserID, survey: survey),
               current.confirms(plan) {
                return current
            }
            throw error
        }
    }

    public func sourceFollowUp(ownerUserID: String, plan: LocalAgentHostRequirementPlan) async throws -> RequirementSurveyFollowUp {
        guard plan.ownerUserID == ownerUserID else { throw NativeLocalAgentHostError.invalidResponse }
        let run = try await NativeLocalAgentRuntimeClient(host: host).run(ownerUserID: ownerUserID, runID: plan.sourceRunID)
        guard case let .object(input) = run.input else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        let isTeamTodo: Bool
        if case let .object(team)? = input["team_executor_context"] {
            isTeamTodo = run.profileKey == "task_execution"
                && run.ownerEntityType == "conversation_turn"
                && input["conversation_id"] == .string(plan.sourceConversationID)
                && team["project_id"] == .string(plan.projectResourceID)
        } else {
            isTeamTodo = false
        }
        guard run.ownerUserID == ownerUserID, run.runID == plan.sourceRunID,
              (run.profileKey == "main_chat" && run.ownerEntityType == "conversation_turn"
                && input["conversation_id"] == .string(plan.sourceConversationID))
                || (run.profileKey == "task_execution" && run.ownerEntityType == "task"
                    && input["source_conversation_id"] == .string(plan.sourceConversationID))
                || isTeamTodo else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        return RequirementSurveyFollowUp.project(run)
    }

    private func validate(_ plan: LocalAgentHostRequirementPlan, ownerUserID: String, survey: LocalAgentHostRequirementSurvey) async throws {
        guard survey.ownerUserID == ownerUserID, plan.ownerUserID == ownerUserID,
              plan.projectResourceID == survey.projectResourceID, plan.revision > 0,
              !plan.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        if plan.sourceSurveyID != survey.id || plan.planID != "requirement-plan:\(survey.id)" {
            let page = try await NativeLocalAgentRequirementSurveyClient(host: host)
                .inbox(owner: ownerUserID, project: survey.projectResourceID, survey: survey.id, limit: 1)
            guard let item = page.items.first, item.plan_id == plan.planID,
                  item.evidence_ids.contains(survey.id), item.evidence_ids.contains(plan.sourceSurveyID)
            else { throw NativeLocalAgentHostError.invalidResponse }
        }
    }
}

private struct PlanCommand: Encodable, Sendable {
    let type: String
    let ownerUserID: String
    let surveyID: String
    var revision: UInt64? = nil
    var sourceRunID: String? = nil
    var expectedRevision: UInt64? = nil
    var markdown: String? = nil
    var expectedMarkdownSHA256: String? = nil
    var expectedBindingVersion: UInt64? = nil
    private enum CodingKeys: String, CodingKey {
        case type, revision, markdown
        case expectedMarkdownSHA256 = "expected_markdown_sha256", expectedBindingVersion = "expected_binding_version"
        case ownerUserID = "owner_user_id", surveyID = "survey_id", sourceRunID = "source_run_id", expectedRevision = "expected_revision"
    }
}

private struct PlanResult: Decodable, Sendable {
    let type: String
    let plan: LocalAgentHostRequirementPlan?
}
