import ChatOSAgentRuntime
import ChatOSCore
import Foundation

enum NativeApprovalDecision: Sendable, Equatable {
    case approve(reason: String, rememberAllow: Bool)
    case deny(reason: String)
    case askUser(reason: String)
}

struct NativeApprovalAgentRequest: Sendable {
    var command: String
    var arguments: [String]
    var cwd: String
    var source: String
    var projectRoot: URL
    var riskLevel: String
    var riskReason: String?
    var purpose: String? = nil
    var requestedPermissionsDescription: String?
}

struct NativeApprovalAgentModelConfiguration: Sendable, Equatable {
    let provider: String
    let configID: String
    let baseURL: URL
    let model: String
    let apiKey: String
    let temperature: Double?
    let maxOutputTokens: Int?
    let capability: AgentModelCapabilitySnapshot

    init(snapshot: LocalAgentModelConfigSnapshot, apiKey: String) throws {
        guard let baseURL = URL(string: snapshot.baseURL),
              baseURL.scheme == "https" || baseURL.scheme == "http",
              snapshot.model.trimmedNonEmpty != nil,
              apiKey.trimmedNonEmpty != nil else {
            throw NativeApprovalAgentError.invalidModelConfiguration
        }
        provider = snapshot.provider
        configID = snapshot.modelConfigRef
        self.baseURL = baseURL
        model = snapshot.model
        self.apiKey = apiKey
        temperature = snapshot.temperature
        maxOutputTokens = snapshot.maxOutputTokens.flatMap(Int.init(exactly:))
        guard let contextWindowTokens = Int(exactly: snapshot.contextWindowTokens),
              let outputReserveTokens = Int(exactly: snapshot.outputReserveTokens) else {
            throw NativeApprovalAgentError.invalidModelConfiguration
        }
        capability = try AgentModelCapabilitySnapshot(
            revision: snapshot.modelCapabilityRevision,
            contextWindowTokens: contextWindowTokens,
            outputReserveTokens: outputReserveTokens,
            protocolOverheadEstimatorID: snapshot.protocolOverheadEstimatorID,
            tokenizerID: snapshot.tokenizerID
        )
    }
}

struct NativeApprovalAgentRuntimeConfiguration: Sendable, Equatable {
    let ownerUserID: String
    let model: NativeApprovalAgentModelConfiguration
    var language: ChatOSLanguage { .promptLanguage(for: ownerUserID) }
    var systemPrompt: String { LocalAgentPromptCatalog.render(.approvalSystem, language: language) }
    let thinkingLevel: String?
}

struct NativeApprovalAgent: Sendable {
    static let agentKey = "local_connector_command_approval_agent"
    private let tools = NativeApprovalAgentTools()
    private let settingsStore: AgentSettingsStore

    init(settingsStore: AgentSettingsStore = .init()) { self.settingsStore = settingsStore }

    func evaluate(
        request: NativeApprovalAgentRequest,
        model: NativeApprovalAgentModelConfiguration,
        systemPrompt: String,
        language: ChatOSLanguage = .english,
        thinkingLevel: String?,
        runID: UUID = UUID(),
        runtimeScope: String? = nil,
        contextProvider: AgentMemoryContextProvider? = nil
    ) async -> NativeApprovalDecision {
        do {
            let policy = try settingsStore.load().effective(.approval)
            let client = try Self.makeModelClient(model: model, policy: policy, thinkingLevel: thinkingLevel)
            return await evaluate(
                request: request, modelClient: client, systemPrompt: systemPrompt, language: language, policy: policy,
                runID: runID, runtimeScope: runtimeScope, contextProvider: contextProvider
            )
        } catch {
            return .askUser(reason: "本机审批 Agent 不可用：\(error.localizedDescription)")
        }
    }

    static func makeModelClient(
        model: NativeApprovalAgentModelConfiguration,
        policy: AgentRunPolicy,
        thinkingLevel: String?
    ) throws -> any AgentModelClient {
        let maximumOutputTokens = model.maxOutputTokens
        if let maximumOutputTokens, maximumOutputTokens <= 0 {
            throw AgentRuntimeError.invalidPolicy
        }
        return try AgentResponsesModelClient(
            baseURL: model.baseURL, model: model.model, apiKey: model.apiKey,
            thinking: thinkingLevel, maximumOutputTokens: maximumOutputTokens,
            temperature: model.temperature,
            capabilitySnapshot: model.capability, provider: model.provider
        )
    }

    /// Shared loop with a separate read-only registry. Production callers provide
    /// a Memory Engine context so prompts, tool calls, and tool results share the
    /// same durable audit contract as the story and server Agents.
    func evaluate(request: NativeApprovalAgentRequest, modelClient: any AgentModelClient,
                  systemPrompt: String, language: ChatOSLanguage = .english,
                  policy: AgentRunPolicy, runID: UUID = UUID(), runtimeScope: String? = nil,
                  contextProvider: AgentMemoryContextProvider? = nil) async -> NativeApprovalDecision {
        do {
            guard systemPrompt.trimmedNonEmpty != nil else {
                throw NativeApprovalAgentError.invalidSystemPrompt
            }
            let definitions = try Self.toolDefinitions(language: language)
            let operationSkill = try BundledAgentSkillLoader.load(
                named: "chatos-command-approval"
            )
            let scope = runtimeScope ?? "approval:\(runID.uuidString)"
            var checkpoint = AgentRunCheckpoint(scope: scope, messages: [
                .init(
                    role: .system,
                    content: systemPrompt + "\n\n" + operationSkill.instructions
                ),
                .init(role: .user, content: prompt(for: request, language: language)),
            ])
            checkpoint.id = runID
            if let contextProvider {
                checkpoint = try contextProvider.bind(checkpoint)
            }
            let result = try await AgentRuntime().run(checkpoint: checkpoint, scope: checkpoint.scope, policy: policy,
                model: modelClient, tools: definitions, execute: { call in
                    let arguments = try decodeArguments(call.arguments)
                    if call.name == "approval_decision" {
                        _ = try decision(from: arguments)
                        return .init(call.arguments)
                    }
                    let output = tools.execute(name: call.name, arguments: arguments, projectRoot: request.projectRoot)
                    return output.hasPrefix("工具执行失败：") ? .failure(output) : .init(output)
                }, contextProvider: contextProvider)
            guard result.status == .completed, let output = result.result else {
                return .askUser(reason: result.stopReason ?? "本机审批 Agent 未形成有效结论，已转交人工确认。")
            }
            return try decision(from: decodeArguments(output))
        } catch {
            return .askUser(reason: "本机审批 Agent 不可用：\(error.localizedDescription)")
        }
    }

