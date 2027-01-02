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

    static let globalValueOptions = ["--ansi", "--progress", "--parallel"]

    static func globalOption(_ word: String) -> Bool {
        globalValueOptions.contains { word.hasPrefix($0 + "=") }
    }

    static let existingOperations = Set(builtins.keys).subtracting(["build","pull","create","up","scale"])
        .union(["port","exec"])

    func command(_ argv: [String], socket: Int32? = nil) throws -> [String] {
        if argv.first == "run" { return try runArguments(Array(argv.dropFirst())) }
        if argv.first == "exec" { return argv }
        if argv.first == "port" { return try portArguments(argv.dropFirst()) }
        guard let operation = argv.first, let flags = Self.builtins[operation] else { throw Rejected("Unsupported project Compose operation.") }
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
            if key == "--dry-run" {
                guard argument != "--dry-run=false" else { result.removeAll { $0 == key }; continue }
                guard argument == key || argument == "--dry-run=true" else { throw Rejected("Invalid --dry-run flag.") }
                if !result.contains(key) { result.append(key) }
            } else if Self.globalValueOptions.contains(key) {
                result.append(key + "=" + (try value()))
            } else if operation == "scale", !argument.hasPrefix("-") {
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
                guard let seconds = Int(try value()), seconds >= -1 else { throw Rejected("Invalid stop timeout.") }
                result.append("--timeout=\(seconds)")
            } else if ["up","create"].contains(operation), key == "--pull" {
                let policy = try value()
                guard ["always","missing","never"].contains(policy) else { throw Rejected("Invalid image pull policy.") }
                result.append("--pull=" + policy)
            } else {
                if available == nil, let socket, !["down","rm"].contains(operation) {
                    let help = try runCLI(["compose",operation,"--help"], stdin: Data(), socket: socket, capture: true)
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
        guard writable || Self.preview(result) || ["ps","logs","images","volumes","stats"].contains(operation) else {
            throw Rejected("Project Compose requires project write access to build or change services.")
        }
        return result
    }

    // Never interpret a service command or its arguments as Compose flags.
    static func preview(_ args: [String]) -> Bool {
        args.first != "exec" && args.prefix { $0 != "--" }.contains("--dry-run")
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

    static func install(directory: String, cli: String, compose: String?, buildx: String?, socket: String?) throws {
        let socket = socket ?? ""
        let bin = URL(fileURLWithPath: directory).appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let file = bin.appendingPathComponent("docker")
        let operations = (Array(builtins.keys) + ["port"]).sorted()
        let script = #"""
        #!/bin/zsh -f
        set -eu
        unsetopt BG_NICE
        unset DOCKER_CONTEXT
        export DOCKER_HOST='unix://\#(socket)'
        engine_unavailable() {
          echo "Docker CLI installed. Local Docker engine unavailable (no socket). Check Docker Desktop and retry after startup. Container state is unknown." >&2
          exit 1
        }
        if [[ -z '\#(socket)' ]]; then export DOCKER_HOST="unix://$TMPDIR/unavailable-docker.sock"; fi
        if [[ $# == 2 && "$1" == buildx && "$2" == version ]]; then
          buildx=\#(NativeOpenSSHClient.shellQuote(buildx ?? ""))
          if [[ -n "$buildx" ]]; then exec "$buildx" version; fi
        fi
        if [[ -z '\#(socket)' ]]; then
          case "${1:-}" in
            --version|-v|--help|help) exec \#(NativeOpenSSHClient.shellQuote(cli)) "$@";;
            version) \#(NativeOpenSSHClient.shellQuote(cli)) --version; engine_unavailable;;
            compose) ;;
            *) engine_unavailable;;
          esac
        fi
        if [[ "${1:-}" == container && "${2:-}" == (create|exec|rm|run|stats) ]]; then shift; fi
        if [[ "${1:-}" == (image|builder|buildx) && "${2:-}" == build ]]; then shift; fi
        if [[ "${2:-}" == --help || "${3:-}" == --help && "${1:-}" == (image|volume|network|container) ]]; then
          if [[ "${1:-}" != compose ]]; then exec '\#(cli)' "$@"; fi
        fi
        case "${1:-}" in
          stats) export DOCKER_CUSTOM_HEADERS='X-Chatos-View=project'; exec '\#(cli)' "$@";;
          compose|create|exec|run|rm|build|pull) mode="$1"; shift;;
          buildx)
            if [[ "${2:-}" != imagetools || "${3:-}" != inspect ]]; then exec '\#(cli)' "$@"; fi
            mode=imagetools-inspect; shift 3;;
          manifest)
            if [[ "${2:-}" != inspect ]]; then exec '\#(cli)' "$@"; fi
            mode=manifest-inspect; shift 2;;
          rmi) mode=image-rm; shift;;
          network|image|volume)
            case "$1:${2:-}" in
              network:create|volume:create) mode="$1-create";;
              image:pull) mode=pull;;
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
          compose=\#(NativeOpenSSHClient.shellQuote(compose ?? ""))
          [[ -n "$compose" ]] || { echo "Local Docker Compose plugin unavailable" >&2; exit 2; }
          typeset -a opts globals
          opts=()
          globals=()
          preview=0
          project=""
          configured=0
          if [[ -n "${COMPOSE_FILE:-}" || -n "${COMPOSE_ENV_FILES:-}" ]]; then configured=1; fi
          searchDir="$PWD"
          while (( $# )); do
            case "$1" in
              --dry-run|--dry-run=true) preview=1; shift;;
              --dry-run=false) preview=0; shift;;
              -p|--project-name) explicit=1; project="$2"; opts+=("$1" "$2"); shift 2;;
              --project-name=*|-p=*) explicit=1; project="${1#*=}"; opts+=("-p" "$project"); shift;;
              -p?*) explicit=1; project="${1#-p}"; opts+=("-p" "$project"); shift;;
              -f|--file|--project-directory|--env-file|--profile) configured=1; opts+=("$1" "$2"); shift 2;;
              -f?*|--file=*|--project-directory=*|--env-file=*|--profile=*) configured=1; opts+=("$1"); shift;;
              \#(globalValueOptions.joined(separator: "|"))) globals+=("$1=$2"); shift 2;;
              \#(globalValueOptions.map { $0 + "=*" }.joined(separator: "|"))) globals+=("$1"); shift;;
              *) break;;
            esac
          done
          if [[ -z "${1:-}" || "$1" == --help || "$1" == help || "${2:-}" == --help ]]; then
            exec "$compose" "${opts[@]}" "${globals[@]}" "$@"
          fi
          if [[ -z '\#(socket)' && "$1" != (version|config) ]]; then engine_unavailable; fi
          if (( preview )); then
            commandName="$1"; shift; set -- "$commandName" --dry-run "$@"
          fi
          case "$1" in
            ls|top) export DOCKER_CUSTOM_HEADERS='X-Chatos-View=project'; exec "$compose" "${opts[@]}" "${globals[@]}" "$@";;
            version|config) exec "$compose" "${opts[@]}" "${globals[@]}" "$@";;
            exec|run) capture=1;;
            \#(operations.joined(separator: "|"))) ;;
            *) echo "Project Compose: version config \#(operations.joined(separator: " ")) exec run" >&2; exit 2;;
          esac
          # Only a bare -p can select an existing stack without a model.
          # Decide before invoking Compose. A parse failure must never turn
          # into a broader plan, even if the last of several overlays is absent.
          if [[ "$1" == (\#(existingOperations.sorted().joined(separator: "|"))) && "$project" == [a-z0-9]* ]]; then
            while (( !configured )) && [[ "$searchDir" != / ]]; do
              for file in compose.yaml compose.yml docker-compose.yaml docker-compose.yml .env; do
                if [[ -e "$searchDir/$file" || -L "$searchDir/$file" ]]; then configured=1; break; fi
              done
              searchDir="${searchDir:h}"
            done
            if (( !configured )); then mode=compose-existing; fi
          fi
          if [[ "$mode" == compose-existing ]]; then
            config="$project"
          else
            config=$("$compose" "${opts[@]}" "${globals[@]}" config --format json)
          fi
          set -- "${globals[@]}" "$@"
        elif [[ "$mode" == exec || "$mode" == run ]]; then
          capture=1
        fi
        if [[ "$mode" == (create|run|build) ]]; then config="$PWD"; fi
        request=$(/usr/bin/mktemp "$TMPDIR/docker-request.XXXXXXXX")
        feed=""
        trap '[[ -z "${feed:-}" ]] || kill "$feed" 2>/dev/null || true; /bin/rm -f "$request"' EXIT
        printf '%s\0' "$mode" "$explicit" "$#" "$@" "$config" > "$request"
        # Only the checked argv and model precede the handshake. Stream
        # stdin independently so both redirected and live input work.
        zmodload zsh/system
        if (( capture )); then
          unsetopt MULTIOS
          # A blocking nc relay can stop reading stdout while writing a
          # full stdin buffer. Give each direction its own process.
          zmodload zsh/net/socket
          zsocket '\#(socket)'
          reply=$REPLY
          printf 'POST /chatos/project-cli HTTP/1.1\r\nConnection: Upgrade\r\nUpgrade: chatos-stdio\r\nContent-Length: %d\r\n\r\n' "$(/usr/bin/stat -f %z "$request")" >&$reply
          /bin/cat "$request" >&$reply
          IFS= read -r -u$reply line
          [[ "$line" == 'HTTP/1.1 101 '* ]] || exit 2
          while IFS= read -r -u$reply line && [[ "$line" != $'\r' ]]; do :; done
          exec {source}<&0
          # Closing a duplicate fd alone would not signal EOF on the
          # socket still used for replies. Half-close only the write side.
          /usr/bin/perl -Te '
            while (1) {
              my $n = sysread(STDIN, my $data, 65536);
              die "Docker stdin: $!" unless defined $n;
              last unless $n;
              my $off = 0;
              while ($off < $n) {
                my $sent = syswrite(STDOUT, $data, $n - $off, $off);
                die "Docker stdin: $!" unless $sent;
                $off += $sent;
              }
            }
            shutdown STDOUT, 1;
          ' <&$source >&$reply &
          feed=$!
          exec {source}<&-
        else
          exec {reply}< <(/usr/bin/curl -qNsS --noproxy '*' --unix-socket '\#(socket)' -X POST -T "$request" -H 'Expect:' http://localhost/chatos/project-cli)
        fi
        # Length-framed binary output preserves both pipes. Only a final
        # status frame signals completion.
        while IFS=' ' read -r -u$reply channel bytes; do
          [[ "$channel" == [012] && "$bytes" == <-> ]] || break
          if [[ "$channel" == 0 ]]; then exit "$bytes"; fi
          while (( bytes )); do
            sysread -i "$reply" -s "$bytes" -c count -o "$channel" || exit 2
            bytes=$((bytes-count))
          done
        done
        echo 'Project Docker connection closed before completion' >&2
        exit 2
        """#
        try Data(script.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }
}
