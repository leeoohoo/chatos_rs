import Foundation

/// Local guidance supplements the Host's chat/task policy. It never selects a wire protocol.
public struct ModelPromptTemplate: Decodable, Sendable, Identifiable {
    public let id: String
    public let label: String
    public let aliases: [String]
    public let instructions: String

    public static let all: [Self] = {
        guard let url = ChatOSModelCapabilitiesResourceBundle.bundle.url(
            forResource: "ModelPromptTemplates", withExtension: "json"
        ), let data = try? Data(contentsOf: url),
           let templates = try? JSONDecoder().decode([Self].self, from: data) else {
            preconditionFailure("Missing or invalid model prompt templates")
        }
        return templates
    }()

    public static func selection(_ value: String?) -> String {
        let value = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().replacingOccurrences(of: "-", with: "_")
        if value.isEmpty || value == "auto" { return "auto" }
        return all.first { $0.id == value || $0.aliases.contains(value) }?.id ?? value
    }

    public static func resolve(_ value: String?, provider: String) -> Self? {
        let choice = selection(value)
        let id = choice == "auto" ? selection(provider) : choice
        return all.first { $0.id == id }
    }
}
