import AppKit
import ChatOSCore
import ChatOSAgentRuntime
import Foundation
import XCTest
@testable import ChatOSApp

extension StoryStudioTests {
    func testPersistentMediaBatchUsesFileBackedFrameReferences() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryBatchImageReferenceTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let store = StoryProjectStore(root: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 16,
            pixelsHigh: 16,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let service = RecordingBatchImageService(imageData: png)
        var project = try await readyProject(store)
        let guide = try XCTUnwrap(project.segments[0].firstFrame)
        var hero = StoryCharacter(id: "hero", name: "主角", profile: characterProfile())
        hero.media.images = [guide]
        hero.media.confirmedImageID = guide.id
        project.characters = [hero]
        project.segments[1].characterIDs = [hero.id]
        project.segments[1].firstFrames = .init()
        project.segments[1].lastFrames = .init()
        try await store.save(project, owner: "alice")
        let videoJobStore = MediaStudioVideoJobStore(
            root: root.appendingPathComponent("jobs", isDirectory: true)
        )

        let frameBatch = try StoryMediaBatch(
            project: project,
            owner: "alice",
            kind: .frames,
            targets: ["s2"],
            models: models
        )
        let frameResult = try await StoryMediaBatchSession(
            batch: frameBatch,
            store: store,
            media: service,
            mediaWorker: TestMediaWorkerImageNormalizer(),
            videoJobStore: videoJobStore,
            accountSessionID: UUID()
        ).run()
        XCTAssertEqual(frameResult.status, .completed, frameResult.error ?? "missing batch error")
        var frameProject = frameResult.draft
        frameProject.segments[1].confirmedFrameID = try XCTUnwrap(
            frameProject.segments[1].firstFrames.images.last?.id
        )
        try await store.save(frameProject, owner: "alice")

        let lastFrameBatch = try StoryMediaBatch(
            project: frameProject,
            owner: "alice",
            kind: .lastFrames,
            targets: ["s2"],
            models: models
        )
        let lastFrameResult = try await StoryMediaBatchSession(
            batch: lastFrameBatch,
            store: store,
            media: service,
            mediaWorker: TestMediaWorkerImageNormalizer(),
            videoJobStore: videoJobStore,
            accountSessionID: UUID()
        ).run()
        XCTAssertEqual(lastFrameResult.status, .completed, lastFrameResult.error ?? "missing batch error")

        let requests = await service.imageRequests()
        guard requests.count == 2 else {
            return XCTFail("Expected two image requests, got \(requests.count)")
        }
        XCTAssertEqual(
            requests[0].referenceImages.map(\.name),
            ["主角.png", "previous-segment-last-frame.png"]
        )
        XCTAssertEqual(
            requests[1].referenceImages.map(\.name),
            ["主角.png", "current-segment-first-frame.png"]
        )
        for request in requests {
            XCTAssertTrue(request.referenceImages.allSatisfy(\.base64Data.isEmpty))
            XCTAssertTrue(request.referenceImages.allSatisfy { $0.fileURL?.isFileURL == true })
            for reference in request.referenceImages {
                XCTAssertFalse(try Data(contentsOf: XCTUnwrap(reference.fileURL)).isEmpty)
            }
        }
    }

