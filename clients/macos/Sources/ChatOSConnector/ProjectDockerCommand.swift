import Darwin
import Foundation

extension ProjectCompose {
    struct CommandResult {
        let status: Int32
        var output = Data()
        var errors = Data()

        static func failure(_ reason: String) -> Self {
            .init(status: 2, errors: Data((reason + "\n").utf8))
        }
    }

    func execute(_ request: Data, socket: Int32, api: ProjectDockerAPI, liveInput: Bool = false) throws -> CommandResult {
        // argv + config are NUL-delimited. The final field is raw stdin, which
        // may contain NULs. Never evaluate strings in a shell outside the task.
        var body = request[...]
        func pop() throws -> Data {
            guard let end = body.firstIndex(of: 0) else { throw Rejected("Incomplete Docker command.") }
            defer { body = body[body.index(after: end)...] }
            return Data(body[..<end])
        }
        func field() throws -> String {
            guard let value = String(data: try pop(), encoding: .utf8) else { throw Rejected("Invalid Docker command.") }
            return value
        }
        let mode = try field()
        let explicit = try field() == "1"
        guard let count = try Int(field()), count >= 0, count <= body.count, count > 0 || mode == "volume-create" else { throw Rejected("Invalid Docker command size.") }
        var argv = [String]()
        let argumentBudget = sysconf(_SC_ARG_MAX)
        let start = body.startIndex
        for _ in 0..<count {
            argv.append(try field())
            guard body.startIndex - start <= argumentBudget else { throw Rejected("Docker arguments exceed the system ARG_MAX.") }
        }
        var json = try pop()
        func runExec(_ args: [String], project: String?) throws -> CommandResult {
            let exec = try execArguments(args, project: project, api: api)
            if exec.first == "run" {
                let notice = "Read-only inspection uses the service image and read-only mounts in an isolated container. "
                    + "Live processes, network and writable layer are unavailable.\n"
                try ProjectDockerSession.frame(2, Data(notice.utf8), to: socket)
            }
            return try runCLI(exec, stdin: body, socket: socket, liveInput: liveInput)
        }
        if mode == "exec" { return try runExec(argv, project: nil) }
        if let operation = RegistryCommand(rawValue: mode) {
            return try registryCommand(operation, argv: argv, api: api, socket: socket)
        }
        if mode == "rm" {
            return try runCLI(removeArguments(argv, api: api), stdin: Data(), socket: socket)
        }
        if mode == "build" {
            let args = try buildArguments(argv, cwd: String(decoding: json, as: UTF8.self), api: api)
            return try runCLI(args, stdin: Data(), socket: socket)
        }
        if mode == "volume-create" {
            return try runCLI(createVolumeArguments(argv, api: api), stdin: Data(), socket: socket)
        }
        if mode == "network-create" {
            return try runCLI(createBridgeArguments(argv, api: api), stdin: Data(), socket: socket)
        }
        if mode.hasSuffix("-rm"), let kind = ProjectDockerAPI.Resource(rawValue: String(mode.dropLast(3))) {
            return try removeResources(kind, refs: argv, api: api, socket: socket)
        }
        if mode == "run" || mode == "create" {
            // Reconstruct the same validated options for both verbs. A
            // subsequent start resolves and checks the created container again.
            let cwd = String(decoding: json, as: UTF8.self)
            let args = try containerRunArguments(argv, api: api, cwd: cwd, createOnly: mode == "create")
            return try runCLI(args, stdin: body, socket: socket, liveInput: liveInput)
        }
        guard mode == "compose" || mode == "compose-existing" else { throw Rejected("Unknown project Docker operation.") }
        var globals: [String] = []
        while let flag = argv.first, flag.hasPrefix("-") {
            // Keep each option bound to its value. Docker checks supported
            // output formats and concurrency for the installed version.
            guard Self.globalOption(flag) else {
                throw Rejected("Unsupported Compose global option.")
            }
            globals.append(argv.removeFirst())
        }
        let args = try command(argv, socket: socket)
        let preview = Self.preview(args)
        // Compose versions differ on accepting globals after the command.
        // Normalize them before the verb and preserve literal service argv.
        let end = args[0] == "exec" ? 0 : (args.firstIndex(of: "--") ?? args.endIndex)
        var hostCommand = [String]()
        for (i, arg) in args.enumerated() {
            if i < end && (arg == "--dry-run" || Self.globalOption(arg)) { globals.append(arg) }
            else { hostCommand.append(arg) }
        }
        if mode == "compose-existing" {
            guard explicit, Self.existingOperations.contains(args[0]), let name = String(data: json, encoding: .utf8) else {
                throw Rejected("Specify the existing Compose project with -p.")
            }
            let (project, members) = try stack(named: name, rows: api.inventory(), api: api)
            if ["down","rm"].contains(args[0]) {
                return try runDown(downPlan(nil, project: project, api: api, args: args), api: api, socket: socket)
            }
            json = try existingModel(project: project, members: members)
        }
        let (project, config, directory) = try resolve(json, args: args, api: api)
        if ["down","rm"].contains(args[0]) {
            let plan = try downPlan(json, project: project, api: api, args: args)
            return try runDown(plan, api: api, socket: socket)
        }
        if args[0] == "exec" {
            // Compose cannot attach to a simulated exec. Resolve and validate
            // the exact target but do not start a command or echo its secrets.
            if args.dropFirst().first == "--dry-run" {
                _ = try execArguments(Array(args.dropFirst(2)), project: project, api: api)
                return .init(status: 0, output: Data("Dry run: verified the exec target. No command was started.\n".utf8))
            }
            return try runExec(Array(args.dropFirst()), project: project)
        }
        let base = ["compose"] + globals + ["--project-directory",directory,"--env-file","/dev/null","-p",project,"-f"]
        if args[0] == "run" {
            // Native Compose cannot attach to a simulated container. Preview
            // its creation in detached mode without changing an actual run.
            if preview && hostCommand.prefix(while: { $0 != "--" }).allSatisfy({ $0 != "-d" && $0 != "--detach" }) {
                hostCommand.insert("--detach", at: 1)
                try ProjectDockerSession.frame(2, Data("Dry run: previewing creation without attaching stdin.\n".utf8), to: socket)
            }
            // Compose reads -f - from stdin. A private file keeps the service's
            // stdin separate, outside both the build context and the shell.
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chatos-run-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = dir.appendingPathComponent("compose.json")
            try config.write(to: file, options: .withoutOverwriting)
            return try runCLI(base + [file.path] + hostCommand, stdin: body, socket: socket, liveInput: liveInput)
        }
        // Orphan detection uses the full model, not the subset projected for
        // up --no-deps. Never forward --remove-orphans to the host CLI.
        let orphans = args.contains("--remove-orphans")
            ? try downPlan(json, project: project, api: api, args: args) : nil
        let trackImages = ["up","create","pull"].contains(args[0]) && !preview
        let previous = trackImages ? Set(try api.images().compactMap { $0["Id"] as? String }) : []
        let hostArgs = base + ["-"] + hostCommand.filter { $0 != "--remove-orphans" }
        // All up modes, including --detach and --wait, need the old ports
        // released before start. Check the deployment before removing any IDs.
        if let orphans, !orphans.containers.isEmpty {
            if !orphans.dryRun {
                let check = try runCLI(hostArgs + ["--dry-run"], stdin: config, socket: socket, capture: true)
                guard check.status == 0 else { return check }
            }
            let removed = try runDown(orphans, api: api, socket: socket)
            guard removed.status == 0 else { return removed }
            try ProjectDockerSession.frame(1, removed.output, to: socket)
        }
        let result = try runCLI(hostArgs, stdin: config, socket: socket)
        if trackImages, result.status == 0 {
            try api.rememberPulledImages(in: config, previous: previous)
        }
        return result
    }

