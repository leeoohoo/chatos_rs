import ChatOSAgentRuntime
import ChatOSCore
import ChatOSWorkerRuntime
import Foundation

final class LocalAgentExecutorCancellationHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var cancellation: (@Sendable () -> Void)?
    private var cancellationRequested = false

    func install(_ cancellation: @escaping @Sendable () -> Void) {
        lock.lock()
        if cancellationRequested {
            lock.unlock()
            cancellation()
            return
        }
        self.cancellation = cancellation
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancellationRequested = true
        let cancellation = cancellation
        lock.unlock()
        cancellation?()
    }
}

actor LocalAgentExecutorTaskRegistry {
    private var handles: [String: LocalAgentExecutorCancellationHandle] = [:]

    func register(todoID: String, handle: LocalAgentExecutorCancellationHandle) {
        handles[todoID] = handle
    }

    func unregister(todoID: String, handle: LocalAgentExecutorCancellationHandle) {
        guard handles[todoID] === handle else { return }
        handles.removeValue(forKey: todoID)
    }

    func cancel(todoID: String) {
        handles[todoID]?.cancel()
    }
}

/// Distinguishes a live delivery owned by this scheduler from a durable checkpoint left behind by
/// an interrupted app process. Recovery may run alongside the communication fast lane, so the
/// database's `running` state alone is not enough to decide whether a checkpoint needs resuming.
actor LocalAgentActiveDeliveryRegistry {
    enum Acquisition: Equatable {
        case acquired
        case deliveryActive
        case managerActive
    }

    private struct ManagerKey: Hashable {
        let ownerUserID: String
        let agentID: String
    }

    private var deliveryIDs: Set<String> = []
    private var managers: [ManagerKey: String] = [:]

    func isActive(_ context: LocalAgentChatRunContext, ownerUserID: String) -> Bool {
        deliveryIDs.contains(context.deliveryID)
            || (context.lane == .manager
                && managers[.init(ownerUserID: ownerUserID, agentID: context.agentID)] != nil)
    }

    /// Atomically claims in-process ownership of a delivery. Manual resume, Human retry, and
    /// crash recovery all use this gate. Manager ownership is Agent-wide across conversations;
    /// executor ownership remains independent, and duplicate execution of a Delivery is rejected.
    func acquire(
        deliveryID: String,
        ownerUserID: String,
        agentID: String,
        lane: LocalAgentRunLane
    ) -> Acquisition {
        guard !deliveryIDs.contains(deliveryID) else { return .deliveryActive }
        if lane == .manager {
            let key = ManagerKey(ownerUserID: ownerUserID, agentID: agentID)
            guard managers[key] == nil else { return .managerActive }
            managers[key] = deliveryID
        }
        deliveryIDs.insert(deliveryID)
        return .acquired
    }

    func unregister(deliveryID: String) {
        deliveryIDs.remove(deliveryID)
        managers = managers.filter { $0.value != deliveryID }
    }
}

final class LocalAgentExecutionPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var machinePermit: ClientMachineResourcePermit?

    init(machinePermit: ClientMachineResourcePermit) {
        self.machinePermit = machinePermit
    }

    private func takeMachinePermit() -> ClientMachineResourcePermit? {
        lock.lock()
        let permit = machinePermit
        machinePermit = nil
        lock.unlock()
        return permit
    }

    func release() {
        takeMachinePermit()?.release()
    }

    func releaseAndWait() async {
        await takeMachinePermit()?.releaseAndWait()
    }

    deinit {
        release()
    }
}

enum LocalAgentExecutionPriority: Sendable, Equatable {
    case interactive
    case background
}

public struct LocalAgentExecutionGovernorMetrics: Sendable, Equatable {
    public let admittedCount: UInt64
    public let queuedAdmissionCount: UInt64
    public let releasedCount: UInt64
    public let queuedCancellationCount: UInt64
    public let queueFullRejectionCount: UInt64
    public let immediateCapacityRejectionCount: UInt64
    public let totalQueueWaitNanoseconds: UInt64
    public let maximumQueueWaitNanoseconds: UInt64
    public let maximumObservedActive: Int
    public let maximumObservedQueued: Int
    public let interactivePriorityBypassCount: UInt64
    public let backgroundFairnessAdmissionCount: UInt64
}

