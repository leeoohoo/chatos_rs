import Foundation

extension ProjectDockerAPI {
    static func isRegistryReference(_ value: String) -> Bool {
        value.wholeMatch(of: /^[a-zA-Z0-9][a-zA-Z0-9._:\/-]*(?:@sha256:[a-f0-9]{64})?$/) != nil
            && !value.contains("//") && !value.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }
}

extension ProjectCompose {
    enum RegistryCommand: String {
        case pull
        case manifest = "manifest-inspect"
        case imagetools = "imagetools-inspect"

        var prefix: [String] {
            switch self {
            case .pull: ["pull"]
            case .manifest: ["manifest", "inspect"]
            case .imagetools: ["buildx", "imagetools", "inspect"]
            }
        }
    }

    // Requests may arrive directly over the project socket. Rebuild the
    // command independently of the wrapper and never accept Docker globals.
    func registryArguments(_ operation: RegistryCommand, _ argv: [String], api: ProjectDockerAPI) throws -> [String] {
        guard root == api.root, root != "/", operation != .pull || (writable && api.writable) else {
            throw Rejected("Pulling a Docker image requires a writable project terminal.")
        }
        var args = operation.prefix
        var pending = argv[...]
        var options = true
        var image: String?
        while let word = pending.popFirst() {
            if options && word == "--" { options = false; continue }
            guard options && word.hasPrefix("-") else {
                guard image == nil, ProjectDockerAPI.isRegistryReference(word) else {
                    throw Rejected("Specify one registry image name, tag or digest.")
                }
                image = word
                continue
            }
            let flag = Argument(word)
            switch (operation, flag.key) {
            case (.pull, "--platform"):
                let platform = try flag.value(&pending)
                guard platform.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9_.-]*(?:\/[A-Za-z0-9][A-Za-z0-9_.-]*){0,2}$/) != nil else {
                    throw Rejected("Invalid Docker image platform.")
                }
                args.append("--platform=" + platform)
            case (.imagetools, "--format"):
                args.append("--format=" + (try flag.value(&pending)))
            case (.pull, "-q"), (.pull, "--quiet"), (.manifest, "--verbose"), (.manifest, "-v"), (.imagetools, "--raw"):
                guard flag.inline == nil else { throw Rejected("Invalid registry option.") }
                args.append(flag.key)
            default: throw Rejected("Unsupported image registry option: " + String(flag.key.prefix(64)))
            }
        }
        guard let image else { throw Rejected("Specify an image to pull or inspect.") }
        return args + ["--", image]
    }

    func registryCommand(_ operation: RegistryCommand, argv: [String], api: ProjectDockerAPI,
                         socket: Int32) throws -> CommandResult {
        let args = try registryArguments(operation, argv, api: api)
        let previous = operation == .pull ? try api.images() : []
        let image = args[args.count - 1]
        if operation == .pull, !image.contains("@") {
            let name = ProjectDockerAPI.canonicalImage(image)
            for item in previous where (item["RepoTags"] as? [String] ?? []).map(ProjectDockerAPI.canonicalImage).contains(name) {
                let labels = item["Labels"] as? [String: String] ?? [:]
                if labels["com.chatos.project-root"] != nil || labels["com.docker.compose.project"] != nil {
                    throw Rejected("This tag is a local project build. Pull by digest to keep the existing tag.")
                }
            }
        }
        // The CLI needs macOS TLS support, but must not inherit a user's
        // credentials, contexts, builders or project-controlled CLI plugins.
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        var config: Object = ["auths": ["unused.invalid": Object()]]
        if operation == .imagetools, let plugin = ProjectDockerSession.pluginPath("docker-buildx") {
            config["cliPluginsExtraDirs"] = [(plugin as NSString).deletingLastPathComponent]
        }
        try JSONSerialization.data(withJSONObject: config).write(to: home.appendingPathComponent("config.json"))
        let result = try runCLI(args, stdin: Data(), socket: socket, registryHome: home)
        if result.status == 0, operation == .pull {
            try api.rememberPulledImages(named: [ProjectDockerAPI.canonicalImage(image)],
                                         previous: Set(previous.compactMap { $0["Id"] as? String }))
        }
        return result
    }
}
