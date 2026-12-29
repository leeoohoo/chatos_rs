import Foundation
import Testing
@testable import ChatOSConnector

struct ProjectDockerLifecycleTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHATOS_DOCKER_LIFECYCLE_FIXTURE"] != nil))
    func nativeStackKeepsItsContainerAndSupportsDiagnostics() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["CHATOS_DOCKER_LIFECYCLE_FIXTURE"]))
        let id = try #require(env["CHATOS_DOCKER_LIFECYCLE_ID"])
        let project = try #require(env["CHATOS_DOCKER_LIFECYCLE_NAME"])
        try #require(id.wholeMatch(of: /^[0-9a-f]{64}$/) != nil)
        try #require(project.wholeMatch(of: /^chatos-smoke-[a-f0-9-]+$/) != nil)
        func run(_ command: String, readOnly: Bool = false) async throws {
            let result = try await NativeMCPTerminalStore().execute(
                command: "set -ex\n" + command, cwd: root, projectRoot: root,
                background: false, timeoutMilliseconds: 60_000, readOnlyProject: readOnly,
                restrictToWorkspace: true, projectDocker: true
            )
            guard case let .object(fields) = result, case let .string(output) = fields["output"] else {
                Issue.record("Missing project terminal response")
                return
            }
            #expect(fields["success"] == .bool(true), "\(output.suffix(1200))")
        }
        try await run("""
            [[ "$(docker compose ps -a -q demo)" == "\(id)" ]]
            docker compose ps -a --format '{{.Service}} {{.State}}' | grep 'demo running'
            docker stop -t 5 \(id.prefix(12))
            docker start \(id.prefix(12))
            docker compose stop demo
            docker compose start demo
            docker restart -t 5 \(id)
            docker compose restart demo
            [[ "$(docker compose ps -q demo)" == "\(id)" ]]
            """)
        try await run("""
            [[ "$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' \(id))" == "$PWD" ]]
            [[ "$(docker ps --filter id=\(id) --format '{{.Label "com.docker.compose.project.working_dir"}}')" == "$PWD" ]]
            docker logs --tail 10 \(id) | grep 'project-service-running'
            docker compose logs --tail 2 demo | grep 'project-service-running'
            docker volume ls --filter label=com.docker.compose.project=\(project) -q | grep '\(project)_cache'
            [[ "$(docker ps -aq --no-trunc --filter volume=\(project)_cache)" == "\(id)" ]]
            [[ "$(docker volume inspect \(project)_cache -f '{{.Name}}')" == \(project)_cache ]]
            docker inspect \(id) -f '{{range .Mounts}}{{.Name}}{{end}}' | grep -F '\(project)_cache'
            docker images --format '{{.Repository}}:{{.Tag}}' | grep redis:7-alpine
            docker image inspect redis:7-alpine --format '{{.Id}}' | grep sha256:
            docker events --since 5m --until 1s --filter label=com.docker.compose.project=\(project) --format '{{.Actor.ID}}' | grep '\(id)'
            if docker stop \(id); then exit 51; fi
            if docker compose stop demo; then exit 52; fi
            [[ "$(docker compose ps -q demo)" == "\(id)" ]]
            """, readOnly: true)
    }
}

extension ProjectDockerLifecycleTests {
    private static let id = String(repeating: "a", count: 64)
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().resolvingSymlinksInPath().path

    private func adapter(
        writable: Bool = true, project: String = "demo", config: String = root + "/compose.yaml",
        bind: String = root, privileged: Bool = false, mixed: Bool = false, allowPost: Bool = false, expected: String = "start"
    ) -> ProjectDockerAPI {
        let id = Self.id
        let labels = [
            "com.docker.compose.project": project, "com.docker.compose.service": "demo",
            "com.docker.compose.project.working_dir": Self.root,
            "com.docker.compose.project.config_files": config
        ]
        let other = String(repeating: "b", count: 64)
        return ProjectDockerAPI(project: URL(fileURLWithPath: Self.root), writable: writable, post: { path in
            if !allowPost { Issue.record("Unexpected Docker write") }
            #expect(path == "/containers/\(id)/\(expected)")
            return 204
        }) { path in
            let data: Any
            switch path {
            case "/containers/json?all=1":
                var rows: [ProjectDockerAPI.Object] = [["Id": id, "Names": ["/demo"], "Labels": labels]]
                if mixed {
                    var outside = labels
                    outside["com.docker.compose.project.working_dir"] = Self.root + "-other"
                    rows.append(["Id": other, "Names": ["/other"], "Labels": outside])
                }
                data = rows
            case "/containers/\(id)/json":
                data = ["Id": id, "Config": ["Labels": labels], "HostConfig": ["Privileged": privileged],
                        "Mounts": [["Type": "bind", "Source": bind]]] as ProjectDockerAPI.Object
            default:
                Issue.record("Unexpected engine path \(path)")
                throw ProjectDockerAPI.Failure.denied
            }
            return try JSONSerialization.data(withJSONObject: data)
        }
    }

