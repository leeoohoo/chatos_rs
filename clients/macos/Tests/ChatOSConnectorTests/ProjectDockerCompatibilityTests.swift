import Foundation
import Testing
@testable import ChatOSConnector

struct ProjectDockerCompatibilityTests {
    typealias Object = ProjectDockerAPI.Object
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().resolvingSymlinksInPath()
    private var compose: ProjectCompose {
        ProjectCompose(root: root.path, peers: [], cli: "", engine: "", writable: true)
    }

    @Test
    func buildxVersionWorksWithPrivateDockerConfigAndKeepsBuildRouting() throws {
        let api = ProjectDockerAPI(project: root) { _ in
            Issue.record("A version query must not contact the engine")
            throw ProjectDockerAPI.Failure.denied
        }
        let docker = try ProjectDockerSession(cli: "/bin/echo", api: api)
        defer { docker.stop() }
        let text = try sandboxOutput(docker, command: """
            set -e
            docker buildx version
            docker buildx version --extra
            docker buildx build --help
            """)
        #expect(text.hasPrefix(docker.buildxPath == nil ? "version\n" : "github.com/docker/buildx "))
        #expect(text.hasSuffix("\nbuildx version --extra\nbuild --help\n"))
    }

    @Test
    func registryCommandsKeepPlatformAndDigestWithoutAcceptingHostOptions() throws {
        let api = ProjectDockerAPI(project: root, writable: true) { _ in Data("[]".utf8) }
        let ref = "docker.io/library/maven@sha256:" + String(repeating: "b", count: 64)
        #expect(try compose.registryArguments(.pull, ["--platform", "linux/amd64", ref], api: api)
            == ["pull", "--platform=linux/amd64", "--", ref])
        #expect(try compose.registryArguments(.manifest, ["--verbose", ref], api: api)
            == ["manifest", "inspect", "--verbose", "--", ref])
        #expect(try compose.registryArguments(.imagetools, [ref, "--raw"], api: api)
            == ["buildx", "imagetools", "inspect", "--raw", "--", ref])
        for argv in [["--config=/tmp", ref], ["--context", "x", ref], ["--insecure", ref],
                     [ref, ref], ["--", "--help"], ["https://example.com/x"], ["./file"], ["user:pass@host/image"]] {
            for mode in [ProjectCompose.RegistryCommand.pull, .manifest, .imagetools] {
                #expect(throws: ProjectCompose.Rejected.self) { try compose.registryArguments(mode, argv, api: api) }
            }
        }
        let readOnly = ProjectDockerAPI(project: root) { _ in Data("[]".utf8) }
        #expect(throws: ProjectCompose.Rejected.self) { try compose.registryArguments(.pull, [ref], api: readOnly) }
        #expect(try compose.registryArguments(.manifest, [ref], api: readOnly).last == ref)
    }

    @Test
    func registryAliasesUseValidatedCLIArguments() throws {
        let api = ProjectDockerAPI(project: root, writable: true) { path in
            #expect(path == "/images/json?all=1")
            return Data("[]".utf8)
        }
        let host = ProjectCompose(root: root.path, peers: [], cli: "/bin/echo", engine: "", writable: true)
        let docker = try ProjectDockerSession(cli: "/bin/echo", api: api, compose: host)
        defer { docker.stop() }
        let text = try sandboxOutput(docker, command: """
            set -e
            docker image pull --platform linux/amd64 demo
            docker pull demo:latest -q
            docker manifest inspect demo
            docker buildx imagetools inspect --raw demo
            """)
        #expect(text.split(separator: "\n") == ["pull --platform=linux/amd64 -- demo", "pull -q -- demo:latest",
            "manifest inspect -- demo", "buildx imagetools inspect --raw -- demo"])
    }

    @Test
    func genericInspectDistinguishesImagesFromRestrictedContainerRequests() throws {
        let id = "sha256:" + String(repeating: "b", count: 64)
        let api = ProjectDockerAPI(project: root) { path in
            if path == "/containers/json?all=1" { return Data("[]".utf8) }
            #expect(path == "/images/\(id)/json")
            return try JSONSerialization.data(withJSONObject: ["Id": id, "Architecture": "amd64"])
        }
        for ref in [id, "nginx:1.30-alpine", "library/nginx@\(id)", "registry.example%3A5000%2Fteam%2Fapp", "missing"] {
            #expect(api.respond(method: "GET", target: "/v1.48/containers/\(ref)/json").status == "404 Not Found")
        }
        #expect(api.respond(method: "GET", target: "/images/\(id)/json").status == "200 OK")
        for path in ["\(id)/logs", "\(id)/archive", "a%2F..%2Fb/json", "app%00/json"] {
            #expect(api.respond(method: "GET", target: "/containers/\(path)").status == "403 Forbidden")
        }
        #expect(api.respond(method: "POST", target: "/containers/\(id)/start").status == "403 Forbidden")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHATOS_DOCKER_REGISTRY_TEST"] == "1"))
    func inspectAndPullCachedPublicDigestInProjectTerminal() async throws {
        let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: project) }
        try await runRegistryCommand(in: project, command: """
        set -eu
        ref=$(docker image inspect nginx:1.30-alpine --format '{{index .RepoDigests 0}}')
        platform=$(docker image inspect nginx:1.30-alpine --format '{{.Os}}/{{.Architecture}}')
        docker buildx imagetools inspect --raw "$ref" > buildx.json
        docker manifest inspect "$ref" > manifest.json
        grep -q 'schemaVersion' buildx.json
        grep -q 'schemaVersion' manifest.json
        docker pull --platform "$platform" "$ref"
        docker image inspect "$ref" --format '{{.Os}}/{{.Architecture}}' | grep -Fx "$platform"
        """)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHATOS_DOCKER_REGISTRY_TEST"] == "1"))
    func pullLinuxAMD64ManifestByDigestAndInspectByID() async throws {
        let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: project) }
        try await runRegistryCommand(in: project, command:
            "docker buildx imagetools inspect --raw hello-world:latest > index.json")
        let data = try Data(contentsOf: project.appendingPathComponent("index.json"))
        let index = try #require(try JSONSerialization.jsonObject(with: data) as? Object)
        let manifests = try #require(index["manifests"] as? [Object])
        let entry = manifests.first { entry in
            let platform = entry["platform"] as? Object
            return platform?["os"] as? String == "linux" && platform?["architecture"] as? String == "amd64"
        }
        let digest = try #require(entry?["digest"] as? String)
        try #require(digest.wholeMatch(of: /^sha256:[a-f0-9]{64}$/) != nil)
        // Never retag or run an image, or remove one already in the local cache.
        try await runRegistryCommand(in: project, command: """
        set -eu
        ref='docker.io/library/hello-world@\(digest)'
        cached=0
        if docker image inspect "$ref" >/dev/null 2>&1; then cached=1; fi
        docker pull --platform linux/amd64 "$ref"
        if [ "$cached" = 0 ]; then trap 'docker image rm "$ref"' EXIT; fi
        id=$(docker image inspect "$ref" --format '{{.Id}}')
        docker inspect "$id" --format '{{.Os}}/{{.Architecture}}' | grep -Fx linux/amd64
        docker inspect "$ref" --format '{{.Id}}' | grep -Fx "$id"
        """)
    }

    private func runRegistryCommand(in project: URL, command: String) async throws {
        let result = try await NativeMCPTerminalStore().execute(
            command: command, cwd: project, projectRoot: project, background: false,
            timeoutMilliseconds: 240_000, ownerRunID: UUID().uuidString, readOnlyProject: false,
            restrictToWorkspace: true, projectDocker: true)
        guard case let .object(fields) = result, case let .string(output) = fields["output"] else {
            throw ProjectCompose.Rejected("No terminal response")
        }
        try #require(fields["success"] == .bool(true), "\(output.suffix(1200))")
    }

    @Test
    func offlineDockerKeepsClientChecksAndReportsMissingEngine() throws {
        let docker = ProjectDockerSession(offlineCLI: ProjectDockerSession.localCLI ?? "/bin/echo")
        defer { docker.stop() }
        #expect(docker.socketPath == nil)
        let text = try sandboxOutput(docker, command: """
            set -e
            docker --version
            docker buildx version
            docker compose version
            echo 'services: { app: { image: example } }' > "$TMPDIR/compose.yaml"
            docker compose -f "$TMPDIR/compose.yaml" config --services
            docker ps 2>&1 && exit 8 || [[ $? == 1 ]]
            docker compose ps 2>&1 && exit 9 || [[ $? == 1 ]]
            """)
        #expect(text.contains(docker.cli == "/bin/echo" ? "--version" : "Docker version"))
        #expect(text.contains(docker.buildxPath == nil ? "version\n" : "github.com/docker/buildx "))
        #expect(text.contains(docker.composePath == nil ? "config --services" : "\napp\n"))
        #expect(text.components(separatedBy: "Local Docker engine unavailable").count == 3)
        #expect(!text.contains("operation not permitted"))
    }

    private func sandboxOutput(_ docker: ProjectDockerSession, command: String) throws -> String {
        let launch = try NativeTerminalSandbox.launch(
            command: command, root: root, readOnly: true, restrictToWorkspace: true, docker: docker
        )
        if docker.socketPath == nil {
            #expect(!launch.arguments.contains { $0.contains("PROJECT_SOCKET") })
        }
        defer { try? FileManager.default.removeItem(at: launch.scratchDirectory) }
        let scratch = launch.scratchDirectory.path
        // With no installed plugin, echo its argv to check the same routing offline.
        try ProjectCompose.install(directory: scratch, cli: docker.cli, compose: docker.composePath ?? "/bin/echo",
                                   buildx: docker.buildxPath ?? "/bin/echo", socket: docker.socketPath)
        var env = ["PATH": "/usr/bin:/bin", "HOME": scratch, "TMPDIR": scratch]
        docker.configure(&env)
        env["PATH"] = scratch + "/bin:" + (env["PATH"] ?? "")
        let process = Process()
        process.environment = env
        process.currentDirectoryURL = root
        process.executableURL = launch.executableURL
        process.arguments = launch.arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return text
    }

    @Test
    func deploymentSelectsOnlyRequestedServicesResourcesAndDependencies() throws {
        let api = ProjectDockerAPI(project: root, writable: true) { path in
            switch path {
            case "/volumes": return Data(#"{"Volumes":[]}"#.utf8)
            case "/networks", "/containers/json?all=1": return Data("[]".utf8)
            default: throw ProjectDockerAPI.Failure.denied
            }
        }
        let model = Data(#"""
        {"name":"demo","services":{
          "app":{"image":"app","depends_on":{"cache":{}},"networks":{"front":null}},
          "cache":{"image":"cache","depends_on":{"db":{}}},
          "db":{"image":"db","volumes":[{"type":"volume","source":"data","target":"/data"}]},
          "other":{"image":"other","privileged":true,"post_start":[{"command":"unrelated"}]}
        },"networks":{"front":{},"default":{},"unused":{"driver":"host"}},
          "volumes":{"data":{},"unused":{"driver":"other"}}}
        """#.utf8)
        func resolve(_ argv: [String]) throws -> Object {
            let result = try compose.resolve(model, args: compose.command(argv), api: api)
            return try #require(JSONSerialization.jsonObject(with: result.config) as? Object)
        }
        func keys(_ model: Object, _ field: String) -> [String] {
            (model[field] as? Object ?? [:]).keys.sorted()
        }
        let full = try resolve(["up","app"])
        #expect(keys(full, "services") == ["app","cache","db"])
        #expect(keys(full, "networks") == ["default","front"])
        #expect(keys(full, "volumes") == ["data"])
        for argv in [["up","--no-deps","app"], ["run","--no-deps","app","other","--privileged"]] {
            let scoped = try resolve(argv)
            #expect(keys(scoped, "services") == ["app"])
            #expect(keys(scoped, "networks") == ["front"])
            #expect(scoped["volumes"] == nil)
            #expect((scoped["services"] as? [String: Object])?["app"]?["depends_on"] == nil)
        }
        #expect(throws: ProjectCompose.Rejected.self) { try resolve(["up"]) }
        #expect(throws: ProjectCompose.Rejected.self) { try resolve(["up","--no-deps","other"]) }
        #expect(throws: ProjectCompose.Rejected.self) { try resolve(["up","unknown"]) }
    }

    @Test
    func readOnlyQueriesAndOneOffContainersRejectHostOptions() throws {
        let readOnly = ProjectCompose(root: root.path, peers: [], cli: "", engine: "", writable: false)
        let api = ProjectDockerAPI(project: root, writable: true) { path in
            #expect(path == "/networks" || path == "/containers/json?all=1")
            return Data("[]".utf8)
        }
        #expect(try readOnly.command(["port","api","80","--protocol","tcp"]) == ["port","--protocol=tcp","api","80"])
        for args in [["port","svc","-1"],["port","svc","80","--host=x"],["port","--index=0","svc","80"]] {
            #expect(throws: ProjectCompose.Rejected.self) { try readOnly.command(args) }
        }
        #expect(throws: ProjectCompose.Rejected.self) { try readOnly.containerRunArguments(["image"], api: api) }
        #expect(throws: ProjectCompose.Rejected.self) { try readOnly.containerRunArguments(["image"], api: api, createOnly: true) }
        #expect(throws: ProjectDockerAPI.Failure.self) {
            try compose.containerRunArguments(["--network","container:id","image"], api: api)
        }
        for args in [["-v","/tmp:/tmp"], ["--mount","type=bind"], ["--privileged"], ["--env-file","file"],
                     ["--network=host"], ["--network","foreign"],
                     ["--security-opt=seccomp=unconfined"], ["--cap-add=SYS_ADMIN"], ["--pid=host"], ["--label","com.chatos.run-owner=fake"], ["--label","com.docker.compose.project=foreign"]] {
            #expect(throws: ProjectCompose.Rejected.self) { try compose.containerRunArguments(args + ["image"], api: api) }
            #expect(throws: ProjectCompose.Rejected.self) { try compose.containerRunArguments(args + ["image"], api: api, createOnly: true) }
        }
        let argv = try compose.containerRunArguments(["--rm","-i","--network=none","image","--privileged"], api: api)
        #expect(Array(argv.suffix(3)) == ["--","image","--privileged"])
    }

    @Test
    func cleanupRequiresAnEmptyOwnedBridge() throws {
        let id = String(repeating: "a", count: 64)
        func engine(owner: String, internalOnly: Bool = true, empty: Bool = true) throws -> ProjectDockerAPI {
            let labels = ["com.docker.compose.project": "demo", "com.docker.compose.network": "front",
                          "com.chatos.project-root": ProjectCompose.rootKey(owner)]
            let network: Object = ["Id": id, "Name": "demo_front", "Scope": "local", "Driver": "bridge",
                                   "Internal": internalOnly, "Labels": labels, "Containers": empty ? [:] : ["other": [:]]]
            let response = try JSONSerialization.data(withJSONObject: network)
            return ProjectDockerAPI(project: root, writable: true) { path in
                if path == "/containers/json?all=1" { return Data("[]".utf8) }
                if path == "/networks" { return Data("[".utf8) + response + Data("]".utf8) }
                #expect(path == "/networks/" + id)
                return response
            }
        }
        let good = try engine(owner: root.path)
        let ordinary = try engine(owner: root.path, internalOnly: false)
        #expect(try compose.removeNetworkArguments([id], api: ordinary) == ["network","rm",id])
        #expect(try compose.removeNetworkArguments([id], api: good) == ["network","rm",id])
        for ref in [String(id.prefix(12)), "demo_front"] {
            #expect(try compose.removeNetworkArguments([ref], api: good) == ["network","rm",id])
        }
        for other in [try engine(owner: root.path + "-other"),
                      try engine(owner: root.path, empty: false)] {
            #expect(throws: ProjectCompose.Rejected.self) { try compose.removeNetworkArguments([id], api: other) }
        }
    }

    @Test
    func loggingDriverVisibleOnlyInOwningProjectWithoutOptionsOrHostPaths() throws {
        let labels = ["com.docker.compose.project.working_dir": root.path,
                      "com.docker.compose.project.config_files": root.appendingPathComponent("compose.yaml").path]
        for directory in [root, root.appendingPathComponent("unrelated")] {
            let api = ProjectDockerAPI(project: directory, peers: [root.path]) { _ in throw ProjectDockerAPI.Failure.denied }
            for driver in ["none", "json-file", "local", "invalid/hidden"] {
                let logging: Object = ["Type": driver, "Config": ["token":"hidden"]]
                let info: Object = ["HostConfig": ["LogConfig": logging], "LogPath": "/hidden"]
                let response = try api.inspectService(("id", info, labels), mounts: [])
                let json = try #require(JSONSerialization.jsonObject(with: response.body) as? Object)
                let host = try #require(json["HostConfig"] as? Object)
                let result = host["LogConfig"] as? [String: String]
                #expect(!String(decoding: response.body, as: UTF8.self).contains("hidden"))
                if directory == root && !driver.contains("/") {
                    #expect(result == ["Type": driver])
                } else {
                    #expect(host["LogConfig"] == nil)
                }
            }
        }
    }

    @Test
    func inspectionScopesFlagsWorkingDirectoryAndLaunchArguments() throws {
        let working = root.appendingPathComponent("nested").path
        let labels = ["com.docker.compose.project": "demo", "com.docker.compose.service": "app",
                      "com.docker.compose.project.working_dir": working, "com.docker.compose.project.config_files": "-",
                      "com.chatos.project-root": ProjectCompose.rootKey(root.path),
                      "com.chatos.compose-owner": ProjectCompose.managedName(root: root.path, name: "demo")]
        let entry = ["java","-Xmx128m","-cp","/lib:/app/*:/app","org.example.Main"]
        func config(_ writable: Bool, _ args: [String], _ directory: URL) throws -> Object {
            let api = ProjectDockerAPI(project: directory, writable: writable) { _ in throw ProjectDockerAPI.Failure.denied }
            let container: Object = ["Config": ["Entrypoint": args, "Env": ["LOCAL_ENABLED=1","OTHER=false",
                "PASSWORD=1","SECRET=0","MY_TOKEN=true","PRIVATE_KEY=0","URL=private","CONNECTION=hidden"]]]
            let response = try api.inspectService(("id",container,labels), mounts: [])
            let json = try #require(JSONSerialization.jsonObject(with: response.body) as? Object)
            return try #require(json["Config"] as? Object)
        }
        let visible = try config(true, entry, root)
        #expect(visible["Env"] as? [String] == ["LOCAL_ENABLED=1","OTHER=false"])
        #expect(visible["Entrypoint"] as? [String] == entry)
        #expect((visible["Labels"] as? [String: String])?["com.docker.compose.project.working_dir"] == working)
        for args in [["sh","-c","echo hidden"], ["app","--password","hidden"], entry + ["hidden"],
                     ["nginx","-g","daemon off; env SECRET=hidden;"]] {
            #expect(try config(true, args, root)["Entrypoint"] == nil)
        }
        let readOnly = try config(false, entry, root)
        #expect((readOnly["Labels"] as? [String: String])?["com.docker.compose.project.working_dir"] == working)
        #expect(readOnly["Env"] == nil && readOnly["Entrypoint"] == nil)
        for writable in [true, false] {
            let hidden = try config(writable, entry, root.appendingPathComponent("other"))
            #expect(hidden["Env"] == nil)
            #expect(hidden["Entrypoint"] == nil)
            #expect((hidden["Labels"] as? [String: String])?["com.docker.compose.project.working_dir"] == nil)
        }
    }
}
