import ChatOSCore
import CryptoKit
import Foundation

extension StoryProjectStore {
    /// Creates one durable, ID-addressed intent from the latest manifest. The store actor
    /// serializes this tiny transaction while the expensive provider calls remain concurrent.
    func beginAssetImageGeneration(projectID: UUID, resourceID: String, attemptID: UUID,
                                   owner: String) throws -> AssetImageGenerationIntent {
        var project = try loadProject(projectID: projectID, owner: owner)
        guard var resource = project.resource(id: resourceID) else { throw StoryError.invalidPlan }
        guard resource.media.generationAttemptID == nil else { throw StoryError.unresolvedSubmission }
        resource.media.generationAttemptID = attemptID
        try project.replaceResource(resource)
        project.updatedAt = Date()
        try save(project, owner: owner)
        return .init(project: project, resource: resource, attemptID: attemptID)
    }

    /// Merges a completed image into the latest manifest instead of replacing the whole
    /// project snapshot. A late or mismatched task can therefore never write into another
    /// resource, and reverse-order completions preserve every result.
    func completeAssetImageGeneration(_ data: Data, mimeType: String, projectID: UUID,
                                      resourceID: String, attemptID: UUID,
                                      providerResultID: String?, providerAssetID: String?,
                                      owner: String) throws -> (StoryProject, StoryImage) {
        var project = try loadProject(projectID: projectID, owner: owner)
        guard var resource = project.resource(id: resourceID),
              resource.media.generationAttemptID == attemptID else {
            throw StoryError.unresolvedSubmission
        }
        let image = try saveImage(data, mimeType: mimeType, projectID: projectID, owner: owner,
                                  sourceResourceID: resourceID, generationAttemptID: attemptID,
                                  providerResultID: providerResultID, providerAssetID: providerAssetID)
        resource.media.images.append(image)
        resource.media.generationAttemptID = nil
        let automaticallyConfirmed = resource.media.confirmedImageID == nil
        if automaticallyConfirmed { resource.media.confirmedImageID = image.id }
        try project.replaceResource(resource)
        if automaticallyConfirmed {
            for index in project.segments.indices
                where project.segments[index].resourceIDs.contains(resourceID)
                    && !project.segments[index].hasVideoJob {
                project.segments[index].confirmedFrameID = nil
                project.segments[index].confirmedLastFrameID = nil
            }
        }
        project.updatedAt = Date()
        try save(project, owner: owner)
        return (project, image)
    }

    func completeAssetImageGeneration(_ file: GeneratedMediaFile, mimeType: String,
                                      projectID: UUID, resourceID: String, attemptID: UUID,
                                      providerResultID: String?, providerAssetID: String?,
                                      owner: String) async throws -> (StoryProject, StoryImage) {
        let current = try loadProject(projectID: projectID, owner: owner)
        guard current.resource(id: resourceID)?.media.generationAttemptID == attemptID else {
            throw StoryError.unresolvedSubmission
        }
        let image = try await saveImage(
            file,
            mimeType: mimeType,
            projectID: projectID,
            owner: owner,
            sourceResourceID: resourceID,
            generationAttemptID: attemptID,
            providerResultID: providerResultID,
            providerAssetID: providerAssetID
        )
        do {
            var project = try loadProject(projectID: projectID, owner: owner)
            guard var resource = project.resource(id: resourceID),
                  resource.media.generationAttemptID == attemptID else {
                throw StoryError.unresolvedSubmission
            }
            resource.media.images.append(image)
            resource.media.generationAttemptID = nil
            let automaticallyConfirmed = resource.media.confirmedImageID == nil
            if automaticallyConfirmed { resource.media.confirmedImageID = image.id }
            try project.replaceResource(resource)
            if automaticallyConfirmed {
                for index in project.segments.indices
                    where project.segments[index].resourceIDs.contains(resourceID)
                        && !project.segments[index].hasVideoJob {
                    project.segments[index].confirmedFrameID = nil
                    project.segments[index].confirmedLastFrameID = nil
                }
            }
            project.updatedAt = Date()
            try save(project, owner: owner)
            return (project, image)
        } catch {
            try? FileManager.default.removeItem(at: fileURL(
                image.filename, projectID: projectID, owner: owner
            ))
            throw error
        }
    }

    func beginFrameImageGeneration(projectID: UUID, segmentID: String, role: StoryFrameRole,
                                   attemptID: UUID, owner: String) throws -> FrameImageGenerationIntent {
        var project = try loadProject(projectID: projectID, owner: owner)
        guard let index = project.segments.firstIndex(where: { $0.id == segmentID }),
              !project.segments[index].hasVideoJob else { throw StoryError.invalidPlan }
        switch role {
        case .first:
            guard project.segments[index].firstFrames.generationAttemptID == nil else { throw StoryError.unresolvedSubmission }
            project.segments[index].firstFrames.generationAttemptID = attemptID
        case .last:
            guard project.segments[index].lastFrames.generationAttemptID == nil else { throw StoryError.unresolvedSubmission }
            project.segments[index].lastFrames.generationAttemptID = attemptID
        }
        StoryContinuityContext.reconcileInheritedFirstFrames(&project)
        project.updatedAt = Date()
        try save(project, owner: owner)
        return .init(project: project, segment: project.segments[index], role: role, attemptID: attemptID)
    }

