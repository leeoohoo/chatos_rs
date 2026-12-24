import Foundation

extension ProjectCompose {
    /// Resolve an existing Compose name only when the engine identifies every
    /// member as local to this project. Explicit names are kept when unambiguous.
    func resolve(_ data: Data, operation: String, api: ProjectDockerAPI, explicitName: Bool = false) throws -> (String, Data) {
        guard let model = try JSONSerialization.jsonObject(with: data) as? Object,
              let name = model["name"] as? String, name.wholeMatch(of: /^[a-z0-9][a-z0-9_-]{0,62}$/) != nil,
              let services = model["services"] as? [String: Object], !services.isEmpty,
              services.keys.allSatisfy({ $0.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) != nil })
        else { throw Rejected("Invalid Compose project or service name.") }
        let managed = Self.managedName(root: root, name: name)
        let deploy = ["build","create","up","run"].contains(operation)
        let modifying = deploy || ["start","stop","restart"].contains(operation)
        let rows = try api.inventory()
        var groups: [String: [String]] = [:]
        var outside = Set<String>()
        for row in rows {
            guard let labels = row["Labels"] as? [String: String],
                  let stack = labels["com.docker.compose.project"], stack == managed || stack == name else { continue }
            if let id = row["Id"] as? String, api.belongsToProject(labels) {
                groups[stack, default: []].append(id)
            } else { outside.insert(stack) }
        }
        guard !outside.contains(managed), groups.keys.allSatisfy({ !outside.contains($0) }) else {
            throw Rejected("Compose project name also belongs to containers outside this project.")
        }
        guard groups.count <= 1 else {
            throw Rejected("Multiple matching Compose stacks. Select a container by ID with docker ps -a.")
        }
        let project = groups.keys.first ?? (explicitName ? name : managed)
        guard !outside.contains(project) else { throw Rejected("That Compose name belongs to another project.") }
        if modifying {
            guard writable && api.writable else { throw Rejected("This task needs project_write to change services.") }
            if deploy {
                for id in groups[project] ?? [] { try api.authorizeLifecycle(api.inspectContainer(id)) }
                return try checked(data, target: project, api: api, rows: rows, existing: groups[project] != nil,
                                   staging: operation == "create")
            }
            guard let members = groups[project], !members.isEmpty else {
                throw Rejected("No existing services for this project. Check docker ps -a before creating a stack.")
            }
            for id in members { try api.authorizeLifecycle(api.inspectContainer(id)) }
        }
        // Existing-service operations must not forward build inputs, lifecycle
        // hooks, environment or bind paths from an untrusted project file.
        var projection: [String: Object] = [:]
        for (service, spec) in services {
            var entry: Object = ["image": "scratch"]
            if let depends = spec["depends_on"] as? [String: Object] {
                let local = depends.keys.filter { services[$0] != nil }
                if !local.isEmpty { entry["depends_on"] = local.sorted() }
            }
            projection[service] = entry
        }
        return (project, try JSONSerialization.data(withJSONObject: ["name": project, "services": projection] as Object))
    }
}
