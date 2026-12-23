import ChatOSCore
import Foundation

actor NativeLocalAgentTerminalStore {
    private let terminal: NativeMCPTerminalStore

    init(terminal: NativeMCPTerminalStore = .init()) {
        self.terminal = terminal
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
        purpose: String? = nil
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
                purpose: purpose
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
        restrictToWorkspace: Bool = false
    ) async throws -> NativeJSONValue {
        do {
            return try await terminal.call(
                name: name,
                arguments: arguments,
                projectRoot: projectRoot,
                ownerRunID: ownerRunID,
                allowsTaskInspection: true,
                restrictToWorkspace: restrictToWorkspace
            )
        } catch let error as NativeMCPTerminalError where error.isKnownPreEffectFailure {
            throw NativeLocalAgentPlatformToolError.projectToolRejected(
                error.errorDescription ?? "The terminal process request was rejected before execution."
            )
        }
    }

    func activities(runIDs: Set<String>) async -> [String: MessageTaskRunActivity] {
        await terminal.taskActivities(runIDs: runIDs)
    }

    func requestInspection(runID: String, terminalID: String) async -> Bool {
        await terminal.requestTaskInspection(runID: runID, terminalID: terminalID)
    }

    @discardableResult
    func cancel(ownerRunID: String) async -> Int {
        await terminal.cancel(ownerRunID: ownerRunID)
    }

    func cancelAll() async {
        _ = await terminal.cancelAllOwnedProcesses()
    }
}
