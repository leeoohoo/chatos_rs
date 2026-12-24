import Foundation
import Testing
@testable import ChatOSConnector

struct ProjectDockerDeploymentTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHATOS_DOCKER_DEPLOY_FIXTURE"] != nil))
    func updateOneServiceAndVerifyFromSelectedPeer() async throws {
        let base = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["CHATOS_DOCKER_DEPLOY_FIXTURE"]))
        let name = try String(contentsOf: base.appendingPathComponent("name"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(name.wholeMatch(of: /^chatos-smoke-[a-f0-9-]+$/) != nil)
        let origin = base.appendingPathComponent("origin")
        let client = base.appendingPathComponent("client")
        let db = try String(contentsOf: base.appendingPathComponent("db-id"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(db.wholeMatch(of: /^[0-9a-f]{64}$/) != nil)
        func run(_ root: URL, _ command: String, peers: [String] = [], readOnly: Bool = false) async throws {
            let result = try await NativeMCPTerminalStore().execute(
                command: "set -ex\n" + command, cwd: root, projectRoot: root,
                background: false, timeoutMilliseconds: 90_000, readOnlyProject: readOnly,
                restrictToWorkspace: true, projectDocker: true, composeReadRoots: peers
            )
            guard case let .object(fields) = result, case let .string(output) = fields["output"] else {
                Issue.record("Missing project terminal response")
                return
            }
            try #require(fields["success"] == .bool(true), "\(output.suffix(2000))")
        }
        try await run(origin, """
            docker info -f '{{.OSType}}/{{.Architecture}}' | grep linux
            [[ "$(docker compose ps -q db)" == "\(db)" ]]
            [[ "$(docker compose exec -T db redis-cli get persist)" == untouched ]]
            [[ "$(printf 'hello' | docker exec -i \(db) cat)" == hello ]]
            if docker container exec \(db) sh -c 'echo stdout; echo stderr >&2; exit 37' >out 2>err; then exit 51; else [[ "$?" == 37 ]]; fi
            grep -x stdout out
            grep -x stderr err
            if docker exec --privileged \(db) true; then exit 52; fi
            old=$(docker compose ps -q edge)
            docker compose up -d --no-deps --force-recreate --no-build edge
            new=$(docker compose ps -q edge)
            [[ -n "$new" && "$old" != "$new" ]]
            [[ "$(docker compose ps -q db)" == "\(db)" ]]
            [[ "$(docker exec \(db) redis-cli get persist)" == untouched ]]
            [[ "$(docker compose exec -T edge redis-cli ping)" == PONG ]]
            """)
        try await run(origin, """
            if docker exec \(db) true; then exit 61; fi
            if docker compose exec -T db true; then exit 62; fi
            if docker compose create db; then exit 63; fi
            if docker compose up -d --no-deps edge; then exit 64; fi
            """, readOnly: true)
        try await run(client, """
            if docker network inspect \(name)-origin_front; then exit 71; fi
            if docker compose -p \(name)-client --profile test create --no-build --no-recreate probe; then exit 72; fi
            """)
        try await run(client, """
            if docker exec \(db) true; then exit 73; fi
            docker network inspect \(name)-origin_front --format '{{.Internal}} {{len .Containers}}' | grep 'true 2'
            docker compose -p \(name)-client --profile test create --no-build --no-recreate probe
            id=$(docker container inspect \(name)-client-probe-1 --format '{{.Id}}')
            docker start "$id"
            docker exec "$id" echo checked | grep checked
            docker network inspect \(name)-origin_front --format '{{len .Containers}}' | grep 3
            docker stop -t 2 "$id"
            docker rm "$id"
            printf 'input passed' | docker compose run --rm --no-deps -T task cat | grep -x 'input passed'
            docker compose -p \(name)-build -f build.yaml build demo
            docker compose -p \(name)-build -f build.yaml build demo
            docker image inspect \(name)-demo:local --format '{{.Id}}' | grep sha256
            """, peers: [origin.path])
    }
}

extension ProjectDockerDeploymentTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().resolvingSymlinksInPath()

    @Test
    func hostFlagsAreRejectedBeforeAnyDockerRequest() throws {
        let compose = ProjectCompose(root: Self.root.path, peers: [], cli: "", engine: "", writable: true)
        let api = ProjectDockerAPI(project: Self.root, writable: true) { _ in
            Issue.record("Unexpected Docker access")
            throw ProjectDockerAPI.Failure.denied
        }
        for flag in ["--privileged","--env-file","--detach","--context","--host","-v","-p"] {
            #expect(throws: ProjectCompose.Rejected.self) {
                try compose.execArguments([flag,"file","id","true"], project: nil, api: api)
            }
            #expect(throws: ProjectCompose.Rejected.self) { try compose.command(["run",flag,"file","service"]) }
        }
        #expect(throws: ProjectCompose.Rejected.self) {
            try compose.execArguments(["--env","HOME","id","true"], project: nil, api: api)
        }
        #expect(throws: ProjectCompose.Rejected.self) { try compose.removeArguments(["-f","id"], api: api) }
        #expect(throws: ProjectCompose.Rejected.self) { try compose.command(["up","--remove-orphans"]) }
        #expect(throws: ProjectCompose.Rejected.self) { try compose.command(["down","-v"]) }
    }

    @Test
    func bridgesRequireSelectedOwnerAndRealEndpoint() throws {
        let peer = Self.root.deletingLastPathComponent().appendingPathComponent("other")
        let api = ProjectDockerAPI(project: Self.root, peers: [peer.path]) { _ in throw ProjectDockerAPI.Failure.denied }
        let networkID = String(repeating: "a", count: 64)
        var bridge: ProjectDockerAPI.Object = [
            "Id": networkID, "Driver": "bridge", "Scope": "local", "Name": "demo_default",
            "Labels": ["com.docker.compose.project":"demo","com.docker.compose.network":"default"]
        ]
        func member(_ directory: URL, _ id: String) -> ProjectDockerAPI.Object {
            ["Labels": ["com.docker.compose.project":"demo","com.docker.compose.service":"server",
                        "com.docker.compose.project.working_dir":directory.path,
                        "com.docker.compose.project.config_files":directory.appendingPathComponent("compose.yaml").path],
             "NetworkSettings": ["Networks": ["demo_default":["NetworkID":id]]]]
        }
        let good = member(peer, networkID)
        #expect(api.selectedBridge(bridge, rows: [good]))
        #expect(!api.selectedBridge(bridge, rows: []))
        #expect(!api.selectedBridge(bridge, rows: [member(peer, "wrong")]))
        #expect(!api.selectedBridge(bridge, rows: [good,member(peer.deletingLastPathComponent(),networkID)]))
        bridge["Driver"] = "host"
        #expect(!api.selectedBridge(bridge, rows: [good]))
    }

    @Test
    func sharedResourcesAreReusedWithoutChangingIsolationOrMountingHostVolumes() throws {
        let api = ProjectDockerAPI(project: Self.root) { path in
            switch path {
            case "/networks":
                return Data(#"[{"Name":"demo_front","Scope":"local","Driver":"bridge","Internal":true,"Labels":{"com.docker.compose.project":"demo","com.docker.compose.network":"front"}}]"#.utf8)
            case "/volumes":
                return Data(#"{"Volumes":[{"Name":"demo_db","Scope":"local","Driver":"local","Options":{"type":"none","o":"bind"},"Labels":{"com.docker.compose.project":"demo","com.docker.compose.volume":"db"}}]}"#.utf8)
            default: throw ProjectDockerAPI.Failure.denied
            }
        }
        var model: ProjectDockerAPI.Object = ["networks":["front":["internal":true]]]
        try api.checkResources(&model, project: "demo", existing: true, rows: [])
        let network = (model["networks"] as? [String: ProjectDockerAPI.Object])?["front"]
        #expect(network?["external"] as? Bool == true)
        #expect(network?["name"] as? String == "demo_front")
        model = ["networks":["front":["internal":false]]]
        #expect(throws: ProjectDockerAPI.Failure.self) {
            try api.checkResources(&model, project: "demo", existing: true, rows: [])
        }
        model = ["volumes":["db":ProjectDockerAPI.Object()]]
        #expect(throws: ProjectDockerAPI.Failure.self) {
            try api.checkResources(&model, project: "demo", existing: true, rows: [])
        }
    }
}
