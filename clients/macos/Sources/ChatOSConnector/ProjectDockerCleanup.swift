import Foundation

/// The project terminal has already passed command approval. Authorize the
/// expanded Docker arguments against the engine, independently of shell syntax.
/// Creator identity is only used for automatic force rollback.
struct ProjectDockerCleanup: Sendable {
    static let creatorLabel = "com.chatos.creator-run"
    let creator: String?

    init(runID: String? = nil) {
        creator = runID.flatMap { $0.isEmpty ? nil : ProjectCompose.rootKey("docker-run\n" + $0) }
    }

    func createdHere(_ labels: [String: String]) -> Bool {
        guard let creator else { return false }
        return labels[Self.creatorLabel] == creator
    }
}

extension ProjectCompose {
    func checkRemoval(_ container: ProjectDockerAPI.Container, api: ProjectDockerAPI,
                      stopping: Bool = false, force: Bool = false) throws {
        try api.authorizeLifecycle(container, retiring: true)
        let labels = container.labels
        guard writable, root == api.root, root != "/",
              let project = labels["com.docker.compose.project"],
              let host = container.info["HostConfig"] as? Object,
              let mounts = container.info["Mounts"] as? [Object],
              let running = (container.info["State"] as? Object)?["Running"] as? Bool,
              host["AutoRemove"] as? Bool == false else {
            throw Rejected("Cannot safely remove this container. Verify its state, owner and auto-remove setting.")
        }
        let owner = labels["com.chatos.compose-owner"]
        let key = labels["com.chatos.project-root"]
        guard owner == nil || owner == Self.managedName(root: root, name: project),
              key == nil || key == Self.rootKey(root) else {
            throw Rejected("The container has conflicting project ownership labels.")
        }
        let created = owner != nil && key != nil && cleanup.createdHere(labels)
        if force {
            guard created, host["ReadonlyRootfs"] as? Bool == true,
                  mounts.allSatisfy({ $0["Type"] as? String == "tmpfs" ||
                    ($0["Type"] as? String == "bind" && $0["RW"] as? Bool == false) }) else {
                throw Rejected("Force removal is only for this run’s new read-only service without writable binds or volumes. Stop it first for ordinary removal.")
            }
            return
        }
        guard !running || stopping else { throw Rejected("Stop the verified project container before removing it.") }
    }

    struct BridgeInUse: Error {}

    func checkBridgeRemoval(_ network: Object, id: String, api: ProjectDockerAPI,
                            rows: [Object], removing: Set<String> = []) throws {
        guard writable, api.writable, root == api.root, root != "/", network["Id"] as? String == id,
              let name = network["Name"] as? String,
              api.ownsBridge(network, rows: rows) else {
            throw Rejected("This bridge cannot be attributed to the selected project.")
        }
        // Docker drops stopped endpoints from network inspect but keeps the
        // container's network configuration. Never break a later restart.
        let shared = BridgeInUse()
        guard let endpoints = network["Containers"] as? Object, Set(endpoints.keys).isSubset(of: removing) else {
            throw shared
        }
        for row in rows {
            guard let member = row["Id"] as? String else { throw ProjectDockerAPI.Failure.unavailable }
            if removing.contains(member) { continue }
            let mode = (row["HostConfig"] as? Object)?["NetworkMode"] as? String
            if mode == name || mode == id { throw shared }
            var settings = row["NetworkSettings"] as? Object
            if !(settings?["Networks"] is Object) {
                settings = try api.inspectContainer(member).info["NetworkSettings"] as? Object
            }
            guard let networks = settings?["Networks"] as? Object else {
                throw Rejected("Cannot verify all container network references. Recheck before removing this bridge.")
            }
            if networks[name] != nil || networks.values.contains(where: { ($0 as? Object)?["NetworkID"] as? String == id }) {
                throw shared
            }
        }
    }
}
