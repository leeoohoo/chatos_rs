import Darwin
import Foundation
import CryptoKit

/// Compose parses the original files inside the project sandbox. Only a validated
/// inline model crosses the socket. The worker never receives the engine socket.
struct ProjectCompose: Sendable {
    typealias Object = [String: Any]
    let root: String
    let peers: [String]
    let cli: String
    let engine: String
    let writable: Bool
    var cleanup = ProjectDockerCleanup()

    static let binaries = ["/Applications/Docker.app/Contents/Resources/cli-plugins/docker-compose",
                           "/opt/homebrew/bin/docker-compose", "/usr/local/bin/docker-compose"]
    static var executable: String? {
        binaries.first { FileManager.default.isExecutableFile(atPath: $0) }.map(NativePluginSandboxProfile.canonicalPath)
    }

    struct Rejected: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private func local(_ path: String, under parent: String) -> Bool {
        parent != "/" && path.hasPrefix("/") && !path.utf8.contains(0)
            && (path == parent || path.hasPrefix(parent + "/"))
            && NativePluginSandboxProfile.canonicalPath(path) == path
    }

    static func rootKey(_ root: String) -> String {
        SHA256.hash(data: Data(root.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func managedName(root: String, name: String) -> String {
        "chatos-" + rootKey(root + "\n" + name) + "-" + name.prefix(32)
    }

    func checked(_ data: Data, target: String? = nil, api: ProjectDockerAPI? = nil,
                 rows: [Object] = [], existing: Bool = false, operation: String = "") throws -> (String, Data) {
        guard let model = try JSONSerialization.jsonObject(with: data) as? Object,
              let name = model["name"] as? String, name.wholeMatch(of: /^[a-z0-9][a-z0-9_-]{0,62}$/) != nil,
              let services = model["services"] as? [String: Object], (1...32).contains(services.count),
              Set(model.keys).isSubset(of: ["name","networks","services","volumes"]) else {
            throw Rejected("Use a local Compose project with services and project-owned networks/volumes.")
        }
        let project = target ?? Self.managedName(root: root, name: name)
        let marker = ["com.chatos.project-root": Self.rootKey(root)]
        var output: Object = ["name": project]
        var safe: [String: Object] = [:]
        for kind in ["networks","volumes"] {
            guard let items = model[kind] as? [String: Object] else { continue }
            var definitions: [String: Object] = [:]
            for (id, item) in items {
                guard id.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) != nil else {
                    throw Rejected("Invalid Compose resource identifier.")
                }
                if kind == "networks", item["external"] as? Bool == true {
                    guard api != nil, Set(item.keys).isSubset(of: ["name","external","ipam"]),
                          (item["ipam"] as? Object ?? [:]).isEmpty,
                          let external = item["name"] as? String,
                          external.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) != nil else {
                        throw Rejected("Use a selected project's existing local bridge by name.")
                    }
                    definitions[id] = ["external": true, "name": external]
                    continue
                }
                let driver = kind == "networks" ? "bridge" : "local"
                let fields: Set<String> = kind == "networks"
                    ? ["name","ipam","internal","driver","enable_ipv6","enable_ipv4","attachable"] : ["name","driver"]
                guard Set(item.keys).isSubset(of: fields),
                      (item["driver"] as? String ?? driver) == driver,
                      (item["name"] as? String ?? name + "_" + id) == name + "_" + id else {
                    throw Rejected("Use project-owned volumes and bridges, or an existing bridge of a selected project.")
                }
                var labels = marker
                if kind == "networks" { labels[ProjectDockerCleanup.creatorLabel] = cleanup.creator }
                definitions[id] = ["labels": labels]
                if let raw = item["ipam"] {
                    let ipam = try Self.bridgeIPAM(raw)
                    if !ipam.isEmpty { definitions[id]?["ipam"] = ipam }
                }
                for field in ["internal","enable_ipv6","enable_ipv4","attachable"] {
                    if let value = item[field] as? Bool { definitions[id]?[field] = value }
                }
            }
            output[kind] = definitions
        }
        try api?.checkResources(&output, project: project, existing: existing, rows: rows)
        let allowed: Set<String> = ["build","image","command","entrypoint","environment","expose","ports",
            "networks","volumes","working_dir","user","read_only","tmpfs","cap_drop","security_opt","healthcheck",
            "depends_on","restart","init","stop_grace_period","platform","mem_limit","cpus","pids_limit","shm_size",
            "hostname","extra_hosts","network_mode","pull_policy","logging"]
        for (id, var service) in services {
            // The in-scope CLI has already selected active profiles.
            service.removeValue(forKey: "profiles")
            let unsupported = Set(service.keys).subtracting(allowed)
            guard id.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) != nil, unsupported.isEmpty else {
                throw Rejected("Unsupported project Compose fields: " + unsupported.sorted().joined(separator: ", "))
            }
            // Local rotation settings are ordinary deployment options. A
            // remote logging driver would send application data off-device.
            if let logging = service["logging"] {
                guard let config = logging as? Object,
                      Set(config.keys).isSubset(of: ["driver","options"]),
                      let driver = config["driver"] as? String, ["local","json-file","none"].contains(driver),
                      let options = (config["options"] ?? [String: String]()) as? [String: String],
                      Set(options.keys).isSubset(of: ["max-size","max-file","compress","mode","max-buffer-size"])
                else { throw Rejected("Use local, json-file or none for project logging with local rotation options.") }
            }
            if let mode = service["network_mode"] {
                guard let mode = mode as? String, ["none","bridge","default"].contains(mode) else {
                    throw Rejected("Project Compose cannot join the host or another container’s network namespace.")
                }
            }
            if let pull = service["pull_policy"] {
                guard let pull = pull as? String, ["always","never","missing","if_not_present","build"].contains(pull) else {
                    throw Rejected("Use a supported Compose image pull policy.")
                }
            }
            var labels = marker
            labels["com.chatos.compose-owner"] = Self.managedName(root: root, name: project)
            if let build = service["build"] as? Object {
                guard Set(build.keys).isSubset(of: ["context","dockerfile","args","target","network","no_cache","pull"]),
                      let context = build["context"] as? String, local(context, under: root),
                      (build["network"] as? String).map({ ["default","none"].contains($0) }) ?? true,
                      let file = build["dockerfile"] as? String, !file.hasPrefix("/"),
                      local(context + "/" + file, under: context),
                      local(context + "/.dockerignore", under: context),
                      local(context + "/" + file + ".dockerignore", under: context) else {
                    throw Rejected("Use a local build context and a Dockerfile inside it, with default or no build network.")
                }
                var ownedBuild = build
                ownedBuild["labels"] = marker
                service["build"] = ownedBuild
                if let api {
                    let tag = service["image"] as? String ?? project + "-" + id + ":latest"
                    try api.checkBuildTag(tag, project: project, service: id, existing: existing)
                } else { service.removeValue(forKey: "image") }
            } else if service["build"] != nil || service["image"] as? String == nil {
                throw Rejected("Use an image or a project-local build.")
            }
            if let ports = service["ports"] {
                guard let bindings = ports as? [Object],
                      bindings.allSatisfy({ ($0["host_ip"] as? String) == "127.0.0.1" }) else {
                    throw Rejected("Publish ports on 127.0.0.1 only.")
                }
            }
            if let volumes = service["volumes"] {
                guard let mounts = volumes as? [Object] else { throw Rejected("Invalid volumes.") }
                var checked: [Object] = []
                for mount in mounts {
                    guard let type = mount["type"] as? String, let source = mount["source"] as? String,
                          let target = mount["target"] as? String, target.hasPrefix("/") else {
                        throw Rejected("Use project bind mounts or named volumes.")
                    }
                    var entry: Object = ["type": type, "source": source, "target": target, "read_only": mount["read_only"] as? Bool ?? false]
                    if type == "bind" {
                        var info = stat()
                        guard !source.utf8.contains(0), lstat(source, &info) == 0,
                              [S_IFREG,S_IFDIR].contains(info.st_mode & S_IFMT),
                              local(source, under: root) || (info.st_mode & S_IFMT == S_IFREG &&
                                mount["read_only"] as? Bool == true && peers.contains(where: { local(source, under: $0) }))
                        else { throw Rejected("Bind an existing project path. Other selected projects permit read-only regular files only.") }
                        entry["bind"] = ["create_host_path": false]
                    } else if type != "volume" || (output["volumes"] as? [String: Object])?[source] == nil {
                        throw Rejected("Use a volume defined by this project.")
                    }
                    checked.append(entry)
                }
                service["volumes"] = checked
            }
            if let options = service["security_opt"] {
                guard let values = options as? [String],
                      values.allSatisfy({ ["no-new-privileges:true","no-new-privileges"].contains($0) }) else {
                    throw Rejected("Only no-new-privileges is supported.")
                }
            }
            service["security_opt"] = ["no-new-privileges:true"]
            // Compose hashes service labels. Preserve the original creator on
            // subsequent up calls so a new task alone cannot cause a recreate.
            // An empty value overrides any inherited Dockerfile LABEL.
            let previous = rows.compactMap { $0["Labels"] as? [String: String] }.filter {
                $0["com.docker.compose.project"] == project && $0["com.docker.compose.service"] == id
            }
            let creatorKey = ProjectDockerCleanup.creatorLabel
            if let first = previous.first {
                let original = first[creatorKey] ?? ""
                labels[creatorKey] = previous.allSatisfy {
                    $0["com.chatos.project-root"] == labels["com.chatos.project-root"] &&
                    $0["com.chatos.compose-owner"] == labels["com.chatos.compose-owner"] &&
                    $0[creatorKey] == original
                } && original.wholeMatch(of: /^[a-f0-9]{16}$/) != nil ? original : ""
            } else {
                labels[creatorKey] = ["up","create"].contains(operation) ? cleanup.creator ?? "" : ""
            }
            service["labels"] = labels
            safe[id] = service
        }
        output["services"] = safe
        // The CLI interpolates the inline document a second time. Escape literal dollars.
        let json = try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys, .withoutEscapingSlashes])
        return (String(project), Data(String(decoding: json, as: UTF8.self).replacingOccurrences(of: "$", with: "$$").utf8))
    }
}
