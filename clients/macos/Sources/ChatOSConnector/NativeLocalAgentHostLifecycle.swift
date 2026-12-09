import ChatOSCore
import ChatOSWorkerRuntime
import CryptoKit
import Darwin
import Foundation

public extension Notification.Name {
    static let nativeLocalAgentHostDidExit = Notification.Name(
        "com.chatos.swift.local-agent-host-did-exit"
    )
    static let nativeLocalAgentHostRecoveryRequested = Notification.Name(
        "com.chatos.swift.local-agent-host-recovery-requested"
    )
}

enum NativeLocalAgentHostProtocol {
    static let version = 53
}

public enum NativeLocalAgentHostPressureLevel: String, Codable, Sendable, Comparable {
    case normal
    case elevated
    case serious
    case critical

    public static func < (lhs: Self, rhs: Self) -> Bool {
        let order: [Self] = [.normal, .elevated, .serious, .critical]
        return order.firstIndex(of: lhs)! < order.firstIndex(of: rhs)!
    }

    init(_ level: ClientMachinePressureLevel) {
        switch level {
        case .normal: self = .normal
        case .elevated: self = .elevated
        case .serious: self = .serious
        case .critical: self = .critical
        }
    }
}

public struct NativeLocalAgentHostResourceSnapshot: Sendable, Equatable {
    public let maximumConcurrentWorkItems: Int
    public let targetConcurrentWorkItems: Int
    public let effectiveMaximumConcurrentWorkItems: Int
    public let pressureLevel: NativeLocalAgentHostPressureLevel
    public let activeWorkItems: Int
    public let idleWorkers: Int
    public let queuedReadyWorkItems: Int
    public let acceptingNewWork: Bool
    public let activeMemorySyncItems: Int
    public let admissionInFlightWorkItems: Int

    public init(
        maximumConcurrentWorkItems: Int,
        targetConcurrentWorkItems: Int? = nil,
        effectiveMaximumConcurrentWorkItems: Int,
        pressureLevel: NativeLocalAgentHostPressureLevel,
        activeWorkItems: Int,
        idleWorkers: Int,
        queuedReadyWorkItems: Int,
        acceptingNewWork: Bool = true,
        activeMemorySyncItems: Int = 0,
        admissionInFlightWorkItems: Int = 0
    ) {
        self.maximumConcurrentWorkItems = maximumConcurrentWorkItems
        self.targetConcurrentWorkItems = targetConcurrentWorkItems
            ?? effectiveMaximumConcurrentWorkItems
        self.effectiveMaximumConcurrentWorkItems = effectiveMaximumConcurrentWorkItems
        self.pressureLevel = pressureLevel
        self.activeWorkItems = activeWorkItems
        self.idleWorkers = idleWorkers
        self.queuedReadyWorkItems = queuedReadyWorkItems
        self.acceptingNewWork = acceptingNewWork
        self.activeMemorySyncItems = activeMemorySyncItems
        self.admissionInFlightWorkItems = admissionInFlightWorkItems
    }
}

public enum NativeLocalAgentConcurrencyPolicy {
    public static let minimum = 1
    public static let maximum = 16

    public static var adaptiveDefault: Int {
        NativeClientResourceBudgetPolicy.adaptiveDefault.localAgentHostWorkItems
    }

    public static func validated(_ value: Int) -> Int? {
        (minimum...maximum).contains(value) ? value : nil
    }
}

/// The machine-level logical-job budget split between the Rust Host reservation and the App-owned
/// pool. Swift Agent Runs consume the App share directly; Media and Code Read workers borrow its
/// otherwise idle weighted units through `ClientMachineResourceGovernor`.
public struct NativeClientResourceBudget: Sendable, Equatable {
    public let totalLogicalJobs: Int
    public let localAgentHostWorkItems: Int
    public let swiftAgentRuns: Int
    public let allowsDynamicBorrowing: Bool

    public init(
        totalLogicalJobs: Int,
        localAgentHostWorkItems: Int,
        allowsDynamicBorrowing: Bool = true
    ) {
        precondition(totalLogicalJobs >= 2)
        precondition((1..<totalLogicalJobs).contains(localAgentHostWorkItems))
        self.totalLogicalJobs = totalLogicalJobs
        self.localAgentHostWorkItems = localAgentHostWorkItems
        self.swiftAgentRuns = totalLogicalJobs - localAgentHostWorkItems
        self.allowsDynamicBorrowing = allowsDynamicBorrowing
    }

