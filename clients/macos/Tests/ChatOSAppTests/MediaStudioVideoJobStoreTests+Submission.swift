import ChatOSCore
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import ChatOSApp

extension MediaStudioVideoJobStoreTests {
    func testImportedProviderJobCanOnlyResumeAfterActivation() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let source = try directory().appendingPathComponent("legacy.mov")
        try Data(repeating: 0x4A, count: 1_024).write(to: source)
        let store = MediaStudioVideoJobStore(root: root)
        let attemptID = UUID()
        let workload = MediaStudioVideoJobStore.Workload.storyVideo(
            projectID: UUID(),
            segmentID: "segment-legacy",
            attemptID: attemptID
        )
        let legacyRequest = VideoGenerationRequest(
            modelConfigID: "video-model",
            prompt: "legacy provider task",
            size: "768P",
            seconds: 4,
            referenceVideo: .init(
                name: "legacy.mov",
                mimeType: "video/quicktime",
                fileURL: source
            )
        )

        let staged = try await store.stageImportedProviderJob(
            request: legacyRequest,
            id: attemptID,
            providerJobID: "provider-existing",
            owner: "alice",
            sessionEpoch: UUID(),
            workload: workload
        )
        XCTAssertFalse(staged.isActive)
        XCTAssertEqual(staged.providerJobID, "provider-existing")
        XCTAssertTrue(files(named: "referenceVideo.artifact", under: root).isEmpty)
        let inactive = try await store.recover(
            owner: "alice",
            sessionEpoch: UUID(),
            workload: workload
        )
        XCTAssertNil(inactive)

        let activationEpoch = UUID()
        var activated: MediaStudioVideoJobStore.Execution? = try await store.activate(
            id: attemptID,
            owner: "alice",
            sessionEpoch: activationEpoch,
            workload: workload
        )
        XCTAssertEqual(
            try XCTUnwrap(activated).mode,
            .resume(providerJobID: "provider-existing")
        )
        XCTAssertNil(try XCTUnwrap(activated).request.referenceVideo)
        let activatedStateVersion = try XCTUnwrap(activated).snapshot.stateVersion
        activated = nil

