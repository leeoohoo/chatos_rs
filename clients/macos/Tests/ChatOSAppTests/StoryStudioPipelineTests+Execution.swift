import AppKit
import ChatOSCore
import ChatOSAgentRuntime
import Foundation
import XCTest
@testable import ChatOSApp

extension StoryStudioTests {
    func testPendingVideoConfigurationCannotBeChanged() async throws {
        let (vm, _, _) = try await fixture()
        var draft = makeProject()
        var segment = StorySegment(id: "s1", title: "A", synopsis: "A", sourceRange: .init(start: 0, end: 1))
        var attempt = StoryVideoAttempt(modelConfigID: "video", prompt: "original", size: "768P", ratio: "16:9")
        attempt.jobID = "original-id"
        segment.attempt = attempt
        draft.segments = [segment]
        _ = await vm.create(draft, availableModels: models)
        draft.models.videoModelID = "text"
        let changed = await vm.updateSettings(draft, availableModels: models)
        XCTAssertFalse(changed)
        XCTAssertEqual(vm.project?.models.videoModelID, "video")
        XCTAssertEqual(vm.project?.segments[0].attempt?.jobID, "original-id")
        XCTAssertEqual(vm.project?.segments[0].attempt?.prompt, "original")
    }

    func testOneTapDurationAdjustmentExtendsLastShotAndRelation() async throws {
        let (vm, _, _) = try await fixture()
        var draft = makeProject()
        draft.characters = [.init(id: "hero", name: "主角", profile: characterProfile())]
        draft.scenes = [.init(id: "room", name: "房间", profile: sceneProfile())]
        var segment = StorySegment(id: "s1", title: "短片段", synopsis: "短片段",
                                   sourceRange: .init(start: 0, end: 1), seconds: 2,
                                   characterIDs: ["hero"], sceneIDs: ["room"])
        segment.detail = .init(firstFramePrompt: "start",
                               shots: [.init(start: 0, end: 2, prompt: "move")],
                               continuityIn: "in", continuityOut: "out", audio: "", constraints: "")
        draft.segments = [segment]
        draft.relations = [.init(id: "r1", segmentID: "s1", characterID: "hero", sceneID: "room",
                                 action: "走进房间", position: "门口", startSecond: 0, endSecond: 2)]
        let created = await vm.create(draft, availableModels: models)
        XCTAssertTrue(created)

        let videoModel = try XCTUnwrap(models.first { $0.id == "video" })
        vm.adjustSegmentDurationsForVideoModel(["s1"], model: videoModel)
        try await idle(vm)

        XCTAssertEqual(vm.project?.segments[0].seconds, 4)
        XCTAssertEqual(vm.project?.segments[0].detail?.shots.last?.end, 4)
        XCTAssertEqual(vm.project?.relations[0].endSecond, 4)
        XCTAssertEqual(vm.project?.models.supportedVideoDurations, Array(4...15))
    }

    func testStaleVideoBatchIsCompletedWhenItsExactJobAlreadyExistsInProject() async throws {
        let (_, store, _) = try await fixture()
        let original = try await readyProject(store)
        try await store.save(original, owner: "alice")

        var batch = try StoryMediaBatch(project: original, owner: "alice", kind: .videos,
                                        targets: ["s1"], models: models)
        batch.status = .running
        batch.jobs["videos:s1"] = .init(jobID: "provider-job-1", completed: false)
        try await store.commitMediaBatch(batch)

        var completedProject = original
        completedProject.segments[0].attempt = .init(
            modelConfigID: "video", prompt: "prompt", size: "768P", ratio: "16:9", seconds: 15
        )
        completedProject.segments[0].attempt?.jobID = "provider-job-1"
        completedProject.segments[0].attempt?.status = "completed"
        completedProject.segments[0].video = .init(
            filename: "completed.mp4", jobID: "provider-job-1", modelName: "MiniMax-H3"
        )
        try await store.save(completedProject, owner: "alice")

        let recoveryResult = try await store.reconcileCompletedVideoBatch(batch)
        let recovered = try XCTUnwrap(recoveryResult)
        XCTAssertTrue(recovered.finished)
        XCTAssertEqual(recovered.status, .completed)
        XCTAssertTrue(recovered.jobs["videos:s1"]?.completed == true)
        XCTAssertEqual(recovered.draft.segments[0].video?.jobID, "provider-job-1")
        XCTAssertNil(recovered.error)
    }

