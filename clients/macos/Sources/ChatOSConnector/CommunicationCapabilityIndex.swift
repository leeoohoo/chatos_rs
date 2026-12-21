import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// Supplies the same search entry point when no plugin broker is installed in this run.
/// The communication session merges its actual product bindings into the result.
struct LocalAgentBuiltinSearchProvider: AgentToolProvider {
    func definitions() async throws -> [AgentToolDefinition] {
        NativeAgentCapabilityBrokerToolCatalog.definitions.filter {
            $0.name == NativeAgentCapabilityBrokerToolCatalog.searchToolName
        }.map {
            var definition = $0
            definition.description = "Search built-in tools in the current communication scope. Use skill_ref and tool_names to activate."
            return definition
        }
    }

    func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        .init(#"{"matches":[]}"#)
    }
}

struct CommunicationCapabilityIndex {
    let tools: [String: AgentToolDefinition]

    init(_ definitions: [AgentToolDefinition]) {
        tools = Dictionary(uniqueKeysWithValues: definitions.map { ($0.name, $0) })
    }

    func label(_ name: String) -> String {
        guard let tool = tools[name], let reason = tool.unavailableReason else { return name }
        return "\(name) [\(reason) \(tool.unavailableAction ?? "")]"
    }

    func search(_ call: AgentToolCall, plugins: AgentToolOutcome, visible: [String],
                skills: [String: ProductToolSkillDescriptor], bySkill: [String: [String]]) throws -> AgentToolOutcome {
        let args = try LocalAgentChatToolProvider.arguments(call)
        let query = try LocalAgentChatToolProvider.requiredString(args, key: "query")
        let words = query.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard !words.isEmpty else { return .failure("Provide a capability name or short keywords.") }
        var response = try JSONSerialization.jsonObject(with: Data(plugins.content.utf8)) as? [String: Any] ?? [:]
        var matches: [[String: Any]] = []
        for ref in skills.keys.sorted() {
            guard let skill = skills[ref], let names = bySkill[ref] else { continue }
            let skillText = "\(skill.name) \(skill.description)".lowercased()
            var groups: [String: [String]] = [:]
            for name in names.sorted() {
                guard let tool = tools[name] else { continue }
                let text = "\(skillText) \(name) \(tool.description.lowercased())"
                let aliases = tool.discoveryKeywords ?? []
                guard words.contains(where: text.contains) || aliases.contains(where: query.lowercased().contains)
                else { continue }
                let status = tool.unavailableReason ?? (visible.contains(name) ? "available" : "activation_required")
                groups[status, default: []].append(name)
            }
            for status in groups.keys.sorted() {
                guard let names = groups[status] else { continue }
                var row: [String: Any] = ["skill_ref": ref, "tool_names": names, "status": status]
                let steps = Set(names.compactMap { tools[$0]?.unavailableAction })
                if !steps.isEmpty { row["actions"] = steps.sorted() }
                matches.append(row)
            }
        }
        response["builtins"] = matches
        let pluginMatches = response["matches"] as? [Any] ?? []
        response["search_status"] = matches.isEmpty && pluginMatches.isEmpty ? "no_match" : "matched"
        var result = plugins
        let data = try JSONSerialization.data(withJSONObject: response, options: .sortedKeys)
        result.content = String(decoding: data, as: UTF8.self)
        return result
    }
}
