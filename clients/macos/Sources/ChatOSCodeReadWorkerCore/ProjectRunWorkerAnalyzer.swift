import ChatOSCodeReadWorkerProtocol
import CryptoKit
import Darwin
import Foundation

struct ProjectRunWorkerAnalyzer {
    private static let maximumDirectories = 2_500
    private static let maximumDepth = 6
    private static let defaultMaximumChildrenPerDirectory = 10_000
    private static let maximumManifestBytes = 2 * 1_024 * 1_024
    private static let maximumConfigurationPreviewBytes = 128 * 1_024
    private static let ignoredDirectories: Set<String> = [
        ".chatos", ".git", ".idea", ".next", ".venv", ".vscode", "build", "dist",
        "node_modules", "target", "venv", "vendor",
    ]
    private static let detectionFileNames = [
        "app.py", "build.gradle", "build.gradle.kts", "Cargo.toml", "go.mod",
        "gradlew", "main.py", "mvnw", "package.json", "Package.swift",
        "pnpm-lock.yaml", "pom.xml", "pyproject.toml", "pytest.ini",
        "requirements.txt", "yarn.lock",
    ]

    let root: URL
    let deadlineUnixMilliseconds: Int64

    func analyze(
        _ arguments: [String: CodeReadWorkerJSONValue]
    ) throws -> CodeReadWorkerJSONValue {
        let maximumChildrenPerDirectory = min(
            max(Int(number(arguments["max_children_per_directory"]) ?? Double(
                Self.defaultMaximumChildrenPerDirectory
            )), 1),
            Self.defaultMaximumChildrenPerDirectory
        )
        var queue: [(URL, Int)] = [(root, 0)]
        var cursor = 0
        var visited = 0
        var targets: [WorkerRunTarget] = []
        var configurationURLs: Set<URL> = []

        while cursor < queue.count,
              visited < Self.maximumDirectories,
              targets.count < 100 {
            try checkDeadline()
            let (directory, depth) = queue[cursor]
            cursor += 1
            visited += 1
            var files = try knownDetectionFiles(in: directory)
            let children = FileManager.default.enumerator(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsSubdirectoryDescendants],
                errorHandler: { _, _ in false }
            )
            var inspectedChildren = 0
            while let child = children?.nextObject() as? URL {
                try checkDeadline()
                guard inspectedChildren < maximumChildrenPerDirectory else { break }
                inspectedChildren += 1
                let values = try? child.resourceValues(forKeys: [
                    .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
                ])
                guard values?.isSymbolicLink != true else { continue }
                let lower = child.lastPathComponent.lowercased()
                if values?.isDirectory == true {
                    if depth < Self.maximumDepth, !Self.ignoredDirectories.contains(lower) {
                        queue.append((child, depth + 1))
                    }
                } else if values?.isRegularFile == true {
                    files[lower] = child
                }
            }
            try detectNode(in: directory, files: files, output: &targets, configs: &configurationURLs)
            detectRust(in: directory, files: files, output: &targets, configs: &configurationURLs)
            detectPython(in: directory, files: files, output: &targets, configs: &configurationURLs)
            detectGo(in: directory, files: files, output: &targets, configs: &configurationURLs)
            try detectJava(in: directory, files: files, output: &targets, configs: &configurationURLs)
            detectSwift(in: directory, files: files, output: &targets, configs: &configurationURLs)
        }

