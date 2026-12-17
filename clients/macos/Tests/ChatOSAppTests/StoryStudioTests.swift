import AppKit
import ChatOSCore
import ChatOSAgentRuntime
import Foundation
import XCTest
@testable import ChatOSApp

@MainActor
final class StoryStudioTests: XCTestCase {
    func testCreationOnlyPersistsProjectAndOpensWorkspace() async throws {
        let (vm, store, service) = try await fixture()
        let draft = makeProject()
        let created = await vm.create(draft, availableModels: models)
        XCTAssertTrue(created, vm.errorMessage ?? "Story creation failed without an error message")
        XCTAssertEqual(vm.selectedProjectID, draft.id)
        XCTAssertEqual(vm.projects.first?.models.textModelID, draft.models.textModelID)
        XCTAssertEqual(vm.projects.first?.models.imageModelID, draft.models.imageModelID)
        XCTAssertEqual(vm.projects.first?.models.videoModelID, draft.models.videoModelID)
        XCTAssertEqual(vm.projects.first?.models.supportedVideoDurations, Array(4...15))
        XCTAssertTrue(vm.project?.segments.isEmpty == true)
        let calls = await service.events()
        XCTAssertTrue(calls.isEmpty, "Creating must not call text/image/video providers")
        let snapshot = try await store.load(owner: "alice")
        XCTAssertEqual(snapshot.projects.first?.title, "Test Story")
        vm.backToList()
        XCTAssertNil(vm.project)
        vm.open(draft.id)
        XCTAssertEqual(vm.project?.id, draft.id)
    }

    func testTaskDisabledModelsAreSelectableAndMissingModelsRejectCreation() async throws {
        let (vm, _, _) = try await fixture()
        XCTAssertFalse(models[0].taskEnabled)
        let first = await vm.create(makeProject(), availableModels: models)
        XCTAssertTrue(first)
        var draft = makeProject(); draft.models.videoModelID = "removed"
        let second = await vm.create(draft, availableModels: models)
        XCTAssertFalse(second)
        XCTAssertEqual(vm.projects.count, 1)
    }

    func testAccountsRemainIsolatedAndReopeningRestoresDraft() async throws {
        let (vm, _, _) = try await fixture()
        let draft = makeProject()
        _ = await vm.create(draft, availableModels: models)
        vm.activate(userID: "bob")
        try await idle(vm)
        XCTAssertTrue(vm.projects.isEmpty)
        XCTAssertNil(vm.selectedProjectID)
        vm.activate(userID: "alice")
        try await idle(vm)
        XCTAssertEqual(vm.projects.map(\.id), [draft.id])
        XCTAssertNil(vm.selectedProjectID, "Entering the tab should start at the list")
    }