    public var maximumLocalAgentHostWorkItems: Int {
        allowsDynamicBorrowing ? totalLogicalJobs - 1 : localAgentHostWorkItems
    }

    public var maximumSwiftAgentRuns: Int {
        allowsDynamicBorrowing ? totalLogicalJobs - 1 : swiftAgentRuns
    }
}

public enum NativeClientResourceBudgetPolicy {
    public static let minimumTotalLogicalJobs = 2
    public static let maximumTotalLogicalJobs = 16
    public static let reservedApplicationMemoryBytes: UInt64 = 2 * 1_024 * 1_024 * 1_024
    public static let memoryBytesPerLogicalJob: UInt64 = 2 * 1_024 * 1_024 * 1_024

    public static var adaptiveDefault: NativeClientResourceBudget {
        recommended(
            logicalProcessorCount: ProcessInfo.processInfo.activeProcessorCount,
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory
        )
    }

    public static func recommended(
        logicalProcessorCount: Int,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        configuredTotalLogicalJobs: Int? = nil,
        configuredHostWorkItems: Int? = nil
    ) -> NativeClientResourceBudget {
        // Reserve two logical cores for UI/OS work and 2 GiB for the App and shared services.
        // Each remaining logical job receives a conservative 2 GiB memory share, which is above
        // the Agent Worker hard RSS limit. Both bounds must permit a job before the default grows.
        let processorCapacity = max(
            minimumTotalLogicalJobs,
            logicalProcessorCount - 2
        )
        let memoryAvailable = physicalMemoryBytes > reservedApplicationMemoryBytes
            ? physicalMemoryBytes - reservedApplicationMemoryBytes
            : 0
        let memoryCapacity = max(
            minimumTotalLogicalJobs,
            Int(min(
                UInt64(maximumTotalLogicalJobs),
                memoryAvailable / memoryBytesPerLogicalJob
            ))
        )
        let adaptiveTotal = max(
            minimumTotalLogicalJobs,
            min(maximumTotalLogicalJobs, min(processorCapacity, memoryCapacity))
        )
        let total = configuredTotalLogicalJobs.flatMap(validatedTotal) ?? adaptiveTotal
        // Keep one slot for the Swift Agent runtime. A legacy Host override remains useful,
        // but it no longer permits the two runtimes to multiply their independent defaults.
        let configuredHost = configuredHostWorkItems
            .flatMap(NativeLocalAgentConcurrencyPolicy.validated)
        let recommendedHost = (total + 1) / 2
        let requestedHost = configuredHost ?? recommendedHost
        return .init(
            totalLogicalJobs: total,
            localAgentHostWorkItems: min(total - 1, requestedHost),
            allowsDynamicBorrowing: configuredHost == nil
        )
    }

    public static func validatedTotal(_ value: Int) -> Int? {
        (minimumTotalLogicalJobs...maximumTotalLogicalJobs).contains(value) ? value : nil
    }
}

public struct NativeLocalAgentHostConfiguration: Sendable, Equatable {
    public let executableURL: URL
    public let databaseURL: URL
    public let startupTimeout: Duration
    public let requestTimeoutMilliseconds: Int
    public let readOnlyToolNames: [String]
    public let approvalExemptToolNames: [String]
    public let memoryBaseURL: URL?
    public let memorySourceID: String?
    public let memoryTimeoutMilliseconds: Int
    public let maximumConcurrentWorkItems: Int
    public let initialConcurrentWorkItems: Int
    public let isolatedProjectTerminals: Bool