    func testMediaBatchVideoHandoffReplacesLegacyWritersAndIsIdempotent() async throws {
        let (_, store, _) = try await fixture()
        let project = try await readyProject(store)
        try await store.save(project, owner: "alice")
        var batch = try StoryMediaBatch(
            project: project,
            owner: "alice",
            kind: .videos,
            targets: ["s1"],
            models: models
        )
        var job = StoryMediaBatch.Job()
        job.jobID = "provider-existing"
        batch.jobs["videos:s1"] = job
        batch.draft.segments[0].attempt = .init(
            modelConfigID: "video",
            prompt: "legacy batch prompt",
            size: "768P",
            ratio: "16:9",
            seconds: 15
        )
        batch.draft.segments[0].attempt?.jobID = "provider-existing"
        try await store.commitMediaBatch(batch)

        let handedOff = try await store.handoffMediaBatchVideoGenerationToMediaJob(
            owner: "alice",
            projectID: project.id,
            batchID: batch.id,
            stepID: "videos:s1",
            expectedIntentID: job.intentID
        )
        XCTAssertEqual(handedOff.jobs["videos:s1"]?.videoJobRecordID, job.intentID)
        XCTAssertEqual(handedOff.jobs["videos:s1"]?.jobID, "provider-existing")
        XCTAssertEqual(handedOff.draft.segments[0].videoJobRecordID, job.intentID)
        XCTAssertNil(handedOff.draft.segments[0].attempt)
        let canonical = try await store.load(owner: "alice").projects[0]
        XCTAssertEqual(canonical.segments[0].videoJobRecordID, job.intentID)
        XCTAssertNil(canonical.segments[0].attempt)

        let repeated = try await store.handoffMediaBatchVideoGenerationToMediaJob(
            owner: "alice",
            projectID: project.id,
            batchID: batch.id,
            stepID: "videos:s1",
            expectedIntentID: job.intentID
        )
        XCTAssertEqual(repeated, handedOff)
        do {
            _ = try await store.handoffMediaBatchVideoGenerationToMediaJob(
                owner: "alice",
                projectID: project.id,
                batchID: batch.id,
                stepID: "videos:s1",
                expectedIntentID: UUID()
            )
            XCTFail("A different Batch intent must not claim this durable association")
        } catch {
            XCTAssertEqual(error.localizedDescription, StoryError.unresolvedSubmission.localizedDescription)
        }
    }

    func testMediaBatchHandoffReplayRepairsBatchFirstCrashWindow() async throws {
        let (_, store, _) = try await fixture()
        let project = try await readyProject(store)
        try await store.save(project, owner: "alice")
        var legacy = try StoryMediaBatch(
            project: project,
            owner: "alice",
            kind: .videos,
            targets: ["s1"],
            models: models
        )
        let job = StoryMediaBatch.Job()
        legacy.jobs["videos:s1"] = job
        legacy.draft.segments[0].attempt = .init(
            modelConfigID: "video",
            prompt: "legacy batch prompt",
            size: "768P",
            ratio: "16:9",
            seconds: 15
        )
        try await store.commitMediaBatch(legacy)

        var batchFirst = legacy
        batchFirst.expectedProjectDigest = try StoryAgentRun.digest(legacy.draft)
        batchFirst.jobs["videos:s1"]?.videoJobRecordID = job.intentID
        batchFirst.draft.version = 3
        batchFirst.draft.segments[0].attempt = nil
        batchFirst.draft.segments[0].videoJobRecordID = job.intentID
        try batchFirst.validate(owner: "alice", projectID: project.id)
        let batchManifest = try store.fileURL(
            "media-batch-\(legacy.id).json",
            projectID: project.id,
            owner: "alice"
        )
        try JSONEncoder().encode(batchFirst).write(to: batchManifest, options: .atomic)
        let beforeReplay = try await store.load(owner: "alice").projects[0]
        XCTAssertNotNil(beforeReplay.segments[0].attempt)
        XCTAssertNil(beforeReplay.segments[0].videoJobRecordID)

        _ = try await store.handoffMediaBatchVideoGenerationToMediaJob(
            owner: "alice",
            projectID: project.id,
            batchID: legacy.id,
            stepID: "videos:s1",
            expectedIntentID: job.intentID
        )
        let repaired = try await store.load(owner: "alice").projects[0]
        XCTAssertNil(repaired.segments[0].attempt)
        XCTAssertEqual(repaired.segments[0].videoJobRecordID, job.intentID)
    }