        targets = deduplicated(targets).sorted {
            let left = priority($0)
            let right = priority($1)
            return left == right ? $0.label < $1.label : left > right
        }
        if let first = targets.first {
            targets = targets.map { target in
                var target = target
                target.isDefault = target.id == first.id
                return target
            }
        }
        let configurationFiles = try configurationURLs
            .sorted { $0.path < $1.path }
            .prefix(60)
            .map(configurationFile)
        return .object([
            "targets": .array(targets.map(\.jsonValue)),
            "configuration_files": .array(configurationFiles),
            "toolchain_options": .object(try discoverToolchains(arguments["search_path"])),
            "visited_directories": .number(Double(visited)),
        ])
    }

    private func knownDetectionFiles(in directory: URL) throws -> [String: URL] {
        var files: [String: URL] = [:]
        for name in Self.detectionFileNames {
            try checkDeadline()
            let candidate = directory.appendingPathComponent(name, isDirectory: false)
            let values = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else { continue }
            files[name.lowercased()] = candidate
        }
        return files
    }

    private func detectNode(
        in directory: URL,
        files: [String: URL],
        output: inout [WorkerRunTarget],
        configs: inout Set<URL>
    ) throws {
        guard let manifest = files["package.json"] else { return }
        configs.insert(manifest)
        guard let data = try boundedData(at: manifest, maximumBytes: Self.maximumManifestBytes),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let manager: String
        if files["pnpm-lock.yaml"] != nil { manager = "pnpm" }
        else if files["yarn.lock"] != nil { manager = "yarn" }
        else { manager = "npm" }
        let scripts = object["scripts"] as? [String: Any] ?? [:]
        for name in ["dev", "start", "serve", "test", "build"] where scripts[name] != nil {
            let command = manager == "npm" ? "npm run \(name)" : "\(manager) \(name)"
            output.append(target(
                label: "Node: \(manager) \(name)", kind: "node", language: "JavaScript / TypeScript",
                cwd: directory, command: command, source: "package.json:scripts.\(name)",
                entrypoint: nil, manifest: manifest, toolchains: ["node", manager]
            ))
        }
    }

    private func detectRust(
        in directory: URL,
        files: [String: URL],
        output: inout [WorkerRunTarget],
        configs: inout Set<URL>
    ) {
        guard let manifest = files["cargo.toml"] else { return }
        configs.insert(manifest)
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent("src/main.rs").path) {
            output.append(target(
                label: "Rust: cargo run", kind: "rust", language: "Rust", cwd: directory,
                command: "cargo run", source: "Cargo.toml", entrypoint: "src/main.rs",
                manifest: manifest, toolchains: ["cargo"]
            ))
        }
        output.append(target(
            label: "Rust: cargo test", kind: "rust", language: "Rust", cwd: directory,
            command: "cargo test", source: "Cargo.toml", entrypoint: nil,
            manifest: manifest, toolchains: ["cargo"]
        ))
    }

    private func detectPython(
        in directory: URL,
        files: [String: URL],
        output: inout [WorkerRunTarget],
        configs: inout Set<URL>
    ) {
        let manifest = files["pyproject.toml"] ?? files["requirements.txt"]
        if let manifest { configs.insert(manifest) }
        if let main = files["main.py"] {
            output.append(target(
                label: "Python: main.py", kind: "python", language: "Python", cwd: directory,
                command: "python3 main.py", source: "main.py", entrypoint: "main.py",
                manifest: manifest ?? main, toolchains: ["python"]
            ))
        }
        if let app = files["app.py"] {
            output.append(target(
                label: "Python: app.py", kind: "python", language: "Python", cwd: directory,
                command: "python3 app.py", source: "app.py", entrypoint: "app.py",
                manifest: manifest ?? app, toolchains: ["python"]
            ))
        }
        if manifest != nil || files["pytest.ini"] != nil {
            output.append(target(
                label: "Python: pytest", kind: "python", language: "Python", cwd: directory,
                command: "python3 -m pytest", source: manifest?.lastPathComponent ?? "pytest.ini",
                entrypoint: nil, manifest: manifest, toolchains: ["python"]
            ))
        }
    }

    private func detectGo(
        in directory: URL,
        files: [String: URL],
        output: inout [WorkerRunTarget],
        configs: inout Set<URL>
    ) {
        guard let manifest = files["go.mod"] else { return }
        configs.insert(manifest)
        output.append(target(
            label: "Go: run", kind: "go", language: "Go", cwd: directory,
            command: "go run .", source: "go.mod", entrypoint: ".",
            manifest: manifest, toolchains: ["go"]
        ))
        output.append(target(
            label: "Go: test", kind: "go", language: "Go", cwd: directory,
            command: "go test ./...", source: "go.mod", entrypoint: nil,
            manifest: manifest, toolchains: ["go"]
        ))
    }

    private func detectJava(
        in directory: URL,
        files: [String: URL],
        output: inout [WorkerRunTarget],
        configs: inout Set<URL>
    ) throws {
        if let manifest = files["pom.xml"] {
            configs.insert(manifest)
            let pom = try boundedData(at: manifest, maximumBytes: Self.maximumManifestBytes)
                .flatMap(ProjectRunMavenManifest.init(data:))
            let command = files["mvnw"] == nil ? "mvn spring-boot:run" : "./mvnw spring-boot:run"
            var maven = target(
                label: "Java: Spring Boot (Maven)", kind: "java", language: "Java", cwd: directory,
                command: command, source: "pom.xml", entrypoint: nil,
                manifest: manifest, toolchains: files["mvnw"] == nil ? ["java", "mvn"] : ["java"]
            )
            maven.mavenLombokVersion = pom?.lombokVersion
            maven.minimumJavaMajor = pom?.minimumJavaMajor
            output.append(maven)
            if let jar = pom?.executableBootJar, directory.path != root.path {
                let parent = directory.deletingLastPathComponent()
                let parentManifest = parent.appendingPathComponent("pom.xml")
                let modulePath = directory.resolvingSymlinksInPath().standardizedFileURL.path
                if let reactor = try boundedData(at: parentManifest, maximumBytes: Self.maximumManifestBytes)
                    .flatMap(ProjectRunMavenManifest.init(data:)),
                   reactor.modules.contains(where: {
                       parent.appendingPathComponent($0).resolvingSymlinksInPath().standardizedFileURL.path == modulePath
                   }) {
                    let wrapper = parent.appendingPathComponent("mvnw").path
                    let usesWrapper = FileManager.default.isExecutableFile(atPath: wrapper)
                    let executable = usesWrapper ? shellQuote(wrapper) : "mvn"
                    let package = "\(executable) -f \(shellQuote(parentManifest.path)) -pl \(shellQuote("./" + directory.lastPathComponent)) -am -DskipTests clean package"
                    var reactorTarget = target(
                        label: "Java: Spring Boot (Maven Build & Run)", kind: "java", language: "Java", cwd: directory,
                        command: "\(package) && java -jar \(shellQuote(jar))", source: "pom.xml", entrypoint: nil,
                        manifest: manifest, toolchains: usesWrapper ? ["java"] : ["java", "mvn"]
                    )
                    reactorTarget.mavenLombokVersion = maven.mavenLombokVersion
                    reactorTarget.minimumJavaMajor = maven.minimumJavaMajor
                    reactorTarget.rebuildsMavenDependencies = true
                    output.append(reactorTarget)
                }
            }
        }
        if let manifest = files["build.gradle"] ?? files["build.gradle.kts"] {
            configs.insert(manifest)
            let command = files["gradlew"] == nil ? "gradle bootRun" : "./gradlew bootRun"
            output.append(target(
                label: "Java: Spring Boot (Gradle)", kind: "java", language: "Java / Kotlin", cwd: directory,
                command: command, source: manifest.lastPathComponent, entrypoint: nil,
                manifest: manifest, toolchains: files["gradlew"] == nil ? ["java", "gradle"] : ["java"]
            ))
        }
    }

    private func shellQuote(_ argument: String) -> String {
        "'\(argument.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private func detectSwift(
        in directory: URL,
        files: [String: URL],
        output: inout [WorkerRunTarget],
        configs: inout Set<URL>
    ) {
        guard let manifest = files["package.swift"] else { return }
        configs.insert(manifest)
        output.append(target(
            label: "Swift: swift run", kind: "swift", language: "Swift", cwd: directory,
            command: "swift run", source: "Package.swift", entrypoint: nil,
            manifest: manifest, toolchains: ["swift"]
        ))
        output.append(target(
            label: "Swift: swift test", kind: "swift", language: "Swift", cwd: directory,
            command: "swift test", source: "Package.swift", entrypoint: nil,
            manifest: manifest, toolchains: ["swift"]
        ))
    }

    private func target(
        label: String,
        kind: String,
        language: String,
        cwd: URL,
        command: String,
        source: String,
        entrypoint: String?,
        manifest: URL?,
        toolchains: [String]
    ) -> WorkerRunTarget {
        let identity = "\(kind)\u{0}\(cwd.path)\u{0}\(command)"
        let digest = SHA256.hash(data: Data(identity.utf8)).prefix(10)
        return .init(
            id: digest.map { String(format: "%02x", $0) }.joined(),
            label: label,
            kind: kind,
            language: language,
            cwd: cwd.path,
            command: command,
            source: source,
            isDefault: false,
            entrypoint: entrypoint,
            manifestPath: manifest?.path,
            requiredToolchains: toolchains
        )
    }

    private func deduplicated(_ targets: [WorkerRunTarget]) -> [WorkerRunTarget] {
        var seen: Set<String> = []
        return targets.filter { seen.insert($0.id).inserted }
    }

    private func priority(_ target: WorkerRunTarget) -> Int {
        let command = target.command.lowercased()
        if command.contains("npm run dev") || command == "pnpm dev" || command == "yarn dev" { return 100 }
        if command.contains("npm run start") || command == "pnpm start" || command == "yarn start" { return 95 }
        if command.contains("spring-boot:run") { return 92 }
        if command.contains("bootrun") { return 90 }
        if command.contains("main.py") { return 88 }
        if command == "go run ." { return 85 }
        if command == "cargo run" || command == "swift run" { return 84 }
        if command.contains("test") { return 40 }
        return 70
    }

    private func configurationFile(_ url: URL) throws -> CodeReadWorkerJSONValue {
        try checkDeadline()
        let data = try boundedData(at: url, maximumBytes: Self.maximumConfigurationPreviewBytes)
        let preview = data.flatMap { data -> String? in
            guard !data.prefix(8_000).contains(0) else { return nil }
            return String(String(decoding: data, as: UTF8.self).prefix(12_000))
        }
        return .object([
            "kind": .string(url.lastPathComponent.lowercased()),
            "label": .string(url.lastPathComponent),
            "path": .string(relativePath(url)),
            "preview": preview.map(CodeReadWorkerJSONValue.string) ?? .null,
            "source": .string("本机项目"),
        ])
    }

    private func boundedData(at url: URL, maximumBytes: Int) throws -> Data? {
        try checkDeadline()
        guard maximumBytes > 0 else { return nil }
        let descriptor = url.path.withCString {
            Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else { return nil }
        defer { _ = Darwin.close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_size >= 0,
              status.st_size <= maximumBytes else { return nil }
        var data = Data()
        data.reserveCapacity(Int(status.st_size))
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            try checkDeadline()
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0, errno == EINTR { continue }
            guard count > 0, data.count <= maximumBytes - count else { return nil }
            data.append(contentsOf: buffer[0..<count])
        }
        return data
    }

    private func discoverToolchains(_ searchPath: CodeReadWorkerJSONValue?) throws -> [String: CodeReadWorkerJSONValue] {
        let directories: [String]
        if case let .string(path) = searchPath {
            directories = path.split(separator: ":").map(String.init)
        } else {
            directories = []
        }
        let userHome = FileManager.default.homeDirectoryForCurrentUser
        var toolchains = try ProjectRunToolchainDiscovery(
            home: userHome, projectRoot: root, searchPath: directories,
            brewCellars: ["/opt/homebrew/Cellar", "/usr/local/Cellar"], checkDeadline: checkDeadline
        ).discover()
        let home = userHome.path
        let java = try discoverJavaToolchains(
            registeredRoots: [
                "\(home)/Library/Java/JavaVirtualMachines", "/Library/Java/JavaVirtualMachines",
                "/System/Library/Java/JavaVirtualMachines",
            ],
            brewRoots: ["/opt/homebrew/opt", "/usr/local/opt"],
            versionManagerRoots: [
                "\(home)/.sdkman/candidates/java", "\(home)/.asdf/installs/java",
                "\(home)/.local/share/mise/installs/java", "\(home)/.jenv/versions",
            ]
        )
        if !java.isEmpty { toolchains["java"] = .array(java) }
        return toolchains
    }

    func discoverJavaToolchains(
        registeredRoots: [String],
        brewRoots: [String],
        versionManagerRoots: [String]
    ) throws -> [CodeReadWorkerJSONValue] {
        var installations: [(home: URL, label: String, version: String?)] = []
        var seenHomes: Set<URL> = []
        var hasRegisteredJDK = false
        for directory in registeredRoots + brewRoots + versionManagerRoots {
            try checkDeadline()
            let isBrew = brewRoots.contains(directory)
            let isRegistered = registeredRoots.contains(directory)
            let children = FileManager.default.enumerator(
                at: URL(fileURLWithPath: directory, isDirectory: true),
                includingPropertiesForKeys: [],
                options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
            )
            while let child = children?.nextObject() as? URL {
                try checkDeadline()
                let name = child.lastPathComponent
                if isBrew && name != "openjdk" && !name.hasPrefix("openjdk@") { continue }
                let jdkHome = child.appendingPathComponent(
                    isBrew ? "libexec/openjdk.jdk/Contents/Home" : "Contents/Home",
                    isDirectory: true
                )
                let candidates = isBrew || isRegistered ? [jdkHome] : [child, jdkHome]
                for candidate in candidates {
                    let java = candidate.appendingPathComponent("bin/java").path
                    let javac = candidate.appendingPathComponent("bin/javac").path
                    guard FileManager.default.isExecutableFile(atPath: java),
                          FileManager.default.isExecutableFile(atPath: javac) else { continue }
                    if isRegistered { hasRegisteredJDK = true }
                    let resolvedHome = candidate.resolvingSymlinksInPath().standardizedFileURL
                    guard seenHomes.insert(resolvedHome).inserted else { continue }
                    let release = try boundedData(at: resolvedHome.appendingPathComponent("release"), maximumBytes: 32 * 1_024)
                    let lines = release.flatMap { String(data: $0, encoding: .utf8) }?.split(whereSeparator: \.isNewline) ?? []
                    let version = lines.first { $0.hasPrefix("JAVA_VERSION=") }?
                        .dropFirst("JAVA_VERSION=".count).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    let label = isBrew ? "OpenJDK (Homebrew)" : name
                    installations.append((resolvedHome, label, version))
                }
            }
        }

        var options: [CodeReadWorkerJSONValue] = []
        if hasRegisteredJDK {
            options.append(javaOption(path: "/usr/bin/java", label: "java", version: nil, isDefault: true))
        }
        options += installations.sorted { left, right in
            let leftVersion = left.version ?? ""
            let rightVersion = right.version ?? ""
            let order = leftVersion.compare(rightVersion, options: .numeric)
            return order == .orderedSame ? left.home.path < right.home.path : order == .orderedDescending
        }.map { installation in
            javaOption(
                path: installation.home.appendingPathComponent("bin/java").path,
                label: installation.label,
                version: installation.version,
                isDefault: false
            )
        }
        return options
    }

    private func javaOption(path: String, label: String, version: String?, isDefault: Bool) -> CodeReadWorkerJSONValue {
        ProjectRunWorkerToolchain(kind: "java", path: path, label: label, version: version, source: "本机", isDefault: isDefault).json
    }

    private func relativePath(_ url: URL) -> String {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        if resolved.path == root.path { return "." }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return resolved.path.hasPrefix(prefix) ? String(resolved.path.dropFirst(prefix.count)) : "."
    }

    private func checkDeadline() throws {
        if Int64(Date().timeIntervalSince1970 * 1_000) >= deadlineUnixMilliseconds {
            throw CodeReadWorkerCoreError.deadlineExceeded
        }
    }

    private func number(_ value: CodeReadWorkerJSONValue?) -> Double? {
        guard case let .number(number)? = value else { return nil }
        return number
    }
}

