import Foundation

/// The project terminal has already passed command approval. Authorize the
/// expanded Docker arguments against the engine, independently of shell syntax.
/// Creator identity is diagnostic metadata, never a grant of access.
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
                      stopping: Bool = false, force: Bool = false, preview: Bool = false) throws {
        try api.validateContainer(container, retiring: true)
        guard (writable && api.writable) || preview, root == api.root, root != "/",
              let running = (container.info["State"] as? Object)?["Running"] as? Bool else {
            throw Rejected("Cannot verify the project container state.")
        }
        guard !running || stopping || force else {
            throw Rejected("Stop the project container first or use docker rm -f for authorized force removal.")
        }
    }

    struct BridgeInUse: Error {}

    func checkBridgeRemoval(_ network: Object, id: String, api: ProjectDockerAPI,
                            rows: [Object], removing: Set<String> = [], preview: Bool = false) throws {
        guard (writable && api.writable) || preview, root == api.root, root != "/", network["Id"] as? String == id,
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
