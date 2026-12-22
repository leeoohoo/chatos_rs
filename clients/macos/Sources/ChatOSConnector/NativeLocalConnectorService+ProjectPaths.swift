import ChatOSCore
import Foundation

struct NativeResolvedProjectPath: Sendable {
    var workspace: LocalConnectorWorkspace
    var relativePath: String
    var absoluteURL: URL
    var logicalPrefix: String?

    func logicalPath(for relativePath: String) -> String {
        guard let logicalPrefix else {
            if relativePath == "." { return absoluteURL.path }
            let root = workspace.absoluteRoot.hasSuffix("/")
                ? String(workspace.absoluteRoot.dropLast())
                : workspace.absoluteRoot
            return root + "/" + relativePath
        }
        return relativePath == "." ? logicalPrefix : logicalPrefix + "/" + relativePath
    }
}

extension NativeLocalConnectorService {
    public func conversationFileRoot(
        ownerUserID: String, conversationID: String, projectRootPath: String?
    ) throws -> URL {
        guard state.user?.id == ownerUserID, !conversationID.isEmpty else {
            throw NativeConnectorError.workspaceUnavailable
        }
        if let projectRootPath {
            return try projectFileRoot(ownerUserID: ownerUserID, projectRootPath: projectRootPath)
        }
        return try taskExecutionConversationRoot(
            ownerUserID: ownerUserID, conversationID: conversationID
        )
    }

    public func projectFileRoot(ownerUserID: String, projectRootPath: String) throws -> URL {
        guard state.user?.id == ownerUserID else { throw NativeConnectorError.workspaceUnavailable }
        return try resolveProjectPath(projectRootPath).absoluteURL
    }

    func resolveProjectPath(_ rawPath: String) throws -> NativeResolvedProjectPath {
        let value = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw NativeConnectorError.workspaceUnavailable }

        if let components = URLComponents(string: value),
           components.scheme?.lowercased() == "local",
           components.host?.lowercased() == "connector" {
            let parts = components.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard parts.count >= 2 else { throw NativeConnectorError.workspaceUnavailable }
            let deviceID = parts[0]
            let workspaceID = parts[1]
            guard deviceID == state.deviceID else {
                throw NativeConnectorError.workspaceUnavailable
            }
            let relative = parts.dropFirst(2).joined(separator: "/")
            guard let workspace = state.workspaces.first(where: { $0.id == workspaceID }) else {
                // A bare URI carries no proof of the original directory. The project
                // service can issue a new URI after verifying its persisted binding.
                throw NativeConnectorError.workspaceUnavailable
            }
            let filesystem = NativeWorkspaceFilesystem(workspace: workspace)
            let absoluteURL = try filesystem.resolveExistingURL(relative.isEmpty ? "." : relative)
            let prefix = "local://connector/\(deviceID)/\(workspaceID)"
            return .init(
                workspace: workspace,
                relativePath: relative.isEmpty ? "." : relative,
                absoluteURL: absoluteURL,
                logicalPrefix: prefix
            )
        }

        let candidate = URL(fileURLWithPath: value).standardizedFileURL.resolvingSymlinksInPath()
        guard let workspace = state.workspaces.first(where: { workspace in
            let root = URL(fileURLWithPath: workspace.absoluteRoot).standardizedFileURL.resolvingSymlinksInPath()
            let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
            return candidate.path == root.path || candidate.path.hasPrefix(prefix)
        }) else {
            throw NativeConnectorError.workspaceUnavailable
        }
        let root = URL(fileURLWithPath: workspace.absoluteRoot).standardizedFileURL.resolvingSymlinksInPath()
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let relative = candidate.path == root.path ? "." : String(candidate.path.dropFirst(prefix.count))
        return .init(
            workspace: workspace,
            relativePath: relative,
            absoluteURL: candidate,
            logicalPrefix: nil
        )
    }

    func reauthorizedRootWorkspace(
        ownerUserID: String, relativePath: String, expectedIdentity: String
    ) throws -> LocalConnectorWorkspace {
        guard try localProjectDeviceID(ownerUserID: ownerUserID) != nil, !relativePath.isEmpty,
              let workspace = state.workspaces.filter({ $0.absoluteRoot == "/" }).min(by: { $0.id < $1.id }),
              let url = try? NativeWorkspaceFilesystem(workspace: workspace).resolveExistingURL(relativePath),
              RootProjectIdentity(workspaceRoot: workspace.absoluteRoot, directory: url)?.digest == expectedIdentity
        else { throw NativeConnectorError.workspaceUnavailable }
        return workspace
    }
}
