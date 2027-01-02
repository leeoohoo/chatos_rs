import ChatOSCodeReadWorkerClient
import ChatOSCodeReadWorkerProtocol
import ChatOSCore
import Foundation

public struct PreparedLocalProjectImport: Sendable, Equatable {
    public let draft: LocalProjectDraft
    public let absolutePath: String
}

/// Host entrypoint for local CRUD. Never creates or updates a remote project.
public actor NativeLocalProjectsService:
    ProjectContextLoading,
    ProjectRemovalServicing,
    PluginApplicationContextProviding
{
    private let connector: NativeLocalConnectorService
    private let databaseURL: URL
    private let managedProjectsRootURL: URL
    private let codeReadWorker: any CodeReadWorkerExecuting
    private var store: PostgresProjectRegistry?

    public init(
        connector: NativeLocalConnectorService,
        databaseURL: URL,
        managedProjectsRootURL: URL? = nil,
        codeReadWorker: any CodeReadWorkerExecuting = CodeReadWorkerProcessClient.shared
    ) {
        self.connector = connector
        self.databaseURL = databaseURL
        self.managedProjectsRootURL = managedProjectsRootURL
            ?? databaseURL.deletingLastPathComponent()
                .appendingPathComponent("Projects", isDirectory: true)
        self.codeReadWorker = codeReadWorker
    }

    public func registry() throws -> PostgresProjectRegistry {
        if let store { return store }
        let opened = try PostgresProjectRegistry(databaseURL: databaseURL)
        store = opened
        return opened
    }

    public func deviceID(ownerUserID: String) async throws -> String? {
        try await connector.localProjectDeviceID(ownerUserID: ownerUserID)
    }

    public func pluginContext(ownerUserID: String, projectID: String) async throws -> LocalConnectorPluginApplicationContext {
        let registry = try registry()
        let record = try await activeRecordWithCurrentBinding(
            registry: registry,
            ownerUserID: ownerUserID,
            projectID: projectID
        )
        guard let deviceID = try await connector.localProjectDeviceID(ownerUserID: ownerUserID) else {
            throw NativeConnectorError.workspaceUnavailable
        }
        guard try await registry.get(ownerUserID: ownerUserID, id: projectID) == record else {
            throw ProjectRegistryError.revisionConflict
        }
        return .init(projectID: record.id, projectName: record.draft.name, projectRoot: try record.localRootURI(deviceID: deviceID))
    }

    public func projectContext(ownerUserID: String, projectID: String) async throws -> ProjectContextSnapshot {
        let registry = try registry()
        let record = try await activeRecordWithCurrentBinding(
            registry: registry,
            ownerUserID: ownerUserID,
            projectID: projectID
        )
        guard let deviceID = try await connector.localProjectDeviceID(ownerUserID: ownerUserID) else {
            throw NativeConnectorError.workspaceUnavailable
        }
        guard try await registry.get(ownerUserID: ownerUserID, id: projectID) == record else {
            throw ProjectRegistryError.revisionConflict
        }
        return try ProjectContextSnapshot(record: record, deviceID: deviceID)
    }

    func taskRoot(owner: String, context: LocalConnectorPluginApplicationContext) async throws -> URL {
        guard let path = context.projectRoot else { throw NativeConnectorError.workspaceUnavailable }
        return try await connector.projectFileRoot(ownerUserID: owner, projectRootPath: path)
    }

    public func cleanupStalePluginDeliveryFiles(ownerUserID: String) async {
        guard let registry = try? registry(),
              let projects = try? await registry.list(ownerUserID: ownerUserID),
              let deviceID = try? await connector.localProjectDeviceID(ownerUserID: ownerUserID) else { return }
        for project in projects {
            guard !Task.isCancelled else { return }
            guard let path = try? project.localRootURI(deviceID: deviceID),
                  let root = try? await connector.projectFileRoot(ownerUserID: ownerUserID, projectRootPath: path),
                  FileManager.default.fileExists(atPath: root.appendingPathComponent(
                    ChatOSCodeReadWorkerProtocol.pluginDeliveryStagingPath, isDirectory: true
                  ).path) else { continue }
            let maintenance = NativeLocalTemporaryFileMaintenanceService(rootURL: root, codeReadWorker: codeReadWorker)
            _ = try? await maintenance.cleanupStalePluginDeliveryFiles()
        }
    }

    /// Re-pairing creates a new device/workspace grant while the project registry
    /// intentionally survives. Repair only projects that can be proven to use the current
    /// root-filesystem grant; project-specific workspace changes still require explicit input.
    public func repairRootWorkspaceBindings(ownerUserID: String) async throws {
        let registry = try registry()
        let records = try await registry.list(ownerUserID: ownerUserID, includeInactive: false)
        for record in records {
            do {
                _ = try await activeRecordWithCurrentBinding(
                    registry: registry,
                    ownerUserID: ownerUserID,
                    projectID: record.id
                )
            } catch NativeConnectorError.workspaceUnavailable, NativeWorkspaceFilesystemError.notFound,
                    NativeWorkspaceFilesystemError.notDirectory {
                // A missing or disconnected project must not block repair of other projects.
                continue
            } catch ProjectRegistryError.revisionConflict, ProjectRegistryError.duplicateDirectory {
                continue
            }
        }
    }

    public func create(ownerUserID: String, draft: LocalProjectDraft) async throws -> WorkspaceProject {
        let binding = try await connector.projectDirectoryWithAliases(ownerUserID: ownerUserID, draft: draft)
        try Task.checkCancellation()
        let record = try await registry().create(
            ownerUserID: ownerUserID, draft: draft, aliases: binding.aliases, rootIdentity: binding.rootIdentity
        )
        // Do not turn a successful write into an apparent failure if pairing changes after commit.
        let deviceID = try? await connector.localProjectDeviceID(ownerUserID: ownerUserID)
        return WorkspaceProject(id: record.id, name: draft.name,
                                rootPath: try record.localRootURI(deviceID: deviceID),
                                displayRootPath: binding.absolutePath, latestConversationID: nil,
                                projectContext: try deviceID.map { try ProjectContextSnapshot(record: record, deviceID: $0) })
    }

    /// Creates a host-owned project directory beneath ChatOS's managed projects folder.
    /// Agent tools provide only display metadata; neither an absolute path nor a workspace id is
    /// accepted from the model.
    public func createInDefaultWorkspace(
        ownerUserID: String,
        name: String,
        description: String = ""
    ) async throws -> WorkspaceProject {
        try ProjectRegistryValidation.identifier(name, field: "name")
        let status = try await connector.fetchStatus()
        guard status.user?.id == ownerUserID,
              let workspace = Self.mostSpecificWorkspace(
                containing: managedProjectsRootURL,
                workspaces: status.workspaces
              ),
              let projectsRelativeRoot = Self.relativePath(
                of: managedProjectsRootURL,
                inside: workspace
              ) else {
            throw NativeConnectorError.workspaceUnavailable
        }
        let baseName = Self.safeProjectDirectoryName(name)
        var directoryName = baseName
        var suffix = 2
        while true {
            let relativeRoot = projectsRelativeRoot == "."
                ? directoryName
                : "\(projectsRelativeRoot)/\(directoryName)"
            do {
                let creation = try await codeReadWorker.execute(
                    operation: "project_create_directory_v1",
                    arguments: [
                        "path": .string(relativeRoot),
                        "create_only": .bool(true),
                    ],
                    projectRoot: URL(
                        fileURLWithPath: workspace.absoluteRoot,
                        isDirectory: true
                    ),
                    requestCWD: nil,
                    defaultToolRoot: nil,
                    ripgrepURL: nil
                )
                guard case let .object(createdDirectory) = creation,
                      case let .string(createdDevice)? = createdDirectory["device"],
                      case let .string(createdInode)? = createdDirectory["inode"],
                      UInt64(createdDevice) != nil,
                      UInt64(createdInode) != nil else {
                    throw CodeReadWorkerProcessClientError.invalidResponse
                }
                let draft = LocalProjectDraft(
                    name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                    description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                    workspaceID: workspace.id,
                    relativeRoot: relativeRoot
                )
                do {
                    return try await create(ownerUserID: ownerUserID, draft: draft)
                } catch {
                    let isRegistered = (try? await registry().containsRegisteredPath(
                        workspaceID: draft.workspaceID,
                        relativeRoot: draft.relativeRoot
                    )) ?? true
                    if !isRegistered {
                        _ = try? await codeReadWorker.execute(
                            operation: "project_delete_entry_v1",
                            arguments: [
                                "path": .string(relativeRoot),
                                "recursive": .bool(false),
                                "expected_device": .string(createdDevice),
                                "expected_inode": .string(createdInode),
                            ],
                            projectRoot: URL(
                                fileURLWithPath: workspace.absoluteRoot,
                                isDirectory: true
                            ),
                            requestCWD: nil,
                            defaultToolRoot: nil,
                            ripgrepURL: nil
                        )
                    }
                    throw error
                }
            } catch let error as CodeReadWorkerProcessClientError {
                guard case let .requestRejected(code, _) = error,
                      code == "already_exists" else { throw error }
                directoryName = "\(baseName)-\(suffix)"
                suffix += 1
            }
        }
    }

    /// Resolves an existing directory into host-owned project metadata without moving, copying,
    /// creating, or linking anything. The selected directory itself cannot be a symbolic link and
    /// its resolved location must already be covered by a paired workspace.
    public func prepareExistingDirectoryImport(
        ownerUserID: String,
        absolutePath: String,
        name: String?,
        description: String = ""
    ) async throws -> PreparedLocalProjectImport {
        _ = try await connector.localProjectDeviceID(ownerUserID: ownerUserID)
        let requestedPath = absolutePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard requestedPath.hasPrefix("/"),
              requestedPath == absolutePath,
              requestedPath.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ProjectRegistryError.invalidField("absolutePath")
        }
        let requestedURL = URL(
            fileURLWithPath: requestedPath,
            isDirectory: true
        ).standardizedFileURL
        guard FileManager.default.fileExists(atPath: requestedURL.path) else {
            throw ProjectRegistryError.notFound
        }
        let values = try requestedURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true else {
            throw ProjectRegistryError.invalidField("absolutePath.symbolicLink")
        }
        guard values.isDirectory == true else {
            throw ProjectRegistryError.invalidField("absolutePath")
        }
        let status = try await connector.fetchStatus()
        guard status.user?.id == ownerUserID,
              let workspace = Self.mostSpecificWorkspace(
                containing: requestedURL,
                workspaces: status.workspaces
              ),
              let relativePath = Self.relativePath(of: requestedURL, inside: workspace) else {
            throw NativeConnectorError.workspaceUnavailable
        }
        let projectName = (name ?? requestedURL.lastPathComponent)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let draft = LocalProjectDraft(
            name: projectName,
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            workspaceID: workspace.id,
            relativeRoot: relativePath == "." ? "" : relativePath
        )
        try draft.validate()
        return .init(draft: draft, absolutePath: requestedURL.path)
    }

    /// Revalidates a previously prepared import at Human approval time, then registers the same
    /// existing directory. The filesystem directory itself is never modified.
    public func createFromExistingDirectory(
        ownerUserID: String,
        draft: LocalProjectDraft,
        absolutePath: String
    ) async throws -> WorkspaceProject {
        let prepared = try await prepareExistingDirectoryImport(
            ownerUserID: ownerUserID,
            absolutePath: absolutePath,
            name: draft.name,
            description: draft.description
        )
        guard prepared.draft == draft, prepared.absolutePath == absolutePath else {
            throw ProjectRegistryError.revisionConflict
        }
        return try await create(ownerUserID: ownerUserID, draft: draft)
    }

    public func rename(ownerUserID: String, id: String, name: String, expectedRevision: Int64) async throws {
        guard let old = try await registry().get(ownerUserID: ownerUserID, id: id) else { throw ProjectRegistryError.notFound }
        let draft = LocalProjectDraft(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                      description: old.draft.description, workspaceID: old.draft.workspaceID,
                                      relativeRoot: old.draft.relativeRoot)
        _ = try await registry().update(ownerUserID: ownerUserID, id: id, expectedRevision: expectedRevision,
                                       draft: draft, status: old.status)
    }

    public func projectRecord(
        ownerUserID: String,
        projectID: String
    ) async throws -> LocalProjectRecord? {
        try await registry().get(ownerUserID: ownerUserID, id: projectID)
    }

    public func removeProject(
        ownerUserID: String,
        projectID: String,
        expectedRevision: Int64
    ) async throws {
        try await remove(
            ownerUserID: ownerUserID,
            id: projectID,
            expectedRevision: expectedRevision
        )
    }

    public func remove(ownerUserID: String, id: String, expectedRevision: Int64) async throws {
        guard let old = try await registry().get(ownerUserID: ownerUserID, id: id) else { throw ProjectRegistryError.notFound }
        _ = try await registry().update(ownerUserID: ownerUserID, id: id, expectedRevision: expectedRevision,
                                       draft: old.draft, status: .removed)
    }

    private func activeRecordWithCurrentBinding(
        registry: PostgresProjectRegistry,
        ownerUserID: String,
        projectID: String
    ) async throws -> LocalProjectRecord {
        guard let record = try await registry.get(ownerUserID: ownerUserID, id: projectID),
              record.status == .active else {
            throw ProjectRegistryError.notFound
        }
        let binding: ProjectDirectoryBinding
        do {
            binding = try await connector.validateLocalProjectDirectory(ownerUserID: ownerUserID, draft: record.draft)
        } catch NativeConnectorError.workspaceUnavailable {
            guard let identity = try await registry.rootIdentity(for: record) else {
                throw NativeConnectorError.workspaceUnavailable
            }
            let workspace = try await connector.reauthorizedRootWorkspace(
                ownerUserID: ownerUserID, relativePath: record.draft.relativeRoot, expectedIdentity: identity
            )
            return try await registry.rebindRootProject(record, to: workspace.id, expectedIdentity: identity)
        }
        // Older registrations may acquire proof only while their original grant is still valid.
        if let identity = await connector.rootProjectIdentity(for: binding) {
            try await registry.rememberRootIdentity(identity, for: record)
        }
        return record
    }

    private static func safeProjectDirectoryName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbidden = CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
        let scalars = trimmed.unicodeScalars.map { forbidden.contains($0) ? "-" : String($0) }
        let collapsed = scalars.joined()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        let value = String(collapsed.prefix(80))
        return value.isEmpty ? "ChatOS-Project" : value
    }

    private static func mostSpecificWorkspace(
        containing targetURL: URL,
        workspaces: [LocalConnectorWorkspace]
    ) -> LocalConnectorWorkspace? {
        workspaces
            .filter { relativePath(of: targetURL, inside: $0) != nil }
            .max {
                canonicalPath($0.absoluteRoot).count < canonicalPath($1.absoluteRoot).count
            }
    }

    fileprivate static func relativePath(
        of targetURL: URL,
        inside workspace: LocalConnectorWorkspace
    ) -> String? {
        let targetPath = targetURL.standardizedFileURL.resolvingSymlinksInPath().path
        let rootPath = canonicalPath(workspace.absoluteRoot)
        if targetPath == rootPath { return "." }
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        guard targetPath.hasPrefix(prefix) else { return nil }
        let relative = String(targetPath.dropFirst(prefix.count))
        return relative.isEmpty ? "." : relative
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }
}

