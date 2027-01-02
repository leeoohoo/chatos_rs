import Foundation

extension ProjectDockerAPI {
    // Only construct fixed engine routes. Do not forward CLI paths, arbitrary
    // label predicates, registry credentials, host directories or container env.
    func endpoint(_ path: String, _ items: [URLQueryItem]) throws -> String {
        var url = URLComponents()
        url.path = path
        if !items.isEmpty { url.queryItems = items }
        guard let value = url.string else { throw Failure.denied }
        return value
    }

    private func filters(_ items: [URLQueryItem], allowed: Set<String>) throws -> [URLQueryItem] {
        try items.map { item in
            if item.name == "all", ["1","true","0","false"].contains(item.value) { return item }
            guard item.name == "filters", let value = item.value,
                  let fields = try? JSONDecoder().decode([String: [String: Bool]].self, from: Data(value.utf8)),
                  Set(fields.keys).isSubset(of: allowed),
                  (fields["label"] ?? [:]).keys.allSatisfy({ key in
                      ["com.docker.compose.project","com.docker.compose.service"].contains(String(key.prefix { $0 != "=" }))
                  }) else { throw Failure.rejected("Unsupported Docker filter for this project query.") }
            return item
        }
    }

    func diagnostics(_ parts: [String], query: [URLQueryItem]) throws -> Response? {
        if parts == ["info"] {
            return try json(object("/info").filter { ["OSType","Architecture","ServerVersion"].contains($0.key) })
        }
        if parts.count == 2, parts.first == "networks" { return try inspectNetwork(parts[1]) }
        if parts == ["images", "json"] || (parts.first == "images" && parts.count > 2 && parts.last == "json") {
            let list = parts.count == 2
            let ref = parts.dropFirst().dropLast().joined(separator: "/").removingPercentEncoding ?? ""
            if !list, ref.wholeMatch(of: /^(sha256:)?[a-f0-9]{64}$/) != nil {
                return try inspectImage(ref.hasPrefix("sha256:") ? ref : "sha256:" + ref)
            }
            // The default list omits intermediate and untagged images that a
            // running container may still refer to by immutable ID.
            let args = list ? try filters(query, allowed: ["reference","dangling"]) : [URLQueryItem(name: "all", value: "1")]
            let data = try fetch(endpoint("/images/json", args))
            guard let rows = try JSONSerialization.jsonObject(with: data) as? [Object] else { throw Failure.unavailable }
            let images = rows.map { row in
                row.filter { ["Id","ParentId","RepoTags","RepoDigests","Created","Size","SharedSize","Containers"].contains($0.key) }
            }
            if list { return try json(images) }
            let matches = Set(images.compactMap { image -> String? in
                guard Self.imageReference(ref, in: image) != nil else { return nil }
                return image["Id"] as? String
            })
            guard !ref.isEmpty, matches.count == 1, let id = matches.first,
                  id.wholeMatch(of: /^sha256:[a-f0-9]{64}$/) != nil else {
                return Self.error("Image not found or ambiguous.", status: "404 Not Found")
            }
            return try inspectImage(id)
        }
        if parts == ["volumes"] || parts == ["networks"] || (parts.count == 2 && parts.first == "volumes") {
            let volumes = parts.first == "volumes"
            let all = try inventory()
            let rows = all.filter { row in
                let labels = row["Labels"] as? [String: String] ?? [:]
                return volumes ? belongsToProject(labels) : selectedOwner(labels)
            }
            let names = Set(rows.flatMap { row -> [String] in
                if volumes { return (row["Mounts"] as? [Object] ?? []).compactMap { $0["Name"] as? String } }
                let network = row["NetworkSettings"] as? Object
                return Array((network?["Networks"] as? Object ?? [:]).keys)
            })
            if volumes && parts.count == 2 {
                let name = parts[1]
                guard let item = try self.volumes().first(where: { $0["Name"] as? String == name }),
                      names.contains(name) || ownsVolume(item, rows: all) else {
                    return Self.error("No such volume in this project.", status: "404 Not Found")
                }
                var detail = item.filter { ["Name","Driver","Scope","CreatedAt"].contains($0.key) }
                detail["Labels"] = (item["Labels"] as? [String: String] ?? [:]).filter {
                    ["com.docker.compose.project","com.docker.compose.volume"].contains($0.key)
                }
                return try json(detail)
            }
            let scoped = volumes ? (items: query, labels: [String]()) : try scopedLabelQuery(query)
            let path = try endpoint("/" + parts[0], filters(scoped.items, allowed: ["label","name","driver","id"]))
            let records: [Object]
            if volumes { records = try object(path)["Volumes"] as? [Object] ?? [] }
            else { records = try JSONSerialization.jsonObject(with: fetch(path)) as? [Object] ?? [] }
            let visible = records.filter {
                matchesProjectLabels(scoped.labels, labels: $0["Labels"] as? [String: String] ?? [:], network: true) &&
                    (names.contains($0["Name"] as? String ?? "") || (volumes ? ownsVolume($0, rows: all) : ownsBridge($0, rows: all)))
            }.map { item in
                var result = item.filter { ["Id","Name","Driver","Scope","Created","CreatedAt"].contains($0.key) }
                if !volumes, let labels = item["Labels"] as? [String: String] {
                    let declared = projectLabels(labels, network: true)
                    if !declared.isEmpty { result["Labels"] = declared }
                }
                return result
            }
            return try volumes ? json(["Volumes": visible]) : json(visible)
        }
        if parts == ["events"] { return try events(query) }
        return nil
    }

