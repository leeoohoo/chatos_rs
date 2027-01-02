import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension AgentRequestReport {
    // Report metadata is optional. A malformed assessment must never keep
    // an otherwise valid delivery running or cause the work to be replayed.
    static let receiptSchema = Data(#"{"type":"object","properties":{"request_report":{"type":"object"}},"additionalProperties":false}"#.utf8)
    static let cycleSchema = Data(#"""
    {"type":"object","properties":{
      "request_report":{"type":"object","description":"Your assessment of the original request across tasks. Separate evidence from assumptions and methods you chose.","properties":{
        "state":{"type":"string","enum":["in_progress","delivered","blocked","needs_input"]},
        "evidence":{"type":"string","maxLength":600},
        "constraint_origin":{"type":"string","enum":["request","project","environment","agent_choice","unknown"]},
        "constraint":{"type":"string","maxLength":400,"description":"What prevents delivery and where it came from."},
        "resolved_constraints":{"type":"array","items":{"type":"string","pattern":"^[0-9a-f]{16}$"},"description":"Refs of earlier observations verified as resolved or no longer applicable. Record the basis in evidence."},
        "alternative":{"type":"string","maxLength":400,"description":"Another way to meet the original need if your chosen method is the obstacle."},
        "next_step":{"type":"string","maxLength":400}
      },"required":["state"],"additionalProperties":false}
    },"additionalProperties":false}
    """#.utf8)

    static func read(_ value: Any?) -> Self? {
        guard let fields = value as? [String: Any], let raw = fields["state"] as? String,
              let state = State(rawValue: raw) else { return nil }
        func note(_ key: String, limit: Int = 400) -> String? {
            guard let text = (fields[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, !VoicePrivacy.sensitive(text) else { return nil }
            return DirectTaskInboxItem.preview(text, limit: limit)
        }
        var report = Self(state: state, evidence: note("evidence", limit: 600),
                     constraintOrigin: (fields["constraint_origin"] as? String).flatMap(Origin.init(rawValue:)),
                     constraint: note("constraint"), alternative: note("alternative"), nextStep: note("next_step"))
        if report.evidence != nil, let refs = fields["resolved_constraints"] as? [String] {
            let valid = Set(refs.filter { $0.wholeMatch(of: /^[0-9a-f]{16}$/) != nil })
            if !valid.isEmpty { report.resolvedConstraints = valid.sorted() }
        }
        report.constraintRef = report.observation?.ref
        return report
    }

    private var observation: Observation? {
        guard let constraint else { return nil }
        let origin = constraintOrigin ?? .unknown
        let key = NativePluginManifestLoader.sha256(origin.rawValue + "\n" + constraint)
        return .init(ref: String(key.prefix(16)), origin: origin, constraint: constraint, evidence: evidence)
    }

    // Fold raw reports in publication order. A later task changing focus does
    // not establish that an earlier problem went away. History is advisory only.
    static func timeline(_ reports: [Self]) -> Self? {
        guard var latest = reports.last else { return nil }
        var open = [String: Observation]()
        var order = [String]()
        for report in reports {
            for key in report.resolvedConstraints ?? [] where report.evidence != nil {
                open[key] = nil
                order.removeAll { $0 == key }
            }
            if let item = report.observation {
                if open[item.ref] == nil { order.append(item.ref) }
                open[item.ref] = item
            }
        }
        latest.constraintRef = latest.observation?.ref
        let prior = order.filter { $0 != latest.constraintRef }.compactMap { open[$0] }
        // Bound model context, not persistence. Keep the first outstanding
        // observation visible even during a long sequence of partial results.
        latest.priorConstraints = prior.isEmpty ? nil : prior.count <= 6 ? prior : [prior[0]] + prior.suffix(5)
        latest.omittedConstraints = prior.count > 6 ? prior.count - 6 : nil
        // An in-progress report often records a failed check only as evidence.
        // Preserve that observation verbatim without interpreting it as a gate.
        var seen = Set((latest.priorConstraints ?? []).compactMap(\.evidence))
        if let evidence = latest.evidence { seen.insert(evidence) }
        let history = reports.dropLast().compactMap(\.evidence).filter { seen.insert($0).inserted }
        latest.priorEvidence = history.isEmpty ? nil : (history.count <= 8
            ? history : Array(history.prefix(3) + history.suffix(5)))
        latest.omittedEvidence = history.count > 8 ? history.count - 8 : nil
        return latest
    }

    func encoded() throws -> String { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) }
}

struct AgentCycleReceipt: Codable {
    let status: String
    let requestReport: AgentRequestReport?

    enum CodingKeys: String, CodingKey {
        case status
        case requestReport = "request_report"
    }
}

extension LocalAgentGroupChatRun {
    public var handledBackgroundTask: Bool {
        let names: Set<String> = [LocalAgentTaskTools.startTaskName, LocalAgentTaskTools.retryTaskName,
                                  LocalAgentTaskTools.cancelTaskName, LocalAgentTaskTools.guideTaskName]
        return checkpoint.messages.contains { message in
            message.toolCalls.contains { names.contains($0.name) && checkpoint.receipts[$0.id]?.isError == false }
        }
    }

    public var requestReport: AgentRequestReport? {
        guard context.lane == .manager, context.selectedProjects != nil,
              checkpoint.status == .completed, checkpoint.toolVisibility?.containsPrivateNotes != true else { return nil }
        for message in checkpoint.messages.reversed() {
            for call in message.toolCalls.reversed() where call.name == LocalAgentChatToolProvider.completeManagerCycleToolName {
                guard let receipt = checkpoint.receipts[call.id], !receipt.isError,
                      let cycle = try? JSONDecoder().decode(AgentCycleReceipt.self, from: Data(receipt.content.utf8)),
                      cycle.status == "completed" else { continue }
                return cycle.requestReport
            }
        }
        return nil
    }
}

extension PostgresAgentGroupChatStore {
    /// A retry can belong to a later user message. Only the matching
    /// publication may attach the assessment to that follow-up.
    func reportMessageID(_ delivery: ProjectAgentDelivery) throws -> String? {
        guard delivery.triggerKind == .directTaskResult else { return delivery.messageID }
        let key = delivery.deduplicationKey.split(separator: ":")
        guard key.count == 3, key[0] == "direct-task-result", let version = Int64(key[2]) else { return nil }
        return try query("""
            SELECT COALESCE(continuation_message_id, request_json::json #>> '{source,triggerMessageID}')
            FROM local_agent_direct_task_dispatches
            WHERE owner_user_id = ? AND graph_id = ? AND finished = 1 AND published_task_version = ?
              AND request_json::json #>> '{source,roomID}' = ?
              AND request_json::json #>> '{source,agentID}' = ?
              AND request_json::json #>> '{source,triggerMessageID}' = ?
            """, [.text(delivery.ownerUserID), .text(String(key[1])), .integer(version), .text(delivery.roomID),
                  .text(delivery.targetAgentID), .text(delivery.messageID)]) { Self.string($0, 0) }.first
    }

    /// Only read summaries, never message bodies or attachments. Check both
    /// project selections when a continuation points to a different message.
    func previousRequestReports(_ context: LocalAgentChatRunContext, messageIDs: Set<String>) throws -> [String: AgentRequestReport] {
        guard context.lane == .manager, context.selectedProjects != nil, context.messageTools.contains(.tasks),
              !messageIDs.isEmpty else { return [:] }
        let rows = try query("""
            SELECT d.request_report_message_id, d.request_report_json, m.project_selection_json, origin.project_selection_json
            FROM project_agent_deliveries d
            JOIN project_agent_messages m ON m.owner_user_id = d.owner_user_id AND m.room_id = d.room_id
              AND m.id = d.request_report_message_id
            JOIN project_agent_messages origin ON origin.owner_user_id = d.owner_user_id AND origin.room_id = d.room_id
              AND origin.id = d.message_id
            WHERE d.owner_user_id = ? AND d.room_id = ? AND d.target_agent_id = ?
              AND d.request_report_message_id IN (SELECT json_array_elements_text(?::json))
              AND d.status = 'completed' AND d.request_report_json IS NOT NULL
            ORDER BY d.request_report_message_id, d.completed_at_unix_ms, d.created_at_unix_ms, d.id
            """, [.text(context.ownerUserID), .text(context.roomID), .text(context.agentID),
                  .text(try encodeStrings(Array(messageIDs)))]) { row -> (String, AgentRequestReport)? in
            let decoder = JSONDecoder()
            for index: Int32 in [2, 3] {
                guard let selection = Self.optionalString(row, index),
                      let projects = try? decoder.decode([ProjectAgentMessageProject].self, from: Data(selection.utf8)),
                      context.hasSameReportingScope(as: projects) else { return nil }
            }
            guard let report = try? decoder.decode(AgentRequestReport.self, from: Data(Self.string(row, 1).utf8)) else { return nil }
            return (Self.string(row, 0), report)
        }
        return Dictionary(grouping: rows.compactMap { $0 }, by: { $0.0 })
            .compactMapValues { AgentRequestReport.timeline($0.map { $0.1 }) }
    }
}