private struct WorkerRunTarget {
    var id: String
    var label: String
    var kind: String
    var language: String
    var cwd: String
    var command: String
    var source: String
    var isDefault: Bool
    var entrypoint: String?
    var manifestPath: String?
    var requiredToolchains: [String]
    var mavenLombokVersion: String? = nil
    var minimumJavaMajor: Int? = nil
    var rebuildsMavenDependencies = false

    var jsonValue: CodeReadWorkerJSONValue {
        .object([
            "id": .string(id),
            "label": .string(label),
            "kind": .string(kind),
            "language": .string(language),
            "cwd": .string(cwd),
            "command": .string(command),
            "source": .string(source),
            "is_default": .bool(isDefault),
            "entrypoint": entrypoint.map(CodeReadWorkerJSONValue.string) ?? .null,
            "manifest_path": manifestPath.map(CodeReadWorkerJSONValue.string) ?? .null,
            "required_toolchains": .array(requiredToolchains.map(CodeReadWorkerJSONValue.string)),
            "maven_lombok_version": mavenLombokVersion.map(CodeReadWorkerJSONValue.string) ?? .null,
            "minimum_java_major": minimumJavaMajor.map { .number(Double($0)) } ?? .null,
            "rebuilds_maven_dependencies": .bool(rebuildsMavenDependencies),
        ])
    }
}
