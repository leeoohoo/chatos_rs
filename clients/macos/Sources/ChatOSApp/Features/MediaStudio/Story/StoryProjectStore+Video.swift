import ChatOSCore
import CryptoKit
import Foundation

extension StoryProjectStore {
    /// Persists the per-segment video intent against the latest project manifest. Other
    /// segments may begin or finish concurrently without replacing this segment's state.
    func beginVideoGeneration(projectID: UUID, segmentID: String, attempt: StoryVideoAttempt,
                              owner: String) throws -> VideoGenerationIntent {
        var project = try loadProject(projectID: projectID, owner: owner)
        guard let index = project.segments.firstIndex(where: { $0.id == segmentID }),
              project.segments[index].isReady else { throw StoryError.invalidPlan }
        project.segments[index].attempt = attempt
        project.segments[index].error = nil
        project.updatedAt = Date()
        try save(project, owner: owner)
        return .init(project: project, segment: project.segments[index], attempt: attempt)
    }

    /// Atomically changes the Story manifest from the legacy attempt writer to a stable
    /// MediaJobStore association. The caller must stage the matching job first and activate it
    /// only after this commit succeeds. An exact retry after a crash is a read-only success.
    func handoffVideoGenerationToMediaJob(
        projectID: UUID,
        segmentID: String,
        expectedAttempt: StoryVideoAttempt,
        owner: String
    ) throws -> StoryProject {
        var project = try loadProject(projectID: projectID, owner: owner)
        guard let index = project.segments.firstIndex(where: { $0.id == segmentID }) else {
            throw StoryError.invalidPlan
        }
        if project.segments[index].videoJobRecordID == expectedAttempt.id {
            guard project.version == 3, project.segments[index].attempt == nil else {
                throw StoryError.unresolvedSubmission
            }
            return project
        }
        guard project.segments[index].videoJobRecordID == nil,
              project.segments[index].video == nil,
              project.segments[index].attempt == expectedAttempt else {
            throw StoryError.unresolvedSubmission
        }
        project.version = 3
        project.segments[index].videoJobRecordID = expectedAttempt.id
        project.segments[index].attempt = nil
        project.updatedAt = Date()
        try save(project, owner: owner)
        return project
    }

    func updateVideoGenerationProgress(_ progress: VideoGenerationProgress, projectID: UUID,
                                       segmentID: String, attemptID: UUID,
                                       owner: String) throws -> StoryProject {
        var project = try loadProject(projectID: projectID, owner: owner)
        guard let index = project.segments.firstIndex(where: { $0.id == segmentID }),
              project.segments[index].attempt?.id == attemptID else {
            throw StoryError.unresolvedSubmission
        }
        var changed = false
        if let jobID = progress.jobID {
            let existing = project.segments[index].attempt?.jobID
            guard existing == nil || existing == jobID else { throw StoryError.invalidPlan }
            if existing != jobID {
                project.segments[index].attempt?.jobID = jobID
                changed = true
            }
        }
        if project.segments[index].attempt?.status != progress.status {
            project.segments[index].attempt?.status = progress.status
            changed = true
        }
        guard changed else { return project }
        project.updatedAt = Date()
        try save(project, owner: owner)
        return project
    }

    func completeVideoGeneration(_ result: VideoGenerationResult, projectID: UUID,
                                 segmentID: String, attemptID: UUID,
                                 owner: String) async throws -> (StoryProject, StoryVideo) {
        var project = try loadProject(projectID: projectID, owner: owner)
        guard let index = project.segments.firstIndex(where: { $0.id == segmentID }),
              project.segments[index].attempt?.id == attemptID else {
            throw StoryError.unresolvedSubmission
        }
        let video = try await saveVideo(result, projectID: projectID, owner: owner)
        project.segments[index].video = video
        project.segments[index].attempt?.status = "completed"
        project.segments[index].error = nil
        project.updatedAt = Date()
        try save(project, owner: owner)
        return (project, video)
    }

