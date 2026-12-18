import ChatOSProcessRuntime
import Darwin
import Foundation
import OSLog

struct NativePluginProgressUpdate: Sendable, Equatable {
    var progress: Double
    var total: Double?
    var message: String?
}

final class NativePluginOutputBufferBudget: @unchecked Sendable {
    private let lock = NSLock()
    private let maximumBytes: Int
    private var queuedBytes = 0

    init(maximumBytes: Int) {
        self.maximumBytes = max(1, maximumBytes)
    }

    func reserve(_ byteCount: Int) -> Bool {
        guard byteCount >= 0 else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard byteCount <= maximumBytes - queuedBytes else { return false }
        queuedBytes += byteCount
        return true
    }

    func release(_ byteCount: Int) {
        lock.lock()
        queuedBytes = max(0, queuedBytes - max(0, byteCount))
        lock.unlock()
    }

    var currentBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return queuedBytes
    }
}

actor NativePluginStdioClient {
    private enum TimeoutBehavior: Sendable, Equatable {
        case terminateProcess
        case cancelRequest
    }

    private struct PendingRequest {
        var continuation: CheckedContinuation<NativeJSONValue, any Error>
        var timeoutBehavior: TimeoutBehavior
        var progressToken: String?
        var onProgress: (@Sendable (NativePluginProgressUpdate) async -> Void)?
    }

    private let launch: NativePreparedPluginLaunch
    private let input: FileHandle
    private let output: FileHandle
    private let errorOutput: FileHandle
    private let childInput: FileHandle
    private let childOutput: FileHandle
    private let childErrorOutput: FileHandle
    private var processID: pid_t?
    private var processExitSource: DispatchSourceProcess?
    private var processExitSignal: NativeProcessExitSignal?
    private var terminationEscalationTask: Task<Void, Never>?
    private var outputReaderTask: Task<Void, Never>?
    private var errorReaderTask: Task<Void, Never>?
    private var timeoutTasks: [Int: Task<Void, Never>] = [:]
    private var nextRequestID = 1
    private var pending: [Int: PendingRequest] = [:]
    private var readBuffer = Data()
    private var errorBuffer = Data()
    private var toolListChanged = false
    private var stopped = false
    private let maximumMessageBytes = 8 * 1_024 * 1_024
    private let maximumErrorBytes = 16 * 1_024
    private static let logger = Logger(
        subsystem: "com.chatos.swift-client",
        category: "NativePluginStdioClient"
    )

    init(launch: NativePreparedPluginLaunch) {
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        self.launch = launch
        self.input = inputPipe.fileHandleForWriting
        self.output = outputPipe.fileHandleForReading
        self.errorOutput = errorPipe.fileHandleForReading
        self.childInput = inputPipe.fileHandleForReading
        self.childOutput = outputPipe.fileHandleForWriting
        self.childErrorOutput = errorPipe.fileHandleForWriting
    }

    func start() throws {
        guard processID == nil else { return }
        let outputBufferBudget = NativePluginOutputBufferBudget(
            maximumBytes: maximumMessageBytes
        )
        let outputStream = AsyncThrowingStream<Data, Error>(
            bufferingPolicy: .unbounded
        ) { continuation in
            NativeProcessPipeReader.install(
                on: output,
                onData: { data in
                    guard outputBufferBudget.reserve(data.count) else {
                        continuation.finish(throwing: NativePluginRuntimeError.invalidMCPResponse(
                            "Plugin MCP 输出积压超过大小限制"
                        ))
                        return
                    }
                    switch continuation.yield(data) {
                    case .enqueued:
                        break
                    case .dropped:
                        outputBufferBudget.release(data.count)
                        continuation.finish(throwing: NativePluginRuntimeError.invalidMCPResponse(
                            "Plugin MCP 输出流丢失数据"
                        ))
                    case .terminated:
                        outputBufferBudget.release(data.count)
                        break
                    @unknown default:
                        outputBufferBudget.release(data.count)
                        continuation.finish(throwing: NativePluginRuntimeError.invalidMCPResponse(
                            "Plugin MCP 输出流状态无效"
                        ))
                    }
                },
                onEOF: { continuation.finish() }
            )
        }
        let errorStream = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(8)) { continuation in
            NativeProcessPipeReader.install(
                on: errorOutput,
                onData: { continuation.yield($0) },
                onEOF: continuation.finish
            )
        }
        outputReaderTask = Task { [weak self] in
            do {
                for try await data in outputStream {
                    outputBufferBudget.release(data.count)
                    guard let self else { return }
                    await self.consume(data)
                }
            } catch {
                guard let self else { return }
                await self.stop(with: error, terminateProcess: true)
            }
        }
        errorReaderTask = Task { [weak self] in
            for await data in errorStream {
                guard let self else { return }
                await self.consumeError(data)
            }
        }
        let process = try NativePluginProcessLauncher.prepare(.init(stdio: launch))
        var spawnedPID: pid_t = 0
        let spawnResult = Self.withCStringArray(process.arguments) { argv in
            Self.withCStringArray(process.environment.map { "\($0.key)=\($0.value)" }) { envp in
                chatos_spawn_process_group(
                    process.executableURL.path,
                    argv,
                    envp,
                    launch.installationURL.path,
                    childInput.fileDescriptor,
                    childOutput.fileDescriptor,
                    childErrorOutput.fileDescriptor,
                    &spawnedPID
                )
            }
        }
        guard spawnResult == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: spawnResult) ?? .EIO)
        }
        processID = spawnedPID
        let launchedPID = spawnedPID
        let exitSignal = NativeProcessExitSignal()
        processExitSignal = exitSignal
        childInput.closeFile()
        childOutput.closeFile()
        childErrorOutput.closeFile()
        let source = DispatchSource.makeProcessSource(
            identifier: launchedPID,
            eventMask: .exit,
            queue: .global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            var exitCode: Int32 = 1
            _ = chatos_reap_process(launchedPID, &exitCode)
            exitSignal.complete(exitCode: exitCode)
            Task { await self?.processEnded(processID: launchedPID, exitCode: exitCode) }
        }
        processExitSource = source
        source.resume()
    }

    func initialize() async throws -> (instructions: String?, tools: [NativeJSONValue]) {
        let result = try await request(
            method: "initialize",
            params: .object([
                "protocolVersion": .string("2024-11-05"),
                "capabilities": .object([:]),
                "clientInfo": .object([
                    "name": .string("ChatOS Swift"),
                    "version": .string("1"),
                ]),
            ]),
            timeout: .seconds(30)
        )
        let instructions = result.jsonObject?["instructions"]?.jsonString?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try notify(method: "notifications/initialized", params: .object([:]))
        let list = try await request(method: "tools/list", params: .object([:]), timeout: .seconds(30))
        guard let tools = list.jsonObject?["tools"]?.jsonArray, !tools.isEmpty else {
            throw NativePluginRuntimeError.invalidMCPResponse("Plugin MCP 没有发布任何工具")
        }
        return (instructions?.isEmpty == false ? instructions : nil, tools)
    }

    func callTool(
        name: String,
        arguments: NativeJSONValue,
        timeout: Duration,
        hostMetadata: [String: NativeJSONValue] = [:],
        onProgress: (@Sendable (NativePluginProgressUpdate) async -> Void)? = nil
    ) async throws -> NativeJSONValue {
        var params: [String: NativeJSONValue] = ["name": .string(name), "arguments": arguments]
        if !hostMetadata.isEmpty { params["_meta"] = .object(hostMetadata) }
        return try await request(
            method: "tools/call",
            params: .object(params),
            timeout: timeout,
            timeoutBehavior: .terminateProcess,
            onProgress: onProgress
        )
    }

    /// Executes a cancellable MCP call without invalidating the whole plugin
    /// process when the call misses its deadline. The MCP cancellation
    /// notification lets compliant servers release any per-session resources,
    /// while a late response from a server that ignores cancellation is safely
    /// discarded. Use this only for MCP servers whose cancellation behavior is
    /// controlled and verified by ChatOS.
    func callToolBestEffort(
        name: String,
        arguments: NativeJSONValue,
        timeout: Duration,
        onProgress: (@Sendable (NativePluginProgressUpdate) async -> Void)? = nil
    ) async throws -> NativeJSONValue {
        try await request(
            method: "tools/call",
            params: .object(["name": .string(name), "arguments": arguments]),
            timeout: timeout,
            timeoutBehavior: .cancelRequest,
            onProgress: onProgress
        )
    }

    func refreshedToolsIfChanged() async throws -> [NativeJSONValue]? {
        guard toolListChanged else { return nil }
        toolListChanged = false
        do {
            let list = try await request(
                method: "tools/list",
                params: .object([:]),
                timeout: .seconds(30)
            )
            guard let tools = list.jsonObject?["tools"]?.jsonArray, !tools.isEmpty else {
                throw NativePluginRuntimeError.invalidMCPResponse(
                    "Plugin MCP 没有发布任何工具"
                )
            }
            return tools
        } catch {
            toolListChanged = true
            throw error
        }
    }

    func terminate() async {
        await stop(with: NativePluginRuntimeError.cancelled, terminateProcess: true)
    }

    private func request(
        method: String,
        params: NativeJSONValue,
        timeout: Duration,
        timeoutBehavior: TimeoutBehavior = .terminateProcess,
        onProgress: (@Sendable (NativePluginProgressUpdate) async -> Void)? = nil
    ) async throws -> NativeJSONValue {
        guard !stopped, processID != nil else { throw NativePluginRuntimeError.processUnavailable }
        let requestID = nextRequestID
        nextRequestID += 1
        let progressToken = onProgress.map { _ in
            "chatos-plugin-\(requestID)-\(UUID().uuidString.lowercased())"
        }
        var requestParams = params.jsonObject ?? [:]
        if let progressToken {
            var metadata = requestParams["_meta"]?.jsonObject ?? [:]
            metadata["progressToken"] = .string(progressToken)
            requestParams["_meta"] = .object(metadata)
        }
        let envelope = NativeJSONValue.object([
            "jsonrpc": .string("2.0"),
            "id": .number(Double(requestID)),
            "method": .string(method),
            "params": .object(requestParams),
        ])
        let data = try encodedLine(envelope)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[requestID] = PendingRequest(
                    continuation: continuation,
                    timeoutBehavior: timeoutBehavior,
                    progressToken: progressToken,
                    onProgress: onProgress
                )
                do {
                    try input.write(contentsOf: data)
                    timeoutTasks[requestID] = Task { [weak self] in
                        try? await Task.sleep(for: timeout)
                        guard !Task.isCancelled else { return }
                        await self?.timeoutRequest(requestID)
                    }
                } catch {
                    timeoutTasks.removeValue(forKey: requestID)?.cancel()
                    pending.removeValue(forKey: requestID)
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            Task { [weak self] in await self?.cancelRequest(requestID) }
        }
    }

    private func notify(method: String, params: NativeJSONValue) throws {
        guard !stopped, processID != nil else { throw NativePluginRuntimeError.processUnavailable }
        try input.write(contentsOf: encodedLine(.object([
            "jsonrpc": .string("2.0"),
            "method": .string(method),
            "params": params,
        ])))
    }

    private func encodedLine(_ value: NativeJSONValue) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    private func consume(_ data: Data) async {
        guard !stopped else { return }
        readBuffer.append(data)
        while let newline = readBuffer.firstIndex(of: 0x0A) {
            let line = readBuffer[..<newline]
            readBuffer.removeSubrange(...newline)
            guard !line.isEmpty else { continue }
            guard line.count <= maximumMessageBytes else {
                await stop(
                    with: NativePluginRuntimeError.invalidMCPResponse("Plugin MCP 响应超过大小限制"),
                    terminateProcess: true
                )
                return
            }
            let value: NativeJSONValue
            do {
                value = try JSONDecoder().decode(NativeJSONValue.self, from: Data(line))
            } catch {
                await stop(
                    with: NativePluginRuntimeError.invalidMCPResponse(
                        "Plugin MCP 返回了无法解析的 JSON 响应"
                    ),
                    terminateProcess: true
                )
                return
            }
            guard let object = value.jsonObject else { continue }
            if object["method"]?.jsonString == "notifications/tools/list_changed" {
                toolListChanged = true
                continue
            }
            if object["method"]?.jsonString == "notifications/progress",
               let params = object["params"]?.jsonObject,
               let token = params["progressToken"]?.jsonString,
               let request = pending.values.first(where: { $0.progressToken == token }),
               let onProgress = request.onProgress,
               let progress = params["progress"]?.jsonNumber {
                await onProgress(.init(
                    progress: progress,
                    total: params["total"]?.jsonNumber,
                    message: params["message"]?.jsonString
                ))
                continue
            }
            guard object["id"] != nil else { continue }
            guard let idNumber = object["id"]?.jsonNumber,
                  let id = Int(exactly: idNumber) else {
                await stop(
                    with: NativePluginRuntimeError.invalidMCPResponse(
                        "Plugin MCP 返回了无效的响应 ID"
                    ),
                    terminateProcess: true
                )
                return
            }
            guard let request = pending.removeValue(forKey: id) else { continue }
            timeoutTasks.removeValue(forKey: id)?.cancel()
            if let error = object["error"]?.jsonObject {
                let message = error["message"]?.jsonString ?? "Plugin MCP 调用失败"
                request.continuation.resume(throwing: NativePluginRuntimeError.mcpError(message))
            } else {
                request.continuation.resume(returning: object["result"] ?? .null)
            }
        }
        guard readBuffer.count <= maximumMessageBytes else {
            await stop(
                with: NativePluginRuntimeError.invalidMCPResponse("Plugin MCP 响应超过大小限制"),
                terminateProcess: true
            )
            return
        }
    }

    private func consumeError(_ data: Data) {
        guard !stopped, !data.isEmpty else { return }
        errorBuffer.append(data)
        if errorBuffer.count > maximumErrorBytes {
            errorBuffer.removeFirst(errorBuffer.count - maximumErrorBytes)
        }
    }

    private func timeoutRequest(_ requestID: Int) async {
        timeoutTasks.removeValue(forKey: requestID)
        guard let request = pending[requestID] else { return }
        if request.timeoutBehavior == .cancelRequest {
            pending.removeValue(forKey: requestID)
            sendCancellationNotification(requestID: requestID)
            request.continuation.resume(throwing: NativePluginRuntimeError.timeout)
            return
        }
        // stdio JSON-RPC has no portable way to interrupt an arbitrary plugin
        // call. Merely timing out the continuation leaves the child blocked
        // and every later request queues behind it. Treat a hard timeout as a
        // failed process session and terminate the child so it cannot leave a
        // task execution looking active for hours.
        logPluginDiagnostics(reason: "request \(requestID) timed out")
        await stop(with: NativePluginRuntimeError.timeout, terminateProcess: true)
    }

    private func cancelRequest(_ requestID: Int) async {
        guard let request = pending[requestID] else { return }
        timeoutTasks.removeValue(forKey: requestID)?.cancel()
        if request.timeoutBehavior == .cancelRequest {
            pending.removeValue(forKey: requestID)
            sendCancellationNotification(requestID: requestID)
            request.continuation.resume(throwing: NativePluginRuntimeError.cancelled)
            return
        }
        // MCP stdio does not provide a reliable, universally supported way to
        // interrupt one in-flight tools/call request. Removing only the Swift
        // continuation would leave the child blocked and make every later
        // request queue behind it. Cancellation therefore invalidates this
        // process session just like a hard timeout.
        await stop(with: NativePluginRuntimeError.cancelled, terminateProcess: true)
    }

    private func sendCancellationNotification(requestID: Int) {
        try? notify(
            method: "notifications/cancelled",
            params: .object(["requestId": .number(Double(requestID))])
        )
    }

    private func processEnded(processID: pid_t, exitCode: Int32) async {
        guard self.processID == processID else { return }
        self.processID = nil
        processExitSignal = nil
        processExitSource?.cancel()
        processExitSource = nil
        let diagnostic = Self.redactedErrorTail(errorBuffer)
        if exitCode != 0 {
            logPluginDiagnostics(reason: "process exited with code \(exitCode)")
        }
        await stop(with: NativePluginRuntimeError.processExited(
            exitCode,
            diagnostic.isEmpty ? nil : diagnostic
        ))
    }

    private func logPluginDiagnostics(reason: String) {
        let tail = Self.redactedErrorTail(errorBuffer)
        guard !tail.isEmpty else {
            Self.logger.error("Plugin MCP \(reason, privacy: .public); stderr was empty")
            return
        }
        Self.logger.error(
            "Plugin MCP \(reason, privacy: .public); redacted stderr tail: \(tail, privacy: .public)"
        )
    }

    private static func redactedErrorTail(_ data: Data) -> String {
        var value = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "[\\r\\n\\t]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "[\\x00-\\x1F\\x7F]", with: "", options: .regularExpression)
        let sensitivePatterns = [
            (
                "(?i)(authorization|password|passwd|secret|token|cookie)(\\s*[:=]\\s*)([^,; ]+)",
                "$1$2<redacted>"
            ),
            ("(?i)(bearer\\s+)[A-Za-z0-9._~+/=-]+", "$1<redacted>"),
        ]
        for (pattern, replacement) in sensitivePatterns {
            value = value.replacingOccurrences(
                of: pattern,
                with: replacement,
                options: .regularExpression
            )
        }
        return String(value.trimmingCharacters(in: .whitespacesAndNewlines).suffix(2_000))
    }

    private func stop(with error: any Error, terminateProcess: Bool = false) async {
        guard !stopped else {
            if let terminationEscalationTask {
                await terminationEscalationTask.value
            }
            return
        }
        stopped = true
        output.readabilityHandler = nil
        errorOutput.readabilityHandler = nil
        outputReaderTask?.cancel()
        errorReaderTask?.cancel()
        outputReaderTask = nil
        errorReaderTask = nil
        // Keep the process source alive until the child exits so its waitpid is
        // still delivered. Cancelling it here both leaked a zombie and removed
        // the only path that cleared processID during termination.
        if processID == nil {
            processExitSource?.cancel()
            processExitSource = nil
        }
        output.closeFile()
        errorOutput.closeFile()
        input.closeFile()
        let requests = pending.values
        pending.removeAll()
        let timers = timeoutTasks.values
        timeoutTasks.removeAll()
        for timer in timers { timer.cancel() }
        if terminateProcess, let processID {
            let exitSignal = processExitSignal
            let task = Task {
                await Self.terminateProcessGroup(processID, exitSignal: exitSignal)
            }
            terminationEscalationTask = task
            await task.value
            terminationEscalationTask = nil
        }
        for request in requests {
            request.continuation.resume(throwing: error)
        }
    }

    nonisolated private static func terminateProcessGroup(
        _ processID: pid_t,
        exitSignal: NativeProcessExitSignal?
    ) async {
        _ = chatos_signal_process_group(processID, SIGTERM)
        let exitCode = await exitSignal?.waitAsync(timeout: 2)
        if exitCode != nil, processGroupExists(processID) {
            // The leader exited but a descendant may still be cleaning up.
            try? await Task.sleep(for: .milliseconds(250))
        }
        if processGroupExists(processID) {
            _ = chatos_signal_process_group(processID, SIGKILL)
        }
        if exitCode == nil {
            _ = await exitSignal?.waitAsync(timeout: 2)
        }

        let deadline = ContinuousClock.now + .seconds(1)
        while processGroupExists(processID), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if processGroupExists(processID) {
            Self.logger.error(
                "Plugin MCP process group did not exit after SIGKILL: \(processID, privacy: .public)"
            )
        }
    }

    nonisolated private static func processGroupExists(_ processID: pid_t) -> Bool {
        guard Darwin.kill(-processID, 0) != 0 else { return true }
        return errno != ESRCH
    }

    private static func withCStringArray<Result>(
        _ values: [String],
        _ body: ([UnsafeMutablePointer<CChar>?]) throws -> Result
    ) rethrows -> Result {
        let pointers = values.map { strdup($0) }
        defer { pointers.forEach { free($0) } }
        return try body(pointers + [nil])
    }
}