    func completeFrameImageGeneration(_ data: Data, mimeType: String, projectID: UUID,
                                      segmentID: String, role: StoryFrameRole, attemptID: UUID,
                                      providerResultID: String?, providerAssetID: String?,
                                      owner: String) throws -> (StoryProject, StoryImage) {
        var project = try loadProject(projectID: projectID, owner: owner)
        guard let index = project.segments.firstIndex(where: { $0.id == segmentID }) else { throw StoryError.invalidPlan }
        let matchesAttempt = role == .first
            ? project.segments[index].firstFrames.generationAttemptID == attemptID
            : project.segments[index].lastFrames.generationAttemptID == attemptID
        guard matchesAttempt else { throw StoryError.unresolvedSubmission }
        let image = try saveImage(data, mimeType: mimeType, projectID: projectID, owner: owner,
                                  sourceResourceID: segmentID, generationAttemptID: attemptID,
                                  providerResultID: providerResultID, providerAssetID: providerAssetID)
        switch role {
        case .first:
            project.segments[index].firstFrames.images.append(image)
            project.segments[index].firstFrames.generationAttemptID = nil
            if project.segments[index].firstFrames.confirmedImageID == nil {
                project.segments[index].firstFrames.confirmedImageID = image.id
                project.segments[index].inheritedFirstFrameSourceSegmentID = nil
            }
        case .last:
            project.segments[index].lastFrames.images.append(image)
            project.segments[index].lastFrames.generationAttemptID = nil
            if project.segments[index].lastFrames.confirmedImageID == nil {
                project.segments[index].lastFrames.confirmedImageID = image.id
            }
        }
        StoryContinuityContext.reconcileInheritedFirstFrames(&project)
        project.updatedAt = Date()
        try save(project, owner: owner)
        return (project, image)
    }

    func completeFrameImageGeneration(_ file: GeneratedMediaFile, mimeType: String,
                                      projectID: UUID, segmentID: String, role: StoryFrameRole,
                                      attemptID: UUID, providerResultID: String?,
                                      providerAssetID: String?, owner: String) async throws
        -> (StoryProject, StoryImage) {
        let current = try loadProject(projectID: projectID, owner: owner)
        guard let currentIndex = current.segments.firstIndex(where: { $0.id == segmentID })
        else { throw StoryError.invalidPlan }
        let currentMatches = role == .first
            ? current.segments[currentIndex].firstFrames.generationAttemptID == attemptID
            : current.segments[currentIndex].lastFrames.generationAttemptID == attemptID
        guard currentMatches else { throw StoryError.unresolvedSubmission }

        let image = try await saveImage(
            file,
            mimeType: mimeType,
            projectID: projectID,
            owner: owner,
            sourceResourceID: segmentID,
            generationAttemptID: attemptID,
            providerResultID: providerResultID,
            providerAssetID: providerAssetID
        )
        do {
            var project = try loadProject(projectID: projectID, owner: owner)
            guard let index = project.segments.firstIndex(where: { $0.id == segmentID }) else {
                throw StoryError.invalidPlan
            }
            let matchesAttempt = role == .first
                ? project.segments[index].firstFrames.generationAttemptID == attemptID
                : project.segments[index].lastFrames.generationAttemptID == attemptID
            guard matchesAttempt else { throw StoryError.unresolvedSubmission }
            switch role {
            case .first:
                project.segments[index].firstFrames.images.append(image)
                project.segments[index].firstFrames.generationAttemptID = nil
                if project.segments[index].firstFrames.confirmedImageID == nil {
                    project.segments[index].firstFrames.confirmedImageID = image.id
                    project.segments[index].inheritedFirstFrameSourceSegmentID = nil
                }
            case .last:
                project.segments[index].lastFrames.images.append(image)
                project.segments[index].lastFrames.generationAttemptID = nil
                if project.segments[index].lastFrames.confirmedImageID == nil {
                    project.segments[index].lastFrames.confirmedImageID = image.id
                }
            }
            StoryContinuityContext.reconcileInheritedFirstFrames(&project)
            project.updatedAt = Date()
            try save(project, owner: owner)
            return (project, image)
        } catch {
            try? FileManager.default.removeItem(at: fileURL(
                image.filename, projectID: projectID, owner: owner
            ))
            throw error
        }
    }
}
