import ChatOSCore
import CryptoKit
import Darwin
import Foundation

extension MediaStudioVideoJobStore {
    func acquireStagingLease(in folder: URL) throws -> Int32 {
        let lease = folder.appendingPathComponent(Self.stagingLeaseFilename)
        let descriptor = lease.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(
                path,
                O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC,
                mode_t(0o600)
            )
        }
        guard descriptor >= 0 else {
            throw MediaStudioVideoJobStoreError.invalidWriterLock
        }
        var shouldClose = true
        defer {
            if shouldClose { _ = Darwin.close(descriptor) }
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_nlink == 1,
              status.st_uid == geteuid(),
              fchmod(descriptor, mode_t(0o600)) == 0 else {
            throw MediaStudioVideoJobStoreError.invalidWriterLock
        }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else {
                throw MediaStudioVideoJobStoreError.invalidWriterLock
            }
        }
        shouldClose = false
        return descriptor
    }

    func releaseStagingLease(_ descriptor: Int32) {
        _ = flock(descriptor, LOCK_UN)
        _ = Darwin.close(descriptor)
    }

    func acquireExecutionLeaseIfNeeded(
        id: UUID,
        owner: String,
        mode: RecoveryMode
    ) throws -> ExecutionLease? {
        switch mode {
        case .create, .resume:
            try acquireExecutionLease(id: id, owner: owner)
        case .needsReview:
            nil
        }
    }

    func acquireExecutionLease(id: UUID, owner: String) throws -> ExecutionLease {
        try acquireExecutionLease(in: jobFolder(id: id, owner: owner))
    }

    func acquireExecutionLease(in folder: URL) throws -> ExecutionLease {
        let lease = folder.appendingPathComponent(Self.executionLeaseFilename)
        let descriptor = lease.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(
                path,
                O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC,
                mode_t(0o600)
            )
        }
        guard descriptor >= 0 else {
            throw MediaStudioVideoJobStoreError.invalidWriterLock
        }
        var shouldClose = true
        defer {
            if shouldClose { _ = Darwin.close(descriptor) }
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_nlink == 1,
              status.st_uid == geteuid(),
              fchmod(descriptor, mode_t(0o600)) == 0 else {
            throw MediaStudioVideoJobStoreError.invalidWriterLock
        }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            if errno == EWOULDBLOCK || errno == EAGAIN {
                throw MediaStudioVideoJobStoreError.jobBusy
            }
            throw MediaStudioVideoJobStoreError.invalidWriterLock
        }
        shouldClose = false
        return ExecutionLease(descriptor: descriptor)
    }

    /// Serializes a complete read/verify/transition/write operation across independent
    /// Store actors and processes. The persistent inode must never be unlinked to unlock;
    /// `flock` ownership is tied to this descriptor and the kernel releases it on crash.
    func acquireStoreLock() throws -> Int32 {
        try createPrivateDirectory(root)
        let lockURL = root.appendingPathComponent(".writer.lock", isDirectory: false)
        let descriptor = lockURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(
                path,
                O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC,
                mode_t(0o600)
            )
        }
        guard descriptor >= 0 else {
            throw MediaStudioVideoJobStoreError.invalidWriterLock
        }
        var shouldClose = true
        defer {
            if shouldClose { Darwin.close(descriptor) }
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_nlink == 1,
              status.st_uid == geteuid(),
              fchmod(descriptor, mode_t(0o600)) == 0 else {
            throw MediaStudioVideoJobStoreError.invalidWriterLock
        }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else {
                throw MediaStudioVideoJobStoreError.invalidWriterLock
            }
        }
        shouldClose = false
        return descriptor
    }

    func releaseStoreLock(_ descriptor: Int32) {
        _ = flock(descriptor, LOCK_UN)
        _ = Darwin.close(descriptor)
    }
}
