import ChatOSAgentRuntime
import ChatOSCore
import Foundation

struct NativeAgentPluginToolProvider: AgentToolProvider, Sendable {
    private let service: NativeLocalConnectorService
    private let runtimeStore: NativePluginRuntimeStore
    private let identity: NativePluginRuntimeStore.Identity
    private let displayName: String
    private let reaRequirements: NativeREARequirements?
    private let isSkillsOnly: Bool
    private let ownerUserID: String
    private let projectRootURL: URL
    private let workspaceID: String
    private let permissionSnapshot: Set<String>
    private let executionPresentation: NativeAgentPluginExecutionPresentation
    private let lease: NativeAgentPluginSessionLease
    let pluginSkillSnapshot: PluginSkillSnapshot
    let pluginSkillSession: PluginToolSkillSession

    init(
        service: NativeLocalConnectorService,
        runtimeStore: NativePluginRuntimeStore,
        identity: NativePluginRuntimeStore.Identity,
        tools: [NativeJSONValue],
        displayName: String,
        ownerUserID: String,
        projectRootURL: URL,
        workspaceID: String,
        permissionSnapshot: Set<String>,
        executionPresentation: NativeAgentPluginExecutionPresentation = .agentGroupChat,
        pluginSkillSnapshot: PluginSkillSnapshot,
        pluginSkillSession: PluginToolSkillSession,
        reaRequirements: NativeREARequirements? = nil
    ) throws {
        self.service = service
        self.runtimeStore = runtimeStore
        self.identity = identity
        self.ownerUserID = ownerUserID
        self.projectRootURL = projectRootURL
        self.workspaceID = workspaceID
        self.permissionSnapshot = permissionSnapshot
        self.executionPresentation = executionPresentation
        self.displayName = displayName
        self.reaRequirements = reaRequirements
        self.isSkillsOnly = tools.isEmpty
        self.pluginSkillSnapshot = pluginSkillSnapshot
        self.pluginSkillSession = pluginSkillSession
        self.lease = .init(runtimeStore: runtimeStore, adapterSessionID: identity.adapterSessionID)

        for tool in tools {
            _ = try metadata(for: tool)
        }
    }

    func definitions() async throws -> [AgentToolDefinition] {
        _ = lease
        if isSkillsOnly { return [] }
        guard let catalog = try await runtimeStore.toolCatalog(
            adapterSessionID: identity.adapterSessionID
        ) else {
            throw NativePluginRuntimeError.sessionNotFound
        }
        var definitions = try catalog.tools.map { try metadata(for: $0).definition }
        if supportsBrowserLogin, let form = definitions.first(where: { $0.name == "browser_fill_form" }),
           definitions.contains(where: { $0.name == "browser_cdp_send" }),
           !definitions.contains(where: { $0.name == BrowserLoginGrant.toolName }) {
            definitions.append(BrowserLoginGrant.definition(gate: form.pluginSkillGate))
        }
        return definitions
    }

    private var supportsBrowserLogin: Bool {
        identity.pluginKey == NativeBrowserPluginIdentity.marketplaceKey
            && identity.componentKey == NativeBrowserPluginIdentity.componentKey
            && executionPresentation.loginScope?.owner == ownerUserID
            && BrowserLoginGrant.permissions.isSubset(of: permissionSnapshot)
    }

    func catalogRevision() async throws -> UInt64 {
        if isSkillsOnly { return 0 }
        return try await runtimeStore.toolCatalog(
            adapterSessionID: identity.adapterSessionID
        )?.revision ?? 0
    }