    /// Finalizes a video only while the Story manifest still points at the matching durable
    /// MediaJobStore record. Replaying the same provider result after a crash is read-only and
    /// reuses the already committed file instead of producing another local copy.
    func completeVideoGenerationFromMediaJob(
        _ result: VideoGenerationResult,
        projectID: UUID,
        segmentID: String,
        jobRecordID: UUID,
        owner: String
    ) async throws -> (StoryProject, StoryVideo) {
        var project = try loadProject(projectID: projectID, owner: owner)
        guard let initialIndex = project.segments.firstIndex(where: { $0.id == segmentID }),
              project.segments[initialIndex].videoJobRecordID == jobRecordID,
              project.segments[initialIndex].attempt == nil else {
            throw StoryError.unresolvedSubmission
        }
        if let existing = project.segments[initialIndex].video {
            guard existing.jobID == result.id else { throw StoryError.unresolvedSubmission }
            return (project, existing)
        }

        let candidate = try await saveVideo(result, projectID: projectID, owner: owner)
        let candidateURL = try fileURL(candidate.filename, projectID: projectID, owner: owner)
        do {
            // `saveVideo` suspends for bounded file I/O. Re-read the manifest so a concurrent
            // replay cannot overwrite a result that won the race while this actor was reentrant.
            project = try loadProject(projectID: projectID, owner: owner)
            guard let index = project.segments.firstIndex(where: { $0.id == segmentID }),
                  project.segments[index].videoJobRecordID == jobRecordID,
                  project.segments[index].attempt == nil else {
                throw StoryError.unresolvedSubmission
            }
            if let existing = project.segments[index].video {
                guard existing.jobID == result.id else { throw StoryError.unresolvedSubmission }
                try? FileManager.default.removeItem(at: candidateURL)
                return (project, existing)
            }
            project.segments[index].video = candidate
            project.segments[index].error = nil
            project.updatedAt = Date()
            try save(project, owner: owner)
            return (project, candidate)
        } catch {
            try? FileManager.default.removeItem(at: candidateURL)
            throw error
        }
    }

    /// Saves the frame decoded from a completed local video without replacing the
    /// pre-generated tail that was confirmed as guidance for the video provider.
    func applyActualVideoLastFrame(_ data: Data, projectID: UUID, segmentID: String,
                                   videoJobID: String, owner: String,
                                   forceNew: Bool = false) throws -> (StoryProject, StoryImage) {
        var project = try loadProject(projectID: projectID, owner: owner)
        guard let index = project.segments.firstIndex(where: { $0.id == segmentID }),
              project.segments[index].video?.jobID == videoJobID else {
            throw StoryError.unresolvedSubmission
        }
        if !forceNew, let existing = project.segments[index].lastFrames.images.first(where: {
            $0.derivedFromVideoJobID == videoJobID
        }) {
            project.segments[index].actualVideoLastFrameID = existing.id
            StoryContinuityContext.reconcileInheritedFirstFrames(&project)
            project.updatedAt = Date()
            try save(project, owner: owner)
            return (project, existing)
        }
        let image = try saveImage(
            data, mimeType: "image/png", projectID: projectID, owner: owner,
            sourceResourceID: segmentID, providerResultID: videoJobID,
            providerAssetID: "video-last-frame", derivedFromVideoJobID: videoJobID
        )
        project.segments[index].lastFrames.images.append(image)
        project.segments[index].actualVideoLastFrameID = image.id
        StoryContinuityContext.reconcileInheritedFirstFrames(&project)
        project.updatedAt = Date()
        try save(project, owner: owner)
        return (project, image)
    }

    func applyActualVideoLastFrame(
        _ file: GeneratedMediaFile,
        projectID: UUID,
        segmentID: String,
        videoJobID: String,
        owner: String,
        forceNew: Bool = false
    ) async throws -> (StoryProject, StoryImage) {
        var project = try loadProject(projectID: projectID, owner: owner)
        guard let initialIndex = project.segments.firstIndex(where: { $0.id == segmentID }),
              project.segments[initialIndex].video?.jobID == videoJobID else {
            throw StoryError.unresolvedSubmission
        }
        if !forceNew, let existing = project.segments[initialIndex].lastFrames.images.first(where: {
            $0.derivedFromVideoJobID == videoJobID
        }) {
            project.segments[initialIndex].actualVideoLastFrameID = existing.id
            StoryContinuityContext.reconcileInheritedFirstFrames(&project)
            project.updatedAt = Date()
            try save(project, owner: owner)
            return (project, existing)
        }

        let image = try await saveImage(
            file,
            mimeType: "image/png",
            projectID: projectID,
            owner: owner,
            sourceResourceID: segmentID,
            providerResultID: videoJobID,
            providerAssetID: "video-last-frame",
            derivedFromVideoJobID: videoJobID
        )
        let imageURL = try fileURL(image.filename, projectID: projectID, owner: owner)
        do {
            project = try loadProject(projectID: projectID, owner: owner)
            guard let index = project.segments.firstIndex(where: { $0.id == segmentID }),
                  project.segments[index].video?.jobID == videoJobID else {
                throw StoryError.unresolvedSubmission
            }
            if !forceNew, let existing = project.segments[index].lastFrames.images.first(where: {
                $0.derivedFromVideoJobID == videoJobID
            }) {
                try? FileManager.default.removeItem(at: imageURL)
                project.segments[index].actualVideoLastFrameID = existing.id
                StoryContinuityContext.reconcileInheritedFirstFrames(&project)
                project.updatedAt = Date()
                try save(project, owner: owner)
                return (project, existing)
            }
            project.segments[index].lastFrames.images.append(image)
            project.segments[index].actualVideoLastFrameID = image.id
            StoryContinuityContext.reconcileInheritedFirstFrames(&project)
            project.updatedAt = Date()
            try save(project, owner: owner)
            return (project, image)
        } catch {
            try? FileManager.default.removeItem(at: imageURL)
            throw error
        }
    }

