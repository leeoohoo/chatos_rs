import Foundation

/// A scoped adapter for the standard Docker CLI. Only reconstructed requests reach the engine.
/// Service discovery is local to this Mac. Files and processes remain project scoped.
struct ProjectDockerAPI: Sendable {
    typealias Object = [String: Any]
    struct Response {
        var status = "200 OK"
        var body: Data
        var contentType = "application/json"
        var apiVersion: String?
        var stream: String?
        var eventStream: String?
        var upload: String?
    }
    enum Failure: Error { case denied, unavailable, missingContainer, rejected(String) }
    let root: String
    var ownershipDirectory: URL?
    let fetch: @Sendable (String) throws -> Data
    let writable: Bool
    let peers: [String]
    let post: @Sendable (String) throws -> Int

    init(project: URL, writable: Bool = false, peers: [String] = [],
         post: @escaping @Sendable (String) throws -> Int = { _ in throw Failure.denied },
         fetch: @escaping @Sendable (String) throws -> Data) {
        root = NativePluginSandboxProfile.canonicalPath(project.path)
        self.writable = writable
        self.peers = peers
        self.post = post
        self.fetch = fetch
    }

    init(project: URL, engine: String, writable: Bool = false, peers: [String] = []) {
        self.init(project: project, writable: writable, peers: peers, post: { path in
            let status = try Self.request(engine, path, write: true)
            guard let code = Int(String(decoding: status, as: UTF8.self)) else { throw Failure.unavailable }
            return code
        }, fetch: { path in try Self.request(engine, path, write: false) })
        ownershipDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("ChatOSSwift/NativeConnector/DockerOwnership", isDirectory: true)
    }

    private static func request(_ engine: String, _ path: String, write: Bool) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        let options = write ? ["--request", "POST", "--output", "/dev/null", "--write-out", "%{http_code}"] : ["--fail"]
        process.arguments = ["-q", "--silent", "--globoff", "--noproxy", "*",
                             "--max-time", write ? "0" : "8", "--max-filesize", "17825792",
                             "--unix-socket", engine] + options + ["http://localhost" + path]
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

