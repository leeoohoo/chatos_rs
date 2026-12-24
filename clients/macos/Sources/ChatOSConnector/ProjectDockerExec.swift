import Foundation

extension ProjectCompose {
    /// Only a validated container ID and command argv reach docker exec.
    /// The process never interprets container commands with a host shell.
    func execArguments(_ argv: [String], project: String?, api: ProjectDockerAPI) throws -> [String] {
        guard writable, api.writable else { throw Rejected("Container exec needs project_write and terminal.") }
        var pending = argv[...]
        var flags: [String] = []
        var index = 1
        while let flag = pending.first, flag.hasPrefix("-") {
            pending.removeFirst()
            if flag == "--" { break }
            switch flag {
            case "-T", "--no-tty", "-i", "--interactive": continue
            case "--index" where project != nil:
                guard let value = pending.popFirst(), let parsed = Int(value), parsed > 0 else {
                    throw Rejected("Specify the positive Compose replica index.")
                }
                index = parsed
            case "-u","--user","-w","--workdir","-e","--env":
                guard let value = pending.popFirst(), !value.isEmpty, !value.hasPrefix("-") else {
                    throw Rejected("Missing docker exec option value.")
                }
                if ["-e","--env"].contains(flag) {
                    guard let separator = value.firstIndex(of: "="),
                          value[..<separator].wholeMatch(of: /^[A-Za-z_][A-Za-z0-9_]*$/) != nil else {
                        throw Rejected("Pass explicit KEY=value pairs to container exec.")
                    }
                }
                flags += [flag, value]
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
        try api.authorizeLifecycle(container)
        guard let state = container.info["State"] as? Object, state["Running"] as? Bool == true else {
            throw Rejected("Container is not running. Start the existing service before exec.")
        }
        return ["exec","-i"] + flags + ["--", container.id] + Array(pending)
    }

    func removeArguments(_ argv: [String], api: ProjectDockerAPI) throws -> [String] {
        let force = argv.first == "-f" || argv.first == "--force"
        let refs = argv.dropFirst(force ? 1 : 0)
        guard writable, api.writable, refs.count == 1, let ref = refs.first,
              !force || ref.wholeMatch(of: /^[a-f0-9]{64}$/) != nil else {
            throw Rejected("Remove one disposable project container. For rollback use its full container ID.")
        }
        let container = try api.resolveContainer(ref)
        try api.authorizeLifecycle(container)
        guard let project = container.labels["com.docker.compose.project"],
              container.labels["com.chatos.compose-owner"] == Self.managedName(root: root, name: project),
              container.labels["com.chatos.project-root"] == Self.rootKey(root),
              (container.info["HostConfig"] as? Object)?["ReadonlyRootfs"] as? Bool == true,
              let mounts = container.info["Mounts"] as? [Object] else {
            throw Rejected("Only a managed read-only container can be removed.")
        }
        let stopped = (container.info["State"] as? Object)?["Running"] as? Bool == false
        if !force, stopped, mounts.isEmpty, container.labels["com.chatos.disposable"] == "true" {
            return ["rm", container.id]
        }
        guard (force ? ref == container.id : stopped), container.labels["com.chatos.rollback"] == "true",
              mounts.allSatisfy({ $0["Type"] as? String == "tmpfs" ||
                  ($0["Type"] as? String == "bind" && $0["RW"] as? Bool == false) }) else {
            throw Rejected("Rollback is limited to new read-only services without persistent volumes or writable binds.")
        }
        return force ? ["rm", "--force", container.id] : ["rm", container.id]
    }

    /// Never accept host file flags, new mounts, detached jobs or extra
    /// capabilities from the run command. Validate the service model separately.
    func runArguments(_ argv: [String]) throws -> [String] {
        guard writable else { throw Rejected("A one-off service needs project_write and terminal.") }
        var pending = argv[...]
        var args = ["run", "--rm", "-T"]
        while let flag = pending.first, flag.hasPrefix("-") {
            pending.removeFirst()
            if flag == "--" { break }
            switch flag {
            case "--no-deps", "--build": args.append(flag)
            case "--rm", "-T", "--no-tty", "-i", "--interactive": continue
            default: throw Rejected("Use docker compose run --rm --no-deps -T SERVICE [COMMAND].")
            }
        }
        guard let service = pending.popFirst(), service.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) != nil else {
            throw Rejected("Specify a Compose service for run.")
        }
        return args + ["--",service] + Array(pending)
    }
}