    private func events(_ query: [URLQueryItem]) throws -> Response {
        var items = try filters(query.filter { $0.name != "since" && $0.name != "until" },
                                allowed: ["label","container","type","event"])
        var times: [String: Double] = [:]
        for item in query where item.name == "since" || item.name == "until" {
            guard let value = item.value, let time = Double(value), time.isFinite, time >= 0,
                  times.updateValue(time, forKey: item.name) == nil else { throw Failure.denied }
        }
        items += query.filter { $0.name == "since" || $0.name == "until" }
        return .init(body: Data(), eventStream: try endpoint("/events", items))
    }

    // A container event includes the labels as they existed at event time.
    // This also handles new and already removed containers without exporting
    // arbitrary labels, command arguments or the rest of the engine's feed.
    func visibleEvent(_ line: Data) throws -> Data? {
        guard let row = try JSONSerialization.jsonObject(with: line) as? Object,
              row["Type"] as? String == "container", let actor = row["Actor"] as? Object,
              let id = actor["ID"] as? String, let labels = actor["Attributes"] as? [String: String],
              belongsToProject(labels) else { return nil }
        var visible = row.filter { ["Type","Action","time","timeNano","scope","status","id"].contains($0.key) }
        // Exec events include the command line after a colon.
        for field in ["Action","status"] {
            if let value = visible[field] as? String {
                visible[field] = String(value.prefix { $0 != ":" })
            }
        }
        var attributes = Self.serviceLabels(labels)
        attributes["name"] = labels["name"]
        visible["Actor"] = ["ID": id, "Attributes": attributes] as Object
        return try JSONSerialization.data(withJSONObject: visible) + Data([10])
    }

    func logs(id: String, query: [URLQueryItem]) throws -> Response {
        for item in query {
            switch item.name {
            case "tail":
                guard let value = item.value, value == "all" || UInt(value) != nil else { throw Failure.denied }
            case "stdout","stderr","timestamps","follow":
                guard ["1","0","true","false"].contains(item.value) else { throw Failure.denied }
            case "since","until":
                guard let value = item.value, let time = Double(value), time.isFinite else { throw Failure.denied }
            default: throw Failure.rejected("Unsupported Docker logs option. Omit credential-bearing details.")
            }
        }
        return .init(body: Data(), stream: try endpoint("/containers/\(id)/logs", query))
    }
}
