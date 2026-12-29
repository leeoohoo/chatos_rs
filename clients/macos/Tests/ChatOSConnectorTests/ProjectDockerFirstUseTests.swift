import Foundation
import Testing
@testable import ChatOSConnector

struct ProjectDockerFirstUseTests {
    typealias Object = ProjectDockerAPI.Object
    private let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().resolvingSymlinksInPath()

    @Test
    func buildValidatesBuildInputsWithoutPassingRuntimePathsOrSecrets() throws {
        let compose = ProjectCompose(root: project.path, peers: [], cli: "", engine: "", writable: true)
        let api = ProjectDockerAPI(project: project, writable: true) { path in
            #expect(["/containers/json?all=1","/images/json?all=1"].contains(path))
            return Data("[]".utf8)
        }
        func model(context: String) throws -> Data {
            let service: Object = ["image": "sample:local", "build": ["context":context,"dockerfile":"Dockerfile"],
                "environment": ["RUNTIME":"private-value"], "post_start":[["command":"hook"]],
                "volumes":[["type":"bind","source":project.path + "/pending","target":"/data"]]]
            return try JSONSerialization.data(withJSONObject: ["name":"demo","services":["app":service]] as Object)
        }
        let safe = try model(context: project.path)
        for args in [["build"], ["build","app"]] {
            let result = try compose.resolve(safe, args: args, api: api)
            let json = try #require(JSONSerialization.jsonObject(with: result.config) as? Object)
            let app = try #require((json["services"] as? [String: Object])?["app"])
            #expect(app["build"] != nil && app["volumes"] == nil && app["environment"] == nil && app["post_start"] == nil)
        }
        #expect(throws: ProjectCompose.Rejected.self) {
            try compose.resolve(model(context: "/"), args: ["build","app"], api: api)
        }
        #expect(throws: ProjectCompose.Rejected.self) {
            try compose.resolve(safe, args: ["up","--no-build","app"], api: api)
        }
    }

    @Test
    func reusingExistingImageNeverGrantsPermissionToRebuildIt() throws {
        let compose = ProjectCompose(root: project.path, peers: [], cli: "", engine: "", writable: true)
        let api = ProjectDockerAPI(project: project, writable: true) { path in
            if path == "/containers/json?all=1" { return Data("[]".utf8) }
            #expect(path == "/images/json?all=1")
            return Data(#"[{"RepoTags":["sample:local"],"Labels":{"com.docker.compose.project":"other"}}]"#.utf8)
        }
        let service: Object = ["image": "sample:local", "build": ["context": project.path, "dockerfile": "Dockerfile"],
                               "pull_policy":"never", "network_mode":"none"]
        let model = try JSONSerialization.data(withJSONObject: ["name":"demo","services":["init":service]] as Object)
        for argv in [["run","--rm","--no-deps","-T","init"], ["create","--no-build","init"], ["up","--no-build"]] {
            let result = try compose.resolve(model, args: compose.command(argv), api: api)
            let json = try #require(JSONSerialization.jsonObject(with: result.config) as? Object)
            let spec = try #require((json["services"] as? [String: Object])?["init"])
            #expect(spec["build"] == nil)
            #expect(spec["image"] as? String == "sample:local")
        }
        for argv in [["build","init"],["up","--build","init"],["run","--build","init"]] {
            #expect(throws: ProjectDockerAPI.Failure.self) {
                try compose.resolve(model, args: compose.command(argv), api: api)
            }
        }
    }

    @Test
    func exactImageIDAndHiddenLayersOnlyReturnScopedMetadata() throws {
        let id = "sha256:" + String(repeating: "a", count: 64)
        let labels = ["com.chatos.project-root": ProjectCompose.rootKey(project.path),
                      "com.docker.compose.service": "demo", "secret": "hidden"]
        let config: Object = ["Entrypoint": ["/app"], "Labels": labels, "Env":["SECRET=hidden"], "Cmd":["hidden"]]
        let info = try JSONSerialization.data(withJSONObject: ["Id":id, "Config":config] as Object)
        let list = try JSONSerialization.data(withJSONObject: [["Id":id],["Id":id]])
        for (directory, writable) in [(project,true),(project,false),(project.deletingLastPathComponent(),true)] {
            let api = ProjectDockerAPI(project: directory, writable: writable) { path in
                if path == "/images/json?all=1" { return list }
                if path == "/images/json" { return Data("[]".utf8) }
                #expect(path == "/images/\(id)/json")
                return info
            }
            for ref in [id,String(id.dropFirst(7)),String(id.dropFirst(7).prefix(12))] {
                let response = api.respond(method:"GET", target:"/images/\(ref)/json")
                #expect(response.status == "200 OK")
                let body = String(decoding: response.body, as: UTF8.self)
                #expect(!body.contains("hidden"))
                #expect(body.contains("Entrypoint") == (directory == project && writable))
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHATOS_FIRST_USE_FIXTURE"] != nil))
    func buildBeforeInitializationAndUseSameImageForDifferentService() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["CHATOS_FIRST_USE_FIXTURE"]))
        let name = try String(contentsOf: root.deletingLastPathComponent().appendingPathComponent("name"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(name.wholeMatch(of: /^chatos-smoke-[a-f0-9-]+$/) != nil)
        let result = try await NativeMCPTerminalStore().execute(
            command: """
            set -ex
            [[ ! -e pending ]]
            docker compose -p \(name)-cold -f build.yaml build service
            [[ ! -e pending ]]
            mkdir -p pending/state
            trap 'mv pending "completed-$RANDOM-$$"' EXIT
            printf ready >pending/option
            digest=$(docker image inspect \(name)-cold:local --format '{{.Id}}')
            [[ "$(docker image inspect "$digest" --format '{{.Id}}')" == "$digest" ]]
            docker image inspect "$digest" -f '{{.Config.Entrypoint}}' | grep -F docker-entrypoint.sh
            docker compose -f oneoff.yaml run --rm --no-deps -T bootstrap /etc/option | grep -x ready
            [[ "$(docker image inspect \(name)-cold:local --format '{{.Id}}')" == "$digest" ]]
            """, cwd: root, projectRoot: root, background: false, timeoutMilliseconds: 90_000,
            restrictToWorkspace: true, projectDocker: true
        )
        guard case let .object(fields) = result, case let .string(output) = fields["output"] else {
            Issue.record("Missing terminal response")
            return
        }
        #expect(fields["success"] == .bool(true), "\(output.suffix(1900))")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHATOS_TEST_LOCAL_TOOLCHAIN"] != nil))
    func localBuildToolsWorkWithFinderPath() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = try NativeTerminalSandbox.projectHome(workspace: root.path, readOnly: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let result = try await NativeMCPTerminalStore().execute(
            command: """
            # Keep the session wrapper in front of the Finder tool search path.
            [[ "$(command -v docker)" == "$TMPDIR/bin/docker" ]] || echo failure-docker
            export PATH="${PATH%%:*}:\(NativeMCPTerminalStore.projectSearchPath("/usr/bin:/bin:/usr/sbin:/sbin"))"
            echo 'class Demo { public static void main(String[] args) { System.out.println("jvm-ok"); } }' >Demo.java
            echo 'package main; func main(){}' >test.go
            echo 'events {} http { access_log off; }' >test.conf
            { javac --release 8 -d . Demo.java && java -cp . Demo; } || echo failure-jdk
            nginx -t -p "$PWD/" -c "$PWD/test.conf" -e stderr -g "pid $PWD/test.pid;" || echo failure-nginx
            GOENV=off GO111MODULE=off GOPROXY=off GOTOOLCHAIN=local CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -o demo test.go || echo failure-go
            node -e 'const {spawnSync}=require("node:child_process");const r=spawnSync("docker",["context","show"],{input:"",encoding:"utf8"}); if(r.stdout.trim()!=="default") process.exit(1)' || echo failure-node
            python3 -c 'import subprocess; assert subprocess.check_output(["docker","context","show"]).strip()==b"default"' || echo failure-python
            """, cwd: root, projectRoot: root, background: false, timeoutMilliseconds: 90_000,
            restrictToWorkspace: true, projectDocker: true
        )
        guard case let .object(fields) = result, case let .string(output) = fields["output"] else {
            Issue.record("Missing terminal response")
            return
        }
        #expect(!output.contains("failure-") && output.contains("jvm-ok"), "\(output.suffix(1600))")
    }
}
