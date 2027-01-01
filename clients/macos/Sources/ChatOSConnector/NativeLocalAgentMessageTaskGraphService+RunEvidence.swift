import ChatOSCore
import Foundation

extension NativeLocalAgentMessageTaskGraphService {
    private struct TaskPluginDescriptor: Sendable {
        let id: String
        let key: String
        let componentKey: String?
        let displayName: String
    }

    private struct TaskToolCall: Sendable {
        let callID: String
        let name: String
        let displayName: String
        let route: String
        let pluginID: String?
        let pluginName: String?
        let status: String
        let occurredAtUnixMs: Int64
    }

    private static let taskProcessRecordTool = "task_run_process_record_process"
    private static let taskOutcomeReportTool = "task_run_process_report_outcome"
    private static let eventPageLimit: UInt32 = 500
    private static let maximumProcessEventPages = 10

    static func executionError(_ outcome: LocalAgentJSONValue) -> String? {
        if string("reason_code", in: outcome) == "execution_interrupted" {
            return NSLocalizedString("任务执行意外中断，无法确认当前步骤的结果。请先检查执行记录，再决定是否重试，避免重复操作。", comment: "Interrupted task execution")
        }
        return (string("error", in: outcome) ?? string("reason", in: outcome)).map(taskFailureDetail)
    }

    static func taskFailureDetail(_ detail: String) -> String {
        ModelFailureSummary.detail(detail)
    }

    static func modelOutput(_ outcome: LocalAgentJSONValue) -> String? {
        string("content", in: outcome)
            ?? string("answer", in: outcome)
            ?? string("text", in: outcome)
            ?? string("output", in: outcome)
    }

    static func taskThinkingLevel(in input: LocalAgentJSONValue) -> String? {
        guard let settings = value("runtime_settings", in: input) else { return nil }
        if bool("reasoning_enabled", in: settings) == false { return "none" }
        return string("selected_thinking_level", in: settings)
    }

    enum ProcessLogDestination { case executionHistory, directChat }

    static func processLog(
        from events: [LocalAgentEventRecord], for destination: ProcessLogDestination = .executionHistory
    ) -> String? {
        let formatter = destination == .executionHistory ? ISO8601DateFormatter() : nil
        var entries: [(text: String, isTerminalInspection: Bool)] = []
        for event in events.sorted(by: { $0.cursor < $1.cursor }) {
            guard event.eventType == "tool_batch_completed",
                  case let .object(payload)? = event.payload,
                  case let .array(invocations)? = payload["invocations"] else { continue }
            for invocation in invocations {
                guard case let .object(record) = invocation,
                      case let .string(toolName)? = record["tool_name"],
                      case let .string(status)? = record["status"],
                      status == "succeeded" else { continue }
                let timestamp = formatter?.string(from: date(event.createdAtUnixMs))
                if toolName == "process_wait", let timestamp,
                   case let .string(reason)? = record["terminal_inspection"],
                   ["checkpoint", "inspection_requested"].contains(reason) {
                    let detail = reason == "checkpoint"
                        ? NSLocalizedString("后台进程仍在运行，已把当前状态交回 Agent 检查。", comment: "Automatic terminal inspection")
                        : NSLocalizedString("收到检查请求，已把后台进程状态交回 Agent。", comment: "Requested terminal inspection")
                    let heading = NSLocalizedString("终端状态已交回 Agent", comment: "Terminal inspection timeline heading")
                    entries.append(("[\(timestamp)] \(heading)\n\(detail)", true))
                    continue
                }
                guard toolName == taskProcessRecordTool,
                      case let .object(arguments)? = record["arguments"] else { continue }
                let argumentValue = LocalAgentJSONValue.object(arguments)
                let operation = string("operation", in: argumentValue) ?? "append"
                let heading = string("heading", in: argumentValue)
                let content = string("content", in: argumentValue)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                switch operation {
                case "clear":
                    entries.removeAll { !$0.isTerminalInspection }
                case "replace":
                    entries.removeAll { !$0.isTerminalInspection }
                    if let content = content?.nonEmptyTaskGraphValue { entries.append((content, false)) }
                case "append":
                    guard let content = content?.nonEmptyTaskGraphValue else { continue }
                    let title = heading?.trimmingCharacters(in: .whitespacesAndNewlines)
                        .nonEmptyTaskGraphValue
                    var entry = title.map { "\($0)\n\(content)" } ?? content
                    if let timestamp {
                        entry = "[\(timestamp)]" + (title == nil ? "\n" : " ") + entry
                    }
                    entries.append((entry, false))
                default:
                    continue
                }
            }
        }
        return entries.isEmpty ? nil : entries.map(\.text).joined(separator: "\n\n")
    }

