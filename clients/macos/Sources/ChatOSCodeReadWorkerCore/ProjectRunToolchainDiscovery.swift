import ChatOSCodeReadWorkerProtocol
import Foundation

struct ProjectRunToolchainDiscovery {
    private static let commands = [
        "node": ["node"], "npm": ["npm"], "pnpm": ["pnpm"], "yarn": ["yarn"],
        "python": ["python3", "python"], "cargo": ["cargo"], "go": ["go"],
        "mvn": ["mvn"], "gradle": ["gradle"], "swift": ["swift"],
    ]
    private static let families = [
        "node": ["node", "npm", "pnpm", "yarn"], "nodejs": ["node", "npm", "pnpm", "yarn"],
        "npm": ["npm"], "pnpm": ["pnpm"], "yarn": ["yarn"], "python": ["python"],
        "go": ["go"], "golang": ["go"], "rust": ["cargo"], "cargo": ["cargo"],
        "maven": ["mvn"], "gradle": ["gradle"], "swift": ["swift"],
    ]
    private static let nodeTools = ["node", "npm", "pnpm", "yarn"]

    let home: URL
    let projectRoot: URL
    let searchPath: [String]
    let brewCellars: [String]
    let checkDeadline: () throws -> Void

    func discover() throws -> [String: CodeReadWorkerJSONValue] {
        var candidates = Candidates()
        let kinds = Array(Self.commands.keys)
        let systemBins = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let bins = searchPath.filter { $0.hasPrefix("/") && !systemBins.contains($0) }.prefix(128)
        for path in Array(bins) + ["/opt/homebrew/bin", "/usr/local/bin"] {
            try checkDeadline()
            candidates.add(bin: URL(fileURLWithPath: path, isDirectory: true), kinds: kinds, source: "PATH")
        }
        for path in [".local/bin", "bin", ".cargo/bin", ".volta/bin", ".asdf/shims", ".local/share/mise/shims", ".pyenv/shims"] {
            candidates.add(bin: home.appendingPathComponent(path, isDirectory: true), kinds: kinds, source: "PATH")
        }

        for cellar in brewCellars {
            try forEachInstallation(in: URL(fileURLWithPath: cellar, isDirectory: true)) { formula in
                let name = formula.lastPathComponent.split(separator: "@", maxSplits: 1).first.map(String.init) ?? ""
                guard let tools = Self.families[name] else { return }
                try forEachInstallation(in: formula) { install in
                    let binPath = name == "python" ? "libexec/bin" : "bin"
                    candidates.add(
                        bin: install.appendingPathComponent(binPath, isDirectory: true), kinds: tools,
                        source: "Homebrew", version: install.lastPathComponent, versionedKinds: name == "node" ? ["node"] : tools
                    )
                }
            }
        }

        func discoverVersions(at root: URL, tools: [String], source: String, binPath: String = "bin", versionedKinds: [String]? = nil) throws {
            try forEachInstallation(in: root) { install in
                candidates.add(
                    bin: install.appendingPathComponent(binPath, isDirectory: true), kinds: tools,
                    source: source, version: install.lastPathComponent, versionedKinds: versionedKinds ?? tools
                )
            }
        }

        for (family, tools) in Self.families.sorted(by: { $0.key < $1.key }) {
            let versionedKinds = Self.nodeTools == tools ? ["node"] : tools
            try discoverVersions(at: home.appendingPathComponent(".asdf/installs/\(family)"), tools: tools, source: "asdf", versionedKinds: versionedKinds)
            try discoverVersions(at: home.appendingPathComponent(".local/share/mise/installs/\(family)"), tools: tools, source: "mise", versionedKinds: versionedKinds)
        }
        for (path, source, binPath) in [
            (".nvm/versions/node", "nvm", "bin"), (".fnm/node-versions", "fnm", "installation/bin"),
            (".local/share/fnm/node-versions", "fnm", "installation/bin"), (".volta/tools/image/node", "Volta", "bin"),
        ] {
            try discoverVersions(at: home.appendingPathComponent(path), tools: Self.nodeTools, source: source, binPath: binPath, versionedKinds: ["node"])
        }
        for (path, tool, source) in [
            (".pyenv/versions", "python", "pyenv"), (".rustup/toolchains", "cargo", "rustup"),
            (".sdkman/candidates/maven", "mvn", "SDKMAN!"), (".sdkman/candidates/gradle", "gradle", "SDKMAN!"),
            ("sdk", "go", "Go SDK"),
        ] {
            try discoverVersions(at: home.appendingPathComponent(path), tools: [tool], source: source)
        }
        try discoverVersions(at: URL(fileURLWithPath: "/Library/Frameworks/Python.framework/Versions"), tools: ["python"], source: "python.org")
        for path in [".venv", "venv"] {
            candidates.add(bin: projectRoot.appendingPathComponent("\(path)/bin", isDirectory: true), kinds: ["python"], source: path)
        }
        for root in [home.appendingPathComponent(".conda")] + ["anaconda3", "miniconda3", "miniforge3"].flatMap({ name in
            [home.appendingPathComponent(name), URL(fileURLWithPath: "/opt/\(name)")]
        }) {
            candidates.add(bin: root.appendingPathComponent("bin", isDirectory: true), kinds: ["python"], source: root.lastPathComponent)
            try forEachInstallation(in: root.appendingPathComponent("envs")) { install in
                candidates.add(bin: install.appendingPathComponent("bin", isDirectory: true), kinds: ["python"], source: "Conda: \(install.lastPathComponent)")
            }
        }
        for root in [home.appendingPathComponent("Library/Developer/Toolchains"), URL(fileURLWithPath: "/Library/Developer/Toolchains")] {
            try discoverVersions(at: root, tools: ["swift"], source: "Swift Toolchain", binPath: "usr/bin")
        }
        candidates.add(bin: URL(fileURLWithPath: "/usr/local/go/bin"), kinds: ["go"], source: "Go SDK")
        for path in systemBins {
            candidates.add(bin: URL(fileURLWithPath: path), kinds: kinds, source: "macOS")
        }
        candidates.add(
            bin: URL(fileURLWithPath: "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin"),
            kinds: ["swift"], source: "Xcode"
        )
        return candidates.options.mapValues { .array($0.map(\.json)) }
    }

