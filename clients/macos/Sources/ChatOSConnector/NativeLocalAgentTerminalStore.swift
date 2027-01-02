import ChatOSCore
import Foundation

actor NativeLocalAgentTerminalStore {
    private let terminal: NativeMCPTerminalStore
    private let history: LegacyTerminalDiscovery?
    // Discovery never registers old processes for automatic Run cleanup.
    private var observed: [String: [LegacyTerminalService]] = [:]

    init(terminal: NativeMCPTerminalStore = .init(), history: LegacyTerminalDiscovery? = nil) {
        self.terminal = terminal
        self.history = history
    }

    func execute(
        command: String,
        cwd: URL,
        projectRoot: URL,
        background: Bool,
        timeoutMilliseconds: Int? = nil,
        ownerRunID: String,
        readOnlyProject: Bool = false,
        restrictToWorkspace: Bool = false,
        projectDocker: Bool = false,
        composeReadRoots: [String] = [],
        purpose: String? = nil,
        agentScope: AgentTerminalScope? = nil,
        serviceName: String? = nil,
        transport: ProjectCommandTransport? = nil
    ) async throws -> NativeJSONValue {
        let result: NativeJSONValue
        do {
            result = try await terminal.execute(
                command: command,
                cwd: cwd,
                projectRoot: projectRoot,
                background: background,
                timeoutMilliseconds: timeoutMilliseconds,
                ownerRunID: ownerRunID,
                readOnlyProject: readOnlyProject,
                restrictToWorkspace: restrictToWorkspace,
                projectDocker: projectDocker, composeReadRoots: composeReadRoots,
                purpose: purpose, agentScope: agentScope, serviceName: serviceName, transport: transport
            )
        } catch let error as NativeMCPTerminalError where error.isKnownPreEffectFailure {
            throw NativeLocalAgentPlatformToolError.projectToolRejected(
                error.errorDescription ?? "终端命令在执行前被安全策略拒绝。"
            )
        }
        guard case let .object(values) = result,
              case .string? = values["terminal_id"] else {
            throw NativeLocalAgentPlatformToolError.projectToolFailed
        }
        return result
    }

    func call(
        name: String,
        arguments: [String: NativeJSONValue],
        projectRoot: URL,
        ownerRunID: String,
        restrictToWorkspace: Bool = false,
        agentScope: AgentTerminalScope? = nil
    ) async throws -> NativeJSONValue {
        do {
            var legacy: [LegacyTerminalService] = []
            var historyUnavailable = false
            if let history, let scope = agentScope, scope.project != nil {
                if name == "process_list" {
                    do {
                        legacy = try await history.discover(scope: scope, root: projectRoot, run: ownerRunID)
                    } catch is CancellationError { throw CancellationError() }
                    catch { historyUnavailable = true }
                    observed[ownerRunID] = legacy.isEmpty ? nil : legacy
                } else if name == "process_poll" || name == "process_kill",
                          let id = arguments.terminalString("terminal_id"),
                          let service = observed[ownerRunID]?.first(where: { $0.record.id == id }) {
                    let current: [LegacyTerminalService]
                    do {
                        current = try await history.discover(scope: scope, root: projectRoot, run: ownerRunID)
                    } catch is CancellationError { throw CancellationError() }
                    catch { throw NativeMCPTerminalError.invalidArguments("无法复核历史服务，未发送停止信号。") }
                    guard current.contains(service), observed[ownerRunID]?.contains(service) == true else {
                        throw NativeMCPTerminalError.invalidArguments("历史服务身份或监听端口已变化，请重新查询。")
                    }
                    if name == "process_poll" { return service.summary }
                    return try await terminal.stopHistoricalService(service)
                }
            }
            let result = try await terminal.call(
                name: name,
                arguments: arguments,
                projectRoot: projectRoot,
                ownerRunID: ownerRunID,
                allowsTaskInspection: true,
                restrictToWorkspace: restrictToWorkspace, agentScope: agentScope, legacy: legacy
            )
            if historyUnavailable, case var .object(fields) = result {
                fields["history_warning"] = .string("历史服务核验暂不可用，列表仅包含当前受管进程。")
                return .object(fields)
            }
            return result
        } catch let error as NativeMCPTerminalError where error.isKnownPreEffectFailure {
            throw NativeLocalAgentPlatformToolError.projectToolRejected(
                error.errorDescription ?? "The terminal process request was rejected before execution."
            )
        }
    }

    func historicalService(run: String, id: String, scope: String) -> LegacyTerminalService? {
        observed[run]?.first { $0.record.id == id && $0.record.scope == scope }
    }

    func activities(runIDs: Set<String>) async -> [String: MessageTaskRunActivity] {
        await terminal.taskActivities(runIDs: runIDs)
    }

    func requestInspection(runID: String, terminalID: String) async -> Bool {
        await terminal.requestTaskInspection(runID: runID, terminalID: terminalID)
    }

    @discardableResult
    func cancel(ownerRunID: String) async -> Int {
        observed.removeValue(forKey: ownerRunID)
        return await terminal.cancel(ownerRunID: ownerRunID)
    }

    // An app crash can lose the Run terminal event. Only a durable terminal
    // state for this owner authorizes cleanup. A failed lookup proves nothing.
    func reconcileRecoveredRuns(owner: String, client: NativeLocalAgentTaskClient) async {
        for id in await terminal.recoveredTemporaryRuns() {
            guard !Task.isCancelled else { return }
            guard let run = try? await client.run(ownerUserID: owner, runID: id),
                  run.ownerUserID == owner, run.ownerEntityType == "task",
                  run.ownerEntityID.hasPrefix("agent-direct-task-"),
                  ["cancelled", "failed", "succeeded"].contains(run.status) else { continue }
            _ = await terminal.cancelRecoveredCommands(run: id)
        }
    }

    func prepareToExit() async { await terminal.prepareToExit() }

    func cancelAll() async {
        observed.removeAll()
        _ = await terminal.cancelAllOwnedProcesses()
    }
}
