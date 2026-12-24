import Foundation

extension ProjectCompose {
    /// The wrapper is untrusted. Parse argv again here, disallow global options,
    /// remote contexts, arbitrary command execution and destructive subcommands.
    func command(_ argv: [String]) throws -> [String] {
        if argv.first == "run" { return try runArguments(Array(argv.dropFirst())) }
        if argv.first == "exec", writable { return argv }
        if argv.first == "port" { return try portArguments(argv.dropFirst()) }
        let options: [String: Set<String>] = [
            "build": ["--no-cache","--pull","--quiet","-q"],
            "up": ["-d","--detach","--wait","--build","--no-build","--no-recreate","--no-deps","--no-start","--force-recreate"],
            "create": ["--build","--no-build","--no-recreate","--force-recreate"],
            "ps": ["--all","-a","-q","--quiet","--services","--format=json"],
            "logs": ["--no-color","--timestamps","-t"],
            "stop": [], "start": [], "restart": ["--no-deps"]
        ]
        guard let operation = argv.first, writable || operation == "ps" || operation == "logs" else {
            throw Rejected("Project Compose requires project write access to build or change services.")
        }
        guard let flags = options[operation] else { throw Rejected("Unsupported project Compose operation.") }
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
            } else if ["up","create"].contains(operation) && (argument == "--pull" || argument.hasPrefix("--pull=")) {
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

    private func portArguments(_ arguments: ArraySlice<String>) throws -> [String] {
        var pending = arguments
        var args = ["port"]
        var positional: [String] = []
        while let arg = pending.popFirst() {
            if !arg.hasPrefix("-") { positional.append(arg); continue }
            let pair = arg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(pair[0])
            let value = pair.count == 2 ? String(pair[1]) : pending.popFirst() ?? ""
            guard (key == "--index" && (UInt16(value) ?? 0) > 0) ||
                  (key == "--protocol" && ["tcp","udp"].contains(value)) else {
                throw Rejected("Use --index NUMBER or --protocol tcp|udp for compose port.")
            }
            args.append(key + "=" + value)
        }
        guard positional.count == 2, positional[0].wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) != nil,
              (UInt16(positional[1]) ?? 0) > 0 else { throw Rejected("Use docker compose port SERVICE PORT.") }
        return args + positional
    }

    static func install(directory: String, cli: String, compose: String?, socket: String, background: Bool) throws {
        let bin = URL(fileURLWithPath: directory).appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let file = bin.appendingPathComponent("docker")
        let script = #"""
        #!/bin/zsh -f
        set -eu
        unset DOCKER_CONTEXT
        export DOCKER_HOST='unix://\#(socket)'
        if [[ "${1:-}" == container && ("${2:-}" == exec || "${2:-}" == rm || "${2:-}" == run) ]]; then shift; fi
        case "${1:-}" in
          compose|exec|run|rm) mode="$1"; shift;;
          network)
            [[ "${2:-}" == rm ]] || exec '\#(cli)' "$@"
            mode=network-rm; shift 2;;
          *) exec '\#(cli)' "$@";;
        esac
        config=""
        explicit=0
        capture=0
        if [[ "$mode" == compose ]]; then
          compose='\#(compose ?? "")'
          [[ -n "$compose" ]] || { echo "Local Docker Compose plugin unavailable" >&2; exit 2; }
          typeset -a opts
          opts=()
          while (( $# )); do
            case "$1" in
              -p|--project-name) explicit=1; opts+=("$1" "$2"); shift 2;;
              --project-name=*) explicit=1; opts+=("$1"); shift;;
              -f|--file|--env-file|--project-directory|--profile) opts+=("$1" "$2"); shift 2;;
              --file=*|--env-file=*|--project-directory=*|--profile=*) opts+=("$1"); shift;;
              *) break;;
            esac
          done
          case "$1" in
            version|config) exec "$compose" "${opts[@]}" "$@";;
            exec|run) capture=1;;
            build|up|create|ps|port|logs|start|stop|restart) ;;
            *) echo "Project Compose: version config build create up ps port logs start stop restart exec run" >&2; exit 2;;
          esac
          config=$("$compose" "${opts[@]}" config --format json) || exit $?
        elif [[ "$mode" == exec || "$mode" == run ]]; then
          capture=1
        fi
        reply=$(/usr/bin/mktemp "$TMPDIR/docker-result.XXXXXXXX")
        trap '/bin/rm -f "$reply"' EXIT
        {
          printf '%s\0' "$mode" "$explicit" "$#" "$@" "$config"
          if (( capture )); then
            # Only background terminals retain an interactive input pipe.
            # Foreground producers can take arbitrarily long to start writing.
            if (( \#(background ? 1 : 0) )); then
              zmodload zsh/zselect
              if zselect -t 25 0; then /bin/cat; fi
            else
              /bin/cat
            fi
          fi
        } | /usr/bin/curl -qsS --noproxy '*' --unix-socket '\#(socket)' --data-binary @- -H 'Expect:' -o "$reply" http://localhost/chatos/project-cli
        header=$(/usr/bin/head -n 1 "$reply")
        rc=${header%% *}
        err=${header#* }
        [[ "$rc" == <0-255> && "$err" == <-> ]] || { echo 'Project Docker unavailable' >&2; exit 2; }
        offset=$((${#header}+2))
        if (( err )); then /usr/bin/tail -c +$offset "$reply" | /usr/bin/head -c "$err" >&2; fi
        /usr/bin/tail -c +$((offset+err)) "$reply"
        exit "$rc"
        """#
        try Data(script.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }
}
