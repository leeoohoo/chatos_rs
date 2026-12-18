import AppKit
import ChatOSAPI
import ChatOSCore
import Foundation
import XCTest
@testable import ChatOSApp

final class MediaStudioHistoryStoreTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MediaStudioTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testImageAndVideoSurviveNewStoreAndAreIsolatedByAccount() async throws {
        let root = try directory()
        let first = MediaStudioHistoryStore(root: root)
        let image = try await first.saveImage(Self.image(), prompt: "original prompt", owner: "alice")
        let video = try await first.saveVideo(Self.video(), prompt: "video prompt", owner: "alice")
        XCTAssertNil(image.images[0].base64Data)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(image.images[0].url)), Self.png)
        XCTAssertEqual(try Data(contentsOf: video.fileURL), Self.video().videoData)
        let second = MediaStudioHistoryStore(root: root)
        let restored = try await second.load(owner: "alice")
        XCTAssertEqual(restored.images, [image])
        XCTAssertEqual(restored.videos, [video])
        XCTAssertEqual(restored.images[0].prompt, "original prompt")
        XCTAssertEqual(restored.images[0].images[0].revisedPrompt, "revised")
        let other = try await second.load(owner: "bob")
        XCTAssertTrue(other.images.isEmpty)
        XCTAssertTrue(other.videos.isEmpty)
    }

    func testFileBackedVideoIsCopiedBeforeHistoryManifestCommits() async throws {
        let root = try directory()
        let sourceURL = root.appendingPathComponent("download.tmp")
        let expected = Data((0..<300_000).map { UInt8($0 % 251) })
        try expected.write(to: sourceURL)
        let result = VideoGenerationResult(
            id: "file-video",
            modelConfigID: "video",
            modelName: "MiniMax-H3",
            createdAt: "2026-09-09T00:00:00Z",
            mimeType: "video/mp4",
            videoFile: .init(url: sourceURL, byteCount: expected.count)
        )

        let saved = try await MediaStudioHistoryStore(root: root).saveVideo(
            result,
            prompt: "file-backed",
            owner: "alice"
        )

        XCTAssertEqual(try Data(contentsOf: saved.fileURL), expected)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
        let manifest = saved.fileURL.deletingLastPathComponent().appendingPathComponent("record.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: manifest.path))
    }

    func testFileBackedImageIsCopiedWithoutMaterializingProviderBase64() async throws {
        let root = try directory()
        let sourceURL = root.appendingPathComponent("provider-image.tmp")
        try Self.png.write(to: sourceURL)
        var result: ImageGenerationResult? = .init(
            id: "file-image",
            modelConfigID: "image",
            modelName: "gpt-image-2",
            createdAt: "2026-09-09T00:00:00Z",
            images: [.init(
                id: "file-asset",
                mimeType: "image/png",
                revisedPrompt: "file backed",
                mediaFile: GeneratedMediaFile(
                    url: sourceURL,
                    byteCount: Self.png.count,
                    deleteWhenReleased: true
                )
            )]
        )

        let saved = try await MediaStudioHistoryStore(root: root).saveImage(
            try XCTUnwrap(result),
            prompt: "file-backed",
            owner: "alice"
        )

        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(saved.images.first?.url)), Self.png)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
        result = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceURL.path))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(saved.images.first?.url)), Self.png)
    }

    func testDurableVideoReferenceLookupIsExactAndRejectsEscapingAssetName() async throws {
        let root = try directory()
        let store = MediaStudioHistoryStore(root: root)
        let id = UUID()
        let saved = try await store.saveVideo(
            Self.video(),
            prompt: "durable reference",
            owner: "alice",
            durableRecordID: id.uuidString.lowercased()
        )

        let exactReference = try await store.referencesDurableVideoJob(id: id, owner: "alice")
        let missingReference = try await store.referencesDurableVideoJob(id: UUID(), owner: "alice")
        let foreignOwnerReference = try await store.referencesDurableVideoJob(id: id, owner: "bob")
        XCTAssertTrue(exactReference)
        XCTAssertFalse(missingReference)
        XCTAssertFalse(foreignOwnerReference)

        let manifest = saved.fileURL.deletingLastPathComponent()
            .appendingPathComponent("record.json")
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any]
        )
        var assets = try XCTUnwrap(object["assets"] as? [[String: Any]])
        assets[0]["filename"] = "../foreign.mp4"
        object["assets"] = assets
        try JSONSerialization.data(withJSONObject: object).write(to: manifest, options: .atomic)

        do {
            _ = try await store.referencesDurableVideoJob(id: id, owner: "alice")
            XCTFail("An escaping history asset must fail closed")
        } catch {}
    }

    func testURLImagesAreDownloadedOnceAndRestoreOffline() async throws {
        let root = try directory()
        let transport = HistoryImageTransport()
        var result = Self.image()
        result.images = [.init(id: "remote", mimeType: "image/png", url: URL(string: "https://cdn.example/temporary.png")!)]
        let first = MediaStudioHistoryStore(root: root, transport: transport)
        let item = try await first.saveImage(result, prompt: "remote prompt", owner: "alice")
        let restored = try await MediaStudioHistoryStore(root: root, transport: transport).load(owner: "alice")
        XCTAssertEqual(restored.images, [item])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(restored.images[0].images[0].url)), Self.png)
        let requests = await transport.requests
        let streamRequestCount = await transport.streamRequestCount
        let dataRequestCount = await transport.dataRequestCount
        XCTAssertEqual(requests.count, 1)
        XCTAssertNil(requests[0].headers["Authorization"])
        XCTAssertEqual(streamRequestCount, 1)
        XCTAssertEqual(dataRequestCount, 0)
    }

    func testHistoryLoadsInBoundedPagesWithoutDroppingOlderRecords() async throws {
        let store = MediaStudioHistoryStore(root: try directory())
        var savedIDs: Set<String> = []
        for prompt in ["one", "two", "three"] {
            let item = try await store.saveImage(Self.image(), prompt: prompt, owner: "alice")
            savedIDs.insert(item.id)
        }

        let first = try await store.load(owner: "alice", limit: 2)
        XCTAssertEqual(first.images.count, 2)
        let cursor = try XCTUnwrap(first.nextCursor)
        let second = try await store.load(owner: "alice", after: cursor, limit: 2)
        XCTAssertEqual(second.images.count, 1)
        XCTAssertNil(second.nextCursor)
        XCTAssertEqual(Set((first.images + second.images).map(\.id)), savedIDs)
    }

    func testCorruptRecordDoesNotHideOtherCreationsOrGetOverwritten() async throws {
        let root = try directory()
        let store = MediaStudioHistoryStore(root: root)
        let good = try await store.saveImage(Self.image(), prompt: "good", owner: "alice")
        let bad = try await store.saveImage(Self.image(), prompt: "bad", owner: "alice")
        let manifest = try XCTUnwrap(bad.images[0].url).deletingLastPathComponent().appendingPathComponent("record.json")
        let brokenData = Data("broken JSON".utf8)
        try brokenData.write(to: manifest)
        let loaded = try await store.load(owner: "alice")
        XCTAssertEqual(loaded.images, [good])
        XCTAssertEqual(loaded.unreadableCount, 1)
        XCTAssertEqual(try Data(contentsOf: manifest), brokenData)
        _ = try await store.saveImage(Self.image(), prompt: "another", owner: "alice")
        XCTAssertEqual(try Data(contentsOf: manifest), brokenData)
    }

    func testRecordsUseRelativeFilenamesAndCanMoveWithAppData() async throws {
        let parent = try directory()
        let root = parent.appendingPathComponent("original")
        _ = try await MediaStudioHistoryStore(root: root).saveImage(Self.image(), prompt: "move", owner: "alice")
        let moved = parent.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: root, to: moved)
        let restored = try await MediaStudioHistoryStore(root: moved).load(owner: "alice")
        XCTAssertEqual(restored.images.count, 1)
        let url = try XCTUnwrap(restored.images[0].images[0].url)
        XCTAssertTrue(url.path.hasPrefix(moved.resolvingSymlinksInPath().path))
        XCTAssertEqual(try Data(contentsOf: url), Self.png)
    }

    func testTrashKeepsFilesAndRestoresAcrossLaunchesForTheSameAccount() async throws {
        let root = try directory()
        let store = MediaStudioHistoryStore(root: root)
        let saved = try await store.saveImage(Self.image(), prompt: "keep original", owner: "alice")
        let url = try XCTUnwrap(saved.images.first?.url)

        _ = try await store.moveToTrash(.init(id: saved.id, kind: .image, title: "", fileCount: 0), owner: "alice")
        let restarted = MediaStudioHistoryStore(root: root)
        let history = try await restarted.load(owner: "alice")
        let anonymousTrash = try await restarted.loadTrash(owner: "bob")
        let trash = try await restarted.loadTrash(owner: "alice")
        XCTAssertTrue(history.images.isEmpty)
        XCTAssertTrue(anonymousTrash.items.isEmpty)
        XCTAssertEqual(trash.items[saved.id]?.fileCount, 1)
        XCTAssertEqual(try Data(contentsOf: url), Self.png)

        let restored = try await restarted.restoreFromTrash(id: saved.id, owner: "alice")
        XCTAssertEqual(restored.page.images, [saved])
        XCTAssertTrue(restored.trash.items.isEmpty)
        let reloaded = try await restarted.load(owner: "alice")
        XCTAssertEqual(reloaded.images, [saved])
    }

    func testPurgeDeletesOnlyTrashedStandaloneFilesAndFencesVideoRecovery() async throws {
        let root = try directory()
        let store = MediaStudioHistoryStore(root: root)
        let jobs = MediaStudioVideoJobStore(root: root.appendingPathComponent("jobs"))
        let id = UUID().uuidString.lowercased()
        let video = try await store.saveVideo(Self.video(), prompt: "clip", owner: "alice", durableRecordID: id)
        let retained = try await store.saveImage(Self.image(), prompt: "keep", owner: "alice")
        let managedStory = MediaStudioHistoryTrashItem(
            id: "project:video:segment:job", kind: .storyVideo, title: "story clip", fileCount: 1
        )
        _ = try await store.moveToTrash(managedStory, owner: "alice")
        _ = try await store.moveToTrash(.init(id: id, kind: .video, title: "", fileCount: 1), owner: "alice")
        let referenced = try await store.referencesDurableVideoJob(id: try XCTUnwrap(UUID(uuidString: id)), owner: "alice")
        XCTAssertTrue(referenced)

        let purge = try await store.permanentlyDelete(ids: [id, retained.id, managedStory.id], owner: "alice", jobs: jobs)
        XCTAssertEqual(purge.failedCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: video.fileURL.path))
        let restarted = MediaStudioHistoryStore(root: root)
        let trash = try await restarted.loadTrash(owner: "alice")
        let page = try await restarted.load(owner: "alice")
        XCTAssertNil(trash.items[id])
        XCTAssertNotNil(trash.items[managedStory.id])
        XCTAssertTrue(page.videos.isEmpty)
        XCTAssertEqual(page.images, [retained])
        do {
            _ = try await restarted.saveVideo(Self.video(), prompt: "clip", owner: "alice", durableRecordID: id)
            XCTFail("A purged durable video must never be recreated by recovery.")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: video.fileURL.path))
        }
    }

    func testIndexedPagingSkipsTrashAndIncludesNewRecords() async throws {
        let store = MediaStudioHistoryStore(root: try directory())
        let older = try await store.saveImage(Self.image(), prompt: "older", owner: "alice")
        let removed = try await store.saveImage(Self.image(), prompt: "removed", owner: "alice")
        _ = try await store.load(owner: "alice", limit: 1)
        _ = try await store.moveToTrash(.init(id: removed.id, kind: .image, title: "", fileCount: 1), owner: "alice")
        let newer = try await store.saveImage(Self.image(), prompt: "newer", owner: "alice")
        let first = try await store.load(owner: "alice", limit: 1)
        let second = try await store.load(owner: "alice", after: try XCTUnwrap(first.nextCursor), limit: 1)
        XCTAssertEqual(Set((first.images + second.images).map(\.id)), [older.id, newer.id])
        XCTAssertNil(second.nextCursor)
    }

    func testPurgeResumesAfterRecordDirectoryWasStaged() async throws {
        let root = try directory()
        let store = MediaStudioHistoryStore(root: root)
        let saved = try await store.saveImage(Self.image(), prompt: "staged", owner: "alice")
        let row = MediaStudioHistoryTrashItem(id: saved.id, kind: .image, title: "", fileCount: 1)
        var trash = try await store.moveToTrash(row, owner: "alice")
        let url = try XCTUnwrap(saved.images.first?.url)
        let folder = url.deletingLastPathComponent()
        let account = folder.deletingLastPathComponent()
        let staged = account.appendingPathComponent(".purging-\(saved.id)")
        trash.items[saved.id]?.isPurging = true
        try JSONEncoder().encode(trash).write(to: account.appendingPathComponent(".history-trash.json"))
        try FileManager.default.moveItem(at: folder, to: staged)

        let restarted = MediaStudioHistoryStore(root: root)
        let restored = try await restarted.restoreFromTrash(id: saved.id, owner: "alice")
        XCTAssertTrue(restored.page.images.isEmpty)
        XCTAssertEqual(restored.trash.items[saved.id]?.isPurging, true)
        let deleted = try await restarted.permanentlyDelete(
            ids: [saved.id], owner: "alice", jobs: .init(root: root.appendingPathComponent("jobs"))
        )
        XCTAssertTrue(deleted.trash.items.isEmpty)
        XCTAssertEqual(deleted.failedCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
    }

    func testOneThousandHistoryRecordsCanBePagedWithoutDuplicates() async throws {
        let root = try directory()
        let writer = MediaStudioHistoryStore(root: root)
        let image = Self.image()
        for index in 0..<1_000 {
            _ = try await writer.saveImage(image, prompt: "fixture \(index)", owner: "alice")
        }

        let store = MediaStudioHistoryStore(root: root)
        let start = ContinuousClock.now
        let first = try await store.load(owner: "alice")
        let firstPageTime = start.duration(to: .now)
        let warmStart = ContinuousClock.now
        let warm = try await store.load(owner: "alice")
        let warmPageTime = warmStart.duration(to: .now)
        XCTAssertEqual(first.images.count, MediaStudioHistoryStore.defaultPageSize)
        XCTAssertEqual(first.images, warm.images)

        var ids = Set(first.images.map(\.id))
        var cursor = first.nextCursor
        while let current = cursor {
            let page = try await store.load(owner: "alice", after: current)
            for image in page.images {
                XCTAssertTrue(ids.insert(image.id).inserted)
            }
            cursor = page.nextCursor
        }
        XCTAssertEqual(ids.count, 1_000)
        print("Media history fixture storage only: first page \(firstPageTime); cached index \(warmPageTime)")
    }

    @MainActor
    func testHistoryTrashViewModelUpdatesVisibleListsOnMoveAndRestore() async throws {
        let store = MediaStudioHistoryStore(root: try directory())
        let item = try await store.saveImage(Self.image(), prompt: "move and restore", owner: "alice")
        let vm = MediaStudioViewModel(service: HistoryGenerationService(), historyStore: store)
        vm.section = .history
        vm.activate(userID: "alice")
        try await wait { vm.canUpdateHistoryTrash }
        XCTAssertEqual(vm.history, [item])

        let moved = await vm.moveHistoryItemToTrash(.init(
            id: item.id, kind: .image, title: item.prompt, fileCount: 1
        ))
        XCTAssertTrue(moved)
        XCTAssertTrue(vm.history.isEmpty)
        XCTAssertNotNil(vm.historyTrashItems[item.id])
        await vm.restoreHistoryItem(item.id)
        XCTAssertTrue(vm.historyTrashItems.isEmpty)
        XCTAssertEqual(vm.history, [item])
    }

    @MainActor
    func testGeneratedImageIsRestoredByNewViewModelAndSignOutKeepsDiskHistory() async throws {
        let root = try directory()
        let vm = MediaStudioViewModel(service: HistoryGenerationService(), historyStore: .init(root: root))
        vm.activate(userID: "alice")
        vm.loadIfNeeded()
        try await wait { !vm.isLoadingHistory && !vm.isLoadingModels }
        vm.prompt = "persist this"
        vm.generate()
        try await wait { !vm.isGenerating }
        XCTAssertEqual(vm.history.count, 1)
        XCTAssertNil(vm.historyErrorMessage)
        let saved = vm.history
        vm.resetForSignedOut()
        XCTAssertTrue(vm.history.isEmpty)
        let restarted = MediaStudioViewModel(service: HistoryGenerationService(), historyStore: .init(root: root))
        restarted.activate(userID: "alice")
        try await wait { !restarted.isLoadingHistory }
        XCTAssertEqual(restarted.history, saved)
        restarted.activate(userID: "bob")
        try await wait { !restarted.isLoadingHistory }
        XCTAssertTrue(restarted.history.isEmpty)
        restarted.activate(userID: "alice")
        try await wait { !restarted.isLoadingHistory }
        XCTAssertEqual(restarted.history, saved)
    }

    @MainActor
    func testResultArrivingAfterAccountSwitchCannotAppearInOtherAccount() async throws {
        let root = try directory()
        let service = DelayedHistoryGenerationService()
        let vm = MediaStudioViewModel(service: service, historyStore: .init(root: root))
        vm.activate(userID: "alice")
        vm.loadIfNeeded()
        try await wait { !vm.isLoadingHistory && !vm.isLoadingModels }
        vm.prompt = "alice only"
        vm.generate()
        for _ in 0..<100 {
            if await service.started { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        vm.activate(userID: "bob")
        await service.finish()
        try await wait { !vm.isLoadingHistory }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(vm.history.isEmpty)
        let bob = try await MediaStudioHistoryStore(root: root).load(owner: "bob")
        XCTAssertTrue(bob.images.isEmpty)
    }

    @MainActor
    func testMultipleGeneratedHistoryImagesCanBeAddedAsOrderedReferences() async throws {
        let root = try directory()
        var result = Self.image()
        result.images = [
            .init(id: "first", mimeType: "image/png", base64Data: Self.png.base64EncodedString()),
            .init(id: "second", mimeType: "image/png", base64Data: Self.png.base64EncodedString()),
        ]
        _ = try await MediaStudioHistoryStore(root: root).saveImage(result, prompt: "two references", owner: "alice")
        let vm = MediaStudioViewModel(service: HistoryGenerationService(), historyStore: .init(root: root))
        vm.activate(userID: "alice")
        try await wait { !vm.isLoadingHistory }
        let assets = try XCTUnwrap(vm.history.first?.images)
        vm.addGeneratedImagesAsReferences(assets)
        try await wait { !vm.isLoadingInputImages }
        XCTAssertNil(vm.errorMessage, vm.errorMessage ?? "")
        XCTAssertEqual(vm.inputImages.count, 2)
        XCTAssertEqual(vm.inputImages.map(\.name), ["generated-first.png", "generated-second.png"])
    }

    @MainActor
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for media studio")
    }

    static let png: Data = {
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 4,
            pixelsHigh: 4,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        return bitmap.representation(using: .png, properties: [:])!
    }()

    static func image() -> ImageGenerationResult {
        .init(id: "provider-image", modelConfigID: "image", modelName: "gpt-image-2", createdAt: "2026-09-09T00:00:00Z",
              images: [.init(id: "asset", mimeType: "image/png", base64Data: png.base64EncodedString(), revisedPrompt: "revised")])
    }

    static func video() -> VideoGenerationResult {
        .init(id: "provider-video", modelConfigID: "video", modelName: "MiniMax-H3", createdAt: "2026-09-09T00:00:00Z",
              mimeType: "video/mp4", videoData: Data("fixture video".utf8))
    }
}

private actor HistoryImageTransport: HTTPTransport {
    var requests: [HTTPRequest] = []
    var streamRequestCount = 0
    var dataRequestCount = 0

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        dataRequestCount += 1
        requests.append(request)
        return .init(statusCode: 200, headers: ["content-type": "image/png"], body: MediaStudioHistoryStoreTests.png)
    }

    func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
        streamRequestCount += 1
        requests.append(request)
        let payload = MediaStudioHistoryStoreTests.png
        let midpoint = payload.count / 2
        return .init(
            statusCode: 200,
            headers: [
                "content-type": "image/png",
                "content-length": String(payload.count),
            ],
            body: AsyncThrowingStream { continuation in
                continuation.yield(Data(payload.prefix(midpoint)))
                continuation.yield(Data(payload.suffix(from: midpoint)))
                continuation.finish()
            }
        )
    }
}

