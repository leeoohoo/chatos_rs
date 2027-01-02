import Foundation
import CryptoKit

extension ProjectDockerAPI {
    enum Resource: String {
        case network, volume, image

        func identity(_ item: Object) -> String? {
            if self == .volume {
                guard let name = item["Name"] as? String, let created = item["CreatedAt"] as? String,
                      !created.isEmpty else { return nil }
                return name + "\n" + created
            }
            return item["Id"] as? String
        }
    }

    // Native Compose resources don't carry ChatOS labels. Remember the exact
    // resource observed in this project before its last container disappears.
    // Never persist a grant to a project name or to a reusable network name.
    func receipt(_ kind: Resource, _ item: Object) -> URL? {
        guard let directory = ownershipDirectory, let identity = kind.identity(item) else { return nil }
        let labels = item["Labels"] as? [String: String] ?? [:]
        let fields = [root, kind.rawValue, identity, labels["com.docker.compose.project"] ?? "",
                      labels["com.docker.compose." + kind.rawValue] ?? ""]
        let key = SHA256.hash(data: Data(fields.joined(separator: "\0").utf8))
            .map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(key)
    }

    func remember(_ kind: Resource, _ item: Object) throws {
        guard writable, let file = receipt(kind, item) else { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data().write(to: file, options: .atomic)
    }

    func owns(_ kind: Resource, _ item: Object, rows: [Object]) -> Bool {
        guard root != "/" else { return false }
        let labels = item["Labels"] as? [String: String] ?? [:]
        let marker = labels["com.chatos.project-root"]
        if let marker, marker != ProjectCompose.rootKey(root) { return false }
        let project = labels["com.docker.compose.project"] ?? ""
        let members = rows.filter { row in
            !project.isEmpty && (row["Labels"] as? [String: String])?["com.docker.compose.project"] == project
        }
        guard members.allSatisfy({ belongsToProject($0["Labels"] as? [String: String] ?? [:]) }) else { return false }
        if marker != nil { return true }
        if let file = receipt(kind, item), FileManager.default.fileExists(atPath: file.path) { return true }
        guard !members.isEmpty else { return false }
        if kind == .image {
            guard let id = item["Id"] as? String, let service = labels["com.docker.compose.service"] else { return false }
            return members.contains { row in
                row["ImageID"] as? String == id &&
                    (row["Labels"] as? [String: String])?["com.docker.compose.service"] == service
            }
        }
        guard let key = labels["com.docker.compose." + kind.rawValue], !key.isEmpty,
              let name = item["Name"] as? String else { return false }
        return members.contains { row in
            let owner = row["Labels"] as? [String: String]
            if owner?["com.docker.compose.project.config_files"] != "-", name == project + "_" + key { return true }
            if kind == .volume {
                return (row["Mounts"] as? [Object] ?? []).contains { $0["Name"] as? String == name }
            }
            let networks = (row["NetworkSettings"] as? Object)?["Networks"] as? [String: Object]
            guard let endpoint = networks?[name] else { return false }
            let id = endpoint["NetworkID"] as? String ?? ""
            return id.isEmpty || id == item["Id"] as? String
        }
    }

    func ownsBridge(_ item: Object, rows: [Object]) -> Bool {
        Self.safeBridge(item) && owns(.network, item, rows: rows)
    }

    func ownsVolume(_ item: Object, rows: [Object]) -> Bool {
        Self.safeVolume(item) && owns(.volume, item, rows: rows)
    }

    func rememberResources(beforeRemoving containers: [Container]) throws {
        guard ownershipDirectory != nil, !containers.isEmpty else { return }
        let projects = Set(containers.compactMap { $0.labels["com.docker.compose.project"] }.filter { !$0.isEmpty })
        guard !projects.isEmpty else { return }
        let rows = try inventory()
        for kind in [Resource.network, .volume, .image] {
            let items: [Object]
            switch kind {
            case .network: items = try networks()
            case .volume: items = try volumes()
            case .image: items = try images()
            }
            for item in items {
                guard let labels = item["Labels"] as? [String: String], labels["com.chatos.project-root"] == nil,
                      let project = labels["com.docker.compose.project"], projects.contains(project),
                      owns(kind, item, rows: rows) else { continue }
                try remember(kind, item)
            }
        }
    }

    func rememberPulledImages(in config: Data, previous: Set<String>) throws {
        guard let model = try JSONSerialization.jsonObject(with: config) as? Object,
              let services = model["services"] as? [String: Object] else { return }
        let names = Set(services.values.compactMap { service -> String? in
            guard let image = service["image"] as? String else { return nil }
            return Self.canonicalImage(image)
        })
        try rememberPulledImages(named: names, previous: previous)
    }

    func rememberPulledImages(named names: Set<String>, previous: Set<String>) throws {
        for item in try images() {
            guard let id = item["Id"] as? String, !previous.contains(id) else { continue }
            let refs = (item["RepoTags"] as? [String] ?? []) + (item["RepoDigests"] as? [String] ?? [])
            guard !names.isDisjoint(with: refs.map(Self.canonicalImage)) else { continue }
            try remember(.image, item)
        }
    }

    func images() throws -> [Object] {
        guard let list = try JSONSerialization.jsonObject(with: fetch("/images/json?all=1")) as? [Object] else {
            throw Failure.unavailable
        }
        return list
    }
}