    func testVideoJobReferenceLookupCoversProjectAndBatchFirstCrashWindow() async throws {
        let (_, store, _) = try await fixture()
        var project = try await readyProject(store)
        let directID = UUID()
        project.version = 3
        project.segments[0].videoJobRecordID = directID
        try await store.save(project, owner: "alice")

        let directReference = try await store.referencesVideoJob(
            id: directID,
            owner: "alice",
            projectID: project.id,
            segmentID: "s1",
            batchID: nil
        )
        let missingReference = try await store.referencesVideoJob(
            id: UUID(),
            owner: "alice",
            projectID: project.id,
            segmentID: "s1",
            batchID: nil
        )
        XCTAssertTrue(directReference)
        XCTAssertFalse(missingReference)

        project.segments[0].videoJobRecordID = nil
        try await store.save(project, owner: "alice")
        var legacy = try StoryMediaBatch(
            project: project,
            owner: "alice",
            kind: .videos,
            targets: ["s1"],
            models: models
        )
        let job = StoryMediaBatch.Job()
        legacy.jobs["videos:s1"] = job
        legacy.draft.segments[0].attempt = .init(
            modelConfigID: "video",
            prompt: "batch crash window",
            size: "768P",
            ratio: "16:9",
            seconds: 15
        )
        try await store.commitMediaBatch(legacy)

        var batchFirst = legacy
        batchFirst.expectedProjectDigest = try StoryAgentRun.digest(legacy.draft)
        batchFirst.jobs["videos:s1"]?.videoJobRecordID = job.intentID
        batchFirst.draft.version = 3
        batchFirst.draft.segments[0].attempt = nil
        batchFirst.draft.segments[0].videoJobRecordID = job.intentID
        try batchFirst.validate(owner: "alice", projectID: project.id)
        let batchManifest = try store.fileURL(
            "media-batch-\(legacy.id).json",
            projectID: project.id,
            owner: "alice"
        )
        try JSONEncoder().encode(batchFirst).write(to: batchManifest, options: .atomic)

        let batchReference = try await store.referencesVideoJob(
            id: job.intentID,
            owner: "alice",
            projectID: project.id,
            segmentID: "s1",
            batchID: legacy.id
        )
        XCTAssertTrue(batchReference)
        try Data("broken batch".utf8).write(to: batchManifest, options: .atomic)
        do {
            _ = try await store.referencesVideoJob(
                id: job.intentID,
                owner: "alice",
                projectID: project.id,
                segmentID: "s1",
                batchID: legacy.id
            )
            XCTFail("A damaged batch reference must fail closed")
        } catch {}
    }

    func testMediaBatchesLoadInBoundedPagesAndRemainDirectlyAddressable() async throws {
        let (_, store, _) = try await fixture()
        let project = try await readyProject(store)
        try await store.save(project, owner: "alice")
        var ids: Set<UUID> = []
        for _ in 0..<3 {
            let batch = try StoryMediaBatch(project: project, owner: "alice", kind: .videos,
                                            targets: ["s1"], models: models)
            ids.insert(batch.id)
            try await store.commitMediaBatch(batch)
        }

        let first = try await store.loadMediaBatches(owner: "alice", projectID: project.id, limit: 2)
        XCTAssertEqual(first.batches.count, 2)
        let cursor = try XCTUnwrap(first.nextCursor)
        let second = try await store.loadMediaBatches(
            owner: "alice", projectID: project.id, after: cursor, limit: 2
        )
        XCTAssertEqual(second.batches.count, 1)
        XCTAssertNil(second.nextCursor)
        XCTAssertEqual(Set((first.batches + second.batches).map(\.id)), ids)
        for id in ids {
            let loaded = try await store.loadMediaBatch(owner: "alice", projectID: project.id, batchID: id)
            XCTAssertEqual(loaded.id, id)
        }
    }

    func testMediaBatchExecutionAdapterOwnsPreparationAndAbandonPersistence() async throws {
        let (_, store, service) = try await fixture()
        var project = makeProject()
        project.props = [
            .init(id: "hero", name: "Hero", description: "Hero portrait"),
        ]
        try await store.save(project, owner: "alice")
        let adapter = StoryMediaBatchExecutionAdapter(
            store: store,
            media: service,
            videoJobStore: MediaStudioVideoJobStore(
                root: store.root.appendingPathComponent("MediaJobs", isDirectory: true)
            )
        )
        let preparation = try adapter.prepareStoryMediaBatch(
            ownerUserID: "alice",
            project: project,
            kind: .assets,
            targetIDs: ["hero"],
            availableModels: models,
            userIdeas: ""
        )
        XCTAssertEqual(preparation.executionMode, .persistentBatch)
        XCTAssertEqual(preparation.steps.map(\.id), ["assets:hero"])

        var persisted = try StoryMediaBatch(
            id: preparation.batchID,
            project: project,
            owner: "alice",
            kind: .assets,
            targets: ["hero"],
            models: models
        )
        let intent = StoryMediaBatch.Job()
        persisted.jobs["assets:hero"] = intent
        persisted.draft.props[0].media.generationAttemptID = intent.intentID
        try await store.commitMediaBatch(persisted)
        let storedProjects = try await store.load(owner: "alice").projects
        let current = try XCTUnwrap(storedProjects.first(where: { $0.id == project.id }))

        let outcome = try await adapter.executeStoryMediaBatch(
            ownerUserID: "alice",
            accountSessionID: UUID(),
            command: .abandon(project: current, batchID: preparation.batchID),
            continuationCheck: {},
            shouldPause: { false },
            onEvent: { _ in }
        )
        XCTAssertEqual(outcome.batch.status, .abandoned)
        XCTAssertEqual(outcome.project.resources[0].imageGenerationAttemptID, nil)
        let reloaded = try await store.loadMediaBatch(
            owner: "alice",
            projectID: project.id,
            batchID: preparation.batchID
        )
        XCTAssertEqual(reloaded.status, .abandoned)
        XCTAssertNil(reloaded.draft.resources[0].imageGenerationAttemptID)
    }
}
