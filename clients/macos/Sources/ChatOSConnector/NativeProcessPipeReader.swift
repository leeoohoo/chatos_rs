import ChatOSProcessRuntime
import Darwin
import Dispatch
import Foundation

enum NativeProcessPipeReader {
    static func install(
        on handle: FileHandle,
        onData: @escaping @Sendable (Data) -> Void = { _ in },
        onEOF: @escaping @Sendable () -> Void = {}
    ) {
        handle.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                // FileHandle repeatedly reports a pipe at EOF as readable. The
                // handler must be removed here rather than relying on a process
                // termination callback that can be delayed across system sleep.
                handle.readabilityHandler = nil
                onEOF()
                return
            }
            onData(data)
        }
    }
}

/// Captures output for the lifetime of a foreground command. A detached child
/// (e.g. an SSH control master) may keep a writer open long after waitpid.
/// All reads, including the final one, are serialized on the same queue.
final class NativeProcessOutputPipe: @unchecked Sendable {
    let pipe = Pipe()
    var writer: FileHandle { pipe.fileHandleForWriting }

    private let queue = DispatchQueue(label: "com.chatos.process-output")
    private let source: DispatchSourceRead
    private let onData: @Sendable (Data) -> Void

    init(onData: @escaping @Sendable (Data) -> Void) throws {
        let reader = pipe.fileHandleForReading
        let fd = reader.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        self.onData = onData
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            // Yield between chunks so even a continuous writer cannot starve finish().
            _ = self?.readChunk()
        }
        source.setCancelHandler { try? reader.close() }
        source.activate()
    }

    deinit { source.cancel() }

    func finish() {
        queue.sync {
            guard !source.isCancelled else { return }
            defer { source.cancel() }
            // Darwin reports the number of buffered pipe bytes in st_size.
            // Read just that snapshot, never wait for EOF or chase new writes.
            var info = stat()
            guard fstat(pipe.fileHandleForReading.fileDescriptor, &info) == 0 else { return }
            var remaining = Int(info.st_size)
            while remaining > 0 {
                let count = readChunk(limit: remaining)
                guard count > 0 else { break }
                remaining -= count
            }
        }
    }

    private func readChunk(limit: Int = 64 * 1_024) -> Int {
        guard !source.isCancelled else { return 0 }
        let fd = pipe.fileHandleForReading.fileDescriptor
        var chunk = Data(count: min(limit, 64 * 1_024))
        let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if count > 0 {
            chunk.count = count
            onData(chunk)
        } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
            source.cancel()
        }
        return count
    }
}

/// Thread-safe, fixed-size capture used by short-lived child processes. The
/// pipe must keep draining even after the retained prefix is full so the child
/// can never block on a full stdout or stderr pipe.
final class NativeBoundedProcessOutput: @unchecked Sendable {
    private let lock = NSLock()
    private let maximumBytes: Int
    private var storage = Data()
    private var didDiscardData = false

    init(maximumBytes: Int) {
        self.maximumBytes = max(1, maximumBytes)
    }

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        let remaining = max(0, maximumBytes - storage.count)
        storage.append(data.prefix(remaining))
        if data.count > remaining {
            didDiscardData = true
        }
        lock.unlock()
    }

    var snapshot: (data: Data, discarded: Bool) {
        lock.lock()
        let result = (storage, didDiscardData)
        lock.unlock()
        return result
    }
}

/// A one-shot process exit notification. Waiting uses a kernel-backed dispatch
/// primitive instead of repeatedly sampling `isRunning` on a timer.
final class NativeProcessExitSignal: @unchecked Sendable {
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var exitCode: Int32?

    init() {
        group.enter()
    }

    func complete(exitCode: Int32) {
        lock.lock()
        guard self.exitCode == nil else {
            lock.unlock()
            return
        }
        self.exitCode = exitCode
        lock.unlock()
        group.leave()
    }

    func wait(timeout: TimeInterval) -> Int32? {
        let result = group.wait(timeout: .now() + max(0, timeout))
        guard result == .success else { return nil }
        lock.lock()
        let value = exitCode
        lock.unlock()
        return value
    }

    func waitAsync(timeout: TimeInterval) async -> Int32? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: self.wait(timeout: timeout))
            }
        }
    }

    static func install(on process: Process) -> NativeProcessExitSignal {
        let signal = NativeProcessExitSignal()
        process.terminationHandler = { terminated in
            signal.complete(exitCode: terminated.terminationStatus)
        }
        return signal
    }

    static func reap(processID: pid_t) -> NativeProcessExitSignal {
        let signal = NativeProcessExitSignal()
        DispatchQueue.global(qos: .utility).async {
            var exitCode: Int32 = 1
            let result = chatos_reap_process(processID, &exitCode)
            signal.complete(exitCode: result == 0 ? exitCode : 1)
        }
        return signal
    }
}
