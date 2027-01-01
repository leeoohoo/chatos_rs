import ChatOSCore
import Foundation

struct NativeRemoteJobScope: Equatable, Sendable {
    let owner: String
    let workspace: String
    let run: String
    let connection: String
    let version: UInt64?
}

/// Lives with the project tool executor. Only metadata is sent to the host.
/// A job ID is never sufficient authorization to access a private descriptor.
actor NativeRemoteJobs {
    static let maximumBytes = 8 * 1024 * 1024 * 1024
    enum Operation: Sendable {
        case download(String)
        case export(NativeRemoteTable)
        case command(String, Int)
    }
    private struct Job {
        let scope: NativeRemoteJobScope
        var spool: NativeRemoteSpool?
        let start = ContinuousClock.now
        var end: ContinuousClock.Instant?
        var task: Task<Void, Never>?
        var expiry: Task<Void, Never>?
        var checksum: String?
        var exitCode: Int?
        var commandTimeout: Int?
        var timedOut: Bool?
        var error: NativeRemoteFailure?
        var importing: Task<Void, Error>?
        var consumed = false
    }
    private var jobs: [String: Job] = [:]

    func start(
        scope: NativeRemoteJobScope, operation: Operation, stream: NativeRemoteStream,
        limit: Int = maximumBytes
    ) throws -> NativeJSONValue {
        try Task.checkCancellation()
        guard (1...Self.maximumBytes).contains(limit) else { throw NativeRemoteFailure.invalidArgument }
        guard jobs.count < 32, jobs.values.filter({ $0.task != nil }).count < 4 else {
            throw NativeRemoteFailure.busy
        }
        let id = UUID().uuidString.lowercased()
        let spool: NativeRemoteSpool?
        if case .command = operation { spool = nil }
        else {
            let reserved = jobs.values.reduce(0) { $0 + ($1.spool?.limit ?? 0) }
            guard reserved + limit <= 2 * Self.maximumBytes else { throw NativeRemoteFailure.busy }
            spool = try NativeRemoteSpool(limit: limit)
        }
        var job = Job(scope: scope, spool: spool)
        if case let .command(_, seconds) = operation { job.commandTimeout = seconds }
        job.expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(7200)) } catch { return }
            await self?.remove(id)
        }
        job.task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                switch operation {
                case let .command(command, seconds):
                    let result = try await stream.execute(command, seconds, 1, nil)
                    let failure: NativeRemoteFailure? = result.timedOut ? .timeout :
                        (result.exitCode == 255 ? .unavailable : (result.exitCode == 0 ? nil : .failed))
                    await self?.finish(id, exitCode: result.exitCode, timedOut: result.timedOut, error: failure)
                case let .download(path):
                    guard let spool else { throw NativeRemoteFailure.localStorage }
                    let digest = try await stream.download(path: path, into: spool)
                    await self?.finish(id, checksum: digest)
                case let .export(table):
                    guard let spool else { throw NativeRemoteFailure.localStorage }
                    let digest = try await table.export(stream: stream, spool: spool)
                    await self?.finish(id, checksum: digest)
                }
            } catch {
                if case .command = operation {
                    await self?.finish(id, error: NativeRemoteFailure.commandFailure(error))
                } else {
                    await self?.finish(id, error: NativeRemoteFailure.classify(error).forRead)
                }
            }
        }
        jobs[id] = job
        return Self.summary(id, job)
    }

    private func finish(
        _ id: String, checksum: String? = nil, exitCode: Int? = nil,
        timedOut: Bool? = nil, error: NativeRemoteFailure? = nil
    ) {
        guard var job = jobs[id] else { return }
        job.end = .now
        job.checksum = checksum
        job.exitCode = exitCode
        job.timedOut = timedOut
        job.error = error
        job.task = nil
        if error != nil { job.spool = nil }
        jobs[id] = job
    }

    private static func summary(_ id: String, _ job: Job) -> NativeJSONValue {
        let progress = job.spool?.progress
        let duration = job.start.duration(to: job.end ?? .now).components
        let elapsed = max(0.001, Double(duration.seconds) + Double(duration.attoseconds) / 1e18)
        let speed = Double(progress?.bytes ?? 0) / elapsed
        var values: [String: NativeJSONValue] = [
            "job_id": .string(id),
            "status": .string(job.task != nil ? "running" : (job.error == nil ? "completed" : "failed")),
            "elapsed_seconds": .number(elapsed),
        ]
        if job.importing != nil { values["status"] = .string("importing") }
        if let progress {
            values["size_bytes"] = .number(Double(progress.bytes))
            values["bytes_per_second"] = .number(speed)
            values["resume_count"] = .number(Double(progress.retries))
            if let total = progress.total {
                values["total_bytes"] = .number(Double(total))
                if speed > 0 { values["eta_seconds"] = .number(Double(total - progress.bytes) / speed) }
            }
        }
        if let seconds = job.commandTimeout {
            values["timeout_seconds"] = .number(Double(seconds))
            if let timedOut = job.timedOut { values["timed_out"] = .bool(timedOut) }
            if job.error == .timeout || job.error == .unavailable || job.error == .uncertain {
                values["remote_completion"] = .string("unknown")
                values["automatic_retry_safe"] = .bool(false)
            } else if job.error == .launchFailed {
                values["side_effects_started"] = .bool(false)
            }
        }
        if let code = job.exitCode { values["exit_code"] = .number(Double(code)) }
        if let digest = job.checksum, job.error == nil {
            values["sha256"] = .string(digest)
            values["artifact_id"] = .string(id)
            values["import_started"] = .bool(job.consumed)
        }
        if let error = job.error {
            if error == .uncertain { values["status"] = .string("needs_review") }
            values["error_code"] = .string(error.rawValue)
            values["is_error"] = .bool(true)
        }
        return .object(values)
    }

    func status(_ id: String, scope: NativeRemoteJobScope, wait: Int) async throws -> NativeJSONValue {
        let deadline = ContinuousClock.now.advanced(by: .seconds(min(20, max(0, wait))))
        while let job = jobs[id], scope == job.scope {
            if job.task == nil || ContinuousClock.now >= deadline { return Self.summary(id, job) }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw NativeRemoteFailure.jobMissing
    }

    func consume(
        _ id: String, scope: NativeRemoteJobScope,
        importer: @escaping @Sendable (FileHandle) async throws -> Void
    ) async throws -> NativeJSONValue {
        guard let job = jobs[id], job.scope == scope, let spool = job.spool,
              job.checksum != nil, !job.consumed else { throw NativeRemoteFailure.jobMissing }
        try Task.checkCancellation()
        let input = try spool.input()
        let operation = Task {
            try Task.checkCancellation()
            try await importer(input)
        }
        jobs[id]?.importing = operation
        jobs[id]?.consumed = true
        defer { jobs[id]?.importing = nil }
        do {
            try await withTaskCancellationHandler {
                try await operation.value
            } onCancel: {
                operation.cancel()
            }
        } catch {
            // Retry only failures known to precede any import.
            if let known = error as? NativeRemoteFailure, known != .uncertain {
                jobs[id]?.consumed = false
                throw known
            }
            jobs[id]?.error = .uncertain
            throw NativeRemoteFailure.uncertain
        }
        remove(id)
        return .object(["imported": .bool(true), "released": .bool(true)])
    }

    func cancel(_ id: String, scope: NativeRemoteJobScope) throws -> NativeJSONValue {
        guard let job = jobs[id], scope == job.scope else { throw NativeRemoteFailure.jobMissing }
        guard job.importing == nil else { throw NativeRemoteFailure.busy }
        let unknown = job.task != nil && job.spool == nil
        remove(id)
        if unknown { throw NativeRemoteFailure.uncertain }
        return .object(["released": .bool(true)])
    }

    private func remove(_ id: String) {
        let job = jobs.removeValue(forKey: id)
        job?.task?.cancel()
        job?.importing?.cancel()
        job?.expiry?.cancel()
    }

    deinit {
        for job in jobs.values {
            job.task?.cancel()
            job.importing?.cancel()
            job.expiry?.cancel()
        }
    }

    func release(runID: String? = nil) {
        let ids = jobs.compactMap { id, job in runID == nil || job.scope.run == runID ? id : nil }
        for id in ids { remove(id) }
    }
}
