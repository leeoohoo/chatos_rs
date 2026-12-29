import Foundation

extension ProjectCompose {
    // Compose config has resolved name, -p, COMPOSE_PROJECT_NAME and the
    // working directory. Preserve it for new stacks. Recognize older hashed
    // names only after checking the complete live membership.
    func stack(named name: String, rows: [Object], api: ProjectDockerAPI,
               model: Object = [:]) throws -> (String, [Object]) {
        guard name.wholeMatch(of: /^[a-z0-9][a-z0-9_-]*$/) != nil else { throw Rejected("Invalid project name.") }
        let managed = Self.managedName(root: root, name: name)
        var groups = [String: [Object]]()
        var outside = Set<String>()
        for row in rows {
            guard let labels = row["Labels"] as? [String: String],
                  let stack = labels["com.docker.compose.project"], stack == managed || stack == name else { continue }
            if row["Id"] is String, api.belongsToProject(labels) {
                groups[stack, default: []].append(row)
            } else { outside.insert(stack) }
        }
        guard groups.count <= 1 else { throw Rejected("Multiple matching Compose stacks. Select the exact stack by ID.") }
        // A normal down leaves named volumes behind. Recover the old stack
        // only from resources declared by this model and verified for this
        // root. Prefer an exact name, and data volumes over empty networks.
        if groups.isEmpty, !outside.contains(managed) {
            for kind in [ProjectDockerAPI.Resource.volume, .network] {
                guard let entries = model[kind.rawValue + "s"] as? [String: Object], !entries.isEmpty else { continue }
                let items = kind == .volume ? try api.volumes() : try api.networks()
                var matches = Set<String>()
                for item in items {
                    guard let labels = item["Labels"] as? [String: String],
                          let stack = labels["com.docker.compose.project"], stack == name || stack == managed,
                          let key = labels["com.docker.compose." + kind.rawValue], let entry = entries[key],
                          entry["external"] as? Bool != true,
                          (entry["name"] as? String ?? name + "_" + key) == name + "_" + key,
                          item["Name"] as? String == stack + "_" + key,
                          kind == .volume ? api.ownsVolume(item, rows: rows) : api.ownsBridge(item, rows: rows)
                    else { continue }
                    matches.insert(stack)
                }
                if matches.contains(name) { break }
                if matches.contains(managed) { return (managed, []) }
            }
        }
        let project = groups.keys.first ?? name
        guard !outside.contains(project) else { throw Rejected("That Compose name belongs to another project.") }
        return (project, groups[project] ?? [])
    }

    /// Resolve operations on an existing stack without reading a missing file
    /// or reconstructing any build, environment or host mount configuration.
    func existingModel(project: String, members: [Object]) throws -> Data {
        var services = [String: Object]()
        for member in members {
            if let service = (member["Labels"] as? [String: String])?["com.docker.compose.service"] {
                services[service] = ["image": "scratch"]
            }
        }
        guard !services.isEmpty else { throw Rejected("No existing containers for this project.") }
        return try JSONSerialization.data(withJSONObject: ["name":project,"services":services] as Object)
    }

