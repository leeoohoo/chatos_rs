import Darwin
import Foundation

extension ProjectDockerAPI {
    // Return process names and paths referring to project mounts. Raw arguments
    // and environment can contain credentials, including in otherwise local jobs.
    func top(id: String, mounts: [Object]) throws -> Response {
        let processes = try object("/containers/\(id)/top?ps_args=-eo%20pid%2Ccomm%2Cargs")
        guard let rows = processes["Processes"] as? [[String]] else { throw Failure.unavailable }
        let destinations = mounts.compactMap { $0["Destination"] as? String }.filter { $0 != "/" }
        let scoped = rows.compactMap { row -> [String]? in
            guard row.count == 3 else { return nil }
            let paths = row[2].split(whereSeparator: { $0.isWhitespace || $0 == ":" }).filter { field in
                destinations.contains { field == $0 || field.hasPrefix($0 + "/") }
            }
            return [row[0], row[1], paths.joined(separator: " ")]
        }
        return try json(["Titles": ["PID", "COMMAND", "PROJECT_PATHS"], "Processes": scoped] as Object)
    }

    /// The engine supplies the actual container bytes, including generated
    /// files. A read-only inspection can only export verified project binds.
    /// The destination and tar extraction stay inside the project sandbox.
    func archive(_ container: Container, path: String, mounts: [Object]) throws -> Response {
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              !path.split(separator: "/").contains("..") else { throw Failure.denied }
        try validateContainer(container)
        if !writable {
            let normalized = "/" + path.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
            let covering = mounts.compactMap { mount -> (String, Object)? in
                guard let dest = mount["Destination"] as? String,
                      dest == normalized || normalized.hasPrefix(dest + "/") else { return nil }
                return (dest, mount)
            }
            guard let (dest, mount) = covering.max(by: { $0.0.count < $1.0.count }),
                  let source = projectMount(mount)?["Source"] as? String,
                  let local = projectPath(source + normalized.dropFirst(dest.count)),
                  !mounts.contains(where: { ($0["Destination"] as? String)?.hasPrefix(normalized + "/") == true })
            else { throw Failure.denied }
            var info = stat()
            guard lstat(local, &info) == 0, [S_IFREG,S_IFDIR].contains(info.st_mode & S_IFMT) else {
                throw Failure.denied
            }
        }
        var url = URLComponents()
        url.path = "/containers/\(container.id)/archive"
        url.queryItems = [.init(name: "path", value: path)]
        guard let endpoint = url.string else { throw Failure.denied }
        return .init(body: Data(), stream: endpoint)
    }

    // Docker CLI opens and archives the source file in the sandbox. The host
    // never sees a local source filename or extracts the submitted archive.
    func uploadArchive(to ref: String, query: [URLQueryItem]) throws -> Response {
        guard writable else {
            throw Failure.rejected("Copying into a container requires project_write. This task is read-only.")
        }
        guard Set(query.map(\.name)).count == query.count,
              let path = query.first(where: { $0.name == "path" })?.value, path.hasPrefix("/"),
              !path.utf8.contains(0), !path.split(separator: "/").contains("..") else { throw Failure.denied }
        for item in query where item.name != "path" {
            guard ["noOverwriteDirNonDir","copyUIDGID"].contains(item.name),
                  ["true","false","1","0"].contains(item.value) else { throw Failure.denied }
        }
        let target = try resolveContainer(ref)
        try authorizeLifecycle(target)
        return .init(body: Data(), upload: try endpoint("/containers/\(target.id)/archive", query))
    }
}