    func testSameAccountActivationRetriesAfterInitialCatalogFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryStudioRetryTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let store = StoryProjectStore(root: root)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        }
        let project = makeProject()
        let catalog = RetryingStoryProjectCatalog(project: project)
        let service = StoryTestService()
        let vm = StoryStudioViewModel(
            media: service,
            planner: service,
            store: store,
            projectCatalog: catalog
        )

        vm.activate(userID: "alice")
        for _ in 0..<100 where vm.isLoading {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(vm.projects.isEmpty)
        XCTAssertNotNil(vm.errorMessage)

        vm.activate(userID: "alice")
        for _ in 0..<100 where vm.isLoading {
            try await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertEqual(vm.projects.map(\.id), [project.id])
        XCTAssertNil(vm.errorMessage)
        let calls = await catalog.callCount()
        XCTAssertEqual(calls, 2)
    }

    func testLateProjectCatalogPageCannotReplaceTheCurrentAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryStudioCatalogTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let store = StoryProjectStore(root: root)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        }
        let catalog = DeferredStoryProjectCatalog()
        let service = StoryTestService()
        let vm = StoryStudioViewModel(
            media: service,
            planner: service,
            store: store,
            projectCatalog: catalog
        )
        var alice = makeProject()
        alice.title = "Alice Story"
        var bob = makeProject()
        bob.title = "Bob Story"

        vm.activate(userID: "alice")
        for _ in 0..<100 where await !catalog.hasRequest(ownerUserID: "alice") {
            try await Task.sleep(for: .milliseconds(5))
        }
        vm.activate(userID: "bob")
        for _ in 0..<100 where await !catalog.hasRequest(ownerUserID: "bob") {
            try await Task.sleep(for: .milliseconds(5))
        }
        await catalog.complete(ownerUserID: "alice", projects: [alice])
        await catalog.complete(ownerUserID: "bob", projects: [bob])
        for _ in 0..<100 where vm.isLoading { try await Task.sleep(for: .milliseconds(5)) }

        XCTAssertEqual(vm.owner, "bob")
        XCTAssertEqual(vm.projects.map(\.title), ["Bob Story"])
        XCTAssertFalse(vm.isLoading)
    }

    func testLateProjectCreationCannotPublishIntoTheCurrentAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryStudioMutationTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let store = StoryProjectStore(root: root)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        }
        let persistence = DeferredStoryProjectMutationPersistence()
        let service = StoryTestService()
        let vm = StoryStudioViewModel(
            media: service,
            planner: service,
            store: store,
            projectMutation: persistence
        )
        vm.activate(userID: "alice")
        for _ in 0..<100 where vm.isLoading {
            try await Task.sleep(for: .milliseconds(5))
        }
        let draft = makeProject()
        let creation = Task { await vm.create(draft, availableModels: models) }
        for _ in 0..<100 where await !persistence.hasRequest(ownerUserID: "alice") {
            try await Task.sleep(for: .milliseconds(5))
        }

        vm.activate(userID: "bob")
        await persistence.complete(ownerUserID: "alice", project: draft)
        let created = await creation.value
        for _ in 0..<100 where vm.isLoading {
            try await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertFalse(created)
        XCTAssertEqual(vm.owner, "bob")
        XCTAssertTrue(vm.projects.isEmpty)
        XCTAssertNil(vm.selectedProjectID)
        XCTAssertFalse(vm.isBusy)
        XCTAssertNil(vm.errorMessage)
    }

    func testLateStoryEditCannotPublishIntoTheCurrentAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryStudioEditMutationTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let store = StoryProjectStore(root: root)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        }
        var alice = makeProject()
        alice.title = "Alice Story"
        var bob = makeProject()
        bob.title = "Bob Story"
        try await store.save(alice, owner: "alice")
        try await store.save(bob, owner: "bob")
        let persistence = DeferredStoryProjectMutationPersistence()
        let service = StoryTestService()
        let vm = StoryStudioViewModel(
            media: service,
            planner: service,
            store: store,
            projectMutation: persistence
        )

        vm.activate(userID: "alice")
        for _ in 0..<100 where vm.isLoading {
            try await Task.sleep(for: .milliseconds(5))
        }
        vm.open(alice.id)
        vm.saveSource("Edited Alice source", style: alice.style, ratio: alice.ratio)
        for _ in 0..<100 where await !persistence.hasRequest(ownerUserID: "alice") {
            try await Task.sleep(for: .milliseconds(5))
        }

        vm.activate(userID: "bob")
        var editedAlice = alice
        editedAlice.source = "Edited Alice source"
        await persistence.complete(ownerUserID: "alice", project: editedAlice)
        for _ in 0..<100 where vm.isLoading {
            try await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertEqual(vm.owner, "bob")
        XCTAssertEqual(vm.projects.map(\.title), ["Bob Story"])
        XCTAssertNil(vm.selectedProjectID)
        XCTAssertFalse(vm.isBusy)
        XCTAssertNil(vm.errorMessage)
    }

    func testLateStoryImageImportCannotPublishIntoTheCurrentAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryStudioImageImportTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let store = StoryProjectStore(root: root)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        }
        var alice = makeProject()
        alice.title = "Alice Story"
        alice.props = [.init(id: "key", name: "Key", description: "An old key")]
        var bob = makeProject()
        bob.title = "Bob Story"
        try await store.save(alice, owner: "alice")
        try await store.save(bob, owner: "bob")
        let importer = DeferredStoryImageImporter()
        let service = StoryTestService()
        let vm = StoryStudioViewModel(
            media: service,
            planner: service,
            store: store,
            storyImageImport: importer
        )

        vm.activate(userID: "alice")
        for _ in 0..<100 where vm.isLoading {
            try await Task.sleep(for: .milliseconds(5))
        }
        vm.open(alice.id)
        vm.importImage(
            .init(id: "generated-key", mimeType: "image/png"),
            assetID: "key",
            segmentID: nil
        )
        for _ in 0..<100 where await !importer.hasRequest(ownerUserID: "alice") {
            try await Task.sleep(for: .milliseconds(5))
        }

        vm.activate(userID: "bob")
        var importedAlice = alice
        importedAlice.props[0].media.images.append(
            .init(filename: "imported.png", mimeType: "image/png")
        )
        await importer.complete(ownerUserID: "alice", project: importedAlice)
        for _ in 0..<100 where vm.isLoading {
            try await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertEqual(vm.owner, "bob")
        XCTAssertEqual(vm.projects.map(\.title), ["Bob Story"])
        XCTAssertNil(vm.selectedProjectID)
        XCTAssertFalse(vm.isBusy)
        XCTAssertNil(vm.errorMessage)
    }

    func testLateVideoTailExtractionCannotPublishIntoTheCurrentAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryStudioTailExtractionTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let store = StoryProjectStore(root: root)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        }
        var alice = makeProject()
        alice.title = "Alice Story"
        var segment = StorySegment(
            id: "segment-1",
            title: "Segment",
            synopsis: "Segment",
            sourceRange: .init(start: 0, end: alice.source.count)
        )
        segment.video = .init(
            filename: "video.mp4",
            jobID: "job-1",
            modelName: "video-model"
        )
        alice.segments = [segment]
        var bob = makeProject()
        bob.title = "Bob Story"
        try await store.save(alice, owner: "alice")
        try await store.save(bob, owner: "bob")
        let extractor = DeferredStoryVideoTailExtractor()
        let service = StoryTestService()
        let vm = StoryStudioViewModel(
            media: service,
            planner: service,
            store: store,
            storyVideoTailExtraction: extractor
        )

        vm.activate(userID: "alice")
        for _ in 0..<100 where vm.isLoading {
            try await Task.sleep(for: .milliseconds(5))
        }
        vm.open(alice.id)
        vm.reextractVideoLastFrame("segment-1")
        for _ in 0..<100 where await !extractor.hasRequest(ownerUserID: "alice") {
            try await Task.sleep(for: .milliseconds(5))
        }

        vm.activate(userID: "bob")
        var extractedAlice = alice
        let tail = StoryImage(
            filename: "tail.png",
            mimeType: "image/png",
            derivedFromVideoJobID: "job-1"
        )
        extractedAlice.segments[0].lastFrames.images.append(tail)
        extractedAlice.segments[0].actualVideoLastFrameID = tail.id
        await extractor.complete(ownerUserID: "alice", project: extractedAlice)
        for _ in 0..<100 where vm.isLoading {
            try await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertEqual(vm.owner, "bob")
        XCTAssertEqual(vm.projects.map(\.title), ["Bob Story"])
        XCTAssertNil(vm.selectedProjectID)
        XCTAssertTrue(vm.activeVideoFrameExtractions.isEmpty)
        XCTAssertNil(vm.errorMessage)
    }

    func testLateStoryHistoryCannotPublishIntoTheCurrentAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "StoryStudioHistoryTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let store = StoryProjectStore(root: root)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        }
        var alice = makeProject()
        alice.title = "Alice Story"
        var bob = makeProject()
        bob.title = "Bob Story"
        try await store.save(alice, owner: "alice")
        try await store.save(bob, owner: "bob")
        let history = DeferredStoryHistory()
        let service = StoryTestService()
        let vm = StoryStudioViewModel(
            media: service,
            planner: service,
            store: store,
            storyHistory: history
        )

        vm.activate(userID: "alice")
        for _ in 0..<100 where vm.isLoading { try await Task.sleep(for: .milliseconds(5)) }
        vm.open(alice.id)
        for _ in 0..<100 where await !history.hasRunRequest(ownerUserID: "alice") {
            try await Task.sleep(for: .milliseconds(5))
        }

        vm.activate(userID: "bob")
        for _ in 0..<100 where vm.isLoading { try await Task.sleep(for: .milliseconds(5)) }
        vm.open(bob.id)
        for _ in 0..<100 where await !history.hasRunRequest(ownerUserID: "bob") {
            try await Task.sleep(for: .milliseconds(5))
        }

        await history.completeRuns(
            ownerUserID: "alice",
            page: .init(runs: [historyRun(project: alice, owner: "alice")])
        )
        await history.completeRuns(
            ownerUserID: "bob",
            page: .init(runs: [historyRun(project: bob, owner: "bob")])
        )
        for _ in 0..<100 where await !history.hasBatchRequest(ownerUserID: "bob") {
            try await Task.sleep(for: .milliseconds(5))
        }
        await history.completeBatches(
            ownerUserID: "bob",
            page: .init(batches: [historyBatch(project: bob, owner: "bob")])
        )
        for _ in 0..<100 where vm.isLoadingAgentRuns {
            try await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertEqual(vm.owner, "bob")
        XCTAssertEqual(vm.selectedProjectID, bob.id)
        XCTAssertEqual(vm.agentRuns.map(\.ownerUserID), ["bob"])
        XCTAssertEqual(vm.mediaBatches.map(\.ownerUserID), ["bob"])
        XCTAssertEqual(vm.mediaBatches.map(\.projectID), [bob.id])
        XCTAssertFalse(vm.isLoadingAgentRuns)
    }

    var models: [MediaGenerationModel] {
        [("text", "gpt-6.1-sol"), ("text-alt", "gpt-6-luna"),
         ("image", "gpt-image-2"), ("video", "MiniMax-H3")].map { id, model in
            .init(id: id, name: id, provider: "gpt", modelName: model, enabled: true, taskEnabled: false, hasAPIKey: true)
        }
    }
    func makeProject() -> StoryProject {
        var project = StoryProject(title: "  Test Story  ", description: "Description", models: .init(textModelID: "text", imageModelID: "image", videoModelID: "video"))
        project.source = "测试剧情正文，覆盖所有测试分段。"
        return project
    }
    func historyRun(project: StoryProject, owner: String) -> StoryPlanningRunSnapshot {
        StoryPlanningRunSnapshot(
            id: UUID(),
            ownerUserID: owner,
            projectID: project.id,
            stage: .outline,
            targetIDs: [],
            baseProjectFingerprint: "fingerprint",
            draft: project,
            events: [],
            status: .paused,
            stopReason: nil,
            modelCalls: 0,
            usesCloudMemory: true,
            applied: false,
            abandonedAt: nil,
            updatedAt: .now
        )
    }
    func historyBatch(project: StoryProject, owner: String) -> StoryMediaBatchSnapshot {
        StoryMediaBatchSnapshot(
            id: UUID(),
            ownerUserID: owner,
            projectID: project.id,
            kind: .assets,
            status: .paused,
            steps: [
                .init(
                    id: "assets:character-1",
                    kind: .assets,
                    targetID: "character-1",
                    completed: false
                ),
            ],
            events: [],
            consentAt: .now,
            error: nil,
            updatedAt: .now
        )
    }
    func readyProject(_ store: StoryProjectStore) async throws -> StoryProject {
        var draft = makeProject()
        let frame = try await store.saveImage(Data("test-image".utf8), mimeType: "image/png", projectID: draft.id, owner: "alice")
        draft.segments = ["s1", "s2"].enumerated().map { index, id in
            var segment = StorySegment(id: id, title: id, synopsis: id, sourceRange: .init(start: index, end: index + 1))
            segment.detail = makeDetail(); segment.firstFrames.images = [frame]; segment.confirmedFrameID = frame.id
            segment.lastFrames.images = [frame]; segment.confirmedLastFrameID = frame.id
            return segment
        }
        return draft
    }
    func characterProfile() -> StoryCharacterProfile {
        .init(isProtagonist: true, roleInStory: "主角", appearance: "短发", personality: "坚定", motivation: "完成任务",
              relationships: "独立行动", costume: "深色外套", consistencyNotes: "保持发型与服装一致")
    }
    func sceneProfile() -> StorySceneProfile {
        .init(roleInStory: "故事发生地", setting: "当代室内", spatialLayout: "门在北侧，窗在东侧",
              lightingAndPalette: "暖色", keyElements: "木桌", atmosphere: "安静", consistencyNotes: "保持空间方位一致")
    }
    func makeDetail() -> StorySegmentDetail {
        .init(firstFramePrompt: "first frame", shots: [.init(start: 0, end: 15, prompt: "slow tracking shot")],
              continuityIn: "enter", continuityOut: "exit", audio: "wind", constraints: "same character",
              lastFramePrompt: "last frame")
    }
    func fixture() async throws -> (StoryStudioViewModel, StoryProjectStore, StoryTestService) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StoryStudioTests-\(UUID().uuidString)", isDirectory: true)
        let store = StoryProjectStore(root: root)
        addTeardownBlock { if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) } }
        let service = StoryTestService()
        let vm = StoryStudioViewModel(
            media: service,
            planner: service,
            store: store,
            mediaWorker: TestMediaWorkerImageNormalizer()
        )
        vm.activate(userID: "alice"); try await idle(vm)
        return (vm, store, service)
    }
    func idle(_ vm: StoryStudioViewModel) async throws {
        for _ in 0..<300 where vm.isBusy || vm.isLoading || vm.hasActiveAssetGenerations
            || vm.hasActiveFrameGenerations || vm.hasActiveVideoGenerations {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(vm.isBusy); XCTAssertFalse(vm.isLoading)
        XCTAssertFalse(vm.hasActiveAssetGenerations); XCTAssertFalse(vm.hasActiveFrameGenerations)
        XCTAssertFalse(vm.hasActiveVideoGenerations)
    }
}
