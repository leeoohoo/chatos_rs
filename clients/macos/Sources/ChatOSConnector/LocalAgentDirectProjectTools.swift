import ChatOSAgentRuntime
import ChatOSCore
import Foundation

public struct LocalAgentDirectProjectTools: AgentToolProvider, Sendable {
    static let readToolNames: Set<String> = ["list_dir", "search_text", "read_file_range"]
    let context: LocalAgentChatRunContext
    let projectsService: NativeLocalProjectsService
    let connector: NativeLocalConnectorService
    let productSkills: ProductToolSkillSession
    let groupStore: PostgresAgentGroupChatStore?
    let workspaceID: (@Sendable () async throws -> String?)?
    var documentReferences: LocalAgentRunReferenceVault?

    public init(
        context: LocalAgentChatRunContext,
        projectsService: NativeLocalProjectsService,
        connector: NativeLocalConnectorService,
        productSkills: ProductToolSkillSession,
        workspaceID: (@Sendable () async throws -> String?)? = nil,
        groupStore: PostgresAgentGroupChatStore? = nil
    ) {
        self.context = context
        self.projectsService = projectsService
        self.connector = connector
        self.productSkills = productSkills
        self.groupStore = groupStore
        self.workspaceID = workspaceID
    }

    public func definitions() async throws -> [AgentToolDefinition] {
        guard context.messageTools.contains(.projectRead) else { return [] }
        return try await projectReadDefinitions()
    }

    private func projectReadDefinitions() async throws -> [AgentToolDefinition] {
        try await productSkills.register(providerID: ProductToolProviderID.projectRead,
                                         skillBindingID: ProductToolSkillBindingID.projectRead)
        return try NativeMCPCodeReadTools.toolDefinitions(language: productSkills.promptLanguage).compactMap { definition -> AgentToolDefinition? in
            guard case let .object(tool) = definition,
                  case let .string(name)? = tool["name"], Self.readToolNames.contains(name),
                  case let .string(description)? = tool["description"],
                  case var .object(schema)? = tool["inputSchema"],
                  case var .object(properties)? = schema["properties"] else { return nil }
            properties["project_slot"] = .object([
                "type": .string("integer"), "minimum": .number(1),
                "maximum": .number(Double(context.selectedProjects?.count ?? 1))
            ])
            schema["properties"] = .object(properties)
            let attachment = name == "read_file_range" && documentReferences != nil
                ? LocalAgentPromptCatalog.render(.projectMarkdown, language: productSkills.promptLanguage) : ""
            return .init(
                name: name, description: [
                    description, attachment, LocalAgentPromptCatalog.render(.projectSlot, language: productSkills.promptLanguage),
                ].filter { !$0.isEmpty }.joined(separator: " "),
                schema: try JSONEncoder().encode(NativeJSONValue.object(schema)),
                providerID: ProductToolProviderID.projectRead, skillBindingID: ProductToolSkillBindingID.projectRead
            )
        }
    }

    func readProject(
        _ project: ProjectAgentMessageProject, operation: String, arguments: [String: NativeJSONValue]
    ) async throws -> NativeJSONValue {
        let root = try await projectRoot(project)
        return try await NativeCodeReadWorkerBridge.execute(
            name: operation, arguments: arguments, projectRoot: root, requestCWD: nil, defaultToolRoot: nil
        )
    }

    func projectRoot(_ project: ProjectAgentMessageProject) async throws -> URL {
        guard context.selectedProjects?.contains(project) == true else { throw AgentGroupChatError.permissionDenied }
        let projectContext = try await projectsService.pluginContext(ownerUserID: context.ownerUserID, projectID: project.id)
        guard let rootPath = projectContext.projectRoot else { throw NativeConnectorError.workspaceUnavailable }
        return try await connector.conversationFileRoot(
            ownerUserID: context.ownerUserID, conversationID: context.roomID, projectRootPath: rootPath
        )
    }

    func requireGroupReadAccess() async throws {
        if context.isGroupChat {
            let owner = context.ownerUserID
            guard let groupStore, await connector.state.user?.id == owner,
                  try await groupStore.canReadAgentHistory(context: context, roomID: context.roomID),
                  let delivery = try await groupStore.delivery(ownerUserID: owner, deliveryID: context.deliveryID),
                  delivery.status == .running, delivery.targetAgentID == context.agentID, delivery.roomID == context.roomID,
                  delivery.messageID == context.triggerMessageID,
                  try await groupStore.message(ownerUserID: owner, roomID: context.roomID,
                                               messageID: delivery.messageID)?.selectedProjects == context.selectedProjects
            else { throw AgentGroupChatError.permissionDenied }
        }
    }

    public func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        try await requireGroupReadAccess()
        let args = try LocalAgentChatToolProvider.arguments(call)
        guard context.messageTools.contains(.projectRead), let selection = context.selectedProjects,
              Self.readToolNames.contains(call.name) else { return .failure("项目工具不可用。") }
        let slot = try LocalAgentChatToolProvider.optionalInteger(args, key: "project_slot")
        let resolved: [(offset: Int, element: ProjectAgentMessageProject)]
        if let slot {
            guard slot > 0, slot <= Int64(selection.count) else {
                return .failure("项目编号不在本轮选择范围内。")
            }
            let index = Int(slot - 1)
            resolved = [(index, selection[index])]
        } else {
            resolved = Array(selection.enumerated())
        }
        if call.name == "read_file_range", resolved.count != 1 {
            return .failure("多项目消息读取文件时请指定一个项目编号。")
        }
        var arguments = try JSONDecoder().decode([String: NativeJSONValue].self, from: Data(call.arguments.utf8))
        arguments.removeValue(forKey: "project_slot")
        var results: [NativeJSONValue] = []
        for (offset, project) in resolved {
            var result: [String: NativeJSONValue] = [
                "project_slot": .number(Double(offset + 1)), "project_name": .string(project.name)
            ]
            do {
                let output = try await readProject(project, operation: call.name, arguments: arguments)
                result["result"] = output
                if call.name == "read_file_range", let documentReferences,
                   case let .object(fields) = output, case let .string(path)? = fields["path"],
                   ["md", "markdown"].contains((path as NSString).pathExtension.lowercased()),
                   case let .string(hash)? = fields["sha256"] {
                    result["project_file_ref"] = .string(await documentReferences.projectFileReference(
                        .init(projectID: project.id, path: path, sha256: hash)
                    ))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                result["error"] = .string("项目或所请求的路径当前无法读取。")
            }
            results.append(.object(result))
        }
        return .init(String(decoding: try JSONEncoder().encode(results), as: UTF8.self))
    }
}