    func failVideoGeneration(_ error: String, projectID: UUID, segmentID: String,
                             attemptID: UUID, owner: String) throws -> StoryProject {
        var project = try loadProject(projectID: projectID, owner: owner)
        guard let index = project.segments.firstIndex(where: { $0.id == segmentID }),
              project.segments[index].attempt?.id == attemptID else {
            throw StoryError.unresolvedSubmission
        }
        project.segments[index].error = error
        project.updatedAt = Date()
        try save(project, owner: owner)
        return project
    }

    /// Persists only the Story-facing error after MediaJobStore has become the sole task
    /// owner. It never recreates a legacy attempt or changes the durable record association.
    func failVideoGenerationFromMediaJob(
        _ error: String,
        projectID: UUID,
        segmentID: String,
        jobRecordID: UUID,
        owner: String
    ) throws -> StoryProject {
        var project = try loadProject(projectID: projectID, owner: owner)
        guard let index = project.segments.firstIndex(where: { $0.id == segmentID }),
              project.segments[index].videoJobRecordID == jobRecordID,
              project.segments[index].attempt == nil,
              project.segments[index].video == nil else {
            throw StoryError.unresolvedSubmission
        }
        guard project.segments[index].error != error else { return project }
        project.segments[index].error = error
        project.updatedAt = Date()
        try save(project, owner: owner)
        return project
    }

    /// Clears a Story association only after MediaJobStore has durably terminalized the exact
    /// record. A nil association is accepted as an idempotent replay after a prior successful
    /// commit; a different record is never cleared.
    func releaseVideoJobAfterVerification(
        projectID: UUID,
        segmentID: String,
        jobRecordID: UUID,
        owner: String
    ) throws -> StoryProject {
        var project = try loadProject(projectID: projectID, owner: owner)
        guard let index = project.segments.firstIndex(where: { $0.id == segmentID }),
              project.segments[index].attempt == nil,
              project.segments[index].video == nil else {
            throw StoryError.unresolvedSubmission
        }
        if project.segments[index].videoJobRecordID == nil {
            return project
        }
        guard project.segments[index].videoJobRecordID == jobRecordID else {
            throw StoryError.unresolvedSubmission
        }
        project.segments[index].videoJobRecordID = nil
        project.segments[index].error = nil
        project.updatedAt = Date()
        try save(project, owner: owner)
        return project
    }

    /// A deterministic failure before the provider POST must release the local intent. Keeping
    /// it would falsely ask the user to recover a task ID that can never exist.
    func failVideoGenerationBeforeSubmission(_ error: String, projectID: UUID, segmentID: String,
                                             attemptID: UUID, owner: String) throws -> StoryProject {
        var project = try loadProject(projectID: projectID, owner: owner)
        guard let index = project.segments.firstIndex(where: { $0.id == segmentID }) else {
            throw StoryError.invalidPlan
        }
        if let attempt = project.segments[index].attempt {
            guard attempt.id == attemptID, attempt.jobID == nil else {
                throw StoryError.unresolvedSubmission
            }
            project.segments[index].attempt = nil
        }
        project.segments[index].error = error
        project.updatedAt = Date()
        try save(project, owner: owner)
        return project
    }
}
