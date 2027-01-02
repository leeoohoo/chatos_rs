import Foundation

extension ProjectCompose {
    static let declaredLabelsKey = "com.chatos.declared-labels"

    /// Always override the marker, including when the image supplies defaults.
    static func projectLabelArguments(_ labels: [String]) throws -> [String] {
        let keys = try labels.map { value in
            let key = String(value.prefix { $0 != "=" })
            try validateLabel(key)
            return key
        }
        let marker = try JSONEncoder().encode(keys).base64EncodedString()
        return labels.map { "--label=" + $0 } + ["--label=" + declaredLabelsKey + "=" + marker]
    }
}

extension ProjectDockerAPI {
    // Only the labels explicitly supplied during creation are inspectable.
    // Never expose arbitrary image metadata, Compose secrets or peer labels.
    func projectLabels(_ labels: [String: String], network: Bool = false) -> [String: String] {
        guard writable, root != "/", let encoded = labels[ProjectCompose.declaredLabelsKey],
              labels["com.chatos.project-root"] == ProjectCompose.rootKey(root),
              network || (labels["com.chatos.run-owner"] == labels["com.chatos.project-root"] &&
                          (labels["com.docker.compose.project"] ?? "").isEmpty),
              let data = Data(base64Encoded: encoded),
              let keys = try? JSONDecoder().decode([String].self, from: data) else { return [:] }
        var result = [String: String]()
        for key in keys where (try? ProjectCompose.validateLabel(key)) != nil {
            result[key] = labels[key]
        }
        return result
    }

    // Apply non-public label predicates locally to visible metadata only.
    func scopedLabelQuery(_ query: [URLQueryItem]) throws -> (items: [URLQueryItem], labels: [String]) {
        var predicates = [String]()
        let items = try query.map { item -> URLQueryItem in
            guard item.name == "filters", let text = item.value,
                  var fields = try? JSONDecoder().decode([String: [String: Bool]].self, from: Data(text.utf8)),
                  let labels = fields["label"] else { return item }
            for (predicate, enabled) in labels {
                let key = String(predicate.prefix { $0 != "=" })
                if key.hasPrefix("com.docker.") { continue }
                guard writable, enabled, (try? ProjectCompose.validateLabel(key)) != nil else { throw Failure.denied }
                predicates.append(predicate)
                fields["label"]?[predicate] = nil
            }
            if fields["label"]?.isEmpty == true { fields["label"] = nil }
            return URLQueryItem(name: "filters", value: String(decoding: try JSONEncoder().encode(fields), as: UTF8.self))
        }
        return (items, predicates)
    }

    func matchesProjectLabels(_ predicates: [String], labels: [String: String], network: Bool = false) -> Bool {
        guard !predicates.isEmpty else { return true }
        let visible = projectLabels(labels, network: network)
        return predicates.allSatisfy { predicate in
            let pair = predicate.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let value = visible[String(pair[0])] else { return false }
            return pair.count == 1 || pair[1] == value
        }
    }
}
