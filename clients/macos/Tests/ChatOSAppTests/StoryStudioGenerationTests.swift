import AppKit
import ChatOSCore
import ChatOSAgentRuntime
import Foundation
import XCTest
@testable import ChatOSApp

extension StoryStudioTests {
    func testProjectLoadActivatesStagedStoryJobAndCreatesOnce() async throws {
        let fixture = try await durableStoryRecoveryFixture()
        let vm = StoryStudioViewModel(
            media: fixture.service,
            planner: fixture.service,
            store: fixture.store,
            videoJobStore: fixture.jobStore
        )

        vm.activate(userID: "alice")
        try await idle(vm)

        let segment = try XCTUnwrap(vm.projects.first?.segments.first(where: { $0.id == "s1" }))
        XCTAssertEqual(segment.video?.jobID, "remote-job")
        XCTAssertEqual(segment.videoJobRecordID, fixture.attempt.id)
        let snapshot = try await fixture.jobStore.snapshot(
            id: fixture.attempt.id,
            owner: "alice"
        )
        XCTAssertTrue(snapshot.isActive)
        XCTAssertEqual(snapshot.status, .completed)
        let events = await fixture.service.events()
        XCTAssertEqual(events.filter { $0 == "video" }.count, 1)
        XCTAssertFalse(events.contains("resume"))
    }

    func testProjectLoadResumesActiveProviderJobWithoutCreatingAgain() async throws {
        let fixture = try await durableStoryRecoveryFixture(
            providerJobID: "existing-provider-job"
        )
        _ = try await fixture.jobStore.activate(
            id: fixture.attempt.id,
            owner: "alice",
            sessionEpoch: UUID(),
            workload: fixture.workload
        )
        let vm = StoryStudioViewModel(
            media: fixture.service,
            planner: fixture.service,
            store: fixture.store,
            videoJobStore: fixture.jobStore
        )

        vm.activate(userID: "alice")
        try await idle(vm)

        let segment = try XCTUnwrap(vm.projects.first?.segments.first(where: { $0.id == "s1" }))
        XCTAssertEqual(segment.video?.jobID, "existing-provider-job")
        let events = await fixture.service.events()
        XCTAssertEqual(events.filter { $0 == "video" }.count, 0)
        XCTAssertEqual(events.filter { $0 == "resume" }.count, 1)
    }

    func testProjectLoadNeverRecreatesUncertainSubmission() async throws {
        let fixture = try await durableStoryRecoveryFixture()
        let oldSession = UUID()
        _ = try await fixture.jobStore.activate(
            id: fixture.attempt.id,
            owner: "alice",
            sessionEpoch: oldSession,
            workload: fixture.workload
        )
        _ = try await fixture.jobStore.markSubmitting(
            id: fixture.attempt.id,
            owner: "alice",
            sessionEpoch: oldSession
        )
        let vm = StoryStudioViewModel(
            media: fixture.service,
            planner: fixture.service,
            store: fixture.store,
            videoJobStore: fixture.jobStore
        )

        vm.activate(userID: "alice")
        try await idle(vm)

        let snapshot = try await fixture.jobStore.snapshot(
            id: fixture.attempt.id,
            owner: "alice"
        )
        XCTAssertEqual(snapshot.status, .submissionUncertain)
        XCTAssertNil(snapshot.providerJobID)
        let segment = try XCTUnwrap(vm.projects.first?.segments.first(where: { $0.id == "s1" }))
        XCTAssertEqual(segment.videoJobRecordID, fixture.attempt.id)
        XCTAssertNotNil(segment.error)
        XCTAssertNotNil(vm.errorMessage)
        let events = await fixture.service.events()
        XCTAssertFalse(events.contains("video"))
        XCTAssertFalse(events.contains("resume"))
    }

