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

    // Only return a single regular file when it matches a file already readable
    // inside this project. Never allow directory copies, symlink traversal, other
    // mounts hidden below a project mount, or unrestricted container archives.
    func archive(id: String, path: String, mounts: [Object]) throws -> Response {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              components.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let name = components.last, name.utf8.count <= 99 else { throw Failure.denied }
        let covering = mounts.compactMap { mount -> (String, Object)? in
            guard let dest = mount["Destination"] as? String, dest == path || path.hasPrefix(dest + "/") else { return nil }
            return (dest, mount)
        }
        guard let (dest, mount) = covering.max(by: { $0.0.count < $1.0.count }),
              let source = projectMount(mount)?["Source"] as? String,
              let local = projectPath(source + path.dropFirst(dest.count)) else { throw Failure.denied }
        let fd = open(local, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.denied }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var stat = stat()
        guard fstat(fd, &stat) == 0, stat.st_mode & S_IFMT == S_IFREG,
              stat.st_size <= 16 * 1024 * 1024 else { throw Failure.denied }
        let size = Int(stat.st_size)
        var url = URLComponents()
        url.path = "/containers/\(id)/archive"
        url.queryItems = [.init(name: "path", value: path)]
        guard let target = url.string else { throw Failure.denied }
        let tar = try fetch(target)
        guard tar.count >= 512 + size + 1024, tar[156] == 48,
              tar[0..<100].prefix(while: { $0 != 0 }).elementsEqual(name.utf8),
              tar[345..<500].allSatisfy({ $0 == 0 }),
              Int(String(decoding: tar[124..<136].prefix { $0 != 0 }, as: UTF8.self), radix: 8) == size,
              tar[(512 + size)...].allSatisfy({ $0 == 0 }) else { throw Failure.denied }
        let localData = try file.read(upToCount: size + 1) ?? Data()
        guard tar[512..<(512 + size)].elementsEqual(localData) else {
            return .init(status: "409 Conflict", body: Data(#"{"message":"Container bytes differ from the project bind mount."}"#.utf8))
        }
        let modified = Date(timeIntervalSince1970: TimeInterval(stat.st_mtimespec.tv_sec))
        let metadata: Object = ["name": String(name), "size": size, "mode": Int(stat.st_mode & 0o777),
                                "mtime": ISO8601DateFormatter().string(from: modified), "linkTarget": ""]
        let header = try JSONSerialization.data(withJSONObject: metadata).base64EncodedString()
        return .init(body: tar, contentType: "application/x-tar", fileStat: header)
    }
}
