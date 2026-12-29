import Foundation

extension ProjectCompose {
    /// Only matching local resources can be removed. Inspect the entire request
    /// before any write and let Docker perform its own final in-use check too.
    func resourceRemoval(_ kind: ProjectDockerAPI.Resource, refs: [String], api: ProjectDockerAPI,
                         removing: Set<String> = [], preview: Bool = false,
                         expectedImages: [String: String] = [:], verified: (Object) -> Void = { _ in }) throws -> [String] {
        if kind == .network { return try removeNetworkArguments(refs, api: api, verified: verified) }
        guard (writable && api.writable) || preview, root != "/", root == api.root, !refs.isEmpty,
              kind == .volume || kind == .image else { throw Rejected("Specify project resources in a writable project.") }
        let rows = try api.inventory()
        let remaining = rows.filter { !removing.contains($0["Id"] as? String ?? "") }
        let list = try kind == .volume ? api.volumes() : api.images()
        var targets = [String]()
        for ref in refs {
            guard !ref.isEmpty, !ref.hasPrefix("-") else { throw Rejected("Specify resource names or IDs.") }
            let matches = list.filter { item in
                if kind == .volume { return item["Name"] as? String == ref }
                return ProjectDockerAPI.imageReference(ref, in: item) != nil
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
                if let expected = expectedImages[ref], expected != id {
                    throw Rejected("The image tag changed since the container was created.")
                }
                guard let reference = ProjectDockerAPI.imageReference(ref, in: item), !reference.hasPrefix("-") else {
                    throw Rejected("Cannot verify the image reference.")
                }
                target = reference
            }
            if !targets.contains(target) {
                verified(item)
                targets.append(target)
            }
        }
        return [kind.rawValue, "rm"] + targets
    }

    func removeResources(_ kind: ProjectDockerAPI.Resource, refs: [String],
                         api: ProjectDockerAPI, socket: Int32, expectedImages: [String: String] = [:]) throws -> CommandResult {
        var records = [(URL, String?)]()
        let args = try resourceRemoval(kind, refs: refs, api: api, expectedImages: expectedImages) { item in
            if let file = api.receipt(kind, item) { records.append((file, item["Id"] as? String)) }
        }
        let result = try runCLI(args, stdin: Data(), socket: socket)
        if result.status == 0 {
            // Untagging may leave an image with other project tags.
            let remaining = kind == .image ? Set(try api.images().compactMap { $0["Id"] as? String }) : []
            for (file, id) in records where !remaining.contains(id ?? "") {
                try? FileManager.default.removeItem(at: file)
            }
        }
        return result
    }
}
