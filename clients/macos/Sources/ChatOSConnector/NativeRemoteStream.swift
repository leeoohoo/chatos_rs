import ChatOSCore
import CryptoKit
import Darwin
import Foundation

/// The file is unlinked before the first byte arrives. Only this run's open
/// descriptor can consume the data. Closing it also handles abnormal app exits.
final class NativeRemoteSpool: @unchecked Sendable {
    let limit: Int
    private let lock = NSLock()
    private let file: FileHandle
    private var bytes = 0
    private var hash = SHA256()
    private var failure: NativeRemoteFailure?
    private var expected: Int?
    private var retries = 0
    private var nextSpaceCheck = 0

    init(limit: Int) throws {
        self.limit = limit
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chatos-private-" + UUID().uuidString)
        let fd = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NativeRemoteFailure.localStorage }
        guard unlink(url.path) == 0 else {
            close(fd)
            throw NativeRemoteFailure.localStorage
        }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func setExpected(_ count: Int) throws {
        guard count <= limit else { throw NativeRemoteFailure.outputLimit }
        lock.withLock { expected = count }
    }

    func recordRetry() { lock.withLock { retries += 1 } }
    var progress: (bytes: Int, total: Int?, retries: Int) {
        lock.withLock { (bytes, expected, retries) }
    }

    func append(_ data: Data) throws {
        try lock.withLock {
            if let failure { throw failure }
            if let expected, data.count > expected - bytes {
                failure = .checksum
                throw NativeRemoteFailure.checksum
            }
            guard data.count <= limit - bytes else {
                failure = .outputLimit
                throw NativeRemoteFailure.outputLimit
            }
            if bytes >= nextSpaceCheck {
                // The export length may be unknown. Keep headroom for the app
                // and its database without calling fstatfs for every chunk.
                var info = statfs()
                guard fstatfs(file.fileDescriptor, &info) == 0,
                      Double(info.f_bavail) * Double(info.f_bsize) > 64 * 1024 * 1024 else {
                    failure = .localStorage
                    throw NativeRemoteFailure.localStorage
                }
                nextSpaceCheck = bytes + 4 * 1024 * 1024
            }
            do {
                try file.write(contentsOf: data)
            } catch {
                failure = .localStorage
                throw NativeRemoteFailure.localStorage
            }
            hash.update(data: data)
            bytes += data.count
        }
    }

    func check() throws {
        if let error = lock.withLock({ failure }) { throw error }
    }

    func finish(digest: String?) throws -> String {
        try check()
        return try lock.withLock {
            let result = NativeOpenSSHClient.hex(hash.finalize())
            guard expected == nil || expected == bytes, digest == nil || digest == result else {
                throw NativeRemoteFailure.checksum
            }
            try file.synchronize()
            try file.seek(toOffset: 0)
            return result
        }
    }

    // The job actor grants exclusive access to a completed file for import.
    func input() throws -> FileHandle {
        try file.seek(toOffset: 0)
        return file
    }
}

/// Unlike run_command, stdout goes directly to a bounded sink. Never forward
/// either process stream or the generated command to the tool result.
struct NativeRemoteStream: Sendable {
    typealias Execute = @Sendable (String, Int, Int, NativeRemoteSpool?) async throws -> CapturedProcessResult
    let execute: Execute

    init(execute: @escaping Execute) { self.execute = execute }

    init(draft: RemoteConnectionDraft) {
        execute = { command, timeout, limit, spool in
            try await NativeOpenSSHClient.performBlockingWork { controller in
                try NativeOpenSSHClient.withCommandRuntime(draft: draft) { runtime in
                    try Self.capture(
                        executable: "/usr/bin/ssh",
                        arguments: ["-T", "-F", runtime.config.path, "chatos-target", command],
                        environment: runtime.environment, timeout: timeout, limit: limit,
                        spool: spool, controller: controller
                    )
                }
            }
        }
    }

    static func capture(
        executable: String, arguments: [String], environment: [String: String],
        timeout: Int, limit: Int, spool: NativeRemoteSpool?, controller: NativeProcessController
    ) throws -> CapturedProcessResult {
        let sink: (@Sendable (Data) -> Void)?
        if let spool {
            sink = { data in
                do { try spool.append(data) } catch { controller.cancel() }
            }
        } else { sink = nil }
        let result = try NativeOpenSSHClient.run(
            executable: executable, arguments: arguments, environment: environment, input: nil,
            timeout: TimeInterval(timeout), maximumCapturedBytes: limit, controller: controller,
            output: sink
        )
        try spool?.check()
        return result
    }

