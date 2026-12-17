import Darwin
import Foundation

enum LocalAgentHostFrameCodec {
    static let maximumFrameBytes = 4 * 1_024 * 1_024
    static let maximumMessageBytes = 64 * 1_024 * 1_024
    private static let maximumPollSliceMilliseconds: UInt64 = 250
    private static let continuationBit: UInt32 = 1 << 31
    private static let lengthMask = ~continuationBit

    static func isValidMessage(_ payload: Data) -> Bool {
        !payload.isEmpty && payload.count <= maximumMessageBytes
    }

    static func write(
        _ payload: Data,
        to handle: FileHandle,
        deadline: UInt64 = deadline(timeoutMilliseconds: 75_000)
    ) throws {
        guard isValidMessage(payload) else {
            throw NativeLocalAgentHostError.messageTooLarge
        }
        var offset = 0
        while offset < payload.count {
            let length = min(maximumFrameBytes, payload.count - offset)
            let hasMore = offset + length < payload.count
            var encodedLength = UInt32(length)
            if hasMore { encodedLength |= continuationBit }
            encodedLength = encodedLength.bigEndian
            let header = withUnsafeBytes(of: &encodedLength) { Data($0) }
            try writeExactly(header, to: handle.fileDescriptor, deadline: deadline)
            try writeExactly(
                payload.subdata(in: offset..<(offset + length)),
                to: handle.fileDescriptor,
                deadline: deadline
            )
            offset += length
        }
    }

    static func read(
        from handle: FileHandle,
        deadline: UInt64 = deadline(timeoutMilliseconds: 75_000),
        shouldCancel: @Sendable () -> Bool = { false }
    ) throws -> Data {
        var message = Data()
        while true {
            let header = try readExactly(
                4,
                from: handle.fileDescriptor,
                deadline: deadline,
                shouldCancel: shouldCancel
            )
            let encodedLength = header.withUnsafeBytes { rawBuffer in
                rawBuffer.loadUnaligned(as: UInt32.self).bigEndian
            }
            let hasMore = encodedLength & continuationBit != 0
            let length = Int(encodedLength & lengthMask)
            guard length > 0,
                  length <= maximumFrameBytes,
                  message.count <= maximumMessageBytes - length else {
                throw NativeLocalAgentHostError.invalidFrame
            }
            message.append(try readExactly(
                length,
                from: handle.fileDescriptor,
                deadline: deadline,
                shouldCancel: shouldCancel
            ))
            if !hasMore { return message }
        }
    }

    static func deadline(timeoutMilliseconds: Int) -> UInt64 {
        let now = DispatchTime.now().uptimeNanoseconds
        let milliseconds = UInt64(max(0, timeoutMilliseconds))
        let (nanoseconds, overflow) = milliseconds.multipliedReportingOverflow(by: 1_000_000)
        guard !overflow, UInt64.max - now >= nanoseconds else { return UInt64.max }
        return now + nanoseconds
    }

    private static func writeExactly(
        _ data: Data,
        to fileDescriptor: Int32,
        deadline: UInt64
    ) throws {
        try data.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else {
                throw NativeLocalAgentHostError.invalidFrame
            }
            var offset = 0
            while offset < buffer.count {
                try wait(
                    for: Int16(POLLOUT),
                    fileDescriptor: fileDescriptor,
                    deadline: deadline
                )
                let written = Darwin.write(
                    fileDescriptor,
                    baseAddress.advanced(by: offset),
                    buffer.count - offset
                )
                if written > 0 {
                    offset += written
                } else if written == -1, errno == EINTR || errno == EAGAIN {
                    continue
                } else if written == 0 || (written == -1 && [EPIPE, EBADF].contains(errno)) {
                    throw NativeLocalAgentHostError.notRunning
                } else {
                    throw NativeLocalAgentHostError.invalidFrame
                }
            }
        }
    }

    private static func readExactly(
        _ count: Int,
        from fileDescriptor: Int32,
        deadline: UInt64,
        shouldCancel: @Sendable () -> Bool
    ) throws -> Data {
        var result = Data(count: count)
        try result.withUnsafeMutableBytes { buffer in
            guard let baseAddress = buffer.baseAddress else {
                throw NativeLocalAgentHostError.invalidFrame
            }
            var offset = 0
            while offset < count {
                try wait(
                    for: Int16(POLLIN),
                    fileDescriptor: fileDescriptor,
                    deadline: deadline,
                    shouldCancel: shouldCancel
                )
                let received = Darwin.read(
                    fileDescriptor,
                    baseAddress.advanced(by: offset),
                    count - offset
                )
                if received > 0 {
                    offset += received
                } else if received == -1, errno == EINTR || errno == EAGAIN {
                    continue
                } else if received == 0 || (received == -1 && errno == EBADF) {
                    // EOF means the child exited while producing a response. It is a transport
                    // termination, not malformed protocol data, and must enter lifecycle recovery.
                    throw NativeLocalAgentHostError.notRunning
                } else {
                    throw NativeLocalAgentHostError.invalidFrame
                }
            }
        }
        return result
    }

    private static func wait(
        for events: Int16,
        fileDescriptor: Int32,
        deadline: UInt64,
        shouldCancel: @Sendable () -> Bool = { false }
    ) throws {
        while true {
            if shouldCancel() { throw CancellationError() }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else {
                throw NativeLocalAgentHostError.requestTimedOut
            }
            let remainingNanoseconds = deadline - now
            let wholeMilliseconds = remainingNanoseconds / 1_000_000
            let roundedMilliseconds = wholeMilliseconds
                + (remainingNanoseconds % 1_000_000 == 0 ? 0 : 1)
            // `close(2)` from another thread does not reliably wake an existing `poll(2)` on
            // Darwin. Bound each wait so a stopped/restarted Host can retire its old response
            // reader instead of retaining a queue thread and pipe for days.
            let timeout = Int32(min(
                roundedMilliseconds,
                min(maximumPollSliceMilliseconds, UInt64(Int32.max))
            ))
            var descriptor = pollfd(fd: fileDescriptor, events: events, revents: 0)
            let result = Darwin.poll(&descriptor, 1, timeout)
            if result > 0 {
                if shouldCancel() { throw CancellationError() }
                if descriptor.revents & events != 0 { return }
                if descriptor.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 {
                    throw NativeLocalAgentHostError.notRunning
                }
                throw NativeLocalAgentHostError.invalidFrame
            }
            if result == 0 {
                continue
            }
            if errno != EINTR {
                throw NativeLocalAgentHostError.invalidFrame
            }
        }
    }
}
