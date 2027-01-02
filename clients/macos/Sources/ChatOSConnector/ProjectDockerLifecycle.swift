import Foundation

extension ProjectDockerAPI {
    typealias Container = (id: String, info: Object, labels: [String: String])

    func inventory() throws -> [Object] {
        guard let rows = try JSONSerialization.jsonObject(with: fetch("/containers/json?all=1")) as? [Object]
        else { throw Failure.unavailable }
        return rows
    }

    func resolveContainer(_ reference: String) throws -> Container {
        guard reference.wholeMatch(of: /^[a-zA-Z0-9][a-zA-Z0-9_.-]*$/) != nil else { throw Failure.denied }
        let matches = try inventory().filter { row in
            (row["Id"] as? String)?.hasPrefix(reference) == true ||
                (row["Names"] as? [String])?.contains("/" + reference) == true
        }
        guard !matches.isEmpty else { throw Failure.missingContainer }
        guard matches.count == 1, let id = matches[0]["Id"] as? String else {
            throw Failure.rejected("Ambiguous container reference. Check docker ps -a and use its full ID.")
        }
        return try inspectContainer(id)
    }

    func inspectContainer(_ id: String) throws -> Container {
        guard id.wholeMatch(of: /^[0-9a-f]{64}$/) != nil else { throw Failure.denied }
        let info = try object("/containers/\(id)/json")
        guard info["Id"] as? String == id, let config = info["Config"] as? Object else { throw Failure.denied }
        return (id, info, config["Labels"] as? [String: String] ?? [:])
    }

    // Resolve names and short IDs once. The write always uses the full ID
    // inspected here, even if a service is replaced or renamed concurrently.
    func authorizeLifecycle(_ container: Container, retiring: Bool = false) throws {
        guard writable else {
            throw Failure.rejected("This task was dispatched without project_write. For already authorized service changes, delegate the remaining step with project_write and terminal.")
        }
        try validateContainer(container, retiring: retiring)
    }

    func validateContainer(_ container: Container, retiring: Bool = false) throws {
        let labels = container.labels
        guard belongsToProject(labels),
              labels["com.chatos.run-owner"] == ProjectCompose.rootKey(root) ||
              (labels["com.docker.compose.project"]?.isEmpty == false &&
               labels["com.docker.compose.service"]?.isEmpty == false) else {
            throw Failure.rejected("This container does not belong to the selected project.")
        }
        guard let host = container.info["HostConfig"] as? Object, host["Privileged"] as? Bool == false,
              ["PidMode","IpcMode","NetworkMode","UTSMode"].allSatisfy({ key in
                  let value = host[key] as? String ?? ""
                  // Stopping/removing the project's build helper never reopens
                  // its network. The database may already have been removed.
                  if retiring, key == "NetworkMode", labels["com.chatos.run-owner"] == ProjectCompose.rootKey(root),
                     value.wholeMatch(of: /^container:[0-9a-f]{64}$/) != nil { return true }
                  return value != "host" && !value.hasPrefix("container:")
              }),
              (host["Devices"] as? [Object] ?? []).isEmpty, (host["CapAdd"] as? [String] ?? []).isEmpty,
              (host["VolumesFrom"] as? [String] ?? []).isEmpty,
              (host["SecurityOpt"] as? [String] ?? []).allSatisfy({ ["no-new-privileges","no-new-privileges:true"].contains($0) }),
              let mounts = container.info["Mounts"] as? [Object] else {
            throw Failure.rejected("Unsupported privileged or shared host configuration for a project container.")
        }
        for mount in mounts {
            switch mount["Type"] as? String {
            case "tmpfs": continue
            case "volume":
                guard let name = mount["Name"] as? String,
                      let item = try volumes().first(where: { $0["Name"] as? String == name }),
                      Self.safeVolume(item),
                      (item["Labels"] as? [String: String])?["com.chatos.project-root"].map({
                          $0 == ProjectCompose.rootKey(root)
                      }) ?? true else {
                    throw Failure.rejected("Host-backed and custom-driver volumes are outside project container control.")
                }
                if let stack = (item["Labels"] as? [String: String])?["com.docker.compose.project"],
                   stack != labels["com.docker.compose.project"] {
                    guard labels["com.chatos.run-owner"] != nil, try ownsVolume(item, rows: inventory()) else {
                        throw Failure.rejected("This volume belongs to another project.")
                    }
                }
            case "bind":
                guard var path = mount["Source"] as? String else { throw Failure.denied }
                if path.hasPrefix("/host_mnt/") { path.removeFirst("/host_mnt".count) }
                let local = projectPath(path)
                let peer = mount["RW"] as? Bool == false && peers.contains { path.hasPrefix($0 + "/") }
                var info = stat()
                guard local != nil || (peer && NativePluginSandboxProfile.canonicalPath(path) == path) else {
                    throw Failure.rejected("Container bind mount is outside the selected project scope.")
                }
                // Stopping/removing does not open a bind source. Temporary
                // inputs may already be gone. Start, restart and exec still
                // require a live, verified source.
                if lstat(local ?? path, &info) != 0 {
                    if retiring && errno == ENOENT { continue }
                    throw Failure.rejected("Container bind mount is missing or inaccessible.")
                }
                guard info.st_mode & S_IFMT == S_IFREG || (local != nil && info.st_mode & S_IFMT == S_IFDIR)
                else { throw Failure.rejected("Container bind mount is missing or outside the selected project scope.") }
            default: throw Failure.rejected("Unsupported container mount type.")
            }
        }
    }

    func lifecycle(_ parts: [String], query: [URLQueryItem]) throws -> Response {
        guard parts.count == 3, parts[0] == "containers",
              ["start","stop","restart","pause","unpause","kill"].contains(parts[2]) else {
            throw Failure.rejected("Unsupported project container action.")
        }
        let action = parts[2]
        var params = URLComponents()
        var options = [URLQueryItem]()
        for item in query {
            guard !options.contains(where: { $0.name == item.name }), let value = item.value else { throw Failure.denied }
            switch item.name {
            case "t" where ["stop","restart"].contains(action):
                guard let seconds = Int(value), seconds >= -1 else { throw Failure.rejected("Invalid stop timeout.") }
                options.append(.init(name: "t", value: String(seconds)))
            case "signal" where ["stop","restart","kill"].contains(action):
                guard value.wholeMatch(of: /^[a-zA-Z0-9+_-]+$/) != nil else { throw Failure.denied }
                options.append(item)
            default: throw Failure.denied
            }
        }
        if !options.isEmpty { params.queryItems = options }
        let suffix = params.string?.replacingOccurrences(of: "+", with: "%2B") ?? ""
        let target = try resolveContainer(parts[1])
        try authorizeLifecycle(target, retiring: ["stop","kill"].contains(action))
        return try changeState(id: target.id, action: action, suffix: suffix)
    }

    func changeState(id: String, action: String, suffix: String = "") throws -> Response {
        switch try post("/containers/\(id)/\(action)\(suffix)") {
        case 204: return Response(status: "204 No Content", body: Data())
        case 304: return Response(status: "304 Not Modified", body: Data())
        case 404: return Self.error("The inspected container no longer exists.", status: "404 Not Found")
        case 409: return Self.error("Docker reports a conflicting container state.", status: "409 Conflict")
        default: return Self.error("Docker could not \(action) the container. Check its state and project logs.",
                                   status: "500 Internal Server Error")
        }
    }
}
