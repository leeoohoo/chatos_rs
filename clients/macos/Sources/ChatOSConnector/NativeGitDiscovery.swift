import ChatOSCore
import Darwin
import Foundation

enum NativeGitDiscovery {
    private static let ignored = [
        ".git", ".build", ".swiftpm", ".gradle", ".venv", ".cache", ".idea", ".next",
        "node_modules", "DerivedData", "Pods", "target", "build", "dist", "__pycache__",
    ] as Set<String>

    // Visit siblings before descendants. Never run status or enumerate Git object stores here.
    static func scan(
        _ project: NativeResolvedProjectPath, controller: NativeGitProcessController
    ) throws -> [ProjectGitRepository] {
        let base = project.absoluteURL.standardizedFileURL.resolvingSymlinksInPath()
        var queue: [(URL, String, Int)] = [(base, ".", 0)]
        var cursor = 0
        var repositories = [ProjectGitRepository]()
        var enclosing: URL?
        var remainingEntries = 100_000
        while cursor < queue.count {
            try controller.throwIfCancelled()
            let (directory, relative, depth) = queue[cursor]
            cursor += 1
            let marker = directory.appendingPathComponent(".git", isDirectory: false)
            if depth == 0 || FileManager.default.fileExists(atPath: marker.path) {
                let result = try NativeGitProcess.run(
                    arguments: ["rev-parse", "--show-toplevel"], directory: directory,
                    allowedExitCodes: [0, 128], timeout: 5, controller: controller
                )
                if result.exitCode == 0 {
                    let path = result.stdoutString.trimmingCharacters(in: .newlines)
                    let root = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
                    if root.path == directory.path {
                        repositories.append(.init(
                            projectRoot: address(project, relative: relative, directory: directory),
                            relativePath: relative, name: directory.lastPathComponent
                        ))
                    } else if depth == 0 {
                        enclosing = root
                    }
                }
            }
            guard depth < 4, queue.count < 2_048, remainingEntries > 0 else { continue }
            let children = try childDirectories(
                directory, remainingEntries: &remainingEntries, controller: controller
            )
            for child in children.sorted().prefix(2_048 - queue.count) {
                let path = relative == "." ? child : relative + "/" + child
                queue.append((directory.appendingPathComponent(child, isDirectory: true), path, depth + 1))
            }
        }
        // Preserve the single-repository experience when opening a folder inside a checkout.
        if repositories.isEmpty, let enclosing {
            let workspace = URL(fileURLWithPath: project.workspace.absoluteRoot)
                .standardizedFileURL.resolvingSymlinksInPath().path
            guard enclosing.path == workspace || enclosing.path.hasPrefix(workspace == "/" ? "/" : workspace + "/"),
                  base.path.hasPrefix(enclosing.path + "/") else {
                throw NativeGitError.repositoryOutsideWorkspace
            }
            return [.init(projectRoot: enclosing.path, relativePath: enclosing.path, name: enclosing.lastPathComponent)]
        }
        return repositories
    }

    private static func address(_ project: NativeResolvedProjectPath, relative: String, directory: URL) -> String {
        guard let prefix = project.logicalPrefix else { return directory.path }
        var components = URLComponents(string: prefix)!
        if project.relativePath != "." { components.path += "/" + project.relativePath }
        if relative != "." { components.path += "/" + relative }
        return components.string ?? directory.path
    }

    private static func childDirectories(
        _ directory: URL, remainingEntries: inout Int, controller: NativeGitProcessController
    ) throws -> [String] {
        guard let stream = opendir(directory.path) else { return [] }
        defer { closedir(stream) }
        var children = [String]()
        while remainingEntries > 0, let entry = readdir(stream) {
            remainingEntries -= 1
            if remainingEntries % 256 == 0 { try controller.throwIfCancelled() }
            let type = Int32(entry.pointee.d_type)
            guard type == DT_DIR || type == DT_UNKNOWN else { continue }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(bytes: $0.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
            }
            guard let name, name != ".", name != "..", !ignored.contains(name) else { continue }
            if type == DT_UNKNOWN {
                var info = stat()
                guard fstatat(dirfd(stream), name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      (info.st_mode & S_IFMT) == S_IFDIR else { continue }
            }
            children.append(name)
        }
        return children
    }
}
