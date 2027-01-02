import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension NativeLocalAgentTaskExecutionContext {
    var discoverableRemoteTools: Set<String> {
        guard let id = remoteConnectionID, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              toolScope == nil || toolScope?.remoteTarget?.id == id else { return [] }
        return NativeLocalAgentPlatformToolCatalog.taskExecutionRemoteToolNames.filter { name in
            if name == NativeLocalAgentPlatformToolCatalog.remoteConnectionToolPrefix + "import_staged_file",
               projectID == nil || resolvedPath == nil { return false }
            return toolAuthorization.allows(name)
        }
    }
}

actor NativeLocalAgentPluginToolExecutor {
    private struct Session {
        let ownerUserID: String
        let workspaceScopeID: String
        let conversationID: String
        let catalog: [NativeInstalledAgentPlugin]?
        let remoteTools: Set<String>
        let provider: any AgentToolProvider
    }

    private let connector: NativeLocalConnectorService
    private let skillActivationClient: NativeLocalAgentToolClient?
    private let idleExpiration: Duration
    private var sessions: [String: Session] = [:]
    private var expirationTasks: [String: Task<Void, Never>] = [:]

    init(
        connector: NativeLocalConnectorService,
        host: (any LocalAgentHostClientServicing)? = nil,
        idleExpiration: Duration = .seconds(300)
    ) {
        self.connector = connector
        skillActivationClient = host.map(NativeLocalAgentToolClient.init(host:))
        self.idleExpiration = idleExpiration
    }

    func execute(
        ownerUserID: String,
        invocation: LocalAgentToolInvocationRecord,
        context: NativeLocalAgentTaskExecutionContext,
        arguments: [String: NativeJSONValue]
    ) async throws -> NativeJSONValue {
        guard NativeAgentCapabilityBrokerToolCatalog.toolNames.contains(invocation.toolName) else {
            throw NativeLocalAgentPlatformToolError.unsupportedTool
        }
        let toolProvider: any AgentToolProvider
        do {
            toolProvider = try await provider(
                ownerUserID: ownerUserID,
                runID: invocation.runID,
                context: context
            )
        } catch let error as NativeLocalAgentPlatformToolError {
            throw error
        } catch let error as NativePluginRuntimeError {
            // Provider construction happens before the requested Plugin tool can run.
            // Treat a stale Release or another bootstrap rejection as a recoverable
            // validation failure, even when capability_invoke itself is side-effecting.
            throw NativeLocalAgentPlatformToolError.projectToolRejected(
                Self.providerFailureMessage(error, projectRootURL: context.executionRootURL)
            )
        } catch {
            // Host snapshot reads and provider assembly also precede Plugin execution.
            // Keep their diagnostic bounded and never escalate them as an uncertain
            // business side effect.
            throw NativeLocalAgentPlatformToolError.projectToolRejected(
                "Plugin 能力初始化失败，请重新查看能力；若 Plugin 已更新，请重新创建任务。"
            )
        }
        // The timeout is an idle-session timeout, not a deadline for an active
        // plugin call. In particular, browser_session_open can legitimately
        // wait for the user to approve attaching to Chrome. Starting the idle
        // timer before execute used to evict the provider while that approval
        // sheet was open; the approved browser session was then destroyed and
        // the next navigation ran against a fresh process with no bound
        // session. Suspend any previous idle timer for the whole call and only
        // arm a new one once the provider becomes idle again.
        suspendExpiration(runID: invocation.runID)
        defer { refreshExpiration(runID: invocation.runID) }
        let outcome = try await toolProvider.execute(.init(
            id: invocation.callID,
            name: invocation.toolName,
            arguments: NativeJSONValue.object(arguments).canonicalJSONString
        ))
        let content: NativeJSONValue
        if let data = outcome.content.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(NativeJSONValue.self, from: data) {
            content = decoded
        } else {
            content = .string(outcome.content)
        }
        return .object([
            "content": content,
            "is_error": .bool(outcome.isError),
            "made_progress": .bool(outcome.madeProgress),
        ])
    }

    func reset() {
        expirationTasks.values.forEach { $0.cancel() }
        expirationTasks.removeAll()
        sessions.removeAll()
    }

    func release(runID: String) async {
        suspendExpiration(runID: runID)
        sessions.removeValue(forKey: runID)
        await connector.cancelAgentPluginTools(runID: runID)
        await NativeDesignScoutBindings.shared.release(runID: runID)
    }

    private func provider(
        ownerUserID: String,
        runID: String,
        context: NativeLocalAgentTaskExecutionContext
    ) async throws -> any AgentToolProvider {
        // Re-evaluate the live member policy and installed releases before using a cached provider.
        let catalog: [NativeInstalledAgentPlugin]?
        if let scope = context.toolScope {
            let installed = try await connector.installedAgentPlugins(ownerUserID: ownerUserID)
            catalog = scope.catalog(installed).filter { plugin in
                context.toolAuthorization.requiresExecution || context.toolAuthorization.pluginSelectionIDs.contains(
                    NativeLocalAgentTaskToolAuthorization.pluginSelectionID(pluginKey: plugin.pluginKey, componentKey: plugin.componentKey)
                )
            }
        } else { catalog = nil }
        let remoteTools = context.discoverableRemoteTools
        if let session = sessions[runID] {
            guard session.ownerUserID == ownerUserID,
                  session.workspaceScopeID == context.workspaceScopeID,
                  session.conversationID == context.conversationID else {
                throw NativeLocalAgentPlatformToolError.invalidRunContext
            }
            if session.catalog == catalog, session.remoteTools == remoteTools { return session.provider }
            await release(runID: runID)
        }
        if let sourceRunID = context.sourceRunID, let projectID = context.projectID,
           context.toolAuthorization.pluginSelectionIDs.contains(
               NativeLocalAgentTaskToolAuthorization.pluginSelectionID(
                   pluginKey: NativeDesignScoutIdentity.marketplaceKey,
                   componentKey: NativeDesignScoutIdentity.componentKey
               )
           ) {
            await NativeDesignScoutBindings.shared.inherit(
                from: sourceRunID,
                to: .init(owner: ownerUserID, project: projectID, run: runID)
            )
        }
        let provider = try await connector.makeTaskExecutionCapabilityToolProvider(
            ownerUserID: ownerUserID,
            runID: runID,
            conversationID: context.conversationID,
            projectContext: context.applicationContext,
            executionRootURL: context.executionRootURL,
            workspaceScopeID: context.workspaceScopeID,
            builtinCapabilities: context.toolAuthorization.brokerBuiltinCapabilities,
            remoteTools: remoteTools,
            agentCatalog: catalog,
            loginScope: context.toolScope?.loginScope,
            pluginSelectionIDs: context.toolAuthorization.pluginSelectionIDs.sorted(),
            pluginReleaseSnapshots: context.toolAuthorization.pluginReleaseSnapshots,
            productSkillBundle: try await skillActivationClient?.skillBundle(
                ownerUserID: ownerUserID,
                runID: runID
            ),
            selectedExternalMCPIDs: context.toolAuthorization.externalMCPConfigIDs,
            preactivatedSkillRefs: try await skillActivationClient?.activatedSkillRefs(
                ownerUserID: ownerUserID,
                runID: runID
            ) ?? [],
            restoredCapabilityDisclosures: try await skillActivationClient?.capabilityDisclosures(
                ownerUserID: ownerUserID,
                runID: runID
            ) ?? []
        )
        sessions[runID] = .init(
            ownerUserID: ownerUserID,
            workspaceScopeID: context.workspaceScopeID,
            conversationID: context.conversationID,
            catalog: catalog,
            remoteTools: remoteTools,
            provider: provider
        )
        return provider
    }

    private func refreshExpiration(runID: String) {
        suspendExpiration(runID: runID)
        let idleExpiration = idleExpiration
        expirationTasks[runID] = Task { [weak self] in
            do {
                try await Task.sleep(for: idleExpiration)
            } catch {
                return
            }
            await self?.expire(runID: runID)
        }
    }

    private func suspendExpiration(runID: String) {
        expirationTasks.removeValue(forKey: runID)?.cancel()
    }

    private func expire(runID: String) {
        expirationTasks.removeValue(forKey: runID)?.cancel()
        sessions.removeValue(forKey: runID)
    }

    private static func providerFailureMessage(
        _ error: NativePluginRuntimeError,
        projectRootURL: URL
    ) -> String {
        if case let .invalidRequest(message) = error,
           message == "任务固定的 Plugin Release 已变更，请重新创建任务" {
            return message
        }
        return NativeAgentPluginFailurePresenter.message(
            for: error,
            projectRootURLs: [projectRootURL]
        )
    }
}