enum NativePluginRuntimeError: LocalizedError {
    case invalidRequest(String)
    case invalidManifest(String)
    case permissionDenied(String)
    case invalidMCPResponse(String)
    case mcpError(String)
    case sessionNotFound
    case processUnavailable
    case processExited(Int32, String?)
    case timeout
    case cancelled

    var errorDescription: String? {
        switch self {
        case let .invalidRequest(message), let .invalidManifest(message),
             let .permissionDenied(message), let .invalidMCPResponse(message),
             let .mcpError(message): message
        case .sessionNotFound: "Plugin 本机会话不存在或已经结束"
        case .processUnavailable: "Plugin MCP 进程不可用"
        case let .processExited(code, detail):
            detail.map { "Plugin MCP 进程已退出（\(code)）：\($0)" }
                ?? "Plugin MCP 进程已退出（\(code)）"
        case .timeout: "Plugin MCP 调用超时"
        case .cancelled: "Plugin MCP 调用已取消"
        }
    }
}

extension NativeJSONValue {
    var jsonObject: [String: NativeJSONValue]? {
        guard case let .object(value) = self else { return nil }
        return value
    }

    var jsonArray: [NativeJSONValue]? {
        guard case let .array(value) = self else { return nil }
        return value
    }

    var jsonString: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }

    var jsonNumber: Double? {
        guard case let .number(value) = self else { return nil }
        return value
    }

    var jsonBool: Bool? {
        guard case let .bool(value) = self else { return nil }
        return value
    }
}