    private func forEachInstallation(in root: URL, _ visit: (URL) throws -> Void) throws {
        try checkDeadline()
        let children = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [], options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
        )
        var installations: [URL] = []
        while let child = children?.nextObject() as? URL {
            try checkDeadline()
            installations.append(child)
        }
        for child in installations.sorted(by: { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending }) {
            try checkDeadline()
            try visit(child)
        }
    }

    private struct Candidates {
        var options: [String: [ProjectRunWorkerToolchain]] = [:]
        var indices: [String: [String: Int]] = [:]

        mutating func add(bin: URL, kinds: [String], source: String, version: String? = nil, versionedKinds: [String] = []) {
            for kind in kinds {
                guard let executable = ProjectRunToolchainDiscovery.commands[kind]?.lazy.map({ bin.appendingPathComponent($0) })
                    .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else { continue }
                let resolved = executable.resolvingSymlinksInPath().standardizedFileURL
                guard (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let install = executable.deletingLastPathComponent().deletingLastPathComponent()
                let isVirtualEnv = kind == "python" && FileManager.default.fileExists(atPath: install.appendingPathComponent("pyvenv.cfg").path)
                let identity = isVirtualEnv ? install.resolvingSymlinksInPath().path : resolved.path
                let toolVersion = versionedKinds.contains(kind) ? version : nil
                var origin = source
                if let version, toolVersion == nil { origin += " (Node \(version))" }
                let option = ProjectRunWorkerToolchain(
                    kind: kind, path: executable.path, label: executable.lastPathComponent,
                    version: toolVersion, source: origin
                )
                if let index = indices[kind]?[identity] {
                    if options[kind]?[index].source == "PATH", source != "PATH" {
                        options[kind]?[index] = option
                    }
                } else {
                    indices[kind, default: [:]][identity] = options[kind, default: []].count
                    options[kind, default: []].append(option)
                }
            }
        }
    }
}

struct ProjectRunWorkerToolchain {
    var kind: String
    var path: String
    var label: String
    var version: String?
    var source: String
    var isDefault = false

    var json: CodeReadWorkerJSONValue {
        .object([
            "id": .string(path), "kind": .string(kind), "label": .string(label),
            "version": version.map(CodeReadWorkerJSONValue.string) ?? .null,
            "path": .string(path), "source": .string(source), "is_default": .bool(isDefault),
        ])
    }
}
