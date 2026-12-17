import AppKit
import ChatOSCore
import ChatOSAgentRuntime
import Foundation
import XCTest
@testable import ChatOSApp

actor DeferredStoryVideoReleaseGenerator: StoryVideoGenerating {
    var requested = false
    private var continuation: CheckedContinuation<StoryProject, Error>?

    nonisolated func prepareStoryVideoGeneration(
        ownerUserID: String,
        project: StoryProject,
        segmentID: String,
        model: MediaGenerationModel,
        size: String,
        userIdeas: String
    ) throws -> StoryVideoGenerationCommand {
        throw StoryVideoGenerationError.targetUnavailable
    }

    func executeStoryVideoGeneration(
        ownerUserID: String,
        accountSessionID: UUID,
        command: StoryVideoGenerationCommand,
        continuationCheck: @escaping @Sendable () async throws -> Void,
        onEvent: @escaping @Sendable (StoryVideoGenerationEvent) async -> Void
    ) async throws -> StoryVideoGenerationOutcome {
        throw StoryVideoGenerationError.targetUnavailable
    }

    func recoverStoryVideoGeneration(
        ownerUserID: String,
        accountSessionID: UUID,
        project: StoryProject,
        segmentID: String,
        continuationCheck: @escaping @Sendable () async throws -> Void,
        onEvent: @escaping @Sendable (StoryVideoGenerationEvent) async -> Void
    ) async throws -> StoryVideoGenerationRecoveryOutcome {
        throw StoryVideoGenerationError.targetUnavailable
    }

    func releaseStoryVideoGenerationAfterVerification(
        ownerUserID: String,
        accountSessionID: UUID,
        project: StoryProject,
        segmentID: String,
        continuationCheck: @escaping @Sendable () async throws -> Void
    ) async throws -> StoryProject {
        try await continuationCheck()
        requested = true
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func hasRequest() -> Bool { requested }

    func complete(with project: StoryProject) {
        continuation?.resume(returning: project)
        continuation = nil
    }
}

actor DeferredStoryProjectCatalog: StoryProjectCatalogLoading {
    private var requests: Set<String> = []
    private var continuations: [String: CheckedContinuation<StoryProjectCatalogPage, Error>] = [:]

    func loadStoryProjects(
        ownerUserID: String,
        after cursor: StoryProjectCatalogCursor?,
        limit: Int
    ) async throws -> StoryProjectCatalogPage {
        requests.insert(ownerUserID)
        return try await withCheckedThrowingContinuation { continuation in
            continuations[ownerUserID] = continuation
        }
    }

    func hasRequest(ownerUserID: String) -> Bool {
        requests.contains(ownerUserID)
    }

    func complete(ownerUserID: String, projects: [StoryProject]) {
        continuations.removeValue(forKey: ownerUserID)?.resume(
            returning: .init(projects: projects)
        )
    }
}

actor RetryingStoryProjectCatalog: StoryProjectCatalogLoading {
    enum TestError: Error { case firstAttempt }

    let project: StoryProject
    var calls = 0

    init(project: StoryProject) {
        self.project = project
    }

    func loadStoryProjects(
        ownerUserID: String,
        after cursor: StoryProjectCatalogCursor?,
        limit: Int
    ) async throws -> StoryProjectCatalogPage {
        calls += 1
        if calls == 1 { throw TestError.firstAttempt }
        return .init(projects: [project])
    }

    func callCount() -> Int { calls }
}

actor DeferredStoryProjectMutationPersistence: StoryProjectMutationPersisting {
    private var requests: Set<String> = []
    private var continuations: [String: CheckedContinuation<StoryProject, Error>] = [:]

    func persistStoryProject(
        _ project: StoryProject,
        ownerUserID: String,
        preservingVideoSegmentIDs: Set<String>
    ) async throws -> StoryProject {
        requests.insert(ownerUserID)
        return try await withCheckedThrowingContinuation { continuation in
            continuations[ownerUserID] = continuation
        }
    }

    func hasRequest(ownerUserID: String) -> Bool {
        requests.contains(ownerUserID)
    }

    func complete(ownerUserID: String, project: StoryProject) {
        continuations.removeValue(forKey: ownerUserID)?.resume(returning: project)
    }
}

actor DeferredStoryImageImporter: StoryImageImporting {
    private var requests: Set<String> = []
    private var continuations: [String: CheckedContinuation<StoryProject, Error>] = [:]

    func importGeneratedStoryImage(
        command: StoryImageImportCommand,
        asset: GeneratedMediaAsset
    ) async throws -> StoryProject {
        try await request(command)
    }

    func importLocalStoryImage(
        command: StoryImageImportCommand,
        fileURL: URL
    ) async throws -> StoryProject {
        try await request(command)
    }

    func request(_ command: StoryImageImportCommand) async throws -> StoryProject {
        requests.insert(command.ownerUserID)
        return try await withCheckedThrowingContinuation { continuation in
            continuations[command.ownerUserID] = continuation
        }
    }

    func hasRequest(ownerUserID: String) -> Bool {
        requests.contains(ownerUserID)
    }

    func complete(ownerUserID: String, project: StoryProject) {
        continuations.removeValue(forKey: ownerUserID)?.resume(returning: project)
    }
}

actor DeferredStoryVideoTailExtractor: StoryVideoTailExtracting {
    private var requests: Set<String> = []
    private var continuations: [String: CheckedContinuation<StoryProject, Error>] = [:]

    func extractStoryVideoTail(
        command: StoryVideoTailExtractionCommand
    ) async throws -> StoryProject {
        requests.insert(command.ownerUserID)
        return try await withCheckedThrowingContinuation { continuation in
            continuations[command.ownerUserID] = continuation
        }
    }

    func hasRequest(ownerUserID: String) -> Bool {
        requests.contains(ownerUserID)
    }

    func complete(ownerUserID: String, project: StoryProject) {
        continuations.removeValue(forKey: ownerUserID)?.resume(returning: project)
    }
}

actor DeferredStoryHistory: StoryHistoryLoading {
    private var runRequests: Set<String> = []
    private var batchRequests: Set<String> = []
    private var runContinuations: [String: CheckedContinuation<StoryPlanningRunHistoryPage, Error>] = [:]
    private var batchContinuations: [String: CheckedContinuation<StoryMediaBatchHistoryPage, Error>] = [:]

    func loadStoryPlanningRuns(
        ownerUserID: String,
        projectID: UUID,
        currentProject: StoryProject?,
        after cursor: StoryHistoryCursor?,
        limit: Int
    ) async throws -> StoryPlanningRunHistoryPage {
        runRequests.insert(ownerUserID)
        return try await withCheckedThrowingContinuation { continuation in
            runContinuations[ownerUserID] = continuation
        }
    }

    func loadStoryMediaBatches(
        ownerUserID: String,
        accountSessionID: UUID,
        projectID: UUID,
        after cursor: StoryHistoryCursor?,
        limit: Int
    ) async throws -> StoryMediaBatchHistoryPage {
        batchRequests.insert(ownerUserID)
        return try await withCheckedThrowingContinuation { continuation in
            batchContinuations[ownerUserID] = continuation
        }
    }

    func hasRunRequest(ownerUserID: String) -> Bool {
        runRequests.contains(ownerUserID)
    }

    func hasBatchRequest(ownerUserID: String) -> Bool {
        batchRequests.contains(ownerUserID)
    }

    func completeRuns(ownerUserID: String, page: StoryPlanningRunHistoryPage) {
        runContinuations.removeValue(forKey: ownerUserID)?.resume(returning: page)
    }

    func completeBatches(ownerUserID: String, page: StoryMediaBatchHistoryPage) {
        batchContinuations.removeValue(forKey: ownerUserID)?.resume(returning: page)
    }
}

actor DeferredStoryMediaBatchExecutor: StoryMediaBatchExecuting {
    private var requests: Set<String> = []
    private var continuations: [String: CheckedContinuation<StoryMediaBatchExecutionOutcome, Error>] = [:]

    nonisolated func prepareStoryMediaBatch(
        ownerUserID: String,
        project: StoryProject,
        kind: StoryMediaBatchKind,
        targetIDs: [String],
        availableModels: [MediaGenerationModel],
        userIdeas: String
    ) throws -> StoryMediaBatchPreparation {
        StoryMediaBatchPreparation(
            batchID: UUID(),
            ownerUserID: ownerUserID,
            projectID: project.id,
            projectFingerprint: try StoryProjectFingerprint.current(project),
            kind: kind,
            requestedTargetIDs: targetIDs,
            steps: targetIDs.map {
                .init(
                    id: "\(kind.rawValue):\($0)",
                    kind: kind,
                    targetID: $0,
                    completed: false
                )
            },
            executionMode: kind == .videos ? .directVideos : .persistentBatch
        )
    }

    func executeStoryMediaBatch(
        ownerUserID: String,
        accountSessionID: UUID,
        command: StoryMediaBatchCommand,
        continuationCheck: @escaping @Sendable () async throws -> Void,
        shouldPause: @escaping @Sendable () async -> Bool,
        onEvent: @escaping @Sendable (StoryMediaBatchExecutionEvent) async -> Void
    ) async throws -> StoryMediaBatchExecutionOutcome {
        requests.insert(ownerUserID)
        return try await withCheckedThrowingContinuation { continuation in
            continuations[ownerUserID] = continuation
        }
    }

    func hasRequest(ownerUserID: String) -> Bool {
        requests.contains(ownerUserID)
    }

    func complete(ownerUserID: String, outcome: StoryMediaBatchExecutionOutcome) {
        continuations.removeValue(forKey: ownerUserID)?.resume(returning: outcome)
    }
}
