import ChatOSCore
import ChatOSWorkerRuntime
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
    public let deviceMemory: Bool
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
        deviceMemory: Bool = false,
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
        self.deviceMemory = deviceMemory
        self.memoryBaseURL = memoryBaseURL
        self.memorySourceID = memorySourceID
        self.memoryTimeoutMilliseconds = memoryTimeoutMilliseconds
        self.maximumConcurrentWorkItems = maximumConcurrentWorkItems
        self.initialConcurrentWorkItems = initialConcurrentWorkItems
            ?? maximumConcurrentWorkItems
        self.isolatedProjectTerminals = isolatedProjectTerminals
    }
}
