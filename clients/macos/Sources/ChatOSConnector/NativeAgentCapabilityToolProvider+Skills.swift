import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension NativeAgentCapabilityToolProvider {
    struct CapabilityUnavailable: Error {
        let message: String
    }

    func canonicalSkillGate(
        for definition: AgentToolDefinition,
        option: CapabilityOption,
        skillNames: [String]
    ) throws -> NativeJSONValue {
        guard let data = definition.pluginSkillGate else {
            return .object(["all_of": .array(skillNames.map {
                .string(skillReference(named: $0, for: option))
            })])
        }
        let gate = try PluginToolSkillGate.decode(data)
        var result: [String: NativeJSONValue] = [
            "all_of": .array(gate.allOf.map { .string(skillReference(named: $0, for: option)) }),
        ]
        if let selector = gate.selectByArgument {
            result["select_by_argument"] = .object([
                "pointer": .string(selector.pointer),
                "map": .object(selector.map.mapValues { .string(skillReference(named: $0, for: option)) }),
            ])
        }
        return .object(result)
    }

    func catalogSkillNames(for definition: AgentToolDefinition) throws -> [String] {
        if let bundle = productSkillBundle,
           let providerID = definition.providerID,
           let bindingID = definition.skillBindingID {
            guard let binding = bundle.toolSkillBindings.first(where: {
                $0.providerID == providerID
                    && $0.bindingID == bindingID
                    && $0.toolNames.contains(definition.name)
            }) else {
                throw NativePluginRuntimeError.invalidRequest(
                    "任务冻结的 Product Skill 计划未覆盖已授权工具 \(definition.name)"
                )
            }
            guard binding.activationPolicy != .controlPlane else { return [] }
            return Array(Set([binding.routerSkillRef, binding.specialistSkillRef]))
                .map { String($0.dropFirst("product-skill:".count)) }.sorted()
        }
        guard let binding = skillBinding(for: definition),
              binding.activationPolicy != .controlPlane else {
            guard let gateData = definition.pluginSkillGate else { return [] }
            return try PluginToolSkillGate.decode(gateData).catalogSkillNames
        }
        return binding.requiredSkillNames
    }

    func skillSummary(
        named name: String,
        for option: CapabilityOption
    ) async throws -> SkillSummary {
        let skillRef = skillReference(named: name, for: option)
        switch option.kind {
        case .builtIn:
            if let document = try frozenProductDocument(named: name) {
                return .init(
                    skillRef: document.skillRef,
                    name: document.name,
                    role: document.role,
                    description: document.description
                )
            }
            let document = try BundledAgentSkillLoader.load(named: name)
            return .init(
                skillRef: skillRef,
                name: name,
                role: document.descriptor.role.rawValue,
                description: document.description
            )
        case .plugin:
            _ = try await registry(for: option)
            guard let snapshot = pluginSkillSnapshotsByOption[option.token] else {
                throw NativePluginRuntimeError.invalidRequest("Plugin Skill 固定快照不可用")
            }
            let document = try snapshot.document(named: name)
            return .init(
                skillRef: skillRef,
                name: name,
                role: document.role,
                description: document.description
            )
        case let .unavailablePlugin(reason):
            throw CapabilityUnavailable(message: reason)
        }
    }

    func skillReference(named name: String, for option: CapabilityOption) -> String {
        switch option.kind {
        case .builtIn:
            "product-skill:\(name)"
        case .plugin, .unavailablePlugin:
            "plugin-skill:\(option.token):\(name)"
        }
    }

    func recordDisclosedSkills(
        from response: NativeJSONValue,
        for option: CapabilityOption
    ) {
        guard case .plugin = option.kind,
              let object = response.jsonObject,
              object["view"]?.jsonString != "error" else { return }
        let prefix = "plugin-skill:\(option.token):"
        let names = object["skills"]?.jsonArray?.compactMap { value -> String? in
            guard let skillRef = value.jsonObject?["skill_ref"]?.jsonString,
                  skillRef.hasPrefix(prefix) else { return nil }
            let name = String(skillRef.dropFirst(prefix.count))
            return name.isEmpty ? nil : name
        } ?? []
        disclosedSkillNamesByOption[option.token, default: []].formUnion(names)
    }

    func resolveSkillSelection(
        skillRef rawSkillRef: String
    ) throws -> (option: CapabilityOption, skillName: String, skillRef: String) {
        let skillRef = rawSkillRef.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedOption: CapabilityOption
        let resolvedName: String
        let productPrefix = "product-skill:"
        let pluginPrefix = "plugin-skill:"
        if skillRef.hasPrefix(productPrefix) {
            let name = String(skillRef.dropFirst(productPrefix.count))
            guard !name.isEmpty,
                  let option = options.first(where: { option in
                      if case .builtIn = option.kind { return true }
                      return false
                  }) else {
                throw NativePluginRuntimeError.invalidRequest("Skill 引用无效或已经过期")
            }
            resolvedName = name
            resolvedOption = option
        } else if skillRef.hasPrefix(pluginPrefix) {
            let payload = String(skillRef.dropFirst(pluginPrefix.count))
            guard let separator = payload.firstIndex(of: ":") else {
                throw NativePluginRuntimeError.invalidRequest("Skill 引用无效或已经过期")
            }
            let optionToken = String(payload[..<separator])
            let name = String(payload[payload.index(after: separator)...])
            guard !optionToken.isEmpty, !name.isEmpty,
                  let option = options.first(where: { option in
                      switch option.kind {
                      case .plugin, .unavailablePlugin:
                          option.token == optionToken
                      case .builtIn:
                          false
                      }
                  }) else {
                throw NativePluginRuntimeError.invalidRequest("Skill 引用无效或已经过期")
            }
            resolvedName = name
            resolvedOption = option
        } else {
            throw NativePluginRuntimeError.invalidRequest("Skill 引用无效或已经过期")
        }
        return (
            resolvedOption,
            resolvedName,
            skillReference(named: resolvedName, for: resolvedOption)
        )
    }

    func activateSkill(
        named name: String,
        for option: CapabilityOption
    ) async throws -> (
        instructions: String,
        resourcePaths: [String]
    ) {
        switch option.kind {
        case .builtIn:
            if let document = try frozenProductDocument(named: name) {
                activatedSkillNamesByOption[option.token, default: []].insert(name)
                return (document.instructions, document.resources.map(\.relativePath))
            }
            let document = try BundledAgentSkillLoader.load(named: name)
            activatedSkillNamesByOption[option.token, default: []].insert(name)
            return (document.instructions, document.resourcePaths)
        case .plugin:
            _ = try await registry(for: option)
            guard let session = pluginSkillSessionsByOption[option.token] else {
                throw NativePluginRuntimeError.invalidRequest("Plugin Skill 固定快照不可用")
            }
            let document = try await session.activate(named: name)
            activatedSkillNamesByOption[option.token, default: []].insert(name)
            return (document.instructions, document.resourcePaths)
        case let .unavailablePlugin(reason):
            throw CapabilityUnavailable(message: reason)
        }
    }

    func readSkillResource(
        for option: CapabilityOption,
        skillName: String,
        relativePath: String,
        offset: Int,
        maximumCharacters: Int
    ) async throws -> ProgressiveSkillFileLoader.TextPage {
        switch option.kind {
        case .builtIn:
            _ = try await registry(for: option)
            guard activatedSkillNamesByOption[option.token]?.contains(skillName) == true else {
                throw NativePluginRuntimeError.invalidRequest(
                    "请先激活当前能力列出的 Skill，再读取它的参考资料。"
                )
            }
            if let document = try frozenProductDocument(named: skillName) {
                guard let resource = document.resources.first(where: {
                    $0.relativePath == relativePath
                }) else {
                    throw NativePluginRuntimeError.invalidRequest("Skill 固定快照中不存在该资源")
                }
                let scalars = Array(resource.content.unicodeScalars)
                guard offset >= 0, offset <= scalars.count, maximumCharacters > 0 else {
                    throw ProgressiveSkillFileLoader.LoaderError.invalidOffset
                }
                let end = offset + min(maximumCharacters, scalars.count - offset)
                return .init(
                    content: String(String.UnicodeScalarView(scalars[offset..<end])),
                    offset: offset,
                    nextOffset: end < scalars.count ? end : nil,
                    truncated: end < scalars.count
                )
            }
            return try BundledAgentSkillLoader.readResource(
                skillName: skillName,
                relativePath: relativePath,
                offset: offset,
                maximumCharacters: maximumCharacters
            )
        case .plugin:
            _ = try await registry(for: option)
            guard let session = pluginSkillSessionsByOption[option.token] else {
                throw NativePluginRuntimeError.invalidRequest("Plugin Skill 固定快照不可用")
            }
            return try await session.readResource(
                skillName: skillName,
                relativePath: relativePath,
                offset: offset,
                maximumCharacters: maximumCharacters
            )
        case let .unavailablePlugin(reason):
            throw CapabilityUnavailable(message: reason)
        }
    }

    func missingSkills(
        for definition: AgentToolDefinition,
        arguments: Data,
        option: CapabilityOption
    ) async throws -> [String] {
        if let gateData = definition.pluginSkillGate {
            guard let session = pluginSkillSessionsByOption[option.token] else {
                throw NativePluginRuntimeError.invalidRequest("Plugin Skill 固定快照不可用")
            }
            return try await session.missingSkills(
                for: PluginToolSkillGate.decode(gateData),
                arguments: arguments
            )
        }
        let required = Set(try catalogSkillNames(for: definition))
        let activated = activatedSkillNamesByOption[option.token] ?? []
        return required.subtracting(activated).sorted()
    }

    private func frozenProductDocument(named name: String) throws -> LocalAgentSkillDocumentSnapshot? {
        guard let bundle = productSkillBundle else { return nil }
        guard let document = bundle.documents.first(where: {
            $0.skillRef == "product-skill:\(name)" && $0.name == name
        }) else {
            throw NativePluginRuntimeError.invalidRequest("Skill 不属于当前 Run 的 Product 固定快照")
        }
        return document
    }

    var availableRuntimeProductSkillNames: Set<String> {
        Set(productSkillBundle?.toolSkillBindings
            .filter { binding in
                binding.activationPolicy == .runBound || selectedExternalMCPIDs.contains(where: {
                    binding.providerID == "chatos.external-mcp:\($0)"
                })
            }
            .flatMap { [$0.routerSkillRef, $0.specialistSkillRef] }
            .map { String($0.dropFirst("product-skill:".count)) } ?? [])
    }

    func skillBinding(for definition: AgentToolDefinition) -> ToolSkillBinding? {
        guard let providerID = definition.providerID,
              let bindingID = definition.skillBindingID else { return nil }
        return ToolSkillCoverageCatalog.product.binding(
            providerID: providerID,
            skillBindingID: bindingID
        )
    }
}
