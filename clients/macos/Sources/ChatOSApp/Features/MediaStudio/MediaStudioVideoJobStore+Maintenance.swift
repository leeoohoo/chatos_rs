import ChatOSCore
import CryptoKit
import Darwin
import Foundation

extension MediaStudioVideoJobStore {
    /// Removes only staging directories created by lease-aware versions of the store. The
    /// nonblocking lease check protects a slow copy in another App process; older lease-less
    /// directories are preserved because age alone cannot prove that their writer is dead.
    func removeExpiredStaging(
        owner ownerInput: String,
        olderThan cutoff: Date,
        limit: Int = MediaStudioVideoJobStore.maximumStagingCleanupCandidates
    ) throws -> Int {
        let owner = ownerInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty else { throw MediaStudioVideoJobStoreError.invalidOwner }
        guard limit > 0 else { return 0 }
        let directory = ownerDirectory(owner)
        guard FileManager.default.fileExists(atPath: directory.path) else { return 0 }
        let writer = try acquireStoreLock()
        defer { releaseStoreLock(writer) }
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [
                .isDirectoryKey,
                .isSymbolicLinkKey,
                .contentModificationDateKey,
            ],
            options: [.skipsSubdirectoryDescendants]
        ) else { throw CocoaError(.fileReadUnknown) }
        var inspected = 0
        var removed = 0
        for case let candidate as URL in enumerator {
            let prefix = ".staging-"
            guard candidate.lastPathComponent.hasPrefix(prefix),
                  UUID(uuidString: String(candidate.lastPathComponent.dropFirst(prefix.count))) != nil
            else { continue }
            inspected += 1
            if inspected > limit { break }
            let values = try candidate.resourceValues(forKeys: [
                .isDirectoryKey,
                .isSymbolicLinkKey,
                .contentModificationDateKey,
            ])
            guard values.isDirectory == true,
                  values.isSymbolicLink != true,
                  let modifiedAt = values.contentModificationDate,
                  modifiedAt < cutoff else { continue }
            let lease = candidate.appendingPathComponent(Self.stagingLeaseFilename)
            let descriptor = lease.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return Darwin.open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            }
            guard descriptor >= 0 else { continue }
            var status = stat()
            guard fstat(descriptor, &status) == 0,
                  (status.st_mode & S_IFMT) == S_IFREG,
                  status.st_nlink == 1,
                  status.st_uid == geteuid() else {
                _ = Darwin.close(descriptor)
                continue
            }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                _ = Darwin.close(descriptor)
                continue
            }
            do {
                try FileManager.default.removeItem(at: candidate)
            } catch {
                releaseStagingLease(descriptor)
                throw error
            }
            releaseStagingLease(descriptor)
            removed += 1
        }
        return removed
    }

    /// Enforces an owner-scoped budget only for completed/cancelled records that have no
    /// business reference. Reference checks are exact and supplied by the composition layer;
    /// failures preserve the candidate. Deletion first renames to a hidden tombstone so a
    /// process death during filesystem removal is replayable on the next pass.
    func enforceTerminalBudget(
        owner ownerInput: String,
        policy: TerminalMaintenancePolicy = .init(),
        isReferenced: @escaping @Sendable (Snapshot) async throws -> Bool
    ) async throws -> TerminalMaintenanceReport {
        let owner = ownerInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty else { throw MediaStudioVideoJobStoreError.invalidOwner }
        guard policy.maximumRecords >= 0,
              policy.maximumBytes >= 0,
              policy.minimumAge >= 0,
              policy.maximumRemovals >= 0 else {
            throw MediaStudioVideoJobStoreError.invalidMaintenancePolicy
        }
        let resumedTombstones = try resumeTerminalTombstones(
            owner: owner,
            limit: policy.maximumRemovals
        )
        let writer = try acquireStoreLock()
        let scan: (candidates: [TerminalCandidate], unreadable: Int)
        do {
            scan = try terminalCandidates(owner: owner)
            releaseStoreLock(writer)
        } catch {
            releaseStoreLock(writer)
            throw error
        }
        var remainingRecords = scan.candidates.count
        var remainingBytes = scan.candidates.reduce(Int64(0)) { $0 + $1.byteCount }
        var removedRecords = 0
        var removedBytes: Int64 = 0
        var referencedRecords = 0
        var referenceFailures = 0
        let removalLimit = max(policy.maximumRemovals - resumedTombstones, 0)
        let cutoff = Date().addingTimeInterval(-policy.minimumAge)
        let candidates = scan.candidates.sorted {
            if $0.record.updatedAt != $1.record.updatedAt {
                return $0.record.updatedAt < $1.record.updatedAt
            }
            return $0.record.id.uuidString < $1.record.id.uuidString
        }
        for candidate in candidates {
            try Task.checkCancellation()
            guard removedRecords < removalLimit,
                  remainingRecords > policy.maximumRecords
                    || remainingBytes > policy.maximumBytes else { break }
            guard candidate.record.updatedAt <= cutoff else { continue }
            do {
                if try await isReferenced(snapshot(candidate.record)) {
                    referencedRecords += 1
                    continue
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                referenceFailures += 1
                continue
            }
            do {
                if try removeTerminalCandidate(candidate, owner: owner) {
                    removedRecords += 1
                    removedBytes += candidate.byteCount
                    remainingRecords -= 1
                    remainingBytes -= candidate.byteCount
                }
            } catch MediaStudioVideoJobStoreError.jobBusy {
                continue
            }
        }
        return .init(
            remainingRecords: remainingRecords,
            remainingBytes: remainingBytes,
            removedRecords: removedRecords,
            removedBytes: removedBytes,
            referencedRecords: referencedRecords,
            unreadableRecords: scan.unreadable,
            referenceFailures: referenceFailures,
            resumedTombstones: resumedTombstones
        )
    }

    private func terminalCandidates(
        owner: String
    ) throws -> (candidates: [TerminalCandidate], unreadable: Int) {
        let directory = ownerDirectory(owner)
        guard FileManager.default.fileExists(atPath: directory.path) else { return ([], 0) }
        let children = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        var candidates: [TerminalCandidate] = []
        var unreadable = 0
        for folder in children {
            try Task.checkCancellation()
            do {
                let values = try folder.resourceValues(forKeys: [
                    .isDirectoryKey,
                    .isSymbolicLinkKey,
                ])
                guard values.isDirectory == true,
                      values.isSymbolicLink != true,
                      let folderID = UUID(uuidString: folder.lastPathComponent) else { continue }
                let record = try decode(folder.appendingPathComponent("job.json"))
                guard record.id == folderID,
                      record.ownerUserID == owner,
                      record.status.isTerminal else { continue }
                candidates.append(.init(
                    record: record,
                    byteCount: try safeTerminalJobByteCount(record, folder: folder)
                ))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                unreadable += 1
            }
        }
        return (candidates, unreadable)
    }

    private func safeTerminalJobByteCount(_ record: Record, folder: URL) throws -> Int64 {
        guard record.status.isTerminal, record.request.inputs.isEmpty else {
            throw MediaStudioVideoJobStoreError.invalidRecord
        }
        let folderStatus = try secureStatus(folder, expectedType: S_IFDIR, requiresSingleLink: false)
        guard folderStatus.st_uid == geteuid() else {
            throw MediaStudioVideoJobStoreError.invalidRecord
        }
        var children = try FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        )
        if let legacyInputs = children.first(where: { $0.lastPathComponent == "inputs" }) {
            let status = try secureStatus(
                legacyInputs,
                expectedType: S_IFDIR,
                requiresSingleLink: false
            )
            guard status.st_uid == geteuid(),
                  try FileManager.default.contentsOfDirectory(atPath: legacyInputs.path).isEmpty else {
                throw MediaStudioVideoJobStoreError.invalidRecord
            }
            children.removeAll { $0 == legacyInputs }
        }
        let allowed = Set(["job.json", Self.executionLeaseFilename])
        guard Set(children.map(\.lastPathComponent)).isSubset(of: allowed),
              children.contains(where: { $0.lastPathComponent == "job.json" }) else {
            throw MediaStudioVideoJobStoreError.invalidRecord
        }
        return try children.reduce(Int64(0)) { total, child in
            let status = try secureStatus(child, expectedType: S_IFREG, requiresSingleLink: true)
            guard status.st_uid == geteuid() else {
                throw MediaStudioVideoJobStoreError.invalidRecord
            }
            return total + Int64(status.st_size)
        }
    }

    private func secureStatus(
        _ url: URL,
        expectedType: mode_t,
        requiresSingleLink: Bool
    ) throws -> stat {
        var status = stat()
        let result = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.lstat($0, &status) } ?? -1
        }
        guard result == 0,
              (status.st_mode & S_IFMT) == expectedType,
              !requiresSingleLink || status.st_nlink == 1 else {
            throw MediaStudioVideoJobStoreError.invalidRecord
        }
        return status
    }

    private func removeTerminalCandidate(_ candidate: TerminalCandidate, owner: String) throws -> Bool {
        let writer = try acquireStoreLock()
        defer { releaseStoreLock(writer) }
        let current = try load(id: candidate.record.id, owner: owner)
        guard current.status.isTerminal,
              current.stateVersion == candidate.record.stateVersion,
              current.updatedAt == candidate.record.updatedAt else { return false }
        let folder = jobFolder(id: current.id, owner: owner)
        _ = try safeTerminalJobByteCount(current, folder: folder)
        let lease = try acquireExecutionLease(in: folder)
        let tombstone = ownerDirectory(owner).appendingPathComponent(
            ".terminal-trash-\(current.id.uuidString.lowercased())",
            isDirectory: true
        )
        guard !FileManager.default.fileExists(atPath: tombstone.path) else { return false }
        try FileManager.default.moveItem(at: folder, to: tombstone)
        try? FileManager.default.removeItem(at: tombstone)
        withExtendedLifetime(lease) {}
        return true
    }

    private func resumeTerminalTombstones(owner: String, limit: Int) throws -> Int {
        guard limit > 0 else { return 0 }
        let directory = ownerDirectory(owner)
        guard FileManager.default.fileExists(atPath: directory.path) else { return 0 }
        let writer = try acquireStoreLock()
        defer { releaseStoreLock(writer) }
        let children = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        )
        let prefix = ".terminal-trash-"
        var removed = 0
        for folder in children where removed < limit && folder.lastPathComponent.hasPrefix(prefix) {
            guard let id = UUID(uuidString: String(folder.lastPathComponent.dropFirst(prefix.count)))
            else { continue }
            do {
                let record = try decode(folder.appendingPathComponent("job.json"))
                guard record.id == id,
                      record.ownerUserID == owner,
                      record.status.isTerminal else { continue }
                _ = try safeTerminalJobByteCount(record, folder: folder)
                let lease = try acquireExecutionLease(in: folder)
                try FileManager.default.removeItem(at: folder)
                withExtendedLifetime(lease) {}
                removed += 1
            } catch MediaStudioVideoJobStoreError.jobBusy {
                continue
            } catch {
                continue
            }
        }
        return removed
    }
}
