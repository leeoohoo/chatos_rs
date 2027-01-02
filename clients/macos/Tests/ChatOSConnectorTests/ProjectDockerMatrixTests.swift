import Foundation
import Testing
@testable import ChatOSConnector

struct ProjectDockerMatrixTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().resolvingSymlinksInPath()

    @Test
    func previewIsAnOptionAndNeverServiceData() throws {
        let reader = ProjectCompose(root: Self.root.path, peers: [], cli: "", engine: "", writable: false)
        for op in ["build","up","pull","down","rm","start","stop","restart","kill","create","pause","unpause","scale"] {
            #expect(try ProjectCompose.preview(reader.command([op,"--dry-run"])))
            #expect(throws: ProjectCompose.Rejected.self) { try reader.command([op]) }
            #expect(throws: ProjectCompose.Rejected.self) { try reader.command([op,"--dry-run=false"]) }
        }
        #expect(try ProjectCompose.preview(reader.command(["run","--dry-run","svc","echo","--dry-run"])))
        #expect(throws: ProjectCompose.Rejected.self) { try reader.command(["run","svc","echo","--dry-run"]) }
        #expect(!ProjectCompose.preview(["exec","svc","echo","--dry-run"]))
        #expect(!ProjectCompose.preview(["run","--","svc","echo","--dry-run"]))
    }

    @Test
    func buildAndVolumeDoNotForwardUnverifiedHostOptions() throws {
        let host = ProjectCompose(root: Self.root.path, peers: [], cli: "", engine: "", writable: true)
        let api = ProjectDockerAPI(project: Self.root, writable: true) { _ in
            Issue.record("Unexpected Docker request")
            throw ProjectDockerAPI.Failure.denied
        }
        for argv in [["--network=host","."], ["--file=/etc/hosts","."], ["../"], ["--build-arg","HOME","."],
                     ["--secret","id=local","."], ["--push","."], ["--ssh","default","."],
                     ["--label","com.chatos.project-root=x","."], ["--output","type=local,dest=/tmp","."],
                     ["--build-context","other=/","."], ["https://example.com/project.git"]] {
            #expect(throws: ProjectCompose.Rejected.self) { try host.buildArguments(argv, cwd: Self.root.path, api: api) }
        }
        for argv in [["-d","foreign"], ["--opt","device=/"], ["--label","com.docker.compose.project=demo"]] {
            #expect(throws: ProjectCompose.Rejected.self) { try host.createVolumeArguments(argv, api: api) }
        }
        #expect(try host.createVolumeArguments([], api: api).contains("--driver=local"))
    }

    // Requires an empty scratch directory with a randomized fixture name.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHATOS_DOCKER_MATRIX_FIXTURE"] != nil))
    func exerciseProjectCommandsAndVerifyTheirEffects() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["CHATOS_DOCKER_MATRIX_FIXTURE"]))
        let name = try String(contentsOf: root.appendingPathComponent("name"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(name.wholeMatch(of: /^chatos-clean-[a-f0-9]{16}$/) != nil)
        let terminal = NativeMCPTerminalStore()
        @discardableResult
        func run(_ command: String, readOnly: Bool = false, success: Bool = true) async throws -> String {
            let result = try await terminal.execute(command: "set -ex\n" + command, cwd: root, projectRoot: root,
                background: false, timeoutMilliseconds: 40_000, ownerRunID: UUID().uuidString,
                readOnlyProject: readOnly, restrictToWorkspace: true, projectDocker: true)
            guard case let .object(fields) = result, case let .string(output) = fields["output"] else {
                throw ProjectCompose.Rejected("No terminal response")
            }
            try #require(fields["success"] == .bool(success), "\(command)\n\(output.suffix(1800))")
            return output
        }
        try await run("""
            printf 'FROM scratch\\nARG MODE\\nLABEL mode=$MODE\\n' >Dockerfile
            docker build -f Dockerfile --build-arg MODE=dev --network=none -t \(name)/app:dev -t \(name)/app:next .
            id=$(docker image inspect docker.io/\(name)/app:dev -f '{{.Id}}')
            [[ "$id" == "$(docker inspect "${id[8,19]}" -f '{{.Id}}')" ]]
            [[ -n "$id" && "$id" == "$(docker image inspect \(name)/app:next -f '{{.Id}}')" ]]
            docker image rm docker.io/\(name)/app:next
            if docker image inspect \(name)/app:next; then exit 31; fi
            [[ "$id" == "$(docker image inspect \(name)/app:dev -f '{{.Id}}')" ]]
            docker image build --network none --build-arg=MODE=dev -t \(name)/app:dev .
            docker rmi \(name)/app:dev
            docker volume create --driver local --label team=test \(name)-data | grep -x \(name)-data
            docker volume create \(name)-data
            docker run --rm --network none --pull never -v \(name)-data:/data --entrypoint '' nginx:1.30-alpine \
              sh -c 'echo retained >/data/marker'
            """)
        try await run("docker volume create \(name)-data", readOnly: true, success: false)
        try await run("docker build -t \(name)/app:dev .", readOnly: true, success: false)
        let stack = "docker compose -p " + name
        let yaml = """
            name: \(name)
            services:
              old:
                image: nginx:1.30-alpine
                volumes: ["data:/data"]
                ports: ["127.0.0.1::80"]
                network_mode: bridge
            volumes:
              data: {external: true, name: \(name)-data}
            """
        try Data(yaml.utf8).write(to: root.appendingPathComponent("compose.yaml"), options: .withoutOverwriting)
        try await run("docker compose --progress plain --ansi never --parallel 2 --dry-run up -d --pull never --no-build", readOnly: true)
        try await run("""
            [[ -z "$(docker compose ps -aq)" ]]
            docker compose --progress=plain --ansi=never up -d --pull never --no-build
            docker compose exec -T old cat /data/marker | grep -x retained
            docker exec -d \(name)-old-1 sh -c 'echo detached >/tmp/one'
            docker compose exec --detach old sh -c 'echo detached >/tmp/two'
            docker exec \(name)-old-1 sh -c 'for i in 1 2 3 4 5; do test -e /tmp/two && break; sleep 1; done; cat /tmp/one /tmp/two' | grep -c detached | grep -x 2
            docker compose ps --ansi never -q old >original
            """)
        try Data("services: [broken".utf8).write(to: root.appendingPathComponent("bad.yaml"))
        try await run("\(stack) -f bad.yaml down", success: false)
        try await run("\(stack) --file=missing.yaml rm -sf", success: false)
        try await run("COMPOSE_FILE=missing.yaml \(stack) down", success: false)
        try await run("\(stack) -f compose.yaml -f missing.yaml --dry-run down", success: false)
        try await run("\(stack) -f missing.yaml down", success: false)
        try await run("\(stack) --env-file missing.env down", success: false)
        try await run("\(stack) --dry-run down -v", readOnly: true)
        try await run("\(stack) --dry-run stop", readOnly: true)
        try await run("\(stack) --dry-run rm -sf", readOnly: true)
        try await run("\(stack) --dry-run run --rm --no-deps old touch /data/preview", readOnly: true)
        try await run("\(stack) --dry-run exec -T old touch /data/exec-preview", readOnly: true)
        try await run("\(stack) exec -T old sh -c 'test ! -e /data/preview && test ! -e /data/exec-preview'")
        try await run("\(stack) run --rm --no-deps old echo --dry-run", readOnly: true, success: false)
        try await run("\(stack) down", readOnly: true, success: false)
        try await run("[[ \"$(docker compose ps -q old)\" == \"$(cat original)\" ]]")
        // An echo before EOF distinguishes real interaction from buffering.
        for prefix in ["docker exec -i \(name)-old-1", "docker compose exec -T old",
                       "docker run --rm -i --network none --pull never nginx:1.30-alpine"] {
            let owner = UUID().uuidString
            let response = try await terminal.execute(command: prefix + " sh -c 'read word; echo got-$word; cat; echo done'",
                cwd: root, projectRoot: root, background: true, ownerRunID: owner, restrictToWorkspace: true, projectDocker: true)
            guard case let .object(fields) = response, let id = fields["terminal_id"] else {
                throw ProjectCompose.Rejected("Missing terminal ID")
            }
            defer { Task { _ = await terminal.cancel(ownerRunID: owner) } }
            func call(_ tool: String, _ params: [String: NativeJSONValue]) async throws -> [String: NativeJSONValue] {
                var args = params
                args["terminal_id"] = id
                let value = try await terminal.call(name: tool, arguments: args, projectRoot: root, ownerRunID: owner)
                guard case let .object(fields) = value else { throw ProjectCompose.Rejected("Missing tool response") }
                return fields
            }
            _ = try await call("process_write", ["data":.string("one"), "submit":.bool(true)])
            var output = ""
            for _ in 0..<80 {
                try await Task.sleep(for: .milliseconds(100))
                if case let .string(text) = try await call("process_log", ["byte_offset":.number(0)])["output"] { output = text }
                if output.contains("got-one") { break }
            }
            try #require(output.contains("got-one"), "\(prefix): \(output)")
            _ = try await call("process_write", ["data":.string("two\n"), "close_stdin":.bool(true)])
            let done = try await call("process_wait", ["timeout_ms":.number(6000)])
            #expect(done["exit_code"] == .number(0) && done["output"] == .string("got-one\ntwo\ndone\n"), "\(prefix): \(done)")
        }
        try await run("""
            port=$(docker compose port old 80)
            sed "s/  old:/  new:/; s/127.0.0.1::/$port:/" compose.yaml >new.yaml
            docker compose -f new.yaml --dry-run up --remove-orphans -d --no-build --pull never
            [[ "$(docker compose ps -q old)" == "$(cat original)" ]]
            docker compose -f new.yaml up --remove-orphans -d --no-build --pull never
            [[ "$(docker compose -f new.yaml port new 80)" == "$port" ]]
            if docker inspect "$(cat original)"; then exit 32; fi
            docker compose -f new.yaml down -v
            docker volume inspect \(name)-data
            docker volume rm \(name)-data
            """)
        // Compose cleanup must target the deployed tag, not every alias
        // of its image. A unique label ensures the fixture has its own ID.
        try await run("""
            printf 'FROM nginx:1.30-alpine\\nLABEL fixture=\(name)\\n' >Dockerfile
            docker build --network none -t \(name)/app:dev -t \(name)/app:next .
            cat >tags.yaml <<'YAML'
            name: \(name)
            services:
              tag:
                image: \(name)/app:dev
                network_mode: none
            YAML
            docker compose -f tags.yaml up -d --no-build --pull never
            docker compose -f tags.yaml down --rmi all
            if docker image inspect \(name)/app:dev; then exit 33; fi
            docker image inspect \(name)/app:next -f '{{.Id}}' | grep sha256
            docker image rm \(name)/app:next
            """)
    }
}
