import ChatOSCore
import Foundation

struct LocalConnectorThinkingOption: Identifiable, Equatable {
    var id: String { value.isEmpty ? "default" : value }
    var value: String
    var label: String
}

enum LocalConnectorThinkingOptions {
    static func options(provider: String?) -> [LocalConnectorThinkingOption] {
        switch normalized(provider) {
        case "deepseek":
            return values([("", "默认"), ("none", "关闭"), ("high", "high"), ("max", "max")])
        case "kimi", "kimik2", "moonshot":
            return values([("", "默认"), ("auto", "auto"), ("none", "关闭")])
        case "glm", "zhipu", "zai":
            return values([
                ("", "默认"), ("none", "none"), ("low", "low"),
                ("medium", "medium"), ("high", "high"), ("xhigh", "xhigh"),
            ])
        default:
            return values([
                ("", "默认"), ("none", "none"), ("minimal", "minimal"),
                ("low", "low"), ("medium", "medium"), ("high", "high"),
                ("xhigh", "xhigh"),
            ])
        }
    }

    static func normalizedValue(_ value: String?, provider: String?) -> String {
        let candidate = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return options(provider: provider).contains(where: { $0.value == candidate })
            ? candidate
            : ""
    }

    private static func normalized(_ provider: String?) -> String {
        (provider ?? "gpt")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
    }

    private static func values(_ pairs: [(String, String)]) -> [LocalConnectorThinkingOption] {
        pairs.map { .init(value: $0.0, label: $0.1) }
    }
}
