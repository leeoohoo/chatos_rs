import AppKit
import ChatOSCore
import ChatOSAgentRuntime
import Combine
import Foundation

extension StoryStudioViewModel {
    func planOutline(userIdeas: String = "") {
        guard let project, project.segments.isEmpty, !project.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if supportsAgentPlanning { startAgent(stage: .outline, targets: [], userIdeas: userIdeas); return }
        guard let planner else { errorMessage = StoryError.unavailable.localizedDescription; return }
        let projectMutation = projectMutation
        let preserving = Set(activeVideoGenerations.lazy.filter { $0.projectID == project.id }.map(\.segmentID))
        run("正在分析完整剧情并规划分段") { [weak self, planner, projectMutation] owner, token in
            let request = try StoryPlanningTools.outlineRequest(project, userIdeas: userIdeas)
            let data = try await planner.plan(request)
            let next = try StoryPlanningTools.applyOutline(data, to: project)
            let command = try StoryProjectEditCommand(
                base: project,
                project: next,
                preservingVideoSegmentIDs: preserving
            )
            let saved = try await projectMutation.persistEdit(
                command,
                ownerUserID: owner
            )
            guard let self, self.session == token else { return }
            self.publishProject(saved, token: token)
            self.selectedSegmentID = saved.segments.first?.id
        }
    }

    func refineSegments(_ ids: [String], userIdeas: String = "") {
        guard let project else { return }
        let targets = project.segments.filter {
            ids.contains($0.id) && $0.detail == nil && !$0.hasVideoJob && $0.video == nil
        }.map(\.id)
        guard !targets.isEmpty else { return }
        if supportsAgentPlanning {
            startAgent(stage: .refine, targets: targets, userIdeas: userIdeas); return
        }
        guard let planner else { errorMessage = StoryError.unavailable.localizedDescription; return }
        let projectMutation = projectMutation
        let storyMediaConfirmation = storyMediaConfirmation
        let preserving = Set(activeVideoGenerations.lazy.filter { $0.projectID == project.id }.map(\.segmentID))
        run("逐段细化镜头计划") { [weak self, planner, projectMutation, storyMediaConfirmation] owner, token in
            _ = try await Self.performSegmentPlanning(
                project: project,
                targets: targets,
                regenerate: false,
                userIdeas: userIdeas,
                owner: owner,
                planner: planner,
                projectMutation: projectMutation,
                storyMediaConfirmation: storyMediaConfirmation,
                preservingVideoSegmentIDs: preserving,
                shouldPause: { [weak self] in
                    guard let self else { return true }
                    return await self.shouldPauseAgent(token)
                },
                progress: { [weak self] value in await self?.setStoryOperation(value, token: token) },
                publish: { [weak self] value in await self?.publishProject(value, token: token) }
            )
        }
    }

    func regenerateSegmentPlans(_ ids: [String], userIdeas: String = "") {
        guard let project else { return }
        let targets = project.segments.filter {
            ids.contains($0.id) && $0.detail != nil
                && ($0.video != nil || (!$0.hasVideoJob && $0.video == nil))
        }.map(\.id)
        guard !targets.isEmpty else { return }
        if supportsAgentPlanning {
            startAgent(stage: .refine, targets: targets, userIdeas: userIdeas)
            return
        }
        guard let planner else { errorMessage = StoryError.unavailable.localizedDescription; return }
        let projectMutation = projectMutation
        let storyMediaConfirmation = storyMediaConfirmation
        let preserving = Set(activeVideoGenerations.lazy.filter { $0.projectID == project.id }.map(\.segmentID))
        run("重新生成分段镜头计划") { [weak self, planner, projectMutation, storyMediaConfirmation] owner, token in
            _ = try await Self.performSegmentPlanning(
                project: project,
                targets: targets,
                regenerate: true,
                userIdeas: userIdeas,
                owner: owner,
                planner: planner,
                projectMutation: projectMutation,
                storyMediaConfirmation: storyMediaConfirmation,
                preservingVideoSegmentIDs: preserving,
                shouldPause: { [weak self] in
                    guard let self else { return true }
                    return await self.shouldPauseAgent(token)
                },
                progress: { [weak self] value in await self?.setStoryOperation(value, token: token) },
                publish: { [weak self] value in await self?.publishProject(value, token: token) }
            )
        }
    }

    nonisolated private static func performSegmentPlanning(
        project: StoryProject,
        targets: [String],
        regenerate: Bool,
        userIdeas: String,
        owner: String,
        planner: any StoryPlanningServicing,
        projectMutation: StoryProjectMutationUseCase,
        storyMediaConfirmation: StoryMediaConfirmationUseCase,
        preservingVideoSegmentIDs: Set<String>,
        shouldPause: @escaping @Sendable () async -> Bool,
        progress: @escaping @Sendable (String) async -> Void,
        publish: @escaping @Sendable (StoryProject) async -> Void
    ) async throws -> StoryProject {
        var current = project
        for id in targets {
            try Task.checkCancellation()
            if await shouldPause() { break }
            guard let index = current.segments.firstIndex(where: { $0.id == id }) else { continue }
            if regenerate {
                guard current.segments[index].detail != nil,
                      current.segments[index].video != nil
                        || (!current.segments[index].hasVideoJob
                            && current.segments[index].video == nil) else { continue }
            } else {
                guard current.segments[index].detail == nil,
                      !current.segments[index].hasVideoJob,
                      current.segments[index].video == nil else { continue }
            }
            await progress(
                regenerate
                    ? "重新生成第 \(index + 1) / \(current.segments.count) 段"
                    : "细化第 \(index + 1) / \(current.segments.count) 段"
            )
            var next = current
            if regenerate {
                // This mutation remains local until the new plan succeeds and commits.
                next.segments[index].archiveCompletedVideoForRegeneration()
            }
            let request = try StoryPlanningTools.detailRequest(
                next,
                segmentID: id,
                userIdeas: userIdeas
            )
            let data = try await planner.plan(request)
            try Task.checkCancellation()
            let detail = try StoryPlanningTools.decodeDetail(
                data,
                duration: next.segments[index].seconds
            )
            next = try storyMediaConfirmation.applyingRefinedDetail(
                detail,
                segmentID: id,
                in: next
            )
            let command = try StoryProjectEditCommand(
                base: current,
                project: next,
                preservingVideoSegmentIDs: preservingVideoSegmentIDs
            )
            current = try await projectMutation.persistEdit(
                command,
                ownerUserID: owner
            )
            await publish(current)
        }
        return current
    }

