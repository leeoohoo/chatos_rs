import Foundation

extension NativeMCPTerminalStore {
    func recentLogs(
        projectRoot: URL,
        perTerminalLimit: Int,
        terminalLimit: Int,
        ownerRunID: String?,
        restrictToWorkspace: Bool
    ) -> NativeJSONValue {
        let matching = matchingProcesses(
            projectRoot: projectRoot,
            includeExited: true,
            ownerRunID: ownerRunID, restrictToWorkspace: restrictToWorkspace
        )
        let terminals = matching.prefix(terminalLimit).map { process in
            let logs = Array(process.logs.suffix(perTerminalLimit))
            let truncated = process.logsWereTruncated
            return NativeJSONValue.object([
                "terminal_id": .string(process.id),
                "terminal_name": .string(terminalName(process)),
                "status": .string(process.status),
                "cwd": .string(displayPath(process.cwd, relativeTo: process.projectRoot)),
                "project_id": .null,
                "last_active_at": .string(process.lastActiveAt),
                "log_count": .number(Double(process.logs.count)),
                "returned_log_count": .number(Double(logs.count)),
                "truncated": .bool(truncated),
                "truncation": .object([
                    "truncated": .bool(truncated),
                    "first_available_offset": process.logs.first.map {
                        .number(Double($0.offset))
                    } ?? .null,
                ]),
                "logs": .array(logs.map(\.jsonValue)),
            ])
        }
        return .object([
            "result_scope": .string(resultScope(terminals.count)),
            "is_multiple_terminals": .bool(terminals.count > 1),
            "terminal_count": .number(Double(terminals.count)),
            "total_terminals": .number(Double(matching.count)),
            "per_terminal_limit": .number(Double(perTerminalLimit)),
            "terminal_limit": .number(Double(terminalLimit)),
            "terminals": .array(Array(terminals)),
        ])
    }

    func processList(
        projectRoot: URL,
        includeExited: Bool,
        offset: Int = 0,
        limit: Int,
        ownerRunID: String?,
        restrictToWorkspace: Bool,
        agentScope: AgentTerminalScope? = nil,
        legacy: [LegacyTerminalService] = []
    ) -> NativeJSONValue {
        let matching = matchingProcesses(
            projectRoot: projectRoot,
            includeExited: includeExited,
            ownerRunID: ownerRunID, restrictToWorkspace: restrictToWorkspace
        )
        var entries = matching.dropFirst(offset).prefix(limit).map(snapshot)
        var total = matching.count
        if let agentScope, let ownerRunID {
            let others = registry.active(scope: agentScope.key(root: projectRoot))
                .filter { $0.run != ownerRunID || processes[$0.id] == nil ||
                    (restrictToWorkspace && processes[$0.id]?.restrictedToWorkspace == false) }
            total += others.count
            entries += others.dropFirst(max(0, offset - matching.count)).prefix(limit - entries.count).map(\.summary)
            let visible = legacy.filter { $0.record.scope == agentScope.key(root: projectRoot) && $0.record.matches }
            entries += visible.dropFirst(max(0, offset - total)).prefix(limit - entries.count).map(\.summary)
            total += visible.count
        }
        let next = min(offset, total) + entries.count
        return .object([
            "status": .string("ok"),
            "result_scope": .string(resultScope(entries.count)),
            "is_multiple_terminals": .bool(entries.count > 1),
            "terminal_count": .number(Double(entries.count)),
            "process_count": .number(Double(entries.count)),
            "visible_total": .number(Double(total)),
            "total_terminals": .number(Double(total)),
            "has_more": .bool(next < total),
            "next_offset": next < total ? .number(Double(next)) : .null,
            "include_exited": .bool(includeExited),
            "limit": .number(Double(limit)),
            "terminals": .array(entries),
            "processes": .array(entries),
        ])
    }

    func poll(
        id: String,
        projectRoot: URL,
        offset: Int?,
        limit: Int
    ) throws -> NativeJSONValue {
        let process = try requireProcess(id: id, projectRoot: projectRoot)
        let selected: [TerminalLog]
        let requestedOffset = offset.map { max(0, $0) }
        if let offset {
            selected = Array(process.logs.filter { $0.offset >= max(0, offset) }.prefix(limit))
        } else {
            selected = Array(process.logs.suffix(limit))
        }
        let firstAvailableOffset = process.logs.first?.offset ?? process.nextLogOffset
        let truncated = process.logsWereTruncated
            && (process.outputBytesWereTruncated
                || requestedOffset.map { $0 < firstAvailableOffset } ?? true)
        guard case var .object(values) = snapshot(process) else { return .null }
        values["mode"] = .string(offset == nil ? "recent" : "offset")
        values["requested_offset"] = offset.map { .number(Double($0)) } ?? .null
        values["next_offset"] = selected.last.map { .number(Double($0.offset + 1)) } ?? .null
        values["limit"] = .number(Double(limit))
        values["fetched_log_count"] = .number(Double(selected.count))
        values["returned_log_count"] = .number(Double(selected.count))
        values["has_more"] = .bool(offset != nil && process.logs.contains { $0.offset >= (selected.last?.offset ?? -1) + 1 })
        values["truncated"] = .bool(truncated)
        values["truncation"] = .object([
            "truncated": .bool(truncated),
            "first_available_offset": .number(Double(firstAvailableOffset)),
        ])
        values["logs"] = .array(selected.map(\.jsonValue))
        return .object(values)
    }

    private func matchingProcesses(
        projectRoot: URL,
        includeExited: Bool,
        ownerRunID: String?,
        restrictToWorkspace: Bool
    ) -> [ManagedTerminalProcess] {
        processes.values.filter { process in
            sameRoot(process.projectRoot, projectRoot)
                && (!restrictToWorkspace || process.restrictedToWorkspace)
                && (includeExited || process.status != "exited")
                && (ownerRunID == nil || process.ownerRunID == ownerRunID)
        }.sorted { $0.sequence > $1.sequence }
    }
}
