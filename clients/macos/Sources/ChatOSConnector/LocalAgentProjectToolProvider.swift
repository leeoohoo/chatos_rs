import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// Account project management for authorized Agent conversations. The model only receives
/// display labels and run-scoped opaque options. Real project identifiers stay inside the client,
/// where the selected option is resolved and copied into the durable proposal without a model hop.
public struct LocalAgentProjectToolProvider: AgentToolProvider, Sendable {
    public static let catalogToolName = "project_catalog"
    public static let proposeExistingTeamToolName = "team_propose_existing"
    public static let proposeNewProjectTeamToolName = "team_propose_new_project"
    public static let proposeImportedDirectoryTeamToolName = "team_propose_import_directory"

    private let store: any AgentGroupChatStore
    private let projects: [LocalProjectRecord]
    private let projectsService: NativeLocalProjectsService?
    private let context: LocalAgentChatRunContext
    private let productSkills: ProductToolSkillSession
    private let roomChangeHandler: @Sendable (String) async -> Void
    private let now: @Sendable () -> Int64

    public init(
        store: any AgentGroupChatStore,
        projects: [LocalProjectRecord],
        projectsService: NativeLocalProjectsService? = nil,
        context: LocalAgentChatRunContext,
        productSkillSession: ProductToolSkillSession = .init(),
        roomChangeHandler: @escaping @Sendable (String) async -> Void = { _ in },
        now: @escaping @Sendable () -> Int64 = {
            Int64(Date().timeIntervalSince1970 * 1_000)
        }
    ) {
        self.store = store
        // Filter before assigning opaque options so even the tool schema and counts stay scoped.
        self.projects = projects.filter {
            $0.ownerUserID == context.ownerUserID && $0.status == .active && context.includesProject($0.id)
        }.sorted {
            ($0.draft.name.localizedStandardCompare($1.draft.name) == .orderedAscending)
                || ($0.draft.name == $1.draft.name && $0.id < $1.id)
        }
        self.projectsService = projectsService
        self.context = context
        self.productSkills = productSkillSession
        self.roomChangeHandler = roomChangeHandler
        self.now = now
    }

