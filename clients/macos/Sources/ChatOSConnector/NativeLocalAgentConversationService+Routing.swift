import ChatOSCore
import Foundation

extension NativeLocalAgentConversationService {
    /// A missing version field identifies legacy pages. Explicit null means
    /// the Host found no local conversation for this event.
    static func projectedHistoryUpdate(
        _ events: [LocalAgentEventRecord],
        conversationID: String,
        observedVersion: UInt64?
    ) -> (version: UInt64?, signal: ConversationRealtimeSignal?)? {
        var version = observedVersion
        var local: [LocalAgentEventRecord] = []
        for event in events {
            guard case let .object(payload)? = event.payload,
                  let hint = payload["conversation_version"] else { return nil }
            guard payload["conversation_id"] == .string(conversationID),
                  case let .number(number) = hint,
                  let current = UInt64(exactly: number) else { continue }
            version = max(version ?? 0, current)
            local.append(event)
        }

        let refresh = local.filter { event in
            switch routingValue("history_refresh", in: event) {
            case "always": true
            case "if_changed": version != observedVersion
            default: false
            }
        }
        return (version, localHistorySignal(refresh, conversationID: conversationID))
    }

    static func localHistorySignal(
        _ refresh: [LocalAgentEventRecord],
        conversationID: String
    ) -> ConversationRealtimeSignal? {
        guard let last = refresh.last else { return nil }
        let turns = refresh.compactMap { event -> String? in
            guard let turn = routingValue("turn_id", in: event),
                  !turn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return turn
        }
        return ConversationRealtimeSignal(
            eventID: last.eventID,
            eventSequence: last.cursor,
            sessionID: conversationID,
            turnID: nil,
            kind: .reconcile,
            eventName: last.eventType,
            timestamp: timestamp(unixMilliseconds: last.createdAtUnixMs),
            localHistoryTurnIDs: turns.count == refresh.count ? Set(turns) : []
        )
    }
}
