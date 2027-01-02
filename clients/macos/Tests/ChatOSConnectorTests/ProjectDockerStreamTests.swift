import Foundation
import Testing
@testable import ChatOSConnector

struct ProjectDockerStreamTests {
    @Test
    func deploymentSupportsOrdinaryMetadataWithoutGrantingOwnership() throws {
        let host = ProjectCompose(root: "/private/tmp/example", peers: [], cli: "", engine: "", writable: true)
        typealias Object = ProjectCompose.Object
        var services = [String: Object]()
        for i in 0...40 {
            services["svc\(i)"] = ["image": "app", "container_name": "demo-\(i)",
                                   "labels": ["team": "local"], "deploy": ["replicas": 1],
                                   "ports": [["target": 80, "published": "8080"], ["host_ip": "0.0.0.0", "target": 81]]]
        }
        func checked(_ spec: [String: Object]) throws -> Object {
            let json = try JSONSerialization.data(withJSONObject: ["name": "sample", "services": spec] as Object)
            let (_, data) = try host.checked(json)
            guard let model = try JSONSerialization.jsonObject(with: data) as? Object,
                  let services = model["services"] as? Object else { throw ProjectCompose.Rejected("Missing model") }
            return services
        }
        let result = try checked(services)
        #expect(result.count == 41)
        let first = try #require(result["svc0"] as? Object)
        let ports = try #require(first["ports"] as? [Object])
        #expect(ports.compactMap { $0["host_ip"] as? String } == ["127.0.0.1","0.0.0.0"])
        let labels = try #require(first["labels"] as? [String: String])
        #expect(labels["team"] == "local" && labels["com.chatos.project-root"] == ProjectCompose.rootKey(host.root))
        for key in ["com.chatos.project-root","com.docker.compose.project"] {
            services["svc0"]?["labels"] = [key: "foreign"]
            #expect(throws: ProjectCompose.Rejected.self) { try checked(services) }
        }
        let device: Object = ["resources": ["reservations": ["devices": [["capabilities": ["gpu"]]]]]]
        #expect(throws: ProjectCompose.Rejected.self) { try checked(["bad": ["image":"app", "deploy":device]]) }
        #expect(try host.command(["up"]) == ["up"])
        #expect(try host.command(["scale","app=2"]) == ["scale","app=2"])
        #expect(throws: ProjectCompose.Rejected.self) { try host.command(["scale","app=--context"]) }
    }

