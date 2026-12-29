import Darwin
import Foundation

extension ProjectCompose {
    /// These operations run outside the shell so the engine can access its
    /// local builder. Only project paths and explicit arguments may cross.
    func buildArguments(_ argv: [String], cwd: String, api: ProjectDockerAPI) throws -> [String] {
        guard writable, api.writable, root == api.root, root != "/", let base = api.projectPath(cwd) else {
            throw Rejected("Building a project image requires project_write and a project directory.")
        }
        func local(_ value: String, under directory: String, type: mode_t) throws -> String {
            let url = URL(fileURLWithPath: value, relativeTo: URL(fileURLWithPath: directory, isDirectory: true))
            var info = stat()
            guard value != "-", !value.contains("://"), let path = api.projectPath(url.standardizedFileURL.path),
                  lstat(path, &info) == 0, info.st_mode & S_IFMT == type else {
                throw Rejected("Use an existing local build context and Dockerfile in the selected project.")
            }
            return path
        }
        var pending = argv[...]
        var args = ["build", "--label=com.chatos.project-root=" + Self.rootKey(root)]
        var context: String?, file: String?
        var options = true
        while let word = pending.popFirst() {
            if options && word == "--" { options = false; continue }
            guard options, word.hasPrefix("-") else {
                guard context == nil else { throw Rejected("Specify one project build context.") }
                context = try local(word, under: base, type: S_IFDIR)
                continue
            }
            let option = Argument(word)
            let key = option.key
            switch key {
            case "--pull","--no-cache","--load","--quiet","-q","--check":
                guard option.inline == nil || ["true","false"].contains(option.inline) else {
                    throw Rejected("Invalid boolean build option.")
                }
                args.append(word)
            case "--file","-f":
                file = try local(option.value(&pending), under: base, type: S_IFREG)
            case "--tag","-t":
                let tag = try option.value(&pending)
                try api.checkBuildTag(tag)
                args.append("--tag=" + tag)
            case "--label":
                let value = try option.value(&pending)
                try Self.validateLabel(String(value.prefix { $0 != "=" }))
                args.append("--label=" + value)
            case "--build-arg":
                args.append("--build-arg=" + (try Self.assignment(option.value(&pending))))
            case "--network":
                let network = try option.value(&pending)
                guard ["none","default"].contains(network) else { throw Rejected("Use the default build network or none.") }
                args.append("--network=" + network)
            case "--progress","--target","--platform","--no-cache-filter","--shm-size":
                args.append(key + "=" + (try option.value(&pending)))
            default:
                throw Rejected("Unsupported project build option: \(key.prefix(64))")
            }
        }
        guard let context else { throw Rejected("Specify a local project build context.") }
        let dockerfile = try file ?? local("Dockerfile", under: context, type: S_IFREG)
        guard api.projectPath(context + "/.dockerignore") != nil,
              api.projectPath(dockerfile + ".dockerignore") != nil else {
            throw Rejected("Build ignore files must stay inside the project.")
        }
        return args + ["--file=" + dockerfile, "--", context]
    }

    func createVolumeArguments(_ argv: [String], api: ProjectDockerAPI) throws -> [String] {
        guard writable, api.writable, root == api.root, root != "/" else {
            throw Rejected("Creating a volume requires project_write.")
        }
        var pending = argv[...]
        var args = ["volume","create","--driver=local","--label=com.chatos.project-root=" + Self.rootKey(root)]
        var name: String?
        while let word = pending.popFirst() {
            let option = Argument(word)
            if !word.hasPrefix("-"), name == nil { name = word; continue }
            switch option.key {
            case "--name" where name == nil: name = try option.value(&pending)
            case "-d","--driver":
                guard try option.value(&pending) == "local" else { throw Rejected("Only local project volumes are supported.") }
            case "--label":
                let value = try option.value(&pending)
                try Self.validateLabel(String(value.prefix { $0 != "=" }))
                args.append("--label=" + value)
            default: throw Rejected("Use a local project volume without host driver options.")
            }
        }
        if let name {
            guard name.wholeMatch(of: /^[a-zA-Z0-9][a-zA-Z0-9_.-]*$/) != nil else { throw Rejected("Invalid volume name.") }
            if let found = try api.volumes().first(where: { $0["Name"] as? String == name }),
               try !api.ownsVolume(found, rows: api.inventory()) {
                throw Rejected("This volume does not belong to the selected project.")
            }
            args.append(name)
        }
        return args
    }
}
