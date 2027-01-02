import Foundation

/// The headings in AgentPrompts/<language> are stable keys, independent of their file order.
/// Shared/ contains plain Markdown that other clients also embed at compile time.
public enum LocalAgentPromptTemplate: String, CaseIterable, Sendable {
    case agentDefaultRole = "Agent.DefaultRole"
    case autonomy = "Autonomy"
    case delegation = "Delegation"
    case recovery = "Recovery"
    case projectDocker = "Project.Docker"

    case messageTools = "Agent.MessageTools"
    case messageTasks = "Agent.MessageTasks"
    case group = "Chat.Group"
    case groupWake = "Chat.GroupWake"
    case directIdentity = "Direct.Identity"
    case directProjects = "Direct.Projects"
    case directWake = "Direct.Wake"
    case directResultWake = "Direct.ResultWake"
    case directConversationStyle = "Direct.ConversationStyle"
    case direct = "Direct"
    case directResult = "DirectResult"
    case inbox = "Inbox"
    case visualReply = "VisualReply"
    case directory = "Directory"
    case discovery = "Discovery"

    case voice = "Voice"
    case voiceLive = "Voice.Live"
    case voiceAnalysis = "Voice.Analysis"
    case voiceDigest = "Voice.Digest"
    case voiceResult = "Voice.Result"
    case voiceSummary = "Voice.Summary"

    case directTask = "DirectTask"
    case taskComputerFiles = "Task.ComputerFiles"
    case taskWorkspace = "Task.Workspace"
    case taskGoal = "Task.Goal"
    case taskMethod = "Task.Method"
    case taskTeam = "Task.Team"
    case taskHook = "Task.Hook"

    case permissionStaffManagement = "Permission.StaffManagement"
    case permissionLocalProjects = "Permission.LocalProjects"
    case permissionSelectedProjects = "Permission.SelectedProjects"
    case managerCycle = "Cycle.Manager"
    case heartbeatDefault = "Cycle.HeartbeatDefault"
    case heartbeatDirective = "Cycle.HeartbeatDirective"
    case executorCycle = "Cycle.Executor"
    case todoStatusCycle = "Cycle.TodoStatus"
    case managerSystem = "Manager.System"
    case managerWakeUser = "Manager.WakeUser"
    case executorSystem = "Executor.System"
    case executorWakeUser = "Executor.WakeUser"
    case executorGrants = "Executor.Grants"
    case executorNone = "Executor.None"
    case compactManager = "Compact.Manager"
    case compactExecutor = "Compact.Executor"

    case builderSystem = "Builder.System"
    case builderUser = "Builder.User"
    case approvalSystem = "Approval.System"
    case approvalUser = "Approval.User"