    func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        do {
            try Task.checkCancellation()
            if call.name == BrowserLoginGrant.toolName, identity.pluginKey == NativeBrowserPluginIdentity.marketplaceKey {
                guard supportsBrowserLogin, let scope = executionPresentation.loginScope,
                      let args = try? JSONDecoder().decode(NativeJSONValue.self, from: Data(call.arguments.utf8)),
                      args.jsonObject?.isEmpty == true,
                      let form = await runtimeStore.toolDefinition(name: "browser_fill_form",
                                                                  adapterSessionID: identity.adapterSessionID)
                else { return .failure("私密登录只接受空对象，请勿提供账号、密码或页面脚本。") }
                if let gate = try metadata(for: form).skillGate {
                    let missing = try await pluginSkillSession.missingSkills(for: gate, arguments: Data("{}".utf8))
                    guard missing.isEmpty else { return .failure("请激活表单操作所需的 Skill。") }
                }
                return await service.submitBrowserLogin(scope: scope, session: identity.adapterSessionID)
            }
            guard let definition = await runtimeStore.toolDefinition(
                name: call.name,
                adapterSessionID: identity.adapterSessionID
            ),
                  let data = call.arguments.data(using: .utf8) else {
                return .failure("Plugin 工具不可用：\(call.name)")
            }
            var arguments = try JSONDecoder().decode(NativeJSONValue.self, from: data)
            guard arguments.jsonObject != nil else {
                return .failure("Plugin 工具参数必须是 JSON 对象。")
            }
            if let gate = try metadata(for: definition).skillGate {
                let missing = try await pluginSkillSession.missingSkills(
                    for: gate,
                    arguments: data
                )
                guard missing.isEmpty else {
                    return .failure(
                        "调用此 Plugin 工具前必须先激活 Skill："
                            + missing.joined(separator: ", ")
                    )
                }
            }
            let policy = NativeLocalConnectorService.toolPolicy(
                definition,
                componentKey: identity.componentKey,
                toolName: call.name
            )
            if call.name == "browser_session_open" {
                if let isolated = arguments.jsonObject?["isolated"], isolated.jsonBool == nil {
                    return .failure("browser_session_open 的 isolated 必须是布尔值 true 或 false。")
                }
                let paired = (try? await service.isBrowserExtensionPaired(
                    pluginID: identity.pluginID
                )) == true
                arguments = NativeLocalConnectorService.browserSessionArguments(
                    arguments: arguments,
                    contextBody: [:],
                    browserExtensionPaired: paired
                )
            } else if call.name == "browser_cdp_send" {
                arguments = NativeLocalConnectorService.browserCDPArguments(
                    arguments, pluginKey: identity.pluginKey, componentKey: identity.componentKey
                )
            }
            let requiredPermissions = policy.requiredPermissions(for: arguments)
            guard requiredPermissions.isSubset(of: permissionSnapshot) else {
                return .failure("Plugin 工具请求了尚未授权的本机权限。")
            }
            if let issue = await reaRequirements?.preflight(tool: call.name, arguments: arguments) {
                try Task.checkCancellation()
                return .failure(issue)
            }
            try Task.checkCancellation()
            guard await service.approveAgentPluginTool(
                callID: call.id,
                componentKey: identity.componentKey,
                toolName: call.name,
                arguments: arguments,
                policy: policy,
                projectRootURL: projectRootURL,
                workspaceID: workspaceID,
                projectID: identity.projectID,
                executionPresentation: executionPresentation
            ) else {
                return .failure("用户未批准这次 Plugin 操作。")
            }
            try Task.checkCancellation()
            let timeout: Duration = .milliseconds(policy.timeoutMilliseconds)
            let rawResult: NativeJSONValue
            if identity.pluginID.caseInsensitiveCompare(NativeDesignScoutIdentity.pluginID) == .orderedSame,
               identity.componentKey == NativeDesignScoutIdentity.componentKey,
               let project = identity.projectID {
                rawResult = try await callDesignScout(
                    call, arguments: arguments, project: project, timeout: timeout
                )
            } else {
                rawResult = try await runtimeStore.call(
                    adapterSessionID: identity.adapterSessionID,
                    invocationID: call.id,
                    toolName: call.name,
                    arguments: arguments,
                    timeout: timeout
                )
            }
            // A reply already exists. A local registration/normalization error
            // cannot imply that the plugin operation did not run.
            do {
                try Task.checkCancellation()
                let deviceID = try await service.localProjectDeviceID(ownerUserID: ownerUserID)
                guard let deviceID else { return Self.resultProcessingFailure(rawResult) }
                let registered = try await runtimeStore.registerArtifacts(
                    adapterSessionID: identity.adapterSessionID,
                    result: rawResult,
                    ownerUserID: ownerUserID,
                    deviceID: deviceID,
                    workspaceID: workspaceID,
                    toolName: call.name
                )
                let imageNormalized = try await NativePluginModelImageNormalizer.normalizeForModel(
                    registered,
                    ownerUserID: ownerUserID
                )
                let normalized = NativePluginModelResultCanonicalizer.canonicalize(imageNormalized)
                let isError = normalized.jsonObject?["isError"]?.jsonBool == true
                return .init(
                    normalized.canonicalJSONString,
                    madeProgress: !isError,
                    isError: isError
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return Self.resultProcessingFailure(rawResult)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch NativePluginRuntimeError.cancelled {
            throw CancellationError()
        } catch let error as DesignScoutHostRequest.Failure {
            return .failure(error.localizedDescription)
        } catch let error as NativePluginRuntimeError {
            return .failure(NativeAgentPluginFailurePresenter.message(
                for: error,
                projectRootURLs: [projectRootURL]
            ))
        } catch {
            if NativeDesignScoutMedia.isBillable(call.name) {
                return .failure("设计模型调用未完成，可能已产生费用。请检查结果，勿自动重试。")
            }
            return .failure("Plugin 工具运行失败，请检查参数后重试。")
        }
    }

    static func resultProcessingFailure(_ reply: NativeJSONValue) -> AgentToolOutcome {
        // Unregistered artifacts and raw MCP content must stay private.
        let detail = NativeJSONValue.object([
            "error_code": .string("plugin_result_processing_failed"),
            "plugin_replied": .bool(true),
            "plugin_reported_error": reply.jsonObject?["isError"]?.jsonBool.map(NativeJSONValue.bool) ?? .null,
            "automatic_retry_safe": .bool(false),
            "message": .string("插件已返回，ChatOS 未能登记或处理结果。原操作可能已生效。"),
        ])
        return .failure(detail.canonicalJSONString)
    }

    private func callDesignScout(
        _ call: AgentToolCall,
        arguments: NativeJSONValue,
        project: String,
        timeout: Duration
    ) async throws -> NativeJSONValue {
        let key = NativeDesignScoutBindings.Key(owner: ownerUserID, project: project, run: identity.runID)
        let bindings = NativeDesignScoutBindings.shared
        guard await bindings.begin(key) else {
            throw NativePluginRuntimeError.invalidRequest("当前任务有一个设计操作正在执行，请完成后再调用。")
        }
        do {
            let result = try await performDesignScoutCall(call, arguments: arguments, key: key, timeout: timeout)
            await bindings.end(key)
            return result
        } catch {
            await bindings.end(key)
            throw error
        }
    }

    private func performDesignScoutCall(
        _ call: AgentToolCall,
        arguments: NativeJSONValue,
        key: NativeDesignScoutBindings.Key,
        timeout: Duration
    ) async throws -> NativeJSONValue {
        let bindings = NativeDesignScoutBindings.shared
        let previous = await bindings.selection(for: key)
        var context: [String: NativeJSONValue] = ["protocol": .number(1)]
        if let previous { context["selection"] = previous.scoutJSON }
        if call.name == "design_scout_save_direction", let previous,
           let preview = await bindings.preview(for: key),
           let image = await preview.directionImage(for: previous) {
            context["directionImage"] = .string(image.base64EncodedString())
        }
        if call.name == "design_scout_save_site_files" {
            let names = Set((arguments.jsonObject?["changes"]?.jsonArray ?? []).compactMap {
                $0.jsonObject?["attachment"]?.jsonString?.trimmingCharacters(in: .whitespacesAndNewlines)
            })
            if !names.isEmpty {
                guard let assets = await bindings.assetMount(for: key) else {
                    throw NativePluginRuntimeError.invalidRequest("请在此项目对话中选择 Web Design Scout，或从设计库导入。")
                }
                let values = try await assets.read(names: names)
                guard call.arguments.utf8.count + NativeJSONValue.array(values).canonicalJSONString.utf8.count < 7_500_000 else {
                    throw NativePluginRuntimeError.invalidRequest("这批站点文件超出传输上限，请分批保存。")
                }
                context["assets"] = .array(values)
            }
        }
        let media = try await service.designMedia(owner: ownerUserID)
        context["media"] = .bool(media != nil)
        var result = try await runtimeStore.call(
            adapterSessionID: identity.adapterSessionID,
            invocationID: call.id,
            toolName: call.name,
            arguments: arguments,
            timeout: timeout,
            hostMetadata: [NativeDesignScoutIdentity.metadataKey: .object(context)]
        )
        // MCP validates the exact draft and new path before any paid work.
        // Use only the approved arguments, never a prompt supplied by a plug-in response.
        if let media, let previous, result.jsonObject?["isError"]?.jsonBool == false,
           let operation = result.jsonObject?["_meta"]?.jsonObject?[NativeDesignScoutIdentity.metadataKey]?.jsonObject?["media"]?.jsonString {
            try Task.checkCancellation()
            if call.name == NativeDesignScoutMedia.generate, operation == "generate",
               previous.version == "draft", let prompt = arguments.jsonObject?["prompt"]?.jsonString,
               let shape = arguments.jsonObject?["shape"]?.jsonString {
                let data = try await media.artwork(prompt: prompt, shape: shape, owner: ownerUserID)
                try Task.checkCancellation()
                _ = try await service.designMedia(owner: ownerUserID)
                context["artwork"] = .string(data.base64EncodedString())
                result = try await runtimeStore.call(
                    adapterSessionID: identity.adapterSessionID, invocationID: call.id,
                    toolName: call.name, arguments: arguments, timeout: timeout,
                    hostMetadata: [NativeDesignScoutIdentity.metadataKey: .object(context)]
                )
            } else if call.name == NativeDesignScoutMedia.critique, operation == "critique",
                      let brief = arguments.jsonObject?["brief"]?.jsonString {
                guard let preview = await bindings.preview(for: key),
                      let jpeg = await preview.reviewImage(for: previous) else {
                    throw NativePluginRuntimeError.invalidRequest("请先打开要评审的页面。")
                }
                let comment = try await media.critique(brief: brief, jpeg: jpeg)
                try Task.checkCancellation()
                _ = try await service.designMedia(owner: ownerUserID)
                return .object(["isError": .bool(false), "content": .array([
                    .object(["type": .string("text"), "text": .string(String(comment.prefix(6000)))])
                ])])
            }
        }
        guard case var .object(output) = result else { return result }
        // The side channel remains inside the Host on success and failure.
        let instruction = output.removeValue(forKey: "_meta")?.jsonObject?[NativeDesignScoutIdentity.metadataKey]?.jsonObject
        guard output["isError"]?.jsonBool != true, let instruction else { return .object(output) }
        try Task.checkCancellation()
        let selection = instruction["selection"].flatMap(PluginDesignSelection.init(scoutJSON:))
        if let reported = instruction["selection"] {
            guard reported == .null || selection != nil else {
                throw NativePluginRuntimeError.invalidMCPResponse("插件返回的设计选择无效。")
            }
            if selection != previous { await bindings.setPreview(nil, for: key) }
            await bindings.set(selection, for: key)
        }
        if call.name == "design_scout_open_design_preview",
           let directive = instruction["render"]?.jsonObject,
           let selection, let viewport = directive["viewport"]?.jsonString {
            await bindings.setPreview(nil, for: key)
            let preview = try await NativeDesignScoutPreview.open(
                service: service,
                owner: key.owner,
                project: key.project,
                projectRoot: projectRootURL,
                selection: selection,
                viewport: viewport,
                installationSHA256: identity.artifactSHA256
            )
            do {
                let captured = try await preview.capture(waitMs: directive["waitMs"]?.jsonNumber ?? 0, firstRender: true)
                await bindings.setPreview(preview, for: key)
                return captured
            } catch {
                await preview.close()
                throw error
            }
        }
        if call.name == "design_scout_inspect_design_preview",
           let inspect = instruction["inspect"]?.jsonObject {
            guard let preview = await bindings.preview(for: key) else {
                throw NativePluginRuntimeError.invalidRequest("请先打开当前设计的预览。")
            }
            return try await preview.capture(click: inspect["click"]?.jsonString, scroll: inspect["scroll"]?.jsonNumber,
                                             waitMs: inspect["waitMs"]?.jsonNumber ?? 0)
        }
        return .object(output)
    }

    private static func effect(for tool: NativeJSONValue) -> AgentToolDefinition.Effect {
        let object = tool.jsonObject ?? [:]
        let meta = object["_meta"]?.jsonObject ?? [:]
        switch meta["chatos/effect"]?.jsonString {
        case "read_only", "readOnly": return .readOnly
        case "billable": return .billable
        case "write": return .write
        default:
            if meta["chatos/billable"]?.jsonBool == true { return .billable }
            if object["annotations"]?.jsonObject?["readOnlyHint"]?.jsonBool == true {
                return .readOnly
            }
            return .write
        }
    }

    private func metadata(
        for tool: NativeJSONValue
    ) throws -> (definition: AgentToolDefinition, skillGate: PluginToolSkillGate?) {
        guard let object = tool.jsonObject,
              let name = object["name"]?.jsonString,
              let schemaValue = object["inputSchema"] else {
            throw NativePluginRuntimeError.invalidMCPResponse("Plugin MCP 工具定义无效")
        }
        let schema = try JSONEncoder().encode(schemaValue)
        guard schema.count <= 512 * 1_024 else {
            throw NativePluginRuntimeError.invalidMCPResponse("Plugin MCP 工具 Schema 过大")
        }
        let description = object["description"]?.jsonString?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let gateData: Data?
        let gate: PluginToolSkillGate?
        if let rawGate = object["_meta"]?.jsonObject?["chatos/skillGate"] {
            let data = try JSONEncoder().encode(rawGate)
            let decoded = try PluginToolSkillGate.decode(data)
            let unknown = Set(decoded.catalogSkillNames)
                .subtracting(pluginSkillSnapshot.skillNames)
            guard unknown.isEmpty else {
                throw NativePluginRuntimeError.invalidMCPResponse(
                    "Plugin MCP 工具引用了不在固定快照中的 Skill："
                        + unknown.sorted().joined(separator: ", ")
                )
            }
            gateData = data
            gate = decoded
        } else if pluginSkillSnapshot.skillNames.count == 1,
                  let skillName = pluginSkillSnapshot.skillNames.first {
            let data = try JSONEncoder().encode(NativeJSONValue.object([
                "allOf": .array([.string(skillName)]),
            ]))
            gateData = data
            gate = try PluginToolSkillGate.decode(data)
        } else {
            gateData = nil
            gate = nil
        }
        return (
            .init(
                name: name,
                description: "[\(displayName)] " + (reaRequirements?.hint(for: name).map { $0 + " " } ?? "")
                    + (description?.isEmpty == false
                    ? description!
                    : "本地已安装 Plugin 提供的工具"),
                schema: schema,
                effect: Self.effect(for: tool),
                pluginSkillGate: gateData
            ),
            gate
        )
    }
}

private final class NativeAgentPluginSessionLease: @unchecked Sendable {
    private let runtimeStore: NativePluginRuntimeStore
    private let adapterSessionID: String

    init(runtimeStore: NativePluginRuntimeStore, adapterSessionID: String) {
        self.runtimeStore = runtimeStore
        self.adapterSessionID = adapterSessionID
    }

    deinit {
        let runtimeStore = runtimeStore
        let adapterSessionID = adapterSessionID
        Task {
            _ = await runtimeStore.cancel(
                adapterSessionID: adapterSessionID,
                invocationID: nil
            )
        }
    }
}

enum NativeAgentPluginFailurePresenter {
    static func message(
        for error: NativePluginRuntimeError,
        projectRootURLs: [URL]
    ) -> String {
        switch error {
        case let .mcpError(message):
            return "Plugin 工具拒绝了这次调用：\(sanitize(message, projectRootURLs: projectRootURLs))"
        case .invalidRequest:
            return "Plugin 工具参数或当前状态无效，请重新查看工具定义后重试。"
        case .invalidManifest:
            return "Plugin 安装或声明已失效，请重新安装后重试。"
        case let .permissionDenied(message):
            return "Plugin 权限检查未通过：\(sanitize(message, projectRootURLs: projectRootURLs))"
        case let .invalidMCPResponse(message):
            return "Plugin 返回了无效响应：\(sanitize(message, projectRootURLs: projectRootURLs))"
        case .sessionNotFound, .processUnavailable:
            return "Plugin 本机会话已结束，请重新查看该能力后重试。"
        case let .processExited(code, detail):
            guard let detail else {
                return "Plugin 本机进程已退出（\(code)），请重试。"
            }
            return "Plugin 本机进程已退出（\(code)）：\(sanitize(detail, projectRootURLs: projectRootURLs))"
        case .timeout:
            return "Plugin 工具调用超时，请缩小本次操作范围后重试。"
        case .cancelled:
            return "Plugin 工具调用已取消。"
        }
    }

    private static func sanitize(_ message: String, projectRootURLs: [URL]) -> String {
        var value = String(message.prefix(2_000))
        for path in projectRootURLs.map(\.path) + [NSHomeDirectory()]
        where !path.isEmpty {
            value = value.replacingOccurrences(of: path, with: "[local-path]")
        }
        let patterns = [
            #"(?i)(password|passwd|access[_-]?token|api[_-]?key|authorization)\s*[:=]\s*[^\s,;]+"#,
            #"(?<![A-Za-z0-9_])(?:file://)?/[A-Za-z0-9_./~%+@-]+"#,
            #"(?i)(?<![A-Za-z0-9_])[A-Z]:\\[^\s\"'<>]+"#,
        ]
        for pattern in patterns {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(value.startIndex..., in: value)
            value = expression.stringByReplacingMatches(
                in: value,
                range: range,
                withTemplate: pattern.contains("password") ? "$1=[redacted]" : "[local-path]"
            )
        }
        let compact = value
            .split(whereSeparator: \.isNewline)
            .prefix(8)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return compact.isEmpty ? "Plugin MCP 调用失败" : compact
    }
}
