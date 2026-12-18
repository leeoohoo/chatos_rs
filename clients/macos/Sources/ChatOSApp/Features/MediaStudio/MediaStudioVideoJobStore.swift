import ChatOSCore
import CryptoKit
import Darwin
import Foundation

/// Durable, account-scoped source of truth for Media Studio video jobs. Workload partitions
/// reserve stable Story/Batch associations, while those callers remain on their legacy stores
/// until the architecture plan's atomic migration is implemented.
actor MediaStudioVideoJobStore {
    static let formatVersion = 3
    static let maximumManifestBytes = 1 * 1_024 * 1_024
    static let stagingLeaseFilename = ".staging.lease"
    static let executionLeaseFilename = ".execution.lock"
    static let stagingRetention: TimeInterval = 24 * 60 * 60
    static let maximumStagingCleanupCandidates = 64
    let root: URL
    var maintainedStagingOwners: Set<String> = []

    init(root: URL? = nil) {
        self.root = (root ?? FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0].appendingPathComponent("ChatOSSwift/MediaJobs", isDirectory: true))
            .resolvingSymlinksInPath()
    }

    func prepare(
        request: VideoGenerationRequest,
        owner ownerInput: String,
        sessionEpoch: UUID,
        workload: Workload = .genericStudio
    ) throws -> Execution {
        let owner = ownerInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty else { throw MediaStudioVideoJobStoreError.invalidOwner }
        guard workload.isValid else { throw MediaStudioVideoJobStoreError.invalidWorkload }
        guard workload == .genericStudio else {
            throw MediaStudioVideoJobStoreError.activationRequired
        }
        let staged = try makeStagedRecord(
            request: request,
            id: UUID(),
            owner: owner,
            sessionEpoch: sessionEpoch,
            workload: workload,
            activation: .active,
            providerJobID: nil,
            status: .prepared,
            persistsInputs: true
        )
        defer { discard(staged) }
        maintainStaging(owner: owner)
        let record = try publish(staged.record, from: staged.folder)
        return try execution(record, mode: .create, validatesInputs: false)
    }

    /// Stages a new Story job under its stable attempt ID. A staged record is durable but
    /// invisible to recovery until the Story manifest has atomically switched to this ID and
    /// `activate` completes. Repeating the same stage is idempotent; conflicting content is not.
    func stagePrepared(
        request: VideoGenerationRequest,
        id: UUID,
        owner ownerInput: String,
        sessionEpoch: UUID,
        workload: Workload
    ) throws -> Snapshot {
        let owner = ownerInput.trimmingCharacters(in: .whitespacesAndNewlines)
        try validateStagedIdentity(id: id, owner: owner, workload: workload)
        let staged = try makeStagedRecord(
            request: request,
            id: id,
            owner: owner,
            sessionEpoch: sessionEpoch,
            workload: workload,
            activation: .staged,
            providerJobID: nil,
            status: .prepared,
            persistsInputs: true
        )
        defer { discard(staged) }
        maintainStaging(owner: owner)
        return snapshot(try publish(staged.record, from: staged.folder))
    }

    /// Stages an existing provider task for a one-way legacy import. Imported tasks never
    /// contain create inputs and therefore can only resume the supplied provider identity.
    func stageImportedProviderJob(
        request: VideoGenerationRequest,
        id: UUID,
        providerJobID providerJobIDInput: String,
        owner ownerInput: String,
        sessionEpoch: UUID,
        workload: Workload
    ) throws -> Snapshot {
        let owner = ownerInput.trimmingCharacters(in: .whitespacesAndNewlines)
        try validateStagedIdentity(id: id, owner: owner, workload: workload)
        let providerJobID = providerJobIDInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !providerJobID.isEmpty else { throw MediaStudioVideoJobStoreError.invalidProviderJob }
        let staged = try makeStagedRecord(
            request: request,
            id: id,
            owner: owner,
            sessionEpoch: sessionEpoch,
            workload: workload,
            activation: .staged,
            providerJobID: providerJobID,
            status: .submitted,
            persistsInputs: false
        )
        defer { discard(staged) }
        maintainStaging(owner: owner)
        return snapshot(try publish(staged.record, from: staged.folder))
    }

    /// Imports a legacy intent that may already have crossed the provider submission boundary
    /// without returning an identity. It contains no create inputs and can only enter manual
    /// review after activation; recovery must never turn it into a new provider request.
    func stageSubmissionUncertain(
        request: VideoGenerationRequest,
        id: UUID,
        owner ownerInput: String,
        sessionEpoch: UUID,
        workload: Workload
    ) throws -> Snapshot {
        let owner = ownerInput.trimmingCharacters(in: .whitespacesAndNewlines)
        try validateStagedIdentity(id: id, owner: owner, workload: workload)
        let staged = try makeStagedRecord(
            request: request,
            id: id,
            owner: owner,
            sessionEpoch: sessionEpoch,
            workload: workload,
            activation: .staged,
            providerJobID: nil,
            status: .submissionUncertain,
            persistsInputs: false
        )
        defer { discard(staged) }
        maintainStaging(owner: owner)
        return snapshot(try publish(staged.record, from: staged.folder))
    }

    /// Completes the second half of the ownership handoff after the Story manifest points at
    /// this local job ID. Activation is idempotent and is the only operation that makes a
    /// staged Story job visible to recovery or state transitions.
    func activate(
        id: UUID,
        owner ownerInput: String,
        sessionEpoch: UUID,
        workload: Workload
    ) throws -> Execution {
        let owner = ownerInput.trimmingCharacters(in: .whitespacesAndNewlines)
        try validateStagedIdentity(id: id, owner: owner, workload: workload)
        let lockDescriptor = try acquireStoreLock()
        defer { releaseStoreLock(lockDescriptor) }
        var record = try load(id: id, owner: owner)
        guard resolvedWorkload(record) == workload else {
            throw MediaStudioVideoJobStoreError.jobConflict
        }
        let mode = recoveryMode(record)
        let executionLease = try acquireExecutionLeaseIfNeeded(
            id: record.id,
            owner: owner,
            mode: mode
        )
        if resolvedActivation(record) == .staged {
            record.sessionEpoch = sessionEpoch
            record.activation = .active
            transition(&record, to: record.status)
            try save(record)
        } else if record.sessionEpoch != sessionEpoch {
            record.sessionEpoch = sessionEpoch
            record.stateVersion += 1
            record.updatedAt = Date()
            try save(record)
        }
        return try execution(record, mode: mode, lease: executionLease)
    }

    func markSubmitting(id: UUID, owner: String, sessionEpoch: UUID) throws -> Execution {
        try markSubmitting(
            id: id,
            owner: owner,
            sessionEpoch: sessionEpoch,
            executionLease: nil
        )
    }

    func markSubmitting(
        _ execution: Execution,
        owner: String,
        sessionEpoch: UUID
    ) throws -> Execution {
        guard execution.snapshot.ownerUserID == owner,
              execution.snapshot.sessionEpoch == sessionEpoch,
              execution.mode == .create else {
            throw MediaStudioVideoJobStoreError.invalidTransition
        }
        return try markSubmitting(
            id: execution.snapshot.id,
            owner: owner,
            sessionEpoch: sessionEpoch,
            executionLease: execution.lease
        )
    }

    private func markSubmitting(
        id: UUID,
        owner: String,
        sessionEpoch: UUID,
        executionLease: ExecutionLease?
    ) throws -> Execution {
        let lockDescriptor = try acquireStoreLock()
        defer { releaseStoreLock(lockDescriptor) }
        var record = try loadActive(id: id, owner: owner)
        try verify(sessionEpoch: sessionEpoch, record: record)
        guard record.status == .prepared else {
            throw MediaStudioVideoJobStoreError.invalidTransition
        }
        let lease = try executionLease
            ?? acquireExecutionLease(id: record.id, owner: record.ownerUserID)
        record.sessionEpoch = sessionEpoch
        transition(&record, to: .submitting)
        try save(record)
        return try execution(record, mode: .create, lease: lease)
    }

    func recordProgress(
        id: UUID,
        owner: String,
        sessionEpoch: UUID? = nil,
        progress: VideoGenerationProgress
    ) throws {
        let lockDescriptor = try acquireStoreLock()
        defer { releaseStoreLock(lockDescriptor) }
        var record = try loadActive(id: id, owner: owner)
        try verify(sessionEpoch: sessionEpoch, record: record)
        guard !record.status.isTerminal else { return }
        let hadProviderJobID = record.providerJobID != nil
        if let providerJobID = progress.jobID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !providerJobID.isEmpty {
            guard record.providerJobID == nil || record.providerJobID == providerJobID else {
                throw MediaStudioVideoJobStoreError.jobConflict
            }
            record.providerJobID = providerJobID
        }
        let nextStatus: Status
        switch progress.status.lowercased() {
        case "completed": nextStatus = .validating
        case "downloading": nextStatus = .downloading
        case "failed": nextStatus = .failed
        case "queued", "not_start", "submitted": nextStatus = .submitted
        default: nextStatus = record.providerJobID == nil ? .submitting : .running
        }
        transition(&record, to: nextStatus)
        // The provider identity is the critical crash-recovery fact. Commit it before
        // reclaiming upload artifacts so a later cleanup/write failure cannot lose both.
        if !hadProviderJobID && record.providerJobID != nil {
            try save(record)
        }
        if record.providerJobID != nil {
            try removeInputs(for: &record)
        }
        try save(record)
    }

    func markFinalizing(
        id: UUID,
        owner: String,
        sessionEpoch: UUID? = nil,
        providerJobID: String
    ) throws {
        let providerJobID = providerJobID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !providerJobID.isEmpty else {
            throw MediaStudioVideoJobStoreError.invalidProviderJob
        }
        let lockDescriptor = try acquireStoreLock()
        defer { releaseStoreLock(lockDescriptor) }
        var record = try loadActive(id: id, owner: owner)
        try verify(sessionEpoch: sessionEpoch, record: record)
        guard record.providerJobID == nil || record.providerJobID == providerJobID else {
            throw MediaStudioVideoJobStoreError.jobConflict
        }
        if record.status == .completed { return }
        guard record.status != .cancelled else {
            throw MediaStudioVideoJobStoreError.invalidTransition
        }
        record.providerJobID = providerJobID
        transition(&record, to: .finalizing)
        try removeInputs(for: &record)
        try save(record)
    }

    func markCompleted(
        id: UUID,
        owner: String,
        sessionEpoch: UUID? = nil,
        providerJobID: String
    ) throws {
        let providerJobID = providerJobID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !providerJobID.isEmpty else {
            throw MediaStudioVideoJobStoreError.invalidProviderJob
        }
        let lockDescriptor = try acquireStoreLock()
        defer { releaseStoreLock(lockDescriptor) }
        var record = try loadActive(id: id, owner: owner)
        try verify(sessionEpoch: sessionEpoch, record: record)
        guard record.providerJobID == nil || record.providerJobID == providerJobID else {
            throw MediaStudioVideoJobStoreError.jobConflict
        }
        if record.status == .completed { return }
        guard record.status != .cancelled else {
            throw MediaStudioVideoJobStoreError.invalidTransition
        }
        record.providerJobID = providerJobID
        record.failurePhase = nil
        record.failureMessage = nil
        record.retryable = false
        transition(&record, to: .completed)
        try removeInputs(for: &record)
        try save(record)
    }

    func markFailure(
        id: UUID,
        owner: String,
        sessionEpoch: UUID? = nil,
        phase: String,
        message: String,
        requestMayHaveBeenSubmitted: Bool,
        retryable: Bool
    ) throws {
        let lockDescriptor = try acquireStoreLock()
        defer { releaseStoreLock(lockDescriptor) }
        var record = try loadActive(id: id, owner: owner)
        try verify(sessionEpoch: sessionEpoch, record: record)
        guard !record.status.isTerminal else { return }
        record.failurePhase = phase
        record.failureMessage = message
        let uncertain = requestMayHaveBeenSubmitted && record.providerJobID == nil
            && record.status != .prepared
        record.retryable = uncertain ? false : retryable
        transition(&record, to: uncertain ? .submissionUncertain : .failed)
        if !uncertain && record.providerJobID == nil {
            try removeInputs(for: &record)
        }
        try save(record)
    }

    func markCancellation(id: UUID, owner: String, sessionEpoch: UUID? = nil) throws {
        let lockDescriptor = try acquireStoreLock()
        defer { releaseStoreLock(lockDescriptor) }
        var record = try loadActive(id: id, owner: owner)
        try verify(sessionEpoch: sessionEpoch, record: record)
        guard !record.status.isTerminal else { return }
        if record.providerJobID != nil {
            transition(&record, to: .cancellationRequested)
            try removeInputs(for: &record)
        } else if record.status == .prepared {
            transition(&record, to: .cancelled)
            try removeInputs(for: &record)
        } else {
            record.failurePhase = "submitting"
            record.failureMessage = "提交已中断，服务商是否已接单尚未确认。"
            record.retryable = false
            transition(&record, to: .submissionUncertain)
        }
        try save(record)
    }

    /// Records the user's explicit decision to abandon a reviewed task before callers remove
    /// their business association. The manifest and provider identity remain as audit evidence.
    /// Repeating this after a crash is read-only and safe.
    func releaseAfterVerifiedRetry(
        id: UUID,
        owner ownerInput: String,
        sessionEpoch: UUID,
        workload: Workload
    ) throws -> Snapshot {
        let owner = ownerInput.trimmingCharacters(in: .whitespacesAndNewlines)
        try validateStagedIdentity(id: id, owner: owner, workload: workload)
        let lockDescriptor = try acquireStoreLock()
        defer { releaseStoreLock(lockDescriptor) }
        var record = try loadActive(id: id, owner: owner)
        try verify(sessionEpoch: sessionEpoch, record: record)
        guard resolvedWorkload(record) == workload else {
            throw MediaStudioVideoJobStoreError.jobConflict
        }
        if record.status == .cancelled,
           record.failurePhase == "verified_retry_release" {
            return snapshot(record)
        }
        record.failurePhase = "verified_retry_release"
        record.failureMessage = "用户已核对原任务，并明确释放该关联以允许重新生成。"
        record.retryable = false
        transition(&record, to: .cancelled)
        try removeInputs(for: &record)
        try save(record)
        return snapshot(record)
    }

    /// Returns the newest generic Studio job that still requires action. A persisted
    /// `submitting` record without provider identity is reconciled to an explicit uncertain
    /// state and is never converted back to a create request.
    func recover(owner: String, sessionEpoch: UUID) throws -> Execution? {
        try recover(owner: owner, sessionEpoch: sessionEpoch, workload: .genericStudio)
    }

    /// Workload-specific recovery is the only entry point future Story/Batch adapters may use.
    /// It cannot consume or advance another product surface's durable task.
    func recover(
        owner: String,
        sessionEpoch: UUID,
        workload: Workload
    ) throws -> Execution? {
        let normalizedOwner = owner.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedOwner.isEmpty else { throw MediaStudioVideoJobStoreError.invalidOwner }
        guard workload.isValid else { throw MediaStudioVideoJobStoreError.invalidWorkload }
        maintainStaging(owner: normalizedOwner)
        let lockDescriptor = try acquireStoreLock()
        defer { releaseStoreLock(lockDescriptor) }
        let records = try loadRecords(owner: normalizedOwner)
            .filter { resolvedWorkload($0) == workload }
            .filter { resolvedActivation($0) == .active }
            .filter(Self.requiresRecovery)
            .sorted { $0.updatedAt > $1.updatedAt }
        guard var record = records.first else { return nil }
        let executionLease = record.status == .submissionUncertain
            ? nil
            : try acquireExecutionLease(id: record.id, owner: normalizedOwner)

        if record.providerJobID == nil && Self.mayHaveCrossedSubmissionBoundary(record.status) {
            record.sessionEpoch = sessionEpoch
            record.failurePhase = "submitting"
            record.failureMessage = "上次提交结果尚未确认。为避免重复计费，客户端不会自动重发。"
            record.retryable = false
            transition(&record, to: .submissionUncertain)
            try save(record)
            return try execution(record, mode: .needsReview)
        }

        if record.status == .prepared {
            if record.sessionEpoch != sessionEpoch {
                record.sessionEpoch = sessionEpoch
                record.stateVersion += 1
                record.updatedAt = Date()
                try save(record)
            }
            return try execution(record, mode: .create, lease: executionLease)
        }
        if let providerJobID = record.providerJobID,
           record.status != .submissionUncertain,
           record.status != .cancelled {
            record.sessionEpoch = sessionEpoch
            record.retryCount += 1
            record.stateVersion += 1
            record.updatedAt = Date()
            try save(record)
            return try execution(
                record,
                mode: .resume(providerJobID: providerJobID),
                lease: executionLease
            )
        }
        return try execution(record, mode: .needsReview)
    }

    func snapshot(id: UUID, owner: String) throws -> Snapshot {
        let lockDescriptor = try acquireStoreLock()
        defer { releaseStoreLock(lockDescriptor) }
        return snapshot(try load(id: id, owner: owner))
    }

    /// Distinguishes an unpublished legacy Batch intent from a staged durable record left by
    /// a crash before the Batch handoff. Corrupt records still fail closed instead of being
    /// treated as absent and imported as a different lifecycle.
    func snapshotIfPresent(id: UUID, owner: String) throws -> Snapshot? {
        let lockDescriptor = try acquireStoreLock()
        defer { releaseStoreLock(lockDescriptor) }
        let manifest = jobFolder(id: id, owner: owner).appendingPathComponent("job.json")
        guard FileManager.default.fileExists(atPath: manifest.path) else { return nil }
        return snapshot(try load(id: id, owner: owner))
    }

    func ownerDirectory(_ owner: String) -> URL {
        let key = SHA256.hash(data: Data(owner.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return root.appendingPathComponent("Accounts/\(key)", isDirectory: true)
    }

    func jobFolder(id: UUID, owner: String) -> URL {
        ownerDirectory(owner).appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
    }

    func createPrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: url.path
        )
    }

    func referencePurpose(_ value: VideoGenerationReferencePurpose) -> String {
        switch value {
        case .reference: "reference"
        case .edit: "edit"
        case .extend: "extend"
        }
    }

    func referencePurpose(_ value: String) throws -> VideoGenerationReferencePurpose {
        switch value {
        case "reference": .reference
        case "edit": .edit
        case "extend": .extend
        default: throw MediaStudioVideoJobStoreError.invalidRecord
        }
    }
}