public struct AccountLocalProjectCreator: LocalProjectCreating {
    private let ownerUserID: String
    private let service: NativeLocalProjectsService

    public init(ownerUserID: String, service: NativeLocalProjectsService) {
        self.ownerUserID = ownerUserID
        self.service = service
    }

    public func createProject(_ draft: LocalProjectDraft) async throws -> WorkspaceProject {
        try await service.create(ownerUserID: ownerUserID, draft: draft)
    }
}

extension NativeLocalConnectorService {
    public func localProjectDeviceID(ownerUserID: String) throws -> String? {
        guard pairingMatchesCurrentDeployment,
              state.user?.id == ownerUserID else {
            throw ProjectRegistryError.storage("本机工作区不属于当前环境或账户，请重新配对。")
        }
        if let deviceID = state.deviceID { try ProjectRegistryValidation.routeIdentifier(deviceID, field: "deviceID") }
        return state.deviceID
    }

    func projectDirectoryWithAliases(
        ownerUserID: String, draft: LocalProjectDraft
    ) throws -> (absolutePath: String, aliases: [String: String], rootIdentity: RootProjectIdentity?) {
        let binding = try validateLocalProjectDirectory(ownerUserID: ownerUserID, draft: draft)
        var aliases: [String: String] = [:]
        let url = URL(fileURLWithPath: binding.absolutePath, isDirectory: true)
        for workspace in state.workspaces {
            guard let path = NativeLocalProjectsService.relativePath(of: url, inside: workspace) else { continue }
            let root = path == "." ? "" : path
            if workspace.id != draft.workspaceID || root != draft.relativeRoot { aliases[workspace.id] = root }
        }
        return (binding.absolutePath, aliases, rootProjectIdentity(for: binding))
    }

