import ChatOSCore
import ChatOSProcessRuntime
import Darwin
import Foundation
import OSLog

final class ManagedLocalAgentHostProcess: @unchecked Sendable {
    private static let logger = Logger(
        subsystem: "com.chatos.swift-client",
        category: "LocalAgentHost"
    )
    let identity = UUID()
    let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private let errors: FileHandle
    private let startupTimeoutMilliseconds: Int
    private let requestTimeoutMilliseconds: Int
    private let writeQueue = DispatchQueue(
        label: "com.chatos.swift.local-agent-host-writer",
        qos: .userInitiated
    )
    private let readQueue = DispatchQueue(
        label: "com.chatos.swift.local-agent-host-reader",
        qos: .userInitiated
    )
    private let transportLock = NSLock()
    private var pendingResponses: [String: PendingResponse] = [:]
    private var transportClosed = false
    private var resourcesClosed = false

    private struct PendingResponse {
        let continuation: CheckedContinuation<Data, Error>
        let timeoutWorkItem: DispatchWorkItem
    }

    private init(
        process: Process,
        input: FileHandle,
        output: FileHandle,
        errors: FileHandle,
        startupTimeoutMilliseconds: Int,
        requestTimeoutMilliseconds: Int
    ) {
        self.process = process
        self.input = input
        self.output = output
        self.errors = errors
        self.startupTimeoutMilliseconds = startupTimeoutMilliseconds
        self.requestTimeoutMilliseconds = requestTimeoutMilliseconds
    }

