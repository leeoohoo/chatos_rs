import Foundation

/// A read-only projection for the standard Docker CLI, not a pass-through proxy.
/// Service discovery is local to this Mac. Files and processes remain project scoped.
struct ProjectDockerAPI: Sendable {
    typealias Object = [String: Any]
    struct Response {
        var status = "200 OK"
        var body: Data
        var contentType = "application/json"
        var apiVersion: String?
        var fileStat: String?
    }
    enum Failure: Error { case denied, unavailable }
    let root: String
    let fetch: @Sendable (String) throws -> Data

    init(project: URL, fetch: @escaping @Sendable (String) throws -> Data) {
        root = NativePluginSandboxProfile.canonicalPath(project.path)
        self.fetch = fetch
    }

    init(project: URL, engine: String) {
        self.init(project: project) { path in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            process.environment = ["PATH": "/usr/bin:/bin"]
            process.currentDirectoryURL = URL(fileURLWithPath: "/")
            process.arguments = ["-q", "--silent", "--fail", "--globoff", "--noproxy", "*",
                                 "--max-time", "8", "--max-filesize", "17825792",
                                 "--unix-socket", engine, "http://localhost" + path]
            let output = Pipe()
            process.standardOutput = output
            process.standardInput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
            var data = Data()
            while let chunk = try output.fileHandleForReading.read(upToCount: 65_536), !chunk.isEmpty {
                guard data.count + chunk.count <= 17 * 1024 * 1024 else {
                    process.terminate()
                    throw Failure.unavailable
                }
                data.append(chunk)
            }
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw Failure.unavailable }
            return data
        }
    }

    func respond(method: String, target: String) -> Response {
        do {
            guard ["GET", "HEAD"].contains(method), root != "/", target.hasPrefix("/"),
                  !target.hasPrefix("//"), let url = URLComponents(string: target),
                  url.host == nil, url.fragment == nil else { throw Failure.denied }
            var parts = url.percentEncodedPath.split(separator: "/").map(String.init)
            if parts.first?.wholeMatch(of: /^v[0-9]+\.[0-9]+$/) != nil { parts.removeFirst() }
            if parts == ["_ping"] || parts == ["version"] {
                let version = try object("/version")
                if parts == ["_ping"] {
                    guard let api = version["ApiVersion"] as? String,
                          api.wholeMatch(of: /^[0-9]+\.[0-9]+$/) != nil else { throw Failure.unavailable }
                    return .init(body: Data("OK".utf8), contentType: "text/plain", apiVersion: api)
                }
                return try json(version.filter { ["Version", "ApiVersion", "MinAPIVersion", "Os", "Arch",
                                                  "GitCommit", "GoVersion", "BuildTime"].contains($0.key) })
            }
            if parts == ["containers", "json"], method == "GET" {
                return try json(containers(query: url.queryItems ?? []))
            }
            guard parts.count == 3, parts[0] == "containers", ["json", "top", "archive"].contains(parts[2])
            else { throw Failure.denied }
            let matches = try containers(query: [.init(name: "all", value: "1")]).filter { row in
                (row["Id"] as? String)?.hasPrefix(parts[1]) == true ||
                (row["Names"] as? [String])?.contains("/" + parts[1]) == true
            }
            guard matches.count == 1, let id = matches[0]["Id"] as? String,
                  id.wholeMatch(of: /^[0-9a-f]{64}$/) != nil else { throw Failure.denied }
            let info = try object("/containers/\(id)/json")
            guard info["Id"] as? String == id, let config = info["Config"] as? Object else { throw Failure.denied }
            let labels = config["Labels"] as? [String: String] ?? [:]
            let inProject = belongsToProject(labels)
            let mounts = inProject ? (info["Mounts"] as? [Object] ?? []) : []
            let visible = mounts.compactMap(projectMount)
            switch parts[2] {
            case "archive":
                guard inProject, let path = url.queryItems?.first(where: { $0.name == "path" })?.value else { throw Failure.denied }
                return try archive(id: id, path: path, mounts: mounts)
            case "top":
                guard inProject else { throw Failure.denied }
                return try top(id: id, mounts: visible)
            default:
                var result = info.filter { ["Id", "Name", "Image", "Created", "RestartCount", "Platform"].contains($0.key) }
                result["Config"] = ["Labels": Self.serviceLabels(labels), "Image": config["Image"] as? String ?? ""] as Object
                result["State"] = (info["State"] as? Object)?.filter {
                    ["Status", "Running", "Paused", "Restarting", "ExitCode", "StartedAt", "FinishedAt"].contains($0.key)
                }
                result["Mounts"] = visible
                return try json(result)
            }
        } catch Failure.denied {
            return .init(status: "403 Forbidden", body: Data(#"{"message":"ChatOS project Docker is read-only. Use ps, inspect, top or cp from a project bind mount."}"#.utf8))
        } catch {
            return .init(status: "503 Unavailable", body: Data(#"{"message":"Local Docker query failed or exceeded its read limit."}"#.utf8))
        }
    }

    private func containers(query: [URLQueryItem]) throws -> [Object] {
        // Restrict filter keys before asking Docker. Label predicates on arbitrary
        // metadata could otherwise disclose hidden values through a match.
        var args = [URLQueryItem]()
        for item in query {
            if item.name == "all", ["1", "true"].contains(item.value) {
                args.append(.init(name: "all", value: "1"))
            } else if item.name == "filters", let value = item.value {
                guard let filters = try? JSONDecoder().decode([String: [String: Bool]].self, from: Data(value.utf8)),
                      filters.keys.allSatisfy({ ["label", "name", "id", "status"].contains($0) }),
                      filters["label"]?.keys.allSatisfy({ label in
                          Self.labelNames.contains(String(label.prefix { $0 != "=" }))
                      }) != false else { throw Failure.denied }
                args.append(.init(name: "filters", value: String(decoding: try JSONEncoder().encode(filters), as: UTF8.self)))
            } else { throw Failure.denied }
        }
        var url = URLComponents()
        url.path = "/containers/json"
        if !args.isEmpty { url.queryItems = args }
        guard let endpoint = url.string,
              let rows = try JSONSerialization.jsonObject(with: fetch(endpoint)) as? [Object] else { throw Failure.unavailable }
        return rows.map { row in
            let labels = row["Labels"] as? [String: String] ?? [:]
            var result = row.filter { ["Id", "Names", "Image", "ImageID", "Created", "State", "Status", "Ports"].contains($0.key) }
            result["Labels"] = Self.serviceLabels(labels)
            result["Mounts"] = belongsToProject(labels) ? (row["Mounts"] as? [Object] ?? []).compactMap(projectMount) : []
            return result
        }
    }

    private static let labelNames = ["com.docker.compose.project", "com.docker.compose.service",
                                     "com.docker.compose.container-number", "com.docker.compose.oneoff"]

    private static func serviceLabels(_ labels: [String: String]) -> [String: String] {
        labels.filter { labelNames.contains($0.key) }
    }

    private func belongsToProject(_ labels: [String: String]) -> Bool {
        guard let working = labels["com.docker.compose.project.working_dir"], projectPath(working) != nil,
              let files = labels["com.docker.compose.project.config_files"], !files.isEmpty else { return false }
        return files.split(separator: ",", omittingEmptySubsequences: false).allSatisfy { projectPath(String($0)) != nil }
    }

    func projectPath(_ path: String) -> String? {
        var local = path.hasPrefix("/host_mnt/") ? String(path.dropFirst("/host_mnt".count)) : path
        // Docker Desktop and macOS report different spellings of the system
        // aliases for temporary workspaces. Never follow a project symlink.
        if local.hasPrefix("/var/") || local.hasPrefix("/tmp/") { local = "/private" + local }
        guard local.hasPrefix("/"), !local.utf8.contains(0),
              local == root || local.hasPrefix(root + "/") else { return nil }
        let real = NativePluginSandboxProfile.canonicalPath(local)
        guard real == local else { return nil }
        return real
    }

    func projectMount(_ mount: Object) -> Object? {
        guard mount["Type"] as? String == "bind", let source = mount["Source"] as? String,
              let local = projectPath(source) else { return nil }
        var result = mount.filter { ["Type", "Destination", "RW", "Mode"].contains($0.key) }
        result["Source"] = local
        return result
    }

    func object(_ endpoint: String) throws -> Object {
        guard let value = try JSONSerialization.jsonObject(with: fetch(endpoint)) as? Object else { throw Failure.unavailable }
        return value
    }

    func json(_ value: Any) throws -> Response {
        .init(body: try JSONSerialization.data(withJSONObject: value))
    }
}
