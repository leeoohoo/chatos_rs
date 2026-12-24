import Foundation

extension ProjectCompose {
    /// One-off clients may use a selected bridge but cannot mount files, publish
    /// ports, persist a container or pass Docker CLI options through to the host.
    func containerRunArguments(_ argv: [String], api: ProjectDockerAPI) throws -> [String] {
        guard writable, api.writable else { throw Rejected("A one-off container needs project_write and terminal.") }
        var pending = argv[...]
        var args = ["run", "--rm", "--security-opt=no-new-privileges"]
        var network: String?
        var pull = "missing"
        while let flag = pending.first, flag.hasPrefix("-") {
            pending.removeFirst()
            if flag == "--" { break }
            switch flag {
            case "--rm": continue
            case "-i", "--interactive", "--read-only": args.append(flag); continue
            default: break
            }
            let pair = flag.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(pair[0])
            let value = pair.count == 2 ? String(pair[1]) : pending.popFirst() ?? ""
            guard !value.isEmpty, !value.hasPrefix("-") else { throw Rejected("Missing docker run option value.") }
            switch key {
            case "--network" where network == nil: network = value
            case "--pull" where ["missing","never","always"].contains(value): pull = value
            case "--security-opt" where ["no-new-privileges","no-new-privileges:true"].contains(value): continue
            case "--cap-drop", "--entrypoint", "--user", "-u": args += [key, value]
            default: throw Rejected("Use docker run --rm without host mounts, published ports or privileged options.")
            }
        }
        guard let image = pending.popFirst(), image.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9._:@\/-]*$/) != nil else {
            throw Rejected("Specify the image for this one-off container.")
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

    func removeNetworkArguments(_ argv: [String], api: ProjectDockerAPI) throws -> [String] {
        guard writable, api.writable, argv.count == 1, let id = argv.first,
              id.wholeMatch(of: /^[a-f0-9]{64}$/) != nil else {
            throw Rejected("Use the full ID of one empty project bridge for rollback.")
        }
        let info = try api.object("/networks/" + id)
        guard info["Id"] as? String == id, api.managedBridge(info),
              info["Internal"] as? Bool == true,
              (info["Containers"] as? Object)?.isEmpty == true,
              try api.selectedBridge(info, rows: api.inventory()) else {
            throw Rejected("Only an empty internal bridge created by ChatOS for this project can be removed.")
        }
        return ["network", "rm", id]
    }
}
