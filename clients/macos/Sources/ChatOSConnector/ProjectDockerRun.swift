import Foundation

extension ProjectCompose {
    /// Engine-generated names and explicit names are both resolved to verified IDs on later calls.
    func containerRunArguments(_ argv: [String], api: ProjectDockerAPI, cwd: String? = nil) throws -> [String] {
        guard writable, api.writable, root == api.root, root != "/" else { throw Rejected("Container creation needs project_write and terminal.") }
        var pending = argv[...]
        let key = Self.rootKey(root)
        var args = ["run", "--security-opt=no-new-privileges", "--label=com.chatos.project-root=" + key,
                    "--label=com.chatos.run-owner=" + key, "--label=com.docker.compose.project=",
                    "--label=com.docker.compose.service="]
        var network: String?
        var pull = "missing"
        while let flag = pending.first, flag.hasPrefix("-") {
            pending.removeFirst()
            if flag == "--" { break }
            switch flag {
            case "--rm", "--interactive", "--detach", "--read-only", "--init", "--tty": args.append(flag); continue
            case _ where flag.wholeMatch(of: /^-[dit]+$/) != nil: args.append(flag); continue
            default: break
            }
            let option = Argument(flag)
            let key = option.key
            let value = try option.value(&pending)
            switch key {
            case "--network" where network == nil: network = value
            case "--pull" where ["missing","never","always"].contains(value): pull = value
            case "--security-opt" where ["no-new-privileges","no-new-privileges:true"].contains(value): continue
            case "-l", "--label":
                try Self.validateLabel(String(value.prefix { $0 != "=" }))
                args += ["--label", value]
            case "-e", "--env":
                args += ["--env", try Self.assignment(value)]
            case "-v", "--volume", "--mount":
                args += try mountArguments(value, long: key == "--mount", cwd: cwd ?? root, api: api)
            case "-p", "--publish":
                let binding = value.split(separator: ":", omittingEmptySubsequences: false)
                guard binding.first?.isEmpty == false || binding.count == 2 else { throw Rejected("Invalid port binding.") }
                args += ["--publish", binding.count > 2 ? value : "127.0.0.1:" + (binding.count == 1 ? ":" : "") + value]
            case "--cap-drop", "--entrypoint", "--user", "-u", "--name", "--restart", "--hostname", "-h",
                 "--workdir", "-w", "--platform", "--cpus", "--memory", "-m", "--pids-limit", "--expose":
                args += [key, value]
            default: throw Rejected("Unsupported project docker run option: \(key.prefix(64))")
            }
        }
        guard let image = pending.popFirst(), image.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9._:@\/-]*$/) != nil else {
            throw Rejected("Specify the image for this container.")
        }
        if let network {
            if ["none","bridge"].contains(network) { args += ["--network", network] }
            else {
                let matches = try api.networks().filter { $0["Name"] as? String == network || $0["Id"] as? String == network }
                guard matches.count == 1, let item = matches.first, let id = item["Id"] as? String,
                      try api.selectedBridge(item, rows: api.inventory()) else {
                    throw Rejected("Use a local Compose bridge of a selected project.")
                }
                args += ["--network", id]
            }
        }
        return args + ["--pull=" + pull, "--", image] + Array(pending)
    }

    // Reconstruct only the mount itself. Never let driver options, a Docker
    // socket, or a relative path resolved against the host worker escape.
    private func mountArguments(_ value: String, long: Bool, cwd: String, api: ProjectDockerAPI) throws -> [String] {
        var source: String?, target: String?, kind: String?
        var readOnly = false
        let invalid = Rejected("Use a project bind, an owned volume or an anonymous container volume.")
        if long {
            for field in value.split(separator: ",") {
                let parts = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let arg = parts.count == 2 ? String(parts[1]) : nil
                switch parts.first {
                case "type": kind = arg
                case "source", "src": source = arg
                case "destination", "dst", "target": target = arg
                case "readonly", "ro": readOnly = arg != "false"
                default: throw invalid
                }
            }
            if kind == nil { kind = "volume" }
        } else {
            let fields = value.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard (1...3).contains(fields.count) else { throw invalid }
            if fields.count == 3 {
                guard ["ro","rw"].contains(fields[2]) else { throw invalid }
                readOnly = fields[2] == "ro"
            }
            target = fields.count == 1 ? fields[0] : fields[1]
            if fields.count > 1 {
                source = fields[0]
                kind = fields[0].hasPrefix("/") || fields[0].hasPrefix(".") ? "bind" : "volume"
            } else { kind = "volume" }
        }
        guard let target, target.hasPrefix("/"), !target.contains(":") else { throw invalid }
        guard let source else {
            guard kind == "volume" else { throw invalid }
            if readOnly {
                guard !target.contains(","), !target.contains("\"") else { throw invalid }
                return ["--mount","type=volume,target=" + target + ",readonly"]
            }
            return ["--volume",target]
        }
        let verified: String
        switch kind {
        case "bind":
            guard let base = api.projectPath(cwd) else { throw invalid }
            let path = URL(fileURLWithPath: source, relativeTo: URL(fileURLWithPath: base, isDirectory: true)).standardizedFileURL.path
            var info = stat()
            guard let local = api.projectPath(path), !local.contains(":"), lstat(local, &info) == 0,
                  [S_IFREG,S_IFDIR].contains(info.st_mode & S_IFMT) else { throw invalid }
            verified = local
        case "volume":
            guard source.wholeMatch(of: /^[a-zA-Z0-9][a-zA-Z0-9_.-]*$/) != nil,
                  let volume = try api.volumes().first(where: { $0["Name"] as? String == source }),
                  try api.ownsVolume(volume, rows: api.inventory()) else { throw invalid }
            verified = source
        default: throw invalid
        }
        return ["--volume", verified + ":" + target + (readOnly ? ":ro" : ":rw")]
    }
}