    @Test
    func scopedProjectIdentityAndEventRedaction() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().resolvingSymlinksInPath()
        let host = ProjectCompose(root: root.path, peers: [], cli: "", engine: "", writable: true)
        let api = ProjectDockerAPI(project: root, writable: true) { _ in throw ProjectDockerAPI.Failure.denied }
        let legacy = ProjectCompose.managedName(root: root.path, name: "demo")
        let id = String(repeating: "d", count: 64)
        let labels = [
            "com.docker.compose.project": legacy, "com.docker.compose.service": "worker",
            "com.docker.compose.project.working_dir": root.path,
            "com.docker.compose.project.config_files": "/private/tmp/chatos-run-\(UUID().uuidString)/compose.json",
            "com.docker.compose.oneoff": "False", "com.chatos.project-root": ProjectCompose.rootKey(root.path),
            "com.chatos.compose-owner": ProjectCompose.managedName(root: root.path, name: legacy),
            "private": "sensitive"
        ]
        let rows: [ProjectCompose.Object] = [["Id": id, "Labels": labels]]
        #expect(try host.stack(named: "demo", rows: [], api: api).0 == "demo")
        #expect(try host.stack(named: "demo", rows: rows, api: api).0 == legacy)
        var foreign = labels
        foreign["com.chatos.project-root"] = "another"
        #expect(!api.belongsToProject(foreign))
        #expect(throws: ProjectCompose.Rejected.self) {
            try host.stack(named: "demo", rows: rows + [["Id": "other", "Labels": foreign]], api: api)
        }
        func event(_ tags: [String:String]) throws -> Data {
            let actor: ProjectCompose.Object = ["ID": id, "Attributes": tags]
            return try JSONSerialization.data(withJSONObject: ["Type":"container", "Actor":actor,
                "Action":"exec_create: sensitive","status":"exec_create: sensitive"] as ProjectCompose.Object)
        }
        #expect(try api.visibleEvent(event(foreign)) == nil)
        let visible = try api.visibleEvent(event(labels))
        let data = try #require(visible)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("exec_create") && !text.contains("sensitive"))
        #expect(try host.command(["build","--build-arg","MODE=dev"]) == ["build","--build-arg=MODE=dev"])
        #expect(throws: ProjectCompose.Rejected.self) { try host.command(["build","--build-arg=HOME"]) }
        #expect(throws: ProjectCompose.Rejected.self) { try host.command(["run","--env=HOME","task"]) }
    }

    @Test
    func retainedLegacyVolumeIsReusedOnlyForTheSameProjectAndDeclaration() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().resolvingSymlinksInPath()
        let host = ProjectCompose(root: root.path, peers: [], cli: "", engine: "", writable: true)
        let legacy = ProjectCompose.managedName(root: root.path, name: "demo")
        let owner = ProjectCompose.rootKey(root.path)
        typealias Object = ProjectCompose.Object
        func volume(_ name: String, _ marker: String) -> Object {
            ["Name":name + "_db", "Scope":"local", "Driver":"local",
             "Labels":["com.docker.compose.project":name, "com.docker.compose.volume":"db",
                       "com.chatos.project-root":marker]]
        }
        func resolve(_ items: [Object], declared: String = "demo_db") throws -> String {
            let data = try JSONSerialization.data(withJSONObject: ["Volumes":items])
            let api = ProjectDockerAPI(project: root, writable: true) { path in
                #expect(path == "/volumes")
                return data
            }
            let model: Object = ["volumes":["db":["name":declared]]]
            return try host.stack(named: "demo", rows: [], api: api, model: model).0
        }
        let previous = volume(legacy, owner)
        #expect(try resolve([previous]) == legacy)
        #expect(try resolve([previous, volume("demo", owner)]) == "demo")
        #expect(try resolve([volume(legacy, "another")]) == "demo")
        #expect(try resolve([previous], declared: "custom-db") == "demo")
    }

    // The caller supplies an empty scratch workspace and a unique stack name.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHATOS_DOCKER_STREAM_FIXTURE"] != nil))
    func streamArtifactsAndManageExistingContainers() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["CHATOS_DOCKER_STREAM_FIXTURE"]))
        let name = try String(contentsOf: root.appendingPathComponent("name"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(name.wholeMatch(of: /^chatos-clean-[a-f0-9]{16}$/) != nil)
        let terminal = NativeMCPTerminalStore()
        let single = name + "-single"
        @discardableResult
        func run(_ command: String, readOnly: Bool = false, success: Bool = true) async throws -> String {
            let result = try await terminal.execute(command: "set -e\n" + command, cwd: root, projectRoot: root,
                background: false, timeoutMilliseconds: 60_000, ownerRunID: UUID().uuidString,
                readOnlyProject: readOnly, restrictToWorkspace: true, projectDocker: true)
            guard case let .object(fields) = result, case let .string(output) = fields["output"] else {
                throw ProjectCompose.Rejected("No terminal response")
            }
            try #require(fields["success"] == .bool(success), "\(command)\n\(output.suffix(1500))")
            return output
        }
        try await run("""
            docker run -d --init --name \(single) --network none --pull never --label team=local nginx:1.30-alpine \
              sh -c 'echo live-marker; sleep 300'
            docker exec \(single) sh -c 'mkdir /artifact; dd if=/dev/zero of=/artifact/data bs=1048576 count=18'
            docker cp \(single):/artifact ./result
            [[ $(wc -c < result/data) -eq 18874368 ]]
            docker cp \(single):/artifact/data - | tar -xOf - | cmp - result/data
            head -c 5242880 result/data | docker exec -i \(single) cat | cmp - <(head -c 5242880 result/data)
            # Force stdout to fill before the container reads a single byte of stdin.
            head -c 5242880 result/data | docker exec -i \(single) sh -c 'head -c 5242880 /dev/zero; cat' | cmp - <(head -c 10485760 result/data)
            docker exec \(single) echo {1..160} | grep -q '159 160'
            if docker exec \(single) sh -c 'echo out; echo err >&2; exit 37' >out 2>err; then exit 51; else [[ "$?" == 37 ]]; fi
            grep -x out out
            grep -x err err
            """)
        try await run("""
            docker run --help >help
            grep -F 'docker run' help
            docker compose --help >help
            docker run --rm --network none --pull never -v "$PWD:/src:ro" --entrypoint cat nginx:1.30-alpine /src/name | grep -x \(name)
            docker cp result/data \(single):/tmp/upload
            docker exec --user=0 \(single) cat /tmp/upload | cmp - result/data
            docker stats --no-stream --format '{{.Name}}' \(single) | grep -x \(single)
            docker pause \(single)
            docker unpause \(single)
            """)
        for source in ["name", "result/data"] {
            let message = try await run("docker cp \(source) \(single):/tmp/readonly-denied", readOnly: true, success: false)
            #expect(message.contains("project_write"), "\(message)")
        }
        try await run("docker exec \(single) test ! -e /tmp/readonly-denied")
        try await run("docker rm -f \(single)", readOnly: true, success: false)
        let pipeline = try await terminal.execute(
            command: "(sleep 0.7; printf delayed) | docker exec -i \(single) cat", cwd: root, projectRoot: root,
            background: true, restrictToWorkspace: true, projectDocker: true)
        guard case let .object(started) = pipeline, let pipelineID = started["terminal_id"] else {
            throw ProjectCompose.Rejected("No pipeline ID")
        }
        let waited = try await terminal.call(name: "process_wait", arguments: ["terminal_id":pipelineID], projectRoot: root)
        guard case let .object(done) = waited else { throw ProjectCompose.Rejected("No pipeline result") }
        #expect(done["output"] == .string("delayed") && done["exit_code"] == .number(0))
        func verifyFollow(_ follow: String, concurrently check: String) async throws {
            let owner = UUID().uuidString
            let background = try await terminal.execute(
                command: "\(follow) & follow=$!; \(check) >/dev/null && echo concurrent-marker; wait $follow",
                cwd: root, projectRoot: root, background: true, ownerRunID: owner,
                readOnlyProject: true, restrictToWorkspace: true, projectDocker: true)
            guard case let .object(values) = background, case let .string(id) = values["terminal_id"] else {
                throw ProjectCompose.Rejected("No terminal ID")
            }
            var live = ""
            for _ in 0..<80 {
                try await Task.sleep(for: .milliseconds(100))
                let page = try await terminal.call(name: "process_log", arguments: ["terminal_id":.string(id), "byte_offset":.number(0)],
                                                   projectRoot: root, ownerRunID: owner)
                if case let .object(fields) = page, case let .string(output) = fields["output"] { live = output }
                if live.contains("live-marker") && live.contains("concurrent-marker") { break }
            }
            let cancelled = await terminal.cancel(ownerRunID: owner)
            #expect(cancelled == 1)
            #expect(live.contains("live-marker") && live.contains("concurrent-marker"), "\(live)")
        }
        try await verifyFollow("docker logs -f \(single)", concurrently: "docker inspect \(single)")
        try await run("docker kill \(single) && docker start \(single) && docker stop --signal TERM -t 90 \(single) && docker rm -f \(single)")
        let yaml = """
            name: \(name)
            services:
              sample:
                image: nginx:1.30-alpine
                network_mode: bridge
                ports: ["80"]
                entrypoint: ["sh", "-c", "echo live-marker; exec sleep 300"]
                labels: {team: local}
                deploy: {replicas: 1}
                volumes: ["./name:/fixture:ro", "./result:/input:ro"]
              finish:
                image: nginx:1.30-alpine
                container_name: \(name)-finish
                network_mode: none
                entrypoint: ["echo", "attached-marker"]
            """
        try Data(yaml.utf8).write(to: root.appendingPathComponent("compose.yaml"), options: .withoutOverwriting)
        let stack = "docker compose -p " + name
        let attached = try await run("\(stack) up --pull never --no-build finish")
        #expect(attached.contains("attached-marker"))
        try await run("""
            docker compose --dry-run up -d --pull never --no-build sample
            [[ -z "$(docker compose ps -q sample)" ]]
            docker compose up -d --pull never --no-build sample
            docker compose ls -q | grep -x \(name)
            docker compose top sample | grep sleep
            \(stack) port sample 80 | grep '^127.0.0.1:'
            \(stack) pause sample
            \(stack) unpause sample
            \(stack) scale sample=2
            [[ $(\(stack) ps -q sample | wc -l) -eq 2 ]]
            """)
        try await verifyFollow("\(stack) logs -f sample", concurrently: "\(stack) ps -q sample")
        try await run("\(stack) exec -T sample cat /fixture | grep -x \(name)", readOnly: true)
        try await run("docker cp \(name)-sample-1:/input/data - | tar -xOf - | cmp - result/data", readOnly: true)
        try await run("docker cp \(name)-sample-1:/etc/passwd - >/dev/null", readOnly: true, success: false)
        try await run("docker exec \(name)-sample-1 touch /forbidden", readOnly: true, success: false)
        try await run("""
            docker exec \(name)-sample-1 test ! -e /forbidden
            \(stack) kill sample
            \(stack) down
            """)
        let job = """
            name: \(name)
            services:
              job:
                image: nginx:1.30-alpine
                network_mode: none
                depends_on: [worker]
              worker:
                image: nginx:1.30-alpine
                init: true
                network_mode: none
                entrypoint: ["sleep","180"]
                volumes: ["cache:/data","/anon"]
            volumes:
              cache: {name: \(name)-cache}
            """
        try Data(job.utf8).write(to: root.appendingPathComponent("compose.yaml"))
        try await run("""
            docker compose run --rm --entrypoint echo job started | grep started
            docker compose ps --format '{{.Name}}' | grep -x \(name)-worker-1
            mv compose.yaml saved.yaml
            \(stack) ps -q worker | grep .
            \(stack) down -v
            """)
    }
}
