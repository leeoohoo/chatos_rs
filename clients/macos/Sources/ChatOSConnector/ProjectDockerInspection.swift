import Foundation

extension ProjectDockerAPI {
    // Show boolean feature flags only. Do not forward connection strings,
    // credentials, arbitrary positional arguments or shell scripts.
    private static func visibleFlag(_ field: String) -> Bool {
        let pair = field.split(separator: "=", maxSplits: 1)
        guard pair.count == 2, ["0","1","true","false"].contains(pair[1].lowercased()),
              pair[0].wholeMatch(of: /^[A-Za-z_][A-Za-z0-9_]*$/) != nil else { return false }
        let key = pair[0].lowercased()
        return !["secret","pass","pwd","token","key","auth","credential","cookie","session","signature","pin"]
            .contains(where: key.contains)
    }

    private static func visibleEntrypoint(_ args: [String]) -> Bool {
        guard let executable = args.first,
              executable.wholeMatch(of: /^[A-Za-z0-9_\/.][A-Za-z0-9_\/.-]*$/) != nil else { return false }
        if args.count == 1 { return true }
        // Only expose a JVM launcher up to its main class. Everything after
        // that (or an unknown option) could be an application credential.
        guard (executable as NSString).lastPathComponent == "java",
              args.last?.wholeMatch(of: /^[A-Za-z_][A-Za-z0-9_.$]*$/) != nil else { return false }
        var options = args.dropFirst().dropLast()
        while let flag = options.popFirst() {
            if flag.wholeMatch(of: /^-Xm[sx][0-9]+[kKmMgG]?$/) != nil { continue }
            guard ["-cp","-classpath","--class-path"].contains(flag),
                  let path = options.popFirst(), path.wholeMatch(of: /^[A-Za-z0-9_\/.*:-]+$/) != nil else { return false }
        }
        return true
    }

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

    /// An already selected peer can supply a regular read-only bind. Report
    /// its identity for deployment checks without granting archive or top access.
    private func inspectionMount(_ mount: Object) -> Object? {
        if let local = projectMount(mount) { return local }
        guard mount["Type"] as? String == "bind", mount["RW"] as? Bool == false,
              mount["Source"] is String else { return nil }
        for peer in peers where peer != "/" {
            let owner = ProjectDockerAPI(project: URL(fileURLWithPath: peer), fetch: fetch)
            guard let visible = owner.projectMount(mount), let path = visible["Source"] as? String else { continue }
            var info = stat()
            if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG { return visible }
        }
        return nil
    }

    func inspectService(_ container: Container, mounts: [Object]) throws -> Response {
        let info = container.info, labels = container.labels
        let owned = writable && belongsToProject(labels)
        let visibleMounts = owned ? (info["Mounts"] as? [Object] ?? []).compactMap(inspectionMount) : mounts
        let config = info["Config"] as? Object ?? [:]
        var result = info.filter { ["Id","Name","Image","Created","RestartCount","Platform"].contains($0.key) }
        var visible: Object = ["Labels": Self.serviceLabels(labels), "Image": config["Image"] as? String ?? "",
                               "Tty": config["Tty"] as? Bool ?? false]
        var state = (info["State"] as? Object ?? [:]).filter {
            ["Status","Running","Paused","Restarting","Dead","ExitCode","StartedAt","FinishedAt"].contains($0.key)
        }
        if selectedOwner(labels) {
            if owned,
               let working = labels["com.docker.compose.project.working_dir"].flatMap(projectPath) {
                var metadata = Self.serviceLabels(labels)
                metadata["com.docker.compose.project.working_dir"] = working
                visible["Labels"] = metadata
                visible["Env"] = (config["Env"] as? [String] ?? []).filter(Self.visibleFlag)
                if let entry = config["Entrypoint"] as? [String], Self.visibleEntrypoint(entry) {
                    visible["Entrypoint"] = entry
                }
            }
            visible["User"] = config["User"]
            visible["Hostname"] = config["Hostname"]
            if let health = (info["State"] as? Object)?["Health"] as? Object {
                state["Health"] = health.filter { ["Status","FailingStreak"].contains($0.key) }
            }
            var host = (info["HostConfig"] as? Object ?? [:]).filter {
                ["NetworkMode","PortBindings","PublishAllPorts","RestartPolicy","AutoRemove","Privileged",
                 "ReadonlyRootfs","CapDrop","CapAdd","SecurityOpt","Tmpfs","Dns","ExtraHosts","Links","VolumesFrom"].contains($0.key)
            }
            // Before the first start, Docker can report declarations without
            // realized mounts. Keep the immutable declaration stable across start.
            let declarations = (info["HostConfig"] as? Object)?["Mounts"] as? [Object] ?? []
            let declared = owned ? declarations.compactMap { item -> Object? in
                guard item["Type"] as? String == "bind", let source = item["Source"] as? String,
                      let target = item["Target"] as? String else { return nil }
                return inspectionMount(["Type": "bind", "Source": source, "Destination": target,
                                        "RW": item["ReadOnly"] as? Bool != true])
            } : []
            host["Mounts"] = (declared.isEmpty ? visibleMounts : declared).map { mount -> Object in
                ["Type": "bind", "Source": mount["Source"] ?? "", "Target": mount["Destination"] ?? "",
                 "ReadOnly": mount["RW"] as? Bool == false]
            }.sorted { ($0["Target"] as? String ?? "") < ($1["Target"] as? String ?? "") }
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
        result["Mounts"] = visibleMounts
        return try json(result)
    }
}
