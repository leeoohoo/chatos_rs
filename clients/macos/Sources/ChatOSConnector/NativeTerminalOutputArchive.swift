import Darwin
import Foundation

/// Keep the full pipe output separate from the bounded previews sent to the
/// model. The unlinked file exists only while the terminal is retained.
final class NativeTerminalOutputArchive: @unchecked Sendable {
    private let lock = NSLock()
    private let file: FileHandle?
    private var length = 0
    private var incomplete = false

    init() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chatos-output-" + UUID().uuidString)
        let fd = open(url.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        if fd >= 0, unlink(url.path) == 0 {
            file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        } else {
            if fd >= 0 { close(fd) }
            file = nil
            incomplete = true
        }
    }

    func markIncomplete() {
        lock.lock()
        incomplete = true
        lock.unlock()
    }

    func append(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard let file, !incomplete else { return }
        do {
            // Stop archiving under disk pressure. Continue draining the pipes
            // and signal partial history rather than breaking the command.
            if length >> 20 != (length + data.count) >> 20 {
                var stats = statfs()
                if fstatfs(file.fileDescriptor, &stats) == 0, stats.f_bavail < stats.f_blocks / 100 {
                    incomplete = true
                    return
                }
            }
            try file.write(contentsOf: data)
            length += data.count
        } catch { incomplete = true }
    }

    func page(id: String, status: String, offset: Int, limit: Int) throws -> NativeJSONValue {
        lock.lock()
        defer { lock.unlock() }
        guard let file, offset >= 0, offset <= length else {
            throw NativeMCPTerminalError.invalidArguments("终端输出不可用或字节偏移超出范围")
        }
        var bytes = Data(count: min(length - offset, limit + 1))
        if !bytes.isEmpty {
            let n = bytes.withUnsafeMutableBytes { pread(file.fileDescriptor, $0.baseAddress, $0.count, off_t(offset)) }
            guard n == bytes.count else { throw NativeMCPTerminalError.invalidArguments("无法读取终端输出") }
        }
        if bytes.count > limit {
            var end = limit
            while end > limit - 4 && bytes[end] & 0xc0 == 0x80 { end -= 1 }
            bytes.count = end > 0 ? end : limit
        }
        let next = offset + bytes.count
        return .object([
            "terminal_id": .string(id), "status": .string(status),
            "output": .string(String(decoding: bytes, as: UTF8.self)),
            "byte_offset": .number(Double(offset)), "next_byte_offset": .number(Double(next)),
            "total_bytes": .number(Double(length)), "has_more": .bool(next < length),
            "truncated": .bool(incomplete),
        ])
    }
}
