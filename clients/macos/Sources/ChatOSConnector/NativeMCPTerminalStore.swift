import ChatOSCore
import Darwin
import Foundation

enum NativeTaskProcessWaitResult: String, Sendable {
    case exited, timeout, checkpoint, interrupted
    case inspectionRequested = "inspection_requested"
}

actor NativeMCPTerminalStore {
    private static let maximumLogs = 4_000
    private static let retainedLogTarget = 3_500
    private static let maximumLogBytesPerProcess = 2 * 1_024 * 1_024
    private static let retainedLogBytesTarget = 1_536 * 1_024
    private static let maximumLogEntryBytes = 2 * 1_024 * 1_024
    static let maximumPendingOutputBytes = 512 * 1_024
    private static let defaultMaximumRetainedExitedProcesses = 24
    private static let defaultMaximumRetainedExitedLogBytes = 32 * 1_024 * 1_024
    static let maximumOutputCharacters = 512 * 1_024
    static let maximumWaitMilliseconds = 2 * 60 * 60 * 1_000
    static let minimumForegroundTimeoutMilliseconds = 1_000

    private(set) var processes: [String: ManagedTerminalProcess] = [:]
    var registry: AgentTerminalRegistry
    private var nextProcessSequence = 0
    private var nextExitSequence = 0
    private let maximumRetainedExitedProcesses: Int
    private let maximumRetainedExitedLogBytes: Int
    let taskReviewInterval: Duration

    init(
        registryDirectory: URL? = nil,
        maximumRetainedExitedProcesses: Int = NativeMCPTerminalStore
            .defaultMaximumRetainedExitedProcesses,
        maximumRetainedExitedLogBytes: Int = NativeMCPTerminalStore
            .defaultMaximumRetainedExitedLogBytes,
        taskReviewInterval: Duration = .seconds(MessageTaskRecoveryPolicy.stalledToolInterval)
    ) {
        registry = .init(directory: registryDirectory)
        self.maximumRetainedExitedProcesses = max(1, maximumRetainedExitedProcesses)
        self.maximumRetainedExitedLogBytes = max(1, maximumRetainedExitedLogBytes)
        self.taskReviewInterval = max(taskReviewInterval, .milliseconds(1))
    }

    func execute(
        command: String,
        cwd: URL,
        projectRoot: URL,
        background: Bool,
        timeoutMilliseconds: Int? = nil,
        ownerRunID: String? = nil,
        readOnlyProject: Bool = false,
        restrictToWorkspace: Bool = false,
        projectDocker: Bool = false,
        composeReadRoots: [String] = [],
        purpose: String? = nil,
        agentScope: AgentTerminalScope? = nil,
        serviceName: String? = nil,
        transport: ProjectCommandTransport? = nil
    ) async throws -> NativeJSONValue {
        let scopeKey = agentScope?.key(root: projectRoot)
        if scopeKey != nil, ownerRunID?.isEmpty != false {
            throw NativeMCPTerminalError.invalidArguments("受管命令缺少任务归属。")
        }
        if let serviceName {
            guard background, let scopeKey, ownerRunID != nil, timeoutMilliseconds == nil,
                  AgentTerminalRegistry.validServiceName(serviceName)
            else { throw NativeMCPTerminalError.invalidArguments("常驻服务需使用 background=true 和有效的 service_name，不能指定超时") }
            guard !registry.active(scope: scopeKey).contains(where: { $0.service == serviceName }) else {
                throw NativeMCPTerminalError.invalidArguments("同名服务正在运行，请先用 process_list 核对。")
            }
        }
        if background, scopeKey != nil { try registry.prepareDirectory() }
        let id = UUID().uuidString
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        let error = Pipe()
        var environment = Self.sanitizedEnvironment(ProcessInfo.processInfo.environment)
        let scratchDirectory: URL?
        let useProjectSandbox = restrictToWorkspace || agentScope != nil
        if transport != nil && (!useProjectSandbox || serviceName != nil) {
            throw NativeMCPTerminalError.invalidArguments("项目连接只用于受管任务命令。")
        }
        let endpoint: ProjectCommandSocket?
        let connectionResults = ProjectConnectionResults()
        do { endpoint = try transport?.listen(results: connectionResults) }
        catch { throw NativeMCPTerminalError.invalidArguments("项目连接初始化失败，命令未执行。") }
        let docker = useProjectSandbox && projectDocker ? ProjectDockerSession.local(
            project: projectRoot, writable: !readOnlyProject, peers: composeReadRoots,
            cleanup: .init(runID: ownerRunID ?? id)
        ) : nil
        if readOnlyProject || useProjectSandbox {
            let launch = try NativeTerminalSandbox.launch(
                command: command, root: projectRoot, readOnly: readOnlyProject, restrictToWorkspace: useProjectSandbox,
                docker: docker, computerFiles: agentScope != nil && !restrictToWorkspace,
                registryDirectory: registry.directory, commandSocket: endpoint?.path
            )
            process.executableURL = launch.executableURL
            process.arguments = launch.arguments
            scratchDirectory = launch.scratchDirectory
            for name in ["TMPDIR", "TMP", "TEMP"] {
                environment[name] = launch.scratchDirectory.path
            }
            // zsh uses TMPPREFIX for here documents even when TMPDIR is set.
            environment["TMPPREFIX"] = launch.scratchDirectory.appendingPathComponent("zsh").path
            if useProjectSandbox {
                environment["PATH"] = Self.projectSearchPath(environment["PATH"])
                if environment["DEVELOPER_DIR"] == nil,
                   FileManager.default.isExecutableFile(atPath: "/Applications/Xcode.app/Contents/Developer/usr/bin/git") {
                    environment["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"
                }
                if restrictToWorkspace {
                    environment["HOME"] = launch.home.path
                    // The JVM gets these from macOS independently of HOME/TMPDIR.
                    // Maven needs a persistent repository and Jansi needs writable scratch.
                    let javaOptions = [
                        environment["JAVA_TOOL_OPTIONS"],
                        "-Duser.home=\"\(launch.home.path)\"",
                        "-Djava.io.tmpdir=\"\(launch.scratchDirectory.path)\""
                    ].compactMap { $0 }.joined(separator: " ")
                    environment["JAVA_TOOL_OPTIONS"] = javaOptions
                }
                environment["ZDOTDIR"] = launch.scratchDirectory.path
                docker?.configure(&environment)
                for (index, root) in composeReadRoots.enumerated() {
                    environment["CHATOS_COMPOSE_READ_ROOT_\(index + 1)"] = root
                }
                if let docker {
                    try ProjectCompose.install(directory: launch.scratchDirectory.path, cli: docker.cli,
                                               compose: docker.composePath, buildx: docker.buildxPath, socket: docker.socketPath)
                    environment["PATH"] = launch.scratchDirectory.path + "/bin:" + (environment["PATH"] ?? "")
                }
                if let transport, let endpoint {
                    do { try transport.install(at: launch.scratchDirectory, socket: endpoint.path, environment: &environment) }
                    catch {
                        Self.removeScratchDirectory(launch.scratchDirectory)
                        throw NativeMCPTerminalError.invalidArguments("无法准备项目连接，命令未执行。")
                    }
                }
            }
            if readOnlyProject { environment["GIT_OPTIONAL_LOCKS"] = "0" }
        } else {
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-o", "PIPE_FAIL", "-lc", command]
            scratchDirectory = nil
        }
        process.currentDirectoryURL = cwd
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = error

        let now = Self.timestamp()
        let processSequence = nextProcessSequence
        nextProcessSequence += 1
        let managed = ManagedTerminalProcess(
            id: id,
            sequence: processSequence,
            command: command,
            purpose: purpose,
            cwd: cwd,
            projectRoot: projectRoot.standardizedFileURL.resolvingSymlinksInPath(),
            ownerRunID: ownerRunID,
            restrictedToWorkspace: restrictToWorkspace,
            process: process,
            input: input.fileHandleForWriting,
            output: output,
            error: error,
            status: "running",
            exitCode: nil,
            startedAt: now,
            lastActiveAt: now,
            logs: [],
            nextLogOffset: 0,
            retainedLogBytes: 0,
            logsWereTruncated: false,
            outputBytesWereTruncated: false
        )
        if let endpoint {
            managed.connectionResults = connectionResults
            managed.commandEndpoint = endpoint
        }
        processes[id] = managed
        append(kind: "command", content: command + "\n", to: id)

        NativeProcessPipeReader.install(
            on: output.fileHandleForReading,
            onData: { [weak self] data in
                managed.archive.append(data)
                guard managed.stdoutPending.append(data) else { return }
                Task { await self?.flushPendingOutput(kind: "stdout", id: id) }
            },
            onEOF: { managed.stdoutDrain.complete() }
        )
        NativeProcessPipeReader.install(
            on: error.fileHandleForReading,
            onData: { [weak self] data in
                managed.archive.append(data)
                guard managed.stderrPending.append(data) else { return }
                Task { await self?.flushPendingOutput(kind: "stderr", id: id) }
            },
            onEOF: { managed.stderrDrain.complete() }
        )
        if serviceName != nil {
            // A managed service must not inherit pipes that break on app exit.
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? output.fileHandleForWriting.close()
            try? error.fileHandleForWriting.close()
            try? input.fileHandleForReading.close()
        }
        process.terminationHandler = { [weak self] terminated in
            endpoint?.stop()
            docker?.stop()
            Self.removeScratchDirectory(scratchDirectory)
            Task { await self?.finish(id: id, exitCode: Int(terminated.terminationStatus)) }
        }

        do {
            try process.run()
        } catch {
            endpoint?.stop()
            processes.removeValue(forKey: id)
            docker?.stop()
            Self.removeScratchDirectory(scratchDirectory)
            throw NativeMCPTerminalError.launchFailed(error.localizedDescription)
        }

        if background {
            if let scopeKey, let ownerRunID {
                try trackBackground(managed, scope: scopeKey, run: ownerRunID, service: serviceName)
            }
            return .object([
                "service_name": serviceName.map(NativeJSONValue.string) ?? .null,
                "lifetime": .string(serviceName == nil ? "task" : "service"),
                "project_root": .string("."),
                "terminal_id": .string(id),
                "process_id": .string(id),
                "terminal_reused": .bool(false),
                "path": .string(displayPath(cwd, relativeTo: projectRoot)),
                "common": .string(command),
                "background": .bool(true),
                "busy": .bool(true),
                "output": .string(""),
                "output_chars": .number(0),
                "truncated": .bool(false),
                "finished_by": .string("background"),
            ])
        }

        // Foreground tasks cannot receive terminal input. Give docker and its
        // children EOF unless the shell actually redirected their stdin.
        if docker != nil { try? input.fileHandleForWriting.close() }
        let foregroundTimeoutMilliseconds = timeoutMilliseconds.map {
            max(Self.minimumForegroundTimeoutMilliseconds, $0)
        }
        let elapsed: Bool
        do {
            elapsed = try await waitForExit(
                id: id,
                timeout: foregroundTimeoutMilliseconds.map { .milliseconds($0) } ?? taskReviewInterval
            )
        } catch is CancellationError {
            cancelProcess(id: id, reason: "terminal cancelled with executor run")
            throw CancellationError()
        }
        let timedOut = elapsed && foregroundTimeoutMilliseconds != nil
        if timedOut, let foregroundTimeoutMilliseconds {
            cancelProcess(
                id: id,
                reason: "foreground terminal timed out after \(foregroundTimeoutMilliseconds) ms"
            )
            _ = try? await waitForExit(id: id, timeoutMilliseconds: 1_000)
        }
        // A foreground caller owns this result even if another exit has
        // already displaced it from the bounded history.
        flushPendingOutput(kind: "stdout", id: id)
        flushPendingOutput(kind: "stderr", id: id)
        let completed = managed
        let stdout = combinedOutput(completed, kinds: ["stdout"])
        let stderr = combinedOutput(completed, kinds: ["stderr"])
        let combined = combinedOutput(completed, kinds: ["stdout", "stderr"])
        let continued = elapsed && !timedOut && completed.status != "exited"
        // The foreground response already delivers this output to the caller.
        if continued { completed.inspectedOutputOffset = completed.outputOffset }
        if continued, let scopeKey, let ownerRunID {
            try trackBackground(managed, scope: scopeKey, run: ownerRunID, service: nil)
        }
        let timeoutDescription = timedOut
            ? "前台命令超过指定的超时时间，已终止。长任务可使用 background=true，再用 process_poll 或 process_wait 跟踪。"
            : nil
        var result: [String: NativeJSONValue] = [
            "project_root": .string("."),
            "terminal_id": .string(id),
            "process_id": .string(id),
            "terminal_reused": .bool(false),
            "path": .string(displayPath(cwd, relativeTo: projectRoot)),
            "common": .string(command),
            "background": .bool(continued),
            "busy": .bool(completed.status != "exited"),
            "success": continued ? .null : .bool(!timedOut && completed.exitCode == 0),
            "timed_out": .bool(timedOut),
            "timeout_ms": foregroundTimeoutMilliseconds.map { .number(Double($0)) } ?? .null,
            "stdout": .string(stdout.text),
            "stderr": .string(stderr.text),
            "output": .string(combined.text),
            "output_chars": .number(Double(combined.characters)),
            "truncated": .bool(combined.truncated),
            "finished_by": .string(continued ? "background" : (timedOut ? "timeout" : "exit")),
            "error": timeoutDescription.map(NativeJSONValue.string) ?? .null,
            "exit_code": completed.exitCode.map { .number(Double($0)) } ?? .null,
        ]
        result["connection_results"] = completed.connectionResults?.snapshot
        return .object(result)
    }

    static func projectSearchPath(_ inherited: String?) -> String {
        // Finder launches usually omit Homebrew. Prefer real developer binaries
        // over /usr/bin shims that require the user's Xcode settings.
        let tools = ["/Applications/Xcode.app/Contents/Developer/usr/bin", "/Library/Developer/CommandLineTools/usr/bin"]
        let paths = (inherited ?? "").split(separator: ":").map(String.init)
        let standard = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        return (tools + paths + standard).filter { seen.insert($0).inserted }.joined(separator: ":")
    }

    static func sanitizedEnvironment(_ environment: [String: String]) -> [String: String] {
        let gitLocationKeys: Set<String> = [
            "GIT_DIR",
            "GIT_WORK_TREE",
            "GIT_INDEX_FILE",
            "GIT_COMMON_DIR",
            "GIT_OBJECT_DIRECTORY",
            "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        ]
        return environment.filter {
            !gitLocationKeys.contains($0.key) && !$0.key.hasPrefix("CHATOS_SSH_")
                && !["CHATOS_COMMAND_SOCKET", "CHATOS_REAL_GIT", "CHATOS_PROJECT_ORIGIN", "CHATOS_PUSH_BRANCH"].contains($0.key)
        }
    }

    private static func removeScratchDirectory(_ directory: URL?) {
        guard let directory else { return }
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func call(
        name: String,
        arguments: [String: NativeJSONValue],
        projectRoot: URL,
        ownerRunID: String? = nil,
        allowsTaskInspection: Bool = false,
        restrictToWorkspace: Bool = false,
        agentScope: AgentTerminalScope? = nil,
        legacy: [LegacyTerminalService] = []
    ) async throws -> NativeJSONValue {
        if let agentScope, let ownerRunID,
           let result = try await managedOperation(name: name, arguments: arguments, root: projectRoot,
                                                   scope: agentScope, run: ownerRunID, restricted: restrictToWorkspace) {
            return result
        }
        try validateOwnership(
            name: name,
            arguments: arguments,
            ownerRunID: ownerRunID
        )
        // A shell started before revocation cannot safely receive further input.
        if restrictToWorkspace, let ownerRunID,
           let id = arguments.terminalString("terminal_id")?.trimmingCharacters(in: .whitespacesAndNewlines),
           let process = processes[id], process.ownerRunID == ownerRunID, !process.restrictedToWorkspace {
            if registry.records[id]?.service == nil {
                cancelProcess(id: id, reason: "file access revoked")
            }
            throw NativeMCPTerminalError.processNotFound
        }
        switch name {
        case "get_recent_logs":
            return recentLogs(
                projectRoot: projectRoot,
                perTerminalLimit: clamp(arguments.terminalInteger("per_terminal_limit") ?? 10, 1, 50),
                terminalLimit: clamp(arguments.terminalInteger("terminal_limit") ?? 20, 1, 20),
                ownerRunID: ownerRunID, restrictToWorkspace: restrictToWorkspace
            )
        case "process_list":
            return processList(
                projectRoot: projectRoot,
                includeExited: arguments.terminalBool("include_exited") ?? false,
                offset: max(0, arguments.terminalInteger("offset") ?? 0),
                limit: clamp(arguments.terminalInteger("limit") ?? 20, 1, 100),
                ownerRunID: ownerRunID, restrictToWorkspace: restrictToWorkspace, agentScope: agentScope, legacy: legacy
            )
        case "process_poll":
            return try poll(
                id: requiredID(arguments),
                projectRoot: projectRoot,
                offset: arguments.terminalInteger("offset"),
                limit: clamp(arguments.terminalInteger("limit") ?? 80, 1, 200)
            )
        case "process_log":
            if let offset = arguments.terminalInteger("byte_offset") {
                let process = try requireProcess(id: requiredID(arguments), projectRoot: projectRoot)
                return try process.archive.page(id: process.id, status: process.status, offset: offset,
                                                limit: clamp(arguments.terminalInteger("byte_limit") ?? 16_384, 4, Self.maximumOutputCharacters))
            }
            let offset = arguments.terminalInteger("offset")
            let limit = clamp(arguments.terminalInteger("limit") ?? 200, 1, 200)
            let polled = try poll(
                id: requiredID(arguments),
                projectRoot: projectRoot,
                offset: offset,
                limit: limit
            )
            guard case let .object(values) = polled else { return polled }
            let logs = values.terminalArray("logs")
            return .object([
                "terminal_id": values["terminal_id"] ?? .null,
                "status": values["status"] ?? .string("unknown"),
                "output": .string(logs.compactMap(\.content).joined()),
                "offset": offset.map { .number(Double($0)) } ?? .null,
                "limit": .number(Double(limit)),
                "has_more": values["has_more"] ?? .bool(false),
                "next_offset": values["next_offset"] ?? .null,
                "truncated": values["truncated"] ?? .bool(false),
                "truncation": values["truncation"] ?? .object([
                    "truncated": .bool(false),
                ]),
            ])
        case "process_wait":
            return try await processWait(
                id: requiredID(arguments),
                projectRoot: projectRoot,
                timeoutMilliseconds: timeoutMilliseconds(arguments),
                allowsTaskInspection: allowsTaskInspection
            )
        case "process_write":
            if registry.records[try requiredID(arguments)]?.service != nil {
                throw NativeMCPTerminalError.invalidArguments("常驻服务没有交互输入。")
            }
            let closeInput = arguments.terminalBool("close_stdin") ?? false
            let data = arguments.terminalString("data")
            guard data != nil || closeInput else { throw NativeMCPTerminalError.invalidArguments("缺少参数：data") }
            return try write(
                id: requiredID(arguments),
                projectRoot: projectRoot,
                data: data ?? "",
                submit: arguments.terminalBool("submit") ?? false,
                closeInput: closeInput
            )
        case "process_kill":
            return try await kill(id: requiredID(arguments), projectRoot: projectRoot)
        case "process":
            return try await compatibilityCall(
                arguments: arguments,
                projectRoot: projectRoot,
                ownerRunID: ownerRunID, restrictToWorkspace: restrictToWorkspace
            )
        default:
            throw NativeMCPTerminalError.unsupportedTool(name)
        }
    }

    @discardableResult
    func cancel(ownerRunID: String) -> Int {
        let matchingIDs = temporaryCommands.filter { $0.ownerRunID == ownerRunID }.map(\.id)
        for id in matchingIDs {
            cancelProcess(id: id, reason: "terminal cancelled with executor run")
        }
        return matchingIDs.count + cancelRecoveredCommands(run: ownerRunID)
    }

    @discardableResult
    func cancelAllOwnedProcesses() -> Int {
        let matchingIDs = temporaryCommands.map(\.id)
        for id in matchingIDs {
            cancelProcess(id: id, reason: "terminal cancelled with executor reset")
        }
        return matchingIDs.count
    }

    private func compatibilityCall(
        arguments: [String: NativeJSONValue],
        projectRoot: URL,
        ownerRunID: String?,
        restrictToWorkspace: Bool
    ) async throws -> NativeJSONValue {
        guard let action = arguments.terminalString("action")?.lowercased() else {
            throw NativeMCPTerminalError.invalidArguments("缺少参数：action")
        }
        var result: NativeJSONValue
        switch action {
        case "list":
            result = processList(
                projectRoot: projectRoot,
                includeExited: arguments.terminalBool("include_exited") ?? false,
                limit: clamp(arguments.terminalInteger("limit") ?? 20, 1, 100),
                ownerRunID: ownerRunID, restrictToWorkspace: restrictToWorkspace
            )
        case "poll":
            result = try poll(id: requiredID(arguments), projectRoot: projectRoot, offset: arguments.terminalInteger("offset"), limit: clamp(arguments.terminalInteger("limit") ?? 80, 1, 200))
        case "log":
            result = try await call(name: "process_log", arguments: arguments, projectRoot: projectRoot)
        case "wait":
            result = try await processWait(
                id: requiredID(arguments),
                projectRoot: projectRoot,
                timeoutMilliseconds: timeoutMilliseconds(arguments),
                allowsTaskInspection: false
            )
        case "kill":
            result = try await kill(id: requiredID(arguments), projectRoot: projectRoot)
        case "write", "submit", "close":
            result = try write(id: requiredID(arguments), projectRoot: projectRoot,
                               data: action == "close" ? "" : (arguments.terminalString("data") ?? ""),
                               submit: action == "submit", closeInput: action == "close")
        default:
            throw NativeMCPTerminalError.invalidArguments("不支持的进程操作：\(action)")
        }
        guard case var .object(values) = result else { return result }
        values["action"] = .string(action)
        return .object(values)
    }

    private func write(
        id: String,
        projectRoot: URL,
        data: String,
        submit: Bool,
        closeInput: Bool
    ) throws -> NativeJSONValue {
        let process = try requireProcess(id: id, projectRoot: projectRoot)
        guard process.status != "exited" else { throw NativeMCPTerminalError.processExited }
        let content = data + (submit ? "\n" : "")
        do {
            if !content.isEmpty { try process.input.write(contentsOf: Data(content.utf8)) }
            if closeInput { try process.input.close() }
        } catch {
            throw NativeMCPTerminalError.writeFailed(error.localizedDescription)
        }
        append(kind: "input", content: content, to: id)
        return .object([
            "ok": .bool(true),
            "terminal_id": .string(id),
            "bytes_written": .number(Double(content.utf8.count)),
            "submit": .bool(submit),
            "stdin_closed": .bool(closeInput),
        ])
    }

    private func kill(id: String, projectRoot: URL) async throws -> NativeJSONValue {
        let process = try requireProcess(id: id, projectRoot: projectRoot)
        let running = process.process.isRunning
        if running { cancelProcess(id: id, reason: "terminal stop requested") }
        if process.status != "exited" { _ = try await waitForExit(id: id, timeoutMilliseconds: 3_000) }
        let exited = !process.process.isRunning && process.status == "exited"
        return .object([
            "ok": .bool(exited), "is_error": .bool(!exited), "terminal_id": .string(id),
            "killed": .bool(running && exited && process.process.terminationReason == .uncaughtSignal),
            "status": .string(process.status), "busy": .bool(!exited),
            "exit_code": process.exitCode.map { .number(Double($0)) } ?? .null,
        ])
    }

    func cancelProcess(id: String, reason: String) {
        guard let process = processes[id], process.status != "exited" else { return }
        process.commandEndpoint?.stop()
        if process.process.isRunning {
            let child = process.process
            let pid = child.processIdentifier
            let grouped = pid > 1 && getpgid(pid) == pid
            if grouped { _ = Darwin.kill(-pid, SIGTERM) } else { child.terminate() }
            // A program may handle or ignore TERM. Escalate only while this
            // terminal still owns the process or is draining its children.
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                await self?.forceStop(id: id, pid: pid, grouped: grouped)
            }
        }
        append(kind: "system", content: "[\(reason)]\n", to: id)
    }

    private func forceStop(id: String, pid: pid_t, grouped: Bool) {
        guard pid > 1, let process = processes[id], process.process.processIdentifier == pid,
              process.status != "exited" else { return }
        let group = getpgid(pid)
        if grouped, group == pid || (group == -1 && errno == ESRCH) {
            _ = Darwin.kill(-pid, SIGKILL)
        } else if process.process.isRunning { _ = Darwin.kill(pid, SIGKILL) }
    }

    func waitForExit(id: String, timeoutMilliseconds: Int) async throws -> Bool {
        try await waitForExit(id: id, timeout: .milliseconds(timeoutMilliseconds))
    }

    private func waitForExit(id: String, timeout: Duration) async throws -> Bool {
        let changes = try exitChanges(id: id)
        let timedOut = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in changes { return false }
                return false
            }
            group.addTask {
                do {
                    try await Task.sleep(for: timeout)
                    return true
                } catch {
                    return false
                }
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
        try Task.checkCancellation()
        return timedOut
    }

    private func exitChanges(id: String) throws -> AsyncStream<Void> {
        guard let process = processes[id] else {
            throw NativeMCPTerminalError.processNotFound
        }
        if process.status == "exited" {
            return AsyncStream { continuation in
                continuation.yield(())
                continuation.finish()
            }
        }

        let subscriberID = UUID()
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        process.exitContinuations[subscriberID] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.removeExitSubscriber(subscriberID, processID: id) }
        }
        return pair.stream
    }

    private func removeExitSubscriber(_ subscriberID: UUID, processID: String) {
        processes[processID]?.exitContinuations.removeValue(forKey: subscriberID)
    }

    func finish(id: String, exitCode: Int) async {
        guard let process = processes[id] else { return }
        async let stdoutDrained = process.stdoutDrain.wait(timeoutMilliseconds: 1_000)
        async let stderrDrained = process.stderrDrain.wait(timeoutMilliseconds: 1_000)
        let drainsCompleted = await (stdoutDrained, stderrDrained)
        if !drainsCompleted.0 || !drainsCompleted.1 {
            // A descendant may have inherited the pipe and kept it open after
            // the shell exited. Do not block the terminal actor indefinitely;
            // preserve the bytes already drained and report that output may be
            // incomplete.
            process.logsWereTruncated = true
            process.outputBytesWereTruncated = true
            process.archive.markIncomplete()
            process.output.fileHandleForReading.readabilityHandler = nil
            process.error.fileHandleForReading.readabilityHandler = nil
        }
        flushPendingOutput(kind: "stdout", id: id)
        flushPendingOutput(kind: "stderr", id: id)
        registry.remove(id)
        process.exitSequence = nextExitSequence
        nextExitSequence += 1
        process.status = "exited"
        process.exitCode = exitCode
        process.lastActiveAt = Self.timestamp()
        let exitContinuations = process.exitContinuations.values
        process.exitContinuations.removeAll()
        for continuation in exitContinuations {
            continuation.yield(())
            continuation.finish()
        }
        for waiter in process.taskWaiters.values {
            waiter.yield(.exited)
            waiter.finish()
        }
        try? process.input.close()
        try? process.output.fileHandleForReading.close()
        try? process.error.fileHandleForReading.close()
        pruneExitedProcesses()
    }

    func flushPendingOutput(kind: String, id: String) {
        guard let process = processes[id] else { return }
        let pending = kind == "stderr" ? process.stderrPending : process.stdoutPending
        guard let batch = pending.take() else { return }
        if batch.discarded {
            process.logsWereTruncated = true
            process.outputBytesWereTruncated = true
        }
        if !batch.data.isEmpty {
            append(kind: kind, data: batch.data, to: id)
        }
    }

    private func append(kind: String, data: Data, to id: String) {
        append(kind: kind, content: String(decoding: data, as: UTF8.self), to: id)
    }

    private func append(kind: String, content: String, to id: String) {
        guard let process = processes[id], !content.isEmpty else { return }
        let contentData = Data(content.utf8)
        let retainedData: Data
        if contentData.count > Self.maximumLogEntryBytes {
            retainedData = Data(contentData.suffix(Self.maximumLogEntryBytes))
            process.logsWereTruncated = true
            process.outputBytesWereTruncated = true
        } else {
            retainedData = contentData
        }
        let retainedContent = String(decoding: retainedData, as: UTF8.self)
        let offset = process.nextLogOffset
        process.nextLogOffset += 1
        process.logs.append(.init(
            offset: offset,
            kind: kind,
            content: retainedContent,
            byteCount: retainedData.count,
            createdAt: Self.timestamp()
        ))
        process.retainedLogBytes += retainedData.count

        if process.logs.count > Self.maximumLogs
            || process.retainedLogBytes > Self.maximumLogBytesPerProcess {
            var removeCount = 0
            while process.logs.count - removeCount > 1,
                  (process.logs.count - removeCount > Self.retainedLogTarget
                    || process.retainedLogBytes > Self.retainedLogBytesTarget) {
                process.retainedLogBytes -= process.logs[removeCount].byteCount
                removeCount += 1
            }
            if removeCount > 0 {
                process.logs.removeFirst(removeCount)
                process.logsWereTruncated = true
            }
        }
        process.lastActiveAt = Self.timestamp()
        if kind == "stdout" || kind == "stderr" {
            process.lastOutputAt = .now
            process.lastOutputInstant = .now
            process.outputOffset = process.nextLogOffset
        }
    }

    private func pruneExitedProcesses() {
        // Launch order is for process_list. Keep the most recent exits so
        // short probes cannot evict a long build just as it finishes.
        let exited = processes.values
            .filter { $0.status == "exited" }
            .sorted { $0.exitSequence > $1.exitSequence }
        var retainedCount = 0
        var retainedBytes = 0
        for process in exited {
            let fitsCount = retainedCount < maximumRetainedExitedProcesses
            let fitsBytes = retainedBytes + process.retainedLogBytes
                <= maximumRetainedExitedLogBytes
            if fitsCount, fitsBytes {
                retainedCount += 1
                retainedBytes += process.retainedLogBytes
            } else {
                processes.removeValue(forKey: process.id)
            }
        }
    }

    func requireProcess(id: String, projectRoot: URL) throws -> ManagedTerminalProcess {
        guard let process = processes[id], sameRoot(process.projectRoot, projectRoot) else {
            throw NativeMCPTerminalError.processNotFound
        }
        return process
    }

    private func validateOwnership(
        name: String,
        arguments: [String: NativeJSONValue],
        ownerRunID: String?
    ) throws {
        guard let ownerRunID else { return }
        let processID: String?
        if name == "process",
           arguments.terminalString("action")?.lowercased() == "list" {
            processID = nil
        } else {
            processID = arguments.terminalString("terminal_id")
        }
        guard let processID else {
            guard name == "get_recent_logs" || name == "process_list" || name == "process" else {
                throw NativeMCPTerminalError.processNotFound
            }
            return
        }
        guard processes[processID]?.ownerRunID == ownerRunID else {
            throw NativeMCPTerminalError.processNotFound
        }
    }
}