    static func acceptanceProgress(
        from events: [LocalAgentEventRecord]
    ) -> [MessageTaskAcceptanceReport.Check] {
        var latestByIndex: [Int: MessageTaskAcceptanceReport.Check] = [:]
        for event in events.sorted(by: { $0.cursor < $1.cursor }) {
            guard event.eventType == "tool_batch_completed",
                  case let .object(payload)? = event.payload,
                  case let .array(invocations)? = payload["invocations"] else { continue }
            for invocation in invocations {
                guard case let .object(record) = invocation,
                      case let .string(toolName)? = record["tool_name"],
                      [taskProcessRecordTool, taskOutcomeReportTool].contains(toolName),
                      case let .string(invocationStatus)? = record["status"],
                      invocationStatus == "succeeded",
                      case let .object(arguments)? = record["arguments"],
                      case let .array(checks)? = arguments["acceptance_checks"] else { continue }
                for rawCheck in checks {
                    guard case let .object(check) = rawCheck,
                          case let .number(rawIndex)? = check["criterion_index"],
                          let index = Int(exactly: rawIndex),
                          case let .string(rawStatus)? = check["status"],
                          let status = AgentExecutionAcceptanceStatus(rawValue: rawStatus) else {
                        continue
                    }
                    let evidence: String
                    if case let .string(value)? = check["evidence"] {
                        evidence = value
                    } else {
                        evidence = ""
                    }
                    latestByIndex[index] = .init(
                        criterionIndex: index,
                        status: status,
                        evidence: evidence
                    )
                }
            }
        }
        return latestByIndex.values.sorted { $0.criterionIndex < $1.criterionIndex }
    }

    func taskToolUsageJSON(
        ownerUserID: String,
        runID: String,
        taskInput: LocalAgentJSONValue,
        completedEvents: [LocalAgentEventRecord]
    ) async throws -> String? {
        async let requestedEvents = events(
            ownerUserID: ownerUserID,
            runID: runID,
            eventType: "tool_batch_requested"
        )
        async let disclosureRequest = try? toolClient.capabilityDisclosures(
            ownerUserID: ownerUserID,
            runID: runID
        )
        let (requested, disclosures) = try await (
            requestedEvents,
            disclosureRequest
        )

        return Self.legacyToolUsageJSON(
            taskInput: taskInput, requested: requested,
            completedEvents: completedEvents, disclosures: disclosures
        )
    }