    func rootProjectIdentity(for binding: ProjectDirectoryBinding) -> RootProjectIdentity? {
        guard !binding.relativeRoot.isEmpty,
              let workspace = state.workspaces.first(where: {
                  $0.id == binding.workspaceID && $0.fingerprint == binding.workspaceFingerprint
              }) else { return nil }
        return RootProjectIdentity(
            workspaceRoot: workspace.absoluteRoot, directory: URL(fileURLWithPath: binding.absolutePath)
        )
    }

    func validateLocalProjectDirectory(ownerUserID: String, draft: LocalProjectDraft) throws -> ProjectDirectoryBinding {
        try draft.validate()
        _ = try localProjectDeviceID(ownerUserID: ownerUserID)
        guard let workspace = state.workspaces.first(where: { $0.id == draft.workspaceID }) else {
            throw NativeConnectorError.workspaceUnavailable
        }
        let url = try NativeWorkspaceFilesystem(workspace: workspace).resolveExistingURL(draft.relativeRoot.isEmpty ? "." : draft.relativeRoot)
        guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw NativeWorkspaceFilesystemError.notDirectory
        }
        return .init(workspaceID: workspace.id, relativeRoot: draft.relativeRoot,
                     absolutePath: url.path, workspaceFingerprint: workspace.fingerprint)
    }

}