    case toolWorkspaceSnapshot = "Tool.agent_workspace_snapshot"
    case toolReadAllUnread = "Tool.chat_read_all_unread"
    case toolReadAttachment = "Tool.chat_read_attachment"
    case toolCreateDocument = "Tool.chat_document_create"
    case toolProposeMember = "Tool.agent_propose_member"
    case toolProposeExistingMember = "Tool.agent_propose_existing_member"
    case toolProposeMemberRemoval = "Tool.agent_propose_member_removal"
    case toolDeleteAgent = "Tool.agent_delete"
    case toolSendMessage = "Tool.chat_send_message"
    case toolCompleteHeartbeat = "Tool.chat_heartbeat_complete"
    case toolCompleteManagerCycle = "Tool.agent_cycle_complete"
    case toolTodoList = "Tool.todo_list"
    case toolTodoScheduleState = "Tool.todo_schedule_state"
    case toolTodoStartNext = "Tool.todo_start_next"
    case toolTodoExecutionOptions = "Tool.todo_execution_options"
    case toolTodoDependencyOptions = "Tool.todo_dependency_options"
    case toolTodoAdd = "Tool.todo_add"
    case toolTodoUpdate = "Tool.todo_update"
    case toolTodoReorder = "Tool.todo_reorder"
    case toolTodoReadProgress = "Tool.todo_read_progress"
    case toolTeamAssetList = "Tool.team_asset_list"
    case toolTeamAssetGet = "Tool.team_asset_get"
    case toolTeamAssetCreate = "Tool.team_asset_create"
    case toolTeamAssetUpdate = "Tool.team_asset_update"
    case toolTeamAssetArchive = "Tool.team_asset_archive"
    case toolTeamAssetReviewList = "Tool.team_asset_review_list"
    case toolTeamAssetReviewResolve = "Tool.team_asset_review_resolve"
    case toolProjectDashboardGet = "Tool.project_dashboard_get"
    case toolProjectDashboardUpdate = "Tool.project_dashboard_update"
    case toolAgentSkillActivate = "Tool.agent_skill_activate"
    case toolAgentSkillReadResource = "Tool.agent_skill_read_resource"
    case toolTodoGetContext = "Tool.todo_get_context"
    case toolTodoProgressAppend = "Tool.todo_progress_append"
    case toolTodoComplete = "Tool.todo_complete"
    case toolTodoBlock = "Tool.todo_block"
    case fieldTodoCapabilities = "Field.TodoCapabilities"
    case fieldDashboardSummary = "Field.DashboardSummary"
    case fieldDashboardAction = "Field.DashboardAction"
    case progressiveInbox = "Tool.progressiveInbox"
    case progressiveActivate = "Tool.progressiveActivate"
    case groupMembers = "Tool.groupMembers"
    case memberThinking = "Tool.memberThinking"
    case memberProposal = "Tool.memberProposal"
    case memberCreated = "Feedback.MemberCreated"
    case memberAlreadyCreated = "Feedback.MemberAlreadyCreated"
    case memberCreationConflict = "Feedback.MemberCreationConflict"
    case historyCursor = "Field.HistoryCursor"
    case groupInbox = "Tool.groupInbox"
    case messageComplete = "Tool.messageComplete"
    case groupSend = "Tool.groupSend"
    case groupHistory = "Tool.groupHistory"
    case historyRead = "Tool.historyRead"
    case projectFileRef = "Tool.projectFileRef"
    case projectDocument = "Tool.projectDocument"

    case mediaSource = "Media.Source"
    case mediaImageRef = "Media.ImageRef"
    case mediaPath = "Media.Path"
    case mediaSlot = "Media.ProjectSlot"
    case mediaCreate = "Media.Create"
    case mediaSingleInput = "Media.SingleInput"
    case mediaImageFile = "Media.ImageFile"
    case mediaFileError = "Media.FileError"
    case mediaImageExpired = "Media.ImageExpired"
    case mediaInvalidFormat = "Media.InvalidFormat"
    case mediaTooLarge = "Media.TooLarge"
    case mediaFilename = "Media.Filename"
    case mediaAttach = "Media.Attach"
    case mediaCountLimit = "Media.CountLimit"
    case mediaRunLimit = "Media.RunLimit"
    case mediaDraftError = "Media.DraftError"

    case inboxUpdate = "Inbox.Update"
    case historyRetry = "History.Retry"

    case feedbackContent = "Feedback.Content"
    case feedbackTarget = "Feedback.Target"
    case feedbackClosed = "Feedback.Closed"
    case feedbackMessageRef = "Feedback.MessageRef"
    case feedbackAgentRef = "Feedback.AgentRef"
    case feedbackAgentGone = "Feedback.AgentGone"
    case feedbackTeamRef = "Feedback.TeamRef"
    case feedbackTrigger = "Feedback.Trigger"
    case feedbackNoAccess = "Feedback.NoAccess"
    case feedbackMentionRef = "Feedback.MentionRef"
    case feedbackMemberChanged = "Feedback.MemberChanged"
    case feedbackGroupMention = "Feedback.GroupMention"
    case feedbackMention = "Feedback.Mention"
    case feedbackMessageLength = "Feedback.MessageLength"
    case feedbackPendingAssets = "Feedback.PendingAssets"
    case feedbackReadyTasks = "Feedback.ReadyTasks"
    case feedbackReadInbox = "Feedback.ReadInbox"
    case feedbackAttachmentCount = "Feedback.AttachmentCount"
    case feedbackDuplicateRef = "Feedback.DuplicateRef"
    case feedbackAttachmentSize = "Feedback.AttachmentSize"
    case feedbackAttachmentRef = "Feedback.AttachmentRef"
    case feedbackAttachmentChanged = "Feedback.AttachmentChanged"
    case feedbackCallID = "Feedback.CallID"
    case feedbackDocumentSource = "Feedback.DocumentSource"
    case feedbackDocumentVersion = "Feedback.DocumentVersion"
    case feedbackDocumentRead = "Feedback.DocumentRead"
    case feedbackDocumentName = "Feedback.DocumentName"
    case feedbackDocumentTitle = "Feedback.DocumentTitle"
    case feedbackDocumentEmpty = "Feedback.DocumentEmpty"
    case feedbackDocumentAttach = "Feedback.DocumentAttach"
    case feedbackDocumentSize = "Feedback.DocumentSize"
    case feedbackDocumentCount = "Feedback.DocumentCount"
    case feedbackDocumentTotal = "Feedback.DocumentTotal"
    case feedbackDocumentDraft = "Feedback.DocumentDraft"
    case feedbackReadRef = "Feedback.ReadRef"
    case feedbackPrivateNotes = "Feedback.PrivateNotes"
    case feedbackRequiredTool = "Feedback.RequiredTool"
    case feedbackSkillScope = "Feedback.SkillScope"

