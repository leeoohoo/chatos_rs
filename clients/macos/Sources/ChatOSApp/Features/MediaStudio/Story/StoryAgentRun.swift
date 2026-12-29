import ChatOSAgentRuntime
import ChatOSCore
import Foundation

struct StoryAgentRun: Codable, Equatable, Identifiable, Sendable {
    enum Stage: String, Codable, Sendable { case outline, refine }
    struct Receipt: Codable, Equatable, Sendable {
        let name: String
        let arguments: String
        let outcome: AgentToolOutcome
    }
    var version = 1
    var id: UUID { checkpoint.id }
    let owner: String
    let projectID: UUID
    let stage: Stage
    let targetIDs: [String]
    let baseDigest: String
    let cloudMemory: Bool
    let consentAt: Date
    var policy: AgentRunPolicy
    var checkpoint: AgentRunCheckpoint
    var draft: StoryProject
    var readThrough = 0
    var toolReceipts: [String: Receipt] = [:]
    var events: [AgentRunEvent] = []
    var applied = false
    /// A recoverable draft can be dismissed without pretending that it was applied.
    /// Optional keeps existing version-1 run files backward compatible.
    var abandonedAt: Date?
    var updatedAt = Date()

    init(project: StoryProject, owner: String, stage: Stage, targetIDs: [String], policy: AgentRunPolicy,
         userIdeas: String = "") throws {
        try project.validate(); try policy.validate()
        guard !project.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw StoryError.invalidProject }
        if stage == .outline {
            guard project.segments.isEmpty else { throw StoryError.invalidPlan }
        } else {
            guard !targetIDs.isEmpty, Set(targetIDs).count == targetIDs.count,
                  targetIDs.allSatisfy({ id in
                      project.segments.contains {
                          $0.id == id && ($0.video != nil || (!$0.hasVideoJob && $0.video == nil))
                      }
                  }) else { throw StoryError.invalidPlan }
        }
        var preparedDraft = project
        if stage == .refine {
            for id in targetIDs {
                guard let index = preparedDraft.segments.firstIndex(where: { $0.id == id }) else {
                    throw StoryError.invalidPlan
                }
                // Completed videos remain in the canonical project until this planning run
                // successfully applies. The draft keeps them as archived, recoverable versions.
                preparedDraft.segments[index].archiveCompletedVideoForRegeneration()
                // Regeneration is isolated in the run draft. Existing image versions remain
                // available, but a newly applied prompt must be explicitly confirmed again.
                preparedDraft.segments[index].detail = nil
                preparedDraft.segments[index].confirmedFrameID = nil
                preparedDraft.segments[index].confirmedLastFrameID = nil
                preparedDraft.segments[index].useLastFrameForVideo = false
            }
        }
        self.owner = owner; self.projectID = project.id; self.stage = stage; self.targetIDs = targetIDs
        self.baseDigest = try Self.digest(project); self.cloudMemory = true; self.consentAt = Date()
        self.policy = policy; self.draft = preparedDraft
        self.checkpoint = .init(scope: "story:\(owner):\(project.id):\(baseDigest):\(UUID())", messages: [
            .init(role: .system, content: StoryAgentTools.systemPrompt(for: project)),
            .init(role: .user, content: StoryAgentTools.goalPrompt(
                stage: stage, sourceLength: project.source.count, targetCount: targetIDs.count,
                userIdeas: userIdeas
            )),
        ])
    }
    var canResume: Bool { !applied && abandonedAt == nil && checkpoint.status != .completed }
    static func digest(_ project: StoryProject) throws -> String {
        try StoryProjectFingerprint.current(project)
    }
    /// Digest written by builds that persisted the derived duration-capability snapshot.
    /// Keep this reader for interrupted planning and media batches created by those builds.
    static func legacyDigestIncludingCapabilities(_ project: StoryProject) throws -> String {
        try StoryProjectFingerprint.legacyIncludingCapabilities(project)
    }
    static func matchesPersistedDigest(_ persistedDigest: String, project: StoryProject) throws -> Bool {
        try StoryProjectFingerprint.matches(persistedDigest, project: project)
    }
    func validate(owner: String, projectID: UUID) throws {
        guard version == 1, self.owner == owner, self.projectID == projectID, draft.id == projectID,
              !(applied && abandonedAt != nil),
              readThrough >= 0, readThrough <= draft.source.count, events.count <= 20_000 else { throw StoryAgentError.invalidRun }
        try draft.validate(); try policy.validate()
    }
}

extension StoryAgentRun {
    var planningSnapshot: StoryPlanningRunSnapshot {
        let status: StoryPlanningRunStatus = switch checkpoint.status {
        case .ready: .ready
        case .running: .running
        case .paused: .paused
        case .completed: .completed
        case .failed, .superseded: .failed
        case .needsReview: .needsReview
        case .limitReached: .limitReached
        }
        return StoryPlanningRunSnapshot(
            id: id,
            ownerUserID: owner,
            projectID: projectID,
            stage: stage == .outline ? .outline : .refine,
            targetIDs: targetIDs,
            baseProjectFingerprint: baseDigest,
            draft: draft,
            events: events.map {
                .init(
                    id: $0.id,
                    date: $0.date,
                    kind: $0.kind,
                    detail: $0.detail,
                    modelCalls: $0.modelCalls
                )
            },
            status: status,
            stopReason: checkpoint.stopReason,
            modelCalls: checkpoint.modelCalls,
            usesCloudMemory: cloudMemory,
            applied: applied,
            abandonedAt: abandonedAt,
            updatedAt: updatedAt
        )
    }
}

enum StoryAgentError: LocalizedError {
    case invalidRun, projectChanged, incompletePlan, unavailable, wrongStage, forbiddenTarget
    var errorDescription: String? {
        switch self {
        case .invalidRun: "剧情运行记录无效，原文件已保留。"
        case .projectChanged: "项目已被修改，不能覆盖或恢复旧规划；请保留原草稿并启动新的规划。"
        case .incompletePlan: "计划尚未完成：必须读完原文、连续覆盖全剧，并保存本阶段所有目标。"
        case .unavailable: "当前剧情服务没有接入公共 Agent 循环。"
        case .wrongStage: "此工具不属于当前规划阶段。"
        case .forbiddenTarget: "目标不在本次授权范围内，或已经存在不可覆盖的结果。"
        }
    }
}
