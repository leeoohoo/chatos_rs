import Darwin
import Foundation

extension ProjectCompose {
    struct CommandResult {
        let status: Int32
        var output = Data()
        var errors = Data()

        var data: Data { Data("\(status) \(errors.count)\n".utf8) + errors + output }

        static func failure(_ reason: String) -> Self {
            .init(status: 2, errors: Data((reason + "\n").utf8))
        }
    }

    func execute(_ request: Data, socket: Int32, api: ProjectDockerAPI) throws -> CommandResult {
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
        guard let count = try Int(field()), (1...128).contains(count) else { throw Rejected("Invalid Docker command size.") }
        let argv = try (0..<count).map { _ in try field() }
        let json = try pop()
        if mode == "exec" {
            return try runCLI(execArguments(argv, project: nil, api: api), stdin: Data(body), socket: socket)
        }
        if mode == "rm" {
            return try runCLI(removeArguments(argv, api: api), stdin: Data(), socket: socket)
        }
        if mode == "network-create" {
            return try runCLI(createBridgeArguments(argv, api: api), stdin: Data(), socket: socket)
        }
        if mode.hasSuffix("-rm"), let kind = ProjectDockerAPI.Resource(rawValue: String(mode.dropLast(3))) {
            return try removeResources(kind, refs: argv, api: api, socket: socket)
        }
        if mode == "run" {
            return try runCLI(containerRunArguments(argv, api: api), stdin: Data(body), socket: socket)
        }
        guard mode == "compose" || mode == "compose-existing" else { throw Rejected("Unknown project Docker operation.") }
        let args = try command(argv, socket: socket)
        if mode == "compose-existing" {
            guard explicit, ["down","rm"].contains(args[0]), let project = String(data: json, encoding: .utf8) else {
                throw Rejected("Specify the existing Compose project with -p.")
            }
            let plan = try downPlan(nil, project: project, api: api, args: args)
            return try runDown(plan, api: api, socket: socket)
        }
        let (project, config, directory) = try resolve(json, args: args, api: api, explicitName: explicit)
        if ["down","rm"].contains(args[0]) {
            let plan = try downPlan(json, project: project, api: api, args: args)
            return try runDown(plan, api: api, socket: socket)
        }
        if args[0] == "exec" {
            let exec = try execArguments(Array(args.dropFirst()), project: project, api: api)
            return try runCLI(exec, stdin: Data(body), socket: socket)
        }
        let base = ["compose","--project-directory",directory,"--env-file","/dev/null","-p",project,"-f"]
        if args[0] == "run" {
            // Compose reads -f - from stdin. A private file keeps the service's
            // stdin separate, outside both the build context and the shell.
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chatos-run-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = dir.appendingPathComponent("compose.json")
            try config.write(to: file, options: .withoutOverwriting)
            return try runCLI(base + [file.path] + args, stdin: Data(body), socket: socket)
        }
        // Orphan detection uses the full model, not the subset projected for
        // up --no-deps. Never forward --remove-orphans to the host CLI.
        let orphans = args.contains("--remove-orphans")
            ? try downPlan(json, project: project, api: api, args: args) : nil
        let trackImages = ["up","create","pull"].contains(args[0]) && !args.contains("--dry-run")
        let previous = trackImages ? Set(try api.images().compactMap { $0["Id"] as? String }) : []
        let hostArgs = base + ["-"] + args.filter { $0 != "--remove-orphans" }
        var result = try runCLI(hostArgs, stdin: config, socket: socket)
        if trackImages, result.status == 0 {
            try api.rememberPulledImages(in: config, previous: previous)
        }
        if let orphans, result.status == 0, !orphans.containers.isEmpty {
            let removed = try runDown(orphans, api: api, socket: socket)
            result = CommandResult(status: removed.status, output: result.output + removed.output,
                                   errors: result.errors + removed.errors)
        }
        return result
    }

    func runCLI(_ args: [String], stdin: Data, socket: Int32) throws -> CommandResult {
        let process = Process()
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: root)
        process.environment = ["PATH": (cli as NSString).deletingLastPathComponent + ":/usr/bin:/bin",
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path, "DOCKER_HOST": "unix://" + engine,
            "COMPOSE_DISABLE_ENV_FILE": "1", "BUILDKIT_PROGRESS": "plain"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        DispatchQueue.global().async {
            defer { try? input.fileHandleForWriting.close() }
            try? input.fileHandleForWriting.write(contentsOf: stdin)
        }
        var streams = [Data(), Data()]
        var descriptors = [output,errors].map { pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        descriptors.append(pollfd(fd: socket, events: Int16(POLLHUP), revents: 0))
        var chunk = [UInt8](repeating: 0, count: 65536)
        while descriptors[0].fd >= 0 || descriptors[1].fd >= 0 {
            let count = poll(&descriptors, 3, 500)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, descriptors[2].revents == 0 else { throw Rejected("Docker client disconnected.") }
            for i in 0...1 where descriptors[i].revents != 0 {
                let n = read(descriptors[i].fd, &chunk, chunk.count)
                if n < 0, errno == EINTR { continue }
                guard n >= 0 else { throw Rejected("Cannot read Docker output.") }
                if n == 0 { descriptors[i].fd = -1; continue }
                streams[i].append(contentsOf: chunk.prefix(n))
                if streams[i].count > 2_097_152 { streams[i].removeFirst(streams[i].count - 1_048_576) }
            }
        }
        process.waitUntilExit()
        return .init(status: process.terminationStatus, output: streams[0], errors: streams[1])
    }
}