    func testProjectLoadReconcilesStorySaveBeforeJobCompletionWithoutProviderCall() async throws {
        let fixture = try await durableStoryRecoveryFixture()
        let oldSession = UUID()
        _ = try await fixture.jobStore.activate(
            id: fixture.attempt.id,
            owner: "alice",
            sessionEpoch: oldSession,
            workload: fixture.workload
        )
        _ = try await fixture.jobStore.markSubmitting(
            id: fixture.attempt.id,
            owner: "alice",
            sessionEpoch: oldSession
        )
        try await fixture.jobStore.recordProgress(
            id: fixture.attempt.id,
            owner: "alice",
            sessionEpoch: oldSession,
            progress: .init(status: "completed", jobID: "saved-provider-job")
        )
        try await fixture.jobStore.markFinalizing(
            id: fixture.attempt.id,
            owner: "alice",
            sessionEpoch: oldSession,
            providerJobID: "saved-provider-job"
        )
        _ = try await fixture.store.completeVideoGenerationFromMediaJob(
            .init(
                id: "saved-provider-job",
                modelConfigID: fixture.attempt.modelConfigID,
                modelName: "MiniMax-H3",
                createdAt: "",
                mimeType: "video/mp4",
                videoData: Data("already-saved".utf8)
            ),
            projectID: fixture.project.id,
            segmentID: "s1",
            jobRecordID: fixture.attempt.id,
            owner: "alice"
        )
        let vm = StoryStudioViewModel(
            media: fixture.service,
            planner: fixture.service,
            store: fixture.store,
            videoJobStore: fixture.jobStore
        )

        vm.activate(userID: "alice")
        try await idle(vm)

        let snapshot = try await fixture.jobStore.snapshot(
            id: fixture.attempt.id,
            owner: "alice"
        )
        XCTAssertEqual(snapshot.status, .completed)
        let segment = try XCTUnwrap(vm.projects.first?.segments.first(where: { $0.id == "s1" }))
        XCTAssertEqual(segment.video?.jobID, "saved-provider-job")
        let events = await fixture.service.events()
        XCTAssertFalse(events.contains("video"))
        XCTAssertFalse(events.contains("resume"))
    }

