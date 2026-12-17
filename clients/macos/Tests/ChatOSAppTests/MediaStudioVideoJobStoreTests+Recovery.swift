import ChatOSCore
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import ChatOSApp

extension MediaStudioVideoJobStoreTests {
    func testIndependentStoresSerializeSubmittingTransition() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let initial = MediaStudioVideoJobStore(root: root)
        let prepared = try await initial.prepare(
            request: request(prompt: "submit once"),
            owner: "alice",
            sessionEpoch: UUID()
        )
        let first = MediaStudioVideoJobStore(root: root)
        let second = MediaStudioVideoJobStore(root: root)
        let firstEpoch = prepared.snapshot.sessionEpoch
        let secondEpoch = prepared.snapshot.sessionEpoch

        let firstAttempt = Task { () -> String in
            do {
                _ = try await first.markSubmitting(
                    id: prepared.snapshot.id,
                    owner: "alice",
                    sessionEpoch: firstEpoch
                )
                return "success"
            } catch {
                return error.localizedDescription
            }
        }
        let secondAttempt = Task { () -> String in
            do {
                _ = try await second.markSubmitting(
                    id: prepared.snapshot.id,
                    owner: "alice",
                    sessionEpoch: secondEpoch
                )
                return "success"
            } catch {
                return error.localizedDescription
            }
        }

