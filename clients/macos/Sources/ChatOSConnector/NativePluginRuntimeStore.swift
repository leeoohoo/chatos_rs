import ChatOSAgentRuntime
import ChatOSCore
import Foundation

enum NativePluginProgressPresentation {
    static let maximumMessageCharacters = 1_000

    static func detail(for update: NativePluginProgressUpdate) -> String {
        let message = update.message?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !message.isEmpty {
            return bounded(message)
        }
        if let total = update.total, total > 0 {
            return "Progress \(number(update.progress))/\(number(total))"
        }
        return "Progress \(number(update.progress))"
    }

    static func bounded(_ text: String) -> String {
        guard text.count > maximumMessageCharacters else { return text }
        return String(text.prefix(maximumMessageCharacters)) + "…"
    }

    private static func number(_ value: Double) -> String {
        guard value.isFinite, value.magnitude <= 1_000_000_000_000 else { return "?" }
        return String(format: "%.0f", value)
    }
}

actor NativePluginRuntimeStore {
    struct InvocationActivity: Sendable, Equatable {
        var runID: String
        var invocationID: String
        var pluginName: String
        var toolName: String
        var detail: String
        var startedAt: Date
        var lastProgressAt: Date

        var messageTaskActivity: MessageTaskRunActivity {
            .init(
                kind: .waitingTool,
                operation: NativePluginProgressPresentation.bounded(
                    "\(pluginName) · \(toolName)"
                ),
                detail: NativePluginProgressPresentation.bounded(detail),
                startedAt: startedAt,
                lastProgressAt: lastProgressAt
            )
        }
    }

    struct Identity: Sendable {
        var runID: String
        var pluginID: String
        var releaseID: String
        var version: String
        var artifactSHA256: String
        var componentKey: String
        var adapterSessionID: String
        var pluginKey: String? = nil
        var projectID: String? = nil
        var requiresExclusiveExecution = false
    }

    struct VisualDescriptor: Sendable {
        var identity: Identity
        var displayName: String
        var visualSessionURL: URL
        var owner: PluginVisualSessionOwner
        var ownerBoundAt: Date
    }

    private struct Session {
        var identity: Identity
        var client: NativePluginStdioClient
        var tools: [NativeJSONValue]
        var toolNames: Set<String>
        var toolCatalogRevision: UInt64 = 1
        var permissionSnapshot: Set<String>
        var displayName: String
        var visualSessionURL: URL
        var artifactURL: URL
        var projectRootURL: URL?
        var workspaceID: String?
        var owner: PluginVisualSessionOwner?
        var ownerBoundAt: Date?
        var activeInvocationIDs: Set<String> = []
        var invocationActivities: [String: InvocationActivity] = [:]
        var visualFrameSequence: UInt64 = 0
        var login = BrowserLoginSession()
    }

    private struct ComputerUseLeaseWaiter {
        var id: UUID
        var adapterSessionID: String
        var continuation: CheckedContinuation<Bool, Never>
    }

    private var sessions: [String: Session] = [:]
    /// Exclusive browser processes must acquire the desktop lease before they start.
    /// Otherwise a second Browser MCP can lose the Browser Bridge file lock during
    /// bootstrap, permanently omit its ChromeExtension backend, and later report
    /// `unsupported: browser mode ChromeExtension` even after the first run exits.
    private var pendingExclusiveSessionIDs: Set<String> = []
    private var visualSessionChangeContinuations: [
        UUID: AsyncStream<Void>.Continuation
    ] = [:]
    private var computerUseLeaseOwner: String?
    private var computerUseLeaseWaiters: [ComputerUseLeaseWaiter] = []
    private let browserVisualRefreshTimeout: Duration
    private static let browserVisualRefreshTools: Set<String> = [
        "browser_screenshot",
        "browser_navigate",
        "browser_tab_new",
        "browser_tab_switch",
        "browser_tab_close",
        "browser_click",
        "browser_type",
        "browser_fill",
        "browser_key",
        "browser_scroll",
        "browser_upload",
        "browser_handle_dialog",
    ]

    init(browserVisualRefreshTimeout: Duration = .seconds(12)) {
        self.browserVisualRefreshTimeout = browserVisualRefreshTimeout
    }

    func insert(
        identity: Identity,
        client: NativePluginStdioClient,
        tools: [NativeJSONValue],
        permissionSnapshot: Set<String>,
        displayName: String,
        visualSessionURL: URL,
        artifactURL: URL,
        projectRootURL: URL?,
        workspaceID: String?
    ) async {
        if let previous = sessions.removeValue(forKey: identity.adapterSessionID) {
            await previous.client.terminate()
            releaseComputerUseLease(adapterSessionID: identity.adapterSessionID)
        }
        pendingExclusiveSessionIDs.remove(identity.adapterSessionID)
        sessions[identity.adapterSessionID] = Session(
            identity: identity,
            client: client,
            tools: tools,
            toolNames: Set(tools.compactMap { $0.jsonObject?["name"]?.jsonString }),
            permissionSnapshot: permissionSnapshot,
            displayName: displayName,
            visualSessionURL: visualSessionURL,
            artifactURL: artifactURL,
            projectRootURL: projectRootURL,
            workspaceID: workspaceID
        )
        notifyVisualSessionChanged()
    }

    /// Reserves exclusive desktop/browser ownership before an MCP process is spawned.
    /// The reservation becomes the normal session lease when `insert` succeeds.
    func reserveExclusiveExecution(adapterSessionID: String) async -> Bool {
        pendingExclusiveSessionIDs.insert(adapterSessionID)
        let acquired = await acquireComputerUseLease(adapterSessionID: adapterSessionID)
        if !acquired {
            pendingExclusiveSessionIDs.remove(adapterSessionID)
        }
        return acquired
    }

    /// Releases a bootstrap reservation when process startup or initialization fails.
    func releaseExclusiveExecutionReservation(adapterSessionID: String) {
        pendingExclusiveSessionIDs.remove(adapterSessionID)
        releaseComputerUseLease(adapterSessionID: adapterSessionID)
    }

    func validate(
        adapterSessionID: String,
        pluginID: String,
        releaseID: String,
        artifactSHA256: String,
        componentKey: String,
        workspaceID: String?,
        projectID: String? = nil
    ) throws -> Identity {
        guard let session = sessions[adapterSessionID] else {
            throw NativePluginRuntimeError.sessionNotFound
        }
        let identity = session.identity
        guard identity.pluginID == pluginID,
              identity.releaseID == releaseID,
              identity.artifactSHA256 == artifactSHA256,
              identity.componentKey == componentKey,
              session.workspaceID == workspaceID,
              identity.projectID == projectID else {
            throw NativePluginRuntimeError.invalidRequest("Plugin 请求与已准备会话不匹配")
        }
        return identity
    }

    func validateScopeIfPresent(
        adapterSessionID: String,
        workspaceID: String?,
        projectID: String? = nil
    ) throws {
        guard let session = sessions[adapterSessionID] else { return }
        guard session.workspaceID == workspaceID,
              session.identity.projectID == projectID else {
            throw NativePluginRuntimeError.invalidRequest("Plugin 请求与已准备会话不匹配")
        }
    }

    func projectRootURL(adapterSessionID: String) -> URL? {
        sessions[adapterSessionID]?.projectRootURL
    }

    func bindOwner(_ owner: PluginVisualSessionOwner, adapterSessionID: String) {
        guard var session = sessions[adapterSessionID] else { return }
        session.owner = owner
        session.ownerBoundAt = Date()
        sessions[adapterSessionID] = session
        notifyVisualSessionChanged()
    }

    func toolDefinition(name: String, adapterSessionID: String) -> NativeJSONValue? {
        sessions[adapterSessionID]?.tools.first {
            $0.jsonObject?["name"]?.jsonString == name
        }
    }

    func toolCatalog(
        adapterSessionID: String
    ) async throws -> (tools: [NativeJSONValue], revision: UInt64)? {
        try await refreshToolCatalogIfNeeded(adapterSessionID: adapterSessionID)
        guard let session = sessions[adapterSessionID] else { return nil }
        return (session.tools, session.toolCatalogRevision)
    }

    func grantedPermissions(adapterSessionID: String) -> Set<String> {
        sessions[adapterSessionID]?.permissionSnapshot ?? []
    }

    func registerArtifacts(
        adapterSessionID: String,
        result: NativeJSONValue,
        ownerUserID: String,
        deviceID: String,
        workspaceID: String?,
        toolName: String
    ) throws -> NativeJSONValue {
        guard let session = sessions[adapterSessionID] else {
            throw NativePluginRuntimeError.sessionNotFound
        }
        return try NativePluginArtifactRegistrar.register(
            result: result,
            identity: session.identity,
            ownerUserID: ownerUserID,
            deviceID: deviceID,
            workspaceID: workspaceID,
            workspaceRootURL: session.projectRootURL,
            artifactRootURL: session.artifactURL,
            permissionSnapshot: session.permissionSnapshot,
            toolName: toolName
        )
    }

    func call(
        adapterSessionID: String,
        invocationID: String,
        toolName: String,
        arguments: NativeJSONValue,
        timeout: Duration,
        hostMetadata: [String: NativeJSONValue] = [:]
    ) async throws -> NativeJSONValue {
        guard let session = sessions[adapterSessionID], session.toolNames.contains(toolName) else {
            throw NativePluginRuntimeError.invalidRequest("Plugin MCP 没有发布这个工具")
        }
        let client = session.client
        let componentKey = session.identity.componentKey
        let isBrowser = componentKey.localizedCaseInsensitiveContains("browser")
        let nativeBrowser = componentKey == NativeBrowserPluginIdentity.componentKey
            && session.identity.pluginKey == NativeBrowserPluginIdentity.marketplaceKey
        if nativeBrowser {
            try sessions[adapterSessionID]?.login.begin(toolName, busy: !session.activeInvocationIDs.isEmpty)
        }
        let isComputerUseVisual = componentKey.localizedCaseInsensitiveContains("computer")
        let requiresExclusiveExecution = session.identity.requiresExclusiveExecution
        sessions[adapterSessionID]?.activeInvocationIDs.insert(invocationID)
        let startedAt = Date()
        sessions[adapterSessionID]?.invocationActivities[invocationID] = .init(
            runID: session.identity.runID,
            invocationID: invocationID,
            pluginName: session.displayName,
            toolName: toolName,
            detail: Self.initialActivityDetail(toolName: toolName, arguments: arguments),
            startedAt: startedAt,
            lastProgressAt: startedAt
        )
        defer {
            if nativeBrowser, sessions[adapterSessionID]?.client === client {
                sessions[adapterSessionID]?.login.transitioning = false
            }
            sessions[adapterSessionID]?.activeInvocationIDs.remove(invocationID)
            sessions[adapterSessionID]?.invocationActivities.removeValue(forKey: invocationID)
        }
        if requiresExclusiveExecution {
            guard await acquireComputerUseLease(adapterSessionID: adapterSessionID) else {
                throw NativePluginRuntimeError.cancelled
            }
        }
        do {
            let onProgress: @Sendable (NativePluginProgressUpdate) async -> Void = {
                [weak self] update in
                await self?.recordProgress(
                    adapterSessionID: adapterSessionID,
                    invocationID: invocationID,
                    update: update
                )
            }
            let result: NativeJSONValue
            if isBrowser {
                // Browser CDP is a ChatOS-controlled MCP server that handles
                // notifications/cancelled by aborting the in-flight task. A
                // slow page must fail only that invocation; terminating the
                // whole stdio process makes every later status/retry call fail
                // with processUnavailable.
                result = try await client.callToolBestEffort(
                    name: toolName,
                    arguments: arguments,
                    timeout: timeout,
                    onProgress: onProgress
                )
            } else {
                result = try await client.callTool(
                    name: toolName,
                    arguments: arguments,
                    timeout: timeout,
                    hostMetadata: hostMetadata,
                    onProgress: onProgress
                )
            }
            if nativeBrowser, toolName == "browser_session_open", sessions[adapterSessionID]?.client === client,
               result.jsonObject?["isError"] != .bool(true) {
                let mode = result.jsonObject?["structuredContent"]?.jsonObject?["mode"]
                sessions[adapterSessionID]?.login = BrowserLoginSession(
                    eligible: mode == .string("managed") && arguments.jsonObject?["mode"] == .string("managed"),
                    transitioning: true
                )
            }
            try await refreshToolCatalogIfNeeded(adapterSessionID: adapterSessionID)
            if isBrowser {
                await refreshBrowserVisual(
                    adapterSessionID: adapterSessionID,
                    toolName: toolName,
                    arguments: arguments,
                    result: result
                )
            } else if isComputerUseVisual {
                refreshComputerUseVisual(
                    adapterSessionID: adapterSessionID,
                    arguments: arguments,
                    result: result
                )
            }
            return result
        } catch {
            // Browser CDP owns the Browser Bridge file lock for the entire MCP process
            // lifetime. Releasing its lease after one failed invocation would let a
            // second Browser MCP start while that lock is still held and permanently
            // omit the ChromeExtension backend during bootstrap.
            if requiresExclusiveExecution,
               componentKey != NativeBrowserPluginIdentity.componentKey,
               sessions[adapterSessionID]?.activeInvocationIDs == [invocationID] {
                releaseComputerUseLease(adapterSessionID: adapterSessionID)
            }
            throw error
        }
    }

    func signIn(
        session id: String, resolve: BrowserPrivateSignIn.Resolve
    ) async -> AgentToolOutcome {
        guard let session = sessions[id],
              session.identity.pluginKey == NativeBrowserPluginIdentity.marketplaceKey,
              session.identity.componentKey == NativeBrowserPluginIdentity.componentKey,
              BrowserLoginGrant.permissions.isSubset(of: session.permissionSnapshot),
              session.toolNames.isSuperset(of: ["browser_cdp_send", "browser_fill_form"]),
              session.activeInvocationIDs.isEmpty, session.login.eligible, !session.login.submitting else {
            return .failure("需要空闲、未注入脚本或录制网络的独立浏览器。请使用 isolated=true 打开新会话。")
        }
        sessions[id]?.login.submitting = true
        sessions[id]?.login.protected = true
        defer {
            if sessions[id]?.client === session.client { sessions[id]?.login.submitting = false }
        }
        do {
            try await BrowserPrivateSignIn.submit(resolve: resolve) { args in
                let response = try await session.client.callToolBestEffort(
                    name: "browser_cdp_send", arguments: args, timeout: .seconds(10)
                )
                guard let value = response.jsonObject?["structuredContent"]?.jsonObject?["result"]?.jsonObject?["value"]
                else { throw BrowserPrivateSignIn.Failure.unavailable }
                return value
            }
            return .init("已提交一次登录表单，请用 browser_snapshot 核对页面结果。")
        } catch BrowserPrivateSignIn.Failure.unmatched {
            return .failure("未提交。请核对跳转后的登录页，当前站点没有匹配的有效授权。可在私聊顶部钥匙按钮添加该站点，不要索取密码。")
        } catch BrowserPrivateSignIn.Failure.uncertain {
            if sessions[id]?.client === session.client { sessions[id]?.login.eligible = false }
            return .failure("登录提交结果不明。先核对页面，勿重复提交。")
        } catch {
            return .failure("未提交。请核对授权站点和页面，需要同源、单账号和单密码的标准 POST 登录表单。")
        }
    }

    private func refreshToolCatalogIfNeeded(adapterSessionID: String) async throws {
        guard let session = sessions[adapterSessionID] else {
            throw NativePluginRuntimeError.sessionNotFound
        }
        let client = session.client
        guard let refreshed = try await client.refreshedToolsIfChanged() else { return }
        let tools = try NativeLocalConnectorService.validatedAgentPluginTools(refreshed)
        guard var current = sessions[adapterSessionID], current.client === client else {
            throw NativePluginRuntimeError.sessionNotFound
        }
        current.tools = tools
        current.toolNames = Set(tools.compactMap {
            $0.jsonObject?["name"]?.jsonString
        })
        current.toolCatalogRevision &+= 1
        sessions[adapterSessionID] = current
    }

    func invocationActivity(runID: String) -> MessageTaskRunActivity? {
        invocationActivities(runIDs: [runID])[runID]
    }

    /// Projects all requested Runs in one actor hop and one pass over the live sessions.
    /// Task graphs can contain hundreds of active nodes; asking once per node made refresh
    /// O(nodes × live invocations) and serialized every lookup on this actor.
    func invocationActivities(
        runIDs: Set<String>
    ) -> [String: MessageTaskRunActivity] {
        guard !runIDs.isEmpty else { return [:] }
        var latestByRunID: [String: InvocationActivity] = [:]
        latestByRunID.reserveCapacity(runIDs.count)
        for session in sessions.values {
            for activity in session.invocationActivities.values
            where runIDs.contains(activity.runID) {
                if let existing = latestByRunID[activity.runID],
                   existing.lastProgressAt >= activity.lastProgressAt {
                    continue
                }
                latestByRunID[activity.runID] = activity
            }
        }
        return latestByRunID.mapValues(\.messageTaskActivity)
    }

    private func recordProgress(
        adapterSessionID: String,
        invocationID: String,
        update: NativePluginProgressUpdate
    ) {
        guard var activity = sessions[adapterSessionID]?
            .invocationActivities[invocationID] else { return }
        activity.detail = NativePluginProgressPresentation.detail(for: update)
        activity.lastProgressAt = Date()
        sessions[adapterSessionID]?.invocationActivities[invocationID] = activity
    }

    private static func initialActivityDetail(
        toolName: String,
        arguments: NativeJSONValue
    ) -> String {
        guard toolName == "capture_browser_scenario",
              let actions = arguments.jsonObject?["actions"]?.jsonArray else {
            return "Plugin 已开始执行，正在等待阶段进度"
        }
        let captures = arguments.jsonObject?["capture"]?.jsonObject
        let atEnd = captures?["at_end"]?.jsonArray?.compactMap(\.jsonString) ?? []
        let suffix = atEnd.isEmpty ? "" : "；结束时采集 \(atEnd.joined(separator: "、"))"
        return NativePluginProgressPresentation.bounded(
            "正在执行 \(actions.count) 个浏览器动作\(suffix)"
        )
    }

    func cancel(adapterSessionID: String, invocationID: String?) async -> String {
        guard let session = sessions[adapterSessionID] else { return "invocation_not_found" }
        if let invocationID {
            guard session.activeInvocationIDs.contains(invocationID) else {
                return "invocation_not_found"
            }
            sessions.removeValue(forKey: adapterSessionID)
            notifyVisualSessionChanged()
            await session.client.terminate()
            releaseComputerUseLease(adapterSessionID: adapterSessionID)
            try? FileManager.default.removeItem(at: session.visualSessionURL)
            return "cancelled"
        }
        sessions.removeValue(forKey: adapterSessionID)
        notifyVisualSessionChanged()
        await session.client.terminate()
        releaseComputerUseLease(adapterSessionID: adapterSessionID)
        try? FileManager.default.removeItem(at: session.visualSessionURL)
        return "cancelled"
    }

    func cancel(runID: String) async {
        let matching = sessions.filter { $0.value.identity.runID == runID }
        guard !matching.isEmpty else { return }
        for adapterSessionID in matching.keys {
            sessions.removeValue(forKey: adapterSessionID)
        }
        notifyVisualSessionChanged()
        for (adapterSessionID, session) in matching {
            await session.client.terminate()
            releaseComputerUseLease(adapterSessionID: adapterSessionID)
            try? FileManager.default.removeItem(at: session.visualSessionURL)
        }
    }

    func visualDescriptors() -> [VisualDescriptor] {
        sessions.values.compactMap { session in
            guard let owner = session.owner, let ownerBoundAt = session.ownerBoundAt else { return nil }
            return VisualDescriptor(
                identity: session.identity,
                displayName: session.displayName,
                visualSessionURL: session.visualSessionURL,
                owner: owner,
                ownerBoundAt: ownerBoundAt
            )
        }
    }

    func visualSessionChanges() -> AsyncStream<Void> {
        let subscriberID = UUID()
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        visualSessionChangeContinuations[subscriberID] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.removeVisualSessionChangeSubscriber(subscriberID) }
        }
        return pair.stream
    }

    func terminateAll() async {
        let active = sessions.values
        sessions.removeAll()
        if !active.isEmpty {
            notifyVisualSessionChanged()
        }
        for session in active {
            await session.client.terminate()
        }
        pendingExclusiveSessionIDs.removeAll()
        computerUseLeaseOwner = nil
        let waiters = computerUseLeaseWaiters
        computerUseLeaseWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(returning: false)
        }
    }

    private func refreshBrowserVisual(
        adapterSessionID: String,
        toolName: String,
        arguments: NativeJSONValue,
        result: NativeJSONValue
    ) async {
        guard let session = sessions[adapterSessionID] else { return }
        if toolName == "browser_session_close" {
            guard NativeBrowserVisualBridge.sessionWasClosed(in: result) else { return }
            try? NativeBrowserVisualBridge.clearPublishedSession(at: session.visualSessionURL)
            notifyVisualSessionChanged()
            return
        }
        guard session.permissionSnapshot.contains("browser.file.transfer"),
              session.toolNames.contains("browser_screenshot"),
              Self.browserVisualRefreshTools.contains(toolName) else {
            return
        }
        let screenshotResult: NativeJSONValue
        if toolName == "browser_screenshot" {
            screenshotResult = result
        } else {
            // The live activity preview follows each interaction. Only explicit
            // screenshot requests need to wait for a settled, shareable frame.
            var preview: [String: NativeJSONValue] = ["full_page": .bool(false)]
            let tool = session.tools.first { $0.jsonObject?["name"]?.jsonString == "browser_screenshot" }
            if tool?.jsonObject?["inputSchema"]?.jsonObject?["properties"]?.jsonObject?["wait_for_stable"] != nil {
                preview["wait_for_stable"] = .bool(false)
            }
            guard let value = try? await session.client.callToolBestEffort(
                name: "browser_screenshot",
                arguments: .object(preview),
                timeout: browserVisualRefreshTimeout
            ) else { return }
            screenshotResult = value
        }
        guard let frame = NativeBrowserVisualBridge.captureFrame(
            from: screenshotResult,
            artifactRootURL: session.artifactURL
        ) else { return }
        guard var currentSession = sessions[adapterSessionID] else { return }
        currentSession.visualFrameSequence += 1
        let sequence = currentSession.visualFrameSequence
        sessions[adapterSessionID] = currentSession
        do {
            try NativeBrowserVisualBridge.publish(
                frame: frame,
                adapterSessionID: currentSession.identity.adapterSessionID,
                visualSessionURL: currentSession.visualSessionURL,
                sequence: sequence,
                target: NativeBrowserVisualBridge.targetDescription(
                    arguments: arguments,
                    result: result
                )
            )
            notifyVisualSessionChanged()
        } catch {}
    }

    private func refreshComputerUseVisual(
        adapterSessionID: String,
        arguments: NativeJSONValue,
        result: NativeJSONValue
    ) {
        guard let frame = NativeComputerUseVisualBridge.captureFrame(from: result) else { return }
        guard var session = sessions[adapterSessionID] else { return }
        session.visualFrameSequence += 1
        let sequence = session.visualFrameSequence
        sessions[adapterSessionID] = session
        do {
            try NativeComputerUseVisualBridge.publish(
                frame: frame,
                adapterSessionID: session.identity.adapterSessionID,
                visualSessionURL: session.visualSessionURL,
                sequence: sequence,
                targetApplication: NativeComputerUseVisualBridge.targetApplication(
                    arguments: arguments
                )
            )
            notifyVisualSessionChanged()
        } catch {}
    }

    private func removeVisualSessionChangeSubscriber(_ subscriberID: UUID) {
        visualSessionChangeContinuations.removeValue(forKey: subscriberID)
    }

    private func notifyVisualSessionChanged() {
        for continuation in visualSessionChangeContinuations.values {
            continuation.yield(())
        }
    }

    private func acquireComputerUseLease(adapterSessionID: String) async -> Bool {
        guard sessions[adapterSessionID] != nil
                || pendingExclusiveSessionIDs.contains(adapterSessionID) else {
            return false
        }
        if computerUseLeaseOwner == nil {
            computerUseLeaseOwner = adapterSessionID
            return true
        }
        if computerUseLeaseOwner == adapterSessionID {
            return true
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                computerUseLeaseWaiters.append(.init(
                    id: waiterID,
                    adapterSessionID: adapterSessionID,
                    continuation: continuation
                ))
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelComputerUseLeaseWaiter(waiterID)
            }
        }
    }

    private func cancelComputerUseLeaseWaiter(_ waiterID: UUID) {
        guard let index = computerUseLeaseWaiters.firstIndex(where: { $0.id == waiterID }) else {
            return
        }
        let waiter = computerUseLeaseWaiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }

    private func releaseComputerUseLease(adapterSessionID: String) {
        let cancelledWaiters = computerUseLeaseWaiters.filter {
            $0.adapterSessionID == adapterSessionID
        }
        computerUseLeaseWaiters.removeAll { $0.adapterSessionID == adapterSessionID }
        for waiter in cancelledWaiters {
            waiter.continuation.resume(returning: false)
        }

        guard computerUseLeaseOwner == adapterSessionID else { return }
        computerUseLeaseOwner = nil

        while let first = computerUseLeaseWaiters.first {
            let nextAdapterSessionID = first.adapterSessionID
            let matchingWaiters = computerUseLeaseWaiters.filter {
                $0.adapterSessionID == nextAdapterSessionID
            }
            computerUseLeaseWaiters.removeAll {
                $0.adapterSessionID == nextAdapterSessionID
            }
            guard sessions[nextAdapterSessionID] != nil
                    || pendingExclusiveSessionIDs.contains(nextAdapterSessionID) else {
                for waiter in matchingWaiters {
                    waiter.continuation.resume(returning: false)
                }
                continue
            }
            computerUseLeaseOwner = nextAdapterSessionID
            for waiter in matchingWaiters {
                waiter.continuation.resume(returning: true)
            }
            break
        }
    }
}