    static func launch(
        configuration: NativeLocalAgentHostConfiguration,
        ownerUserID: String,
        credentialEnvironment: [String: String],
        workersEnabled: Bool
    ) throws -> ManagedLocalAgentHostProcess {
        let executable = configuration.executableURL.standardizedFileURL
        let values = try executable.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .isExecutableKey,
        ])
        guard executable.isFileURL,
              values.isRegularFile == true,
              values.isSymbolicLink != true,
              values.isExecutable == true else {
            throw NativeLocalAgentHostError.invalidConfiguration(
                "Local Agent Host executable is unavailable."
            )
        }
        let database = configuration.databaseURL.standardizedFileURL
        guard database.isFileURL else {
            throw NativeLocalAgentHostError.invalidConfiguration(
                "Local Agent Host database must be a local file."
            )
        }
        try FileManager.default.createDirectory(
            at: database.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        try validateMemoryConfiguration(configuration)
        guard NativeLocalAgentConcurrencyPolicy.validated(
            configuration.maximumConcurrentWorkItems
        ) != nil,
              (1...configuration.maximumConcurrentWorkItems).contains(
                configuration.initialConcurrentWorkItems
              ) else {
            throw NativeLocalAgentHostError.invalidConfiguration(
                "Local Agent Host concurrency is outside the supported range."
            )
        }
        guard (1...300_000).contains(configuration.requestTimeoutMilliseconds) else {
            throw NativeLocalAgentHostError.invalidConfiguration(
                "Local Agent Host request timeout must be between 1 and 300000 milliseconds."
            )
        }

        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = executable
        process.currentDirectoryURL = executable.deletingLastPathComponent()
        process.arguments = arguments(
            configuration: configuration,
            database: database,
            ownerUserID: ownerUserID,
            workersEnabled: workersEnabled
        )
        process.environment = safeEnvironment(credentialEnvironment: credentialEnvironment)
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        NativeProcessPipeReader.install(
            on: errorPipe.fileHandleForReading,
            onData: { data in
                let message = String(decoding: data.prefix(4_096), as: UTF8.self)
                    .replacingOccurrences(
                        of: "[\\r\\n\\t]+",
                        with: " ",
                        options: .regularExpression
                    )
                guard !message.isEmpty else { return }
                Self.logger.error("Local Agent Host stderr: \(message, privacy: .public)")
            }
        )
        do {
            try process.run()
        } catch {
            errorPipe.fileHandleForReading.readabilityHandler = nil
            throw NativeLocalAgentHostError.launchFailed(error.localizedDescription)
        }

        let managed = ManagedLocalAgentHostProcess(
            process: process,
            input: inputPipe.fileHandleForWriting,
            output: outputPipe.fileHandleForReading,
            errors: errorPipe.fileHandleForReading,
            startupTimeoutMilliseconds: Self.timeoutMilliseconds(
                configuration.startupTimeout
            ),
            requestTimeoutMilliseconds: configuration.requestTimeoutMilliseconds
        )
        do {
            try managed.prepareTransport()
        } catch {
            managed.terminate()
            throw error
        }
        let watchdog = Task.detached { [managed] in
            try? await Task.sleep(for: configuration.startupTimeout)
            guard !Task.isCancelled, managed.process.isRunning else { return }
            managed.process.terminate()
        }
        defer { watchdog.cancel() }
        do {
            try managed.verifyHealth()
            managed.startResponseReader()
            return managed
        } catch {
            managed.terminate()
            throw error
        }
    }

    func terminate() {
        process.terminationHandler = nil
        closeResources()
        if process.isRunning {
            process.terminate()
        }
    }

    /// Stops the child and waits for the operating system to release process-owned resources.
    ///
    /// In particular, the Local Agent Host owns an advisory lock beside its SQLite database.
    /// Starting its replacement immediately after `Process.terminate()` can race that lock and
    /// make the replacement fail with `WouldBlock`. This method runs only from a detached
    /// lifecycle transition, so the short bounded wait never blocks the main actor.
    func terminateAndWait() {
        let processIdentifier = process.processIdentifier
        terminate()
        let gracefulDeadline = ContinuousClock.now.advanced(by: .milliseconds(100))
        while process.isRunning, ContinuousClock.now < gracefulDeadline {
            usleep(10_000)
        }
        if process.isRunning {
            _ = kill(processIdentifier, SIGKILL)
        }
        // `Process.waitUntilExit()` can wait forever if Foundation's termination observer races a
        // concurrent test or shutdown path. Reap non-blockingly instead, with a hard deadline. An
        // ECHILD result means Foundation already reaped the child and is equally terminal.
        let forcedDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < forcedDeadline {
            var exitCode: Int32 = 0
            var didExit: Int32 = 0
            let result = chatos_try_reap_process(processIdentifier, &exitCode, &didExit)
            if didExit == 1 || result == ESRCH || !process.isRunning { return }
            usleep(10_000)
        }
        Self.logger.error(
            "Timed out waiting for Local Agent Host process \(processIdentifier, privacy: .public) to exit"
        )
    }

    func installTerminationHandler(
        _ handler: @escaping @Sendable (UUID, Int32) -> Void
    ) {
        let identity = identity
        let processIdentifier = process.processIdentifier
        process.terminationHandler = { _ in
            handler(identity, processIdentifier)
        }
    }

    func closeAfterExit() {
        process.terminationHandler = nil
        closeResources()
    }

    private func closeResources() {
        failTransport(with: NativeLocalAgentHostError.notRunning)
        transportLock.lock()
        guard !resourcesClosed else {
            transportLock.unlock()
            return
        }
        resourcesClosed = true
        transportLock.unlock()
        errors.readabilityHandler = nil
        try? input.close()
        try? output.close()
        try? errors.close()
    }

    private func prepareTransport() throws {
        try Self.setNonBlocking(input.fileDescriptor)
        try Self.setNonBlocking(output.fileDescriptor)
        guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw NativeLocalAgentHostError.launchFailed(
                "Local Agent Host input pipe could not be configured."
            )
        }
    }

    private static func setNonBlocking(_ fileDescriptor: Int32) throws {
        let flags = fcntl(fileDescriptor, F_GETFL)
        guard flags != -1,
              fcntl(fileDescriptor, F_SETFL, flags | O_NONBLOCK) != -1 else {
            throw NativeLocalAgentHostError.launchFailed(
                "Local Agent Host pipe could not be configured."
            )
        }
    }

    private func verifyHealth() throws {
        let commandID = "native-health-\(UUID().uuidString.lowercased())"
        let request = NativeLocalAgentHealthRequest(
            protocolVersion: NativeLocalAgentHostProtocol.version,
            commandId: commandID,
            command: .init(type: "health")
        )
        let payload = try roundTrip(
            try JSONEncoder.localAgent.encode(request),
            timeoutMilliseconds: startupTimeoutMilliseconds
        )
        let response = try JSONDecoder.localAgent.decode(
            NativeLocalAgentHealthResponse.self,
            from: payload
        )
        guard response.protocolVersion == NativeLocalAgentHostProtocol.version,
              response.commandId == commandID else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        guard response.ok else {
            throw NativeLocalAgentHostError.hostError(
                code: response.error?.code ?? "health_failed",
                message: response.error?.message ?? "Local Agent Host health check failed.",
                retryable: response.error?.retryable ?? false
            )
        }
        guard response.result?.type == "health",
              response.result?.storageReady == true,
              response.result?.maxFrameBytes == LocalAgentHostFrameCodec.maximumFrameBytes,
              response.result?.maxMessageBytes == LocalAgentHostFrameCodec.maximumMessageBytes,
              response.result?.scheduler.isValid == true else {
            throw NativeLocalAgentHostError.invalidResponse
        }
    }

    func respondsToHealthCheck(timeoutMilliseconds: Int) async -> Bool {
        let commandID = "native-health-\(UUID().uuidString.lowercased())"
        let request = NativeLocalAgentHealthRequest(
            protocolVersion: NativeLocalAgentHostProtocol.version,
            commandId: commandID,
            command: .init(type: "health")
        )
        do {
            let payload = try await roundTripAsync(
                try JSONEncoder.localAgent.encode(request),
                timeoutMilliseconds: timeoutMilliseconds
            )
            let response = try JSONDecoder.localAgent.decode(
                NativeLocalAgentHealthResponse.self,
                from: payload
            )
            return response.protocolVersion == NativeLocalAgentHostProtocol.version
                && response.commandId == commandID
                && response.ok
                && response.result?.type == "health"
                && response.result?.storageReady == true
                && response.result?.maxFrameBytes == LocalAgentHostFrameCodec.maximumFrameBytes
                && response.result?.maxMessageBytes == LocalAgentHostFrameCodec.maximumMessageBytes
                && response.result?.scheduler.isValid == true
        } catch {
            return false
        }
    }

    func resourceSnapshot(
        timeoutMilliseconds: Int
    ) async throws -> NativeLocalAgentHostResourceSnapshot {
        let commandID = "native-health-\(UUID().uuidString.lowercased())"
        let request = NativeLocalAgentHealthRequest(
            protocolVersion: NativeLocalAgentHostProtocol.version,
            commandId: commandID,
            command: .init(type: "health")
        )
        let payload = try await roundTripAsync(
            try JSONEncoder.localAgent.encode(request),
            timeoutMilliseconds: timeoutMilliseconds
        )
        let response = try JSONDecoder.localAgent.decode(
            NativeLocalAgentHealthResponse.self,
            from: payload
        )
        guard response.protocolVersion == NativeLocalAgentHostProtocol.version,
              response.commandId == commandID,
              response.ok,
              let scheduler = response.result?.scheduler,
              scheduler.isValid else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        return .init(
            maximumConcurrentWorkItems: scheduler.maximumConcurrentWorkItems,
            targetConcurrentWorkItems: scheduler.targetConcurrentWorkItems,
            effectiveMaximumConcurrentWorkItems:
                scheduler.effectiveMaximumConcurrentWorkItems,
            pressureLevel: scheduler.pressureLevel,
            activeWorkItems: scheduler.activeWorkItems,
            idleWorkers: scheduler.idleWorkers,
            queuedReadyWorkItems: scheduler.queuedReadyWorkItems,
            acceptingNewWork: scheduler.acceptingNewWork,
            activeMemorySyncItems: scheduler.activeMemorySyncItems,
            admissionInFlightWorkItems: scheduler.admissionInFlightWorkItems
        )
    }

    func updateSchedulerPressure(
        _ pressureLevel: NativeLocalAgentHostPressureLevel,
        targetConcurrentWorkItems: Int,
        timeoutMilliseconds: Int
    ) async throws {
        let commandID = "native-pressure-\(UUID().uuidString.lowercased())"
        let request = NativeLocalAgentSchedulerPressureRequest(
            protocolVersion: NativeLocalAgentHostProtocol.version,
            commandId: commandID,
            command: .init(
                type: "set_scheduler_pressure",
                pressureLevel: pressureLevel,
                targetConcurrentWorkItems: targetConcurrentWorkItems
            )
        )
        let payload = try await roundTripAsync(
            try JSONEncoder.localAgent.encode(request),
            timeoutMilliseconds: timeoutMilliseconds
        )
        let response = try JSONDecoder.localAgent.decode(
            NativeLocalAgentSchedulerPressureResponse.self,
            from: payload
        )
        guard response.protocolVersion == NativeLocalAgentHostProtocol.version,
              response.commandId == commandID,
              response.ok,
              response.result?.type == "scheduler_pressure_updated",
              response.result?.pressureLevel == pressureLevel,
              response.result?.targetConcurrentWorkItems == targetConcurrentWorkItems,
              let effective = response.result?.effectiveMaximumConcurrentWorkItems,
              NativeLocalAgentConcurrencyPolicy.validated(effective) != nil else {
            throw NativeLocalAgentHostError.invalidResponse
        }
    }

    func setSchedulerAdmission(
        acceptingNewWork: Bool,
        timeoutMilliseconds: Int
    ) async throws {
        let commandID = "native-admission-\(UUID().uuidString.lowercased())"
        let request = NativeLocalAgentSchedulerAdmissionRequest(
            protocolVersion: NativeLocalAgentHostProtocol.version,
            commandId: commandID,
            command: .init(
                type: "set_scheduler_admission",
                acceptingNewWork: acceptingNewWork
            )
        )
        let payload = try await roundTripAsync(
            try JSONEncoder.localAgent.encode(request),
            timeoutMilliseconds: timeoutMilliseconds
        )
        let response = try JSONDecoder.localAgent.decode(
            NativeLocalAgentSchedulerAdmissionResponse.self,
            from: payload
        )
        guard response.protocolVersion == NativeLocalAgentHostProtocol.version,
              response.commandId == commandID,
              response.ok,
              response.result?.type == "scheduler_admission_updated",
              response.result?.acceptingNewWork == acceptingNewWork else {
            throw NativeLocalAgentHostError.invalidResponse
        }
    }

    func roundTrip(
        _ payload: Data,
        timeoutMilliseconds: Int? = nil
    ) throws -> Data {
        guard LocalAgentHostFrameCodec.isValidMessage(payload) else {
            throw NativeLocalAgentHostError.messageTooLarge
        }
        let deadline = LocalAgentHostFrameCodec.deadline(
            timeoutMilliseconds: timeoutMilliseconds ?? requestTimeoutMilliseconds
        )
        try LocalAgentHostFrameCodec.write(payload, to: input, deadline: deadline)
        return try LocalAgentHostFrameCodec.read(from: output, deadline: deadline)
    }

    func roundTripAsync(
        _ payload: Data,
        timeoutMilliseconds: Int? = nil
    ) async throws -> Data {
        guard LocalAgentHostFrameCodec.isValidMessage(payload) else {
            throw NativeLocalAgentHostError.messageTooLarge
        }
        let commandID = try Self.commandID(in: payload)
        let timeout = timeoutMilliseconds ?? requestTimeoutMilliseconds
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                register(
                    continuation: continuation,
                    commandID: commandID,
                    payload: payload,
                    timeoutMilliseconds: timeout
                )
                if Task.isCancelled {
                    cancelPendingResponse(commandID: commandID)
                }
            }
        } onCancel: { [self] in
            cancelPendingResponse(commandID: commandID)
        }
    }

    private static func commandID(in payload: Data) throws -> String {
        guard let envelope = try JSONSerialization.jsonObject(with: payload)
                as? [String: Any],
              let commandID = envelope["command_id"] as? String,
              !commandID.isEmpty else {
            throw NativeLocalAgentHostError.invalidCommand
        }
        return commandID
    }

    private func register(
        continuation: CheckedContinuation<Data, Error>,
        commandID: String,
        payload: Data,
        timeoutMilliseconds: Int
    ) {
        let timeoutWorkItem = DispatchWorkItem { [weak self] in
            self?.failPendingResponse(
                commandID: commandID,
                error: NativeLocalAgentHostError.requestTimedOut
            )
        }
        transportLock.lock()
        if transportClosed {
            transportLock.unlock()
            continuation.resume(throwing: NativeLocalAgentHostError.notRunning)
            return
        }
        guard pendingResponses[commandID] == nil else {
            transportLock.unlock()
            continuation.resume(throwing: NativeLocalAgentHostError.invalidCommand)
            return
        }
        pendingResponses[commandID] = PendingResponse(
            continuation: continuation,
            timeoutWorkItem: timeoutWorkItem
        )
        transportLock.unlock()

        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + .milliseconds(timeoutMilliseconds),
            execute: timeoutWorkItem
        )
        writeQueue.async { [weak self] in
            guard let self, self.isPending(commandID: commandID) else { return }
            do {
                try LocalAgentHostFrameCodec.write(
                    payload,
                    to: self.input,
                    deadline: LocalAgentHostFrameCodec.deadline(
                        timeoutMilliseconds: timeoutMilliseconds
                    )
                )
            } catch {
                self.failTransport(with: error)
            }
        }
    }

    private func startResponseReader() {
        readQueue.async { [weak self] in
            self?.readResponses()
        }
    }

    private func readResponses() {
        while !isTransportClosed {
            do {
                // This queue executes one long-lived work item, so libdispatch's
                // work-item autorelease pool never drains while the Host remains
                // connected. JSONSerialization can autorelease the complete
                // response object graph when extracting the command ID. Large
                // task/tool responses would therefore accumulate for the whole
                // app session and eventually starve unrelated UI such as capture.
                // Give every frame its own pool while allowing the returned Data
                // to be retained by the resumed continuation.
                try autoreleasepool {
                    let response = try LocalAgentHostFrameCodec.read(
                        from: output,
                        deadline: UInt64.max,
                        shouldCancel: { [weak self] in
                            self?.isTransportClosed ?? true
                        }
                    )
                    let commandID = try Self.commandID(in: response)
                    completePendingResponse(commandID: commandID, response: response)
                }
            } catch {
                failTransport(with: error)
                return
            }
        }
    }

    private var isTransportClosed: Bool {
        transportLock.lock()
        defer { transportLock.unlock() }
        return transportClosed
    }

    private func isPending(commandID: String) -> Bool {
        transportLock.lock()
        defer { transportLock.unlock() }
        return pendingResponses[commandID] != nil && !transportClosed
    }

    private func completePendingResponse(commandID: String, response: Data) {
        transportLock.lock()
        let pending = pendingResponses.removeValue(forKey: commandID)
        transportLock.unlock()
        pending?.timeoutWorkItem.cancel()
        pending?.continuation.resume(returning: response)
    }

    private func cancelPendingResponse(commandID: String) {
        failPendingResponse(commandID: commandID, error: CancellationError())
    }

    private func failPendingResponse(commandID: String, error: Error) {
        transportLock.lock()
        let pending = pendingResponses.removeValue(forKey: commandID)
        transportLock.unlock()
        pending?.timeoutWorkItem.cancel()
        pending?.continuation.resume(throwing: error)
    }

    private func failTransport(with error: Error) {
        transportLock.lock()
        guard !transportClosed else {
            transportLock.unlock()
            return
        }
        transportClosed = true
        let pending = Array(pendingResponses.values)
        pendingResponses.removeAll(keepingCapacity: false)
        transportLock.unlock()
        for response in pending {
            response.timeoutWorkItem.cancel()
            response.continuation.resume(throwing: error)
        }
    }

    private static func timeoutMilliseconds(_ duration: Duration) -> Int {
        let components = duration.components
        guard components.seconds >= 0, components.attoseconds >= 0 else { return 1 }
        let maximumSeconds = Int64(Int.max / 1_000)
        guard components.seconds <= maximumSeconds else { return Int.max }
        let wholeMilliseconds = Int(components.seconds) * 1_000
        let attosecondsPerMillisecond: Int64 = 1_000_000_000_000_000
        let fractionalMilliseconds = Int(
            components.attoseconds / attosecondsPerMillisecond
        ) + (components.attoseconds % attosecondsPerMillisecond == 0 ? 0 : 1)
        return max(1, wholeMilliseconds + fractionalMilliseconds)
    }

    static func arguments(
        configuration: NativeLocalAgentHostConfiguration,
        database: URL,
        ownerUserID: String,
        workersEnabled: Bool = true
    ) -> [String] {
        var arguments = [
            "--database", database.path,
            "--owner-user-id", ownerUserID,
            "--max-concurrent-work-items", String(configuration.maximumConcurrentWorkItems),
            "--initial-concurrent-work-items", String(configuration.initialConcurrentWorkItems),
        ]
        if let baseURL = configuration.memoryBaseURL,
           let sourceID = configuration.memorySourceID {
            arguments += [
                "--memory-base-url", baseURL.absoluteString,
                "--memory-source-id", sourceID,
                "--memory-timeout-ms", String(configuration.memoryTimeoutMilliseconds),
            ]
        }
        arguments += configuration.readOnlyToolNames.sorted().flatMap {
            ["--read-only-tool", $0]
        }
        arguments += configuration.approvalExemptToolNames.sorted().flatMap {
            ["--approval-exempt-tool", $0]
        }
        if configuration.isolatedProjectTerminals {
            arguments.append("--isolated-project-terminals")
        }
        if !workersEnabled {
            arguments.append("--disable-workers")
        }
        arguments.append("--stdio")
        return arguments
    }

    private static func validateMemoryConfiguration(
        _ configuration: NativeLocalAgentHostConfiguration
    ) throws {
        guard configuration.memoryBaseURL != nil || configuration.memorySourceID == nil else {
            throw NativeLocalAgentHostError.invalidConfiguration(
                "Local Agent Host Memory base URL and source ID must be configured together."
            )
        }
        guard configuration.memoryBaseURL == nil || configuration.memorySourceID != nil else {
            throw NativeLocalAgentHostError.invalidConfiguration(
                "Local Agent Host Memory base URL and source ID must be configured together."
            )
        }
        guard let baseURL = configuration.memoryBaseURL,
              let sourceID = configuration.memorySourceID else { return }
        guard ["http", "https"].contains(baseURL.scheme?.lowercased() ?? ""),
              baseURL.host != nil,
              baseURL.user == nil,
              baseURL.password == nil,
              baseURL.query == nil,
              baseURL.fragment == nil,
              !sourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              sourceID.count <= 128,
              !sourceID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              (1...300_000).contains(configuration.memoryTimeoutMilliseconds) else {
            throw NativeLocalAgentHostError.invalidConfiguration(
                "Local Agent Host Memory configuration is invalid."
            )
        }
    }

    static func safeEnvironment(
        credentialEnvironment: [String: String]
    ) -> [String: String] {
        let allowed = ["HOME", "LANG", "LC_ALL", "PATH", "SHELL", "TMPDIR", "USER"]
        let source = ProcessInfo.processInfo.environment
        var environment = Dictionary(uniqueKeysWithValues: allowed.compactMap { key in
            source[key].map { (key, $0) }
        })
        environment.merge(credentialEnvironment) { _, credential in credential }
        return environment
    }
}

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

