import Foundation

extension ProjectCompose {
    /// Resolve an existing Compose name only when the engine identifies every
    /// member as local to this project. New stacks retain the stable private name.
    func resolve(_ data: Data, operation: String, api: ProjectDockerAPI) throws -> (String, Data) {
        guard let model = try JSONSerialization.jsonObject(with: data) as? Object,
              let name = model["name"] as? String, name.wholeMatch(of: /^[a-z0-9][a-z0-9_-]{0,62}$/) != nil,
              let services = model["services"] as? [String: Object], !services.isEmpty,
              services.keys.allSatisfy({ $0.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) != nil })
        else { throw Rejected("Invalid Compose project or service name.") }
        let managed = Self.managedName(root: root, name: name)
        let modifying = ["start","stop","restart"].contains(operation)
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
        if operation == "build" || operation == "up" {
            // Never silently create a second stack instead of resuming a native one.
            if operation == "up", groups[name] != nil, groups[managed] == nil {
                throw Rejected("This project already has a native Compose stack. Use docker compose start for its existing services.")
            }
            return try checked(data)
        }
        guard groups.count <= 1 else {
            throw Rejected("Multiple matching Compose stacks. Select a container by ID with docker ps -a.")
        }
        let project = groups.keys.first ?? managed
        if modifying {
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
