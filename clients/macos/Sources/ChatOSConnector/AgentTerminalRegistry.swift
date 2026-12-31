import ChatOSProcessRuntime
import Darwin
import Foundation

/// Derived from the verified dispatch, never from shell or tool arguments.
struct AgentTerminalScope: Sendable, Equatable {
    let owner: String
    let room: String
    let agent: String
    let project: String?

    func key(root: URL) -> String {
        let path = root.standardizedFileURL.resolvingSymlinksInPath().path
        let parts = [owner, room, agent, project ?? "", path]
        return NativePluginManifestLoader.sha256(parts.map { "\($0.utf8.count):\($0)" }.joined())
    }
}

/// One file per background command. Only the terminal actor reads and mutates
/// the index. Commands, environment variables, stdin and logs are never stored.
struct AgentTerminalRegistry {
    struct Record: Codable, Equatable, Sendable {
        let id: String
        let scope: String
        let run: String
        let service: String?
        let pid: pid_t
        let seconds: UInt64
        let micros: UInt64

        var matches: Bool {
            guard pid > 1, pid != getpid(), getpgid(pid) == pid else { return false }
            var s: UInt64 = 0, us: UInt64 = 0
            return chatos_process_start_time(pid, &s, &us) == 0 && s == seconds && us == micros
        }

        var groupExited: Bool {
            Darwin.kill(-pid, 0) == -1 && errno == ESRCH
        }

        func signal(_ signal: Int32) -> Bool {
            matches && Darwin.kill(-pid, signal) == 0
        }

        var summary: NativeJSONValue {
            .object([
                "terminal_id": .string(id), "process_id": .string(id),
                "service_name": service.map(NativeJSONValue.string) ?? .null,
                "lifetime": .string(service == nil ? "task" : "service"),
                "pid": .number(Double(pid)), "started_at": .string(ISO8601DateFormatter().string(
                    from: Date(timeIntervalSince1970: Double(seconds)))),
                "status": .string("running"), "busy": .bool(true), "has_session": .bool(false),
                "available_actions": .array([.string("process_poll"), .string("process_kill")]),
            ])
        }
    }

    let directory: URL?
    private(set) var records: [String: Record] = [:]

    static func validServiceName(_ name: String) -> Bool {
        (1...64).contains(name.utf8.count) &&
            name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
    }

    private static func trustedDirectory(_ directory: URL) -> Bool {
        var info = stat()
        return lstat(directory.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR &&
            info.st_uid == geteuid() && (info.st_mode & 0o022) == 0
    }

    func prepareDirectory() throws {
        guard let directory else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard Self.trustedDirectory(directory) else {
            throw NativeMCPTerminalError.invalidArguments("后台进程登记目录无效。")
        }
    }

    init(directory: URL?) {
        self.directory = directory
        guard let directory, Self.trustedDirectory(directory), let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return }
        for file in files where file.pathExtension == "json" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  let bytes = try? NativeBoundedFileReader.read(relativePath: file.lastPathComponent,
                                                                 under: directory, maximumBytes: 4096),
                  let record = try? JSONDecoder().decode(Record.self, from: bytes),
                  record.id == id.uuidString, !record.run.isEmpty, record.scope.utf8.count == 64,
                  record.service.map(Self.validServiceName) ?? true else { continue }
            if record.matches { records[record.id] = record }
            else if record.pid > 1, record.groupExited { try? FileManager.default.removeItem(at: file) }
        }
    }

    mutating func remove(_ id: String) {
        guard records.removeValue(forKey: id) != nil, let directory, Self.trustedDirectory(directory) else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(id + ".json"))
    }

    mutating func register(id: String, scope: String, run: String, service: String?,
                           process: Process) throws {
        let pid = process.processIdentifier
        var seconds: UInt64 = 0, micros: UInt64 = 0
        guard process.isRunning, pid > 1, getpgid(pid) == pid,
              chatos_process_start_time(pid, &seconds, &micros) == 0 else {
            if !process.isRunning && service == nil { return }
            throw NativeMCPTerminalError.launchFailed("无法核验后台进程身份")
        }
        let record = Record(id: id, scope: scope, run: run, service: service,
                            pid: pid, seconds: seconds, micros: micros)
        if let directory {
            try prepareDirectory()
            let url = directory.appendingPathComponent(id + ".json")
            try JSONEncoder().encode(record).write(to: url, options: .atomic)
        }
        records[id] = record
    }

    mutating func active(scope: String) -> [Record] {
        var result: [Record] = []
        for record in records.values where record.scope == scope {
            if record.matches { result.append(record) }
            else if record.groupExited { remove(record.id) }
        }
        return result.sorted { ($0.seconds, $0.micros) > ($1.seconds, $1.micros) }
    }
}