public struct LocalAgentExecutionGovernorSnapshot: Sendable, Equatable {
    public let limit: Int
    public let maximumQueued: Int
    public let activeCount: Int
    public let queuedCount: Int
    public let interactiveQueuedCount: Int
    public let backgroundQueuedCount: Int
    public let totalInFlight: Int
    public let metrics: LocalAgentExecutionGovernorMetrics
}

/// Bounds execution across account, room, communication and recovery drains. A permit is
/// acquired before a durable delivery is claimed, so work never waits for capacity while its
/// database lease is already aging.
actor LocalAgentExecutionGovernor {
    let limit: Int
    let maximumQueued: Int
    private let machineGovernor: ClientMachineResourceGovernor

    init(
        limit: Int,
        maximumQueued: Int = 256,
        machineGovernor: ClientMachineResourceGovernor? = nil
    ) {
        precondition(limit > 0)
        precondition(maximumQueued > 0)
        self.limit = limit
        self.maximumQueued = maximumQueued
        self.machineGovernor = machineGovernor ?? .init(
            budget: .agentOnly(limit: limit),
            maximumQueued: maximumQueued
        )
    }

    func acquire(
        priority: LocalAgentExecutionPriority = .background
    ) async -> LocalAgentExecutionPermit? {
        guard !Task.isCancelled else { return nil }
        do {
            let permit = try await machineGovernor.acquire(context: .init(
                kind: .agentRun,
                priority: priority.machinePriority,
                operation: "local-agent-run"
            ))
            return .init(machinePermit: permit)
        } catch ClientMachineResourceGovernorError.queueFull {
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            return nil
        }
    }

    func tryAcquire() async -> LocalAgentExecutionPermit? {
        await machineGovernor.tryAcquire(context: .init(
            kind: .agentRun,
            priority: .background,
            operation: "local-agent-run"
        )).map(LocalAgentExecutionPermit.init(machinePermit:))
    }

    func snapshot() async -> LocalAgentExecutionGovernorSnapshot {
        let machine = await machineGovernor.snapshot()
        let active = machine.active.filter { $0.kind == .agentRun }
        let queued = machine.queued.filter { $0.kind == .agentRun }
        let metrics = machine.metrics(for: .agentRun)
        let interactiveQueuedCount = queued.reduce(into: 0) { total, context in
            if context.priority == .interactive { total += 1 }
        }
        return .init(
            limit: limit,
            maximumQueued: maximumQueued,
            activeCount: active.count,
            queuedCount: queued.count,
            interactiveQueuedCount: interactiveQueuedCount,
            backgroundQueuedCount: queued.count - interactiveQueuedCount,
            totalInFlight: active.count + queued.count,
            metrics: .init(
                admittedCount: metrics.admittedCount,
                queuedAdmissionCount: metrics.queuedAdmissionCount,
                releasedCount: metrics.releasedCount,
                queuedCancellationCount: metrics.queuedCancellationCount,
                queueFullRejectionCount: metrics.queueFullRejectionCount,
                immediateCapacityRejectionCount: metrics.immediateCapacityRejectionCount,
                totalQueueWaitNanoseconds: metrics.totalQueueWaitNanoseconds,
                maximumQueueWaitNanoseconds: metrics.maximumQueueWaitNanoseconds,
                maximumObservedActive: metrics.maximumObservedActive,
                maximumObservedQueued: metrics.maximumObservedQueued,
                interactivePriorityBypassCount: metrics.interactivePriorityBypassCount,
                backgroundFairnessAdmissionCount: metrics.backgroundFairnessAdmissionCount
            )
        )
    }
}

private extension LocalAgentExecutionPriority {
    var machinePriority: ClientMachineResourcePriority {
        switch self {
        case .interactive: .interactive
        case .background: .background
        }
    }
}