struct NativeLocalAgentHealthRequest: Codable, Equatable {
    let protocolVersion: Int
    let commandId: String
    let command: NativeLocalAgentHealthCommand
}

struct NativeLocalAgentHealthCommand: Codable, Equatable {
    let type: String
}

struct NativeLocalAgentHealthResponse: Codable, Equatable {
    let protocolVersion: Int
    let commandId: String
    let ok: Bool
    let result: NativeLocalAgentHealthResult?
    let error: NativeLocalAgentHealthError?
}

struct NativeLocalAgentHealthResult: Codable, Equatable {
    let type: String
    let service: String
    let storageReady: Bool
    let recoveredClaims: UInt64
    let maxFrameBytes: Int
    let maxMessageBytes: Int
    let scheduler: NativeLocalAgentHealthScheduler
}

struct NativeLocalAgentHealthScheduler: Codable, Equatable {
    let maximumConcurrentWorkItems: Int
    let targetConcurrentWorkItems: Int
    let effectiveMaximumConcurrentWorkItems: Int
    let pressureLevel: NativeLocalAgentHostPressureLevel
    let activeWorkItems: Int
    let idleWorkers: Int
    let queuedReadyWorkItems: Int
    let acceptingNewWork: Bool
    let activeMemorySyncItems: Int
    let admissionInFlightWorkItems: Int

