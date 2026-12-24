import Foundation

public enum AgentWorkPrompt: String, CaseIterable, Sendable {
    case autonomy = "Autonomy", delegation = "Delegation", recovery = "Recovery"
    case direct = "Direct", inbox = "Inbox", voice = "Voice", directory = "Directory"
    case directTask = "DirectTask", directResult = "DirectResult", discovery = "Discovery"

    public func text(_ language: ChatOSLanguage) -> String {
        if self == .discovery, language == .english {
            guard let skill = try? BundledAgentSkillLoader.load(named: "chatos-capability-discovery") else {
                fatalError("Missing bundled capability discovery skill")
            }
            return skill.instructions
        }
        let name = "AgentPrompt.\(rawValue).\(language.rawValue)"
        guard let url = ChatOSCoreResourceBundle.bundle.url(forResource: name, withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            fatalError("Missing Agent guidance: \(name)")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