    func runCLI(_ args: [String], stdin: Data, socket: Int32, liveInput: Bool = false, capture: Bool = false,
                registryHome: URL? = nil) throws -> CommandResult {
        let process = Process()
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = args
        process.currentDirectoryURL = registryHome ?? URL(fileURLWithPath: root)
        process.environment = ["PATH": (cli as NSString).deletingLastPathComponent + ":/usr/bin:/bin",
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path, "DOCKER_HOST": "unix://" + engine,
            "COMPOSE_DISABLE_ENV_FILE": "1", "BUILDKIT_PROGRESS": "plain"]
        if let registryHome {
            process.environment?["HOME"] = registryHome.path
            process.environment?["DOCKER_CONFIG"] = registryHome.path
        }
        if liveInput {
            process.standardInput = FileHandle(fileDescriptor: socket, closeOnDealloc: false)
        } else {
            process.standardInput = input
        }
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        if !liveInput {
            DispatchQueue.global().async {
                defer { try? input.fileHandleForWriting.close() }
                try? input.fileHandleForWriting.write(contentsOf: stdin)
            }
        }
        var captured = CommandResult(status: 0)
        try Self.pump([output, errors], socket: socket) { index, data in
            if capture {
                if index == 0 { captured.output.append(data) }
                else { captured.errors.append(data) }
            } else {
                try ProjectDockerSession.frame(index + 1, data, to: socket)
            }
        }
        process.waitUntilExit()
        return .init(status: process.terminationStatus, output: captured.output, errors: captured.errors)
    }

