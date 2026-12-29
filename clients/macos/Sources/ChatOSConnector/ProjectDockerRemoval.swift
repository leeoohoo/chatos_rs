import Foundation

extension ProjectCompose {
    /// Only matching local resources can be removed. Inspect the entire request
    /// before any write and let Docker perform its own final in-use check too.
    func resourceRemoval(_ kind: ProjectDockerAPI.Resource, refs: [String], api: ProjectDockerAPI,
                         removing: Set<String> = [], verified: (Object) -> Void = { _ in }) throws -> [String] {
        if kind == .network { return try removeNetworkArguments(refs, api: api, verified: verified) }
        guard writable, api.writable, root != "/", root == api.root, !refs.isEmpty,
              kind == .volume || kind == .image else { throw Rejected("Specify project resources in a writable project.") }
        let rows = try api.inventory()
        let remaining = rows.filter { !removing.contains($0["Id"] as? String ?? "") }
        let list = try kind == .volume ? api.volumes() : api.images()
        var targets = [String]()
        for ref in refs {
            guard !ref.isEmpty, !ref.hasPrefix("-") else { throw Rejected("Specify resource names or IDs.") }
            let matches = list.filter { item in
                if kind == .volume { return item["Name"] as? String == ref }
                guard let id = item["Id"] as? String else { return false }
                let tags = (item["RepoTags"] as? [String] ?? []) + (item["RepoDigests"] as? [String] ?? [])
                return id == ref || String(id.dropFirst(7)).hasPrefix(ref) || tags.contains(ref) || tags.contains(ref + ":latest")
            }
            guard matches.count == 1, let item = matches.first, api.owns(kind, item, rows: rows) else {
                throw Rejected("Missing, ambiguous or unverified project " + kind.rawValue + ": " + String(ref.prefix(120)))
            }
            let target: String
            if kind == .volume {
                guard ProjectDockerAPI.safeVolume(item), ref.wholeMatch(of: /^[a-zA-Z0-9][a-zA-Z0-9_.-]*$/) != nil,
                      !remaining.contains(where: { row in
                          (row["Mounts"] as? [Object] ?? []).contains { $0["Name"] as? String == ref }
                      }) else { throw Rejected("Volume is shared, still attached, or uses a host/custom driver.") }
                target = ref
            } else {
                guard let id = item["Id"] as? String, id.wholeMatch(of: /^sha256:[0-9a-f]{64}$/) != nil,
                      !remaining.contains(where: { $0["ImageID"] as? String == id }) else {
                    throw Rejected("Image is still referenced by another container.")
                }
                target = id
            }
            if !targets.contains(target) {
                verified(item)
                targets.append(target)
            }
        }
        return [kind.rawValue, "rm"] + targets
    }

    func removeResources(_ kind: ProjectDockerAPI.Resource, refs: [String],
                         api: ProjectDockerAPI, socket: Int32) throws -> CommandResult {
        var records = [URL]()
        let args = try resourceRemoval(kind, refs: refs, api: api) { item in
            if let file = api.receipt(kind, item) { records.append(file) }
        }
        let result = try runCLI(args, stdin: Data(), socket: socket)
        if result.status == 0 {
            for file in records { try? FileManager.default.removeItem(at: file) }
        }
        return result
    }
}