/// Consumes the durable room delivery queue entirely in the macOS client. The server is used
/// only through `AgentServiceProviding` for account-owned model credentials and Memory Engine;
/// it never selects an Agent, routes a message, or owns a run checkpoint.
public struct LocalAgentGroupChatScheduler: Sendable {
    public enum DeliveryAttemptOutcome: String, Sendable, Equatable {
        case completed
        case suspended
        case failed
    }

    /// Ephemeral receipt returned to the scheduler caller after one durable delivery attempt.
    /// Agent context, Memory and conversation history live elsewhere; this is not model input.
    public struct DeliveryAttemptReceipt: Sendable, Equatable {
        public let deliveryID: String
        public let agentID: String
        public let outcome: DeliveryAttemptOutcome
        public let detail: String?
        public let automaticallyRetrying: Bool

        public init(
            deliveryID: String,
            agentID: String,
            outcome: DeliveryAttemptOutcome,
            detail: String?,
            automaticallyRetrying: Bool = false
        ) {
            self.deliveryID = deliveryID
            self.agentID = agentID
            self.outcome = outcome
            self.detail = detail
            self.automaticallyRetrying = automaticallyRetrying
        }
    }

    struct ClaimedWork: Sendable {
        let order: Int
        let room: ProjectAgentRoom
        let member: ProjectAgentRoomMember
        let delivery: ProjectAgentDelivery
        let executionPermit: LocalAgentExecutionPermit
    }

    struct OrderedDeliveryAttemptReceipt: Sendable {
        let order: Int
        let receipt: DeliveryAttemptReceipt
    }

    public typealias AdditionalToolProviderFactory = @Sendable (
        _ profile: LocalAgentProfile,
        _ member: ProjectAgentRoomMember,
        _ context: LocalAgentChatRunContext,
        _ productSkillSession: ProductToolSkillSession
    ) async throws -> [any AgentToolProvider]
    public typealias ProjectTypeKeyProvider = @Sendable (
        _ ownerUserID: String,
        _ projectID: String
    ) async throws -> String?
    public typealias ProfessionProvider = @Sendable (
        _ ownerUserID: String,
        _ professionKey: String
    ) async throws -> LocalAgentProfessionDefinition?
    public typealias ProjectTypeProvider = @Sendable (
        _ ownerUserID: String,
        _ projectTypeKey: String
    ) async throws -> LocalProjectTypeDefinition?
    public typealias ProfessionCatalogProvider = @Sendable (
        _ ownerUserID: String
    ) async throws -> [LocalAgentProfessionDefinition]
    public typealias TodoPluginCatalogProvider = @Sendable (
        _ ownerUserID: String
    ) async throws -> [LocalAgentTodoPluginOption]
    public typealias ContextLanguageProvider = @Sendable (
        _ ownerUserID: String
    ) async -> ChatOSLanguage
    public typealias TeamHookContextProvider = @Sendable (
        _ ownerUserID: String,
        _ projectID: String,
        _ roomID: String,
        _ runID: String,
        _ lane: LocalAgentRunLane,
        _ prompt: String
    ) async throws -> [String]

    let service: NativeAgentGroupChatService
    let services: any AgentServiceProviding
    let settings: AgentSettingsStore
    let runtime: any AgentRuntimeExecuting
    let nativeExecutor: NativeLocalAgentTeamExecutor?
    let directPluginConnector: NativeLocalConnectorService?
    let directProjectTasks: NativeLocalAgentDirectProjectTasks?
    let progressiveCommunication: Bool
    let limits: AgentGroupChatRoutingLimits
    let relayMCP: LocalAgentRelayMCPServer
    let executorTaskRegistry: LocalAgentExecutorTaskRegistry
    let activeDeliveryRegistry: LocalAgentActiveDeliveryRegistry
    let executionGovernor: LocalAgentExecutionGovernor
    let additionalToolProviders: AdditionalToolProviderFactory
    let projectTypeKeyProvider: ProjectTypeKeyProvider
    let professionProvider: ProfessionProvider
    let projectTypeProvider: ProjectTypeProvider
    let professionCatalogProvider: ProfessionCatalogProvider
    let todoPluginCatalogProvider: TodoPluginCatalogProvider
    let contextLanguageProvider: ContextLanguageProvider
    let teamHookContextProvider: TeamHookContextProvider
    let now: @Sendable () -> Int64