    static func pump(_ pipes: [Pipe], socket: Int32, consume: (Int, Data) throws -> Void) throws {
        var descriptors = pipes.map { pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        descriptors.append(pollfd(fd: socket, events: Int16(POLLHUP), revents: 0))
        var chunk = [UInt8](repeating: 0, count: 65536)
        while descriptors.dropLast().contains(where: { $0.fd >= 0 }) {
            let count = poll(&descriptors, nfds_t(pipes.count + 1), 500)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw Rejected("Cannot poll Docker output.") }
            // Darwin signals POLLHUP for a half-close as well. Stdin EOF
            // must not cancel a command that can still send its result.
            if descriptors[pipes.count].fd < 0 || descriptors[pipes.count].revents != 0 {
                if Darwin.send(socket, nil, 0, MSG_DONTWAIT) < 0 && errno != EAGAIN && errno != EINTR {
                    throw Rejected("Docker client disconnected.")
                }
                descriptors[pipes.count].fd = -1
            }
            for i in pipes.indices where descriptors[i].revents != 0 {
                let n = read(descriptors[i].fd, &chunk, chunk.count)
                if n < 0, errno == EINTR { continue }
                guard n >= 0 else { throw Rejected("Cannot read Docker output.") }
                if n == 0 { descriptors[i].fd = -1; continue }
                try consume(i, Data(chunk.prefix(n)))
            }
        }
    }

    /// Stream a reconstructed Engine GET/HEAD response to the sandboxed Docker
    /// CLI. Only the sandbox opens local destination paths and extracts archives.
    func stream(_ endpoint: String, head: Bool, socket: Int32, upload: Data? = nil) throws {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.environment = ["PATH": "/usr/bin:/bin"]
        let options = upload == nil ? [] : ["--upload-file", "-", "-H", "Content-Type: application/x-tar", "-H", "Expect:"]
        process.arguments = ["-q", "-sNg", "--raw", "--http1.1", "--noproxy", "*",
                             "--unix-socket", engine, "-H", "Connection: close",
                             head ? "--head" : "--include"] + options + ["http://localhost" + endpoint]
        let input = Pipe()
        if upload != nil { process.standardInput = input } else { process.standardInput = FileHandle.nullDevice }
        process.standardError = FileHandle.nullDevice
        process.standardOutput = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        if let upload {
            DispatchQueue.global().async {
                defer { try? input.fileHandleForWriting.close() }
                try? input.fileHandleForWriting.write(contentsOf: upload)
            }
        }
        try Self.pump([output], socket: socket) { _, data in
            guard ProjectDockerSession.send(data, to: socket) else { throw Rejected("Client disconnected.") }
        }
        process.waitUntilExit()
    }

    func followEvents(_ endpoint: String, api: ProjectDockerAPI, socket: Int32) throws {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.arguments = ["-q", "-sfNg", "--noproxy", "*", "--unix-socket", engine, "http://localhost" + endpoint]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let header = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: application/json\r\n\r\n"
        guard ProjectDockerSession.send(Data(header.utf8), to: socket) else { return }
        var pending = Data()
        try Self.pump([output], socket: socket) { _, data in
            pending.append(data)
            while let newline = pending.firstIndex(of: 10) {
                let line = pending[..<newline]
                pending.removeSubrange(...newline)
                if !line.isEmpty, let event = try api.visibleEvent(line),
                   !ProjectDockerSession.send(event, to: socket) { throw Rejected("Event client disconnected.") }
            }
        }
        process.waitUntilExit()
    }
}