    public init(
        executableURL: URL,
        databaseURL: URL,
        // Startup includes integrity checks and the transactionally consistent pre-migration
        // snapshot. A multi-gigabyte database can legitimately spend minutes in this phase;
        // killing it after the ordinary request timeout leaves an incomplete recovery file.
        startupTimeout: Duration = .seconds(10 * 60),
        requestTimeoutMilliseconds: Int = 75_000,
        readOnlyToolNames: [String] = NativeLocalAgentPlatformToolCatalog.readOnlyToolNames,
        approvalExemptToolNames: [String] =
            NativeLocalAgentPlatformToolCatalog.approvalExemptToolNames,
        memoryBaseURL: URL? = nil,
        memorySourceID: String? = nil,
        memoryTimeoutMilliseconds: Int = 30_000,
        maximumConcurrentWorkItems: Int = NativeLocalAgentConcurrencyPolicy.adaptiveDefault,
        initialConcurrentWorkItems: Int? = nil,
        isolatedProjectTerminals: Bool = false
    ) {
        self.executableURL = executableURL
        self.databaseURL = databaseURL
        self.startupTimeout = startupTimeout
        self.requestTimeoutMilliseconds = requestTimeoutMilliseconds
        self.readOnlyToolNames = readOnlyToolNames
        self.approvalExemptToolNames = approvalExemptToolNames
        self.memoryBaseURL = memoryBaseURL
        self.memorySourceID = memorySourceID
        self.memoryTimeoutMilliseconds = memoryTimeoutMilliseconds
        self.maximumConcurrentWorkItems = maximumConcurrentWorkItems
        self.initialConcurrentWorkItems = initialConcurrentWorkItems
            ?? maximumConcurrentWorkItems
        self.isolatedProjectTerminals = isolatedProjectTerminals
    }
}

