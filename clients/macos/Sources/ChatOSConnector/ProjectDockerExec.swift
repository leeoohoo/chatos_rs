import Foundation

extension ProjectCompose {
    static func assignment(_ value: String) throws -> String {
        guard let separator = value.firstIndex(of: "="),
              value[..<separator].wholeMatch(of: /^[A-Za-z_][A-Za-z0-9_]*$/) != nil else {
            throw Rejected("Pass explicit KEY=value pairs. Host environment inheritance is disabled.")
        }
        return value
    }

    // Only parse the option prefix. The command and all its arguments are
    // opaque, even when they look like Docker flags.
    struct Argument {
        let key: String
        let inline: String?

        init(_ raw: String) {
            if let separator = raw.firstIndex(of: "="), raw.hasPrefix("--") || raw.distance(from: raw.startIndex, to: separator) == 2 {
                key = String(raw[..<separator])
                inline = String(raw[raw.index(after: separator)...])
            } else if raw.count > 2, !raw.hasPrefix("--") {
                key = String(raw.prefix(2))
                inline = String(raw.dropFirst(2))
            } else { key = raw; inline = nil }
        }

        func value(_ args: inout ArraySlice<String>) throws -> String {
            guard let value = inline ?? args.popFirst(), (!value.isEmpty || key == "--entrypoint"), !value.hasPrefix("-") else {
                throw Rejected("Missing value for " + key)
            }
            return value
        }
    }

    /// Only a validated container ID and command argv reach docker exec.
    /// The process never interprets container commands with a host shell.
    func execArguments(_ argv: [String], project: String?, api: ProjectDockerAPI) throws -> [String] {
        guard root == api.root, root != "/" else { throw Rejected("Invalid project for container execution.") }
        var pending = argv[...]
        var flags: [String] = []
        var index = 1
        var detached = false
        var interactive = project != nil
        while let flag = pending.first, flag.hasPrefix("-") {
            pending.removeFirst()
            if flag == "--" { break }
            if ["-T", "--no-tty"].contains(flag) { continue }
            if ["-i","--interactive","--interactive=true"].contains(flag) { interactive = true; continue }
            if flag == "--interactive=false" { interactive = false; continue }
            if flag == "--detach" || flag == "--detach=true" || flag.wholeMatch(of: /^-[diT]*d[diT]*$/) != nil {
                detached = true
                continue
            }
            if flag == "--detach=false" { detached = false; continue }
            let option = Argument(flag)
            switch option.key {
            case "--index" where project != nil:
                guard let parsed = Int(try option.value(&pending)), parsed > 0 else {
                    throw Rejected("Specify the positive Compose replica index.")
                }
                index = parsed
            case "-u","--user","-w","--workdir","-e","--env":
                let value = try option.value(&pending)
                if ["-e","--env"].contains(option.key) { _ = try Self.assignment(value) }
                flags += [option.key, value]
            default: throw Rejected("Use non-interactive docker exec or docker compose exec -T without privileged options.")
            }
        }
        guard let ref = pending.popFirst(), !pending.isEmpty, pending.first?.isEmpty == false else {
            throw Rejected("Specify a container or service followed by the command.")
        }
        let container: ProjectDockerAPI.Container
        if let project {
            let matches = try api.inventory().compactMap { row -> String? in
                guard let labels = row["Labels"] as? [String: String],
                      labels["com.docker.compose.project"] == project,
                      labels["com.docker.compose.service"] == ref,
                      labels["com.docker.compose.container-number"] == String(index),
                      labels["com.docker.compose.oneoff"]?.lowercased() != "true" else { return nil }
                return row["Id"] as? String
            }
            guard matches.count == 1 else { throw Rejected("No unique Compose service replica. Check docker compose ps -a.") }
            container = try api.inspectContainer(matches[0])
        } else {
            container = try api.resolveContainer(ref)
        }
        try api.validateContainer(container)
        guard let state = container.info["State"] as? Object, state["Running"] as? Bool == true else {
            throw Rejected("Container is not running. Start the existing service before exec.")
        }
        if !writable || !api.writable {
            guard !detached else { throw Rejected("Detached exec requires project_write for the live container.") }
            // No command text can establish that an exec is read-only. Use a
            // separate namespace and the immutable image, never the live PID,
            // network, environment or writable container layer.
            guard let image = container.info["Image"] as? String,
                  image.wholeMatch(of: /^sha256:[a-f0-9]{64}$/) != nil,
                  let entrypoint = pending.popFirst() else { throw Rejected("Cannot verify the service image.") }
            return ["run","--rm","-i","--pull=never","--read-only","--network=none","--no-healthcheck",
                    "--cap-drop=ALL","--security-opt=no-new-privileges","--volumes-from",container.id + ":ro",
                    "--entrypoint=" + entrypoint] + flags + ["--", image] + Array(pending)
        }
        if detached { flags.append("--detach") }
        else if interactive { flags.append("-i") }
        return ["exec"] + flags + ["--", container.id] + Array(pending)
    }

    func removeArguments(_ argv: [String], api: ProjectDockerAPI) throws -> [String] {
        var flags = Set<String>(), refs = [String]()
        var options = true
        for arg in argv {
            if options && arg == "--" { options = false; continue }
            if options && arg.hasPrefix("-") {
                if arg.wholeMatch(of: /^-[fv]+$/) != nil { flags.formUnion(arg.dropFirst().map { "-" + String($0) }) }
                else { flags.insert(arg) }
            } else { refs.append(arg) }
        }
        let force = flags.contains("-f") || flags.contains("--force")
        guard writable, api.writable, !refs.isEmpty,
              flags.isSubset(of: ["-f","--force","-v","--volumes"]) else {
            throw Rejected("Use docker rm [-fv] with project container names or IDs.")
        }
        let containers = try refs.map { try api.resolveContainer($0) }
        for container in containers { try checkRemoval(container, api: api, force: force) }
        try api.rememberResources(beforeRemoving: containers)
        var args = force ? ["rm","--force"] : ["rm"]
        if flags.contains("-v") || flags.contains("--volumes") { args.append("--volumes") }
        return args + containers.map(\.id)
    }

    /// Keep host paths and privileges in the validated service model.
    func runArguments(_ argv: [String]) throws -> [String] {
        var pending = argv[...]
        var args = ["run", "-T"]
        while let flag = pending.first, flag.hasPrefix("-") {
            pending.removeFirst()
            if flag == "--" { break }
            switch flag {
            case "--no-deps", "--build", "--rm", "-d", "--detach", "--service-ports", "--dry-run": args.append(flag)
            case "-T", "--no-tty", "-i", "--interactive": continue
            default:
                let option = Argument(flag)
                switch option.key {
                case let key where Self.globalValueOptions.contains(key):
                    args.append(key + "=" + (try option.value(&pending)))
                case "--entrypoint","--name","-e","--env","-w","--workdir","-u","--user","--pull":
                    let value = try option.value(&pending)
                    if ["-e","--env"].contains(option.key) { _ = try Self.assignment(value) }
                    args.append(option.key + "=" + value)
                default: throw Rejected("Unsupported project compose run option: \(flag.prefix(64))")
                }
            }
        }
        guard let service = pending.popFirst(), service.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) != nil else {
            throw Rejected("Specify a Compose service for run.")
        }
        guard writable || Self.preview(args) else { throw Rejected("A one-off service needs project_write and terminal.") }
        return args + ["--",service] + Array(pending)
    }
}