    @Test
    func onlyEligibleExistingContainersReachEngineByFullID() throws {
        let api = adapter(allowPost: true)
        for ref in ["demo", String(Self.id.prefix(12)), Self.id] {
            let result = api.respond(method: "POST", target: "/v1.55/containers/\(ref)/start")
            #expect(result.status == "204 No Content")
        }
        let managed = ProjectCompose.managedName(root: Self.root, name: "demo")
        let owned = adapter(project: managed, config: "-", allowPost: true)
        #expect(owned.respond(method: "POST", target: "/containers/demo/start").status == "204 No Content")
        for rejected in [adapter(writable: false), adapter(config: "-"), adapter(privileged: true),
                         adapter(bind: "/private/tmp"), adapter(config: Self.root + "-other/compose.yaml"),
                         adapter(config: Self.root + "/compose.yaml,/etc/other.yaml")] {
            #expect(rejected.respond(method: "POST", target: "/containers/demo/start").status == "403 Forbidden")
        }
        for action in ["pause","unpause","kill","kill?signal=USR1","stop?t=-1","stop?t=90","restart?signal=KILL"] {
            let route = "/containers/demo/" + action
            #expect(adapter(allowPost: true, expected: action).respond(method: "POST", target: route).status == "204 No Content")
            for denied in [adapter(writable: false), adapter(config: "/other/compose.yaml"), adapter(privileged: true)] {
                #expect(denied.respond(method: "POST", target: route).status == "403 Forbidden")
            }
        }
        for target in ["/containers/demo/start?checkpoint=x","/containers/demo/exec","/containers/demo/kill?signal=x%26t=3",
                       "/containers/demo/stop?t=-2","/containers/demo/pause?signal=KILL","/containers/create"] {
            let reply = adapter().respond(method: "POST", target: target)
            #expect(reply.status == "403 Forbidden")
            #expect(!String(decoding: reply.body, as: UTF8.self).contains("read-only"))
        }
    }

    @Test
    func composeResolvesExistingStacksWithoutCreatingOrReplacingAnything() throws {
        let compose = ProjectCompose(root: Self.root, peers: [], cli: "", engine: "", writable: true)
        let readOnly = ProjectCompose(root: Self.root, peers: [], cli: "", engine: "", writable: false)
        let config = Data(#"{"name":"demo","services":{"demo":{"image":"test","post_start":[{"command":"hidden"}]}}}"#.utf8)
        for op in ["start","restart","stop"] {
            #expect(throws: ProjectCompose.Rejected.self) { try readOnly.command([op]) }
            let (name, json, _) = try compose.resolve(config, args: [op], api: adapter())
            #expect(name == "demo")
            #expect(!String(decoding: json, as: UTF8.self).contains("hidden"))
            #expect(throws: ProjectCompose.Rejected.self) { try compose.resolve(config, args: [op], api: adapter(mixed: true)) }
        }
        #expect(throws: ProjectCompose.Rejected.self) { try compose.resolve(config, args: ["up"], api: adapter()) }
        let single = Data(#"{"name":"demo","services":{"other":{"image":"local"}}}"#.utf8)
        let args = try compose.command(["up","--no-deps","other"])
        _ = try compose.resolve(single, args: args, api: adapter(privileged: true))
        #expect(throws: ProjectCompose.Rejected.self) { try compose.resolve(single, args: args, api: adapter(mixed: true)) }
        #expect(throws: ProjectCompose.Rejected.self) { try compose.command(["up","--pull","--privileged"]) }
        let cmd = try compose.command(["up","--pull","never","--no-deps","--no-start","demo"])
        #expect(cmd == ["up","--pull=never","--no-deps","--no-start","demo"])
        let safe = Data(#"{"name":"demo","services":{"demo":{"image":"test","network_mode":"none","pull_policy":"never","logging":{"driver":"json-file","options":{"max-size":"5m","max-file":"2"}}}}}"#.utf8)
        let (_, json) = try compose.checked(safe)
        #expect(String(decoding: json, as: UTF8.self).contains("pull_policy"))
        let remote = Data(#"{"name":"demo","services":{"demo":{"image":"test","logging":{"driver":"syslog"}}}}"#.utf8)
        #expect(throws: ProjectCompose.Rejected.self) { try compose.checked(remote) }
        let unsafe = Data(#"{"name":"demo","services":{"demo":{"image":"test","network_mode":"host"}}}"#.utf8)
        #expect(throws: ProjectCompose.Rejected.self) { try compose.checked(unsafe) }
    }
}