    func setStoryOperation(_ value: String, token: UUID) {
        guard session == token else { return }
        operation = value
    }

    func saveSegment(_ edited: StorySegment, relations: [StorySegmentRelation]) {
        guard let project else { return }
        do {
            guard let next = try storyMediaConfirmation.applyingSegmentEdit(
                edited,
                relations: relations,
                to: project
            ) else { return }
            runCommit("保存分段", project: next)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setUseLastFrameForVideo(_ enabled: Bool, segmentID: String) {
        setVideoGuidanceMode(enabled ? .firstAndLastFrames : .firstFrame, segmentID: segmentID)
    }

    func setVideoGuidanceMode(_ mode: StoryVideoGuidanceMode, segmentID: String) {
        guard var next = project, let index = next.segments.firstIndex(where: { $0.id == segmentID }),
              !next.segments[index].hasVideoJob, next.segments[index].video == nil,
              next.segments[index].videoGuidanceMode != mode else { return }
        switch mode {
        case .firstFrame:
            break
        case .firstAndLastFrames:
            guard next.segments[index].lastFrame != nil else { return }
        case .previousVideo:
            guard index > 0, next.segments[index - 1].video != nil else { return }
        case .sourceVideo:
            guard next.segments[index].archivedVideos.last != nil else { return }
        }
        next.segments[index].videoGuidanceMode = mode
        runCommit("保存视频衔接方式", project: next)
    }

    func adjustSegmentDurationsForVideoModel(_ segmentIDs: Set<String>, model: MediaGenerationModel) {
        guard var next = project, model.id == next.models.videoModelID,
              !segmentIDs.isEmpty else { return }
        let supported = VideoGenerationProfile(modelName: model.modelName).durations.sorted()
        var changed = false
        for index in next.segments.indices where segmentIDs.contains(next.segments[index].id) {
            guard !next.segments[index].hasVideoJob, next.segments[index].video == nil,
                  next.segments[index].imageGenerationAttemptID == nil,
                  next.segments[index].lastFrameGenerationAttemptID == nil,
                  !supported.contains(next.segments[index].seconds),
                  let adjusted = supported.first(where: { $0 >= next.segments[index].seconds }) else { continue }
            let original = next.segments[index].seconds
            next.segments[index].seconds = adjusted
            if var detail = next.segments[index].detail,
               let lastIndex = detail.shots.indices.last,
               detail.shots[lastIndex].end == original {
                detail.shots[lastIndex].end = adjusted
                next.segments[index].detail = detail
            }
            for relationIndex in next.relations.indices
                where next.relations[relationIndex].segmentID == next.segments[index].id
                    && next.relations[relationIndex].endSecond == original {
                next.relations[relationIndex].endSecond = adjusted
            }
            changed = true
        }
        guard changed else { return }
        next.models.supportedVideoDurations = supported
        runCommit("调整为视频模型支持的时长", project: next)
    }

    func addSegment() {
        guard var next = project, !next.hasUnresolvedJobs, next.completedCount == 0 else { return }
        let end = next.source.count
        guard end > 0 else { return }
        next.segments.append(.init(id: UUID().uuidString, title: "新分段", synopsis: "请编辑本段剧情与镜头计划",
                                   sourceRange: .init(start: max(0, end - 1), end: end)))
        next = storyMediaConfirmation.invalidatingAllSegmentPlans(in: next)
        runCommit("添加分段", project: next) { viewModel, saved in
            viewModel.selectedSegmentID = saved.segments.last?.id
        }
    }

    func moveSegment(_ id: String, offset: Int) {
        guard var next = project, !next.hasUnresolvedJobs, next.completedCount == 0,
              let index = next.segments.firstIndex(where: { $0.id == id }), next.segments.indices.contains(index + offset) else { return }
        next.segments.swapAt(index, index + offset)
        next = storyMediaConfirmation.invalidatingAllSegmentPlans(in: next)
        runCommit("调整剧情顺序", project: next)
    }

    func removeSegment(_ id: String) {
        guard var next = project, !next.hasUnresolvedJobs, next.completedCount == 0 else { return }
        next.segments.removeAll { $0.id == id }
        next.relations.removeAll { $0.segmentID == id }
        next = storyMediaConfirmation.invalidatingAllSegmentPlans(in: next)
        runCommit("删除分段", project: next) { viewModel, saved in
            viewModel.selectedSegments.remove(id)
            viewModel.selectedSegmentID = saved.segments.first?.id
        }
    }
}
