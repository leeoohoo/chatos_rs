import ChatOSCore
import Foundation

/// Resolve names against installed metadata only. A tool call cannot grant itself a new target
/// by supplying a different display name, npm request or replacement ID.
enum NativePluginUpdateScope {
    static func isShortUpdate(_ message: String) -> Bool {
        let value = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value.range(
            of: #"^(?:确认|继续|请|直接|帮我|重新)?\s*(?:更新|升级|update|upgrade)(?:一下)?[啊呀吧嘛啦哦哇]?[\s。!！]*$"#,
            options: .regularExpression
        ) != nil
    }

    static func allows(_ requestedID: String, request: String, installed: [LocalAgentJSONValue]) -> Bool {
        let text = request.lowercased()
        var aliases: [String: Set<String>] = [:]
        var known = Set<String>()
        for item in installed {
            guard case let .object(fields) = item, case let .string(id)? = fields["plugin_id"] else { continue }
            known.insert(id)
            var names = [id]
            for key in ["display_name", "package_name"] {
                if case let .string(name)? = fields[key] { names.append(name) }
            }
            if case let .array(keys)? = fields["component_keys"] {
                for case let .string(key) in keys { names.append(key) }
            }
            for name in names {
                let alias = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                guard !alias.isEmpty, alias.count <= 200 else { continue }
                aliases[alias, default: []].insert(id)
                if let word = alias.split(whereSeparator: { $0.isWhitespace || $0 == "-" }).first,
                   word.count >= 4, !["plugin", "local", "chatos", "server", "plan", "tools"].contains(word) {
                    aliases[String(word), default: []].insert(id)
                }
            }
        }
        guard known.contains(requestedID) else { return false }
        if text.range(of: #"^(?:请|你|帮我|直接|确认|\s)*(?:(?:更新|升级)(?:一下)?\s*(?:全部|所有)(?:已安装的?)?(?:插件)?|把(?:全部|所有)(?:已安装的?)?插件都?(?:更新|升级)(?:一下)?)[。！! ]*$|^(?:please )?(?:update|upgrade) all(?: plugins)?[.! ]*$"#,
                      options: .regularExpression) != nil { return true }
        // Longest names win, so "Craft Anything" can still disambiguate two "Craft" plugins.
        var remaining = text
        // Ignore earlier targets when the user narrows their request in the same message.
        if let limit = text.range(of: #"(?:只要|只需|仅需|仅|只)\s*(?:更新|升级)|\b(?:only (?:update|upgrade)|(?:update|upgrade) only)\b"#,
                                  options: [.regularExpression, .backwards]) {
            remaining = String(text[limit.lowerBound...])
        }
        if let boundary = remaining.range(
            of: #"(?:更新|升级|\bupdate\b|\bupgrade\b).*?(?=查看|看看|检查|查询|对比|比较|顺便|但|至于|\b(?:check|compare|inspect|but)\b)"#,
            options: .regularExpression
        ) {
            remaining = String(remaining[..<boundary.upperBound])
        }
        var targets = Set<String>()
        for alias in aliases.keys.sorted(by: { $0.count > $1.count }) {
            let escaped = NSRegularExpression.escapedPattern(for: alias)
            let pattern = "(?<![a-z0-9_@./-])" + escaped + "(?![a-z0-9_@/-]|\\.[a-z0-9])"
            guard remaining.range(of: pattern, options: .regularExpression) != nil else { continue }
            if let ids = aliases[alias], ids.count == 1 { targets.formUnion(ids) }
            remaining = remaining.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return targets.contains(requestedID)
    }
}
