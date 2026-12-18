import ChatOSCore
import CryptoKit
import Darwin
import Foundation

extension MediaStudioVideoJobStore {
    func loadRecords(owner: String) throws -> [Record] {
        let directory = ownerDirectory(owner)
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let children = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        var records: [Record] = []
        for folder in children {
            let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true,
                  values.isSymbolicLink != true,
                  let folderID = UUID(uuidString: folder.lastPathComponent) else { continue }
            let manifest = folder.appendingPathComponent("job.json")
            // A process death before the first atomic manifest commit leaves only an
            // uncommitted artifact folder and therefore cannot have reached the provider.
            guard FileManager.default.fileExists(atPath: manifest.path) else { continue }
            let record = try decode(manifest)
            guard record.id == folderID, record.ownerUserID == owner else {
                throw MediaStudioVideoJobStoreError.invalidRecord
            }
            records.append(record)
        }
        return records
    }

    func load(id: UUID, owner: String) throws -> Record {
        let record = try decode(jobFolder(id: id, owner: owner).appendingPathComponent("job.json"))
        guard record.id == id, record.ownerUserID == owner else {
            throw MediaStudioVideoJobStoreError.invalidRecord
        }
        return record
    }

    func loadActive(id: UUID, owner: String) throws -> Record {
        let record = try load(id: id, owner: owner)
        guard resolvedActivation(record) == .active else {
            throw MediaStudioVideoJobStoreError.activationRequired
        }
        return record
    }

    func decode(_ url: URL) throws -> Record {
        let record = try JSONDecoder().decode(
            Record.self,
            from: AppBoundedFileReader.read(url, maximumBytes: Self.maximumManifestBytes)
        )
        let hasVersionedWorkload = record.formatVersion == 1
            ? record.workload == nil
            : record.workload != nil
        let hasVersionedActivation = record.formatVersion < 3
            ? record.activation == nil
            : record.activation != nil
        guard (1...Self.formatVersion).contains(record.formatVersion),
              hasVersionedWorkload,
              hasVersionedActivation,
              record.stateVersion > 0,
              record.retryCount >= 0,
              record.workload.map(\.isValid) ?? true,
              !record.idempotencyKey.isEmpty,
              Set(record.request.inputs.map(\.kind)).count == record.request.inputs.count,
              record.request.inputs.allSatisfy({ input in
                  input.filename == "\(input.kind.rawValue).artifact"
                      && input.byteCount > 0
                      && input.byteCount <= input.kind.maximumBytes
                      && input.sha256.count == 64
                      && !input.originalName.isEmpty
                      && !input.mimeType.isEmpty
              }) else {
            throw MediaStudioVideoJobStoreError.invalidRecord
        }
        return record
    }

    func save(_ record: Record) throws {
        let folder = jobFolder(id: record.id, owner: record.ownerUserID)
        try createPrivateDirectory(folder)
        try write(record, to: folder.appendingPathComponent("job.json"))
    }

    func write(_ record: Record, to manifest: URL) throws {
        let data = try JSONEncoder().encode(record)
        guard data.count <= Self.maximumManifestBytes else {
            throw MediaStudioVideoJobStoreError.invalidRecord
        }
        try data.write(to: manifest, options: [.atomic])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: manifest.path
        )
    }

    func removeInputs(for record: inout Record) throws {
        try? FileManager.default.removeItem(
            at: jobFolder(id: record.id, owner: record.ownerUserID)
                .appendingPathComponent("inputs", isDirectory: true)
        )
        record.request.inputs = []
    }

    func transition(_ record: inout Record, to status: Status) {
        record.status = status
        record.stateVersion += 1
        record.updatedAt = Date()
    }

    func verify(sessionEpoch: UUID?, record: Record) throws {
        if let sessionEpoch, sessionEpoch != record.sessionEpoch {
            throw MediaStudioVideoJobStoreError.staleSession
        }
    }

    static func requiresRecovery(_ record: Record) -> Bool {
        switch record.status {
        case .completed, .cancelled:
            false
        case .failed:
            record.providerJobID != nil && record.retryable && record.retryCount < 3
        default:
            true
        }
    }

    static func mayHaveCrossedSubmissionBoundary(_ status: Status) -> Bool {
        switch status {
        case .submitting, .submitted, .running, .downloading, .validating,
             .finalizing, .cancellationRequested:
            true
        case .prepared, .completed, .submissionUncertain, .cancelled, .failed:
            false
        }
    }

    func digest(_ url: URL, expectedBytes: Int) throws -> String {
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw MediaStudioVideoJobStoreError.invalidInput }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_size == Int64(expectedBytes) else {
            throw MediaStudioVideoJobStoreError.invalidInput
        }
        var hasher = SHA256()
        var remaining = expectedBytes
        while remaining > 0 {
            let chunk = try handle.read(upToCount: min(256 * 1_024, remaining)) ?? Data()
            guard !chunk.isEmpty else { throw MediaStudioVideoJobStoreError.invalidInput }
            hasher.update(data: chunk)
            remaining -= chunk.count
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func snapshot(_ record: Record) -> Snapshot {
        .init(
            id: record.id,
            ownerUserID: record.ownerUserID,
            workload: resolvedWorkload(record),
            isActive: resolvedActivation(record) == .active,
            sessionEpoch: record.sessionEpoch,
            idempotencyKey: record.idempotencyKey,
            providerJobID: record.providerJobID,
            status: record.status,
            retryCount: record.retryCount,
            stateVersion: record.stateVersion,
            failurePhase: record.failurePhase,
            failureMessage: record.failureMessage,
            retryable: record.retryable,
            updatedAt: record.updatedAt
        )
    }

    func resolvedWorkload(_ record: Record) -> Workload {
        record.workload ?? .genericStudio
    }

    func resolvedActivation(_ record: Record) -> Activation {
        record.activation ?? .active
    }

    func recoveryMode(_ record: Record) -> RecoveryMode {
        if record.status == .prepared { return .create }
        if let providerJobID = record.providerJobID,
           Self.requiresRecovery(record),
           record.status != .submissionUncertain,
           record.status != .cancelled {
            return .resume(providerJobID: providerJobID)
        }
        return .needsReview
    }
}
