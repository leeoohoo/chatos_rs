import ChatOSAgentRuntime
import Darwin
import Dispatch
import Foundation
import XCTest
@testable import ChatOSConnector

actor AgentWorkerHTTPRequestProbe {
    var values: [String] = []
    var waiters: [CheckedContinuation<Void, Never>] = []

    func record(_ request: String) {
        values.append(request)
        let current = waiters
        waiters.removeAll()
        current.forEach { $0.resume() }
    }

    func request() -> String? { values.last }

    func waitUntilRequest() async {
        guard values.isEmpty else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func waitForCount(_ count: Int) async -> [String] {
        for _ in 0..<500 {
            if values.count >= count { return Array(values.prefix(count)) }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return values
    }
}

actor AgentWorkerHTTPResponseGate {
    var released = false
    var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        let current = waiters
        waiters.removeAll()
        current.forEach { $0.resume() }
    }
}

final class AgentWorkerHTTPFixture: @unchecked Sendable {
    /// The fixture deliberately uses a tiny synchronous socket server. Run its blocking syscalls
    /// on GCD so a cold, high-load integration suite cannot starve the same Swift executor whose
    /// isolation behavior the test is meant to validate.
    private static let socketIOQueue = DispatchQueue(
        label: "com.chatos.tests.agent-worker-http-fixture",
        qos: .userInitiated,
        attributes: .concurrent
    )

    let baseURL: URL
    let descriptor: Int32

    init(
        probe: AgentWorkerHTTPRequestProbe,
        responseGate: AgentWorkerHTTPResponseGate? = nil,
        simultaneousRequests: Int = 1,
        disconnectCountBeforeResponse: Int = 0,
        html: String? = nil,
        partialStream: String? = nil
    ) throws {
        guard disconnectCountBeforeResponse >= 0 else {
            throw AgentWorkerProcessClientError.launchFailed
        }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw AgentWorkerProcessClientError.launchFailed }
        var reuse: Int32 = 1
        guard setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_REUSEADDR,
            &reuse,
            socklen_t(MemoryLayout<Int32>.size)
        ) == 0 else {
            Darwin.close(descriptor)
            throw AgentWorkerProcessClientError.launchFailed
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(descriptor, 1) == 0 else {
            Darwin.close(descriptor)
            throw AgentWorkerProcessClientError.launchFailed
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        guard named == 0,
              let baseURL = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/v1/") else {
            Darwin.close(descriptor)
            throw AgentWorkerProcessClientError.launchFailed
        }
        self.descriptor = descriptor
        self.baseURL = baseURL
        for _ in 0..<simultaneousRequests {
            Task.detached(priority: .userInitiated) {
                await Self.serve(
                    descriptor: descriptor,
                    probe: probe,
                    responseGate: responseGate,
                    disconnectCountBeforeResponse: disconnectCountBeforeResponse, html: html, partialStream: partialStream
                )
            }
        }
    }

    func close() {
        _ = shutdown(descriptor, SHUT_RDWR)
        Darwin.close(descriptor)
    }

    private static func serve(
        descriptor: Int32,
        probe: AgentWorkerHTTPRequestProbe,
        responseGate: AgentWorkerHTTPResponseGate?,
        disconnectCountBeforeResponse: Int, html: String?, partialStream: String?
    ) async {
        for attempt in 0...(disconnectCountBeforeResponse + (html == nil ? 0 : 1)) {
            let client = await acceptClient(descriptor)
            guard client >= 0 else { return }
            _ = fcntl(client, F_SETNOSIGPIPE, 1)
            guard let request = await readRequestFromSocket(client) else {
                Darwin.close(client)
                return
            }
            await probe.record(String(decoding: request, as: UTF8.self))
            if attempt < disconnectCountBeforeResponse {
                _ = shutdown(client, SHUT_RDWR)
                Darwin.close(client)
                continue
            }
            if let partialStream {
                let headers = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 90000\r\n\r\n"
                await writeResponse(Data((headers + partialStream).utf8), descriptor: client)
                await responseGate?.wait()
                Darwin.close(client)
                return
            }
            await responseGate?.wait()
            let body = Data((html ?? """
            data: {"type":"response.created","response":{"id":"resp_worker"}}

            data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"finish-call","name":"finish","arguments":""}}

            data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":"{}"}

            data: {"type":"response.completed","response":{"id":"resp_worker","status":"completed","output":[{"type":"function_call","call_id":"finish-call","name":"finish","arguments":"{}"}]}}

            """).utf8)
            let header = Data("""
            HTTP/1.1 200 OK\r
            Content-Type: \(html == nil ? "text/event-stream" : "text/html")\r
            Content-Length: \(body.count)\r
            Connection: close\r
            \r

            """.utf8)
            await writeResponse(header + body, descriptor: client)
            Darwin.close(client)
        }
    }

    private static func acceptClient(_ descriptor: Int32) async -> Int32 {
        await withCheckedContinuation { continuation in
            socketIOQueue.async {
                continuation.resume(returning: accept(descriptor, nil, nil))
            }
        }
    }

    private static func readRequestFromSocket(_ descriptor: Int32) async -> Data? {
        await withCheckedContinuation { continuation in
            socketIOQueue.async {
                continuation.resume(returning: readRequest(descriptor))
            }
        }
    }

    private static func writeResponse(_ data: Data, descriptor: Int32) async {
        await withCheckedContinuation { continuation in
            socketIOQueue.async {
                writeAll(data, descriptor: descriptor)
                continuation.resume()
            }
        }
    }

    private static func readRequest(_ descriptor: Int32) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while data.count <= 2 * 1_024 * 1_024 {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer.prefix(count))
            guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { continue }
            let header = String(decoding: data[..<headerEnd.lowerBound], as: UTF8.self)
            let contentLength = header.components(separatedBy: "\r\n").first { line in
                line.lowercased().hasPrefix("content-length:")
            }.flatMap { Int($0.split(separator: ":", maxSplits: 1)[1]
                .trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
            if data.count >= headerEnd.upperBound + contentLength { return data }
        }
        return nil
    }

    private static func writeAll(_ data: Data, descriptor: Int32) {
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let count = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    rawBuffer.count - offset
                )
                if count > 0 { offset += count }
                else if count < 0, errno == EINTR { continue }
                else { return }
            }
        }
    }
}
