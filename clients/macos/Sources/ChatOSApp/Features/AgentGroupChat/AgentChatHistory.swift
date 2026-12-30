import ChatOSCore

extension ProjectAgentMessagePage {
    var historyCursor: String? { hasMore ? nextCursorMessageID : nil }
}

enum AgentChatHistory {
    static func merge(
        _ current: [ProjectAgentMessage],
        with incoming: [ProjectAgentMessage]
    ) -> [ProjectAgentMessage] {
        // The store returns unique rows ordered by an immutable (time, ID) key.
        // Keep old pages untouched when refreshing the tail or prepending history.
        guard let first = incoming.first, let last = incoming.last else { return current }
        guard let oldest = current.first, let newest = current.last else { return incoming }
        if current.suffix(incoming.count).elementsEqual(incoming) { return current }
        if precedes(last, oldest) { return incoming + current }
        if precedes(newest, first) { return current + incoming }

        var low = 0
        var high = current.count
        while low < high {
            let mid = low + (high - low) / 2
            if precedes(current[mid], first) { low = mid + 1 } else { high = mid }
        }
        var result: [ProjectAgentMessage] = []
        result.reserveCapacity(max(current.count, low + incoming.count))
        result.append(contentsOf: current.prefix(low))
        for message in incoming {
            while low < current.count && precedes(current[low], message) {
                result.append(current[low])
                low += 1
            }
            if low < current.count && current[low].id == message.id { low += 1 }
            result.append(message)
        }
        result.append(contentsOf: current[low...])
        return result
    }

    private static func precedes(_ lhs: ProjectAgentMessage, _ rhs: ProjectAgentMessage) -> Bool {
        (lhs.createdAtUnixMs, lhs.id) < (rhs.createdAtUnixMs, rhs.id)
    }
}
