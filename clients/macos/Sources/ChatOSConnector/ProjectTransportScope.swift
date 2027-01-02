import Foundation

/// Reconstruct the same scope both before approval and at launch. Neither
/// command text nor a path in the candidate checkout can select a destination.
struct ProjectTransportScope: Sendable {
    let git: ProjectGitTransport?
    let target: DirectTaskRemoteTarget?

    static func resolve(_ arguments: [String: LocalAgentJSONValue],
                        context: NativeLocalAgentTaskExecutionContext) async throws -> Self? {
        let rejected = NativeLocalAgentPlatformToolError.projectToolRejected("项目连接参数或授权不匹配，命令未执行。")
        guard arguments["use_bound_ssh"] != nil || arguments["use_project_git"] != nil
                || arguments["git_push_branch"] != nil else { return nil }
        for key in ["use_bound_ssh", "use_project_git"] {
            if let value = arguments[key], case .bool = value { continue }
            if arguments[key] != nil { throw rejected }
        }
        let ssh = arguments["use_bound_ssh"] == .bool(true)
        let useGit = arguments["use_project_git"] == .bool(true)
        if !ssh && !useGit && arguments["git_push_branch"] == nil { return nil }
        let auth = context.toolAuthorization
        guard let scope = context.toolScope, scope.terminalScope != nil, auth.allows("execute_command"),
              arguments["service_name"] == nil else { throw rejected }
        if ssh {
            guard let target = scope.remoteTarget, target.id == context.remoteConnectionID,
                  auth.allows("remote_connection_controller_run_command") else { throw rejected }
        }
        var git: ProjectGitTransport?
        if useGit || arguments["git_push_branch"] != nil {
            guard useGit, context.projectID != nil, auth.allows("project_git_snapshot"),
                  let pin = scope.gitOriginPin else { throw rejected }
            var branch: String?
            if let push = arguments["git_push_branch"] {
                guard case let .string(name) = push, auth.allowsProjectWrite, auth.ownedPaths.isEmpty else { throw rejected }
                branch = name
            }
            do {
                git = try await ProjectGitTransport.resolve(root: context.executionRootURL, pin: pin, branch: branch)
            } catch is CancellationError { throw CancellationError() }
            catch let error as NativeLocalAgentPlatformToolError { throw error }
            catch { throw rejected }
        }
        return .init(git: git, target: ssh ? scope.remoteTarget : nil)
    }
}