    static func legacyToolUsageJSON(
        taskInput: LocalAgentJSONValue,
        requested: [LocalAgentEventRecord],
        completedEvents: [LocalAgentEventRecord],
        disclosures: Set<LocalRunCapabilityDisclosure>?
    ) -> String? {
        let configuredPlugins = Self.configuredPlugins(in: taskInput)
        let pluginsByID = configuredPlugins.reduce(into: [String: TaskPluginDescriptor]()) {
            $0[$1.id] = $1
        }
        let pluginsByKey = configuredPlugins.reduce(into: [String: TaskPluginDescriptor]()) {
            $0[$1.key] = $1
        }
        let completionByCallID = Self.toolCompletionStatuses(from: completedEvents)
        var calls: [TaskToolCall] = []
        for event in requested.sorted(by: { $0.cursor < $1.cursor }) {
            guard case let .object(payload)? = event.payload,
                  case let .array(toolCalls)? = payload["tool_calls"] ?? payload["calls"] else {
                continue
            }
            for rawCall in toolCalls {
                guard case let .object(call) = rawCall,
                      case let .string(callID)? = call["call_id"],
                      case let .string(toolName)? = call["tool_name"] else { continue }
                let arguments: [String: LocalAgentJSONValue]
                if case let .object(value)? = call["arguments"] { arguments = value } else { arguments = [:] }
                var pluginID: String?
                var pluginName: String?
                var displayName = Self.humanizedToolName(toolName)
                if toolName == "capability_invoke",
                   case let .string(pluginOption)? = arguments["plugin_option"],
                   case let .string(toolOption)? = arguments["tool_option"],
                   let disclosure = disclosures?.first(where: {
                       $0.pluginOption == pluginOption && $0.toolOption == toolOption
                   }) {
                    let resolvedID = disclosure.providerID.hasPrefix("plugin:")
                        ? String(disclosure.providerID.dropFirst("plugin:".count))
                        : disclosure.providerID
                    pluginID = resolvedID
                    pluginName = pluginsByID[resolvedID]?.displayName
                        ?? pluginsByKey[resolvedID]?.displayName
                        ?? resolvedID
                    displayName = Self.humanizedToolName(disclosure.toolName ?? toolOption)
                }
                let completion = completionByCallID[callID]
                calls.append(TaskToolCall(
                    callID: callID,
                    name: toolName,
                    displayName: displayName,
                    route: completion?.route ?? "platform",
                    pluginID: pluginID,
                    pluginName: pluginName,
                    status: completion?.status ?? "running",
                    occurredAtUnixMs: event.createdAtUnixMs
                ))
            }
        }

        guard !configuredPlugins.isEmpty || !calls.isEmpty else { return nil }
        var pluginCallCounts: [String: Int] = [:]
        for call in calls {
            if let pluginID = call.pluginID { pluginCallCounts[pluginID, default: 0] += 1 }
        }
        let pluginValues = configuredPlugins.map { plugin in
            LocalAgentJSONValue.object([
                "id": .string(plugin.id),
                "key": .string(plugin.key),
                "component_key": plugin.componentKey.map(LocalAgentJSONValue.string) ?? .null,
                "display_name": .string(plugin.displayName),
                "call_count": .number(Double(pluginCallCounts[plugin.id, default: 0])),
                "status": .string(pluginCallCounts[plugin.id, default: 0] > 0 ? "used" : "available"),
            ])
        }
        let toolValues = Dictionary(grouping: calls, by: {
            "\($0.pluginID ?? "builtin"):\($0.displayName):\($0.status)"
        }).values.compactMap { grouped -> LocalAgentJSONValue? in
            guard let latest = grouped.max(by: { $0.occurredAtUnixMs < $1.occurredAtUnixMs }) else {
                return nil
            }
            return .object([
                "name": .string(latest.name),
                "display_name": .string(latest.displayName),
                "route": .string(latest.route),
                "plugin_id": latest.pluginID.map(LocalAgentJSONValue.string) ?? .null,
                "plugin_name": latest.pluginName.map(LocalAgentJSONValue.string) ?? .null,
                "status": .string(latest.status),
                "call_count": .number(Double(grouped.count)),
                "latest_at_unix_ms": .number(Double(latest.occurredAtUnixMs)),
            ])
        }.sorted { lhs, rhs in
            Self.number("latest_at_unix_ms", in: lhs) > Self.number("latest_at_unix_ms", in: rhs)
        }
        return Self.json(.object([
            "version": .number(1),
            "plugins": .array(pluginValues),
            "tools": .array(toolValues),
        ]))
    }

    func events(
        ownerUserID: String,
        runID: String,
        eventType: String
    ) async throws -> [LocalAgentEventRecord] {
        var result: [LocalAgentEventRecord] = []
        var cursor: Int64 = 0
        for _ in 0..<Self.maximumProcessEventPages {
            let page = try await client.events(
                ownerUserID: ownerUserID,
                runID: runID,
                afterCursor: cursor,
                limit: Self.eventPageLimit,
                eventType: eventType
            )
            result.append(contentsOf: page.events)
            guard page.events.count == Int(Self.eventPageLimit), page.nextCursor > cursor else { break }
            cursor = page.nextCursor
        }
        return result
    }