    func testRecoveredStoryJobCannotPublishAfterAccountSwitch() async throws {
        let fixture = try await durableStoryRecoveryFixture()
        await fixture.service.setDelay(true)
        let vm = StoryStudioViewModel(
            media: fixture.service,
            planner: fixture.service,
            store: fixture.store,
            videoJobStore: fixture.jobStore
        )
        vm.activate(userID: "alice")
        for _ in 0..<100 {
            let events = await fixture.service.events()
            if events.contains("video") { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let startedEvents = await fixture.service.events()
        XCTAssertTrue(startedEvents.contains("video"))

        vm.activate(userID: "bob")
        try await idle(vm)
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(vm.owner, "bob")
        XCTAssertTrue(vm.projects.isEmpty)
        XCTAssertTrue(vm.activeVideoGenerations.isEmpty)
    }

    private func durableStoryRecoveryFixture(
        providerJobID: String? = nil
    ) async throws -> DurableStoryRecoveryFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryDurableRecoveryTests-\(UUID().uuidString)",
            isDirectory: true
        )
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: root.path) {
                try? FileManager.default.removeItem(at: root)
            }
        }
        let store = StoryProjectStore(root: root)
        let jobStore = MediaStudioVideoJobStore(
            root: root.appendingPathComponent("MediaJobs", isDirectory: true)
        )
        let service = StoryTestService()
        let project = try await readyProject(store)
        try await store.save(project, owner: "alice")
        let attempt = StoryVideoAttempt(
            modelConfigID: project.models.videoModelID,
            prompt: "recover durable Story video",
            size: "768P",
            ratio: project.ratio,
            seconds: project.segments[0].seconds
        )
        _ = try await store.beginVideoGeneration(
            projectID: project.id,
            segmentID: "s1",
            attempt: attempt,
            owner: "alice"
        )
        let workload = MediaStudioVideoJobStore.Workload.storyVideo(
            projectID: project.id,
            segmentID: "s1",
            attemptID: attempt.id
        )
        let request = VideoGenerationRequest(
            modelConfigID: attempt.modelConfigID,
            prompt: attempt.prompt,
            size: attempt.size,
            seconds: attempt.seconds,
            ratio: attempt.ratio
        )
        if let providerJobID {
            _ = try await jobStore.stageImportedProviderJob(
                request: request,
                id: attempt.id,
                providerJobID: providerJobID,
                owner: "alice",
                sessionEpoch: UUID(),
                workload: workload
            )
        } else {
            _ = try await jobStore.stagePrepared(
                request: request,
                id: attempt.id,
                owner: "alice",
                sessionEpoch: UUID(),
                workload: workload
            )
        }
        let handedOff = try await store.handoffVideoGenerationToMediaJob(
            projectID: project.id,
            segmentID: "s1",
            expectedAttempt: attempt,
            owner: "alice"
        )
        return .init(
            store: store,
            jobStore: jobStore,
            service: service,
            project: handedOff,
            attempt: attempt,
            workload: workload
        )
    }

    func testStoryVideoStartTransfersToDurableJobBeforeProviderSubmission() async throws {
        let (vm, store, service) = try await fixture()
        let draft = try await readyProject(store)
        let created = await vm.create(draft, availableModels: models)
        XCTAssertTrue(created)

        vm.selectedSegments = ["s1"]
        vm.generateBatch(availableModels: models)
        try await idle(vm)

        let segment = try XCTUnwrap(vm.project?.segments.first(where: { $0.id == "s1" }))
        let recordID = try XCTUnwrap(segment.videoJobRecordID)
        XCTAssertNil(segment.attempt)
        XCTAssertEqual(segment.video?.jobID, "remote-job")
        XCTAssertNil(segment.error)
        let jobStore = MediaStudioVideoJobStore(
            root: store.root.appendingPathComponent("MediaJobs", isDirectory: true)
        )
        let snapshot = try await jobStore.snapshot(id: recordID, owner: "alice")
        XCTAssertTrue(snapshot.isActive)
        XCTAssertEqual(snapshot.status, .completed)
        XCTAssertEqual(snapshot.providerJobID, "remote-job")
        XCTAssertEqual(
            snapshot.workload,
            .storyVideo(projectID: draft.id, segmentID: "s1", attemptID: recordID)
        )
        let events = await service.events()
        XCTAssertEqual(events.filter { $0 == "video" }.count, 1)
        XCTAssertFalse(events.contains("resume"))
    }

    func testLegacyStoryResumeImportsProviderJobWithoutCreatingAgain() async throws {
        let (vm, store, service) = try await fixture()
        var draft = try await readyProject(store)
        var attempt = StoryVideoAttempt(
            modelConfigID: draft.models.videoModelID,
            prompt: "legacy prompt",
            size: "768P",
            ratio: draft.ratio,
            seconds: draft.segments[0].seconds
        )
        attempt.jobID = "legacy-provider-job"
        attempt.status = "failed"
        draft.segments[0].attempt = attempt
        let created = await vm.create(draft, availableModels: models)
        XCTAssertTrue(created)

        vm.resumeVideo("s1")
        try await idle(vm)

        let segment = try XCTUnwrap(vm.project?.segments.first(where: { $0.id == "s1" }))
        XCTAssertEqual(segment.videoJobRecordID, attempt.id)
        XCTAssertNil(segment.attempt)
        XCTAssertEqual(segment.video?.jobID, "legacy-provider-job")
        let events = await service.events()
        XCTAssertEqual(events.filter { $0 == "video" }.count, 0)
        XCTAssertEqual(events.filter { $0 == "resume" }.count, 1)
        let jobStore = MediaStudioVideoJobStore(
            root: store.root.appendingPathComponent("MediaJobs", isDirectory: true)
        )
        let snapshot = try await jobStore.snapshot(id: attempt.id, owner: "alice")
        XCTAssertEqual(snapshot.status, .completed)
        XCTAssertEqual(snapshot.providerJobID, "legacy-provider-job")
    }

    func testStoryMediaJobFinalizationReplayDoesNotDuplicateVideoFile() async throws {
        let (_, store, _) = try await fixture()
        var project = try await readyProject(store)
        try await store.save(project, owner: "alice")
        let attempt = StoryVideoAttempt(
            modelConfigID: project.models.videoModelID,
            prompt: "durable finalization",
            size: "768P",
            ratio: project.ratio,
            seconds: project.segments[0].seconds
        )
        _ = try await store.beginVideoGeneration(
            projectID: project.id,
            segmentID: "s1",
            attempt: attempt,
            owner: "alice"
        )
        project = try await store.handoffVideoGenerationToMediaJob(
            projectID: project.id,
            segmentID: "s1",
            expectedAttempt: attempt,
            owner: "alice"
        )
        let result = VideoGenerationResult(
            id: "same-provider-result",
            modelConfigID: project.models.videoModelID,
            modelName: "MiniMax-H3",
            createdAt: "",
            mimeType: "video/mp4",
            videoData: Data("one-video".utf8)
        )

        let first = try await store.completeVideoGenerationFromMediaJob(
            result,
            projectID: project.id,
            segmentID: "s1",
            jobRecordID: attempt.id,
            owner: "alice"
        )
        let replayed = try await store.completeVideoGenerationFromMediaJob(
            result,
            projectID: project.id,
            segmentID: "s1",
            jobRecordID: attempt.id,
            owner: "alice"
        )

        XCTAssertEqual(replayed.1, first.1)
        XCTAssertEqual(replayed.0.updatedAt, first.0.updatedAt)
        let videoURL = try store.fileURL(first.1.filename, projectID: project.id, owner: "alice")
        let videoFiles = try FileManager.default.contentsOfDirectory(
            at: videoURL.deletingLastPathComponent(),
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "mp4" }
        XCTAssertEqual(videoFiles.map(\.lastPathComponent), [first.1.filename])
    }

    func testVideoJobHandoffAtomicallyReplacesLegacyAttemptAndPreservesOwnership() async throws {
        let (_, store, _) = try await fixture()
        var project = try await readyProject(store)
        try await store.save(project, owner: "alice")
        let segmentID = try XCTUnwrap(project.segments.first?.id)
        let attempt = StoryVideoAttempt(
            modelConfigID: project.models.videoModelID,
            prompt: "handoff prompt",
            size: "768P",
            ratio: project.ratio,
            seconds: project.segments[0].seconds
        )
        let intent = try await store.beginVideoGeneration(
            projectID: project.id,
            segmentID: segmentID,
            attempt: attempt,
            owner: "alice"
        )

        let handedOff = try await store.handoffVideoGenerationToMediaJob(
            projectID: project.id,
            segmentID: segmentID,
            expectedAttempt: attempt,
            owner: "alice"
        )
        XCTAssertEqual(handedOff.version, 3)
        XCTAssertEqual(handedOff.segments[0].videoJobRecordID, attempt.id)
        XCTAssertNil(handedOff.segments[0].attempt)
        XCTAssertTrue(handedOff.segments[0].hasVideoJob)
        XCTAssertTrue(handedOff.hasUnresolvedVideoJobs)
        XCTAssertFalse(handedOff.segments[0].isReady)

        let repeated = try await store.handoffVideoGenerationToMediaJob(
            projectID: project.id,
            segmentID: segmentID,
            expectedAttempt: attempt,
            owner: "alice"
        )
        XCTAssertEqual(repeated.updatedAt, handedOff.updatedAt)

        var staleEdit = intent.project
        staleEdit.title = "A concurrent title edit"
        let merged = try await store.save(
            staleEdit,
            owner: "alice",
            preservingVideoSegmentIDs: []
        )
        XCTAssertEqual(merged.version, 3)
        XCTAssertEqual(merged.segments[0].videoJobRecordID, attempt.id)
        XCTAssertNil(merged.segments[0].attempt)

        do {
            _ = try await store.updateVideoGenerationProgress(
                .init(status: "queued", jobID: "legacy-writer-must-stop"),
                projectID: project.id,
                segmentID: segmentID,
                attemptID: attempt.id,
                owner: "alice"
            )
            XCTFail("The legacy writer must be fenced after the project handoff")
        } catch {
            XCTAssertEqual(error.localizedDescription, StoryError.unresolvedSubmission.localizedDescription)
        }

        project = merged
        project.version = 2
        XCTAssertThrowsError(try project.validate())
    }

    func testRepeatedVideoProgressDoesNotRewriteTheStoryManifest() async throws {
        let (_, store, _) = try await fixture()
        var project = try await readyProject(store)
        try await store.save(project, owner: "alice")
        let attempt = StoryVideoAttempt(
            modelConfigID: project.models.videoModelID,
            prompt: "prompt",
            size: "1920x1080",
            ratio: project.ratio,
            seconds: project.segments[0].seconds
        )
        let intent = try await store.beginVideoGeneration(
            projectID: project.id,
            segmentID: project.segments[0].id,
            attempt: attempt,
            owner: "alice"
        )
        project = intent.project
        let first = try await store.updateVideoGenerationProgress(
            .init(status: "queued", jobID: "job-1"),
            projectID: project.id,
            segmentID: project.segments[0].id,
            attemptID: attempt.id,
            owner: "alice"
        )
        let repeated = try await store.updateVideoGenerationProgress(
            .init(status: "queued", jobID: "job-1"),
            projectID: project.id,
            segmentID: project.segments[0].id,
            attemptID: attempt.id,
            owner: "alice"
        )

        XCTAssertEqual(repeated.updatedAt, first.updatedAt)
        XCTAssertEqual(repeated.segments[0].attempt?.jobID, "job-1")
        XCTAssertEqual(repeated.segments[0].attempt?.status, "queued")
    }
}