enum MediaStudioVideoJobStoreError: LocalizedError {
    case invalidOwner
    case invalidInput
    case invalidRecord
    case invalidTransition
    case staleSession
    case invalidWriterLock
    case invalidWorkload
    case invalidProviderJob
    case activationRequired
    case jobConflict
    case jobBusy
    case invalidMaintenancePolicy

    var errorDescription: String? {
        switch self {
        case .invalidOwner: "视频任务缺少有效的账号上下文。"
        case .invalidInput: "视频任务输入文件无效或超过大小限制。"
        case .invalidRecord: "视频任务记录损坏，无法安全恢复。"
        case .invalidTransition: "视频任务状态已变化，请刷新后重试。"
        case .staleSession: "视频任务已由新的账号会话接管。"
        case .invalidWriterLock: "视频任务写入锁无效，已拒绝继续操作。"
        case .invalidWorkload: "视频任务缺少有效的业务关联。"
        case .invalidProviderJob: "视频任务缺少有效的服务商任务 ID。"
        case .activationRequired: "视频任务尚未完成业务所有权切换。"
        case .jobConflict: "视频任务 ID 已关联到不同的请求，已拒绝覆盖。"
        case .jobBusy: "视频任务正在另一个客户端进程中执行，请稍后再试。"
        case .invalidMaintenancePolicy: "视频任务清理预算无效。"
        }
    }
}
