import Foundation
import Testing
@testable import ChatOSConnector

struct ProjectDockerTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHATOS_COMPOSE_FIXTURE"] != nil))
    func composeRoundTripThroughProjectTerminal() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["CHATOS_COMPOSE_FIXTURE"]))
        let terminal = NativeMCPTerminalStore()
        let result = try await terminal.execute(
            command: """
            set -e
            docker compose version
            docker compose config --quiet
            docker compose build
            docker compose up -d --pull never --no-build --no-deps demo
            [[ "$(docker compose port demo 80)" == 127.0.0.1:39851 ]]
            [[ "$(docker compose port --index 1 --protocol=tcp demo 80)" == 127.0.0.1:39851 ]]
            docker compose ps --format '{{.Service}} {{.State}}' | grep 'demo running'
            cid=$(docker compose ps -q demo)
            [[ -n "$cid" ]]
            docker ps --filter publish=39851 --no-trunc -q | grep -x "$cid"
            docker ps --filter expose=80 --no-trunc -q | grep -x "$cid"
            docker ps --filter id="$cid" --format '{{.Networks}}' | grep '_default'
            docker stop -t 5 "$cid"
            docker compose start demo
            [[ "$(docker compose ps -q demo)" == "$cid" ]]
            curl --retry 5 --retry-connrefused -sSfL --data '' http://127.0.0.1:39851/login
            docker compose logs --tail 3
            docker compose stop
            """,
            cwd: root, projectRoot: root, background: false, restrictToWorkspace: true, projectDocker: true
        )
        guard case let .object(fields) = result, case let .string(output) = fields["output"] else {
            Issue.record("Missing terminal output")
            return
        }
        #expect(fields["success"] == .bool(true), "\(output.suffix(700))")
        #expect(output.contains("Isolated sign-in OK"))
    }

    @Test
    func composeUsesOnlyProjectPathsAndRespectsForegroundMode() throws {
        let parent = NativePluginSandboxProfile.canonicalPath(FileManager.default.temporaryDirectory.path)
        let root = URL(fileURLWithPath: parent).appendingPathComponent(UUID().uuidString)
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try manager.createSymbolicLink(at: root.appendingPathComponent("escape"), withDestinationURL: root.deletingLastPathComponent())
        let writable = ProjectCompose(root: root.path, peers: [], cli: "", engine: "", writable: true)
        let readOnly = ProjectCompose(root: root.path, peers: [], cli: "", engine: "", writable: false)
        #expect(throws: ProjectCompose.Rejected.self) { try readOnly.command(["up", "-d"]) }
        #expect(throws: ProjectCompose.Rejected.self) { try writable.command(["build", "--ssh", "default"]) }
        #expect(try writable.command(["up", "--build"]) == ["up", "--build"])
        func model(_ fields: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["name": "demo", "services": ["web": fields]])
        }
        let valid = try model(["build": ["context": root.path, "dockerfile": "Dockerfile"],
                               "ports": [["host_ip": "127.0.0.1", "target": 80]]])
        let (name, _) = try writable.checked(valid)
        #expect(name == "demo")
        for fields: [String: Any] in [
            ["image": "app", "privileged": true], ["image": "app", "ports": [["target": 80, "host_ip": "invalid"]]],
            ["image": "app", "volumes": [["type":"bind", "source":"/", "target":"/host"]]],
            ["build": ["context": root.path + "/escape", "dockerfile": "Dockerfile"]],
            ["build": ["context": root.path, "dockerfile": "../Dockerfile"]]
        ] {
            let bad = try model(fields)
            #expect(throws: ProjectCompose.Rejected.self) { try writable.checked(bad) }
        }
    }

    @Test
    func localServicesAreVisibleButOnlyProjectFilesAndProcessesAreAccessible() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let outside = root.appendingPathExtension("other")
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try manager.createSymbolicLink(at: root.appendingPathComponent("escape"), withDestinationURL: root.deletingLastPathComponent())
        let id = String(repeating: "a", count: 64)
        let other = String(repeating: "b", count: 64)
        let api = ProjectDockerAPI(project: root) { path in
            func labels(_ directory: URL) -> [String: String] {
                ["com.docker.compose.project": "demo", "com.docker.compose.service": "api",
                 "com.docker.compose.project.working_dir": directory.path,
                 "com.docker.compose.project.config_files": directory.appendingPathComponent("compose.yaml").path,
                 "secret": "hidden"]
            }
            let mounts = [
                ["Type": "bind", "Source": "/host_mnt" + root.path, "Destination": "/data"],
                ["Type": "bind", "Source": outside.path, "Destination": "/data/private"],
            ]
            let data: Any
            switch path {
            case "/containers/json", "/containers/json?all=1":
                data = [
                    ["Id": id, "Labels": labels(root), "Names": ["/api"], "Mounts": mounts, "Command": "hidden"],
                    ["Id": other, "Names": ["/other"], "State": "running", "Ports": [["PublicPort": 12345]],
                     "Labels": labels(outside), "Mounts": mounts, "Command": "hidden"],
                    ["Id": "escape", "Labels": labels(root.appendingPathComponent("escape")), "Mounts": mounts],
                    ["Id": "standalone", "Labels": NSNull(), "Mounts": mounts]
                ] as [ProjectDockerAPI.Object]
            case "/containers/\(id)/json":
                data = ["Id": id, "Mounts": mounts, "Config": ["Labels": labels(root), "Env": ["secret=hidden"]] as ProjectDockerAPI.Object] as ProjectDockerAPI.Object
            case "/containers/\(other)/json":
                data = ["Id": other, "Mounts": mounts, "State": ["Running": true, "Error": "hidden"],
                        "Config": ["Labels": labels(outside), "Env": ["secret=hidden"]] as ProjectDockerAPI.Object] as ProjectDockerAPI.Object
            case "/containers/\(id)/top?ps_args=-eo%20pid%2Ccomm%2Cargs":
                data = ["Processes": [["11", "app", "app --password hidden /data/app.bin"]]]
            default:
                Issue.record("Unexpected engine request \(path)")
                throw ProjectDockerAPI.Failure.denied
            }
            return try JSONSerialization.data(withJSONObject: data)
        }
        for suffix in ["json", "api/json", "other/json", "aaaaaaaaaaaa/top"] {
            let response = api.respond(method: "GET", target: "/v1.55/containers/" + suffix)
            #expect(response.status == "200 OK")
            let body = String(decoding: response.body, as: UTF8.self)
            #expect(!body.contains("hidden"))
            #expect(!body.contains("private\""))
            #expect(!body.contains("config_files"))
            let key = "com.docker.compose.project.working_dir"
            if suffix == "json" {
                let rows = try #require(JSONSerialization.jsonObject(with: response.body) as? [ProjectDockerAPI.Object])
                #expect(rows.count == 4)
                #expect(body.contains("12345"))
                #expect(body.contains("other"))
                #expect((rows.first?["Labels"] as? [String: String])?[key] == api.root)
                for row in rows.dropFirst() {
                    #expect((row["Mounts"] as? [ProjectDockerAPI.Object])?.isEmpty == true)
                    #expect((row["Labels"] as? [String: String])?[key] == nil)
                }
            } else if suffix == "other/json" {
                #expect(!body.contains(key))
                #expect(body.contains(other))
                #expect(body.contains("Running"))
                #expect(!body.contains("Source"))
            } else if suffix.hasSuffix("top") { #expect(body.contains("app.bin")) }
            else {
                #expect(body.contains(id))
                #expect(body.contains(key))
            }
        }
        for target in ["/containers/other/top", "/containers/other/archive?path=/data/file", "/containers/other/logs", "/images/prune",
                       "/containers/api/archive?path=/data/../x", "/containers/api/archive?path=/data/private/file",
                       "/containers/api/archive?path=/data/escape/file", "/containers/json?filters=invalid",
                       "/containers/api/exec", "//localhost/containers/json"] {
            #expect(api.respond(method: "GET", target: target).status == "403 Forbidden")
        }
        for method in ["PUT", "POST", "DELETE", "PATCH"] {
            #expect(api.respond(method: method, target: "/containers/json").status == "403 Forbidden")
        }
    }

    @Test(arguments: [false, true], [false, true])
    func pipelinePreservesEarlierFailure(readOnly: Bool, scoped: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try await NativeMCPTerminalStore().execute(
            command: "(echo matched; exit 17) | grep matched", cwd: root, projectRoot: root,
            background: false, readOnlyProject: readOnly, restrictToWorkspace: scoped
        )
        guard case let .object(fields) = result else {
            Issue.record("Missing terminal response")
            return
        }
        #expect(fields["exit_code"] == .number(17))
        #expect(fields["success"] == .bool(false))
    }

    // Explicitly opt into reading a local Compose fixture. The command runs in
    // exactly the same sandbox and terminal store as a project-bound direct task.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHATOS_TEST_DOCKER_ROOT"] != nil))
    func realDockerCLIUsesProjectSocket() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["CHATOS_TEST_DOCKER_ROOT"]))
        let project = try #require(env["CHATOS_TEST_DOCKER_PROJECT"])
        let service = try #require(env["CHATOS_TEST_DOCKER_SERVICE"])
        let path = try #require(env["CHATOS_TEST_DOCKER_FILE"])
        let digest = try #require(env["CHATOS_TEST_DOCKER_SHA256"])
        try #require(project.wholeMatch(of: /^[a-zA-Z0-9_.-]+$/) != nil)
        try #require(service.wholeMatch(of: /^[a-zA-Z0-9_.-]+$/) != nil)
        try #require(path.wholeMatch(of: /^\/[a-zA-Z0-9_.\/-]+$/) != nil)
        try #require(digest.wholeMatch(of: /^[a-f0-9]{64}$/) != nil)
        let command = """
            set -e
            docker context show
            docker version --format '{{.Server.Version}}'
            cid=$(docker ps --filter 'label=com.docker.compose.project=\(project)' --filter 'label=com.docker.compose.service=\(service)' -q)
            [[ -n "$cid" ]] || exit 11
            docker inspect "$cid" --format '{{.State.Running}}' | grep true
            docker top "$cid" | grep -F '\(path)' >/dev/null
            docker cp "$cid:\(path)" - | /usr/bin/tar -xOf - | shasum -a 256 | grep -F '\(digest)'
            # Even a permitted container must not disclose its environment.
            docker inspect "$cid" --format '{{json .Config.Env}}' | grep -x null
            echo verified
            """
        let result = try await NativeMCPTerminalStore().execute(
            command: command, cwd: root, projectRoot: root,
            background: false, readOnlyProject: true, restrictToWorkspace: true, projectDocker: true
        )
        guard case let .object(fields) = result, case let .string(output) = fields["output"] else {
            Issue.record("Missing terminal output")
            return
        }

        #expect(fields["success"] == .bool(true), "\(output.prefix(500))")
        #expect(output.contains("verified"))
        let isolated = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: isolated, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: isolated) }
        let check = try await NativeMCPTerminalStore().execute(
            command: """
                set -e
                cid=$(docker ps --filter 'label=com.docker.compose.project=\(project)' --filter 'label=com.docker.compose.service=\(service)' -q | head -1)
                [[ -n "$cid" ]] || exit 12
                docker inspect "$cid" --format '{{.State.Running}} {{len .Mounts}} {{len .Config.Env}}'
                if docker top "$cid" >/dev/null 2>&1; then exit 13; fi
                if docker cp "$cid:\(path)" - >/dev/null 2>&1; then exit 14; fi
                """,
            cwd: isolated, projectRoot: isolated, background: false, readOnlyProject: true,
            restrictToWorkspace: true, projectDocker: true
        )
        guard case let .object(filtered) = check else {
            Issue.record("Missing second project response")
            return
        }
        #expect(filtered["success"] == .bool(true))
        #expect(filtered["stdout"] == .string("true 0 0\n"))
    }
}
