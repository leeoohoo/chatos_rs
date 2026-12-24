import Darwin
import Foundation

extension ProjectCompose {
    /// The wrapper is untrusted. Parse argv again here, disallow global options,
    /// remote contexts, arbitrary command execution and destructive subcommands.
    func command(_ argv: [String]) throws -> [String] {
        let options: [String: Set<String>] = [
            "build": ["--no-cache","--pull","--quiet","-q"],
            "up": ["-d","--detach","--wait","--build","--no-build","--no-recreate","--no-deps","--no-start"],
            "ps": ["--all","-a","-q","--quiet","--services","--format=json"],
            "logs": ["--no-color","--timestamps","-t"],
            "stop": [], "start": [], "restart": ["--no-deps"]
        ]
        guard let operation = argv.first, let flags = options[operation],
              writable || operation == "ps" || operation == "logs" else {
            throw Rejected("Project Compose requires project write access to build or change services.")
        }
        var result = [operation]
        var pending = Array(argv.dropFirst())
        while let argument = pending.first {
            pending.removeFirst()
            if operation == "logs" && argument == "--tail", let count = pending.first, UInt16(count) != nil {
                result += ["--tail", count]
                pending.removeFirst()
            } else if operation == "ps" && (argument == "--format" || argument.hasPrefix("--format=")) {
                let format = argument == "--format" ? (pending.isEmpty ? "" : pending.removeFirst()) : String(argument.dropFirst(9))
                guard (1...1000).contains(format.count) else { throw Rejected("Missing or oversized ps format.") }
                result.append("--format=" + format)
            } else if operation == "up" && (argument == "--pull" || argument.hasPrefix("--pull=")) {
                let policy = argument == "--pull" ? (pending.isEmpty ? "" : pending.removeFirst()) : String(argument.dropFirst(7))
                guard ["always","missing","never"].contains(policy) else { throw Rejected("Invalid image pull policy.") }
                result.append("--pull=" + policy)
            } else if operation == "logs", argument.hasPrefix("--tail="), UInt16(argument.dropFirst(7)) != nil {
                result.append(argument)
            } else if flags.contains(argument) || argument.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) != nil {
                result.append(argument)
            } else { throw Rejected("Unsupported option for docker compose \(operation): \(argument.prefix(while: { $0 != "=" }).prefix(64))") }
        }
        if operation == "up", !result.contains("--no-start"), !result.contains("-d"), !result.contains("--detach") { result.append("-d") }
        return result
    }

    func execute(_ request: Data, socket: Int32, api: ProjectDockerAPI) throws -> (Int32, Data) {
        let fields = request.split(separator: 0, omittingEmptySubsequences: false)
        guard fields.count > 1, fields.count < 128, let json = fields.last else { throw Rejected("Invalid Compose request.") }
        let args = try command(fields.dropLast().map { String(decoding: $0, as: UTF8.self) })
        let (project, config) = try resolve(Data(json), operation: args[0], api: api)
        let process = Process()
        let input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = ["compose", "--project-directory", root, "--env-file", "/dev/null",
                             "-p", project, "-f", "-"] + args
        process.currentDirectoryURL = URL(fileURLWithPath: root)
        process.environment = ["PATH": (cli as NSString).deletingLastPathComponent + ":/usr/bin:/bin",
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path, "DOCKER_HOST": "unix://" + engine,
            "COMPOSE_DISABLE_ENV_FILE": "1", "BUILDKIT_PROGRESS": "plain"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        DispatchQueue.global().async {
            defer { try? input.fileHandleForWriting.close() }
            try? input.fileHandleForWriting.write(contentsOf: config)
        }
        var log = Data()
        let fd = output.fileHandleForReading.fileDescriptor
        var descriptors = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
                           pollfd(fd: socket, events: Int16(POLLHUP), revents: 0)]
        while true {
            let count = poll(&descriptors, 2, 500)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, descriptors[1].revents == 0 else { throw Rejected("Compose client disconnected.") }
            if descriptors[0].revents == 0 { continue }
            guard let chunk = try output.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty else { break }
            log.append(chunk)
            if log.count > 2_097_152 { log.removeFirst(log.count - 1_048_576) }
        }
        process.waitUntilExit()
        return (process.terminationStatus, log)
    }

    static func install(directory: String, cli: String, compose: String, socket: String) throws {
        let bin = URL(fileURLWithPath: directory).appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let file = bin.appendingPathComponent("docker")
        let script = #"""
        #!/bin/zsh -f
        set -eu
        if [[ "$#" == 0 || "$1" != compose ]]; then exec '\#(cli)' "$@"; fi
        shift
        compose='\#(compose)'
        typeset -a opts
        opts=()
        while (( $# )); do
          case "$1" in
            -p|--project-name|-f|--file|--env-file|--project-directory|--profile) opts+=("$1" "$2"); shift 2;;
            --file=*|--project-name=*|--env-file=*|--project-directory=*|--profile=*) opts+=("$1"); shift;;
            *) break;;
          esac
        done
        case "$1" in
          version|config) exec "$compose" "${opts[@]}" "$@";;
          build|up|ps|logs|start|stop|restart) ;;
          *) echo "Project Compose: version config build up ps logs start stop restart" >&2; exit 2;;
        esac
        config=$("$compose" "${opts[@]}" config --format json) || exit $?
        response=$({ printf '%s\0' "$@"; printf '%s' "$config"; } |
          /usr/bin/curl -qsS --noproxy '*' --unix-socket '\#(socket)' --data-binary @- -H 'Expect:' http://localhost/chatos/compose) || exit $?
        status_code=${response%%$'\n'*}
        [[ "$status_code" == <0-255> ]] || { echo 'Project Compose unavailable' >&2; exit 2; }
        [[ "$response" == *$'\n'* ]] && print -r -- "${response#*$'\n'}"
        exit "$status_code"
        """#
        try Data(script.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }
}