    case builderInspect = "Builder.Inspect"
    case builderModels = "Builder.Models"
    case builderDraft = "Builder.Draft"
    case builderThinking = "Builder.Thinking"
    case approvalRead = "Approval.Read"
    case approvalRange = "Approval.Range"
    case approvalList = "Approval.List"
    case approvalSearch = "Approval.Search"
    case approvalDecide = "Approval.Decide"
    case approvalNone = "Approval.NoRiskReason"

    case projectRead = "Project.Read"
    case projectRange = "Project.Range"
    case projectList = "Project.List"
    case projectSearch = "Project.Search"
    case projectReadAlias = "Project.ReadAlias"
    case projectSearchAlias = "Project.SearchAlias"
    case projectOpen = "Project.Open"
    case projectRemoteTarget = "Project.RemoteTarget"
    case projectObjective = "Project.Objective"
    case projectSuggestion = "Project.Suggestion"
    case projectCapabilities = "Project.Capabilities"
    case projectTaskStart = "Project.TaskStart"
    case projectLocalTask = "Project.LocalTask"
    case projectReadTask = "Project.ReadTask"
    case projectBoundTask = "Project.BoundTask"
    case projectTaskGet = "Project.TaskGet"
    case projectTaskCancel = "Project.TaskCancel"
    case projectTaskRetry = "Project.TaskRetry"
    case projectMarkdown = "Project.Markdown"
    case projectSlot = "Project.Slot"
    case projectOption = "Project.Option"
    case projectPath = "Project.Path"
    case projectAll = "Project.All"
    case projectSelected = "Project.Selected"
    case projectCatalog = "Project.Catalog"
    case projectExisting = "Project.Existing"
    case projectNew = "Project.New"
    case projectImport = "Project.Import"

    var requiredPlaceholders: Set<String> {
        switch self {
        case .directIdentity, .voice, .voiceLive: ["agent_name", "role_prompt"]
        case .directProjects: ["projects"]
        case .group, .direct, .directResult, .directory, .inboxUpdate, .feedbackReadInbox: ["inbox_tool"]
        case .projectTaskStart: ["get_task"]
        case .projectOption: ["labels"]
        case .projectCatalog: ["scope"]
        case .feedbackRequiredTool: ["tool"]
        case .directTask, .mediaFileError, .mediaTooLarge,
             .feedbackMessageLength, .feedbackAttachmentCount, .feedbackAttachmentSize,
             .feedbackDocumentSize, .feedbackDocumentCount, .feedbackDocumentTotal: ["limit"]
        case .mediaCreate: ["inputs", "limit"]
        case .taskGoal: ["objective"]
        case .taskMethod: ["suggestion"]
        case .taskTeam: ["title", "detail"]
        case .taskHook: ["context"]
        case .managerCycle: ["heartbeat_directive", "inbox_tool"]
        case .heartbeatDirective: ["heartbeat_prompt"]
        case .executorGrants: ["capabilities"]
        case .managerSystem:
            [
                "agent_name", "responsibility", "role_prompt", "capability_discovery_skill",
                "staffing_instructions", "project_instructions", "manager_instructions",
                "compact_communication_skill", "todo_status_instructions",
            ]
        case .executorSystem:
            [
                "agent_name", "role_prompt", "capability_discovery_skill", "executor_instructions",
                "compact_communication_skill",
            ]
        case .builderUser: ["brief"]
        case .approvalUser:
            ["source", "cwd", "operation", "purpose", "requested_permissions", "risk_level", "risk_reason"]
        default: []
        }
    }
}