        let outcomes = await [firstAttempt.value, secondAttempt.value]
        XCTAssertEqual(outcomes.filter { $0 == "success" }.count, 1)
        XCTAssertEqual(
            outcomes.filter {
                $0 == MediaStudioVideoJobStoreError.invalidTransition.localizedDescription
            }.count,
            1
        )
    }

    func testConcurrentRecoveryAllowsOneExecutionOwnerAndDoesNotStealItsEpoch() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let initial = MediaStudioVideoJobStore(root: root)
        let prepared = try await initial.prepare(
            request: request(prompt: "single recovery owner"),
            owner: "alice",
            sessionEpoch: UUID()
        )
        _ = try await initial.markSubmitting(
            id: prepared.snapshot.id,
            owner: "alice",
            sessionEpoch: prepared.snapshot.sessionEpoch
        )
        try await initial.recordProgress(
            id: prepared.snapshot.id,
            owner: "alice",
            progress: .init(status: "queued", jobID: "provider-concurrent")
        )
        let first = MediaStudioVideoJobStore(root: root)
        let second = MediaStudioVideoJobStore(root: root)
        let firstEpoch = UUID()
        let secondEpoch = UUID()

        let firstTask = Task {
            try await first.recover(owner: "alice", sessionEpoch: firstEpoch)
        }
        let secondTask = Task {
            try await second.recover(owner: "alice", sessionEpoch: secondEpoch)
        }
        var recoveries: [(epoch: UUID, execution: MediaStudioVideoJobStore.Execution)] = []
        var errors: [any Error] = []
        do {
            if let value = try await firstTask.value {
                recoveries.append((firstEpoch, value))
            }
        } catch {
            errors.append(error)
        }
        do {
            if let value = try await secondTask.value {
                recoveries.append((secondEpoch, value))
            }
        } catch {
            errors.append(error)
        }
        XCTAssertEqual(recoveries.count, 1)
        XCTAssertEqual(errors.count, 1)
        XCTAssertEqual(
            errors.first?.localizedDescription,
            MediaStudioVideoJobStoreError.jobBusy.localizedDescription
        )
        XCTAssertEqual(recoveries.first?.execution.mode, .resume(providerJobID: "provider-concurrent"))

        let snapshot = try await initial.snapshot(id: prepared.snapshot.id, owner: "alice")
        let winningEpoch = try XCTUnwrap(recoveries.first?.epoch)
        XCTAssertEqual(snapshot.sessionEpoch, winningEpoch)
        let staleEpoch = winningEpoch == firstEpoch ? secondEpoch : firstEpoch
        do {
            try await initial.recordProgress(
                id: prepared.snapshot.id,
                owner: "alice",
                sessionEpoch: staleEpoch,
                progress: .init(status: "running", jobID: "provider-concurrent")
            )
            XCTFail("The recovery epoch that lost ownership must be fenced")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                MediaStudioVideoJobStoreError.staleSession.localizedDescription
            )
        }
        withExtendedLifetime(recoveries) {}
    }

    func testExecutionLeaseSurvivesSubmittingTransitionAndReleasesWithExecution() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let epoch = UUID()
        let owner = MediaStudioVideoJobStore(root: root)
        var execution: MediaStudioVideoJobStore.Execution? = try await owner.prepare(
            request: request(prompt: "exclusive execution"),
            owner: "alice",
            sessionEpoch: epoch
        )
        let id = try XCTUnwrap(execution).snapshot.id
        let contender = MediaStudioVideoJobStore(root: root)

        execution = try await owner.markSubmitting(
            try XCTUnwrap(execution),
            owner: "alice",
            sessionEpoch: epoch
        )
        let executionLock = ownerDirectory(root: root, owner: "alice")
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent(".execution.lock")
        let lockValues = try executionLock.resourceValues(forKeys: [.isRegularFileKey])
        let lockAttributes = try FileManager.default.attributesOfItem(
            atPath: executionLock.path
        )
        XCTAssertEqual(lockValues.isRegularFile, true)
        XCTAssertEqual(
            (lockAttributes[.posixPermissions] as? NSNumber)?.intValue,
            0o600
        )
        do {
            _ = try await contender.recover(owner: "alice", sessionEpoch: UUID())
            XCTFail("markSubmitting must transfer, not drop, the execution lease")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                MediaStudioVideoJobStoreError.jobBusy.localizedDescription
            )
        }
        let snapshotWhileBusy = try await owner.snapshot(id: id, owner: "alice")
        XCTAssertEqual(snapshotWhileBusy.sessionEpoch, epoch)

        execution = nil
        let reviewed = try await contender.recover(owner: "alice", sessionEpoch: UUID())
        XCTAssertEqual(reviewed?.mode, .needsReview)
        XCTAssertEqual(reviewed?.snapshot.status, .submissionUncertain)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../fixtures/media-studio-recovery.json")
        let expected = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? [String: Any])
        XCTAssertEqual(reviewed?.snapshot.status.rawValue, expected["status"] as? String)
        XCTAssertEqual(reviewed?.snapshot.failureMessage, expected["errorMessage"] as? String)
        XCTAssertNil(reviewed?.snapshot.providerJobID)
    }

    func testSymlinkExecutionLeaseIsRejectedBeforeSubmitting() async throws {
        let directory = try directory()
        let root = directory.appendingPathComponent("jobs")
        let epoch = UUID()
        let store = MediaStudioVideoJobStore(root: root)
        let prepared = try await store.prepare(
            request: request(prompt: "reject execution symlink"),
            owner: "alice",
            sessionEpoch: epoch
        )
        let jobFolder = ownerDirectory(root: root, owner: "alice").appendingPathComponent(
            prepared.snapshot.id.uuidString.lowercased(),
            isDirectory: true
        )
        let target = directory.appendingPathComponent("foreign-lock")
        try Data().write(to: target)
        try FileManager.default.createSymbolicLink(
            at: jobFolder.appendingPathComponent(".execution.lock"),
            withDestinationURL: target
        )

        do {
            _ = try await store.markSubmitting(
                prepared,
                owner: "alice",
                sessionEpoch: epoch
            )
            XCTFail("A symlink must not become the execution lease inode")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                MediaStudioVideoJobStoreError.invalidWriterLock.localizedDescription
            )
        }
        let snapshot = try await store.snapshot(id: prepared.snapshot.id, owner: "alice")
        XCTAssertEqual(snapshot.status, .prepared)
    }

    func testPreparedRecoveryPersistsTakeoverEpochForSubmittingWriter() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let initial = MediaStudioVideoJobStore(root: root)
        var prepared: MediaStudioVideoJobStore.Execution? = try await initial.prepare(
            request: request(prompt: "prepared takeover"),
            owner: "alice",
            sessionEpoch: UUID()
        )
        let id = try XCTUnwrap(prepared).snapshot.id
        prepared = nil
        let takeoverEpoch = UUID()
        let restarted = MediaStudioVideoJobStore(root: root)
        let recoveredValue = try await restarted.recover(
            owner: "alice",
            sessionEpoch: takeoverEpoch
        )
        let recovered = try XCTUnwrap(recoveredValue)

        let submitting = try await restarted.markSubmitting(
            recovered,
            owner: "alice",
            sessionEpoch: takeoverEpoch
        )

        XCTAssertEqual(submitting.snapshot.id, id)
        XCTAssertEqual(submitting.snapshot.sessionEpoch, takeoverEpoch)
        XCTAssertEqual(submitting.snapshot.status, .submitting)
    }

    func testClosingWriterLockAllowsWaitingStoreToContinue() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let initial = MediaStudioVideoJobStore(root: root)
        let prepared = try await initial.prepare(
            request: request(prompt: "release lock"),
            owner: "alice",
            sessionEpoch: UUID()
        )
        let lockURL = root.appendingPathComponent(".writer.lock")
        let descriptor = lockURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        }
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        guard descriptor >= 0 else { return }
        var descriptorIsOpen = true
        defer {
            if descriptorIsOpen {
                _ = flock(descriptor, LOCK_UN)
                _ = Darwin.close(descriptor)
            }
        }
        XCTAssertEqual(flock(descriptor, LOCK_EX), 0)
        let attempted = expectation(description: "second store attempts locked operation")
        let waiting = MediaStudioVideoJobStore(root: root)
        let operation = Task {
            attempted.fulfill()
            return try await waiting.snapshot(id: prepared.snapshot.id, owner: "alice")
        }
        await fulfillment(of: [attempted], timeout: 1)
        try await Task.sleep(for: .milliseconds(25))

        XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
        XCTAssertEqual(Darwin.close(descriptor), 0)
        descriptorIsOpen = false
        let snapshot = try await operation.value
        XCTAssertEqual(snapshot.id, prepared.snapshot.id)
    }

    func testPrepareStagesInputBeforeWriterLockBecomesAvailable() async throws {
        let directory = try directory()
        let root = directory.appendingPathComponent("jobs")
        let initial = MediaStudioVideoJobStore(root: root)
        _ = try await initial.prepare(
            request: request(prompt: "seed lock"),
            owner: "alice",
            sessionEpoch: UUID()
        )
        let source = directory.appendingPathComponent("large-input.mov")
        let bytes = Data(repeating: 0x5A, count: 2 * 1_024 * 1_024)
        try bytes.write(to: source)
        let lockURL = root.appendingPathComponent(".writer.lock")
        let descriptor = lockURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        }
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        guard descriptor >= 0 else { return }
        var descriptorIsOpen = true
        defer {
            if descriptorIsOpen {
                _ = flock(descriptor, LOCK_UN)
                _ = Darwin.close(descriptor)
            }
        }
        XCTAssertEqual(flock(descriptor, LOCK_EX), 0)
        let attempted = expectation(description: "prepare starts while writer lock is held")
        let store = MediaStudioVideoJobStore(root: root)
        let operation = Task {
            attempted.fulfill()
            return try await store.prepare(
                request: .init(
                    modelConfigID: "video-model",
                    prompt: "stage outside lock",
                    size: "768P",
                    seconds: 4,
                    referenceVideo: .init(
                        name: "large-input.mov",
                        mimeType: "video/quicktime",
                        fileURL: source
                    )
                ),
                owner: "alice",
                sessionEpoch: UUID()
            )
        }
        await fulfillment(of: [attempted], timeout: 1)

        for _ in 0..<200 {
            if !files(named: "referenceVideo.artifact", under: root).isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(files(named: "referenceVideo.artifact", under: root).count, 1)
        XCTAssertEqual(files(named: "job.json", under: root).count, 1)

        XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
        XCTAssertEqual(Darwin.close(descriptor), 0)
        descriptorIsOpen = false
        let prepared = try await operation.value
        let durableInput = try XCTUnwrap(prepared.request.referenceVideo?.fileURL)
        XCTAssertEqual(try Data(contentsOf: durableInput), bytes)
        XCTAssertEqual(files(named: "job.json", under: root).count, 2)
    }

    func testPreparedIntentCopiesInputAndKeepsStableSubmissionIdentityAcrossRestart() async throws {
        let root = try directory()
        let source = root.appendingPathComponent("selected.png")
        let bytes = Data(repeating: 0x5A, count: 4_096)
        try bytes.write(to: source)
        let first = MediaStudioVideoJobStore(root: root.appendingPathComponent("jobs"))
        let prepared = try await first.prepare(
            request: .init(
                modelConfigID: "video-model",
                prompt: "durable prompt",
                size: "768P",
                seconds: 4,
                inputImage: .init(name: "selected.png", mimeType: "image/png", fileURL: source)
            ),
            owner: "alice",
            sessionEpoch: UUID()
        )

        XCTAssertEqual(prepared.mode, .create)
        XCTAssertEqual(prepared.request.clientRequestID, prepared.snapshot.idempotencyKey)
        let durableInput = try XCTUnwrap(prepared.request.inputImage?.fileURL)
        XCTAssertNotEqual(durableInput.standardizedFileURL, source.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: durableInput), bytes)

        let restarted = MediaStudioVideoJobStore(root: root.appendingPathComponent("jobs"))
        let recoveredValue = try await restarted.recover(
            owner: "alice",
            sessionEpoch: UUID()
        )
        let recovered = try XCTUnwrap(recoveredValue)
        XCTAssertEqual(recovered.mode, .create)
        XCTAssertEqual(recovered.snapshot.id, prepared.snapshot.id)
        XCTAssertEqual(recovered.request.clientRequestID, prepared.snapshot.idempotencyKey)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(recovered.request.inputImage?.fileURL)), bytes)
    }

    func testSubmittingWithoutProviderIdentityBecomesUncertainAndCannotBeRecreated() async throws {
        let root = try directory().appendingPathComponent("jobs")
        let first = MediaStudioVideoJobStore(root: root)
        let prepared = try await first.prepare(
            request: .init(
                modelConfigID: "video-model",
                prompt: "possibly accepted",
                size: "768P",
                seconds: 4
            ),
            owner: "alice",
            sessionEpoch: UUID()
        )
        _ = try await first.markSubmitting(
            id: prepared.snapshot.id,
            owner: "alice",
            sessionEpoch: prepared.snapshot.sessionEpoch
        )

        let restarted = MediaStudioVideoJobStore(root: root)
        let recoveredValue = try await restarted.recover(
            owner: "alice",
            sessionEpoch: UUID()
        )
        let recovered = try XCTUnwrap(recoveredValue)
        XCTAssertEqual(recovered.mode, .needsReview)
        XCTAssertEqual(recovered.snapshot.status, .submissionUncertain)
        XCTAssertNil(recovered.snapshot.providerJobID)
        XCTAssertFalse(recovered.snapshot.retryable)

        let recoveredAgainValue = try await restarted.recover(
            owner: "alice",
            sessionEpoch: UUID()
        )
        let recoveredAgain = try XCTUnwrap(recoveredAgainValue)
        XCTAssertEqual(recoveredAgain.mode, .needsReview)
        XCTAssertEqual(recoveredAgain.snapshot.id, prepared.snapshot.id)
    }

    func testChangedDurableInputIsRejectedBeforeAnyRecoveredSubmission() async throws {
        let root = try directory()
        let source = root.appendingPathComponent("selected.png")
        try Data(repeating: 0x11, count: 1_024).write(to: source)
        let jobRoot = root.appendingPathComponent("jobs")
        let store = MediaStudioVideoJobStore(root: jobRoot)
        let prepared = try await store.prepare(
            request: .init(
                modelConfigID: "video-model",
                prompt: "immutable input",
                size: "768P",
                seconds: 4,
                inputImage: .init(name: "selected.png", mimeType: "image/png", fileURL: source)
            ),
            owner: "alice",
            sessionEpoch: UUID()
        )
        let durableURL = try XCTUnwrap(prepared.request.inputImage?.fileURL)
        try Data(repeating: 0x22, count: 1_024).write(to: durableURL)

        do {
            _ = try await MediaStudioVideoJobStore(root: jobRoot).recover(
                owner: "alice",
                sessionEpoch: UUID()
            )
            XCTFail("Changed durable input must not be submitted")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                MediaStudioVideoJobStoreError.invalidInput.localizedDescription
            )
        }
    }
}