    private func decodeArguments(_ text: String) throws -> [String: Any] {
        guard let data = text.data(using: .utf8),
              let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NativeApprovalAgentError.invalidToolArguments
        }
        return value
    }

    private func decision(from arguments: [String: Any]) throws -> NativeApprovalDecision {
        guard let rawDecision = arguments["decision"] as? String,
              let reason = (arguments["reason"] as? String)?.trimmedNonEmpty else {
            throw NativeApprovalAgentError.invalidDecision
        }
        switch rawDecision {
        case "approve":
            return .approve(reason: reason, rememberAllow: arguments["remember_allow"] as? Bool ?? false)
        case "deny":
            return .deny(reason: reason)
        case "ask_user":
            return .askUser(reason: reason)
        default:
            throw NativeApprovalAgentError.invalidDecision
        }
    }

    private func prompt(for request: NativeApprovalAgentRequest, language: ChatOSLanguage) -> String {
        LocalAgentPromptCatalog.render(
            .approvalUser, language: language,
            values: [
                "source": request.source,
                "cwd": request.cwd,
                "operation": ([request.command] + request.arguments).joined(separator: " "),
                "purpose": request.purpose ?? "null",
                "requested_permissions": request.requestedPermissionsDescription ?? "null",
                "risk_level": request.riskLevel,
                "risk_reason": request.riskReason ?? LocalAgentPromptCatalog.render(.approvalNone, language: language),
            ]
        )
    }

    private static func toolSchemas(language: ChatOSLanguage) -> [[String: Any]] { [
        functionTool("read_file_raw", LocalAgentPromptCatalog.render(.approvalRead, language: language), [
            "type": "object", "properties": ["path": ["type": "string"]], "required": ["path"],
        ]),
        functionTool("read_file_range", LocalAgentPromptCatalog.render(.approvalRange, language: language), [
            "type": "object",
            "properties": [
                "path": ["type": "string"],
                "start_line": ["type": "integer", "minimum": 1],
                "end_line": ["type": "integer", "minimum": 1],
            ],
            "required": ["path", "start_line", "end_line"],
        ]),
        functionTool("list_dir", LocalAgentPromptCatalog.render(.approvalList, language: language), [
            "type": "object", "properties": ["path": ["type": "string"]], "required": ["path"],
        ]),
        functionTool("search_text", LocalAgentPromptCatalog.render(.approvalSearch, language: language), [
            "type": "object",
            "properties": [
                "query": ["type": "string"],
                "path": ["type": "string"],
            ],
            "required": ["query"],
        ]),
        functionTool("approval_decision", LocalAgentPromptCatalog.render(.approvalDecide, language: language), [
            "type": "object",
            "properties": [
                "decision": ["type": "string", "enum": ["approve", "deny", "ask_user"]],
                "reason": ["type": "string"],
                "remember_allow": ["type": "boolean"],
            ],
            "required": ["decision", "reason"],
        ]),
    ] }

    private static func toolDefinitions(language: ChatOSLanguage = .english) throws -> [AgentToolDefinition] {
        try toolSchemas(language: language).map { schema -> AgentToolDefinition in
            guard let function = schema["function"] as? [String: Any],
                  let name = function["name"] as? String,
                  let description = function["description"] as? String,
                  let parameters = function["parameters"] as? [String: Any] else {
                throw NativeApprovalAgentError.invalidToolArguments
            }
            return .init(
                name: name,
                description: description,
                schema: try JSONSerialization.data(withJSONObject: parameters),
                effect: name == "approval_decision" ? .terminal : .readOnly,
                providerID: ProductToolProviderID.commandApproval,
                skillBindingID: ProductToolSkillBindingID.commandApproval
            )
        }
    }

    static func skillCoverageReport() throws -> ToolSkillCoverageReport {
        ToolSkillCoverageCatalog.product.audit(try toolDefinitions().map {
            .init(
                providerID: $0.providerID,
                toolName: $0.name,
                skillBindingID: $0.skillBindingID
            )
        })
    }

    private static func functionTool(
        _ name: String,
        _ description: String,
        _ parameters: [String: Any]
    ) -> [String: Any] {
        [
            "type": "function",
            "function": [
                "name": name,
                "description": description,
                "parameters": parameters,
            ],
        ]
    }
}

private enum NativeApprovalAgentError: LocalizedError {
    case invalidModelConfiguration
    case invalidSystemPrompt
    case invalidToolArguments
    case invalidDecision

    var errorDescription: String? {
        switch self {
        case .invalidModelConfiguration: "审批模型配置缺少 Base URL、模型名或 API Key"
        case .invalidSystemPrompt: "审批 Agent 的系统提示词缺失"
        case .invalidToolArguments: "审批模型返回了无效工具参数"
        case .invalidDecision: "审批模型没有返回有效审批结论"
        }
    }
}

private extension String {
    var trimmedNonEmpty: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
