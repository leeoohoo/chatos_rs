import ChatOSAgentRuntime
import ChatOSCore
import Foundation
import OSLog

public typealias NativeApprovalMemoryProviderFactory = @Sendable (
    _ tenantID: String,
    _ projectID: String?,
    _ runID: UUID,
    _ runtimeScope: String
) async throws -> AgentMemoryContextProvider

typealias NativeCustomPluginStateSaver = @Sendable (
    _ state: NativeConnectorPersistentState,
    _ store: NativeConnectorStateStore
) throws -> Void

public struct NativeConnectorConfiguration: Sendable {
    public var gatewayBaseURL: URL
    public var stateURL: URL
    public var deploymentIdentifier: String

    public init(
        gatewayBaseURL: URL,
        stateURL: URL,
        deploymentIdentifier: String = "default"
    ) {
        self.gatewayBaseURL = gatewayBaseURL
        self.stateURL = stateURL
        self.deploymentIdentifier = deploymentIdentifier
    }
}

public actor NativeLocalConnectorService: LocalConnectorControlServicing, LocalConnectorApprovalStreaming {
    static let accessTokenAccount = "gateway-access-token-v1"
    static let logger = Logger(
        subsystem: "com.chatos.swift-client",
        category: "NativeLocalConnector"
    )

    let scoutMedia: NativeDesignScoutMedia?
    let configuration: NativeConnectorConfiguration
    let ticketProvider: any LocalConnectorPairingTicketProviding
    let gateway: NativeConnectorGateway
    let stateStore: NativeConnectorStateStore
    let activityHistoryStore: NativeConnectorActivityHistoryStore
    let pluginInstaller: NativePluginInstaller
    let customPluginStateSaver: NativeCustomPluginStateSaver
    let pluginIntegritySnapshots = NativePluginIntegritySnapshotCache()
    let pluginPermissionSnapshots = NativePluginPermissionSnapshotCache()
    let mcpCodeWriteStore = NativeMCPCodeWriteStore()
    let mcpTerminalStore = NativeMCPTerminalStore()
    let pluginRuntimeStore = NativePluginRuntimeStore()
    let pluginApplicationRuntime: NativePluginApplicationRuntime
    let localAgentModelCredentialStore: NativeLocalAgentModelCredentialStore
    let browserExtensionPairingRuntime = NativeBrowserExtensionPairingRuntime()
    let companionAgentDrainCoordinator = CompanionAgentDrainCoordinator()
    let pluginRuntimeRootURL: URL
    let approvalMemoryProviderFactory: NativeApprovalMemoryProviderFactory?
    weak var companionRuntime: (any LocalConnectorCompanionRuntimeProviding)?
    var companionConversationClient: NativeLocalAgentConversationClient?
    var localAgentHostClient: (any LocalAgentHostClientServicing)?
    var pluginHookSyncGeneration: UInt64 = 0
    var pluginHookSyncTask: Task<Void, Never>?
    var companionConversationService: NativeLocalAgentConversationService?
    var companionMessageTaskService: NativeLocalAgentMessageTaskGraphService?
    var companionAskUserService: NativeLocalAgentAskUserPromptService?
    var agentGroupChatService: NativeAgentGroupChatService?
    var agentGroupChatScheduler: LocalAgentGroupChatScheduler?
    var pluginConfigurationChangedHandler: (@Sendable () async -> Void)?
    let secretStore: NativeConnectorSecretStore
    var state: NativeConnectorPersistentState
    var activityHistory: NativeConnectorActivityHistory
    var cachedAccessToken: String?
    var hasLoadedAccessToken = false
    var cachedDeviceIdentity: NativeConnectorDeviceIdentity?
    var managedRuntimeConfigCache: NativeManagedRuntimeConfigCache?
    var managedRuntimeConfigRefresh: NativeManagedRuntimeConfigRefresh?
    var managedRuntimeConfigGeneration = 0
    var pluginSourceCache: NativePluginSourceCache?
    var pluginSourceRefresh: NativePluginSourceRefresh?
    var pluginSourceGeneration = 0
    var pluginIntegrityRepairTask: Task<Void, Never>?
    var customPluginRuntimeHealth: [String: NativeCustomPluginRuntimeHealth] = [:]
    var modelCatalogCache: NativeModelCatalogCache?
    var modelCatalogRefresh: NativeModelCatalogRefresh?
    var modelCatalogGeneration = 0
    var gatewayConnected = false
    var webSocket: URLSessionWebSocketTask?
    var receiveTask: Task<Void, Never>?
    var heartbeatTask: Task<Void, Never>?
    /// Owns connection teardown and credential recovery after a socket failure.
    /// This must not be the receive/heartbeat task: teardown cancels those tasks.
    var gatewayConnectionFailureTask: Task<Void, Never>?
    var gatewayConnectionFailureGeneration: UInt64 = 0
    var reconnectTask: Task<Void, Never>?
    var connectorCredentialRenewalTask: Task<Void, Never>?
    var gatewayConnectedBootstrapTask: Task<Void, Never>?
    var gatewayConnectedBootstrapGeneration: UInt64 = 0
    var companionRelayTasks: [UUID: Task<Void, Never>] = [:]
    var shouldMaintainGatewayConnection = false
    var isSystemSleeping = false
    var powerTransitionGeneration: UInt64 = 0
    var lastGatewayPongAt: Date?
    var gatewayReconnectFailureCount = 0
    var gatewayConnectionCleanupCount = 0
    var lastConnectorCredentialRefreshAttemptAt: Date?
    var pendingApprovals: [LocalConnectorPendingApproval] = []
    var pendingApprovalContinuations: [String: CheckedContinuation<NativeApprovalDecision, Never>] = [:]
    var pendingApprovalScopeKeys: [String: String] = [:]
    var approvalSnapshotContinuations: [
        UUID: AsyncStream<[LocalConnectorPendingApproval]>.Continuation
    ] = [:]
    var approvalEventContinuations: [
        UUID: AsyncStream<LocalConnectorApprovalEvent>.Continuation
    ] = [:]
    var sessionApprovalAllowlist: Set<String> = []
    var localApprovalAgentRuntime: NativeApprovalAgentRuntimeConfiguration?
    var localApprovalAgentUnavailableReason = "本机审批 Agent 尚未从任务运行时载入。"
    var seenRelayNonces: [String: Int64] = [:]

    public init(
        configuration: NativeConnectorConfiguration,
        ticketProvider: any LocalConnectorPairingTicketProviding,
        scoutMedia: NativeDesignScoutMedia? = nil,
        approvalMemoryProviderFactory: NativeApprovalMemoryProviderFactory? = nil
    ) throws {
        try self.init(
            configuration: configuration,
            ticketProvider: ticketProvider,
            scoutMedia: scoutMedia,
            approvalMemoryProviderFactory: approvalMemoryProviderFactory,
            pluginInstallerFactory: { NativePluginInstaller(rootURL: $0) },
            customPluginStateSaver: { state, store in try store.save(state) }
        )
    }

    init(
        configuration: NativeConnectorConfiguration,
        ticketProvider: any LocalConnectorPairingTicketProviding,
        scoutMedia: NativeDesignScoutMedia? = nil,
        approvalMemoryProviderFactory: NativeApprovalMemoryProviderFactory? = nil,
        pluginInstallerFactory: @Sendable (URL) -> NativePluginInstaller,
        customPluginStateSaver: @escaping NativeCustomPluginStateSaver = { state, store in
            try store.save(state)
        }
    ) throws {
        self.scoutMedia = scoutMedia
        self.configuration = configuration
        self.ticketProvider = ticketProvider
        self.gateway = NativeConnectorGateway(baseURL: configuration.gatewayBaseURL)
        self.stateStore = NativeConnectorStateStore(stateURL: configuration.stateURL)
        self.activityHistoryStore = NativeConnectorActivityHistoryStore(
            historyURL: configuration.stateURL.deletingLastPathComponent()
                .appendingPathComponent("activity-history.json")
        )
        self.secretStore = NativeConnectorSecretStore(
            rootURL: configuration.stateURL.deletingLastPathComponent()
                .appendingPathComponent("Secrets", isDirectory: true),
            migrateLegacyKeychain: true
        )
        let connectorRootURL = configuration.stateURL.deletingLastPathComponent()
        let pluginInstallationRootURL = connectorRootURL
            .appendingPathComponent("Plugins", isDirectory: true)
        let pluginRuntimeRootURL = connectorRootURL
            .appendingPathComponent("PluginRuntime", isDirectory: true)
        self.pluginInstaller = pluginInstallerFactory(pluginInstallationRootURL)
        self.customPluginStateSaver = customPluginStateSaver
        self.pluginRuntimeRootURL = pluginRuntimeRootURL
        self.localAgentModelCredentialStore = NativeLocalAgentModelCredentialStore(
            rootURL: connectorRootURL
                .appendingPathComponent("Secrets", isDirectory: true)
                .appendingPathComponent(DeviceMemoryMode.enabled ? "DeviceAgentModels" : "LocalAgentModels", isDirectory: true)
        )
        self.pluginApplicationRuntime = NativePluginApplicationRuntime(
            processStateURL: pluginRuntimeRootURL
                .appendingPathComponent("application-processes.json"),
            pluginInstallationRootURL: pluginInstallationRootURL
        )
        self.approvalMemoryProviderFactory = approvalMemoryProviderFactory
        self.state = try stateStore.load()
        self.activityHistory = (try? activityHistoryStore.load()) ?? .empty
        try? self.pluginInstaller.recoverCustomPluginTransactions(
            referencedInstallationPaths: (self.state.installedPluginRecords ?? [:]).values.map {
                $0.installationPath
            }
        )
        _ = try? self.pluginInstaller.removeUnreferencedInstallations(
            referencedInstallationPaths: (self.state.installedPluginRecords ?? [:]).values.map {
                $0.installationPath
            }
        )
    }

    /// NSApplication's termination callback is synchronous. Keep this entry
    /// point nonisolated so child process groups are signalled before the host
    /// process disappears and launchd adopts them.
    public nonisolated func terminatePluginApplicationsForHostExit() {
        pluginApplicationRuntime.terminateAllSynchronously()
    }

    public func fetchStatus() async throws -> LocalConnectorStatus {
        if pairingMatchesCurrentDeployment,
           state.deviceID != nil,
           state.gatewayConnectionEnabled != false,
           !gatewayConnected {
            try? await connectGateway()
        }
        return statusSnapshot()
    }

    public func setCompanionRuntime(
        _ runtime: (any LocalConnectorCompanionRuntimeProviding)?
    ) {
        companionRuntime = runtime
    }

    public func setLocalAgentCompanionServices(
        host: (any LocalAgentHostClientServicing)?,
        conversation: NativeLocalAgentConversationService?,
        messageTasks: NativeLocalAgentMessageTaskGraphService?,
        askUser: NativeLocalAgentAskUserPromptService?
    ) async {
        localAgentHostClient = host
        companionConversationClient = host.map(NativeLocalAgentConversationClient.init(host:))
        companionConversationService = conversation
        companionMessageTaskService = messageTasks
        companionAskUserService = askUser
        await syncTrustedPluginHookBundles()
    }

    var currentApprovalModelID: String? {
        if DeviceMemoryMode.enabled { return try? deviceModels().read().settings.commandApprovalModelConfigID }
        return state.commandApprovalModelConfigID
    }

    public func configureLocalApprovalAgent(
        ownerUserID: String,
        bootstrap: NativeLocalAgentBootstrapResult
    ) {
        localApprovalAgentRuntime = nil
        guard let modelConfigID = currentApprovalModelID?.trimmedNonEmpty else {
            localApprovalAgentUnavailableReason = "本机审批 Agent 尚未配置模型。"
            return
        }
        guard let snapshot = bootstrap.modelSnapshots.first(where: {
            $0.ownerUserID == ownerUserID && $0.modelConfigRef == modelConfigID
        }) else {
            localApprovalAgentUnavailableReason = "本机审批 Agent 所选模型未载入任务运行时。"
            return
        }
        let credentialVariable = localAgentModelCredentialStore.environmentVariable(
            modelConfigRef: modelConfigID
        )
        guard snapshot.credentialRef == "env:\(credentialVariable)" else {
            localApprovalAgentUnavailableReason = "本机审批 Agent 的模型凭据引用无效。"
            return
        }
        do {
            guard let credential = try localAgentModelCredentialStore.loadWithoutUserInteraction(
                ownerUserID: ownerUserID,
                modelConfigRef: modelConfigID
            )?.trimmedNonEmpty else {
                localApprovalAgentUnavailableReason = "本机审批 Agent 的模型凭据不可用。"
                return
            }
            localApprovalAgentRuntime = try .init(
                ownerUserID: ownerUserID,
                model: .init(snapshot: snapshot, apiKey: credential),
                systemPrompt: LocalAgentPromptCatalog.render(.approvalSystem),
                thinkingLevel: DeviceMemoryMode.enabled
                    ? (try? deviceModels().read().settings.commandApprovalThinkingLevel)
                    : state.commandApprovalThinkingLevel?.trimmedNonEmpty
            )
            localApprovalAgentUnavailableReason = ""
        } catch {
            localApprovalAgentUnavailableReason = "本机审批 Agent 配置无效：\(error.localizedDescription)"
        }
    }

    public func resetLocalApprovalAgent() {
        localApprovalAgentRuntime = nil
        localApprovalAgentUnavailableReason = "本机审批 Agent 尚未从任务运行时载入。"
    }

    public func setAgentGroupChatService(_ service: NativeAgentGroupChatService) {
        agentGroupChatService = service
    }

    public func setAgentGroupChatScheduler(_ scheduler: LocalAgentGroupChatScheduler) {
        agentGroupChatScheduler = scheduler
    }

    public func setPluginConfigurationChangedHandler(
        _ handler: (@Sendable () async -> Void)?
    ) {
        pluginConfigurationChangedHandler = handler
    }

    public func pairWithCurrentChatOSSession(deviceName: String?) async throws -> LocalConnectorStatus {
        invalidateManagedRuntimeConfig()
        invalidatePluginSources()
        invalidateModelCatalog()
        await pluginPermissionSnapshots.invalidateAll()
        let resolvedName = deviceName?.trimmedNonEmpty ?? Host.current().localizedName ?? "Mac"
        let ticket = try await ticketProvider.issueLocalConnectorPairingTicket()
        let login = try await gateway.exchange(ticket: ticket, deviceName: resolvedName)
        try secretStore.save(Data(login.token.utf8), account: Self.accessTokenAccount)
        cachedAccessToken = login.token
        hasLoadedAccessToken = true

        if canReuseExistingPairing(ownerUserID: login.user.id),
           let deviceID = state.deviceID {
            do {
                let existingDevice = try await gateway.device(token: login.token, id: deviceID)
                guard existingDevice.ownerUserID == login.user.id else {
                    throw NativeConnectorError.server(
                        status: 409,
                        message: "当前登录账号与已配对设备账号不一致"
                    )
                }
                let identity = try deviceIdentity()
                let workspace = try await ensureDefaultWorkspace(
                    token: login.token,
                    deviceID: deviceID,
                    publicKey: identity.publicKey
                )
                state.user = login.user.domainModel
                state.deviceName = existingDevice.displayName
                state.workspaces = [workspace]
                state.gatewayConnectionEnabled = true
                lastConnectorCredentialRefreshAttemptAt = nil
                try stateStore.save(state)
                scheduleConnectorCredentialRenewal(for: login.token)
                try await connectGateway()
                try? await Task.sleep(for: .milliseconds(200))
                return statusSnapshot()
            } catch let error as NativeConnectorError where Self.deviceMustBeRecreated(after: error) {
                // The local pairing belongs to this account/deployment, but the server-side
                // device was removed. Fall through to create a replacement exactly once.
            }
        }

        let identity = try deviceIdentity()
        let device = try await gateway.createDevice(
            token: login.token,
            displayName: resolvedName,
            publicKey: identity.publicKey
        )
        let workspace = try await ensureDefaultWorkspace(
            token: login.token,
            deviceID: device.id,
            publicKey: identity.publicKey
        )
        state.user = login.user.domainModel
        state.deploymentIdentifier = configuration.deploymentIdentifier
        state.gatewayBaseURL = normalizedGatewayBaseURL
        state.deviceID = device.id
        state.deviceName = resolvedName
        state.workspaces = [workspace]
        state.gatewayConnectionEnabled = true
        lastConnectorCredentialRefreshAttemptAt = nil
        try stateStore.save(state)
        scheduleConnectorCredentialRenewal(for: login.token)
        try await connectGateway()
        try? await Task.sleep(for: .milliseconds(200))
        return statusSnapshot()
    }

    func canReuseExistingPairing(ownerUserID: String) -> Bool {
        pairingMatchesCurrentDeployment
            && state.deviceID?.trimmedNonEmpty != nil
            && state.user?.id == ownerUserID
    }

    static func deviceMustBeRecreated(after error: NativeConnectorError) -> Bool {
        switch error {
        case let .server(status, _): status == 403 || status == 404
        default: false
        }
    }

    public func suspendForSignedOut() async {
        connectorCredentialRenewalTask?.cancel()
        connectorCredentialRenewalTask = nil
        resetLocalApprovalAgent()
        await stopServerAccess()
        await pluginApplicationRuntime.stopAll()
        await browserExtensionPairingRuntime.stop()
    }

    public func resumeServerAccess() async throws -> LocalConnectorStatus {
        guard state.deviceID != nil else { throw NativeConnectorError.notPaired }
        state.gatewayConnectionEnabled = true
        try stateStore.save(state)
        if let token = try accessToken() {
            scheduleConnectorCredentialRenewal(for: token)
        }
        try await connectGateway()
        return statusSnapshot()
    }

    public func disconnect() async throws -> LocalConnectorStatus {
        let token = try? accessToken()
        connectorCredentialRenewalTask?.cancel()
        connectorCredentialRenewalTask = nil
        state.gatewayConnectionEnabled = false
        await stopServerAccess()
        try stateStore.save(state)
        if let deviceID = state.deviceID, let token {
            try? await gateway.disconnectDevice(token: token, id: deviceID)
        }
        return statusSnapshot()
    }

    private func stopServerAccess() async {
        invalidateManagedRuntimeConfig()
        invalidatePluginSources()
        invalidateModelCatalog()
        await pluginPermissionSnapshots.invalidateAll()
        shouldMaintainGatewayConnection = false
        gatewayReconnectFailureCount = 0
        await stopGatewayConnection()
    }

    public func prepareForSystemSleep() async {
        powerTransitionGeneration &+= 1
        let generation = powerTransitionGeneration
        guard state.deviceID != nil else { return }
        isSystemSleeping = true
        cancelGatewayConnectionFailureHandling()
        reconnectTask?.cancel()
        reconnectTask = nil
        await closeGatewayConnection(terminatePluginSessions: true)
        guard !Task.isCancelled,
              powerTransitionGeneration == generation,
              isSystemSleeping else { return }
        await pluginApplicationRuntime.stopAll()
        guard !Task.isCancelled,
              powerTransitionGeneration == generation,
              isSystemSleeping else { return }
        await browserExtensionPairingRuntime.stop()
    }

    public func recoverGatewayConnection(forceReconnect: Bool = false) async {
        powerTransitionGeneration &+= 1
        guard state.deviceID != nil, state.gatewayConnectionEnabled != false else { return }
        isSystemSleeping = false
        shouldMaintainGatewayConnection = true
        if forceReconnect {
            gatewayReconnectFailureCount = 0
            cancelGatewayConnectionFailureHandling()
        }
        if forceReconnect, webSocket != nil {
            await closeGatewayConnection(terminatePluginSessions: true)
        }
        guard webSocket == nil else { return }
        scheduleGatewayReconnect()
    }

    public func fetchRuntimeSettings() async throws -> LocalConnectorRuntimeSettings {
        runtimeSettingsSnapshot()
    }

    public func updateDeveloperMode(_ enabled: Bool) async throws -> LocalConnectorRuntimeSettings {
        state.developerMode = enabled
        try stateStore.save(state)
        return runtimeSettingsSnapshot()
    }

    public func fetchSystemPermissions() async throws -> LocalConnectorSystemPermissions {
        NativeSystemPermissions.snapshot()
    }

    public func requestSystemPermission(id: String) async throws -> LocalConnectorSystemPermissions {
        await MainActor.run { NativeSystemPermissions.request(id) }
        return NativeSystemPermissions.snapshot()
    }

    public func executeTerminal(
        workspaceID: String,
        commandLine: String,
        cwd: String?
    ) async throws -> LocalConnectorTerminalResult {
        guard let workspace = state.workspaces.first(where: { $0.id == workspaceID }) else {
            throw NativeConnectorError.workspaceUnavailable
        }
        let result = try await NativeTerminalExecutor.execute(
            command: "/bin/zsh",
            args: ["-lc", commandLine],
            cwd: cwd ?? workspace.absoluteRoot,
            workspace: workspace
        )
        let now = ISO8601DateFormatter().string(from: Date())
        activityHistory.commands.insert(
            .init(
                id: UUID().uuidString,
                source: "native-terminal",
                workspaceAlias: workspace.alias,
                cwd: result.cwd,
                display: commandLine,
                status: result.success ? "completed" : "failed",
                exitCode: result.exitCode,
                stdoutPreview: result.stdout.prefixText(2_000),
                stderrPreview: result.stderr.prefixText(2_000),
                error: result.error,
                startedAt: now
            ),
            at: 0
        )
        activityHistory.commands = Array(activityHistory.commands.prefix(1_000))
        try await activityHistoryStore.save(activityHistory)
        return result
    }

    public func fetchCommandHistory(limit: Int) async throws -> [LocalConnectorCommandHistoryEntry] {
        Array(activityHistory.commands.prefix(max(1, min(limit, 200))))
    }

    public func clearCommandHistory() async throws {
        activityHistory.commands = []
        try await activityHistoryStore.save(activityHistory)
    }

    public func fetchApprovalSettings() async throws -> LocalConnectorApprovalSettings {
        .init(defaultMode: state.approvalMode, history: activityHistory.approvals)
    }

    public func updateDefaultApprovalMode(
        _ mode: LocalConnectorApprovalMode,
        riskAcknowledged: Bool
    ) async throws -> LocalConnectorApprovalSettings {
        if mode != .requestApproval, !riskAcknowledged {
            throw NativeConnectorError.server(
                status: 409,
                message: "提高审批权限前需要明确确认风险。"
            )
        }
        if mode == .autoApproval,
           currentApprovalModelID?.trimmedNonEmpty == nil {
            throw NativeConnectorError.server(
                status: 409,
                message: "请先在 AI 模型配置中选择本机审批 Agent 模型。"
            )
        }
        state.approvalMode = mode
        try stateStore.save(state)
        return .init(defaultMode: mode, history: activityHistory.approvals)
    }

    public func fetchPendingApprovals() async throws -> [LocalConnectorPendingApproval] {
        pendingApprovals
    }

    public func approvalSnapshots() async -> AsyncStream<[LocalConnectorPendingApproval]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            approvalSnapshotContinuations[id] = continuation
            continuation.yield(pendingApprovals)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeApprovalSnapshotContinuation(id) }
            }
        }
    }

    public func approvalEvents() async -> AsyncStream<LocalConnectorApprovalEvent> {
        AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let id = UUID()
            approvalEventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeApprovalEventContinuation(id) }
            }
        }
    }

    public func resolveApproval(
        id: String,
        decision: LocalConnectorApprovalDecision
    ) async throws {
        let pending = pendingApprovals.first(where: { $0.id == id })
        if let pending, !pending.allows(decision) {
            throw NativeConnectorError.server(
                status: 409,
                message: "当前审批不允许该操作。"
            )
        }
        pendingApprovals.removeAll(where: { $0.id == id })
        publishApprovalSnapshot()
        let continuation = pendingApprovalContinuations.removeValue(forKey: id)
        let approvalScopeKey = pendingApprovalScopeKeys.removeValue(forKey: id)
        let resolvedDecision: NativeApprovalDecision
        switch decision {
        case .accept, .acceptForSession:
            if decision == .acceptForSession, let approvalScopeKey {
                sessionApprovalAllowlist.insert(approvalScopeKey)
            }
            resolvedDecision = .approve(
                reason: "用户已在本机批准。",
                rememberAllow: decision == .acceptForSession
            )
        case .decline:
            resolvedDecision = .deny(reason: "用户已在本机拒绝。")
        }
        defer { continuation?.resume(returning: resolvedDecision) }
        if let pending {
            activityHistory.approvals.insert(
                .init(
                    id: UUID().uuidString,
                    command: pending.command,
                    purpose: pending.purpose,
                    cwd: pending.cwd,
                    source: pending.source,
                    mode: state.approvalMode,
                    decision: decision.rawValue,
                    risk: pending.risk,
                    reason: pending.reason,
                    createdAt: ISO8601DateFormatter().string(from: Date())
                ),
                at: 0
            )
            activityHistory.approvals = Array(activityHistory.approvals.prefix(1_000))
            publishApprovalEvent(.init(
                requestID: pending.requestID,
                command: pending.command,
                purpose: pending.purpose,
                cwd: pending.cwd,
                source: pending.source,
                risk: pending.risk,
                decision: decision == .decline ? "denied" : "approved",
                reason: decision == .acceptForSession
                    ? "用户已允许当前会话继续执行此类操作。"
                    : (decision == .decline ? "用户已拒绝这次操作。" : "用户已允许这次操作。"),
                mode: state.approvalMode,
                reviewer: .user
            ))
            try await activityHistoryStore.save(activityHistory)
        }
    }

    public func fetchSandboxBackends() async throws -> [LocalConnectorSandboxBackend] {
        [
            .init(
                backend: "native-macos",
                status: "ready",
                selectable: true,
                filesystemIsolation: true,
                networkIsolation: true,
                processTreeControl: true,
                message: "由 Swift Native Connector 在本机执行权限边界。"
            ),
        ]
    }

    public func fetchSandboxSettings() async throws -> LocalConnectorSandboxSettings {
        sandboxSettingsSnapshot()
    }

    public func updateSandboxSettings(
        enabled: Bool?,
        permissionProfileID: String?,
        approvalPolicy: String?,
        approvalReviewer: String?,
        networkAccess: String?
    ) async throws -> LocalConnectorSandboxSettings {
        if let enabled { state.sandboxEnabled = enabled }
        if let permissionProfileID { state.permissionProfileID = permissionProfileID }
        if let approvalPolicy { state.approvalPolicy = approvalPolicy }
        if let approvalReviewer { state.approvalReviewer = approvalReviewer }
        if let networkAccess { state.networkAccess = networkAccess }
        state.policyRevision = "native-\(ISO8601DateFormatter().string(from: Date()))"
        try stateStore.save(state)
        return sandboxSettingsSnapshot()
    }

    private func statusSnapshot() -> LocalConnectorStatus {
        .init(
            configured: pairingMatchesCurrentDeployment
                && state.deviceID != nil
                && (try? accessToken()) != nil,
            connectorRunning: gatewayConnected,
            developerMode: state.developerMode,
            cloudBaseURL: configuration.gatewayBaseURL.absoluteString,
            userServiceBaseURL: configuration.gatewayBaseURL.absoluteString,
            deviceID: state.deviceID,
            deviceName: state.deviceName,
            user: state.user,
            defaultWorkspaceID: state.workspaces.first?.id,
            workspaces: state.workspaces
        )
    }

    var pairingMatchesCurrentDeployment: Bool {
        if configuration.deploymentIdentifier == "default",
           state.deploymentIdentifier == nil,
           state.gatewayBaseURL == nil {
            return true
        }
        return state.deploymentIdentifier == configuration.deploymentIdentifier
            && state.gatewayBaseURL == normalizedGatewayBaseURL
    }

    private var normalizedGatewayBaseURL: String {
        configuration.gatewayBaseURL.absoluteString
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private func runtimeSettingsSnapshot() -> LocalConnectorRuntimeSettings {
        .init(
            developerMode: state.developerMode,
            developerCloudBaseURL: configuration.gatewayBaseURL.absoluteString,
            developerUserServiceBaseURL: configuration.gatewayBaseURL.absoluteString,
            developerChatOSWebURL: ""
        )
    }

    private func sandboxSettingsSnapshot() -> LocalConnectorSandboxSettings {
        .init(
            enabled: state.sandboxEnabled,
            defaultBackend: "native-macos",
            defaultPermissionProfileID: state.permissionProfileID,
            defaultPermissionProfileName: state.permissionProfileID,
            defaultApprovalPolicy: state.approvalPolicy,
            defaultApprovalReviewer: state.approvalReviewer,
            defaultNetworkAccess: state.networkAccess,
            permissionConfigurationError: nil,
            policyRevision: state.policyRevision
        )
    }

    func publishApprovalSnapshot() {
        let snapshot = pendingApprovals
        for continuation in approvalSnapshotContinuations.values {
            continuation.yield(snapshot)
        }
    }

    func publishApprovalEvent(_ event: LocalConnectorApprovalEvent) {
        for continuation in approvalEventContinuations.values {
            continuation.yield(event)
        }
    }

    private func removeApprovalSnapshotContinuation(_ id: UUID) {
        approvalSnapshotContinuations.removeValue(forKey: id)
    }

    private func removeApprovalEventContinuation(_ id: UUID) {
        approvalEventContinuations.removeValue(forKey: id)
    }

    func accessToken() throws -> String? {
        if hasLoadedAccessToken { return cachedAccessToken }
        // Authenticated activation issues a fresh token; migrating the old one adds a second Keychain prompt.
        guard let data = try secretStore.load(
            account: Self.accessTokenAccount,
            migrateLegacy: false
        ) else {
            cachedAccessToken = nil
            hasLoadedAccessToken = true
            return nil
        }
        cachedAccessToken = String(data: data, encoding: .utf8)?.trimmedNonEmpty
        hasLoadedAccessToken = true
        return cachedAccessToken
    }

    func requireAccessToken() throws -> String {
        guard let token = try accessToken() else { throw NativeConnectorError.notPaired }
        return token
    }

    func deviceIdentity() throws -> NativeConnectorDeviceIdentity {
        if let cachedDeviceIdentity { return cachedDeviceIdentity }
        let identity = try NativeConnectorDeviceIdentity(secretStore: secretStore)
        cachedDeviceIdentity = identity
        return identity
    }
}

private extension String {
    var trimmedNonEmpty: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    func prefixText(_ maximum: Int) -> String? {
        guard !isEmpty else { return nil }
        return String(prefix(maximum))
    }
}
