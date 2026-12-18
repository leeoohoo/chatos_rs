import ChatOSCore
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import ChatOSApp

final class MediaStudioVideoJobStoreTests: XCTestCase {
    func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "MediaStudioVideoJobStoreTests-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func request(prompt: String = "durable") -> VideoGenerationRequest {
        .init(
            modelConfigID: "video-model",
            prompt: prompt,
            size: "768P",
            seconds: 4
        )
    }

    func files(named name: String, under root: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return [] }
        return enumerator.compactMap { $0 as? URL }.filter { $0.lastPathComponent == name }
    }

    func ownerDirectory(root: URL, owner: String) -> URL {
        let key = SHA256.hash(data: Data(owner.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return root.appendingPathComponent("Accounts/\(key)", isDirectory: true)
    }

    func jobDirectory(root: URL, owner: String, id: UUID) -> URL {
        ownerDirectory(root: root, owner: owner).appendingPathComponent(
            id.uuidString.lowercased(),
            isDirectory: true
        )
    }

    func makeCompletedJob(
        store: MediaStudioVideoJobStore,
        owner: String = "alice",
        prompt: String
    ) async throws -> UUID {
        let epoch = UUID()
        var execution: MediaStudioVideoJobStore.Execution? = try await store.prepare(
            request: request(prompt: prompt),
            owner: owner,
            sessionEpoch: epoch
        )
        let id = try XCTUnwrap(execution).snapshot.id
        execution = try await store.markSubmitting(
            try XCTUnwrap(execution),
            owner: owner,
            sessionEpoch: epoch
        )
        let providerID = "provider-\(id.uuidString.lowercased())"
        try await store.recordProgress(
            id: id,
            owner: owner,
            sessionEpoch: epoch,
            progress: .init(status: "completed", jobID: providerID)
        )
        try await store.markFinalizing(
            id: id,
            owner: owner,
            sessionEpoch: epoch,
            providerJobID: providerID
        )
        try await store.markCompleted(
            id: id,
            owner: owner,
            sessionEpoch: epoch,
            providerJobID: providerID
        )
        execution = nil
        return id
    }

    @discardableResult
    private func makeStagingDirectory(
        root: URL,
        owner: String = "alice",
        id: UUID = UUID(),
        modifiedAt: Date,
        hasLease: Bool = true
    ) throws -> URL {
        let folder = ownerDirectory(root: root, owner: owner).appendingPathComponent(
            ".staging-\(id.uuidString.lowercased())",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if hasLease {
            try Data().write(to: folder.appendingPathComponent(".staging.lease"))
        }
        try FileManager.default.setAttributes(
            [.modificationDate: modifiedAt],
            ofItemAtPath: folder.path
        )
        return folder
    }

    func testWriterLockIsPrivateRegularFile() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let store = MediaStudioVideoJobStore(root: root)

        _ = try await store.prepare(
            request: request(),
            owner: "alice",
            sessionEpoch: UUID()
        )

        let lockURL = root.appendingPathComponent(".writer.lock")
        let values = try lockURL.resourceValues(forKeys: [.isRegularFileKey])
        let attributes = try FileManager.default.attributesOfItem(atPath: lockURL.path)
        XCTAssertEqual(values.isRegularFile, true)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testStagingCleanupRemovesOnlyExpiredLeaseAwareDirectories() async throws {
        let directory = try directory()
        let root = directory.appendingPathComponent("jobs")
        let cutoff = Date(timeIntervalSinceNow: -60 * 60)
        let expired = try makeStagingDirectory(
            root: root,
            modifiedAt: cutoff.addingTimeInterval(-1)
        )
        let fresh = try makeStagingDirectory(
            root: root,
            modifiedAt: cutoff.addingTimeInterval(1)
        )
        let legacy = try makeStagingDirectory(
            root: root,
            modifiedAt: cutoff.addingTimeInterval(-1),
            hasLease: false
        )
        let ownerFolder = ownerDirectory(root: root, owner: "alice")
        let malformed = ownerFolder.appendingPathComponent(".staging-not-a-uuid", isDirectory: true)
        try FileManager.default.createDirectory(at: malformed, withIntermediateDirectories: true)
        let symlinkTarget = directory.appendingPathComponent("symlink-target", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkTarget, withIntermediateDirectories: true)
        let symlink = ownerFolder.appendingPathComponent(
            ".staging-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: symlinkTarget)

        let removed = try await MediaStudioVideoJobStore(root: root).removeExpiredStaging(
            owner: "alice",
            olderThan: cutoff
        )

        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: malformed.path))
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: symlink.path))
    }

    func testStagingCleanupHonorsLiveLeaseUntilItIsReleased() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let cutoff = Date(timeIntervalSinceNow: -60 * 60)
        let staging = try makeStagingDirectory(
            root: root,
            modifiedAt: cutoff.addingTimeInterval(-1)
        )
        let lease = staging.appendingPathComponent(".staging.lease")
        let descriptor = lease.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        }
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        guard descriptor >= 0 else { return }
        XCTAssertEqual(flock(descriptor, LOCK_EX), 0)

        let store = MediaStudioVideoJobStore(root: root)
        let removedWhileLocked = try await store.removeExpiredStaging(
            owner: "alice",
            olderThan: cutoff
        )
        XCTAssertEqual(removedWhileLocked, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.path))

        XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
        XCTAssertEqual(Darwin.close(descriptor), 0)
        let removedAfterRelease = try await store.removeExpiredStaging(
            owner: "alice",
            olderThan: cutoff
        )
        XCTAssertEqual(removedAfterRelease, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testPrepareMaintainsExpiredStagingWithoutPublishingLeaseFile() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let orphan = try makeStagingDirectory(
            root: root,
            modifiedAt: Date(timeIntervalSinceNow: -(25 * 60 * 60))
        )

        _ = try await MediaStudioVideoJobStore(root: root).prepare(
            request: request(),
            owner: "alice",
            sessionEpoch: UUID()
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertTrue(files(named: ".staging.lease", under: root).isEmpty)
    }

    func testStagingCleanupBoundsCandidatesPerPass() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let cutoff = Date(timeIntervalSinceNow: -60 * 60)
        for _ in 0..<3 {
            try makeStagingDirectory(
                root: root,
                modifiedAt: cutoff.addingTimeInterval(-1)
            )
        }
        let store = MediaStudioVideoJobStore(root: root)

        let firstPass = try await store.removeExpiredStaging(
            owner: "alice",
            olderThan: cutoff,
            limit: 2
        )
        XCTAssertEqual(firstPass, 2)
        let ownerFolder = ownerDirectory(root: root, owner: "alice")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: ownerFolder.path)
                .filter { $0.hasPrefix(".staging-") }.count,
            1
        )
        let secondPass = try await store.removeExpiredStaging(
            owner: "alice",
            olderThan: cutoff,
            limit: 2
        )
        XCTAssertEqual(secondPass, 1)
    }

    func testStoryWorkloadIsInvisibleToGenericStudioRecovery() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let store = MediaStudioVideoJobStore(root: root)
        let attemptID = UUID()
        let workload = MediaStudioVideoJobStore.Workload.storyVideo(
            projectID: UUID(),
            segmentID: "segment-1",
            attemptID: attemptID
        )
        let staged = try await store.stagePrepared(
            request: request(prompt: "story partition"),
            id: attemptID,
            owner: "alice",
            sessionEpoch: UUID(),
            workload: workload
        )
        XCTAssertEqual(staged.id, attemptID)
        XCTAssertEqual(staged.workload, workload)
        XCTAssertFalse(staged.isActive)

        let generic = try await store.recover(owner: "alice", sessionEpoch: UUID())
        XCTAssertNil(generic)
        let inactiveStory = try await store.recover(
            owner: "alice",
            sessionEpoch: UUID(),
            workload: workload
        )
        XCTAssertNil(inactiveStory)

        let activationEpoch = UUID()
        var activated: MediaStudioVideoJobStore.Execution? = try await store.activate(
            id: attemptID,
            owner: "alice",
            sessionEpoch: activationEpoch,
            workload: workload
        )
        XCTAssertTrue(try XCTUnwrap(activated).snapshot.isActive)
        XCTAssertEqual(try XCTUnwrap(activated).mode, .create)
        activated = nil

        let recovered = try await store.recover(
            owner: "alice",
            sessionEpoch: UUID(),
            workload: workload
        )
        XCTAssertEqual(recovered?.snapshot.id, attemptID)
        XCTAssertEqual(recovered?.snapshot.workload, workload)
        XCTAssertEqual(recovered?.mode, .create)
    }

    func testStableStoryStageIsIdempotentAndRejectsConflictingRequest() async throws {
        let directory = try directory()
        let root = directory.appendingPathComponent("jobs")
        let source = directory.appendingPathComponent("stable-input.png")
        let originalBytes = Data(repeating: 0x31, count: 4_096)
        try originalBytes.write(to: source)
        let store = MediaStudioVideoJobStore(root: root)
        let attemptID = UUID()
        let workload = MediaStudioVideoJobStore.Workload.storyVideo(
            projectID: UUID(),
            segmentID: "segment-1",
            attemptID: attemptID
        )
        let stableRequest = VideoGenerationRequest(
            modelConfigID: "video-model",
            prompt: "same intent",
            size: "768P",
            seconds: 4,
            inputImage: .init(
                name: "stable-input.png",
                mimeType: "image/png",
                fileURL: source
            )
        )

        let first = try await store.stagePrepared(
            request: stableRequest,
            id: attemptID,
            owner: "alice",
            sessionEpoch: UUID(),
            workload: workload
        )
        let repeated = try await MediaStudioVideoJobStore(root: root).stagePrepared(
            request: stableRequest,
            id: attemptID,
            owner: "alice",
            sessionEpoch: UUID(),
            workload: workload
        )
        XCTAssertEqual(repeated.id, first.id)
        XCTAssertEqual(repeated.idempotencyKey, first.idempotencyKey)
        XCTAssertFalse(repeated.isActive)

        try Data(repeating: 0x72, count: originalBytes.count).write(to: source)
        do {
            _ = try await store.stagePrepared(
                request: stableRequest,
                id: attemptID,
                owner: "alice",
                sessionEpoch: UUID(),
                workload: workload
            )
            XCTFail("A stable job ID must not be rebound to different request content")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                MediaStudioVideoJobStoreError.jobConflict.localizedDescription
            )
        }

        do {
            _ = try await store.markSubmitting(
                id: attemptID,
                owner: "alice",
                sessionEpoch: first.sessionEpoch
            )
            XCTFail("A staged job must not execute before ownership activation")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                MediaStudioVideoJobStoreError.activationRequired.localizedDescription
            )
        }
        XCTAssertEqual(files(named: "job.json", under: root).count, 1)

        let activationEpoch = UUID()
        let activated = try await store.activate(
            id: attemptID,
            owner: "alice",
            sessionEpoch: activationEpoch,
            workload: workload
        )
        XCTAssertEqual(
            try Data(contentsOf: XCTUnwrap(activated.request.inputImage?.fileURL)),
            originalBytes
        )
    }

    func testServiceResumesProviderJobAndCompletesDurableRecord() async throws {
        let root = try directory()
        let jobRoot = root.appendingPathComponent("jobs")
        let store = MediaStudioVideoJobStore(root: jobRoot)
        let prepared = try await store.prepare(
            request: .init(
                modelConfigID: "video-model",
                prompt: "finish after restart",
                size: "768P",
                seconds: 4
            ),
            owner: "alice",
            sessionEpoch: UUID()
        )
        _ = try await store.markSubmitting(
            id: prepared.snapshot.id,
            owner: "alice",
            sessionEpoch: prepared.snapshot.sessionEpoch
        )
        try await store.recordProgress(
            id: prepared.snapshot.id,
            owner: "alice",
            progress: .init(status: "queued", jobID: "provider-77")
        )
        let generator = DurableVideoTestService()
        let service = MediaStudioVideoJobService(
            generator: generator,
            history: DurableVideoTestHistory(root: root.appendingPathComponent("history")),
            store: MediaStudioVideoJobStore(root: jobRoot)
        )

        let result = try await service.recover(
            owner: "alice",
            sessionEpoch: UUID(),
            progress: { _ in }
        )
        guard case let .finished(.saved(item)) = result else {
            return XCTFail("Expected resumed video to finish")
        }
        XCTAssertEqual(item.prompt, "finish after restart")
        let calls = await generator.calls()
        XCTAssertEqual(calls.creates, 0)
        XCTAssertEqual(calls.resumes, 1)
        XCTAssertEqual(calls.lastProviderJobID, "provider-77")
        let snapshot = try await store.snapshot(id: prepared.snapshot.id, owner: "alice")
        XCTAssertEqual(snapshot.status, .completed)
        XCTAssertEqual(snapshot.providerJobID, "provider-77")
    }

    func testFinalizeRetryReusesCommittedHistoryRecordInsteadOfDuplicatingVideo() async throws {
        let root = try directory()
        let jobRoot = root.appendingPathComponent("jobs")
        let history = MediaStudioHistoryStore(root: root.appendingPathComponent("history"))
        let store = MediaStudioVideoJobStore(root: jobRoot)
        let prepared = try await store.prepare(
            request: .init(
                modelConfigID: "video-model",
                prompt: "commit exactly once",
                size: "768P",
                seconds: 4
            ),
            owner: "alice",
            sessionEpoch: UUID()
        )
        _ = try await store.markSubmitting(
            id: prepared.snapshot.id,
            owner: "alice",
            sessionEpoch: prepared.snapshot.sessionEpoch
        )
        try await store.recordProgress(
            id: prepared.snapshot.id,
            owner: "alice",
            progress: .init(status: "completed", jobID: "provider-finalize")
        )
        let providerResult = VideoGenerationResult(
            id: "provider-finalize",
            modelConfigID: "video-model",
            modelName: "MiniMax-H3",
            createdAt: "2026-10-22T00:00:00Z",
            mimeType: "video/mp4",
            videoData: Data("video".utf8)
        )
        _ = try await history.saveVideo(
            providerResult,
            prompt: "commit exactly once",
            owner: "alice",
            durableRecordID: prepared.snapshot.id.uuidString.lowercased()
        )

        let service = MediaStudioVideoJobService(
            generator: DurableVideoTestService(),
            history: history,
            store: MediaStudioVideoJobStore(root: jobRoot)
        )
        _ = try await service.recover(
            owner: "alice",
            sessionEpoch: UUID(),
            progress: { _ in }
        )

        let page = try await history.load(owner: "alice")
        XCTAssertEqual(page.videos.count, 1)
        XCTAssertEqual(page.videos.first?.id, prepared.snapshot.id.uuidString.lowercased())
        XCTAssertEqual(page.videos.first?.prompt, "commit exactly once")
    }

    @MainActor
    func testViewModelActivationRestoresProviderJobWithoutUserResubmission() async throws {
        let root = try directory()
        let jobRoot = root.appendingPathComponent("jobs")
        let store = MediaStudioVideoJobStore(root: jobRoot)
        let prepared = try await store.prepare(
            request: .init(
                modelConfigID: "video-model",
                prompt: "restore in studio",
                size: "768P",
                seconds: 4
            ),
            owner: "alice",
            sessionEpoch: UUID()
        )
        _ = try await store.markSubmitting(
            id: prepared.snapshot.id,
            owner: "alice",
            sessionEpoch: prepared.snapshot.sessionEpoch
        )
        try await store.recordProgress(
            id: prepared.snapshot.id,
            owner: "alice",
            progress: .init(status: "queued", jobID: "provider-vm")
        )
        let generator = DurableVideoTestService()
        let viewModel = MediaStudioViewModel(
            service: generator,
            historyStore: MediaStudioHistoryStore(root: root.appendingPathComponent("history")),
            videoJobStore: MediaStudioVideoJobStore(root: jobRoot)
        )

        viewModel.activate(userID: "alice")
        for _ in 0..<200 {
            if !viewModel.isRecoveringVideoJob && !viewModel.isGeneratingVideo,
               viewModel.videoHistory.first?.prompt == "restore in studio" {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(viewModel.videoHistory.first?.prompt, "restore in studio")
        XCTAssertEqual(viewModel.videoProgress?.status, "completed")
        let calls = await generator.calls()
        XCTAssertEqual(calls.creates, 0)
        XCTAssertEqual(calls.resumes, 1)
        XCTAssertEqual(calls.lastProviderJobID, "provider-vm")
    }
}

actor DurableVideoTestService: ResumableVideoGenerationServicing {
    private var createCount = 0
    private var resumeCount = 0
    var providerJobID: String?

    func fetchModels() async throws -> [MediaGenerationModel] { [] }

    func generateImage(_ request: ImageGenerationRequest) async throws -> ImageGenerationResult {
        throw URLError(.unsupportedURL)
    }

    func generateVideo(
        _ request: VideoGenerationRequest,
        progress: @escaping @Sendable (VideoGenerationProgress) async -> Void
    ) async throws -> VideoGenerationResult {
        createCount += 1
        return Self.result(id: "unexpected-create")
    }

    func resumeVideo(
        _ request: VideoGenerationRequest,
        jobID: String,
        progress: @escaping @Sendable (VideoGenerationProgress) async -> Void
    ) async throws -> VideoGenerationResult {
        resumeCount += 1
        providerJobID = jobID
        await progress(.init(status: "completed", percent: 100, jobID: jobID))
        await progress(.init(status: "downloading", jobID: jobID))
        return Self.result(id: jobID)
    }

    func calls() -> (creates: Int, resumes: Int, lastProviderJobID: String?) {
        (createCount, resumeCount, providerJobID)
    }

    nonisolated private static func result(id: String) -> VideoGenerationResult {
        .init(
            id: id,
            modelConfigID: "video-model",
            modelName: "MiniMax-H3",
            createdAt: "2026-10-22T00:00:00Z",
            mimeType: "video/mp4",
            videoData: Data("video".utf8)
        )
    }
}

actor DurableVideoTestHistory: MediaStudioDurableVideoHistoryPersisting {
    let root: URL

    init(root: URL) { self.root = root }

    func saveVideo(
        _ result: VideoGenerationResult,
        prompt: String,
        owner: String
    ) async throws -> MediaStudioVideoHistoryItem {
        try await saveVideo(
            result,
            prompt: prompt,
            owner: owner,
            durableRecordID: result.id
        )
    }

    func saveVideo(
        _ result: VideoGenerationResult,
        prompt: String,
        owner: String,
        durableRecordID: String
    ) async throws -> MediaStudioVideoHistoryItem {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("\(durableRecordID).mp4")
        try result.videoData.write(to: url)
        return .init(
            id: result.id,
            prompt: prompt,
            modelName: result.modelName,
            createdAt: Date(timeIntervalSince1970: 1),
            fileURL: url
        )
    }
}