extension NativeMCPTerminalStore {
    /// Cross-run access is limited to status and an approved, graceful stop.
    /// Never route these requests to the originating Run's input or output.
    func managedOperation(name: String, arguments: [String: NativeJSONValue], root: URL,
                          scope: AgentTerminalScope, run: String, restricted: Bool) async throws -> NativeJSONValue? {
        guard name == "process_kill" || name == "process_poll" else { return nil }
        let id = try requiredID(arguments)
        guard let record = registry.records[id] else { return nil }
        guard record.scope == scope.key(root: root) else {
            throw NativeMCPTerminalError.processNotFound
        }
        if record.run == run, let current = processes[id], record.service == nil,
           !restricted || current.restrictedToWorkspace { return nil }
        guard record.matches else {
            if record.groupExited { registry.remove(id) }
            throw NativeMCPTerminalError.processNotFound
        }
        if name == "process_poll" { return record.summary }
        return try await stopManagedGroup(record)
    }

    func stopHistoricalService(_ service: LegacyTerminalService) async throws -> NativeJSONValue {
        guard service.unchanged else {
            throw NativeMCPTerminalError.invalidArguments("历史服务发生变化，未停止，请重新核实。")
        }
        return try await stopManagedGroup(service.record)
    }

    private func stopManagedGroup(_ record: AgentTerminalRegistry.Record) async throws -> NativeJSONValue {
        let id = record.id
        guard record.matches else { throw NativeMCPTerminalError.processNotFound }
        try Task.checkCancellation()
        let sent = record.signal(SIGTERM)
        if sent {
            for _ in 0..<60 {
                if record.groupExited { break }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        let exited = record.groupExited
        if exited && registry.records[id] == record { registry.remove(id) }
        return .object([
            "terminal_id": .string(id), "ok": .bool(exited), "is_error": .bool(!exited),
            "killed": .bool(sent && exited), "busy": .bool(!exited),
            "status": .string(exited ? "exited" : "stop_unconfirmed"),
        ])
    }

    func trackBackground(_ command: ManagedTerminalProcess, scope: String, run: String, service: String?) throws {
        do {
            try registry.register(id: command.id, scope: scope, run: run, service: service,
                                  process: command.process)
        } catch {
            cancelProcess(id: command.id, reason: "background ownership could not be recorded")
            throw NativeMCPTerminalError.ownershipUnconfirmed
        }
    }

    func cancelRecoveredCommands(run: String) -> Int {
        var count = 0
        for record in registry.records.values where record.run == run && record.service == nil && processes[record.id] == nil {
            if record.signal(SIGTERM) {
                count += 1
                Task {
                    try? await Task.sleep(for: .milliseconds(500))
                    guard registry.records[record.id] == record else { return }
                    if record.groupExited { registry.remove(record.id) }
                    else { _ = record.signal(SIGKILL) }
                }
            }
        }
        return count
    }

    func recoveredTemporaryRuns() -> Set<String> {
        Set(registry.records.values.compactMap {
            $0.service == nil && processes[$0.id] == nil && $0.matches ? $0.run : nil
        })
    }

    var temporaryCommands: [ManagedTerminalProcess] {
        processes.values.filter {
            $0.ownerRunID != nil && $0.status != "exited" && registry.records[$0.id]?.service == nil
        }
    }

    func prepareToExit() async {
        let commands = temporaryCommands
        cancelAllOwnedProcesses()
        for _ in 0..<40 {
            if commands.allSatisfy({ !$0.process.isRunning }) { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}