    private enum CodingKeys: String, CodingKey {
        case maximumConcurrentWorkItems
        case targetConcurrentWorkItems
        case effectiveMaximumConcurrentWorkItems
        case pressureLevel
        case activeWorkItems
        case idleWorkers
        case queuedReadyWorkItems
        case acceptingNewWork
        case activeMemorySyncItems
        case admissionInFlightWorkItems
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        maximumConcurrentWorkItems = try container.decode(
            Int.self,
            forKey: .maximumConcurrentWorkItems
        )
        targetConcurrentWorkItems = try container.decode(
            Int.self,
            forKey: .targetConcurrentWorkItems
        )
        effectiveMaximumConcurrentWorkItems = try container.decode(
            Int.self,
            forKey: .effectiveMaximumConcurrentWorkItems
        )
        pressureLevel = try container.decode(
            NativeLocalAgentHostPressureLevel.self,
            forKey: .pressureLevel
        )
        activeWorkItems = try container.decode(Int.self, forKey: .activeWorkItems)
        idleWorkers = try container.decode(Int.self, forKey: .idleWorkers)
        queuedReadyWorkItems = try container.decode(Int.self, forKey: .queuedReadyWorkItems)
        acceptingNewWork = try container.decodeIfPresent(
            Bool.self,
            forKey: .acceptingNewWork
        ) ?? true
        activeMemorySyncItems = try container.decodeIfPresent(
            Int.self,
            forKey: .activeMemorySyncItems
        ) ?? 0
        admissionInFlightWorkItems = try container.decodeIfPresent(
            Int.self,
            forKey: .admissionInFlightWorkItems
        ) ?? 0
    }

