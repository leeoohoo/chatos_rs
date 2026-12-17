import AppKit
import ChatOSCore
import ChatOSAgentRuntime
import Foundation
import XCTest
@testable import ChatOSApp

extension StoryStudioTests {
    func testCompletedVideoCanBeRegeneratedWhileOldVersionRemainsInHistory() async throws {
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
        let createdForRegeneration = await vm.create(draft, availableModels: models)
        XCTAssertTrue(createdForRegeneration)

        vm.regenerateCompletedVideo("s1", availableModels: models, userIdeas: "节奏更舒缓")
        try await idle(vm)

        let saved = try XCTUnwrap(vm.project?.segments.first)
        XCTAssertEqual(saved.video?.jobID, "remote-job")
        XCTAssertEqual(saved.archivedVideos.map(\.jobID), ["old-job"])
        XCTAssertEqual(saved.previousAttempts.map(\.id), [attempt.id])
        let group = try XCTUnwrap(vm.creationHistoryGroups.first)
        XCTAssertEqual(group.videos.count, 2)
        XCTAssertEqual(group.currentVideos.map(\.segmentID), ["s1"])
        XCTAssertTrue(group.isComplete)
        let regenerationEvents = await service.events()
        XCTAssertEqual(regenerationEvents.filter { $0 == "video" }.count, 1)
        let capturedRequest = await service.lastVideoRequest()
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertNil(request.inputImage)
        XCTAssertNil(request.lastFrameImage)
        let referenceVideo = try XCTUnwrap(request.referenceVideo)
        XCTAssertTrue(referenceVideo.base64Data.isEmpty)
        let capturedReferenceData = await service.lastVideoReferenceData()
        XCTAssertEqual(capturedReferenceData, Data("old-video".utf8))
        XCTAssertEqual(request.referencePurpose, .edit)
        XCTAssertTrue(request.prompt.contains("参考视频1就是本段需要修改的原视频"))
        XCTAssertTrue(request.prompt.contains("节奏更舒缓"))
    }

    func testCompletedSegmentPlanCanBeRegeneratedAndArchivesItsOldVideo() async throws {
        let (vm, store, service) = try await fixture()
        var draft = makeProject()
        let frame = try await store.saveImage(
            Data("frame".utf8), mimeType: "image/png", projectID: draft.id, owner: "alice"
        )
        let oldVideo = try await store.saveVideo(
            .init(id: "old-plan-job", modelConfigID: "video", modelName: "MiniMax-H3", createdAt: "",
                  mimeType: "video/mp4", videoData: Data("old-video".utf8)),
            projectID: draft.id, owner: "alice"
        )
        var attempt = StoryVideoAttempt(
            modelConfigID: "video", prompt: "old plan", size: "768P", ratio: "16:9"
        )
        attempt.jobID = "old-plan-job"; attempt.status = "completed"
        var segment = StorySegment(id: "s1", title: "A", synopsis: "A", sourceRange: .init(start: 0, end: 1))
        segment.detail = makeDetail()
        segment.firstFrames.images = [frame]; segment.confirmedFrameID = frame.id
        segment.attempt = attempt; segment.video = oldVideo
        draft.segments = [segment]
        let created = await vm.create(draft, availableModels: models)
        XCTAssertTrue(created)

        vm.regenerateSegmentPlans(["s1"], userIdeas: "换成近景")
        try await idle(vm)

        let saved = try XCTUnwrap(vm.project?.segments.first)
        XCTAssertNil(saved.video)
        XCTAssertNil(saved.attempt)
        XCTAssertEqual(saved.archivedVideos.map(\.jobID), ["old-plan-job"])
        XCTAssertEqual(saved.detail?.firstFramePrompt, "a girl")
        XCTAssertNil(saved.confirmedFrameID)
        let planningEvents = await service.events()
        XCTAssertEqual(planningEvents.filter { $0 == "story_update_segment" }.count, 1)
    }

    func testUnsupportedDurationStopsBeforeSubmitting() async throws {
        let (vm, store, service) = try await fixture()
        var draft = try await readyProject(store); draft.models.videoModelID = "text"
        _ = await vm.create(draft, availableModels: models)
        vm.selectedSegments = ["s1"]
        vm.generateBatch(availableModels: models); try await idle(vm)
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertNil(vm.project?.segments[0].attempt)
        let events = await service.events(); XCTAssertTrue(events.isEmpty)
    }