        let repeatedActivation = try await store.activate(
            id: attemptID,
            owner: "alice",
            sessionEpoch: activationEpoch,
            workload: workload
        )
        XCTAssertEqual(repeatedActivation.mode, .resume(providerJobID: "provider-existing"))
        XCTAssertEqual(repeatedActivation.snapshot.stateVersion, activatedStateVersion)
    }

    func testVerifiedRetryReleaseTerminalizesStagedJobAndIsIdempotent() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let store = MediaStudioVideoJobStore(root: root)
        let attemptID = UUID()
        let workload = MediaStudioVideoJobStore.Workload.storyVideo(
            projectID: UUID(),
            segmentID: "segment-release",
            attemptID: attemptID
        )
        _ = try await store.stagePrepared(
            request: request(prompt: "release staged task"),
            id: attemptID,
            owner: "alice",
            sessionEpoch: UUID(),
            workload: workload
        )
        let epoch = UUID()
        _ = try await store.activate(
            id: attemptID,
            owner: "alice",
            sessionEpoch: epoch,
            workload: workload
        )

        let released = try await store.releaseAfterVerifiedRetry(
            id: attemptID,
            owner: "alice",
            sessionEpoch: epoch,
            workload: workload
        )
        XCTAssertEqual(released.status, .cancelled)
        XCTAssertEqual(released.failurePhase, "verified_retry_release")
        XCTAssertFalse(released.retryable)
        XCTAssertTrue(files(named: "firstFrame.artifact", under: root).isEmpty)

        let repeated = try await store.releaseAfterVerifiedRetry(
            id: attemptID,
            owner: "alice",
            sessionEpoch: epoch,
            workload: workload
        )
        XCTAssertEqual(repeated, released)
        do {
            try await store.markCompleted(
                id: attemptID,
                owner: "alice",
                sessionEpoch: epoch,
                providerJobID: "late-provider-result"
            )
            XCTFail("A late provider result must not reopen an explicitly released job")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                MediaStudioVideoJobStoreError.invalidTransition.localizedDescription
            )
        }
        let recovered = try await store.recover(
            owner: "alice",
            sessionEpoch: UUID(),
            workload: workload
        )
        XCTAssertNil(recovered)
    }

    func testVerifiedRetryReleaseRetainsProviderIdentityAndRejectsForeignWorkload() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let store = MediaStudioVideoJobStore(root: root)
        let attemptID = UUID()
        let projectID = UUID()
        let workload = MediaStudioVideoJobStore.Workload.storyVideo(
            projectID: projectID,
            segmentID: "segment-provider",
            attemptID: attemptID
        )
        _ = try await store.stageImportedProviderJob(
            request: request(prompt: "retain provider identity"),
            id: attemptID,
            providerJobID: "provider-audit",
            owner: "alice",
            sessionEpoch: UUID(),
            workload: workload
        )
        let epoch = UUID()
        _ = try await store.activate(
            id: attemptID,
            owner: "alice",
            sessionEpoch: epoch,
            workload: workload
        )

        do {
            _ = try await store.releaseAfterVerifiedRetry(
                id: attemptID,
                owner: "alice",
                sessionEpoch: epoch,
                workload: .storyVideo(
                    projectID: projectID,
                    segmentID: "foreign-segment",
                    attemptID: attemptID
                )
            )
            XCTFail("A foreign Story association must not release this record")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                MediaStudioVideoJobStoreError.jobConflict.localizedDescription
            )
        }

        let released = try await store.releaseAfterVerifiedRetry(
            id: attemptID,
            owner: "alice",
            sessionEpoch: epoch,
            workload: workload
        )
        XCTAssertEqual(released.status, .cancelled)
        XCTAssertEqual(released.providerJobID, "provider-audit")
    }

    func testSubmissionUncertainRequiresExplicitVerifiedRelease() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let store = MediaStudioVideoJobStore(root: root)
        let attemptID = UUID()
        let workload = MediaStudioVideoJobStore.Workload.storyVideo(
            projectID: UUID(),
            segmentID: "segment-uncertain",
            attemptID: attemptID
        )
        _ = try await store.stagePrepared(
            request: request(prompt: "uncertain submission"),
            id: attemptID,
            owner: "alice",
            sessionEpoch: UUID(),
            workload: workload
        )
        let submittingEpoch = UUID()
        _ = try await store.activate(
            id: attemptID,
            owner: "alice",
            sessionEpoch: submittingEpoch,
            workload: workload
        )
        _ = try await store.markSubmitting(
            id: attemptID,
            owner: "alice",
            sessionEpoch: submittingEpoch
        )
        let reviewEpoch = UUID()
        let review = try await store.recover(
            owner: "alice",
            sessionEpoch: reviewEpoch,
            workload: workload
        )
        XCTAssertEqual(review?.snapshot.status, .submissionUncertain)
        XCTAssertEqual(review?.mode, .needsReview)

        let released = try await store.releaseAfterVerifiedRetry(
            id: attemptID,
            owner: "alice",
            sessionEpoch: reviewEpoch,
            workload: workload
        )
        XCTAssertEqual(released.status, .cancelled)
        XCTAssertEqual(released.failurePhase, "verified_retry_release")
    }

    func testLegacyBatchSubmissionWithoutProviderIDImportsAsReviewOnly() async throws {
        let directory = try directory()
        let root = directory.appendingPathComponent("jobs")
        let source = directory.appendingPathComponent("legacy-reference.mov")
        try Data(repeating: 0x42, count: 2_048).write(to: source)
        let store = MediaStudioVideoJobStore(root: root)
        let intentID = UUID()
        let workload = MediaStudioVideoJobStore.Workload.storyBatchVideo(
            projectID: UUID(),
            batchID: UUID(),
            segmentID: "segment-batch",
            attemptID: intentID
        )
        let legacyRequest = VideoGenerationRequest(
            modelConfigID: "video-model",
            prompt: "ambiguous legacy batch submission",
            size: "768P",
            seconds: 4,
            referenceVideo: .init(
                name: "legacy-reference.mov",
                mimeType: "video/quicktime",
                fileURL: source
            )
        )

        let staged = try await store.stageSubmissionUncertain(
            request: legacyRequest,
            id: intentID,
            owner: "alice",
            sessionEpoch: UUID(),
            workload: workload
        )
        let repeated = try await MediaStudioVideoJobStore(root: root).stageSubmissionUncertain(
            request: legacyRequest,
            id: intentID,
            owner: "alice",
            sessionEpoch: UUID(),
            workload: workload
        )
        XCTAssertEqual(repeated.id, staged.id)
        XCTAssertEqual(repeated.status, .submissionUncertain)
        XCTAssertFalse(repeated.isActive)
        XCTAssertTrue(files(named: "referenceVideo.artifact", under: root).isEmpty)
        let inactive = try await store.recover(
            owner: "alice",
            sessionEpoch: UUID(),
            workload: workload
        )
        XCTAssertNil(inactive)

        let activated = try await store.activate(
            id: intentID,
            owner: "alice",
            sessionEpoch: UUID(),
            workload: workload
        )
        XCTAssertEqual(activated.mode, .needsReview)
        XCTAssertNil(activated.snapshot.providerJobID)
    }

    func testProviderIdentityCannotChangeAfterFirstDurableObservation() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let store = MediaStudioVideoJobStore(root: root)
        let session = UUID()
        let prepared = try await store.prepare(
            request: request(prompt: "provider identity"),
            owner: "alice",
            sessionEpoch: session
        )
        _ = try await store.markSubmitting(
            id: prepared.snapshot.id,
            owner: "alice",
            sessionEpoch: session
        )
        try await store.recordProgress(
            id: prepared.snapshot.id,
            owner: "alice",
            sessionEpoch: session,
            progress: .init(status: "queued", jobID: "provider-a")
        )

        do {
            try await store.recordProgress(
                id: prepared.snapshot.id,
                owner: "alice",
                sessionEpoch: session,
                progress: .init(status: "running", jobID: "provider-b")
            )
            XCTFail("A provider task must not be rebound after its identity is durable")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                MediaStudioVideoJobStoreError.jobConflict.localizedDescription
            )
        }
        do {
            try await store.markFinalizing(
                id: prepared.snapshot.id,
                owner: "alice",
                sessionEpoch: session,
                providerJobID: "provider-b"
            )
            XCTFail("Finalization must retain the first provider identity")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                MediaStudioVideoJobStoreError.jobConflict.localizedDescription
            )
        }
        let snapshot = try await store.snapshot(id: prepared.snapshot.id, owner: "alice")
        XCTAssertEqual(snapshot.providerJobID, "provider-a")
    }

    func testManifestWithoutWorkloadRemainsGenericStudioCompatible() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let store = MediaStudioVideoJobStore(root: root)
        let prepared = try await store.prepare(
            request: request(prompt: "legacy generic"),
            owner: "alice",
            sessionEpoch: UUID()
        )
        let manifest = try XCTUnwrap(files(named: "job.json", under: root).first)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any]
        )
        XCTAssertEqual(object["formatVersion"] as? Int, 3)
        object.removeValue(forKey: "workload")
        object.removeValue(forKey: "activation")
        object["formatVersion"] = 1
        try JSONSerialization.data(withJSONObject: object).write(to: manifest, options: .atomic)

        let recovered = try await MediaStudioVideoJobStore(root: root).recover(
            owner: "alice",
            sessionEpoch: UUID()
        )
        XCTAssertEqual(recovered?.snapshot.id, prepared.snapshot.id)
        XCTAssertEqual(recovered?.snapshot.workload, .genericStudio)
        XCTAssertEqual(recovered?.mode, .create)
    }

    func testVersionTwoManifestWithoutActivationRemainsActive() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let store = MediaStudioVideoJobStore(root: root)
        let prepared = try await store.prepare(
            request: request(prompt: "version two generic"),
            owner: "alice",
            sessionEpoch: UUID()
        )
        let manifest = try XCTUnwrap(files(named: "job.json", under: root).first)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any]
        )
        XCTAssertEqual(object["formatVersion"] as? Int, 3)
        object.removeValue(forKey: "activation")
        object["formatVersion"] = 2
        try JSONSerialization.data(withJSONObject: object).write(to: manifest, options: .atomic)

        let recovered = try await MediaStudioVideoJobStore(root: root).recover(
            owner: "alice",
            sessionEpoch: UUID()
        )
        XCTAssertEqual(recovered?.snapshot.id, prepared.snapshot.id)
        XCTAssertEqual(recovered?.snapshot.workload, .genericStudio)
        XCTAssertEqual(recovered?.snapshot.isActive, true)
        XCTAssertEqual(recovered?.mode, .create)
    }

    func testSymlinkWriterLockIsRejected() async throws {
        let root = try directory().appendingPathComponent("jobs")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let target = root.appendingPathComponent("target")
        try Data().write(to: target)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent(".writer.lock"),
            withDestinationURL: target
        )

        do {
            _ = try await MediaStudioVideoJobStore(root: root).recover(
                owner: "alice",
                sessionEpoch: UUID()
            )
            XCTFail("A symlink must never be accepted as the shared writer lock")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                MediaStudioVideoJobStoreError.invalidWriterLock.localizedDescription
            )
        }
    }
}
