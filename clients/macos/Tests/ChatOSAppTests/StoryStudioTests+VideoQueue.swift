import AppKit
import ChatOSCore
import ChatOSAgentRuntime
import Foundation
import XCTest
@testable import ChatOSApp

extension StoryStudioTests {
    func testLateMediaBatchOutcomeCannotPublishIntoTheCurrentAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryStudioBatchLifecycleTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let store = StoryProjectStore(root: root)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        }
        let batchExecutor = DeferredStoryMediaBatchExecutor()
        let service = StoryTestService()
        let vm = StoryStudioViewModel(
            media: service,
            planner: service,
            store: store,
            storyMediaBatch: batchExecutor
        )
        vm.activate(userID: "alice")
        for _ in 0..<100 where vm.isLoading { try await Task.sleep(for: .milliseconds(5)) }
        var project = makeProject()
        project.props = [
            .init(id: "hero", name: "Hero", description: "Hero portrait"),
        ]
        let created = await vm.create(project, availableModels: models)
        XCTAssertTrue(created)
        let preparation = try vm.previewMediaBatch(
            kind: .assets,
            targets: ["hero"],
            models: models
        )
        vm.startMediaBatch(preparation, models: models)
        for _ in 0..<100 where await !batchExecutor.hasRequest(ownerUserID: "alice") {
            try await Task.sleep(for: .milliseconds(5))
        }

        vm.activate(userID: "bob")
        for _ in 0..<100 where vm.isLoading { try await Task.sleep(for: .milliseconds(5)) }
        let snapshot = StoryMediaBatchSnapshot(
            id: preparation.batchID,
            ownerUserID: "alice",
            projectID: project.id,
            kind: .assets,
            status: .completed,
            steps: preparation.steps.map {
                .init(
                    id: $0.id,
                    kind: $0.kind,
                    targetID: $0.targetID,
                    completed: true
                )
            },
            events: [],
            consentAt: .now,
            error: nil,
            updatedAt: .now
        )
        await batchExecutor.complete(
            ownerUserID: "alice",
            outcome: .init(batch: snapshot, project: project)
        )
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(vm.owner, "bob")
        XCTAssertTrue(vm.projects.isEmpty)
        XCTAssertTrue(vm.mediaBatches.isEmpty)
        XCTAssertFalse(vm.isBusy)
        XCTAssertNil(vm.errorMessage)
    }

    func testProjectsLoadInBoundedPagesWithoutDroppingOlderProjects() async throws {
        let (_, store, _) = try await fixture()
        var ids: Set<UUID> = []
        for title in ["one", "two", "three"] {
            var project = makeProject()
            project.title = title
            ids.insert(project.id)
            try await store.save(project, owner: "alice")
        }

        let first = try await store.load(owner: "alice", limit: 2)
        XCTAssertEqual(first.projects.count, 2)
        let cursor = try XCTUnwrap(first.nextCursor)
        let second = try await store.load(owner: "alice", after: cursor, limit: 2)
        XCTAssertEqual(second.projects.count, 1)
        XCTAssertNil(second.nextCursor)
        XCTAssertEqual(Set((first.projects + second.projects).map(\.id)), ids)
    }

    func testSettingsPreserveSourcePlansAndChangeOnlyProjectModels() async throws {
        let (vm, _, _) = try await fixture()
        var draft = makeProject(); draft.source = "Full original story"
        draft.segments = [.init(id: "one", title: "Opening", synopsis: "Opening", sourceRange: .init(start: 0, end: 1))]
        _ = await vm.create(draft, availableModels: models)
        var settings = draft
        settings.title = "Updated"; settings.models.textModelID = "text-alt"
        settings.source = "stale form must not overwrite actual story"
        let updated = await vm.updateSettings(settings, availableModels: models)
        XCTAssertTrue(updated)
        XCTAssertEqual(vm.project?.source, draft.source)
        XCTAssertEqual(vm.project?.segments, draft.segments)
        XCTAssertEqual(vm.project?.models.textModelID, "text-alt")
    }

    func testOutlineIsSeparateFromPerSegmentDetailsAndCanResumeRefinement() async throws {
        let (vm, store, service) = try await fixture()
        var draft = makeProject(); draft.source = "Complete story, including its ending."
        _ = await vm.create(draft, availableModels: models)
        vm.planOutline(); try await idle(vm)
        XCTAssertEqual(vm.project?.segments.count, 3)
        XCTAssertEqual(vm.project?.totalSeconds, 45)
        XCTAssertTrue(vm.project?.segments.allSatisfy { $0.detail == nil } == true)
        var events = await service.events()
        XCTAssertEqual(events, ["story_save_outline"])
        vm.refineSegments(["s1"]); try await idle(vm)
        XCTAssertNotNil(vm.project?.segments[0].detail)
        XCTAssertNil(vm.project?.segments[1].detail)
        vm.refineSegments(["s1", "s2", "s3"]); try await idle(vm)
        events = await service.events()
        XCTAssertEqual(events.filter { $0 == "story_update_segment" }.count, 3, "Already finished details must not be re-requested")
        let saved = try await store.load(owner: "alice")
        XCTAssertTrue(saved.projects[0].segments.allSatisfy { $0.detail != nil })
        XCTAssertFalse(events.contains("video")); XCTAssertFalse(events.contains("image"))
    }

    func testAIOptimizationReturnsSuggestionWithoutOverwritingSavedStory() async throws {
        let (vm, _, service) = try await fixture()
        var draft = makeProject(); draft.source = "Original ending stays unchanged."
        _ = await vm.create(draft, availableModels: models)
        vm.optimizeSourceDraft(draft.source, style: draft.style, target: .source)
        try await idle(vm)
        XCTAssertEqual(vm.project?.source, draft.source)
        XCTAssertEqual(vm.optimizationTarget, .source)
        XCTAssertEqual(vm.optimizationSuggestion?.optimizedText, "Improved candidate")
        let events = await service.events()
        XCTAssertTrue(events.contains("story_suggest_optimized_text"))
        vm.clearOptimizationSuggestion()
        XCTAssertNil(vm.optimizationSuggestion)
    }

    func testInvalidOutlineDoesNotOverwriteProject() throws {
        var project = makeProject(); project.source = "Story"
        let invalid = Data(#"{"summary":"summary","props":[],"segments":[{"id":"s1","title":"one","synopsis":"one","propIDs":["missing"]}]}"#.utf8)
        XCTAssertThrowsError(try StoryPlanningTools.applyOutline(invalid, to: project))
        XCTAssertTrue(project.segments.isEmpty)
        let duplicate = Data(#"{"summary":"summary","props":[],"segments":[{"id":"s1","title":"one","synopsis":"one","propIDs":[]},{"id":"s1","title":"two","synopsis":"two","propIDs":[]}]}"#.utf8)
        XCTAssertThrowsError(try StoryPlanningTools.applyOutline(duplicate, to: project))
    }

    func testShotIntervalsMustCoverExactlyFifteenSeconds() throws {
        var detail = makeDetail()
        XCTAssertNoThrow(try detail.validate())
        detail.shots[0].end = 14
        XCTAssertThrowsError(try detail.validate())
        detail.shots = [.init(start: 0, end: 5, prompt: "first"), .init(start: 6, end: 15, prompt: "second")]
        XCTAssertThrowsError(try detail.validate())
        detail.shots = [.init(start: 0, end: 8, prompt: "first"), .init(start: 7, end: 15, prompt: "second")]
        XCTAssertThrowsError(try detail.validate())
    }

    func testReorderingRecomputesPositionsAndInvalidatesContinuity() async throws {
        let (vm, _, _) = try await fixture()
        var draft = makeProject()
        draft.segments = ["s1", "s2"].enumerated().map { index, id in
            var segment = StorySegment(id: id, title: id, synopsis: id, sourceRange: .init(start: index, end: index + 1))
            segment.detail = makeDetail(); return segment
        }
        _ = await vm.create(draft, availableModels: models)
        vm.moveSegment("s2", offset: -1); try await idle(vm)
        XCTAssertEqual(vm.project?.segments.map(\.id), ["s2", "s1"])
        XCTAssertEqual(vm.project?.totalSeconds, 30)
        XCTAssertTrue(vm.project?.segments.allSatisfy { $0.detail == nil } == true)
    }

    func testSequentialQueueContinuesAfterFailureAndDurableJobsDoNotResubmit() async throws {
        let (vm, store, service) = try await fixture()
        await service.setVideoFailure(true)
        let draft = try await readyProject(store)
        _ = await vm.create(draft, availableModels: models)
        vm.selectedSegments = ["s1", "s2"]
        vm.generateBatch(availableModels: models); try await idle(vm)
        XCTAssertNotNil(vm.project?.segments[0].videoJobRecordID)
        XCTAssertNotNil(vm.project?.segments[1].videoJobRecordID,
                       "One failed segment must not stop the next sequential submission")
        XCTAssertNil(vm.project?.segments[0].attempt)
        XCTAssertNil(vm.project?.segments[1].attempt)
        let persisted = try await store.load(owner: "alice")
        XCTAssertNotNil(persisted.projects[0].segments[0].videoJobRecordID)
        XCTAssertNotNil(persisted.projects[0].segments[1].videoJobRecordID)
        let capturedSubmittedRequest = await service.lastVideoRequest()
        let submittedRequest = try XCTUnwrap(capturedSubmittedRequest)
        let submittedFrame = try XCTUnwrap(submittedRequest.inputImage)
        XCTAssertTrue(submittedFrame.base64Data.isEmpty)
        let submittedInputData = await service.lastVideoInputData()
        XCTAssertEqual(submittedInputData, Data("test-image".utf8))
        vm.generateBatch(availableModels: models); try await idle(vm)
        // Both segments remain locked to their original provider jobs.
        let events = await service.events()
        XCTAssertEqual(events.filter { $0 == "video" }.count, 2)
        vm.selectedSegments = ["s1"]
        vm.generateBatch(availableModels: models); try await idle(vm)
        let last = await service.events()
        XCTAssertEqual(last, events, "A durable failed segment cannot be resubmitted by batch")
    }

    func testSelectedVideosRunSequentiallySoActualTailCanFeedTheNextRequest() async throws {
        let (vm, store, service) = try await fixture()
        await service.setDelay(true)
        let draft = try await readyProject(store)
        _ = await vm.create(draft, availableModels: models)
        vm.selectedSegments = ["s1", "s2"]
        vm.generateBatch(availableModels: models)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(vm.isBusy, "Per-segment media must not lock the whole story workspace")
        XCTAssertTrue(vm.isGeneratingVideo("s1", projectID: draft.id))
        XCTAssertFalse(vm.isGeneratingVideo("s2", projectID: draft.id))
        try await idle(vm)
        let maximumConcurrentVideoCalls = await service.maximumConcurrentVideoCalls()
        XCTAssertEqual(maximumConcurrentVideoCalls, 1)
        XCTAssertTrue(vm.project?.segments.allSatisfy { $0.video != nil } == true)
        let persisted = try await store.load(owner: "alice")
        XCTAssertTrue(persisted.projects[0].segments.allSatisfy { $0.video != nil })
    }

    func testDirectVideoQueueContinuesAfterLeavingTheProjectPage() async throws {
        let (vm, store, service) = try await fixture()
        await service.setDelay(true)
        let draft = try await readyProject(store)
        _ = await vm.create(draft, availableModels: models)
        vm.selectedSegments = ["s1", "s2"]
        vm.generateBatch(availableModels: models)
        for _ in 0..<100 where !vm.isGeneratingVideo("s1", projectID: draft.id) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(vm.isGeneratingVideo("s1", projectID: draft.id))

        vm.backToList()
        XCTAssertNil(vm.selectedProjectID)
        try await idle(vm)

        let persisted = try await store.load(owner: "alice")
        XCTAssertTrue(persisted.projects[0].segments.allSatisfy { $0.video != nil })
        let events = await service.events()
        XCTAssertEqual(events.filter { $0 == "video" }.count, 2)
    }

    func testPendingVideoGenerationDoesNotRetainStoryStudioViewModel() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryVideoLifetimeTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let store = StoryProjectStore(root: root)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: root.path) {
                // A provider operation intentionally outlives the ViewModel in this test.
                // Cleanup is best-effort because its final durable write may race teardown.
                try? FileManager.default.removeItem(at: root)
            }
        }
        let service = StoryTestService()
        await service.setDelay(true)
        var viewModel: StoryStudioViewModel? = StoryStudioViewModel(
            media: service,
            planner: service,
            store: store
        )
        weak let weakViewModel = viewModel
        viewModel?.activate(userID: "alice")
        if let viewModel { try await idle(viewModel) }
        let draft = try await readyProject(store)
        let created = await viewModel?.create(draft, availableModels: models)
        XCTAssertTrue(created == true)
        viewModel?.selectedSegments = ["s1"]
        viewModel?.generateBatch(availableModels: models)
        for _ in 0..<100 {
            let events = await service.events()
            if events.contains("video") { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let events = await service.events()
        XCTAssertTrue(events.contains("video"))

        viewModel = nil
        for _ in 0..<20 where weakViewModel != nil { await Task.yield() }
        XCTAssertNil(weakViewModel)
        try await Task.sleep(for: .milliseconds(120))
    }

    func testPreviousVideoGuidanceSendsPreviousCutWithoutFrameInputs() async throws {
        let (vm, store, service) = try await fixture()
        var draft = makeProject()
        draft.source = "测试"
        let frame = try await store.saveImage(
            Data("frame".utf8), mimeType: "image/png", projectID: draft.id, owner: "alice"
        )
        let previousBytes = Data("previous-video".utf8)
        let previousVideo = try await store.saveVideo(
            .init(id: "previous-job", modelConfigID: "video", modelName: "MiniMax-H3", createdAt: "",
                  mimeType: "video/mp4", videoData: previousBytes),
            projectID: draft.id, owner: "alice"
        )
        var previous = StorySegment(id: "s1", title: "上一段", synopsis: "上一段",
                                    sourceRange: .init(start: 0, end: 1))
        previous.detail = makeDetail()
        previous.firstFrames.images = [frame]; previous.confirmedFrameID = frame.id
        previous.video = previousVideo
        var current = StorySegment(id: "s2", title: "当前段", synopsis: "当前段",
                                   sourceRange: .init(start: 1, end: 2))
        current.detail = makeDetail()
        current.firstFrames.images = [frame]; current.confirmedFrameID = frame.id
        current.videoGuidanceMode = .previousVideo
        draft.segments = [previous, current]
        let created = await vm.create(draft, availableModels: models)
        XCTAssertTrue(created)

        vm.selectedSegments = ["s2"]
        vm.generateBatch(availableModels: models)
        try await idle(vm)

        let capturedRequest = await service.lastVideoRequest()
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertNil(request.inputImage)
        XCTAssertNil(request.lastFrameImage)
        let referenceVideo = try XCTUnwrap(request.referenceVideo)
        XCTAssertTrue(referenceVideo.base64Data.isEmpty)
        let capturedReferenceData = await service.lastVideoReferenceData()
        XCTAssertEqual(capturedReferenceData, previousBytes)
        XCTAssertEqual(request.referencePurpose, .extend)
        XCTAssertTrue(request.prompt.contains("参考视频1就是紧邻本段之前的完整成片"))
    }

    func testCompletedVideoCanBeReopenedForEditingWithoutLosingHistory() async throws {
        let (vm, store, service) = try await fixture()
        var draft = makeProject()
        let frame = try await store.saveImage(
            Data("frame".utf8), mimeType: "image/png", projectID: draft.id, owner: "alice"
        )
        let oldVideo = try await store.saveVideo(
            .init(id: "old-job", modelConfigID: "video", modelName: "MiniMax-H3", createdAt: "",
                  mimeType: "video/mp4", videoData: Data("old-video".utf8)),
            projectID: draft.id, owner: "alice"
        )
        var attempt = StoryVideoAttempt(
            modelConfigID: "video", prompt: "old prompt", size: "768P", ratio: "16:9"
        )
        attempt.jobID = "old-job"; attempt.status = "completed"
        var segment = StorySegment(id: "s1", title: "A", synopsis: "A", sourceRange: .init(start: 0, end: 1))
        segment.detail = makeDetail()
        segment.firstFrames.images = [frame]; segment.confirmedFrameID = frame.id
        segment.attempt = attempt; segment.video = oldVideo
        draft.segments = [segment]
        let createdForEditing = await vm.create(draft, availableModels: models)
        XCTAssertTrue(createdForEditing)

        vm.prepareCompletedVideoForEditing("s1")
        try await idle(vm)

        let saved = try XCTUnwrap(vm.project?.segments.first)
        XCTAssertNil(saved.video)
        XCTAssertNil(saved.attempt)
        XCTAssertEqual(saved.archivedVideos.map(\.jobID), ["old-job"])
        XCTAssertEqual(saved.previousAttempts.map(\.id), [attempt.id])
        XCTAssertTrue(saved.isReady)
        let group = try XCTUnwrap(vm.creationHistoryGroups.first)
        XCTAssertEqual(group.videos.map(\.fileURL.lastPathComponent), [oldVideo.filename])
        XCTAssertTrue(group.currentVideos.isEmpty)
        XCTAssertFalse(group.isComplete)
        let editingEvents = await service.events()
        XCTAssertTrue(editingEvents.isEmpty)
    }
}