/// Product-owned prose is loaded once from the app bundle. Never interpret values
/// supplied by a user, a tool, a Skill or another rendered section as template source.
public enum LocalAgentPromptCatalog {
    private static let placeholder = try! NSRegularExpression(pattern: #"\{\{([a-z0-9_]+)\}\}"#)
    private static let catalogs: [ChatOSLanguage: [LocalAgentPromptTemplate: String]] = {
        guard let root = ChatOSCoreResourceBundle.bundle.url(forResource: "AgentPrompts", withExtension: nil)
        else { fatalError("Missing bundled AgentPrompts") }
        do {
            return try Dictionary(uniqueKeysWithValues: ChatOSLanguage.allCases.map { language in
                (language, try load(language: language, root: root))
            })
        } catch {
            fatalError("Invalid bundled AgentPrompts: \(error)")
        }
    }()

    enum CatalogError: Error, Equatable {
        case invalidSection(String)
        case duplicate(String)
        case missing([String])
        case invalidPlaceholders(String)
    }

    static func load(language: ChatOSLanguage, root: URL) throws -> [LocalAgentPromptTemplate: String] {
        var result = [LocalAgentPromptTemplate: String]()
        func register(_ name: String, _ text: String) throws {
            let source = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let key = LocalAgentPromptTemplate(rawValue: name), !source.isEmpty else {
                throw CatalogError.invalidSection(name)
            }
            guard result[key] == nil else { throw CatalogError.duplicate(name) }
            let range = NSRange(source.startIndex..., in: source)
            let keys = placeholder.matches(in: source, range: range).compactMap { match in
                Range(match.range(at: 1), in: source).map { String(source[$0]) }
            }
            let rest = placeholder.stringByReplacingMatches(in: source, range: range, withTemplate: "")
            guard Set(keys) == key.requiredPlaceholders, !rest.contains("{{"), !rest.contains("}}") else {
                throw CatalogError.invalidPlaceholders(name)
            }
            result[key] = source
        }

        let folder = root.appendingPathComponent(language.rawValue, isDirectory: true)
        for directory in [folder, folder.appendingPathComponent("Shared", isDirectory: true)] {
            let files = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
            )
            for file in files where file.pathExtension == "md" {
                let text = try String(contentsOf: file, encoding: .utf8)
                if directory != folder {
                    try register(file.deletingPathExtension().lastPathComponent, text)
                    continue
                }
                // A level-one heading starts a template. Lower headings belong to its body.
                let markdown = text.replacingOccurrences(of: "\r\n", with: "\n")
                guard markdown.hasPrefix("# ") else { throw CatalogError.invalidSection(file.lastPathComponent) }
                for section in markdown.dropFirst(2).components(separatedBy: "\n# ") {
                    guard let end = section.firstIndex(of: "\n") else { throw CatalogError.invalidSection(section) }
                    try register(String(section[..<end]), String(section[end...]))
                }
            }
        }
        // Keep the original, validated product Skill as the single English source.
        if language == .english {
            try register(LocalAgentPromptTemplate.discovery.rawValue,
                         BundledAgentSkillLoader.load(named: "chatos-capability-discovery").instructions)
        }
        let missing = Set(LocalAgentPromptTemplate.allCases).subtracting(result.keys)
        guard missing.isEmpty else { throw CatalogError.missing(missing.map(\.rawValue).sorted()) }
        return result
    }

    public static func render(
        _ template: LocalAgentPromptTemplate,
        language: ChatOSLanguage = .english,
        values: [String: String] = [:]
    ) -> String {
        guard Set(values.keys) == template.requiredPlaceholders,
              let source = catalogs[language]?[template] else {
            fatalError("Agent prompt values do not match template: \(template.rawValue)")
        }
        if values.isEmpty { return source }
        let sourceText = source as NSString
        let matches = placeholder.matches(in: source, range: NSRange(location: 0, length: sourceText.length))
        let output = NSMutableString(string: source)
        for match in matches.reversed() {
            let key = sourceText.substring(with: match.range(at: 1))
            // The catalog and the exact set of arguments were both validated above.
            output.replaceCharacters(in: match.range, with: values[key]!)
        }
        return output as String
    }
}