    func testPersistentMediaBatchUsesDurableVideoProgressAsItsOnlyWriter() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryBatchProgressTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let store = StoryProjectStore(root: root)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        }
        let project = try await readyProject(store)
        try await store.save(project, owner: "alice")
        let batch = try StoryMediaBatch(
            project: project,
            owner: "alice",
            kind: .videos,
            targets: ["s1"],
            models: models
        )
        let videoJobStore = MediaStudioVideoJobStore(
            root: root.appendingPathComponent("jobs", isDirectory: true)
        )
        let progressCollector = StoryBatchProgressCollector()
        let session = StoryMediaBatchSession(
            batch: batch,
            store: store,
            media: RepeatedStoryVideoProgressService(),
            videoJobStore: videoJobStore,
            accountSessionID: UUID(),
            publishVideoProgress: { _, _, progress in
                await progressCollector.append(progress.status)
            }
        )

        let completed = try await session.run()
        let progressStatuses = await progressCollector.statuses()

        XCTAssertEqual(completed.status, .completed)
        XCTAssertTrue(completed.events.allSatisfy { !$0.detail.contains("任务 ID") })
        XCTAssertNil(completed.jobs["videos:s1"]?.jobID)
        XCTAssertNil(completed.draft.segments[0].attempt)
        let recordID = try XCTUnwrap(completed.jobs["videos:s1"]?.videoJobRecordID)
        XCTAssertEqual(completed.draft.segments[0].videoJobRecordID, recordID)
        XCTAssertEqual(completed.draft.segments[0].video?.jobID, "repeated-progress-job")
        let snapshot = try await videoJobStore.snapshot(id: recordID, owner: "alice")
        XCTAssertEqual(snapshot.status, .completed)
        XCTAssertEqual(snapshot.providerJobID, "repeated-progress-job")
        XCTAssertEqual(snapshot.stateVersion, 7, "Repeated provider phases must be coalesced")
        XCTAssertEqual(progressStatuses, ["submitting", "queued", "in_progress"])
    }

    func testLegacyMediaBatchProviderJobMigratesAndOnlyResumes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryBatchLegacyProviderTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let store = StoryProjectStore(root: root)
        let videoJobStore = MediaStudioVideoJobStore(
            root: root.appendingPathComponent("jobs", isDirectory: true)
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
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
        job.jobID = "legacy-provider-job"
        batch.jobs["videos:s1"] = job
        batch.draft.segments[0].attempt = .init(
            modelConfigID: "video",
            prompt: "legacy prompt",
            size: "768P",
            ratio: "16:9",
            seconds: 15
        )
        batch.draft.segments[0].attempt?.jobID = "legacy-provider-job"
        try await store.commitMediaBatch(batch)
        let service = StoryTestService()
        let session = StoryMediaBatchSession(
            batch: batch,
            store: store,
            media: service,
            videoJobStore: videoJobStore,
            accountSessionID: UUID()
        )

        let completed = try await session.run()
        let serviceEvents = await service.events()

        XCTAssertEqual(serviceEvents, ["resume"])
        XCTAssertEqual(completed.status, .completed)
        XCTAssertEqual(completed.jobs["videos:s1"]?.jobID, "legacy-provider-job")
        let recordID = try XCTUnwrap(completed.jobs["videos:s1"]?.videoJobRecordID)
        XCTAssertNil(completed.draft.segments[0].attempt)
        XCTAssertEqual(completed.draft.segments[0].video?.jobID, "legacy-provider-job")
        let snapshot = try await videoJobStore.snapshot(id: recordID, owner: "alice")
        XCTAssertEqual(snapshot.status, .completed)
        XCTAssertEqual(snapshot.providerJobID, "legacy-provider-job")
    }

    func testHistoryPaginationMigratesLegacyBatchWhenItsPageIsLoaded() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryBatchHistoryMigrationTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let store = StoryProjectStore(root: root)
        let videoJobStore = MediaStudioVideoJobStore(
            root: root.appendingPathComponent("jobs", isDirectory: true)
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let project = try await readyProject(store)
        try await store.save(project, owner: "alice")

        var newerFinished = try StoryMediaBatch(
            project: project,
            owner: "alice",
            kind: .videos,
            targets: ["s1"],
            models: models
        )
        newerFinished.status = .completed
        try await store.commitMediaBatch(newerFinished)

        var legacy = try StoryMediaBatch(
            project: project,
            owner: "alice",
            kind: .videos,
            targets: ["s1"],
            models: models
        )
        var job = StoryMediaBatch.Job()
        job.jobID = "historical-provider-job"
        legacy.jobs["videos:s1"] = job
        legacy.draft.segments[0].attempt = .init(
            modelConfigID: "video",
            prompt: "historical prompt",
            size: "768P",
            ratio: "16:9",
            seconds: 15
        )
        legacy.draft.segments[0].attempt?.jobID = job.jobID
        try await store.commitMediaBatch(legacy)

        let finishedURL = try store.fileURL(
            "media-batch-\(newerFinished.id).json",
            projectID: project.id,
            owner: "alice"
        )
        let legacyURL = try store.fileURL(
            "media-batch-\(legacy.id).json",
            projectID: project.id,
            owner: "alice"
        )
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: finishedURL.path)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-60)],
            ofItemAtPath: legacyURL.path
        )

        let adapter = StoryHistoryAdapter(store: store, videoJobStore: videoJobStore)
        let session = UUID()
        let first = try await adapter.loadStoryMediaBatches(
            ownerUserID: "alice",
            accountSessionID: session,
            projectID: project.id,
            after: nil,
            limit: 1
        )
        XCTAssertEqual(first.batches.map(\.id), [newerFinished.id])
        XCTAssertNotNil(first.nextCursor)
        let beforeOlderPage = try await videoJobStore.snapshotIfPresent(
            id: job.intentID,
            owner: "alice"
        )
        XCTAssertNil(beforeOlderPage)

        let second = try await adapter.loadStoryMediaBatches(
            ownerUserID: "alice",
            accountSessionID: session,
            projectID: project.id,
            after: try XCTUnwrap(first.nextCursor),
            limit: 1
        )
        XCTAssertEqual(second.batches.map(\.id), [legacy.id])
        XCTAssertEqual(second.migrationIssueCount, 0)
        XCTAssertEqual(second.migratedProject?.segments[0].videoJobRecordID, job.intentID)

        let migrated = try await store.loadMediaBatch(
            owner: "alice",
            projectID: project.id,
            batchID: legacy.id
        )
        XCTAssertEqual(migrated.jobs["videos:s1"]?.videoJobRecordID, job.intentID)
        XCTAssertNil(migrated.draft.segments[0].attempt)
        XCTAssertEqual(migrated.draft.segments[0].videoJobRecordID, job.intentID)
        let snapshot = try await videoJobStore.snapshot(id: job.intentID, owner: "alice")
        XCTAssertTrue(snapshot.isActive)
        XCTAssertEqual(snapshot.status, .submitted)
        XCTAssertEqual(snapshot.providerJobID, "historical-provider-job")
    }

    func testHistoryMigrationWithoutProviderIdentityBecomesReviewOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryBatchHistoryReviewTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let store = StoryProjectStore(root: root)
        let videoJobStore = MediaStudioVideoJobStore(
            root: root.appendingPathComponent("jobs", isDirectory: true)
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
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
            prompt: "uncertain historical prompt",
            size: "768P",
            ratio: "16:9",
            seconds: 15
        )
        try await store.commitMediaBatch(legacy)

        let session = UUID()
        let page = try await StoryHistoryAdapter(
            store: store,
            videoJobStore: videoJobStore
        ).loadStoryMediaBatches(
            ownerUserID: "alice",
            accountSessionID: session,
            projectID: project.id,
            after: nil,
            limit: 20
        )
        XCTAssertEqual(page.migrationIssueCount, 0)
        let snapshot = try await videoJobStore.snapshot(id: job.intentID, owner: "alice")
        XCTAssertTrue(snapshot.isActive)
        XCTAssertEqual(snapshot.status, .submissionUncertain)
        XCTAssertNil(snapshot.providerJobID)
        let workload = MediaStudioVideoJobStore.Workload.storyBatchVideo(
            projectID: project.id,
            batchID: legacy.id,
            segmentID: "s1",
            attemptID: job.intentID
        )
        let recovery = try await videoJobStore.recover(
            owner: "alice",
            sessionEpoch: session,
            workload: workload
        )
        XCTAssertEqual(recovery?.mode, .needsReview)
    }

    func testHistoryMigrationPreservesPreparedRecordFromPreHandoffCrash() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryBatchHistoryPreparedTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let store = StoryProjectStore(root: root)
        let videoJobStore = MediaStudioVideoJobStore(
            root: root.appendingPathComponent("jobs", isDirectory: true)
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let project = try await readyProject(store)
        try await store.save(project, owner: "alice")
        var batch = try StoryMediaBatch(
            project: project,
            owner: "alice",
            kind: .videos,
            targets: ["s1"],
            models: models
        )
        let job = StoryMediaBatch.Job()
        let workload = MediaStudioVideoJobStore.Workload.storyBatchVideo(
            projectID: project.id,
            batchID: batch.id,
            segmentID: "s1",
            attemptID: job.intentID
        )
        let firstFrame = try XCTUnwrap(project.segments[0].firstFrame)
        let firstFrameURL = try store.fileURL(
            firstFrame.filename,
            projectID: project.id,
            owner: "alice"
        )
        let request = VideoGenerationRequest(
            modelConfigID: "video",
            prompt: "prepared historical prompt",
            size: "768P",
            seconds: 15,
            inputImage: .init(
                name: "first-frame.png",
                mimeType: firstFrame.mimeType,
                fileURL: firstFrameURL
            ),
            ratio: "16:9"
        )
        let session = UUID()
        _ = try await videoJobStore.stagePrepared(
            request: request,
            id: job.intentID,
            owner: "alice",
            sessionEpoch: session,
            workload: workload
        )
        batch.jobs["videos:s1"] = job
        batch.draft.segments[0].attempt = .init(
            modelConfigID: request.modelConfigID,
            prompt: request.prompt,
            size: request.size,
            ratio: request.ratio,
            seconds: request.seconds
        )
        batch.draft.segments[0].attempt?.id = job.intentID
        try await store.commitMediaBatch(batch)

        let page = try await StoryHistoryAdapter(
            store: store,
            videoJobStore: videoJobStore
        ).loadStoryMediaBatches(
            ownerUserID: "alice",
            accountSessionID: session,
            projectID: project.id,
            after: nil,
            limit: 20
        )
        XCTAssertEqual(page.migrationIssueCount, 0)
        let migrated = try await store.loadMediaBatch(
            owner: "alice",
            projectID: project.id,
            batchID: batch.id
        )
        XCTAssertEqual(migrated.jobs["videos:s1"]?.videoJobRecordID, job.intentID)
        let snapshot = try await videoJobStore.snapshot(id: job.intentID, owner: "alice")
        XCTAssertTrue(snapshot.isActive)
        XCTAssertEqual(snapshot.status, .prepared)
        let recovered = try await videoJobStore.recover(
            owner: "alice",
            sessionEpoch: session,
            workload: workload
        )
        XCTAssertEqual(recovered?.mode, .create)
        XCTAssertNotNil(recovered?.request.inputImage)
    }
}
