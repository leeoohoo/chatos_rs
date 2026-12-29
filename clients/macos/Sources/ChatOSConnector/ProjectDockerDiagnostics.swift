import Foundation

extension ProjectDockerAPI {
    // Only construct fixed engine routes. Do not forward CLI paths, arbitrary
    // label predicates, registry credentials, host directories or container env.
    private func endpoint(_ path: String, _ items: [URLQueryItem]) throws -> String {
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
                let id = image["Id"] as? String ?? ""
                let tags = (image["RepoTags"] as? [String] ?? []) + (image["RepoDigests"] as? [String] ?? [])
                if tags.contains(ref) || tags.contains(ref + ":latest") ||
                    id.hasPrefix(ref) || String(id.dropFirst("sha256:".count)).hasPrefix(ref) { return id }
                return nil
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
            let path = try endpoint("/" + parts[0], filters(query, allowed: ["label","name","driver","id"]))
            let records: [Object]
            if volumes { records = try object(path)["Volumes"] as? [Object] ?? [] }
            else { records = try JSONSerialization.jsonObject(with: fetch(path)) as? [Object] ?? [] }
            let visible = records.filter {
                names.contains($0["Name"] as? String ?? "") || (volumes ? ownsVolume($0, rows: all) : ownsBridge($0, rows: all))
            }.map { item in
                item.filter { ["Id","Name","Driver","Scope","Created","CreatedAt"].contains($0.key) }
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
        let now = Date().timeIntervalSince1970
        guard let start = times["since"], let end = times["until"], end <= now, end > start else {
            throw Failure.rejected("Project events require --since and --until for a past interval.")
        }
        items += query.filter { $0.name == "since" || $0.name == "until" }
        let ids = Set(try inventory().compactMap { row in
            belongsToProject(row["Labels"] as? [String: String] ?? [:]) ? row["Id"] as? String : nil
        })
        let events = try fetch(endpoint("/events", items))
        var output = Data()
        for line in events.split(separator: 10) {
            guard let row = try JSONSerialization.jsonObject(with: Data(line)) as? Object,
                  row["Type"] as? String == "container", let actor = row["Actor"] as? Object,
                  let id = actor["ID"] as? String, ids.contains(id) else { continue }
            var visible = row.filter { ["Type","Action","time","timeNano","scope"].contains($0.key) }
            visible["Actor"] = ["ID": id]
            output.append(try JSONSerialization.data(withJSONObject: visible))
            output.append(10)
        }
        return .init(body: output)
    }

    func logs(id: String, query: [URLQueryItem]) throws -> Response {
        var args = [URLQueryItem]()
        var tail = 200
        for item in query {
            switch item.name {
            case "tail":
                if item.value != "all" {
                    guard let value = item.value, let n = UInt16(value) else { throw Failure.denied }
                    tail = min(Int(n), 2000)
                }
            case "stdout","stderr","timestamps":
                guard ["1","0","true","false"].contains(item.value) else { throw Failure.denied }
                args.append(item)
            case "since","until":
                guard let value = item.value, let time = Double(value), time.isFinite else { throw Failure.denied }
                args.append(item)
            default: throw Failure.rejected("Use a bounded docker logs query without --follow or --details.")
            }
        }
        args.append(.init(name: "tail", value: String(tail)))
        let data = try fetch(endpoint("/containers/\(id)/logs", args))
        return .init(body: data, contentType: "application/vnd.docker.raw-stream")
    }
}