    public init(
        service: NativeAgentGroupChatService,
        services: any AgentServiceProviding,
        settings: AgentSettingsStore = .init(),
        runtime: any AgentRuntimeExecuting = AgentRuntime(),
        nativeExecutor: NativeLocalAgentTeamExecutor? = nil,
        directPluginConnector: NativeLocalConnectorService? = nil,
        directProjectTasks: NativeLocalAgentDirectProjectTasks? = nil,
        progressiveCommunication: Bool = false,
        limits: AgentGroupChatRoutingLimits = .init(),
        maximumConcurrentExecutions: Int = NativeClientResourceBudgetPolicy.adaptiveDefault.swiftAgentRuns,
        machineResourceGovernor: ClientMachineResourceGovernor? = nil,
        projectTypeKeyProvider: @escaping ProjectTypeKeyProvider = { _, _ in nil },
        professionProvider: @escaping ProfessionProvider = { _, key in
            LocalAgentSkillCatalog.profession(key: key)
        },
        projectTypeProvider: @escaping ProjectTypeProvider = { _, key in
            LocalAgentSkillCatalog.projectType(key: key)
        },
        professionCatalogProvider: @escaping ProfessionCatalogProvider = { _ in
            LocalAgentSkillCatalog.professions
        },
        todoPluginCatalogProvider: @escaping TodoPluginCatalogProvider = { _ in [] },
        contextLanguageProvider: @escaping ContextLanguageProvider = { _ in .simplifiedChinese },
        teamHookContextProvider: @escaping TeamHookContextProvider = { _, _, _, _, _, _ in [] },
        additionalToolProviders: @escaping AdditionalToolProviderFactory = { _, _, _, _ in [] },
        now: @escaping @Sendable () -> Int64 = {
            Int64(Date().timeIntervalSince1970 * 1_000)
        }
    ) {
        self.service = service
        self.services = services
        self.settings = settings
        self.runtime = runtime
        self.nativeExecutor = nativeExecutor
        self.directPluginConnector = directPluginConnector
        self.directProjectTasks = directProjectTasks
        self.progressiveCommunication = progressiveCommunication
        self.limits = limits
        let executorTaskRegistry = LocalAgentExecutorTaskRegistry()
        self.executorTaskRegistry = executorTaskRegistry
        self.activeDeliveryRegistry = service.activeDeliveryRegistry
        self.executionGovernor = LocalAgentExecutionGovernor(
            limit: max(1, maximumConcurrentExecutions),
            machineGovernor: machineResourceGovernor
        )
        self.relayMCP = LocalAgentRelayMCPServer(
            service: service,
            limits: limits,
            todoCancellationHandler: { todoID in
                await executorTaskRegistry.cancel(todoID: todoID)
            },
            now: now
        )
        self.projectTypeKeyProvider = projectTypeKeyProvider
        self.professionProvider = professionProvider
        self.projectTypeProvider = projectTypeProvider
        self.professionCatalogProvider = professionCatalogProvider
        self.todoPluginCatalogProvider = todoPluginCatalogProvider
        self.contextLanguageProvider = contextLanguageProvider
        self.teamHookContextProvider = teamHookContextProvider
        self.additionalToolProviders = additionalToolProviders
        self.now = now
    }

    public func executionGovernorSnapshot() async -> LocalAgentExecutionGovernorSnapshot {
        await executionGovernor.snapshot()
    }

    func acquireExecutionPermit(
        priority: LocalAgentExecutionPriority
    ) async throws -> LocalAgentExecutionPermit {
        if let permit = await executionGovernor.acquire(priority: priority) {
            if Task.isCancelled {
                await permit.releaseAndWait()
                throw CancellationError()
            }
            return permit
        }
        if Task.isCancelled { throw CancellationError() }
        throw AgentGroupChatError.storage("Agent execution admission queue is full")
    }

}