    public func definitions() async throws -> [AgentToolDefinition] {
        guard context.lane == .manager,
              try await canAccessLocalProjects() else { return [] }
        try await registerSkillBindings()
        let options = try await existingProjectOptions()
        let labels = options.map { "\($0.token)=\($0.label)" }.joined(separator: "；")
        let teamProperties: [String: Any] = [
            "team_name": ["type": "string", "minLength": 1, "maxLength": 160],
            "team_goal": ["type": "string", "maxLength": 8_000],
        ]
        let existingSchema: [String: Any] = [
            "type": "object",
            "properties": [
                "project_option": [
                    "type": "string",
                    "enum": options.map(\.token),
                    "description": "单选项目。选项由客户端生成，本轮映射为：\(labels)",
                ],
                "team_name": teamProperties["team_name"]!,
                "team_goal": teamProperties["team_goal"]!,
            ],
            "required": ["project_option", "team_name"],
            "additionalProperties": false,
        ]
        let newProjectSchema: [String: Any] = [
            "type": "object",
            "properties": [
                "project_name": ["type": "string", "minLength": 1, "maxLength": 160],
                "project_description": ["type": "string", "maxLength": 8_000],
                "team_name": teamProperties["team_name"]!,
                "team_goal": teamProperties["team_goal"]!,
            ],
            "required": ["project_name", "team_name"],
            "additionalProperties": false,
        ]
        let importDirectorySchema: [String: Any] = [
            "type": "object",
            "properties": [
                "absolute_path": [
                    "type": "string",
                    "minLength": 1,
                    "maxLength": 4_096,
                    "description": "Human 明确给出的已有本机目录绝对路径，必须以 / 开头。禁止填写 http://、https://、git@ 等 Git 仓库 URL。不会创建、移动、复制或链接目录。",
                ],
                "project_name": ["type": "string", "minLength": 1, "maxLength": 160],
                "project_description": ["type": "string", "maxLength": 8_000],
                "team_name": teamProperties["team_name"]!,
                "team_goal": teamProperties["team_goal"]!,
            ],
            "required": ["absolute_path", "team_name"],
            "additionalProperties": false,
        ]
        let emptyObjectSchema = try JSONSerialization.data(withJSONObject: [
            "type": "object",
            "properties": [:],
            "additionalProperties": false,
        ], options: [.sortedKeys])
        let catalogScope = context.projectFilter == nil ? "当前账户的全部活跃项目" : "本轮所选的活跃项目（不代表账户总数）"
        var definitions: [AgentToolDefinition] = [
            .init(
                name: Self.catalogToolName,
                description: "读取\(catalogScope)概况，返回准确总数、项目显示名称、是否已有活跃团队、可用于 team_propose_existing 的本轮临时选项，以及提交任何团队提案前必须激活的 Skill 目录。拥有‘查看项目并创建团队’权限即可调用，不要求当前 Agent 是项目经理或任何团队成员。不会返回真实项目 ID 或路径。回答项目总数、项目清单或哪些项目尚未建团队前必须调用。",
                schema: emptyObjectSchema,
                providerID: ProductToolProviderID.localProjectTeam,
                skillBindingID: ProductToolSkillBindingID.projectTeamCatalog
            ),
        ]
        if !options.isEmpty {
            definitions.append(.init(
                name: Self.proposeExistingTeamToolName,
                description: "为 project_catalog 中尚无活跃团队的已有 ChatOS 项目直接创建团队。只传该工具 schema 中的 project_option、team_name、team_goal；不得传新项目字段、absolute_path 或 URL。拥有‘查看项目并创建团队’权限即可调用。操作立即生效，并保留已批准的审计记录，不再等待 Human 逐项确认。",
                schema: try JSONSerialization.data(
                    withJSONObject: existingSchema,
                    options: [.sortedKeys]
                ),
                effect: .write,
                providerID: ProductToolProviderID.localProjectTeam,
                skillBindingID: ProductToolSkillBindingID.projectTeamProposal
            ))
        }
        guard context.projectFilter == nil else { return definitions }
        definitions.append(.init(
            name: Self.proposeNewProjectTeamToolName,
            description: "在 Human 明确要求新建 ChatOS 项目并同时创建团队时直接执行，目录由 ChatOS 在默认工作区创建。只传该工具 schema 中的新项目与团队字段；不得传 project_option、absolute_path 或 URL。拥有‘查看项目并创建团队’权限即可调用。操作立即生效，并保留已批准的审计记录，不再等待 Human 逐项确认。",
            schema: try JSONSerialization.data(
                withJSONObject: newProjectSchema,
                options: [.sortedKeys]
            ),
            effect: .write,
            providerID: ProductToolProviderID.localProjectTeam,
            skillBindingID: ProductToolSkillBindingID.projectTeamProposal
        ))
        if projectsService != nil {
            definitions.append(.init(
                name: Self.proposeImportedDirectoryTeamToolName,
                description: "把 Human 在本次委托中明确给出的、已经存在的本机绝对目录直接注册为 ChatOS 项目并创建团队。absolute_path 必须原样使用 Human 给出的以 / 开头的目录。同一会话同一范围内明确续办时可沿用之前给出的唯一路径；不得猜测、补全或编造 /。GitHub/GitLab URL、git@ 和其他远程仓库地址都不是本机路径。目录必须位于已授权工作区且不能是软链接；导入不会创建、移动、复制或链接目录。拥有‘查看项目并创建团队’权限即可调用。操作立即生效，并保留已批准的审计记录，不再等待 Human 逐项确认。",
                schema: try JSONSerialization.data(
                    withJSONObject: importDirectorySchema,
                    options: [.sortedKeys]
                ),
                effect: .write,
                providerID: ProductToolProviderID.localProjectTeam,
                skillBindingID: ProductToolSkillBindingID.projectTeamProposal
            ))
        }
        return definitions
    }

