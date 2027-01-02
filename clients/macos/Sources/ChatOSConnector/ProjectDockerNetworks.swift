import Foundation

extension ProjectDockerAPI {
    /// A build helper may share loopback with its own isolated database.
    /// Resolve the immutable ID, never a mutable name or a peer's container.
    func validateIsolatedNetworkOwner(_ id: String) throws {
        let target = try inspectContainer(id)
        try authorizeLifecycle(target)
        let denied = Failure.rejected("Use a running project container on a private internal bridge without published ports.")
        guard target.labels["com.chatos.run-owner"] == ProjectCompose.rootKey(root),
              (target.info["State"] as? Object)?["Running"] as? Bool == true,
              let host = target.info["HostConfig"] as? Object,
              host["PublishAllPorts"] as? Bool == false,
              (host["PortBindings"] as? Object ?? [:]).isEmpty,
              let settings = target.info["NetworkSettings"] as? Object,
              let endpoints = settings["Networks"] as? [String: Object], endpoints.count == 1,
              let networkID = endpoints.first?.value["NetworkID"] as? String,
              networkID.wholeMatch(of: /^[a-f0-9]{64}$/) != nil else { throw denied }
        let bridge = try object("/networks/" + networkID)
        guard bridge["Id"] as? String == networkID, bridge["Internal"] as? Bool == true,
              (bridge["Labels"] as? [String: String])?["com.chatos.project-root"] == ProjectCompose.rootKey(root),
              Self.safeBridge(bridge), (bridge["Containers"] as? Object)?[id] != nil else { throw denied }
    }
}

extension ProjectCompose {
    /// Docker validates addresses, prefixes, overlap and gateway membership.
    /// Keep the local bridge driver and exclude host driver/plugin options.
    static func bridgeIPAM(_ raw: Any) throws -> Object {
        guard let ipam = raw as? Object, Set(ipam.keys).isSubset(of: ["driver","config","options"]),
              (ipam["driver"] as? String ?? "default") == "default",
              (ipam["options"] as? Object ?? [:]).isEmpty,
              let pools = (ipam["config"] ?? [Object]()) as? [Object] else {
            throw Rejected("Use Docker's local IPAM driver with subnet, gateway and ip_range.")
        }
        for pool in pools {
            guard Set(pool.keys).isSubset(of: ["subnet","gateway","ip_range","aux_addresses"]),
                  ["subnet","gateway","ip_range"].allSatisfy({ pool[$0] == nil || pool[$0] is String }),
                  pool["aux_addresses"] == nil || pool["aux_addresses"] is [String: String] else {
                throw Rejected("Invalid project bridge address pool.")
            }
        }
        return pools.isEmpty ? [:] : ["config": pools]
    }

    func createBridgeArguments(_ argv: [String], api: ProjectDockerAPI) throws -> [String] {
        guard writable, api.writable, root == api.root, root != "/" else { throw Rejected("Bridge creation needs project_write.") }
        var pending = argv[...]
        var args = ["network","create","--driver=bridge","--label=com.chatos.project-root=" + Self.rootKey(root)]
        var labels = [String]()
        var name: String?
        while let word = pending.popFirst() {
            if !word.hasPrefix("-"), name == nil { name = word; continue }
            if ["--internal","--ipv6","--attachable"].contains(word) { args.append(word); continue }
            let pair = word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(pair[0])
            guard let value = pair.count == 2 ? String(pair[1]) : pending.popFirst(), !value.isEmpty else {
                throw Rejected("Missing bridge option value.")
            }
            if ["-d","--driver"].contains(key), value == "bridge" { continue }
            if key == "--label" {
                labels.append(value)
                continue
            }
            guard ["--subnet","--ip-range","--gateway","--aux-address"].contains(key) else {
                throw Rejected("Use a local bridge with Docker IPAM and no host driver options.")
            }
            args.append(key + "=" + value)
        }
        guard let name, name.wholeMatch(of: /^[a-zA-Z0-9][a-zA-Z0-9_.-]*$/) != nil,
              try !api.networks().contains(where: { $0["Name"] as? String == name }) else {
            throw Rejected("Choose a unique bridge name.")
        }
        return args + (try Self.projectLabelArguments(labels)) + [name]
    }

    func removeNetworkArguments(_ refs: [String], api: ProjectDockerAPI, verified: (Object) -> Void = { _ in }) throws -> [String] {
        guard writable, api.writable, !refs.isEmpty else { throw Rejected("Specify project bridges to remove.") }
        let rows = try api.inventory()
        var ids = [String]()
        for ref in refs {
            let id: String
            if ref.wholeMatch(of: /^[a-f0-9]{64}$/) != nil {
                id = ref
            } else {
                let matches = try api.networks().filter {
                    $0["Name"] as? String == ref || ($0["Id"] as? String)?.hasPrefix(ref) == true
                }
                guard !ref.isEmpty, matches.count == 1, let match = matches.first?["Id"] as? String,
                      match.wholeMatch(of: /^[a-f0-9]{64}$/) != nil else { throw Rejected("Missing or ambiguous bridge.") }
                id = match
            }
            do {
                let item = try api.object("/networks/" + id)
                try checkBridgeRemoval(item, id: id, api: api, rows: rows)
                verified(item)
            } catch is BridgeInUse {
                throw Rejected("Another container still references this bridge. Include stopped containers in docker ps -a --filter network=NAME.")
            }
            if !ids.contains(id) { ids.append(id) }
        }
        return ["network","rm"] + ids
    }
}
