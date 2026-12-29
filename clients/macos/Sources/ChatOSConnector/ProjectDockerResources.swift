import Foundation

extension ProjectDockerAPI {
    /// Peer projects can attest an existing bridge, never grant container control.
    func selectedOwner(_ labels: [String: String]) -> Bool {
        if belongsToProject(labels) { return true }
        return peers.contains { path in
            path != "/" && ProjectDockerAPI(project: URL(fileURLWithPath: path), fetch: fetch).belongsToProject(labels)
        }
    }

    func networks() throws -> [Object] {
        guard let items = try JSONSerialization.jsonObject(with: fetch("/networks")) as? [Object] else {
            throw Failure.unavailable
        }
        return items
    }

    func volumes() throws -> [Object] {
        try object("/volumes")["Volumes"] as? [Object] ?? []
    }

    static func safeVolume(_ volume: Object) -> Bool {
        volume["Driver"] as? String == "local" && volume["Scope"] as? String == "local"
            && (volume["Options"] as? Object ?? [:]).isEmpty
    }

    static func safeBridge(_ network: Object) -> Bool {
        network["Driver"] as? String == "bridge" && network["Scope"] as? String == "local"
            && network["Ingress"] as? Bool != true && network["ConfigOnly"] as? Bool != true
            && !["host", "bridge", "none"].contains(network["Name"] as? String ?? "")
    }

    func managedBridge(_ network: Object) -> Bool {
        guard Self.safeBridge(network), let labels = network["Labels"] as? [String: String],
              labels["com.chatos.project-root"] == ProjectCompose.rootKey(root),
              let project = labels["com.docker.compose.project"], !project.isEmpty,
              let key = labels["com.docker.compose.network"], !key.isEmpty else { return false }
        return network["Name"] as? String == project + "_" + key
    }

    func selectedBridge(_ network: Object, rows: [Object]) -> Bool {
        if ownsBridge(network, rows: rows) { return true }
        guard Self.safeBridge(network), let name = network["Name"] as? String,
              let id = network["Id"] as? String, id.wholeMatch(of: /^[a-f0-9]{64}$/) != nil,
              let labels = network["Labels"] as? [String: String],
              let owner = labels["com.docker.compose.project"], !owner.isEmpty,
              labels["com.docker.compose.network"]?.isEmpty == false else { return false }
        let members = rows.filter { ($0["Labels"] as? [String: String])?["com.docker.compose.project"] == owner }
        guard members.allSatisfy({ selectedOwner($0["Labels"] as? [String: String] ?? [:]) }) else { return false }
        // Owned bridges are still identifiable between detach and rollback.
        return managedBridge(network) || members.contains { row in
            let settings = row["NetworkSettings"] as? Object
            let endpoints = settings?["Networks"] as? [String: Object]
            return endpoints?[name]?["NetworkID"] as? String == id
        }
    }

    // Untrusted Compose input cannot turn an existing local-driver bind or
    // a coincidentally matching name into a host mount or a foreign network.
    func checkResources(_ model: inout Object, project: String, existing: Bool, rows: [Object]) throws {
        for kind in ["networks", "volumes"] {
            guard var definitions = model[kind] as? [String: Object], !definitions.isEmpty else { continue }
            let isNetwork = kind == "networks"
            let list = isNetwork ? try networks() : try volumes()
            for (key, entry) in definitions {
                let external = entry["external"] as? Bool == true
                let name = entry["name"] as? String ?? project + "_" + key
                let matches = list.filter { $0["Name"] as? String == name }
                if !external && matches.isEmpty { continue }
                guard matches.count == 1, let item = matches.first else {
                    throw Failure.rejected("Missing or ambiguous Docker resource: \(name.prefix(128)).")
                }
                if external {
                    guard isNetwork ? selectedBridge(item, rows: rows) : ownsVolume(item, rows: rows) else {
                        throw Failure.rejected("Use a verified project volume or a local bridge owned by a selected project.")
                    }
                    continue
                }
                let labels = item["Labels"] as? [String: String] ?? [:]
                let keyLabel = isNetwork ? "com.docker.compose.network" : "com.docker.compose.volume"
                guard labels["com.docker.compose.project"] == project, labels[keyLabel] == key,
                      labels["com.chatos.project-root"].map({ $0 == ProjectCompose.rootKey(root) }) != false,
                      existing || owns(isNetwork ? .network : .volume, item, rows: rows),
                      isNetwork ? Self.safeBridge(item) : Self.safeVolume(item) else {
                    throw Failure.rejected("Cannot reuse an unverified Docker resource: \(name.prefix(128)).")
                }
                // A changed Compose config hash can otherwise cause Compose to
                // stop a service and try to replace a shared network or volume.
                if isNetwork, (item["Internal"] as? Bool ?? false) != (entry["internal"] as? Bool ?? false) {
                    throw Failure.rejected("The existing network has a different isolation setting. Use a distinct project network instead of replacing it.")
                }
                definitions[key] = ["external": true, "name": name]
            }
            model[kind] = definitions
        }
    }

    // Use one identity for build, inspect, receipt tracking and removal.
    // Keep the actual engine tag for removal so sibling tags survive.
    static func canonicalImage(_ value: String) -> String {
        var tag = value.split(separator: "/").last?.contains(":") == true ? value : value + ":latest"
        for prefix in ["index.docker.io/", "docker.io/"] where tag.hasPrefix(prefix) {
            tag.removeFirst(prefix.count)
            break
        }
        if tag.hasPrefix("library/"), tag.filter({ $0 == "/" }).count == 1 {
            tag.removeFirst("library/".count)
        }
        return tag
    }

    static func imageReference(_ ref: String, in item: Object) -> String? {
        guard !ref.isEmpty, let id = item["Id"] as? String else { return nil }
        let tags = (item["RepoTags"] as? [String] ?? []) + (item["RepoDigests"] as? [String] ?? [])
        let expected = canonicalImage(ref)
        if let tag = tags.first(where: { canonicalImage($0) == expected }) { return tag }
        return id == ref || String(id.dropFirst("sha256:".count)).hasPrefix(ref) ? id : nil
    }

    func localImages(tagged image: String) throws -> [Object] {
        let expected = Self.canonicalImage(image)
        return try images().filter { image in
            (image["RepoTags"] as? [String] ?? []).contains { Self.canonicalImage($0) == expected }
        }
    }

    func checkBuildTag(_ tag: String, project: String? = nil, service: String? = nil, existing: Bool = false) throws {
        let tag = tag.split(separator: "/").last?.contains(":") == true ? tag : tag + ":latest"
        guard tag.wholeMatch(of: /^(?:[a-z0-9][a-z0-9_.-]*(?::[0-9]+)?\/)*[a-z0-9][a-z0-9_.-]*:[a-zA-Z0-9_][a-zA-Z0-9_.-]*$/) != nil else {
            throw Failure.rejected("Use a local image name for a project build.")
        }
        for image in try localImages(tagged: tag) {
            let labels = image["Labels"] as? [String: String] ?? [:]
            guard labels["com.docker.compose.project"] == project,
                  labels["com.docker.compose.service"] == service,
                  labels["com.chatos.project-root"].map({ $0 == ProjectCompose.rootKey(root) }) ?? existing else {
                throw Failure.rejected("The build tag already belongs to another image. Choose a project-local tag.")
            }
        }
    }
}
