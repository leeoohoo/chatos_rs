import ChatOSCodeReadWorkerProtocol
import CryptoKit
import Darwin
import Foundation

extension CodeReadWorkerContext {
    func listDirectory(
        _ arguments: [String: CodeReadWorkerJSONValue]
    ) throws -> CodeReadWorkerJSONValue {
        try checkDeadline()
        let path = try normalizedToolPath(arguments.stringValue("path") ?? ".")
        let maximum = min(max(Int(arguments.numberValue("max_entries") ?? 200), 1), 1_000)
        let directory = try resolveExisting(path)
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey])
        guard values.isDirectory == true else { throw CodeReadWorkerCoreError.notDirectory }
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
            .fileSizeKey, .contentModificationDateKey,
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsSubdirectoryDescendants],
            errorHandler: { _, _ in false }
        ) else { throw CodeReadWorkerCoreError.notDirectory }
        var urls: [URL] = []
        var truncated = false
        while let url = enumerator.nextObject() as? URL {
            try checkDeadline()
            if urls.count >= maximum {
                truncated = true
                break
            }
            urls.append(url)
        }
        let entries = try urls.compactMap { url -> Entry? in
            let values = try url.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true else { return nil }
            return Entry(
                name: url.lastPathComponent,
                path: relativePath(url),
                isDirectory: values.isDirectory == true,
                size: Int64(values.fileSize ?? 0),
                modifiedAt: values.contentModificationDate.map {
                    Int64($0.timeIntervalSince1970 * 1_000)
                }
            )
        }.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory && !$1.isDirectory }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return .object([
            "entries": .array(entries.map(\.jsonValue)),
            "truncated": .bool(truncated),
        ])
    }

    func searchText(
        _ arguments: [String: CodeReadWorkerJSONValue]
    ) throws -> CodeReadWorkerJSONValue {
        let pattern = try requiredString(arguments, "pattern")
        let path = try normalizedToolPath(arguments.stringValue("path") ?? ".")
        let maximum = min(max(Int(arguments.numberValue("max_results") ?? 200), 1), 500)
        let caseInsensitive = arguments.boolValue("case_insensitive") ?? false
        let partialOnTimeout = arguments.boolValue("partial_on_timeout") ?? false
        let maximumLineCharacters = min(
            max(Int(arguments.numberValue("max_line_characters") ?? 400), 100),
            2_000
        )
        let searchDeadline = operationDeadline(arguments)
        let start = try resolveExisting(path)
        let search = if let ripgrepURL {
            try RipgrepSearch.search(
                executable: ripgrepURL,
                pattern: pattern,
                start: start,
                root: root,
                maximumResults: maximum,
                caseInsensitive: caseInsensitive,
                maximumLineCharacters: maximumLineCharacters,
                partialOnTimeout: partialOnTimeout,
                deadlineUnixMilliseconds: searchDeadline
            )
        } else {
            try fallbackSearch(
                pattern: pattern,
                start: start,
                maximum: maximum,
                caseInsensitive: caseInsensitive,
                maximumLineCharacters: maximumLineCharacters,
                partialOnTimeout: partialOnTimeout,
                searchDeadline: searchDeadline
            )
        }
        return .object([
            "count": .number(Double(search.results.count)),
            "results": .array(search.results),
            "truncated": .bool(search.truncated),
        ])
    }

    private func fallbackSearch(
        pattern: String,
        start: URL,
        maximum: Int,
        caseInsensitive: Bool,
        maximumLineCharacters: Int,
        partialOnTimeout: Bool,
        searchDeadline: Int64
    ) throws -> (results: [CodeReadWorkerJSONValue], truncated: Bool) {
        var stack = [start]
        var visits = 0
        var results: [CodeReadWorkerJSONValue] = []
        var truncated = false
        while let url = stack.popLast() {
            if deadlinePassed(searchDeadline), partialOnTimeout {
                truncated = true
                break
            }
            try checkDeadline(searchDeadline)
            guard visits < ChatOSCodeReadWorkerEngine.maximumSearchVisits else {
                truncated = true
                break
            }
            visits += 1
            let values = try? url.resourceValues(forKeys: [
                .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
            ])
            guard values?.isSymbolicLink != true else { continue }
            if values?.isDirectory == true {
                if url != start, shouldSkip(url) { continue }
                if let children = try? FileManager.default.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: nil
                ) {
                    stack.append(contentsOf: children)
                }
                continue
            }
            guard values?.isRegularFile == true,
                  (values?.fileSize ?? Int.max) <= ChatOSCodeReadWorkerEngine.maximumReadBytes,
                  let file = try? readTextFile(url: url) else { continue }
            let options: String.CompareOptions = caseInsensitive
                ? [.caseInsensitive, .diacriticInsensitive]
                : []
            for (index, line) in normalizedLines(file.content).enumerated() {
                guard let range = line.range(of: pattern, options: options) else { continue }
                results.append(.object([
                    "path": .string(relativePath(url)),
                    "line": .number(Double(index + 1)),
                    "column": .number(Double(
                        line.distance(from: line.startIndex, to: range.lowerBound) + 1
                    )),
                    "text": .string(String(line.prefix(maximumLineCharacters))),
                ]))
                if results.count >= maximum {
                    truncated = true
                    return (results, truncated)
                }
            }
        }
        return (results, truncated)
    }

    func projectList(
        _ arguments: [String: CodeReadWorkerJSONValue]
    ) throws -> CodeReadWorkerJSONValue {
        try checkDeadline()
        let path = try normalizedToolPath(arguments.stringValue("path") ?? ".")
        let maximum = min(
            max(Int(arguments.numberValue("max_entries") ?? 5_000), 1),
            ChatOSCodeReadWorkerEngine.maximumProjectDirectoryEntries
        )
        let directory = try resolveExisting(path)
        let directoryValues = try directory.resourceValues(forKeys: [.isDirectoryKey])
        guard directoryValues.isDirectory == true else {
            throw CodeReadWorkerCoreError.notDirectory
        }
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
            .fileSizeKey, .contentModificationDateKey,
        ]
        let enumerated = try directChildren(
            of: directory,
            keys: keys,
            maximumEntries: maximum,
            deadline: deadlineUnixMilliseconds
        )
        let entries = try enumerated.urls.compactMap { url -> WorkspaceEntry? in
            try checkDeadline()
            let values = try url.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true else { return nil }
            return WorkspaceEntry(
                name: url.lastPathComponent,
                path: relativePath(url),
                isDirectory: values.isDirectory == true,
                size: Int64(values.fileSize ?? 0),
                modifiedAt: values.contentModificationDate.map {
                    Int64($0.timeIntervalSince1970 * 1_000)
                }
            )
        }.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory && !$1.isDirectory }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        let relative = relativePath(directory)
        let parent: CodeReadWorkerJSONValue = directory.path == root.path
            ? .null
            : .string(relativePath(directory.deletingLastPathComponent()))
        return .object([
            "path": .string(relative),
            "parent": parent,
            "entries": .array(entries.map(\.jsonValue)),
            "truncated": .bool(enumerated.truncated),
        ])
    }

    func projectSearchEntries(
        _ arguments: [String: CodeReadWorkerJSONValue]
    ) throws -> CodeReadWorkerJSONValue {
        let path = try normalizedToolPath(arguments.stringValue("path") ?? ".")
        let needle = try requiredString(arguments, "query")
        let maximum = min(max(Int(arguments.numberValue("max_results") ?? 500), 1), 500)
        let searchDeadline = operationDeadline(
            arguments,
            defaultDurationMilliseconds: 3_000
        )
        let start = try resolveExisting(path)
        guard try start.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw CodeReadWorkerCoreError.notDirectory
        }
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isSymbolicLinkKey,
            .fileSizeKey, .contentModificationDateKey,
        ]
        var stack = [start]
        var matches: [WorkspaceEntry] = []
        var visitedDirectories = 0
        var visitedEntries = 0
        var truncated = false

        while let directory = stack.popLast() {
            guard !deadlinePassed(searchDeadline),
                  visitedDirectories < ChatOSCodeReadWorkerEngine.maximumSearchVisits else {
                truncated = true
                break
            }
            visitedDirectories += 1
            let remainingVisits = ChatOSCodeReadWorkerEngine.maximumSearchVisits - visitedEntries
            guard remainingVisits > 0 else {
                truncated = true
                break
            }
            let enumerated = try? directChildren(
                of: directory,
                keys: keys,
                maximumEntries: remainingVisits,
                deadline: searchDeadline
            )
            let urls = enumerated?.urls ?? []
            visitedEntries += urls.count
            truncated = truncated || enumerated?.truncated == true
                || deadlinePassed(searchDeadline)
            for url in urls {
                guard !deadlinePassed(searchDeadline), matches.count < maximum else {
                    truncated = true
                    break
                }
                let values = try? url.resourceValues(forKeys: keys)
                guard values?.isSymbolicLink != true else { continue }
                let isDirectory = values?.isDirectory == true
                if isDirectory, !shouldSkip(url) { stack.append(url) }
                let relative = relativePath(url)
                guard url.lastPathComponent.localizedCaseInsensitiveContains(needle)
                        || relative.localizedCaseInsensitiveContains(needle) else { continue }
                matches.append(.init(
                    name: url.lastPathComponent,
                    path: relative,
                    isDirectory: isDirectory,
                    size: Int64(values?.fileSize ?? 0),
                    modifiedAt: values?.contentModificationDate.map {
                        Int64($0.timeIntervalSince1970 * 1_000)
                    }
                ))
            }
            if truncated { break }
        }
        matches.sort {
            $0.path.localizedCaseInsensitiveCompare($1.path) == .orderedAscending
        }
        return .object([
            "matches": .array(matches.map(\.jsonValue)),
            "visited_dirs": .number(Double(visitedDirectories)),
            "visited_entries": .number(Double(visitedEntries)),
            "truncated": .bool(truncated),
        ])
    }

    private func directChildren(
        of directory: URL,
        keys: Set<URLResourceKey>,
        maximumEntries: Int,
        deadline: Int64
    ) throws -> (urls: [URL], truncated: Bool) {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsSubdirectoryDescendants],
            errorHandler: { _, _ in false }
        ) else { throw CodeReadWorkerCoreError.notDirectory }
        var urls: [URL] = []
        urls.reserveCapacity(min(maximumEntries, 1_024))
        while let url = enumerator.nextObject() as? URL {
            try checkDeadline(deadline)
            if urls.count >= maximumEntries { return (urls, true) }
            urls.append(url)
        }
        return (urls, false)
    }
}

private struct Entry {
    let name: String
    let path: String
    let isDirectory: Bool
    let size: Int64
    let modifiedAt: Int64?

    var jsonValue: CodeReadWorkerJSONValue {
        .object([
            "name": .string(name),
            "path": .string(path),
            "type": .string(isDirectory ? "dir" : "file"),
            "size": .number(Double(size)),
            "mtime_ms": modifiedAt.map { .number(Double($0)) } ?? .null,
        ])
    }
}

private struct WorkspaceEntry {
    let name: String
    let path: String
    let isDirectory: Bool
    let size: Int64
    let modifiedAt: Int64?

    var jsonValue: CodeReadWorkerJSONValue {
        .object([
            "name": .string(name),
            "path": .string(path),
            "is_dir": .bool(isDirectory),
            "size": .number(Double(size)),
            "modified_at": modifiedAt.map { .number(Double($0)) } ?? .null,
        ])
    }
}