private struct HistoryGenerationService: MediaGenerationServicing {
    func fetchModels() async throws -> [MediaGenerationModel] {
        [.init(id: "image", name: "Image", provider: "gpt", modelName: "gpt-image-2", enabled: true, taskEnabled: false, hasAPIKey: true)]
    }
    func generateImage(_ request: ImageGenerationRequest) async throws -> ImageGenerationResult {
        MediaStudioHistoryStoreTests.image()
    }
    func generateVideo(_ request: VideoGenerationRequest, progress: @escaping @Sendable (VideoGenerationProgress) async -> Void) async throws -> VideoGenerationResult {
        MediaStudioHistoryStoreTests.video()
    }
}

private actor DelayedHistoryGenerationService: MediaGenerationServicing {
    var started = false
    private var continuation: CheckedContinuation<ImageGenerationResult, Never>?
    func fetchModels() async throws -> [MediaGenerationModel] { try await HistoryGenerationService().fetchModels() }
    func generateImage(_ request: ImageGenerationRequest) async throws -> ImageGenerationResult {
        started = true
        return await withCheckedContinuation { continuation = $0 }
    }
    func finish() { continuation?.resume(returning: MediaStudioHistoryStoreTests.image()); continuation = nil }
    func generateVideo(_ request: VideoGenerationRequest, progress: @escaping @Sendable (VideoGenerationProgress) async -> Void) async throws -> VideoGenerationResult {
        MediaStudioHistoryStoreTests.video()
    }
}