    private func read(_ script: String, timeout: Int = 20, limit: Int = 4096) async throws -> Data {
        let result = try await execute("sh -c " + NativeOpenSSHClient.shellQuote(script), timeout, limit, nil)
        guard !result.timedOut, result.exitCode == 0 else { throw NativeRemoteFailure.readError(result) }
        guard !result.outputDiscarded else { throw NativeRemoteFailure.outputLimit }
        return result.stdout
    }

    private func fileCheck(_ path: String) -> String {
        """
        file=\(NativeOpenSSHClient.shellQuote(path))
        [ -e "$file" ] || exit 66
        [ -f "$file" ] && [ ! -L "$file" ] || exit 72
        [ -r "$file" ] || exit 77
        """
    }

    struct Metadata: Sendable {
        let size: Int
        let modified: Int
        let mode: String
    }

    func stat(_ path: String) async throws -> Metadata {
        let data = try await read("""
        \(fileCheck(path))
        stat -c '%s %Y %A' -- "$file" 2>/dev/null || stat -f '%z %m %Sp' "$file"
        """)
        let parts = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace)
        guard parts.count == 3, let size = Int(parts[0]), size >= 0, let modified = Int(parts[1]) else {
            throw NativeRemoteFailure.invalidResponse
        }
        return Metadata(size: size, modified: modified, mode: String(parts[2]))
    }

    func range(_ path: String, offset: Int, lines: Int?, limit: Int) async throws -> NativeJSONValue {
        let source = lines.map { "tail -n +\(offset + 1) | head -n \($0 + 1)" } ?? "tail -c +\(offset + 1)"
        let bytes = try await read("""
        \(fileCheck(path))
        exec < "$file" || exit 77
        \(source) | head -c \(limit + 1)
        """, limit: limit + 1)
        var count = min(bytes.count, limit)
        var advanced = count
        if let lines {
            let endings = bytes.prefix(limit).indices.filter { bytes[$0] == 10 }
            if endings.count >= lines || bytes.count > limit {
                guard !endings.isEmpty else { throw NativeRemoteFailure.outputLimit }
                advanced = min(lines, endings.count)
                count = endings[advanced - 1] + 1
            } else {
                advanced = endings.count + (bytes.last == 10 || bytes.isEmpty ? 0 : 1)
            }
        } else if bytes.count > limit {
            // Stop at the last complete Unicode scalar.
            while count > 0, count > limit - 4, bytes[count] & 0xc0 == 0x80 { count -= 1 }
            guard count > 0 else { throw NativeRemoteFailure.outputLimit }
            advanced = count
        }
        guard let text = String(data: bytes.prefix(count), encoding: .utf8), !text.utf8.contains(0) else {
            throw NativeMCPRemoteConnectionError.binaryRequiresBase64
        }
        return .object([
            "content": .string(text), "size_bytes": .number(Double(count)),
            "has_more": .bool(bytes.count > count),
            "next_offset": bytes.count > count ? .number(Double(offset + advanced)) : .null,
        ])
    }

    func download(path: String, into spool: NativeRemoteSpool) async throws -> String {
        // Check the limit before hashing. One probe gives both size and digest,
        // leaving only one further SSH channel for a normal transfer.
        let data = try await read("""
        \(fileCheck(path))
        \(NativeOpenSSHClient.digestFunction)
        size=$(stat -c '%s' -- "$file" 2>/dev/null || stat -f '%z' "$file") || exit 66
        [ "$size" -le \(spool.limit) ] || exit 67
        printf '%s ' "$size"
        digest < "$file"
        """, timeout: 600)
        let parts = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace)
        guard parts.count >= 2, let size = Int(parts[0]), size >= 0,
              parts[1].wholeMatch(of: /^[0-9a-f]{64}$/) != nil else { throw NativeRemoteFailure.invalidResponse }
        try spool.setExpected(size)
        let checksum = String(parts[1])
        // Only immutable-by-digest file reads can resume. Never replay commands or live exports.
        let deadline = ContinuousClock.now.advanced(by: .seconds(3600))
        for attempt in 0...2 {
            try Task.checkCancellation()
            let offset = spool.progress.bytes
            let remaining = Int(ContinuousClock.now.duration(to: deadline).components.seconds)
            guard remaining > 0 else { throw NativeRemoteFailure.timeout }
            let command = fileCheck(path) + "\nexec tail -c +\(offset + 1) < \"$file\""
            let result = try await execute("sh -c " + NativeOpenSSHClient.shellQuote(command), remaining, 4096, spool)
            if !result.timedOut, result.exitCode == 0 {
                return try spool.finish(digest: checksum)
            }
            guard attempt < 2, !result.timedOut, result.exitCode == 255,
                  spool.progress.bytes > offset else { throw NativeRemoteFailure.readError(result) }
            spool.recordRetry()
        }
        throw NativeRemoteFailure.failed
    }
}