public actor NativeLocalAgentHostLifecycle: LocalAgentHostClientServicing {
    private struct LaunchIntent: Sendable, Equatable {
        let ownerUserID: String
        let credentialFingerprint: Data
        let workersEnabled: Bool

        func satisfies(_ requested: LaunchIntent) -> Bool {
            guard ownerUserID == requested.ownerUserID else { return false }
            // A credentialled worker can serve every bootstrap request for the same account.
            guard requested.workersEnabled else { return true }
            return workersEnabled
                && credentialFingerprint == requested.credentialFingerprint
        }
    }

    private struct HostTransition: Sendable {
        let id: UUID
        let target: LaunchIntent?
        let task: Task<ManagedLocalAgentHostProcess?, Error>
    }

    private struct CredentialRefreshRequest: Sendable {
        let ownerUserID: String
        let credentialEnvironment: [String: String]
        let credentialFingerprint: Data
    }

    private let configuration: NativeLocalAgentHostConfiguration
    private var managedProcess: ManagedLocalAgentHostProcess?
    private var transition: HostTransition?
    private var settlingTransitionID: UUID?
    private var credentialFingerprint: Data?
    private var workersEnabled = false
    private var pressureLevel: NativeLocalAgentHostPressureLevel = .normal
    private var targetConcurrentWorkItems: Int
    private var schedulerStateApplication: Task<Bool, Never>?
    private var pendingRecoveryLevel: NativeLocalAgentHostPressureLevel?
    private var pressureRecoveryTask: Task<Void, Never>?
    private var pressureRecoveryGeneration: UInt64 = 0
    private var pendingCredentialRefresh: CredentialRefreshRequest?
    private var credentialRefreshTask: Task<Void, Error>?
    private var credentialRefreshOwnerUserID: String?
    private let pressureRecoveryDelay: Duration
    public private(set) var activeOwnerUserID: String?

    public init(
        configuration: NativeLocalAgentHostConfiguration,
        pressureRecoveryDelay: Duration = .seconds(30)
    ) {
        precondition(pressureRecoveryDelay >= .zero)
        self.configuration = configuration
        self.pressureRecoveryDelay = pressureRecoveryDelay
        self.targetConcurrentWorkItems = configuration.initialConcurrentWorkItems
    }

    public var isRunning: Bool {
        managedProcess?.process.isRunning == true
    }

    public var processIdentifier: Int32? {
        guard managedProcess?.process.isRunning == true else { return nil }
        return managedProcess?.process.processIdentifier
    }

    public func updateResourcePressure(_ level: ClientMachinePressureLevel) async {
        await updateResourcePressure(.init(level))
    }

    public func updateResourcePressure(_ level: NativeLocalAgentHostPressureLevel) async {
        if level >= pressureLevel {
            cancelPressureRecovery()
            guard level != pressureLevel else { return }
            pressureLevel = level
            await applyPressureToRunningProcess()
            return
        }

        pendingRecoveryLevel = level
        pressureRecoveryGeneration &+= 1
        let generation = pressureRecoveryGeneration
        pressureRecoveryTask?.cancel()
        let delay = pressureRecoveryDelay
        pressureRecoveryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            await self?.completePressureRecovery(generation: generation, level: level)
        }
    }

    public func updateConcurrencyTarget(_ target: Int) async -> Bool {
        guard (1...configuration.maximumConcurrentWorkItems).contains(target) else {
            return false
        }
        targetConcurrentWorkItems = target
        return await applySchedulerStateToRunningProcess()
    }

    private func completePressureRecovery(
        generation: UInt64,
        level: NativeLocalAgentHostPressureLevel
    ) async {
        guard generation == pressureRecoveryGeneration,
              pendingRecoveryLevel == level else { return }
        pendingRecoveryLevel = nil
        pressureRecoveryTask = nil
        pressureLevel = level
        await applyPressureToRunningProcess()
    }

    private func cancelPressureRecovery() {
        pressureRecoveryGeneration &+= 1
        pendingRecoveryLevel = nil
        pressureRecoveryTask?.cancel()
        pressureRecoveryTask = nil
    }

    private func applyPressureToRunningProcess() async {
        _ = await applySchedulerStateToRunningProcess()
    }

    private func applySchedulerStateToRunningProcess() async -> Bool {
        guard let process = managedProcess, process.process.isRunning else { return true }
        let previous = schedulerStateApplication
        let pressureLevel = pressureLevel
        let targetConcurrentWorkItems = targetConcurrentWorkItems
        let application = Task.detached {
            _ = await previous?.value
            guard process.process.isRunning else { return false }
            do {
                try await process.updateSchedulerPressure(
                    pressureLevel,
                    targetConcurrentWorkItems: targetConcurrentWorkItems,
                    timeoutMilliseconds: 1_000
                )
                return true
            } catch {
                return false
            }
        }
        schedulerStateApplication = application
        let succeeded = await application.value
        guard managedProcess?.identity == process.identity else { return false }
        if !succeeded {
            await invalidateAfterTransportFailure(process)
        }
        return succeeded
    }

    /// Returns a point-in-time Host scheduler view without launching or recovering the Host.
    /// Observation failures remain unknown to callers and never take down healthy task traffic.
    public func resourceSnapshot() async -> NativeLocalAgentHostResourceSnapshot? {
        guard let process = managedProcess, process.process.isRunning else { return nil }
        let identity = process.identity
        let snapshot = try? await process.resourceSnapshot(timeoutMilliseconds: 1_000)
        guard managedProcess?.identity == identity,
              managedProcess?.process.isRunning == true else { return nil }
        return snapshot
    }

    public func start(ownerUserID: String) async throws {
        try Self.validate(ownerUserID: ownerUserID)
        try await launch(
            ownerUserID: ownerUserID,
            credentialEnvironment: [:],
            workersEnabled: true
        )
    }

    /// Starts an IPC-only Host so persisted control-plane state can be read before model
    /// credentials are restored. The bootstrap process must not claim durable work because
    /// `restart` replaces it as soon as Keychain-backed credentials have been loaded.
    public func startForBootstrap(ownerUserID: String) async throws {
        try Self.validate(ownerUserID: ownerUserID)
        try await launch(
            ownerUserID: ownerUserID,
            credentialEnvironment: [:],
            workersEnabled: false
        )
    }

    /// Restarts the Host with model credentials visible only to the child
    /// process. Callers must source these values from Keychain and discard the
    /// dictionary after this method returns.
    public func restart(
        ownerUserID: String,
        credentialEnvironment: [String: String]
    ) async throws {
        try Self.validate(ownerUserID: ownerUserID)
        try Self.validate(credentialEnvironment: credentialEnvironment)
        try await launch(
            ownerUserID: ownerUserID,
            credentialEnvironment: credentialEnvironment,
            workersEnabled: true
        )
    }

    /// Applies credential changes without exposing Host lifecycle management to the user.
    ///
    /// The running Host first closes scheduler admission. Work that already passed the gate is
    /// allowed to finish, while newly queued durable work remains in SQLite for the replacement
    /// Host. Repeated refreshes are coalesced to the latest credential set.
    public func refreshCredentials(
        ownerUserID: String,
        credentialEnvironment: [String: String]
    ) async throws {
        try Self.validate(ownerUserID: ownerUserID)
        try Self.validate(credentialEnvironment: credentialEnvironment)
        let requestedFingerprint = Self.fingerprint(credentialEnvironment)
        if let credentialRefreshTask {
            guard credentialRefreshOwnerUserID == ownerUserID else {
                throw NativeLocalAgentHostError.ownerMismatch
            }
            pendingCredentialRefresh = .init(
                ownerUserID: ownerUserID,
                credentialEnvironment: credentialEnvironment,
                credentialFingerprint: requestedFingerprint
            )
            try await credentialRefreshTask.value
            return
        }
        if managedProcess?.process.isRunning == true, workersEnabled {
            guard activeOwnerUserID == ownerUserID else {
                throw NativeLocalAgentHostError.ownerMismatch
            }
            if credentialFingerprint == requestedFingerprint {
                return
            }
            pendingCredentialRefresh = .init(
                ownerUserID: ownerUserID,
                credentialEnvironment: credentialEnvironment,
                credentialFingerprint: requestedFingerprint
            )
            credentialRefreshOwnerUserID = ownerUserID
            credentialRefreshTask = Task { [weak self] in
                guard let self else { return }
                try await self.applyPendingCredentialRefreshes()
            }
            guard let credentialRefreshTask else { return }
            try await credentialRefreshTask.value
            return
        }
        try await launch(
            ownerUserID: ownerUserID,
            credentialEnvironment: credentialEnvironment,
            workersEnabled: true
        )
    }

    private func applyPendingCredentialRefreshes() async throws {
        do {
            while pendingCredentialRefresh != nil {
                try Task.checkCancellation()
                guard let process = managedProcess,
                      process.process.isRunning,
                      workersEnabled else {
                    guard let request = takePendingCredentialRefresh() else { break }
                    try await launch(
                        ownerUserID: request.ownerUserID,
                        credentialEnvironment: request.credentialEnvironment,
                        workersEnabled: true
                    )
                    continue
                }
                guard let pendingCredentialRefresh,
                      activeOwnerUserID == pendingCredentialRefresh.ownerUserID else {
                    throw NativeLocalAgentHostError.ownerMismatch
                }

                try await process.setSchedulerAdmission(
                    acceptingNewWork: false,
                    timeoutMilliseconds: 5_000
                )
                do {
                    try await replaceDrainedHost(process)
                } catch {
                    if managedProcess?.identity == process.identity,
                       process.process.isRunning {
                        try? await process.setSchedulerAdmission(
                            acceptingNewWork: true,
                            timeoutMilliseconds: 5_000
                        )
                    }
                    throw error
                }
            }
            credentialRefreshTask = nil
            credentialRefreshOwnerUserID = nil
        } catch {
            credentialRefreshTask = nil
            credentialRefreshOwnerUserID = nil
            throw error
        }
    }

    private func replaceDrainedHost(_ process: ManagedLocalAgentHostProcess) async throws {
        while managedProcess?.identity == process.identity, process.process.isRunning {
            try Task.checkCancellation()
            guard let pending = pendingCredentialRefresh else {
                try await process.setSchedulerAdmission(
                    acceptingNewWork: true,
                    timeoutMilliseconds: 5_000
                )
                return
            }
            guard activeOwnerUserID == pending.ownerUserID else {
                throw NativeLocalAgentHostError.ownerMismatch
            }
            if credentialFingerprint == pending.credentialFingerprint {
                self.pendingCredentialRefresh = nil
                try await process.setSchedulerAdmission(
                    acceptingNewWork: true,
                    timeoutMilliseconds: 5_000
                )
                return
            }
            let snapshot = try await process.resourceSnapshot(timeoutMilliseconds: 5_000)
            guard !snapshot.acceptingNewWork else {
                throw NativeLocalAgentHostError.invalidResponse
            }
            if snapshot.activeWorkItems == 0,
               snapshot.activeMemorySyncItems == 0,
               snapshot.admissionInFlightWorkItems == 0 {
                // Take the latest request only after the old Host is provably idle. Admission is
                // still closed, so no worker can race this check and acquire a new durable claim.
                guard let latest = takePendingCredentialRefresh() else { continue }
                try await launch(
                    ownerUserID: latest.ownerUserID,
                    credentialEnvironment: latest.credentialEnvironment,
                    workersEnabled: true
                )
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func takePendingCredentialRefresh() -> CredentialRefreshRequest? {
        defer { pendingCredentialRefresh = nil }
        return pendingCredentialRefresh
    }

    private static func fingerprint(_ environment: [String: String]) -> Data {
        // Length prefixes prevent ambiguous key/value concatenation. Only a digest is
        // retained by the lifecycle; credentials are neither persisted nor logged here.
        var hash = SHA256()
        for name in environment.keys.sorted() {
            for value in [name, environment[name]!] {
                var length = UInt64(value.utf8.count).bigEndian
                withUnsafeBytes(of: &length) { hash.update(data: Data($0)) }
                hash.update(data: Data(value.utf8))
            }
        }
        return Data(hash.finalize())
    }

    private func launch(
        ownerUserID: String,
        credentialEnvironment: [String: String],
        workersEnabled: Bool
    ) async throws {
        if workersEnabled, configuration.memoryBaseURL != nil,
           credentialEnvironment["CHATOS_MEMORY_ACCESS_TOKEN"]?
               .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            throw NativeLocalAgentHostError.invalidConfiguration(
                "Local Agent Host Memory access token is required before workers start."
            )
        }
        let intent = LaunchIntent(
            ownerUserID: ownerUserID,
            credentialFingerprint: Self.fingerprint(credentialEnvironment),
            workersEnabled: workersEnabled
        )

        while true {
            if runningProcessSatisfies(intent) { return }

            if let transition {
                if transition.target?.satisfies(intent) == true {
                    try await settle(transition)
                    continue
                }
                let successor = chainedLaunch(
                    after: transition,
                    intent: intent,
                    credentialEnvironment: credentialEnvironment
                )
                self.transition = successor
                try await settle(successor)
                continue
            }

            let predecessor = detachManagedProcess()
            let configuration = configuration
            let operation = HostTransition(
                id: UUID(),
                target: intent,
                task: Task.detached(priority: .userInitiated) {
                    predecessor?.terminateAndWait()
                    return try ManagedLocalAgentHostProcess.launch(
                        configuration: configuration,
                        ownerUserID: intent.ownerUserID,
                        credentialEnvironment: credentialEnvironment,
                        workersEnabled: intent.workersEnabled
                    )
                }
            )
            transition = operation
            try await settle(operation)
        }
    }

    public func stop() async {
        let predecessor = transition
        let managed = detachManagedProcess()
        let operation = HostTransition(
            id: UUID(),
            target: nil,
            task: Task.detached(priority: .userInitiated) {
                let launched: ManagedLocalAgentHostProcess?
                if let predecessor {
                    do {
                        launched = try await predecessor.task.value
                    } catch {
                        launched = nil
                    }
                } else {
                    launched = nil
                }
                launched?.terminateAndWait()
                managed?.terminateAndWait()
                return nil
            }
        )
        transition = operation
        try? await settle(operation)
    }

    public func request(command: Data) async throws -> Data {
        let commandValue = try JSONSerialization.jsonObject(with: command)
        guard let commandObject = commandValue as? [String: Any],
              commandObject["type"] is String else {
            throw NativeLocalAgentHostError.invalidCommand
        }
        let commandOwner = commandObject["owner_user_id"] as? String
        let commandID = "native-command-\(UUID().uuidString.lowercased())"
        let envelope: [String: Any] = [
            "protocol_version": NativeLocalAgentHostProtocol.version,
            "command_id": commandID,
            "command": commandObject,
        ]
        let request = try JSONSerialization.data(withJSONObject: envelope)
        let process = try await waitForRunningProcess(commandOwner: commandOwner)
        let responseData: Data
        do {
            responseData = try await process.roundTripAsync(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as NativeLocalAgentHostError where error == .requestTimedOut {
            // One long-running command timing out does not mean the multiplexed Host transport
            // is broken. In particular, an event long poll can outlive its client deadline while
            // the Host remains able to serve task-detail requests. Probe the same process before
            // invalidating it so an isolated timeout cannot take every concurrent request down.
            if await process.respondsToHealthCheck(timeoutMilliseconds: 1_000) {
                throw error
            }
            await invalidateAfterTransportFailure(process)
            throw error
        } catch let error as NativeLocalAgentHostError where error == .notRunning {
            await invalidateAfterTransportFailure(process)
            let recovered = try await waitForRunningProcess(commandOwner: commandOwner)
            do {
                responseData = try await recovered.roundTripAsync(request)
            } catch {
                await invalidateAfterTransportFailure(recovered)
                throw error
            }
        } catch {
            await invalidateAfterTransportFailure(process)
            throw error
        }
        guard let response = try JSONSerialization.jsonObject(with: responseData)
            as? [String: Any],
              response["protocol_version"] as? Int == NativeLocalAgentHostProtocol.version,
              response["command_id"] as? String == commandID,
              let ok = response["ok"] as? Bool else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        guard ok else {
            let error = response["error"] as? [String: Any]
            throw NativeLocalAgentHostError.hostError(
                code: error?["code"] as? String ?? "host_error",
                message: error?["message"] as? String ?? "Local Agent Host request failed.",
                retryable: error?["retryable"] as? Bool ?? false
            )
        }
        guard let result = response["result"],
              JSONSerialization.isValidJSONObject(result) else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        return try JSONSerialization.data(withJSONObject: result)
    }

    private func waitForRunningProcess(
        commandOwner: String?
    ) async throws -> ManagedLocalAgentHostProcess {
        if let process = try runningProcess(commandOwner: commandOwner) {
            return process
        }
        NotificationCenter.default.post(
            name: .nativeLocalAgentHostRecoveryRequested,
            object: nil
        )
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: configuration.startupTimeout)
        while clock.now < deadline {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(50))
            if let process = try runningProcess(commandOwner: commandOwner) {
                return process
            }
        }
        throw NativeLocalAgentHostError.notRunning
    }

    private func runningProcess(
        commandOwner: String?
    ) throws -> ManagedLocalAgentHostProcess? {
        guard let managedProcess, managedProcess.process.isRunning else { return nil }
        guard commandOwner == nil || commandOwner == activeOwnerUserID else {
            throw NativeLocalAgentHostError.ownerMismatch
        }
        return managedProcess
    }

    private func runningProcessSatisfies(_ intent: LaunchIntent) -> Bool {
        guard managedProcess?.process.isRunning == true,
              activeOwnerUserID == intent.ownerUserID else { return false }
        guard intent.workersEnabled else { return true }
        return workersEnabled && credentialFingerprint == intent.credentialFingerprint
    }

    private func chainedLaunch(
        after predecessor: HostTransition,
        intent: LaunchIntent,
        credentialEnvironment: [String: String]
    ) -> HostTransition {
        let configuration = configuration
        return HostTransition(
            id: UUID(),
            target: intent,
            task: Task.detached(priority: .userInitiated) {
                let previous: ManagedLocalAgentHostProcess?
                do {
                    previous = try await predecessor.task.value
                } catch {
                    previous = nil
                }
                previous?.terminateAndWait()
                return try ManagedLocalAgentHostProcess.launch(
                    configuration: configuration,
                    ownerUserID: intent.ownerUserID,
                    credentialEnvironment: credentialEnvironment,
                    workersEnabled: intent.workersEnabled
                )
            }
        )
    }

    private func settle(_ observed: HostTransition) async throws {
        if settlingTransitionID == observed.id {
            while settlingTransitionID == observed.id {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(10))
            }
            return
        }
        guard transition?.id == observed.id else { return }
        settlingTransitionID = observed.id
        let result = await observed.task.result
        guard transition?.id == observed.id else {
            settlingTransitionID = nil
            return
        }
        switch result {
        case let .success(managed):
            guard let managed else {
                transition = nil
                settlingTransitionID = nil
                return
            }
            guard let intent = observed.target else {
                managed.terminateAndWait()
                transition = nil
                settlingTransitionID = nil
                return
            }
            do {
                try await managed.updateSchedulerPressure(
                    pressureLevel,
                    targetConcurrentWorkItems: targetConcurrentWorkItems,
                    timeoutMilliseconds: 1_000
                )
            } catch {
                managed.terminateAndWait()
                transition = nil
                settlingTransitionID = nil
                _ = detachManagedProcess()
                throw error
            }
            guard transition?.id == observed.id else {
                settlingTransitionID = nil
                return
            }
            managedProcess = managed
            activeOwnerUserID = intent.ownerUserID
            workersEnabled = intent.workersEnabled
            credentialFingerprint = intent.credentialFingerprint
            managed.installTerminationHandler { [weak self] identity, processIdentifier in
                Task {
                    await self?.processDidTerminate(
                        identity: identity,
                        processIdentifier: processIdentifier
                    )
                }
            }
            transition = nil
            settlingTransitionID = nil
        case let .failure(error):
            transition = nil
            settlingTransitionID = nil
            _ = detachManagedProcess()
            throw error
        }
    }

    @discardableResult
    private func detachManagedProcess() -> ManagedLocalAgentHostProcess? {
        let managed = managedProcess
        credentialFingerprint = nil
        workersEnabled = false
        activeOwnerUserID = nil
        managedProcess = nil
        return managed
    }

    private func processDidTerminate(identity: UUID, processIdentifier: Int32) {
        guard let managedProcess, managedProcess.identity == identity else { return }
        activeOwnerUserID = nil
        credentialFingerprint = nil
        workersEnabled = false
        self.managedProcess = nil
        managedProcess.closeAfterExit()
        NotificationCenter.default.post(
            name: .nativeLocalAgentHostDidExit,
            object: nil,
            userInfo: ["process_identifier": processIdentifier]
        )
    }

    private func invalidateAfterTransportFailure(
        _ managedProcess: ManagedLocalAgentHostProcess
    ) async {
        guard self.managedProcess?.identity == managedProcess.identity else { return }
        let processIdentifier = managedProcess.process.processIdentifier
        _ = detachManagedProcess()

        // Transport failure and operating-system process exit are different states. Keep the
        // teardown in the lifecycle transition chain so a concurrent recovery cannot launch a
        // replacement while the failed Host still owns its SQLite advisory lock.
        let operation = HostTransition(
            id: UUID(),
            target: nil,
            task: Task.detached(priority: .userInitiated) {
                managedProcess.terminateAndWait()
                return nil
            }
        )
        transition = operation
        try? await settle(operation)
        NotificationCenter.default.post(
            name: .nativeLocalAgentHostDidExit,
            object: nil,
            userInfo: ["process_identifier": processIdentifier]
        )
    }

    private static func validate(ownerUserID: String) throws {
        guard !ownerUserID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              ownerUserID.count <= 256,
              !ownerUserID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else {
            throw NativeLocalAgentHostError.invalidOwner
        }
    }

    private static func validate(credentialEnvironment: [String: String]) throws {
        guard credentialEnvironment.count <= 64 else {
            throw NativeLocalAgentHostError.invalidCredentialEnvironment
        }
        for (name, value) in credentialEnvironment {
            guard (name == "CHATOS_MEMORY_ACCESS_TOKEN"
                    || name.hasPrefix("CHATOS_LOCAL_AGENT_MODEL_")),
                  name.count <= 128,
                  name.unicodeScalars.allSatisfy({ scalar in
                      CharacterSet.uppercaseLetters.contains(scalar)
                          || CharacterSet.decimalDigits.contains(scalar)
                          || scalar == "_"
                  }),
                  !value.isEmpty,
                  value.lengthOfBytes(using: .utf8) <= 64 * 1_024,
                  !value.contains("\0") else {
                throw NativeLocalAgentHostError.invalidCredentialEnvironment
            }
        }
    }
}