    func testPreflightVideoFailureRemainsOwnedByDurableJobAfterHandoff() async throws {
        let (vm, store, service) = try await fixture()
        await service.setPreflightVideoFailure(true)
        let draft = try await readyProject(store)
        _ = await vm.create(draft, availableModels: models)
        vm.selectedSegments = ["s1"]
        vm.generateBatch(availableModels: models)
        try await idle(vm)

        let segment = try XCTUnwrap(vm.project?.segments.first)
        XCTAssertNil(segment.attempt)
        XCTAssertNotNil(segment.videoJobRecordID,
                        "Once handoff commits, failures must not recreate the legacy writer")
        XCTAssertEqual(segment.error, "preflight rejected")
        XCTAssertNil(segment.video)
    }

    func testLegacyMiniMaxPromptFailureIsUnlockedWhenProjectLoads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StoryPreflightMigration-\(UUID())")
        let store = StoryProjectStore(root: root)
        addTeardownBlock { if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) } }
        var project = makeProject()
        var segment = StorySegment(id: "s1", title: "A", synopsis: "A", sourceRange: .init(start: 0, end: 1))
        segment.attempt = .init(modelConfigID: "video", prompt: String(repeating: "长提示", count: 3_000),
                                size: "768P", ratio: "16:9")
        segment.error = "MiniMax 视频提示词不能为空，且不能超过 7000 字符。"
        project.segments = [segment]
        try await store.save(project, owner: "alice")

        let loaded = try await store.load(owner: "alice")
        XCTAssertNil(loaded.projects.first?.segments.first?.attempt)
        XCTAssertEqual(loaded.projects.first?.segments.first?.error,
                       "MiniMax 视频提示词不能为空，且不能超过 7000 字符。")
    }

    func testManualRetryArchivesIntentAndNeverImmediatelyGenerates() async throws {
        let (vm, _, service) = try await fixture()
        var draft = makeProject()
        var segment = StorySegment(id: "s1", title: "s1", synopsis: "s1", sourceRange: .init(start: 0, end: 1))
        segment.attempt = .init(modelConfigID: "video", prompt: "test", size: "768P", ratio: "16:9")
        draft.segments = [segment]
        _ = await vm.create(draft, availableModels: models)
        vm.resumeVideo("s1")
        XCTAssertNotNil(vm.errorMessage)
        vm.allowRetryAfterVerification("s1"); try await idle(vm)
        XCTAssertNil(vm.project?.segments[0].attempt)
        XCTAssertEqual(vm.project?.segments[0].previousAttempts.count, 1)
        let events = await service.events(); XCTAssertTrue(events.isEmpty)
    }

    func testVerifiedDurableRetryReleaseIsCrashSafeAndNeverCallsProvider() async throws {
        let (vm, store, service) = try await fixture()
        await service.setPreflightVideoFailure(true)
        let draft = try await readyProject(store)
        _ = await vm.create(draft, availableModels: models)
        vm.selectedSegments = ["s1"]
        vm.generateBatch(availableModels: models)
        try await idle(vm)

        let failed = try XCTUnwrap(vm.project)
        let recordID = try XCTUnwrap(failed.segments[0].videoJobRecordID)
        let jobStore = MediaStudioVideoJobStore(
            root: store.root.appendingPathComponent("MediaJobs", isDirectory: true)
        )
        let workload = MediaStudioVideoJobStore.Workload.storyVideo(
            projectID: failed.id,
            segmentID: "s1",
            attemptID: recordID
        )
        // Simulate a process death after the durable terminal marker but before Story clears
        // its association. The user action must replay that second half without resubmission.
        _ = try await jobStore.activate(
            id: recordID,
            owner: "alice",
            sessionEpoch: vm.session,
            workload: workload
        )
        _ = try await jobStore.releaseAfterVerifiedRetry(
            id: recordID,
            owner: "alice",
            sessionEpoch: vm.session,
            workload: workload
        )
        let callsBeforeRelease = await service.events()

        vm.allowRetryAfterVerification("s1")
        try await idle(vm)

        let released = try XCTUnwrap(vm.project?.segments[0])
        XCTAssertNil(released.videoJobRecordID)
        XCTAssertNil(released.attempt)
        XCTAssertNil(released.video)
        XCTAssertNil(released.error)
        XCTAssertTrue(released.isReady)
        XCTAssertTrue(released.previousAttempts.isEmpty)
        let callsAfterRelease = await service.events()
        XCTAssertEqual(callsAfterRelease, callsBeforeRelease,
                       "Verified release must not create or resume a provider task")
        let audit = try await jobStore.snapshot(id: recordID, owner: "alice")
        XCTAssertEqual(audit.status, .cancelled)
        XCTAssertEqual(audit.failurePhase, "verified_retry_release")
    }

    func testAccountSwitchDropsLateVerifiedReleaseResult() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryRetryReleaseSessionTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let store = StoryProjectStore(root: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let service = StoryTestService()
        let release = DeferredStoryVideoReleaseGenerator()
        let vm = StoryStudioViewModel(
            media: service,
            planner: service,
            store: store,
            storyVideoGeneration: release
        )
        vm.activate(userID: "alice")
        try await idle(vm)
        var project = try await readyProject(store)
        project.version = 3
        project.segments[0].videoJobRecordID = UUID()
        project.segments[0].error = "needs review"
        let created = await vm.create(project, availableModels: models)
        XCTAssertTrue(created)

        vm.allowRetryAfterVerification("s1")
        for _ in 0..<100 where await !release.hasRequest() {
            try await Task.sleep(for: .milliseconds(5))
        }
        let hasReleaseRequest = await release.hasRequest()
        XCTAssertTrue(hasReleaseRequest)
        var released = project
        released.segments[0].videoJobRecordID = nil
        released.segments[0].error = nil

        vm.activate(userID: "bob")
        try await idle(vm)
        await release.complete(with: released)
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertTrue(vm.projects.isEmpty)
        XCTAssertNil(vm.project)
    }

    func testStoreRejectsTraversalAndPreservesCorruptProjects() async throws {
        let (_, store, _) = try await fixture()
        let draft = makeProject()
        try await store.save(draft, owner: "alice")
        XCTAssertThrowsError(try store.fileURL("../../secret", projectID: draft.id, owner: "alice"))
        let manifest = try store.fileURL("project.json", projectID: draft.id, owner: "alice")
        try Data("broken".utf8).write(to: manifest)
        let snapshot = try await store.load(owner: "alice")
        XCTAssertEqual(snapshot.unreadableCount, 1)
        XCTAssertTrue(snapshot.projects.isEmpty)
        XCTAssertEqual(try String(contentsOf: manifest, encoding: .utf8), "broken")
    }

    func testSigningOutDuringPlanningDropsLateOutput() async throws {
        let (vm, store, service) = try await fixture()
        await service.setDelay(true)
        var draft = makeProject(); draft.source = "Full story"
        _ = await vm.create(draft, availableModels: models)
        vm.planOutline(); vm.activate(userID: "bob")
        try await idle(vm)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(vm.projects.isEmpty)
        let alice = try await store.load(owner: "alice")
        XCTAssertTrue(alice.projects[0].segments.isEmpty)
    }

    func testPauseFinishesCurrentRefinementAndRetainsItsCheckpoint() async throws {
        let (vm, _, service) = try await fixture()
        var draft = makeProject(); draft.source = "Story"
        _ = await vm.create(draft, availableModels: models)
        vm.planOutline(); try await idle(vm)
        await service.setDelay(true)
        vm.refineSegments(["s1", "s2", "s3"])
        for _ in 0..<30 {
            if await service.events().contains("story_update_segment") { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        vm.requestPause(); try await idle(vm)
        XCTAssertNotNil(vm.project?.segments[0].detail)
        XCTAssertNil(vm.project?.segments[1].detail)
        let events = await service.events()
        XCTAssertEqual(events.filter { $0 == "story_update_segment" }.count, 1)
    }

    func testRunningProjectCanBeReopenedFromListAndUnsavedTextSurvivesNavigation() async throws {
        let (vm, _, service) = try await fixture()
        var draft = makeProject(); draft.source = "Story"
        _ = await vm.create(draft, availableModels: models)
        vm.rememberSourceDraft(projectID: draft.id, source: "Unsaved edit", style: draft.style, ratio: draft.ratio)
        vm.backToList(); vm.open(draft.id)
        XCTAssertEqual(vm.sourceDraft(for: draft).source, "Unsaved edit")
        await service.setDelay(true)
        vm.planOutline()
        XCTAssertEqual(vm.activeProjectID, draft.id)
        vm.backToList(); vm.open(draft.id)
        XCTAssertEqual(vm.selectedProjectID, draft.id, "A running project must remain accessible from the list")
        try await idle(vm)
    }

    func testPausedAgentDraftDoesNotLockOrReplaceCanonicalProjectAfterReopen() async throws {
        let (vm, store, _) = try await fixture()
        let canonical = makeProject()
        _ = await vm.create(canonical, availableModels: models)

        var run = try StoryAgentRun(project: canonical, owner: "alice", stage: .outline,
                                    targetIDs: [], policy: .init())
        run.draft.characters = [.init(id: "hero", name: "主角", profile: characterProfile())]
        run.draft.scenes = [.init(id: "room", name: "房间", profile: sceneProfile())]
        run.draft.segments = [.init(id: "s1", title: "开场", synopsis: "主角进入房间",
                                    sourceRange: .init(start: 0, end: canonical.source.count),
                                    characterIDs: ["hero"], sceneIDs: ["room"])]
        run.checkpoint.status = .paused
        run.checkpoint.stopReason = "Paused for test"
        run.updatedAt = Date().addingTimeInterval(1)
        try await store.saveRun(run, owner: "alice")

        let other = StoryProject(title: "Another Story", description: "", models: canonical.models)
        _ = await vm.create(other, availableModels: models)
        vm.open(canonical.id)
        for _ in 0..<100 where vm.isLoadingAgentRuns { try await Task.sleep(for: .milliseconds(10)) }

        let saved = try XCTUnwrap(vm.project)
        XCTAssertTrue(saved.characters.isEmpty, "An unfinished run must not overwrite the canonical project")
        XCTAssertFalse(vm.isPresentingAgentDraft(projectID: canonical.id))
        let presented = vm.presentationProject(for: saved)
        XCTAssertTrue(presented.characters.isEmpty)
        XCTAssertTrue(presented.scenes.isEmpty)
        XCTAssertTrue(presented.segments.isEmpty)
        XCTAssertEqual(vm.recoverableAgentRun(projectID: canonical.id)?.draft.characters.map(\.id), ["hero"])

        vm.open(other.id)
        for _ in 0..<100 where vm.isLoadingAgentRuns { try await Task.sleep(for: .milliseconds(10)) }
        let otherSaved = try XCTUnwrap(vm.project)
        XCTAssertFalse(vm.isPresentingAgentDraft(projectID: other.id))
        XCTAssertTrue(vm.presentationProject(for: otherSaved).resources.isEmpty)
    }

    func testOpeningProjectAutomaticallyAppliesPausedDraftThatAlreadyPassesCompletionValidation() async throws {
        let (vm, store, _) = try await fixture()
        var canonical = makeProject()
        canonical.scenes = [.init(id: "room", name: "房间", profile: sceneProfile())]
        canonical.segments = [.init(id: "s1", title: "开场", synopsis: "完整剧情",
                                    sourceRange: .init(start: 0, end: canonical.source.count), sceneIDs: ["room"])]
        _ = await vm.create(canonical, availableModels: models)

        var run = try StoryAgentRun(project: canonical, owner: "alice", stage: .refine,
                                    targetIDs: ["s1"], policy: .init())
        run.draft.segments[0].detail = makeDetail()
        run.checkpoint.status = .paused
        run.checkpoint.stopReason = "旧版本误判为无进展"
        run.updatedAt = Date().addingTimeInterval(1)
        try await store.saveRun(run, owner: "alice")

        vm.backToList(); vm.open(canonical.id)
        for _ in 0..<100 where vm.isLoadingAgentRuns { try await Task.sleep(for: .milliseconds(10)) }

        XCTAssertNotNil(vm.project?.segments[0].detail)
        XCTAssertFalse(vm.isPresentingAgentDraft(projectID: canonical.id))
        let history = try await store.loadRuns(owner: "alice", projectID: canonical.id)
        let savedRun = try XCTUnwrap(history.runs.first)
        XCTAssertTrue(savedRun.applied)
        XCTAssertEqual(savedRun.checkpoint.status, .completed)
        XCTAssertNil(savedRun.checkpoint.stopReason)
    }
}
