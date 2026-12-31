import ChatOSProcessRuntime
import Darwin
import Foundation

/// Only the Host can supply the receipt and the platform claim interval.
struct LegacyTerminalLaunch: Decodable, Sendable, Equatable {
    let runID: String
    let terminalID: String
    let path: String
    let executable: String
    let argumentsSHA256: String
    let claimedAt: Int64
    let completedAt: Int64

    enum CodingKeys: String, CodingKey {
        case path, executable
        case runID = "run_id", terminalID = "terminal_id"
        case argumentsSHA256 = "arguments_sha256"
        case claimedAt = "claimed_at_ms", completedAt = "completed_at_ms"
    }
}

struct LegacyTerminalService: Sendable, Equatable {
    let record: AgentTerminalRegistry.Record
    let ports: [UInt16]
    let members: Int32
    let home: String
    let directory: String
    let executable: String
    let argumentsSHA256: String

    static func listeners(_ pid: pid_t) -> (ports: [UInt16], members: Int32)? {
        var ports = [UInt16](repeating: 0, count: 256)
        var members: Int32 = 0
        let count = chatos_terminal_group_ports(pid, &ports, 256, &members)
        guard count > 0 else { return nil }
        return (Set(ports.prefix(Int(count))).sorted(), members)
    }

    // Run on the terminal actor after all asynchronous Host and approval checks.
    var unchanged: Bool {
        guard record.matches, chatos_matches_legacy_terminal(
            record.pid, home, directory, executable, argumentsSHA256
        ) == 1, let live = Self.listeners(record.pid) else { return false }
        return live.ports == ports && live.members == members
    }

    var summary: NativeJSONValue {
        guard case var .object(fields) = record.summary else { return .null }
        fields["origin"] = .string("verified_history")
        fields["listening_ports"] = .array(ports.map { .number(Double($0)) })
        fields["group_size"] = .number(Double(members))
        fields["stop_scope"] = .string("process_group")
        return .object(fields)
    }

    var approval: String {
        "停止历史服务进程组（\(members) 个进程，监听端口 \(ports.map(String.init).joined(separator: ", "))）"
    }
}

struct LegacyTerminalDiscovery: Sendable {
    let fetch: @Sendable (String, String) async throws -> [LegacyTerminalLaunch]
    let authorized: @Sendable (AgentTerminalScope, String) async throws -> Bool

    static func live(client: NativeLocalAgentTaskClient, groupChat: NativeAgentGroupChatService) -> Self {
        .init(fetch: { owner, run in
            try await client.legacyTerminalLaunches(owner: owner, run: run)
        }, authorized: { scope, run in
            let original = try await client.run(ownerUserID: scope.owner, runID: run)
            guard original.ownerUserID == scope.owner,
                  ["cancelled", "succeeded", "failed"].contains(original.status) else { return false }
            // Revalidate the original selection, message, membership and dispatch.
            return try await groupChat.store().taskToolScope(run: original).terminalScope == scope
        })
    }

    func discover(scope: AgentTerminalScope, root: URL, run: String) async throws -> [LegacyTerminalService] {
        guard scope.project != nil else { return [] }
        let launches = try await fetch(scope.owner, run)
        guard !launches.isEmpty else { return [] }
        try Task.checkCancellation()
        let workspace = NativePluginSandboxProfile.canonicalPath(root.path)
        let home = try NativeTerminalSandbox.projectHomeURL(workspace: workspace, readOnly: false).path
        var leaders = [pid_t](repeating: 0, count: 8192)
        let count = chatos_orphan_groups(&leaders, 8192)
        guard count >= 0 else { throw NativeLocalAgentPlatformToolError.projectToolFailed }
        let key = scope.key(root: root)
        var matches: [LegacyTerminalService] = []
        for pid in leaders.prefix(Int(count)) {
            var seconds: UInt64 = 0, micros: UInt64 = 0
            guard chatos_process_start_time(pid, &seconds, &micros) == 0 else { continue }
            let started = Int64(seconds * 1000 + micros / 1000)
            let possible = launches.filter {
                $0.runID != run && $0.claimedAt > 0 && $0.claimedAt <= started && started <= $0.completedAt &&
                    $0.completedAt - $0.claimedAt <= 5000 && UUID(uuidString: $0.terminalID) != nil
            }
            guard !possible.isEmpty else { continue }
            var candidates: [LegacyTerminalService] = []
            for launch in possible {
                guard let directory = try? NativeLocalAgentExecutionDirectoryResolver.resolve(launch.path, projectRoot: root),
                      !launch.executable.utf8.contains(0), !launch.path.utf8.contains(0) else { continue }
                let executable = launch.executable.contains("/")
                    ? NativePluginSandboxProfile.canonicalPath(URL(fileURLWithPath: launch.executable, relativeTo: directory).path)
                    : launch.executable
                let cwd = NativePluginSandboxProfile.canonicalPath(directory.path)
                guard chatos_matches_legacy_terminal(pid, home, cwd, executable, launch.argumentsSHA256) == 1,
                      let listeners = LegacyTerminalService.listeners(pid) else { continue }
                let record = AgentTerminalRegistry.Record(
                    id: launch.terminalID, scope: key, run: launch.runID, service: "legacy-\(listeners.ports[0])",
                    pid: pid, seconds: seconds, micros: micros
                )
                candidates.append(.init(record: record, ports: listeners.ports, members: listeners.members,
                                        home: home, directory: cwd, executable: executable,
                                        argumentsSHA256: launch.argumentsSHA256))
            }
            if candidates.count == 1 { matches.append(candidates[0]) }
        }
        // Neither a receipt matching multiple leaders nor two matching receipts
        // for one leader establishes ownership.
        var verified: [LegacyTerminalService] = []
        for service in matches where matches.filter({ $0.record.id == service.record.id }).count == 1 {
            try Task.checkCancellation()
            do {
                if try await authorized(scope, service.record.run), service.record.matches { verified.append(service) }
            } catch is CancellationError { throw CancellationError() }
            catch { continue }
        }
        return verified.sorted { $0.record.id < $1.record.id }
    }
}