enum NativeLocalAgentHostError: LocalizedError, Equatable {
    case invalidConfiguration(String)
    case invalidOwner
    case launchFailed(String)
    case notRunning
    case invalidCommand
    case ownerMismatch
    case invalidCredentialEnvironment
    case invalidFrame
    case messageTooLarge
    case requestTimedOut
    case invalidResponse
    case hostError(code: String, message: String, retryable: Bool)

    var errorDescription: String? {
        switch self {
        case let .invalidConfiguration(message), let .launchFailed(message):
            message
        case let .hostError(_, message, _):
            message
        case .invalidOwner:
            "Local Agent owner must be 1...256 non-control characters."
        case .notRunning:
            "Local Agent Host is not running."
        case .invalidCommand:
            "Local Agent Host command must be a JSON object with a type."
        case .ownerMismatch:
            "Local Agent Host command owner does not match the active account."
        case .invalidCredentialEnvironment:
            "Local Agent Host credential environment is invalid."
        case .invalidFrame:
            "Local Agent Host returned an invalid frame."
        case .messageTooLarge:
            "Local Agent Host message exceeded the 64 MiB logical message limit; use an artifact reference for larger payloads."
        case .requestTimedOut:
            "Local Agent Host did not respond before the request deadline."
        case .invalidResponse:
            "Local Agent Host health response is invalid."
        }
    }
}

public extension LocalAgentHostClientServicing {
    func request<Command: Encodable & Sendable, Result: Decodable & Sendable>(
        _ command: Command,
        as resultType: Result.Type = Result.self
    ) async throws -> Result {
        let data = try JSONEncoder().encode(command)
        let response = try await request(command: data)
        return try JSONDecoder().decode(resultType, from: response)
    }
}

extension JSONEncoder {
    static var localAgent: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }
}

extension JSONDecoder {
    static var localAgent: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}
