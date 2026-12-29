import Darwin
import Foundation
import CryptoKit
import Network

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

    static func validateLabel(_ key: String) throws {
        guard !key.isEmpty, key == key.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.lowercased().hasPrefix("com.chatos."), !key.lowercased().hasPrefix("com.docker."),
              !key.contains("="), !key.utf8.contains(0) else {
            throw Rejected("Docker and ChatOS ownership labels are reserved.")
        }
    }

    private func userLabels(_ raw: Any?) throws -> [String: String] {
        guard let raw else { return [:] }
        guard let labels = raw as? [String: String] else { throw Rejected("Invalid Compose labels.") }
        for key in labels.keys { try Self.validateLabel(key) }
        return labels
    }

    func checked(_ data: Data, target: String? = nil, api: ProjectDockerAPI? = nil,
                 rows: [Object] = [], existing: Bool = false, operation: String = "") throws -> (String, Data) {
        guard let model = try JSONSerialization.jsonObject(with: data) as? Object,
              let name = model["name"] as? String, name.wholeMatch(of: /^[a-z0-9][a-z0-9_-]*$/) != nil,
              let services = model["services"] as? [String: Object], !services.isEmpty,
              Set(model.keys).isSubset(of: ["name","networks","services","volumes"]) else {
            throw Rejected("Use a local Compose project with services and project-owned networks/volumes.")
        }
        let project = target ?? name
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
                let resourceName = item["name"] as? String ?? name + "_" + id
                guard Set(item.keys).isSubset(of: fields.union(["labels"])),
                      (item["driver"] as? String ?? driver) == driver,
                      resourceName.wholeMatch(of: /^[a-zA-Z0-9][a-zA-Z0-9_.-]*$/) != nil,
                      kind == "volumes" || resourceName == name + "_" + id else {
                    throw Rejected("Use project-owned volumes and bridges, or an existing bridge of a selected project.")
                }
                var labels = try userLabels(item["labels"]).merging(marker) { _, value in value }
                if kind == "networks" { labels[ProjectDockerCleanup.creatorLabel] = cleanup.creator }
                definitions[id] = ["labels": labels]
                if resourceName != name + "_" + id { definitions[id]?["name"] = resourceName }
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
            "hostname","extra_hosts","network_mode","pull_policy","logging","container_name","labels","deploy",
            "domainname","dns","dns_opt","dns_search","group_add","mac_address","stop_signal","stdin_open","tty",
            "ulimits","mem_reservation","mem_swappiness","memswap_limit","cpu_count","cpu_percent","cpu_period",
            "cpu_quota","cpu_shares","cpuset","oom_score_adj","scale","annotations"]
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
            if let raw = service["deploy"] {
                guard let deploy = raw as? Object,
                      Set(deploy.keys).isSubset(of: ["mode","replicas","resources","restart_policy","labels",
                                                     "placement","update_config","rollback_config","endpoint_mode"]) else {
                    throw Rejected("Invalid Compose deployment configuration.")
                }
                _ = try userLabels(deploy["labels"])
                if let raw = deploy["resources"] {
                    guard let resources = raw as? [String: Object],
                          Set(resources.keys).isSubset(of: ["limits","reservations"]),
                          resources.values.allSatisfy({ Set($0.keys).isSubset(of: ["cpus","memory","pids"]) }) else {
                        throw Rejected("Host devices cannot be requested through deploy.resources.")
                    }
                }
            }
            if let raw = service["container_name"] {
                guard let name = raw as? String, name.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) != nil,
                      rows.allSatisfy({ row in
                          guard (row["Names"] as? [String])?.contains("/" + name) == true else { return true }
                          let tags = row["Labels"] as? [String: String] ?? [:]
                          return tags["com.docker.compose.project"] == project && tags["com.docker.compose.service"] == id
                              && api?.belongsToProject(tags) == true
                      }) else { throw Rejected("Invalid container name or name already used by another service.") }
            }
            var labels = try userLabels(service["labels"]).merging(marker) { _, value in value }
            labels["com.chatos.compose-owner"] = Self.managedName(root: root, name: project)
            if let build = service["build"] as? Object {
                guard Set(build.keys).isSubset(of: ["context","dockerfile","args","target","network","no_cache","pull","labels"]),
                      let context = build["context"] as? String, local(context, under: root),
                      (build["network"] as? String).map({ ["default","none"].contains($0) }) ?? true,
                      let file = build["dockerfile"] as? String, !file.hasPrefix("/"),
                      local(context + "/" + file, under: context),
                      local(context + "/.dockerignore", under: context),
                      local(context + "/" + file + ".dockerignore", under: context) else {
                    throw Rejected("Use a local build context and a Dockerfile inside it, with default or no build network.")
                }
                var ownedBuild = build
                ownedBuild["labels"] = try userLabels(build["labels"]).merging(marker) { _, value in value }
                service["build"] = ownedBuild
                if let api {
                    let tag = service["image"] as? String ?? project + "-" + id + ":latest"
                    try api.checkBuildTag(tag, project: project, service: id, existing: existing)
                } else { service.removeValue(forKey: "image") }
            } else if service["build"] != nil || service["image"] as? String == nil {
                throw Rejected("Use an image or a project-local build.")
            }
            if let ports = service["ports"] {
                guard var bindings = ports as? [Object] else { throw Rejected("Invalid published ports.") }
                for i in bindings.indices {
                    let address = bindings[i]["host_ip"] as? String ?? ""
                    if address.isEmpty { bindings[i]["host_ip"] = "127.0.0.1" }
                    else if IPv4Address(address) == nil && IPv6Address(address) == nil {
                        throw Rejected("Invalid published port address.")
                    }
                }
                service["ports"] = bindings
            }
            if let volumes = service["volumes"] {
                guard let mounts = volumes as? [Object] else { throw Rejected("Invalid volumes.") }
                var checked: [Object] = []
                for mount in mounts {
                    guard let type = mount["type"] as? String,
                          let target = mount["target"] as? String, target.hasPrefix("/") else {
                        throw Rejected("Use project bind mounts or named volumes.")
                    }
                    var entry: Object = ["type": type, "target": target, "read_only": mount["read_only"] as? Bool ?? false]
                    if type == "volume", mount["source"] == nil {
                        checked.append(entry)
                        continue
                    }
                    guard let source = mount["source"] as? String else { throw Rejected("Missing mount source.") }
                    entry["source"] = source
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
