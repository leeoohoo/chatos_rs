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
            workersEnabled: workersEnabled,
            summaryModel: credentialEnvironment["CHATOS_DEVICE_SUMMARY_MODEL"]
        )
        process.environment = safeEnvironment(
            credentialEnvironment: credentialEnvironment, deviceMemory: configuration.deviceMemory
        )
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
        workersEnabled: Bool = true,
        summaryModel: String? = nil
    ) -> [String] {
        var arguments = [
            "--database", database.path,
            "--owner-user-id", ownerUserID,
            "--max-concurrent-work-items", String(configuration.maximumConcurrentWorkItems),
            "--initial-concurrent-work-items", String(configuration.initialConcurrentWorkItems),
        ]
        if configuration.deviceMemory, let sourceID = configuration.memorySourceID {
            arguments += ["--memory-local", "--memory-source-id", sourceID]
            if workersEnabled, let summaryModel {
                arguments += ["--memory-summary-model", summaryModel]
            }
        } else if let baseURL = configuration.memoryBaseURL,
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
        if configuration.deviceMemory {
            guard configuration.memoryBaseURL == nil, let source = configuration.memorySourceID,
                  !source.isEmpty, source.count <= 128,
                  source == source.trimmingCharacters(in: .whitespacesAndNewlines),
                  !source.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else {
                throw NativeLocalAgentHostError.invalidConfiguration("Invalid device memory source.")
            }
            return
        }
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
        credentialEnvironment: [String: String], deviceMemory: Bool = false
    ) -> [String: String] {
        let allowed = ["HOME", "LANG", "LC_ALL", "PATH", "SHELL", "TMPDIR", "USER"]
        let source = ProcessInfo.processInfo.environment
        var environment = Dictionary(uniqueKeysWithValues: allowed.compactMap { key in
            source[key].map { (key, $0) }
        })
        environment.merge(credentialEnvironment) { _, credential in credential }
        environment.removeValue(forKey: "CHATOS_DEVICE_SUMMARY_MODEL")
        if deviceMemory { environment.removeValue(forKey: "CHATOS_MEMORY_ACCESS_TOKEN") }
        return environment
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