    /// Only normalized CLI arguments reach this method. Establish ownership of
    /// the entire stack before narrowing the operation to particular services.
    func resolve(_ data: Data, args: [String], api: ProjectDockerAPI) throws -> (project: String, config: Data, directory: String) {
        guard let operation = args.first,
              let model = try JSONSerialization.jsonObject(with: data) as? Object,
              let name = model["name"] as? String, name.wholeMatch(of: /^[a-z0-9][a-z0-9_-]*$/) != nil,
              let services = model["services"] as? [String: Object], !services.isEmpty,
              services.keys.allSatisfy({ $0.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) != nil })
        else { throw Rejected("Invalid Compose project or service name.") }
        let deploy = ["build","pull","create","up","run","scale"].contains(operation)
        let modifying = deploy || ["start","stop","restart","pause","unpause","kill"].contains(operation)
        let rows = try api.inventory()
        let (project, members) = try stack(named: name, rows: rows, api: api, model: model)
        // Older ChatOS versions always wrote the project root. Prefer the
        // original Compose directory while native members still attest it.
        let labels = members.compactMap { $0["Labels"] as? [String: String] }
        let native = labels.filter { $0["com.docker.compose.project.config_files"] != "-" }
        let directories = Set((native.isEmpty ? labels : native).compactMap {
            $0["com.docker.compose.project.working_dir"].flatMap(api.projectPath)
        })
        let directory = directories.count == 1 ? (directories.first ?? root) : root
        var selected = services
        if modifying {
            guard (writable && api.writable) || Self.preview(args) else { throw Rejected("This task needs project_write to change services.") }
            if !deploy && members.isEmpty {
                throw Rejected("No existing services for this project. Check docker ps -a before creating a stack.")
            }
            let flags = args.dropFirst().prefix { $0 != "--" }
            // For run, only the token immediately following -- is a service.
            let targets: [String]
            switch operation {
            case "run": targets = Array(args.drop(while: { $0 != "--" }).dropFirst().prefix(1))
            case "scale": targets = flags.filter { !$0.hasPrefix("-") }.map { String($0.prefix { $0 != "=" }) }
            default: targets = flags.filter { !$0.hasPrefix("-") }
            }
            let scoped = !targets.isEmpty
            if scoped {
                selected = try select(services, targets: targets,
                                      dependencies: operation == "pull" ? flags.contains("--include-deps") :
                                        (operation == "build" ? flags.contains("--with-dependencies") : !flags.contains("--no-deps")))
            }
            if operation == "pull" {
                var images: [String: Object] = [:]
                for (key, service) in selected {
                    if flags.contains("--ignore-buildable"), service["build"] != nil { continue }
                    guard let image = service["image"] as? String, !image.isEmpty else { continue }
                    images[key] = service.filter { ["image","platform","pull_policy"].contains($0.key) }
                }
                let input = try JSONSerialization.data(withJSONObject: ["name": project, "services": images] as Object)
                return (project, input, directory)
            }
            if operation == "build" {
                // Building an image does not start a container. Drop runtime
                // paths, networks, hooks and credentials before host validation.
                let builds = selected.mapValues { service in
                    service.filter { ["image","build","platform","pull_policy"].contains($0.key) }
                }
                let input = try JSONSerialization.data(withJSONObject: ["name": name, "services": builds] as Object)
                let (_, config) = try checked(input, target: project, api: api, rows: rows,
                                              existing: !members.isEmpty, operation: operation)
                return (project, config, directory)
            }
            for row in members {
                guard let id = row["Id"] as? String,
                      let service = (row["Labels"] as? [String: String])?["com.docker.compose.service"] else {
                    throw Rejected("Missing Compose member metadata.")
                }
                if !scoped || selected[service] != nil {
                    try api.validateContainer(api.inspectContainer(id), retiring: ["stop","kill"].contains(operation))
                }
            }
            if deploy {
                // A consuming service may extend a build definition owned by a
                // different service. Never send the build if reusing its image.
                if !flags.contains("--build") {
                    for (id, service) in selected where service["build"] != nil {
                        let image = service["image"] as? String ?? project + "-" + id
                        let noBuild = flags.contains("--no-build")
                        let localOnly = flags.contains("--pull=never") || service["pull_policy"] as? String == "never"
                        if try noBuild || (localOnly && !api.localImages(tagged: image).isEmpty) {
                            selected[id]?["image"] = image
                            selected[id]?.removeValue(forKey: "build")
                        }
                    }
                }
                let input: Data
                if scoped {
                    input = try deployment(model, name: name, services: selected)
                } else {
                    var full = model
                    full["services"] = selected
                    input = try JSONSerialization.data(withJSONObject: full)
                }
                let (_, config) = try checked(input, target: project, api: api, rows: rows, existing: !members.isEmpty,
                                              operation: operation)
                return (project, config, directory)
            }
        }
        // Existing-service operations must not forward build inputs, lifecycle
        // hooks, environment or bind paths from an untrusted project file.
        var projection: [String: Object] = [:]
        for (service, spec) in selected {
            var entry: Object = ["image": "scratch"]
            if let depends = spec["depends_on"] as? [String: Object] {
                let local = depends.keys.filter { selected[$0] != nil }
                if !local.isEmpty { entry["depends_on"] = local.sorted() }
            }
            projection[service] = entry
        }
        let config = try JSONSerialization.data(withJSONObject: ["name": project, "services": projection] as Object)
        return (project, config, directory)
    }

    private func select(_ services: [String: Object], targets: [String], dependencies: Bool) throws -> [String: Object] {
        var pending = targets
        var result: [String: Object] = [:]
        while let key = pending.popLast() {
            if result[key] != nil { continue }
            guard var spec = services[key] else { throw Rejected("Unknown Compose service: \(key.prefix(64))") }
            if dependencies {
                if let deps = spec["depends_on"] as? [String: Object] {
                    pending += deps.compactMap { name, settings in
                        services[name] != nil || settings["required"] as? Bool != false ? name : nil
                    }
                } else if let deps = spec["depends_on"] as? [String] { pending += deps }
            } else { spec.removeValue(forKey: "depends_on") }
            result[key] = spec
        }
        return result
    }

    /// Compose config has already resolved paths and expanded short syntax.
    /// Keep only definitions used by the selected services and their dependencies.
    private func deployment(_ model: Object, name: String, services: [String: Object]) throws -> Data {
        var networks = Set<String>(), volumes = Set<String>()
        for service in services.values {
            if let attached = service["networks"] as? Object { networks.formUnion(attached.keys) }
            else if let attached = service["networks"] as? [String] { networks.formUnion(attached) }
            else if service["network_mode"] == nil { networks.insert("default") }
            for mount in service["volumes"] as? [Object] ?? [] where mount["type"] as? String == "volume" {
                if let source = mount["source"] as? String { volumes.insert(source) }
            }
        }
        var result: Object = ["name": name, "services": services]
        for (key, names) in [("networks", networks), ("volumes", volumes)] {
            let definitions = (model[key] as? [String: Object] ?? [:]).filter { names.contains($0.key) }
            if !definitions.isEmpty { result[key] = definitions }
        }
        return try JSONSerialization.data(withJSONObject: result)
    }
}
