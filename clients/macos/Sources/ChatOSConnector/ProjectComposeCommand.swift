import Foundation

extension ProjectCompose {
    struct Option {
        let name: String
        let takesValue: Bool
    }

    // Discover operation-local options from the host-installed Compose, never
    // from user shell output. Do not expose global file/context overrides,
    // publishing, host credential forwarding, or host-side file watchers.
    static func localOptions(_ help: String) -> [String: Option] {
        let reserved: Set<String> = [
            "--file","--env-file","--project-directory","--project-name","--context","--host",
            "--config","--builder","--ssh","--push","--watch","--print","--build-arg",
            "--secret","--output","--allow","--privileged","--profile","--progress"
        ]
        var options: [String: Option] = [:]
        for line in help.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0.isWhitespace })
            guard let first = parts.first, first.hasPrefix("-") else { continue }
            let short = first.hasSuffix(",") ? String(first.dropLast()) : nil
            guard let word = parts.dropFirst(short == nil ? 0 : 1).first,
                  word.wholeMatch(of: /^--[a-zA-Z][a-zA-Z0-9-]*$/) != nil,
                  !reserved.contains(String(word)) else { continue }
            let suffix = line[word.endIndex...]
            let value = suffix.hasPrefix(" ") && !suffix.hasPrefix("  ")
            let option = Option(name: String(word), takesValue: value)
            options[option.name] = option
            if let short { options[short] = option }
        }
        return options
    }

    // These operations have additional host-side semantics, including a
    // full preflight for deletion. Other local flags are negotiated below.
    static let builtins: [String: Set<String>] = [
        "build": ["--with-dependencies","--pull"],
        "pull": ["--ignore-buildable","--include-deps","--dry-run"],
        "down": ["--remove-orphans","-v","--volumes","--dry-run"],
        "rm": ["-f","--force","-s","--stop","-v","--volumes","--dry-run"],
        "up": ["-d","--detach","--build","--no-build","--no-deps","--no-start","--remove-orphans"],
        "create": ["--build","--no-build","--remove-orphans"],
        "ps": [], "logs": [], "images": [], "volumes": [], "stats": [],
        "pause": [], "unpause": [], "scale": ["--no-deps"], "kill": [],
        "stop": [], "start": [], "restart": ["--no-deps"]
    ]

    static let existingOperations = Set(builtins.keys).subtracting(["build","pull","create","up","scale"])
        .union(["port","exec"])

    func command(_ argv: [String], socket: Int32? = nil) throws -> [String] {
        if argv.first == "run" { return try runArguments(Array(argv.dropFirst())) }
        if argv.first == "exec" { return argv }
        if argv.first == "port" { return try portArguments(argv.dropFirst()) }
        guard let operation = argv.first, writable || ["ps","logs","images","volumes","stats"].contains(operation) else {
            throw Rejected("Project Compose requires project write access to build or change services.")
        }
        guard let flags = Self.builtins[operation] else { throw Rejected("Unsupported project Compose operation.") }
        var available: [String: Option]?
        var result = [operation]
        var pending = argv.dropFirst()
        while let argument = pending.popFirst() {
            let pair = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(pair[0])
            func value() throws -> String {
                guard let value = pair.count == 2 ? String(pair[1]) : pending.popFirst(), !value.isEmpty else {
                    throw Rejected("Missing value for " + key)
                }
                return value
            }
            if operation == "scale", !argument.hasPrefix("-") {
                guard argument.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9_.-]*=[0-9]+$/) != nil else {
                    throw Rejected("Use docker compose scale SERVICE=COUNT.")
                }
                result.append(argument)
            } else if flags.contains(argument) || argument.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) != nil {
                result.append(argument)
            } else if operation == "rm", argument.wholeMatch(of: /^-[fsv]+$/) != nil {
                result += argument.dropFirst().map { "-" + String($0) }
            } else if operation == "build", key == "--build-arg" {
                result.append("--build-arg=" + (try Self.assignment(value())))
            } else if operation == "pull" && key == "--policy" {
                let policy = try value()
                guard ["missing","always"].contains(policy) else { throw Rejected("Invalid pull policy.") }
                result.append("--policy=" + policy)
            } else if operation == "down" && key == "--rmi" {
                let policy = try value()
                guard ["local","all"].contains(policy) else { throw Rejected("Use --rmi local or all.") }
                result.append("--rmi=" + policy)
            } else if operation == "down" && ["-t","--timeout"].contains(key) {
                guard let seconds = UInt32(try value()) else { throw Rejected("Use a nonnegative timeout.") }
                result.append("--timeout=\(seconds)")
            } else if ["up","create"].contains(operation), key == "--pull" {
                let policy = try value()
                guard ["always","missing","never"].contains(policy) else { throw Rejected("Invalid image pull policy.") }
                result.append("--pull=" + policy)
            } else {
                if available == nil, let socket, !["down","rm"].contains(operation) {
                    let help = try runCLI(["compose",operation,"--help"], stdin: Data(), socket: socket, captureHelp: true)
                    if help.status == 0 { available = Self.localOptions(String(decoding: help.output, as: UTF8.self)) }
                }
                guard let option = available?[key] else {
                    throw Rejected("Unsupported option for docker compose \(operation): \(key.prefix(64))")
                }
                if option.takesValue {
                    // Bind values to their own flag. A string starting with a
                    // dash must never be reinterpreted as another CLI option.
                    result.append(option.name + "=" + (try value()))
                } else if pair.count == 1 || pair[1] == "true" {
                    result.append(option.name)
                } else if pair[1] != "false" {
                    throw Rejected("Invalid boolean option " + key)
                }
            }
        }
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

    static func install(directory: String, cli: String, compose: String?, socket: String) throws {
        let bin = URL(fileURLWithPath: directory).appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let file = bin.appendingPathComponent("docker")
        let operations = (Array(builtins.keys) + ["port"]).sorted()
        let script = #"""
        #!/bin/zsh -f
        set -eu
        unset DOCKER_CONTEXT
        export DOCKER_HOST='unix://\#(socket)'
        if [[ "${1:-}" == container && ("${2:-}" == exec || "${2:-}" == rm || "${2:-}" == run) ]]; then shift; fi
        if [[ "${2:-}" == --help || "${3:-}" == --help && "${1:-}" == (image|volume|network|container) ]]; then
          if [[ "${1:-}" != compose ]]; then exec '\#(cli)' "$@"; fi
        fi
        case "${1:-}" in
          stats) export DOCKER_CUSTOM_HEADERS='X-Chatos-View=project'; exec '\#(cli)' "$@";;
          compose|exec|run|rm) mode="$1"; shift;;
          rmi) mode=image-rm; shift;;
          network|image|volume)
            case "$1:${2:-}" in
              network:create) mode=network-create;;
              network:rm|network:remove|volume:rm|volume:remove|image:rm|image:remove) mode="$1-rm";;
              *) exec '\#(cli)' "$@";;
            esac
            shift 2;;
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
          preview=0
          project=""
          sourceFile=""
          searchDir="$PWD"
          while (( $# )); do
            case "$1" in
              --dry-run|--dry-run=true) preview=1; shift;;
              --dry-run=false) shift;;
              -p|--project-name) explicit=1; project="$2"; opts+=("$1" "$2"); shift 2;;
              --project-name=*) explicit=1; project="${1#*=}"; opts+=("$1"); shift;;
              -f|--file) sourceFile="$2"; opts+=("$1" "$2"); shift 2;;
              --file=*) sourceFile="${1#*=}"; opts+=("$1"); shift;;
              --project-directory) searchDir="$2"; opts+=("$1" "$2"); shift 2;;
              --project-directory=*) searchDir="${1#*=}"; opts+=("$1"); shift;;
              --env-file|--profile) opts+=("$1" "$2"); shift 2;;
              --env-file=*|--profile=*) opts+=("$1"); shift;;
              *) break;;
            esac
          done
          if [[ -z "${1:-}" || "$1" == --help || "$1" == help || "${2:-}" == --help ]]; then
            exec "$compose" "${opts[@]}" "$@"
          fi
          if (( preview )); then
            [[ "$1" != exec ]] || { echo 'Cannot preview an exec' >&2; exit 2; }
            commandName="$1"; shift; set -- "$commandName" --dry-run "$@"
          fi
          case "$1" in
            ls|top) export DOCKER_CUSTOM_HEADERS='X-Chatos-View=project'; exec "$compose" "${opts[@]}" "$@";;
            version|config) exec "$compose" "${opts[@]}" "$@";;
            exec|run) capture=1;;
            \#(operations.joined(separator: "|"))) ;;
            *) echo "Project Compose: version config \#(operations.joined(separator: " ")) exec run" >&2; exit 2;;
          esac
          if ! config=$("$compose" "${opts[@]}" config --format json 2>"$TMPDIR/compose-error.$$"); then
            # A deleted temporary model need not prevent cleanup. Never
            # substitute a full-stack plan for a malformed existing file.
            if [[ -z "$sourceFile" ]]; then
              sourceFile="${COMPOSE_FILE:-}"
              searchDir="${searchDir:A}"
              while [[ -z "$sourceFile" && "$searchDir" != / ]]; do
                for file in compose.yaml compose.yml docker-compose.yaml docker-compose.yml; do
                  if [[ -e "$searchDir/$file" ]]; then sourceFile="$searchDir/$file"; break; fi
                done
                searchDir="${searchDir:h}"
              done
            fi
            if [[ "$1" == (\#(existingOperations.sorted().joined(separator: "|"))) && "$project" == [a-z0-9]* && "$sourceFile" != - && ! -e "$sourceFile" ]]; then
              mode=compose-existing
              config="$project"
            else
              /bin/cat "$TMPDIR/compose-error.$$" >&2
              exit 2
            fi
          else
            /bin/cat "$TMPDIR/compose-error.$$" >&2
          fi
        elif [[ "$mode" == exec || "$mode" == run ]]; then
          capture=1
        fi
        if [[ "$mode" == run ]]; then config="$PWD"; fi
        request=$(/usr/bin/mktemp "$TMPDIR/docker-request.XXXXXXXX")
        trap '/bin/rm -f "$request"' EXIT
        {
          printf '%s\0' "$mode" "$explicit" "$#" "$@" "$config"
          if (( capture )); then
            zmodload zsh/stat
            zstat -H source -f 0
            if [[ "${source[inode]}" != "${CHATOS_TERMINAL_INPUT:-}" ]]; then /bin/cat; fi
          fi
        } > "$request"
        # Length-framed binary output preserves both pipes and delivers each
        # chunk immediately. Only a final status frame signals completion.
        zmodload zsh/system
        /usr/bin/curl -qNsS --noproxy '*' --unix-socket '\#(socket)' -X POST -T "$request" -H 'Expect:' http://localhost/chatos/project-cli | {
          while IFS=' ' read -r channel bytes; do
            [[ "$channel" == [012] && "$bytes" == <-> ]] || break
            if [[ "$channel" == 0 ]]; then exit "$bytes"; fi
            while (( bytes )); do
              sysread -s "$bytes" -c count -o "$channel" || exit 2
              bytes=$((bytes-count))
            done
          done
          echo 'Project Docker connection closed before completion' >&2
          exit 2
        }
        """#
        try Data(script.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }
}