    func respond(method: String, target: String, projectOnly: Bool = false) -> Response {
        do {
            guard root != "/", target.hasPrefix("/"),
                  !target.hasPrefix("//"), let url = URLComponents(string: target),
                  url.host == nil, url.fragment == nil else { throw Failure.denied }
            var parts = url.percentEncodedPath.split(separator: "/").map(String.init)
            if parts.first?.wholeMatch(of: /^v[0-9]+\.[0-9]+$/) != nil { parts.removeFirst() }
            if method == "PUT", parts.count == 3, parts[0] == "containers", parts[2] == "archive" {
                return try uploadArchive(to: parts[1], query: url.queryItems ?? [])
            }
            if method == "POST" { return try lifecycle(parts, query: url.queryItems ?? []) }
            guard method == "GET" || method == "HEAD" else {
                throw Failure.rejected("Use the project docker CLI for supported service operations.")
            }
            if let response = try diagnostics(parts, query: url.queryItems ?? []) { return response }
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
                return try json(containers(query: url.queryItems ?? [], projectOnly: projectOnly))
            }
            // docker inspect probes containers first, even for sha256: IDs,
            // tagged images and namespaced references. These cannot name a
            // container. Only the read probe should fall through to images.
            if method == "GET", parts.count >= 3, parts.first == "containers", parts.last == "json",
               let ref = parts.dropFirst().dropLast().joined(separator: "/").removingPercentEncoding,
               (ref.contains(":") || ref.contains("/")), Self.isRegistryReference(ref) {
                throw Failure.missingContainer
            }
            guard parts.count == 3, parts[0] == "containers", ["json", "top", "archive", "logs", "stats"].contains(parts[2])
            else { throw Failure.rejected("Unsupported Docker API operation in this project terminal.") }
            let (id, info, labels) = try resolveContainer(parts[1])
            let inProject = belongsToProject(labels)
            let mounts = inProject ? (info["Mounts"] as? [Object] ?? []) : []
            let visible = mounts.compactMap(projectMount)
            switch parts[2] {
            case "stats":
                guard inProject else { throw Failure.denied }
                let options = url.queryItems ?? []
                guard options.allSatisfy({ ["stream","one-shot"].contains($0.name) &&
                    ["true","false","1","0"].contains($0.value) }) else { throw Failure.denied }
                return .init(body: Data(), stream: try endpoint("/containers/\(id)/stats", options))
            case "logs":
                guard inProject else { throw Failure.rejected("Container logs belong to a different project.") }
                return try logs(id: id, query: url.queryItems ?? [])
            case "archive":
                guard inProject, let path = url.queryItems?.first(where: { $0.name == "path" })?.value else { throw Failure.denied }
                return try archive((id, info, labels), path: path, mounts: mounts)
            case "top":
                guard inProject else { throw Failure.denied }
                return try top(id: id, mounts: visible)
            default:
                return try inspectService((id, info, labels), mounts: visible)
            }
        } catch Failure.missingContainer {
            // Generic docker inspect only probes the image endpoint after a
            // real 404. Ambiguous and unauthorized references must still fail.
            return Self.error("No such container.", status: "404 Not Found")
        } catch Failure.rejected(let reason) {
            return Self.error(reason)
        } catch Failure.denied {
            return Self.error("Docker request outside the project scope or unsupported query parameters.")
        } catch {
            return Self.error("Local Docker did not return a valid response within the request limits.", status: "503 Unavailable")
        }
    }

    static func error(_ message: String, status: String = "403 Forbidden") -> Response {
        .init(status: status, body: (try? JSONEncoder().encode(["message": message])) ?? Data())
    }

    private func containers(query: [URLQueryItem], projectOnly: Bool) throws -> [Object] {
        // Restrict filter keys before asking Docker. Label predicates on arbitrary
        // metadata could otherwise disclose hidden values through a match.
        var args = [URLQueryItem]()
        var filterVolumes = false, filterSelected = false, composeList = false
        // Public list fields may be filtered directly. Restrict filters on
        // service details to the same scope as the corresponding inspect data.
        let publicFilters: Set<String> = ["label","name","id","status","publish","expose","ancestor","before","since","exited"]
        let selectedFilters: Set<String> = ["network","health"]
        let supported = publicFilters.union(selectedFilters).union(["volume"])
        let scoped = try scopedLabelQuery(query)
        var localLimit: Int?
        for item in scoped.items {
            if item.name == "all", ["1", "true"].contains(item.value) {
                args.append(.init(name: "all", value: "1"))
            } else if item.name == "limit", let value = item.value, let limit = UInt(value) {
                // Docker applies --last after filtering. A newer container
                // outside this build must not hide a matching older one.
                if scoped.labels.isEmpty {
                    args.append(.init(name: "limit", value: String(limit)))
                } else if limit > 0 {
                    localLimit = Int(clamping: limit)
                }
            } else if item.name == "filters", let value = item.value {
                guard let filters = try? JSONDecoder().decode([String: [String: Bool]].self, from: Data(value.utf8)),
                      Set(filters.keys).isSubset(of: supported),
                      ["network", "volume"].allSatisfy({ key in
                          (filters[key] ?? [:]).keys.allSatisfy {
                              $0.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) != nil
                          }
                      }),
                      filters["label"]?.keys.allSatisfy({ label in
                          label == "com.docker.compose.config-hash" || Self.labelNames.contains(String(label.prefix { $0 != "=" }))
                      }) != false else { throw Failure.denied }
                if let labels = filters["label"] {
                    composeList = composeList || labels["com.docker.compose.project"] == true ||
                        labels["com.docker.compose.config-hash"] == true
                }
                filterVolumes = filterVolumes || filters["volume"] != nil
                filterSelected = filterSelected || !selectedFilters.isDisjoint(with: filters.keys)
                args.append(.init(name: "filters", value: String(decoding: try JSONEncoder().encode(filters), as: UTF8.self)))
            } else { throw Failure.denied }
        }
        // Docker's positive limit implicitly includes stopped containers.
        // Preserve that behavior when limiting after project filtering.
        if localLimit != nil, !args.contains(where: { $0.name == "all" }) {
            args.append(.init(name: "all", value: "1"))
        }
        var url = URLComponents()
        url.path = "/containers/json"
        if !args.isEmpty { url.queryItems = args }
        guard let endpoint = url.string,
              let rows = try JSONSerialization.jsonObject(with: fetch(endpoint)) as? [Object] else { throw Failure.unavailable }
        let visible = rows.compactMap { row -> Object? in
            let labels = row["Labels"] as? [String: String] ?? [:]
            let directory = composeDirectory(labels)
            let owned = directory != nil
            if !scoped.labels.isEmpty && (!owned || !matchesProjectLabels(scoped.labels, labels: labels)) { return nil }
            // Do not let resource predicates reveal other projects' attachments.
            if (projectOnly || composeList || filterVolumes) && !owned { return nil }
            let selected = owned || selectedOwner(labels)
            if filterSelected && !selected { return nil }
            var result = row.filter { ["Id", "Names", "Image", "ImageID", "Created", "State", "Status", "Ports"].contains($0.key) }
            if selected, let settings = row["NetworkSettings"] as? Object,
               let attached = settings["Networks"] as? [String: Object] {
                result["NetworkSettings"] = ["Networks": attached.mapValues { endpoint in
                    endpoint.filter { $0.key == "NetworkID" }
                }]
            }
            var tags = Self.serviceLabels(labels, directory: directory)
            if owned { tags.merge(projectLabels(labels)) { existing, _ in existing } }
            if (projectOnly || composeList), owned, labels["com.docker.compose.project"]?.isEmpty == false {
                tags["com.docker.compose.project.config_files"] = "-"
            }
            result["Labels"] = tags
            result["Mounts"] = owned ? (row["Mounts"] as? [Object] ?? []).compactMap {
                projectMount($0) ?? Self.volumeMount($0)
            } : []
            return result
        }
        if let localLimit { return Array(visible.prefix(localLimit)) }
        return visible
    }

    private static let labelNames = ["com.docker.compose.project", "com.docker.compose.service",
                                     "com.docker.compose.container-number", "com.docker.compose.oneoff"]

    static func serviceLabels(_ labels: [String: String], directory: String? = nil) -> [String: String] {
        var visible = labels.filter { labelNames.contains($0.key) }
        visible["com.docker.compose.project.working_dir"] = directory
        return visible
    }

    func belongsToProject(_ labels: [String: String]) -> Bool {
        composeDirectory(labels) != nil
    }

    /// Only return a canonical in-project path after checking the entire
    /// Compose identity. A read-only task can verify it without service control.
    func composeDirectory(_ labels: [String: String]) -> String? {
        guard root != "/" else { return nil }
        let key = ProjectCompose.rootKey(root)
        if let marker = labels["com.chatos.project-root"], marker != key { return nil }
        if let owner = labels["com.chatos.run-owner"], !owner.isEmpty {
            guard owner == key, labels["com.chatos.project-root"] == key,
                  (labels["com.docker.compose.project"] ?? "").isEmpty else { return nil }
            return root
        }
        if let owner = labels["com.chatos.compose-owner"],
           owner != ProjectCompose.managedName(root: root, name: labels["com.docker.compose.project"] ?? "") { return nil }
        guard let working = labels["com.docker.compose.project.working_dir"], let directory = projectPath(working),
              let files = labels["com.docker.compose.project.config_files"], !files.isEmpty else { return nil }
        // ProjectCompose supplies the validated model via stdin. Docker records
        // "-" for this case, including for projects created by earlier versions.
        // compose run also starts regular dependencies from a temporary
        // model. Verify the owner, root and working directory for both.
        let temporaryModel = files.wholeMatch(of: /^.*\/chatos-run-[a-fA-F0-9-]{36}\/compose\.json$/) != nil
        if files == "-" || ((temporaryModel || labels["com.docker.compose.oneoff"]?.lowercased() == "true") &&
                            labels["com.chatos.compose-owner"] != nil && labels["com.chatos.project-root"] == key) {
            guard let name = labels["com.docker.compose.project"],
                  !name.isEmpty else { return nil }
            if labels["com.chatos.compose-owner"] == ProjectCompose.managedName(root: root, name: name),
               labels["com.chatos.project-root"] == ProjectCompose.rootKey(root) { return directory }
            guard directory == root,
                  let match = name.wholeMatch(of: /^chatos-[0-9a-f]{16}-([a-z0-9][a-z0-9_-]{0,31})$/),
                  name == ProjectCompose.managedName(root: root, name: String(match.1)) ||
                  (match.1.count == 32 && labels["com.chatos.project-root"] == ProjectCompose.rootKey(root)) else { return nil }
            return directory
        }
        guard files.split(separator: ",", omittingEmptySubsequences: false)
            .allSatisfy({ projectPath(String($0)) != nil }) else { return nil }
        return directory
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
        .init(body: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]))
    }
}
