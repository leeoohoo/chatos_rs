import Foundation

extension ProjectDockerAPI {
    func inspectNetwork(_ ref: String) throws -> Response {
        guard ref.wholeMatch(of: /^[a-zA-Z0-9][a-zA-Z0-9_.-]*$/) != nil else { throw Failure.denied }
        let rows = try inventory()
        let matches = try networks().filter {
            $0["Name"] as? String == ref || ($0["Id"] as? String)?.hasPrefix(ref) == true
        }
        guard matches.count == 1, let network = matches.first, selectedBridge(network, rows: rows),
              let id = network["Id"] as? String else {
            throw Failure.rejected("Network not found, ambiguous or outside the selected projects.")
        }
        let info = try object("/networks/\(id)")
        guard info["Id"] as? String == id, selectedBridge(info, rows: rows) else { throw Failure.denied }
        var result = info.filter { ["Id","Name","Scope","Driver","Internal","Created"].contains($0.key) }
        result["Labels"] = (info["Labels"] as? [String: String] ?? [:]).filter {
            ["com.docker.compose.project","com.docker.compose.network"].contains($0.key)
        }
        let members = Set(rows.compactMap { row in
            selectedOwner(row["Labels"] as? [String: String] ?? [:]) ? row["Id"] as? String : nil
        })
        // Preserve the presence of other endpoints; don't report a shared
        // network as empty simply because an endpoint's details are private.
        var endpoints: [String: Object] = [:]
        for (key, value) in info["Containers"] as? [String: Object] ?? [:] {
            endpoints[key] = members.contains(key)
                ? value.filter { ["Name","EndpointID","IPv4Address","IPv6Address"].contains($0.key) } : [:]
        }
        result["Containers"] = endpoints
        return try json(result)
    }

    func inspectService(_ container: Container, mounts: [Object]) throws -> Response {
        let info = container.info, labels = container.labels
        let config = info["Config"] as? Object ?? [:]
        var result = info.filter { ["Id","Name","Image","Created","RestartCount","Platform"].contains($0.key) }
        var visible: Object = ["Labels": Self.serviceLabels(labels), "Image": config["Image"] as? String ?? "",
                               "Tty": config["Tty"] as? Bool ?? false]
        var state = (info["State"] as? Object ?? [:]).filter {
            ["Status","Running","Paused","Restarting","Dead","ExitCode","StartedAt","FinishedAt"].contains($0.key)
        }
        if selectedOwner(labels) {
            visible["User"] = config["User"]
            visible["Hostname"] = config["Hostname"]
            if let health = (info["State"] as? Object)?["Health"] as? Object {
                state["Health"] = health.filter { ["Status","FailingStreak"].contains($0.key) }
            }
            var host = (info["HostConfig"] as? Object ?? [:]).filter {
                ["NetworkMode","PortBindings","PublishAllPorts","RestartPolicy","AutoRemove","Privileged",
                 "ReadonlyRootfs","CapDrop","CapAdd","SecurityOpt","Tmpfs","Dns","ExtraHosts","Links","VolumesFrom"].contains($0.key)
            }
            // Derive the visible bind list from the same filtered mount data as
            // docker cp. Never return the daemon's unfiltered host paths or env.
            host["Mounts"] = mounts.map { mount -> Object in
                ["Type": "bind", "Source": mount["Source"] ?? "", "Target": mount["Destination"] ?? "",
                 "ReadOnly": mount["RW"] as? Bool == false]
            }
            if labels["com.chatos.project-root"] == ProjectCompose.rootKey(root), belongsToProject(labels),
               let args = config["Cmd"] as? [String], args.count == 1,
               args[0].wholeMatch(of: /^[a-zA-Z][a-zA-Z0-9_.-]{0,63}$/) != nil {
                visible["Cmd"] = args
            }
            result["HostConfig"] = host
            let settings = info["NetworkSettings"] as? Object ?? [:]
            let attachments = settings["Networks"] as? [String: Object] ?? [:]
            result["NetworkSettings"] = ["Ports": settings["Ports"] ?? [:] as Object,
                "Networks": attachments.mapValues { endpoint in
                    endpoint.filter { ["NetworkID","EndpointID","IPAddress","Aliases","DNSNames"].contains($0.key) }
                }] as Object
        }
        result["Config"] = visible
        result["State"] = state
        result["Mounts"] = mounts
        return try json(result)
    }
}