    var isValid: Bool {
        NativeLocalAgentConcurrencyPolicy.validated(maximumConcurrentWorkItems) != nil
            && (1...maximumConcurrentWorkItems).contains(targetConcurrentWorkItems)
            && (1...maximumConcurrentWorkItems).contains(
                effectiveMaximumConcurrentWorkItems
            )
            && (0...maximumConcurrentWorkItems).contains(activeWorkItems)
            && (0...maximumConcurrentWorkItems).contains(idleWorkers)
            && queuedReadyWorkItems >= 0
            && (0...1).contains(activeMemorySyncItems)
            && (0...maximumConcurrentWorkItems).contains(admissionInFlightWorkItems)
            && activeWorkItems + idleWorkers == maximumConcurrentWorkItems
    }
}

private struct NativeLocalAgentSchedulerPressureRequest: Codable {
    let protocolVersion: Int
    let commandId: String
    let command: NativeLocalAgentSchedulerPressureCommand
}

private struct NativeLocalAgentSchedulerPressureCommand: Codable {
    let type: String
    let pressureLevel: NativeLocalAgentHostPressureLevel
    let targetConcurrentWorkItems: Int
}

private struct NativeLocalAgentSchedulerPressureResponse: Codable {
    let protocolVersion: Int
    let commandId: String
    let ok: Bool
    let result: NativeLocalAgentSchedulerPressureResult?
}

private struct NativeLocalAgentSchedulerPressureResult: Codable {
    let type: String
    let pressureLevel: NativeLocalAgentHostPressureLevel
    let targetConcurrentWorkItems: Int
    let effectiveMaximumConcurrentWorkItems: Int
}

private struct NativeLocalAgentSchedulerAdmissionRequest: Codable {
    let protocolVersion: Int
    let commandId: String
    let command: NativeLocalAgentSchedulerAdmissionCommand
}

private struct NativeLocalAgentSchedulerAdmissionCommand: Codable {
    let type: String
    let acceptingNewWork: Bool
}

private struct NativeLocalAgentSchedulerAdmissionResponse: Codable {
    let protocolVersion: Int
    let commandId: String
    let ok: Bool
    let result: NativeLocalAgentSchedulerAdmissionResult?
}

private struct NativeLocalAgentSchedulerAdmissionResult: Codable {
    let type: String
    let acceptingNewWork: Bool
}

struct NativeLocalAgentHealthError: Codable, Equatable {
    let code: String
    let message: String
    let retryable: Bool
}