    private static func configuredPlugins(in taskInput: LocalAgentJSONValue) -> [TaskPluginDescriptor] {
        guard case let .object(root) = taskInput else { return [] }
        let toolOptions: [String: LocalAgentJSONValue]
        if case let .object(value)? = root["tool_options"] { toolOptions = value } else { toolOptions = [:] }
        var releasesByKey: [String: (id: String, component: String?)] = [:]
        if case let .array(snapshots)? = toolOptions["release_snapshots"] ?? root["release_snapshots"] {
            for snapshot in snapshots {
                guard case let .object(value) = snapshot,
                      case let .string(key)? = value["plugin_key"] else { continue }
                let id = Self.stringValue(value["plugin_id"]) ?? key
                releasesByKey[key] = (id, Self.stringValue(value["component_key"]))
            }
        }
        guard case let .array(hints)? = toolOptions["plugin_hints"] else { return [] }
        var seen = Set<String>()
        return hints.compactMap { hint in
            guard case let .object(value) = hint,
                  let key = Self.stringValue(value["plugin_key"]),
                  seen.insert(key).inserted else { return nil }
            let release = releasesByKey[key]
            let component = Self.stringValue(value["component_key"]) ?? release?.component
            return TaskPluginDescriptor(
                id: release?.id ?? key,
                key: key,
                componentKey: component,
                displayName: Self.humanizedPluginName(key)
            )
        }
    }

    private static func toolCompletionStatuses(
        from events: [LocalAgentEventRecord]
    ) -> [String: (status: String, route: String)] {
        var result: [String: (status: String, route: String)] = [:]
        for event in events.sorted(by: { $0.cursor < $1.cursor }) {
            guard case let .object(payload)? = event.payload,
                  case let .array(invocations)? = payload["invocations"] else { continue }
            for invocation in invocations {
                guard case let .object(value) = invocation,
                      let callID = stringValue(value["call_id"]) else { continue }
                result[callID] = (
                    stringValue(value["status"]) ?? "completed",
                    stringValue(value["execution_route"]) ?? "platform"
                )
            }
        }
        return result
    }

    private static func humanizedToolName(_ value: String) -> String {
        value.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    private static func humanizedPluginName(_ value: String) -> String {
        value.replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .split(separator: " ")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    private static func stringValue(_ value: LocalAgentJSONValue?) -> String? {
        guard case let .string(result)? = value else { return nil }
        return result
    }

    private static func number(_ key: String, in value: LocalAgentJSONValue) -> Double {
        guard case let .object(object) = value,
              case let .number(result)? = object[key] else { return 0 }
        return result
    }

    static func needsReviewError(from events: [LocalAgentEventRecord]) -> String? {
        let newest = events.sorted(by: { $0.cursor > $1.cursor })
        for event in newest {
            guard let payload = event.payload else { continue }
            if event.eventType == "run_needs_review" {
                if case let .object(object) = payload,
                   let detail = object["detail"],
                   let error = string("error", in: detail)?
                    .trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyTaskGraphValue {
                    return error
                }
                if let error = string("error", in: payload)?
                    .trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyTaskGraphValue {
                    return error
                }
            } else if event.eventType == "tool_invocation_completed",
                      string("status", in: payload) == "needs_review",
                      let error = string("error", in: payload)?
                        .trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyTaskGraphValue {
                return error
            }
        }
        return newest.lazy.filter { $0.eventType == "run_needs_review" }
            .compactMap { $0.payload.flatMap { string("reason", in: $0) }?
                .trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyTaskGraphValue }.first
    }

    func needsReviewError(ownerUserID: String, runID: String) async throws -> String? {
        async let runEvents = client.events(
            ownerUserID: ownerUserID,
            runID: runID,
            limit: 20,
            eventType: "run_needs_review",
            newestFirst: true
        )
        async let toolEvents = client.events(
            ownerUserID: ownerUserID,
            runID: runID,
            limit: 20,
            eventType: "tool_invocation_completed",
            newestFirst: true
        )
        let pages = try await (runEvents, toolEvents)
        return Self.needsReviewError(from: pages.0.events + pages.1.events)
    }

    func mapEvent(_ event: LocalAgentEventRecord) -> MessageTaskRunEvent {
        MessageTaskRunEvent(
            id: event.eventID,
            eventType: event.eventType,
            message: Self.needsReviewError(from: [event]) ?? event.payload.flatMap {
                Self.string("message", in: $0) ?? Self.string("reason", in: $0)
            },
            createdAt: Self.date(event.createdAtUnixMs)
        )
    }
}
