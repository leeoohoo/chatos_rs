import ChatOSAgentRuntime
import ChatOSCore
import Foundation

enum NativeAgentPluginCapabilitySelection: Sendable {
    case available(NativeInstalledAgentPlugin)
    case unavailable(pluginKey: String, componentKey: String, reason: String)
}

actor NativeAgentCapabilityToolProvider: AgentToolProvider {
    static let searchToolName = NativeAgentCapabilityBrokerToolCatalog.searchToolName
    static let describeToolName = NativeAgentCapabilityBrokerToolCatalog.describeToolName
    static let activateSkillToolName = NativeAgentCapabilityBrokerToolCatalog.activateSkillToolName
    static let readSkillResourceToolName =
        NativeAgentCapabilityBrokerToolCatalog.readSkillResourceToolName
    static let invokeToolName = NativeAgentCapabilityBrokerToolCatalog.invokeToolName

    enum CapabilityKind: Sendable {
        case builtIn
        case plugin(NativeInstalledAgentPlugin)
        case unavailablePlugin(String)
    }

    struct CapabilityOption: Sendable {
        let token: String
        let name: String
        let description: String
        let kind: CapabilityKind
    }

    private struct SearchArguments: Decodable {
        let query: String?
        let offset: Int?
    }

    private struct SelectionArguments: Decodable, Hashable {
        let pluginOption: String
        let toolOption: String?
        let query: String?
        let offset: Int?
        let limit: Int?
        let schemaOffset: Int?
    }

    private struct InvokeArguments: Decodable {
        let pluginOption: String
        let toolOption: String
        let arguments: NativeJSONValue
    }

    private struct SkillActivationArguments: Decodable {
        let skillRef: String?
        let skillRefs: [String]?

        var requestedSkillRefs: [String]? {
            switch (skillRef, skillRefs) {
            case let (.some(value), nil): [value]
            case let (nil, .some(values)) where (1...4).contains(values.count): values
            default: nil
            }
        }
    }

    private struct SkillResourceArguments: Decodable {
        let skillRef: String
        let relativePath: String
        let offset: Int?
        let maxChars: Int?
    }

    private let service: NativeLocalConnectorService
    private let ownerUserID: String
    private let runContext: LocalAgentChatRunContext
    private let messageStore: PostgresAgentGroupChatStore?
    private let liveCatalog: Bool
    private var isMessageRun: Bool { runContext.selectedProjects != nil }
    private var discoveredOptions: Set<String> = []
    private let projectContext: LocalConnectorPluginApplicationContext
    private let resolvedProject: NativeResolvedProjectPath?
    private let fallbackWorkspaceID: String?
    private let fallbackWorkspaceRootURL: URL?
    private let builtinCapabilities: Set<LocalAgentTodoBuiltinCapability>
    private let remoteTools: Set<String>
    private let readOnlyProject: Bool
    private let executionPresentation: NativeAgentPluginExecutionPresentation
    private let fallbackToSelectedOptions: Bool
    private let invokeBuiltinsThroughBroker: Bool
    let productSkillBundle: LocalAgentSkillBundleSnapshot?
    let selectedExternalMCPIDs: Set<String>
    private let restoredCapabilityDisclosures: Set<LocalRunCapabilityDisclosure>
    private let skillToolNames: NativeAgentCapabilityBrokerToolCatalog.SkillToolNames
    let options: [CapabilityOption]
    private struct DiscoveryResult {
        let callID: String
        let outcome: AgentToolOutcome
    }
    private var cachedSearches: [[String]: DiscoveryResult] = [:]
    private var cachedDescriptions: [SelectionArguments: DiscoveryResult] = [:]
    private var registries: [String: AgentToolProviderRegistry] = [:]
    private var pluginProvidersByOption: [String: [NativeAgentPluginToolProvider]] = [:]
    private var pluginCatalogRevisionByOption: [String: UInt64] = [:]
    private var changedPluginCatalogOptions: Set<String> = []
    private var toolNamesByOption: [String: [String: String]] = [:]
    private var describedToolsByOption: [String: Set<String>] = [:]
    var disclosedSkillNamesByOption: [String: Set<String>] = [:]
    var activatedSkillNamesByOption: [String: Set<String>] = [:]
    var pluginSkillSnapshotsByOption: [String: PluginSkillSnapshot] = [:]
    var pluginSkillSessionsByOption: [String: PluginToolSkillSession] = [:]

    init(
        service: NativeLocalConnectorService,
        ownerUserID: String,
        runContext: LocalAgentChatRunContext,
        projectContext: LocalConnectorPluginApplicationContext,
        resolvedProject: NativeResolvedProjectPath?,
        fallbackWorkspaceID: String? = nil,
        fallbackWorkspaceRootURL: URL? = nil,
        builtinCapabilities: Set<LocalAgentTodoBuiltinCapability>,
        remoteTools: Set<String> = [],
        readOnlyProject: Bool = false,
        installedPlugins: [NativeInstalledAgentPlugin],
        messageStore: PostgresAgentGroupChatStore? = nil,
        pluginSelections: [NativeAgentPluginCapabilitySelection]? = nil,
        executionPresentation: NativeAgentPluginExecutionPresentation = .agentGroupChat,
        liveCatalog: Bool = false,
        fallbackToSelectedOptions: Bool = false,
        invokeBuiltinsThroughBroker: Bool = true,
        productSkillBundle: LocalAgentSkillBundleSnapshot? = nil,
        selectedExternalMCPIDs: Set<String> = [],
        preactivatedSkillRefs: Set<String> = [],
        restoredCapabilityDisclosures: Set<LocalRunCapabilityDisclosure> = [],
        skillToolNames: NativeAgentCapabilityBrokerToolCatalog.SkillToolNames = .localTask
    ) {
        self.service = service
        self.ownerUserID = ownerUserID
        self.runContext = runContext
        self.projectContext = projectContext
        self.resolvedProject = resolvedProject
        self.fallbackWorkspaceID = fallbackWorkspaceID
        self.fallbackWorkspaceRootURL = fallbackWorkspaceRootURL
        self.builtinCapabilities = builtinCapabilities
        self.remoteTools = remoteTools
        self.readOnlyProject = readOnlyProject
        self.executionPresentation = executionPresentation
        self.messageStore = messageStore
        self.liveCatalog = liveCatalog
        self.fallbackToSelectedOptions = fallbackToSelectedOptions
        self.invokeBuiltinsThroughBroker = invokeBuiltinsThroughBroker
        self.productSkillBundle = productSkillBundle
        self.selectedExternalMCPIDs = selectedExternalMCPIDs
        self.restoredCapabilityDisclosures = restoredCapabilityDisclosures
        self.skillToolNames = skillToolNames
        let builtinOptions: [CapabilityOption] = builtinCapabilities.isEmpty && productSkillBundle == nil ? [] : [
            .init(
                token: "builtin_1",
                name: builtinCapabilities.isEmpty ? "ChatOS Skill Runtime" : "ChatOS 项目文件与终端",
                description: "当前执行已授权的基础能力：\(builtinCapabilities.map(\.rawValue).sorted().joined(separator: ", "))。Skill 加载不增加执行权限，真实工作目录由客户端绑定。",
                kind: .builtIn
            ),
        ]
        let selections = pluginSelections
            ?? installedPlugins.map(NativeAgentPluginCapabilitySelection.available)
        let options = builtinOptions + selections.enumerated().map { offset, selection in
            switch selection {
            case let .available(plugin):
                // A resumed direct chat rebuilds its catalog. Never reuse positional tokens
                // that might now resolve to a different plugin or release.
                let token = liveCatalog ? AgentTaskToolScope.option(for: plugin, run: runContext.runID)
                    : runContext.selectedProjects == nil
                    ? "plugin_\(offset + 1)" : "plugin_\(UUID().uuidString.prefix(12))"
                return .init(
                    token: token,
                    name: plugin.displayName,
                    description: BrowserDiscovery.summary(plugin, privateChat: executionPresentation.loginScope != nil),
                    kind: .plugin(plugin)
                )
            case let .unavailable(pluginKey, componentKey, reason):
                return .init(
                    token: "plugin_\(offset + 1)",
                    name: "\(pluginKey) / \(componentKey)",
                    description: "当前任务冻结的 Plugin 能力不可用：\(reason)",
                    kind: .unavailablePlugin(reason)
                )
            }
        }
        self.options = options
        var restored: [String: Set<String>] = [:]
        for skillRef in preactivatedSkillRefs {
            let productPrefix = "product-skill:"
            if skillRef.hasPrefix(productPrefix) {
                let skillName = String(skillRef.dropFirst(productPrefix.count))
                if !skillName.isEmpty,
                   let option = options.first(where: { option in
                       if case .builtIn = option.kind { return true }
                       return false
                   }) {
                    restored[option.token, default: []].insert(skillName)
                }
                continue
            }
            let prefix = "plugin-skill:"
            guard skillRef.hasPrefix(prefix) else { continue }
            let payload = String(skillRef.dropFirst(prefix.count))
            guard let separator = payload.firstIndex(of: ":") else { continue }
            let optionToken = String(payload[..<separator])
            let skillName = String(payload[payload.index(after: separator)...])
            guard !skillName.isEmpty,
                  options.contains(where: { $0.token == optionToken }) else { continue }
            restored[optionToken, default: []].insert(skillName)
        }
        activatedSkillNamesByOption = restored
    }

    func definitions() async throws -> [AgentToolDefinition] {
        var tools = NativeAgentCapabilityBrokerToolCatalog.definitions(skillToolNames: skillToolNames)
        if isMessageRun, let index = tools.firstIndex(where: { $0.name == Self.searchToolName }) {
            tools[index].description = "按关键词搜索本轮内置工具和插件。builtins 用 agent_skill_activate，插件 matches 用 capability_describe。插件每页最多 4 项，offset 用返回的 next_offset。"
            tools[index].schema = Data(#"{"type":"object","properties":{"query":{"type":"string","minLength":1,"maxLength":200},"offset":{"type":"integer","minimum":0}},"required":["query"],"additionalProperties":false}"#.utf8)
        }
        return tools
    }

    func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        do {
            return try await executeBrokerCall(call)
        } catch is CancellationError {
            throw CancellationError()
        } catch NativePluginRuntimeError.cancelled {
            throw CancellationError()
        } catch NativeAgentCapabilityDisclosure.Failure.invalidArguments {
            return .failure("能力描述参数无效。读取目录时 tool_option 和 schema_offset 必须省略或传 null，例如 {\"plugin_option\":\"plugin_1\",\"query\":\"browser_session_open\",\"tool_option\":null,\"schema_offset\":null}（plugin_option 使用搜索结果中的实际选项）。读取工具详情时使用目录返回的精确 tool_option，query 省略或传 null；schema_offset 仅用于工具明确返回的 schema 分页。不要填写占位字符。")
        } catch let error as CapabilityUnavailable {
            return .failure(error.message)
        } catch let error as NativePluginRuntimeError {
            return .failure(NativeAgentPluginFailurePresenter.message(
                for: error,
                projectRootURLs: [resolvedProject?.absoluteURL, fallbackWorkspaceRootURL]
                    .compactMap { $0 }
            ))
        } catch {
            return .failure("Plugin 能力启动或运行失败，请重新查看该能力后重试。")
        }
    }

    func executeVoiceRead(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        try await executeBrokerCall(call, readOnly: true)
    }

    private func executeBrokerCall(_ call: AgentToolCall, readOnly: Bool = false) async throws -> AgentToolOutcome {
        switch call.name {
        case Self.searchToolName:
            let arguments = try decode(SearchArguments.self, from: call.arguments)
            let query = arguments.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !query.isEmpty else {
                return .failure("请提供当前任务需要的能力关键词，不要枚举全部 Plugin。")
            }
            let terms = Array(Set(query.lowercased().split(whereSeparator: { $0.isWhitespace })
                .map(String.init))).sorted()
            if isMessageRun {
                let scope = try await messageStore?.messageToolScope(runContext)
                let page = try messagePluginMatches(terms: terms, offset: arguments.offset ?? 0, scope: scope)
                discoveredOptions.formUnion(page.matches.map(\.pluginOption))
                return try outcome(page)
            }
            if let previous = cachedSearches[terms] {
                return try reusedDiscovery(previous)
            }
            // Only task execution exposes these tools directly. A known tool name
            // is not a failed translation that should return every selected plugin.
            let exact = invokeBuiltinsThroughBroker ? [] : terms.filter(Self.taskToolNames.contains)
            let local = exact.isEmpty ? [] : NativeLocalTaskBuiltinDiscoveryProvider.authorizedVisibleToolNames(
                allowedCapabilities: builtinCapabilities, frozenBundle: productSkillBundle
            ).intersection(exact)
            let direct = exact.compactMap { name -> SearchResponse.DirectTool? in
                if remoteTools.contains(name) { return .init(name: name, requiredSkillRefs: []) }
                guard local.contains(name),
                      let auth = LocalAgentTodoAuthorizationCatalog.taskToolSkillAuthorization(for: name)
                else { return nil }
                return .init(name: name, requiredSkillRefs: auth.binding.requiredSkillNames.map { "product-skill:\($0)" })
            }
            let browserAction = BrowserDiscovery.matches(terms)
            let matchingBrowsers = options.filter { option in
                if browserAction, case let .plugin(plugin) = option.kind { return plugin.isChatOSBrowser }
                return false
            }
            let lexicalMatches = options.filter { option in
                if case .builtIn = option.kind, !local.isEmpty { return true }
                let builtInKeywords = if case .builtIn = option.kind {
                    " 文件 读写 代码 终端 shell command filesystem 需求调研 问卷 Human答案 备注 解决方案 执行计划 项目任务 survey requirement solution plan"
                } else {
                    ""
                }
                let identity: String
                if case let .plugin(plugin) = option.kind { identity = plugin.pluginKey + " " + plugin.componentKey }
                else { identity = "" }
                let searchable = "\(option.name) \(option.description) \(identity)\(builtInKeywords)".lowercased()
                return terms.contains(where: searchable.contains)
            }
            // A Task has already frozen and validated its Plugin selections. If a
            // translated or user-authored query has no literal overlap with an English
            // manifest, keep those selected capabilities discoverable instead of hiding
            // them behind a language-dependent lexical match.
            let ranked = matchingBrowsers + lexicalMatches.filter { option in
                !matchingBrowsers.contains(where: { $0.token == option.token })
            }
            let visibleOptions = ranked.isEmpty && exact.isEmpty && fallbackToSelectedOptions ? options : ranked
            let matches = visibleOptions.prefix(12).map { option in
                PluginSummary(
                    pluginOption: option.token,
                    name: option.name,
                    description: option.description
                )
            }
            let rendered = try outcome(SearchResponse(matches: Array(matches), directTools: direct.isEmpty ? nil : direct))
            if cachedSearches.count >= 32 { cachedSearches.removeAll() }
            cachedSearches[terms] = .init(callID: call.id, outcome: rendered)
            return rendered

        case Self.describeToolName:
            let arguments = try decode(SelectionArguments.self, from: call.arguments)
            guard let option = options.first(where: { $0.token == arguments.pluginOption }) else {
                return .failure("能力选项无效或已经过期，请重新搜索。")
            }
            let registry = try await registry(for: option)
            let catalogRevision = pluginCatalogRevisionByOption[option.token]
            if let previous = cachedDescriptions[arguments] {
                return try reusedDiscovery(previous)
            }
            var names: [String: String] = [:]
            var requiredSkillNames = Set<String>()
            if case .builtIn = option.kind {
                requiredSkillNames.formUnion(availableRuntimeProductSkillNames)
            }
            let visibleDefinitions = visibleDefinitions(in: registry, for: option)
            let tools = try visibleDefinitions.enumerated().map { offset, definition in
                let token = "tool_\(offset + 1)"
                names[token] = definition.name
                if isMessageRun, arguments.toolOption != token {
                    return ToolSummary(
                        toolOption: token, name: definition.name,
                        description: redact(String(definition.description.unicodeScalars.prefix(120))),
                        inputSchema: nil, effect: definition.effect.rawValue, requiredSkillRefs: [],
                        invocationMode: invocationMode(for: option), skillGate: .null
                    )
                }
                let toolSkills = try catalogSkillNames(for: definition)
                requiredSkillNames.formUnion(toolSkills)
                let schemaText = redact(String(decoding: definition.schema, as: UTF8.self))
                let schema = try JSONDecoder().decode(NativeJSONValue.self, from: Data(schemaText.utf8))
                return ToolSummary(
                    toolOption: token,
                    name: definition.name,
                    description: redact(definition.description),
                    inputSchema: schema,
                    effect: definition.effect.rawValue,
                    requiredSkillRefs: toolSkills.map {
                        skillReference(named: $0, for: option)
                    },
                    invocationMode: invocationMode(for: option),
                    skillGate: try canonicalSkillGate(for: definition, option: option, skillNames: toolSkills)
                )
            }
            toolNamesByOption[option.token] = names
            var skills: [SkillSummary] = []
            for name in requiredSkillNames.sorted() {
                skills.append(try await skillSummary(named: name, for: option))
            }
            let descriptor = DescribeResponse(
                bindingSchemaVersion: 1,
                providerID: isMessageRun ? option.token : providerID(for: option),
                pluginOption: option.token,
                name: option.name,
                tools: tools,
                skills: skills
            )
            let result = try NativeAgentCapabilityDisclosure.response(
                descriptor, toolOption: arguments.toolOption, query: arguments.query,
                offset: arguments.offset ?? 0, limit: arguments.limit ?? 8,
                schemaOffset: arguments.schemaOffset, briefIndex: isMessageRun
            )
            guard pluginCatalogRevisionByOption[option.token] == catalogRevision else {
                return .failure("能力目录已更新，请重新查看工具定义。")
            }
            recordDisclosedSkills(from: result, for: option)
            describedToolsByOption[option.token, default: []]
                .formUnion(completeCapabilityToolOptions(in: result))
            let rendered = try outcome(result)
            guard result.jsonObject?["view"]?.jsonString != "error" else {
                return .init(rendered.content, isError: true)
            }
            if cachedDescriptions.count >= 32 { cachedDescriptions.removeAll() }
            cachedDescriptions[arguments] = .init(callID: call.id, outcome: rendered)
            return rendered

        case skillToolNames.activate:
            let arguments = try decode(SkillActivationArguments.self, from: call.arguments)
            guard let requested = arguments.requestedSkillRefs else {
                return .failure("skill_ref 与 skill_refs 必须且只能提供一个；批量激活最多 4 个 Skill。")
            }
            let selections = try requested.map { try resolveSkillSelection(skillRef: $0) }
            guard Set(selections.map(\.skillRef)).count == selections.count else {
                return .failure("批量 Skill 引用不能重复。")
            }
            // Validate the entire batch before mutating any in-memory activation session.
            for selection in selections {
                let option = selection.option
                let registry = try await registry(for: option)
                try restoreCapabilityDisclosures(for: option, registry: registry)
                var available: Set<String> = []
                if case .builtIn = option.kind {
                    available.formUnion(availableRuntimeProductSkillNames)
                }
                for definition in registry.definitions {
                    available.formUnion(try catalogSkillNames(for: definition))
                }
                guard available.contains(selection.skillName) else {
                    return .failure("这个 Skill 不属于当前能力或当前可信执行计划。")
                }
                if case .plugin = option.kind,
                   activatedSkillNamesByOption[option.token]?.contains(selection.skillName) != true,
                   disclosedSkillNamesByOption[option.token]?.contains(selection.skillName) != true {
                    return .failure(
                        "请先用 capability_describe 查看当前工具，并只激活返回的精确 skill_ref。"
                    )
                }
            }
            var activated: [SkillActivationResponse] = []
            for selection in selections {
                let document = try await activateSkill(
                    named: selection.skillName,
                    for: selection.option
                )
                activated.append(.init(
                    skillRef: selection.skillRef,
                    instructions: document.instructions,
                    resources: document.resourcePaths
                ))
            }
            if arguments.skillRef != nil {
                return try outcome(activated[0])
            }
            return try outcome(SkillActivationBatchResponse(skills: activated))

        case skillToolNames.readResource:
            let arguments = try decode(SkillResourceArguments.self, from: call.arguments)
            let selection = try resolveSkillSelection(skillRef: arguments.skillRef)
            let option = selection.option
            let page = try await readSkillResource(
                for: option,
                skillName: selection.skillName,
                relativePath: arguments.relativePath,
                offset: arguments.offset ?? 0,
                maximumCharacters: arguments.maxChars
                    ?? ProgressiveSkillFileLoader.maximumPageCharacters
            )
            return try outcome(SkillResourceResponse(
                skillRef: selection.skillRef,
                relativePath: arguments.relativePath,
                content: page.content,
                offset: page.offset,
                nextOffset: page.nextOffset,
                truncated: page.truncated
            ))

        case Self.invokeToolName:
            try Task.checkCancellation()
            let arguments = try decode(InvokeArguments.self, from: call.arguments)
            guard let option = options.first(where: { $0.token == arguments.pluginOption }) else {
                return .failure("请先搜索并查看该能力，再使用本轮返回的工具选项调用。")
            }
            let registry = try await registry(for: option)
            try restoreCapabilityDisclosures(for: option, registry: registry)
            guard let toolName = toolNamesByOption[option.token]?[arguments.toolOption] else {
                return .failure("请先搜索并查看该能力，再使用本轮返回的工具选项调用。")
            }
            guard arguments.arguments.jsonObject != nil else {
                return .failure("能力工具参数必须是 JSON 对象。")
            }
            if invocationMode(for: option) == "direct_task_tool" {
                return .failure(
                    "本地 Task 内置能力请通过原生工具 `\(toolName)` 直接调用，以应用 Task 审批、项目范围和进程归属校验；capability_invoke 仅执行 Plugin。"
                )
            }
            guard describedToolsByOption[option.token, default: []].contains(arguments.toolOption) else {
                return .failure("请先用 capability_describe 的 plugin_option + tool_option 读取所选工具的完整定义；目录索引不能代替工具 schema。")
            }
            guard let definition = registry.definitions.first(where: {
                $0.name == toolName
            }) else {
                return .failure("能力工具定义已经失效，请重新查看该能力。")
            }
            if readOnly, definition.effect != .readOnly {
                return .failure("Voice assistance only allows read-only, non-billable operations.")
            }
            let argumentData = Data(arguments.arguments.canonicalJSONString.utf8)
            let missing = try await missingSkills(
                for: definition,
                arguments: argumentData,
                option: option
            )
            guard missing.isEmpty else {
                let missingRefs = missing.map {
                    skillReference(named: $0, for: option)
                }
                return .failure(
                    "调用此工具前必须先激活 Skill：\(missingRefs.joined(separator: ", "))。请优先用 \(skillToolNames.activate) 的 skill_refs 一次批量激活这些精确引用。"
                )
            }
            let result = try await registry.execute(.init(
                id: call.id,
                name: toolName,
                arguments: arguments.arguments.canonicalJSONString
            ))
            try Task.checkCancellation()
            return .init(
                redact(result.content),
                madeProgress: result.madeProgress,
                isError: result.isError
            )

        default:
            return .failure("能力发现工具不可用：\(call.name)")
        }
    }

    private func visibleDefinitions(
        in registry: AgentToolProviderRegistry,
        for option: CapabilityOption
    ) -> [AgentToolDefinition] {
        // Append the host action after the original catalog. Existing tool_N
        // disclosures must keep referring to the same plugin tools on recovery.
        let visible = registry.definitions.filter {
            skillBinding(for: $0)?.activationPolicy != .controlPlane && (
                invocationMode(for: option) != "direct_task_tool"
                    || NativeLocalAgentPlatformToolCatalog.taskExecutionToolNames.contains($0.name)
            )
        }
        return visible.filter { $0.name != BrowserLoginGrant.toolName }
            + visible.filter { $0.name == BrowserLoginGrant.toolName }
    }

    func providerID(for option: CapabilityOption) -> String {
        switch option.kind {
        case .builtIn: ProductToolProviderID.capabilityBroker
        case .plugin(let plugin): "plugin:\(plugin.id)"
        case .unavailablePlugin: "unavailable:\(option.token)"
        }
    }

    private func completeCapabilityToolOptions(in result: NativeJSONValue) -> Set<String> {
        guard ["tool", "catalog"].contains(result.jsonObject?["view"]?.jsonString),
              let tools = result.jsonObject?["tools"]?.jsonArray else {
            return []
        }
        return Set(tools.compactMap { value in
            guard let tool = value.jsonObject,
                  let token = tool["tool_option"]?.jsonString,
                  let digest = tool["schema_sha256"]?.jsonString,
                  digest.count == 64,
                  digest.allSatisfy({ $0.isHexDigit }) else {
                return nil
            }
            if tool["input_schema"] != nil { return token }
            return tool["schema_delivery"]?.jsonString == "paged"
                    && tool["schema_chunk"]?.jsonString != nil
                    && tool["next_schema_offset"] == .null
                ? token : nil
        })
    }

    private func restoreCapabilityDisclosures(
        for option: CapabilityOption,
        registry: AgentToolProviderRegistry
    ) throws {
        guard !isMessageRun, case .plugin = option.kind,
              !changedPluginCatalogOptions.contains(option.token) else { return }
        let providerID = providerID(for: option)
        let definitions = visibleDefinitions(in: registry, for: option)
        var names: [String: String] = [:]
        for (offset, definition) in definitions.enumerated() {
            let token = "tool_\(offset + 1)"
            names[token] = definition.name
            let schemaText = redact(String(decoding: definition.schema, as: UTF8.self))
            let schema = try JSONDecoder().decode(NativeJSONValue.self, from: Data(schemaText.utf8))
            let digest = NativePluginManifestLoader.sha256(schema.canonicalJSONString)
            guard restoredCapabilityDisclosures.contains(where: {
                $0.pluginOption == option.token
                    && $0.toolOption == token
                    && $0.providerID == providerID
                    && $0.schemaSHA256 == digest
            }) else {
                continue
            }
            describedToolsByOption[option.token, default: []].insert(token)
            disclosedSkillNamesByOption[option.token, default: []]
                .formUnion(try catalogSkillNames(for: definition))
        }
        toolNamesByOption[option.token] = names
    }

    func registry(for option: CapabilityOption) async throws -> AgentToolProviderRegistry {
        if isMessageRun {
            guard discoveredOptions.contains(option.token), case let .plugin(plugin) = option.kind else {
                throw CapabilityUnavailable(message: "请先用 capability_search 获取本轮匹配的插件选项。")
            }
            if let scope = try await messageStore?.messageToolScope(runContext), !scope.permits(plugin.pluginID) {
                throw CapabilityUnavailable(message: "当前 Agent 已无权调用该插件。")
            }
            try await service.validateDirectPlugin(plugin, ownerUserID: ownerUserID)
        }
        if liveCatalog, case let .plugin(plugin) = option.kind {
            try await service.validateDirectPlugin(plugin, ownerUserID: ownerUserID)
        }
        if case .plugin = option.kind,
           let providers = pluginProvidersByOption[option.token] {
            let revision = try await providers.asyncCatalogRevision()
            if let existing = registries[option.token],
               pluginCatalogRevisionByOption[option.token] == revision {
                return existing
            }
            let registry = try await AgentToolProviderRegistry(
                providers: providers.map { $0 as any AgentToolProvider }
            )
            pluginCatalogRevisionByOption[option.token] = revision
            changedPluginCatalogOptions.insert(option.token)
            toolNamesByOption[option.token] = nil
            describedToolsByOption[option.token] = nil
            disclosedSkillNamesByOption[option.token] = nil
            cachedDescriptions = cachedDescriptions.filter { $0.key.pluginOption != option.token }
            registries[option.token] = registry
            return registry
        }
        if let existing = registries[option.token] { return existing }
        let providers: [any AgentToolProvider]
        switch option.kind {
        case .builtIn:
            if !invokeBuiltinsThroughBroker {
                providers = [NativeLocalTaskBuiltinDiscoveryProvider(
                    allowedCapabilities: builtinCapabilities,
                    frozenBundle: productSkillBundle
                )]
            } else {
                guard let resolvedProject else {
                    throw NativePluginRuntimeError.invalidRequest("当前会话没有绑定项目能力")
                }
                providers = [NativeAgentBuiltinToolProvider(
                    service: service,
                    runContext: runContext,
                    resolvedProject: resolvedProject,
                    allowedCapabilities: builtinCapabilities
                )]
            }
        case let .plugin(plugin):
            let workspace = isMessageRun
                ? try await service.taskExecutionConversationRoot(
                    ownerUserID: ownerUserID, conversationID: runContext.pluginWorkspaceID
                ) : fallbackWorkspaceRootURL
            let pluginProviders = try await service.makeAgentPluginSkillToolProviders(
                ownerUserID: ownerUserID,
                runContext: runContext,
                plugins: [plugin],
                projectContext: projectContext,
                fallbackWorkspaceID: isMessageRun ? runContext.projectID : fallbackWorkspaceID,
                fallbackWorkspaceRootURL: workspace,
                readOnlyProject: readOnlyProject,
                executionPresentation: executionPresentation
            )
            guard let first = pluginProviders.first else {
                throw NativePluginRuntimeError.invalidRequest("Plugin 没有可用的 MCP 组件")
            }
            pluginSkillSnapshotsByOption[option.token] = first.pluginSkillSnapshot
            pluginSkillSessionsByOption[option.token] = first.pluginSkillSession
            for skillName in activatedSkillNamesByOption[option.token, default: []].sorted() {
                _ = try await first.pluginSkillSession.activate(named: skillName)
            }
            pluginProvidersByOption[option.token] = pluginProviders
            pluginCatalogRevisionByOption[option.token] =
                try await pluginProviders.asyncCatalogRevision()
            providers = pluginProviders.map { $0 as any AgentToolProvider }
        case let .unavailablePlugin(reason):
            throw CapabilityUnavailable(message: reason)
        }
        let registry = try await AgentToolProviderRegistry(providers: providers)
        if case .builtIn = option.kind {
            let available = Set(try registry.definitions.flatMap { definition in
                if !invokeBuiltinsThroughBroker,
                   !NativeLocalAgentPlatformToolCatalog.taskExecutionToolNames.contains(definition.name) {
                    return [String]()
                }
                return try catalogSkillNames(for: definition)
            }).union(availableRuntimeProductSkillNames)
            activatedSkillNamesByOption[option.token] =
                activatedSkillNamesByOption[option.token, default: []].intersection(available)
        }
        registries[option.token] = registry
        return registry
    }

    private static let taskToolNames = NativeLocalTaskBuiltinDiscoveryProvider.authorizedVisibleToolNames(
        allowedCapabilities: Set(LocalAgentTodoBuiltinCapability.allCases), frozenBundle: nil
    ).union(NativeLocalAgentPlatformToolCatalog.taskExecutionRemoteToolNames)

    private func invocationMode(for option: CapabilityOption) -> String {
        if case .builtIn = option.kind, !invokeBuiltinsThroughBroker {
            return "direct_task_tool"
        }
        return "capability_invoke"
    }

    func decode<Value: Decodable>(_ type: Value.Type, from json: String) throws -> Value {
        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(Value.self, from: Data(json.utf8))
        } catch {
            throw NativePluginRuntimeError.invalidRequest("能力发现工具参数无效")
        }
    }

    private func outcome<Value: Encodable>(_ value: Value) throws -> AgentToolOutcome {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return .init(redact(String(decoding: try encoder.encode(value), as: UTF8.self)))
    }

    private func reusedDiscovery(_ previous: DiscoveryResult) throws -> AgentToolOutcome {
        let value = try JSONDecoder().decode(NativeJSONValue.self, from: Data(previous.outcome.content.utf8))
        guard var fields = value.jsonObject else { return previous.outcome }
        fields["reused_from_call_id"] = .string(previous.callID)
        return try outcome(NativeJSONValue.object(fields))
    }

    private func redact(_ value: String) -> String {
        value.replacingOccurrences(of: runContext.projectID, with: "[internal-project]")
    }
}

private extension Array where Element == NativeAgentPluginToolProvider {
    func asyncCatalogRevision() async throws -> UInt64 {
        var revision: UInt64 = 0
        for provider in self {
            revision &+= try await provider.catalogRevision()
        }
        return revision
    }
}