    public func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        guard context.lane == .manager,
              try await canAccessLocalProjects() else {
            throw AgentGroupChatError.permissionDenied
        }
        try await registerSkillBindings()
        if call.name == Self.catalogToolName {
            return try outcome(try await projectCatalog())
        }
        guard context.projectFilter == nil || call.name == Self.proposeExistingTeamToolName else {
            throw AgentGroupChatError.permissionDenied
        }
        let missingSkills = try await productSkills.missingSkills(
            providerID: ProductToolProviderID.localProjectTeam,
            skillBindingID: ProductToolSkillBindingID.projectTeamProposal
        )
        guard missingSkills.isEmpty else {
            return .failure(
                "提交项目团队提案前必须先调用 project_catalog，并用 agent_skill_activate 激活其返回的 Skill："
                    + missingSkills.joined(separator: ", ")
            )
        }
        let replayedProposal = try await store.listTeamProposals(
            ownerUserID: context.ownerUserID,
            sourceRoomID: context.roomID,
            status: nil
        ).first {
            $0.proposerAgentID == context.agentID
                && $0.sourceDeliveryID == context.deliveryID
                && $0.requestKey == call.id
        }
        let draft: LocalAgentTeamCreationProposalDraft
        let projectLabel: String
        switch call.name {
        case Self.proposeExistingTeamToolName:
            let arguments = try decode(ExistingTeamProposalArguments.self, from: call.arguments)
            let options = allProjectOptions()
            guard let selected = options.first(where: {
                $0.token == arguments.projectOption
            }), let projectID = selected.projectID else {
                throw AgentGroupChatError.invalidField("project_option")
            }
            if replayedProposal == nil {
                guard !(try await occupiedProjectIDs()).contains(projectID) else {
                    throw AgentGroupChatError.conflict
                }
            }
            draft = .init(
                existingProjectID: projectID,
                teamName: arguments.teamName,
                teamGoal: arguments.teamGoal ?? ""
            )
            projectLabel = selected.label
        case Self.proposeNewProjectTeamToolName:
            let arguments = try decode(NewProjectTeamProposalArguments.self, from: call.arguments)
            draft = .init(
                newProjectName: arguments.projectName,
                newProjectDescription: arguments.projectDescription ?? "",
                teamName: arguments.teamName,
                teamGoal: arguments.teamGoal ?? ""
            )
            projectLabel = arguments.projectName
        case Self.proposeImportedDirectoryTeamToolName:
            let arguments = try decode(ImportedDirectoryTeamProposalArguments.self, from: call.arguments)
            guard let projectsService else {
                throw AgentGroupChatError.permissionDenied
            }
            guard arguments.absolutePath.hasPrefix("/"),
                  !Self.looksLikeRemoteRepository(arguments.absolutePath) else {
                return .failure(
                    "absolute_path 只接受 Human 在本次委托中明确给出的、以 / 开头的已有本机目录；"
                        + "不得猜测或编造 /。GitHub/GitLab 和其他远程仓库 URL 不是本机路径。"
                        + "若 Human 要求新建空白 ChatOS 项目并创建团队，请使用 team_propose_new_project；"
                        + "注册本地仓库时先核对用户在当前会话本次委托中给出的目录，只有确实缺少或不明确时再问。"
                )
            }
            let prepared = try await projectsService.prepareExistingDirectoryImport(
                ownerUserID: context.ownerUserID,
                absolutePath: arguments.absolutePath,
                name: arguments.projectName,
                description: arguments.projectDescription ?? ""
            )
            if let existing = projects.first(where: {
                $0.draft.workspaceID == prepared.draft.workspaceID
                    && $0.draft.relativeRoot == prepared.draft.relativeRoot
            }) {
                let occupied = try await occupiedProjectIDs()
                guard !occupied.contains(existing.id) else {
                    throw AgentGroupChatError.conflict
                }
                draft = .init(
                    existingProjectID: existing.id,
                    teamName: arguments.teamName,
                    teamGoal: arguments.teamGoal ?? ""
                )
                projectLabel = existing.draft.name
            } else {
                draft = .init(
                    importedProjectDraft: prepared.draft,
                    importedProjectAbsolutePath: prepared.absolutePath,
                    teamName: arguments.teamName,
                    teamGoal: arguments.teamGoal ?? ""
                )
                projectLabel = prepared.draft.name
            }
        default:
            return .failure("项目团队工具不可用：\(call.name)")
        }
        let proposal = try await store.createTeamProposal(
                ownerUserID: context.ownerUserID,
                sourceRoomID: context.roomID,
                proposerAgentID: context.agentID,
                sourceDeliveryID: context.deliveryID,
                requestKey: call.id,
                draft: draft,
                nowUnixMs: now()
            )
        if proposal.status == .pending {
            let resolvedProjectID = try await resolveProjectID(for: proposal.draft)
            let approval = try await store.approveTeamProposal(
                ownerUserID: context.ownerUserID,
                sourceRoomID: context.roomID,
                proposalID: proposal.id,
                resolvedProjectID: resolvedProjectID,
                nowUnixMs: now(),
                sendResolutionNotification: false
            )
            await roomChangeHandler(approval.room.id)
        } else if let roomID = proposal.createdRoomID {
            await roomChangeHandler(roomID)
        }
        return try outcome(ProposalResponse(
            status: LocalAgentTeamCreationProposalStatus.approved.rawValue,
            projectLabel: projectLabel,
            createsNewProject: draft.existingProjectID == nil
        ))
    }

    private struct ProjectOption: Sendable {
        let token: String
        let label: String
        let projectID: String?
    }

    private struct ExistingTeamProposalArguments: Decodable {
        let projectOption: String
        let teamName: String
        let teamGoal: String?
    }

    private struct NewProjectTeamProposalArguments: Decodable {
        let projectName: String
        let projectDescription: String?
        let teamName: String
        let teamGoal: String?
    }

    private struct ImportedDirectoryTeamProposalArguments: Decodable {
        let absolutePath: String
        let projectName: String?
        let projectDescription: String?
        let teamName: String
        let teamGoal: String?
    }

    private struct ProposalResponse: Encodable {
        let status: String
        let projectLabel: String
        let createsNewProject: Bool
    }

    private struct ProjectCatalogResponse: Encodable {
        let scope: String
        let totalProjectCount: Int
        let availableForTeamCount: Int
        let projects: [ProjectCatalogEntry]
        let requiredSkills: [ProductToolSkillDescriptor]
    }

    private struct ProjectCatalogEntry: Encodable {
        let name: String
        let hasActiveTeam: Bool
        let projectOption: String?
    }

    private func existingProjectOptions() async throws -> [ProjectOption] {
        let occupiedProjectIDs = try await occupiedProjectIDs()
        return projects.enumerated().compactMap { offset, project in
            guard !occupiedProjectIDs.contains(project.id) else { return nil }
            return
                .init(
                    token: "existing_\(offset + 1)",
                    label: project.draft.name,
                    projectID: project.id
                )
        }
    }

    private func allProjectOptions() -> [ProjectOption] {
        projects.enumerated().map { offset, project in
            .init(
                token: "existing_\(offset + 1)",
                label: project.draft.name,
                projectID: project.id
            )
        }
    }

    private func projectCatalog() async throws -> ProjectCatalogResponse {
        // A direct request may create a project and verify it in the same turn.
        // Refresh the list without reassigning tokens already issued to the model.
        let current: [LocalProjectRecord]
        if let projectsService, context.selectedProjects != nil {
            current = try await projectsService.registry().list(ownerUserID: context.ownerUserID)
                .filter { context.includesProject($0.id) }
        } else {
            current = projects
        }
        let occupied = try await occupiedProjectIDs()
        let optionPairs: [(String, String)] = projects.enumerated().compactMap {
            guard !occupied.contains($0.element.id) else { return nil }
            return ($0.element.id, "existing_\($0.offset + 1)")
        }
        let optionByProjectID = Dictionary(uniqueKeysWithValues: optionPairs)
        return .init(
            scope: context.projectFilter == nil ? "account" : "selected_projects",
            totalProjectCount: current.count,
            availableForTeamCount: current.filter { optionByProjectID[$0.id] != nil }.count,
            projects: current.map {
                .init(
                    name: $0.draft.name,
                    hasActiveTeam: occupied.contains($0.id),
                    projectOption: optionByProjectID[$0.id]
                )
            },
            requiredSkills: try await productSkills.descriptors(
                providerID: ProductToolProviderID.localProjectTeam,
                skillBindingID: ProductToolSkillBindingID.projectTeamProposal
            )
        )
    }

    private func registerSkillBindings() async throws {
        try await productSkills.register(
            providerID: ProductToolProviderID.localProjectTeam,
            skillBindingID: ProductToolSkillBindingID.projectTeamCatalog
        )
        try await productSkills.register(
            providerID: ProductToolProviderID.localProjectTeam,
            skillBindingID: ProductToolSkillBindingID.projectTeamProposal
        )
    }

    private func occupiedProjectIDs() async throws -> Set<String> {
        let rooms = try await store.listRooms(
            ownerUserID: context.ownerUserID,
            includeArchived: false
        )
        return Set(rooms.map(\.projectID))
    }

    private func resolveProjectID(
        for draft: LocalAgentTeamCreationProposalDraft
    ) async throws -> String {
        if let existingProjectID = draft.existingProjectID {
            guard projects.contains(where: {
                $0.id == existingProjectID && $0.status == .active
            }) else {
                throw AgentGroupChatError.notFound
            }
            return existingProjectID
        }
        guard let projectsService else { throw AgentGroupChatError.permissionDenied }
        if let importedDraft = draft.importedProjectDraft,
           let absolutePath = draft.importedProjectAbsolutePath {
            return try await projectsService.createFromExistingDirectory(
                ownerUserID: context.ownerUserID,
                draft: importedDraft,
                absolutePath: absolutePath
            ).id
        }
        if let newProjectName = draft.newProjectName {
            return try await projectsService.createInDefaultWorkspace(
                ownerUserID: context.ownerUserID,
                name: newProjectName,
                description: draft.newProjectDescription
            ).id
        }
        throw AgentGroupChatError.conflict
    }

    private static func looksLikeRemoteRepository(_ value: String) -> Bool {
        let lowercased = value.lowercased()
        return lowercased.hasPrefix("http://")
            || lowercased.hasPrefix("https://")
            || lowercased.hasPrefix("ssh://")
            || lowercased.hasPrefix("git://")
            || lowercased.hasPrefix("git@")
    }

    private func canAccessLocalProjects() async throws -> Bool {
        let profiles = try await store.listAgents(
            ownerUserID: context.ownerUserID,
            includeArchived: false
        )
        guard let current = profiles.first(where: { $0.id == context.agentID }) else {
            throw AgentGroupChatError.notFound
        }
        guard LocalAgentPermission.canAccessLocalProjects(current.draft.permissionIDs) else { return false }
        if context.projectID.hasPrefix("direct:") || context.selectedProjects != nil {
            guard let delivery = try await store.delivery(ownerUserID: context.ownerUserID, deliveryID: context.deliveryID),
                  delivery.status == .running, delivery.lane == .manager, delivery.roomID == context.roomID,
                  delivery.targetAgentID == context.agentID, delivery.messageID == context.triggerMessageID,
                  let trigger = try await store.message(ownerUserID: context.ownerUserID,
                                                        roomID: context.roomID, messageID: delivery.messageID),
                  trigger.selectedProjects == context.selectedProjects,
                  trigger.selectedProjects == nil || trigger.senderKind == .human else { return false }
        }
        return true
    }

    private func decode<Value: Decodable>(_ type: Value.Type, from json: String) throws -> Value {
        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(Value.self, from: Data(json.utf8))
        } catch {
            throw AgentGroupChatError.invalidField("toolArguments")
        }
    }

    private func outcome<Value: Encodable>(_ value: Value) throws -> AgentToolOutcome {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return .init(String(decoding: try encoder.encode(value), as: UTF8.self))
    }
}
