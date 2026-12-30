import ChatOSCore

extension ProjectAgentMessagePage {
    var historyCursor: String? { hasMore ? nextCursorMessageID : nil }
}

enum AgentChatHistory {
    static func merge(
        _ current: [ProjectAgentMessage],
        with incoming: [ProjectAgentMessage]
    ) -> [ProjectAgentMessage] {
        // Most room changes do not alter the visible page. Avoid rebuilding
        // and sorting all the older pages the user has already loaded.
        if current.suffix(incoming.count).elementsEqual(incoming) { return current }
        var byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        for message in incoming {
            byID[message.id] = message
        }
        return byID.values.sorted {
            ($0.createdAtUnixMs, $0.id) < ($1.createdAtUnixMs, $1.id)
        }
    }
}
