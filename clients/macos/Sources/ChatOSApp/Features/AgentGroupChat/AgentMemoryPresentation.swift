import ChatOSAPI
import ChatOSCore
import Foundation

/// Keep display copy separate from the stored value used for corrections and recall.
struct AgentMemoryPresentation {
    let heading: String?
    let text: String

    init(key: String, value: String, language: ChatOSLanguage) {
        let content = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = key.replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2",
                                             options: .regularExpression)
            .split(whereSeparator: { $0.isWhitespace || "_-.".contains($0) })
        let normalized = words.joined(separator: "_").lowercased()
        let english = language == .english
        // Newly generated sentences, multiline notes and corrections stand on their own.
        guard !content.isEmpty, content.count <= 48, !content.contains(where: \.isNewline),
              !content.hasSuffix("."), !content.contains(where: { "。！？!?，,；;：".contains($0) }) else {
            heading = nil
            text = content
            return
        }
        switch normalized {
        case "preferred_language", "communication_language", "preferred_communication_language", "reply_language":
            // Only expand an actual language name. Preserve free-form qualifications.
            if Self.languageNames.contains(content.lowercased()) {
                heading = nil
                text = english ? "You prefer to communicate in \(content)." : "你偏好用\(content)交流。"
            } else {
                heading = english ? "Language preference" : "交流语言"
                text = content
            }
        case "project_name":
            heading = nil
            text = english ? "The project is called “\(content)”." : "项目名称是「\(content)」。"
        default:
            text = content
            let label = Self.labels[normalized]
            if let label {
                heading = english ? label.en : label.zh
            } else if content.count <= 16, !words.isEmpty, words.count <= 5,
                      !words.contains(where: { $0.count > 32 }) {
                // Imported facts can have arbitrary keys. Give short fragments their
                // original context without translating or guessing the underlying fact.
                let caption = words.joined(separator: " ")
                heading = caption.caseInsensitiveCompare(content) == .orderedSame ? nil :
                    caption.prefix(1).uppercased() + caption.dropFirst()
            } else {
                heading = nil
            }
        }
    }

    private static let languageNames: Set<String> = {
        let locales = ChatOSLanguage.allCases.map(\.locale)
        return Set(Locale.LanguageCode.isoLanguageCodes.flatMap { code in
            locales.compactMap { $0.localizedString(forLanguageCode: code.identifier)?.lowercased() }
        })
    }()

    private static let labels: [String: (zh: String, en: String)] = [
        "preferred_name": ("你希望别人这样称呼你", "Preferred name"),
        "timezone": ("你所在的时区", "Time zone"),
        "preferred_timezone": ("你偏好的时区", "Preferred time zone"),
        "response_style": ("你偏好的回复风格", "Preferred response style"),
        "project_type": ("项目类型", "Project type"),
        "tech_stack": ("技术栈", "Technology stack"),
        "project_path": ("项目路径", "Project path"),
        "build_directory": ("构建目录", "Build directory"),
        "runtime_directory": ("运行目录", "Runtime directory"),
        "local_site_url": ("本地访问地址", "Local site address"),
        "open_question": ("待确认的问题", "Open question"),
        "next_step": ("下一步", "Next step")
    ]

    static func sourceDate(_ value: String?, language: ChatOSLanguage) -> String? {
        guard let value else { return nil }
        let instant = (try? Date(value, strategy: .iso8601)) ??
            (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        return instant?.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: language.locale))
    }
}