private struct DurableStoryRecoveryFixture {
    let store: StoryProjectStore
    let jobStore: MediaStudioVideoJobStore
    let service: StoryTestService
    let project: StoryProject
    let attempt: StoryVideoAttempt
    let workload: MediaStudioVideoJobStore.Workload
}

actor DeferredStoryAssetImageGenerator: StoryAssetImageGenerating {
    let project: StoryProject
    private var command: StoryAssetImageGenerationCommand?
    private var continuation: CheckedContinuation<StoryAssetImageGenerationOutcome, Error>?

    init(project: StoryProject) {
        self.project = project
    }

    var hasRequest: Bool { command != nil }

    func generateStoryAssetImage(
        ownerUserID: String,
        command: StoryAssetImageGenerationCommand,
        continuationCheck: @escaping @Sendable () async throws -> Void,
        onEvent: @escaping @Sendable (StoryAssetImageGenerationEvent) async -> Void
    ) async throws -> StoryAssetImageGenerationOutcome {
        self.command = command
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
    }

    func complete() {
        guard let command, let continuation else { return }
        var completed = project
        completed.props[0].media.images = [
            StoryImage(
                filename: "key.png",
                mimeType: "image/png",
                sourceResourceID: command.resourceID,
                generationAttemptID: command.attemptID
            ),
        ]
        completed.props[0].media.generationAttemptID = nil
        self.continuation = nil
        continuation.resume(returning: .init(project: completed))
    }
}
