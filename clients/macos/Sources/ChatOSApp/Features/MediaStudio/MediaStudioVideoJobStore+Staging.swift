import ChatOSCore
import CryptoKit
import Darwin
import Foundation

extension MediaStudioVideoJobStore {
    func maintainStaging(owner: String) {
        guard !maintainedStagingOwners.contains(owner) else { return }
        let cutoff = Date().addingTimeInterval(-Self.stagingRetention)
        guard (try? removeExpiredStaging(owner: owner, olderThan: cutoff)) != nil else { return }
        maintainedStagingOwners.insert(owner)
    }

    func validateStagedIdentity(id: UUID, owner: String, workload: Workload) throws {
        guard !owner.isEmpty else { throw MediaStudioVideoJobStoreError.invalidOwner }
        guard workload.isValid, workload != .genericStudio else {
            throw MediaStudioVideoJobStoreError.invalidWorkload
        }
        guard workload.attemptID == id else {
            throw MediaStudioVideoJobStoreError.invalidWorkload
        }
    }

    func makeStagedRecord(
        request: VideoGenerationRequest,
        id: UUID,
        owner: String,
        sessionEpoch: UUID,
        workload: Workload,
        activation: Activation,
        providerJobID: String?,
        status: Status,
        persistsInputs: Bool
    ) throws -> StagedRecord {
        let ownerFolder = ownerDirectory(owner)
        try createPrivateDirectory(ownerFolder)
        let folder = ownerFolder.appendingPathComponent(
            ".staging-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        try createPrivateDirectory(folder)
        let leaseDescriptor: Int32
        do {
            leaseDescriptor = try acquireStagingLease(in: folder)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        do {
            let storedRequest: StoredRequest
            if persistsInputs {
                let inputFolder = folder.appendingPathComponent("inputs", isDirectory: true)
                try createPrivateDirectory(inputFolder)
                storedRequest = try persist(request: request, in: inputFolder)
            } else {
                storedRequest = requestMetadata(request)
            }
            let now = Date()
            let record = Record(
                formatVersion: Self.formatVersion,
                id: id,
                ownerUserID: owner,
                workload: workload,
                activation: activation,
                sessionEpoch: sessionEpoch,
                idempotencyKey: "chatos-media-video-\(id.uuidString.lowercased())",
                providerJobID: providerJobID,
                status: status,
                retryCount: 0,
                stateVersion: 1,
                failurePhase: nil,
                failureMessage: nil,
                retryable: true,
                createdAt: now,
                updatedAt: now,
                request: storedRequest
            )
            try write(record, to: folder.appendingPathComponent(".job.json.staged"))
            return .init(
                record: record,
                folder: folder,
                leaseDescriptor: leaseDescriptor
            )
        } catch {
            releaseStagingLease(leaseDescriptor)
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Publishes a fully copied and hashed hidden staging directory with one same-volume
    /// rename. The writer lock covers collision resolution and the final visibility change,
    /// not the large input copy.
    func publish(_ expected: Record, from stagingFolder: URL) throws -> Record {
        let lockDescriptor = try acquireStoreLock()
        defer { releaseStoreLock(lockDescriptor) }
        return try publishUnlocked(expected, from: stagingFolder)
    }

    private func publishUnlocked(_ expected: Record, from stagingFolder: URL) throws -> Record {
        let finalFolder = jobFolder(id: expected.id, owner: expected.ownerUserID)
        let finalManifest = finalFolder.appendingPathComponent("job.json")
        if FileManager.default.fileExists(atPath: finalManifest.path) {
            let existing = try decode(finalManifest)
            guard isIdempotentMatch(existing, expected: expected) else {
                throw MediaStudioVideoJobStoreError.jobConflict
            }
            return existing
        }
        guard !FileManager.default.fileExists(atPath: finalFolder.path) else {
            throw MediaStudioVideoJobStoreError.invalidRecord
        }
        try FileManager.default.removeItem(
            at: stagingFolder.appendingPathComponent(Self.stagingLeaseFilename)
        )
        let stagedManifest = stagingFolder.appendingPathComponent(".job.json.staged")
        try FileManager.default.moveItem(
            at: stagedManifest,
            to: stagingFolder.appendingPathComponent("job.json")
        )
        try FileManager.default.moveItem(at: stagingFolder, to: finalFolder)
        return expected
    }

    func discard(_ staged: StagedRecord) {
        try? FileManager.default.removeItem(at: staged.folder)
        releaseStagingLease(staged.leaseDescriptor)
    }

    private func isIdempotentMatch(_ existing: Record, expected: Record) -> Bool {
        guard existing.id == expected.id,
              existing.ownerUserID == expected.ownerUserID,
              resolvedWorkload(existing) == resolvedWorkload(expected),
              existing.idempotencyKey == expected.idempotencyKey,
              existing.providerJobID == expected.providerJobID else { return false }
        if expected.providerJobID != nil { return existing.request == expected.request }
        return existing.status == expected.status && existing.request == expected.request
    }

    private func requestMetadata(_ request: VideoGenerationRequest) -> StoredRequest {
        .init(
            modelConfigID: request.modelConfigID,
            prompt: request.prompt,
            size: request.size,
            seconds: request.seconds,
            referencePurpose: referencePurpose(request.referencePurpose),
            ratio: request.ratio,
            inputs: []
        )
    }

    private func persist(request: VideoGenerationRequest, in folder: URL) throws -> StoredRequest {
        var inputs: [InputArtifact] = []
        if let value = request.inputImage {
            inputs.append(try persist(
                kind: .firstFrame, name: value.name, mimeType: value.mimeType,
                fileURL: value.fileURL, base64Data: value.base64Data, in: folder
            ))
        }
        if let value = request.lastFrameImage {
            inputs.append(try persist(
                kind: .lastFrame, name: value.name, mimeType: value.mimeType,
                fileURL: value.fileURL, base64Data: value.base64Data, in: folder
            ))
        }
        if let value = request.referenceVideo {
            inputs.append(try persist(
                kind: .referenceVideo, name: value.name, mimeType: value.mimeType,
                fileURL: value.fileURL, base64Data: value.base64Data, in: folder
            ))
        }
        if let value = request.referenceAudio {
            inputs.append(try persist(
                kind: .referenceAudio, name: value.name, mimeType: value.mimeType,
                fileURL: value.fileURL, base64Data: value.base64Data, in: folder
            ))
        }
        return StoredRequest(
            modelConfigID: request.modelConfigID,
            prompt: request.prompt,
            size: request.size,
            seconds: request.seconds,
            referencePurpose: referencePurpose(request.referencePurpose),
            ratio: request.ratio,
            inputs: inputs
        )
    }

    private func persist(
        kind: InputKind,
        name: String,
        mimeType: String,
        fileURL: URL?,
        base64Data: String,
        in folder: URL
    ) throws -> InputArtifact {
        let filename = "\(kind.rawValue).artifact"
        let destination = folder.appendingPathComponent(filename)
        let byteCount: Int
        if let fileURL {
            guard base64Data.isEmpty else { throw MediaStudioVideoJobStoreError.invalidInput }
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true,
                  let fileSize = values.fileSize,
                  fileSize > 0,
                  fileSize <= kind.maximumBytes else {
                throw MediaStudioVideoJobStoreError.invalidInput
            }
            try AppBoundedFileReader.copy(
                fileURL,
                to: destination,
                expectedBytes: fileSize,
                maximumBytes: kind.maximumBytes
            )
            byteCount = fileSize
        } else {
            guard let data = Data(base64Encoded: base64Data),
                  !data.isEmpty,
                  data.count <= kind.maximumBytes else {
                throw MediaStudioVideoJobStoreError.invalidInput
            }
            try data.write(to: destination, options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: destination.path
            )
            byteCount = data.count
        }
        return .init(
            kind: kind,
            filename: filename,
            originalName: name,
            mimeType: mimeType,
            byteCount: byteCount,
            sha256: try digest(destination, expectedBytes: byteCount)
        )
    }

    func execution(
        _ record: Record,
        mode: RecoveryMode,
        validatesInputs: Bool = true,
        lease: ExecutionLease? = nil
    ) throws -> Execution {
        let folder = jobFolder(id: record.id, owner: record.ownerUserID)
            .appendingPathComponent("inputs", isDirectory: true)
        var request = VideoGenerationRequest(
            clientRequestID: record.idempotencyKey,
            modelConfigID: record.request.modelConfigID,
            prompt: record.request.prompt,
            size: record.request.size,
            seconds: record.request.seconds,
            referencePurpose: try referencePurpose(record.request.referencePurpose),
            ratio: record.request.ratio
        )
        for input in mode == .create ? record.request.inputs : [] {
            let url = folder.appendingPathComponent(input.filename)
            if validatesInputs {
                guard try digest(url, expectedBytes: input.byteCount) == input.sha256 else {
                    throw MediaStudioVideoJobStoreError.invalidInput
                }
            }
            switch input.kind {
            case .firstFrame:
                request.inputImage = .init(
                    name: input.originalName, mimeType: input.mimeType, fileURL: url
                )
            case .lastFrame:
                request.lastFrameImage = .init(
                    name: input.originalName, mimeType: input.mimeType, fileURL: url
                )
            case .referenceVideo:
                request.referenceVideo = .init(
                    name: input.originalName, mimeType: input.mimeType, fileURL: url
                )
            case .referenceAudio:
                request.referenceAudio = .init(
                    name: input.originalName, mimeType: input.mimeType, fileURL: url
                )
            }
        }
        return .init(snapshot: snapshot(record), request: request, mode: mode, lease: lease)
    }
}
