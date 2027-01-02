import Foundation
import Testing
@testable import ChatOSConnector

struct ProjectDockerIsolatedBuildTests {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().resolvingSymlinksInPath()

    @Test func isolatedBuildOptionsRespectProjectOwnership() throws {
        let compose = ProjectCompose(root: root.path, peers: [], cli: "", engine: "", writable: true)
        let api = ProjectDockerAPI(project: root, writable: true) { _ in Data("[]".utf8) }
        let args = try compose.createBridgeArguments(["--internal", "--label", "build.id=one", "local-build"], api: api)
        #expect(args.contains("--label=build.id=one"))
        #expect(args.contains("--internal"))
        for label in ["com.chatos.project-root=forged", "com.docker.compose.network=other", "com.chatos.run-owner=x"] {
            #expect(throws: ProjectCompose.Rejected.self) {
                try compose.createBridgeArguments(["--label=" + label, "build"], api: api)
            }
        }
        for mount in ["/x:rw,bind", "tmp", "/x:dev", "/x:rw,device=/", "/x:rw,exec,suid",
                      "/x:size=1g,bind", "/x:size=-2", "/x:mode=4777", "/x:mode=1788"] {
            #expect(throws: ProjectCompose.Rejected.self) {
                try compose.containerRunArguments(["--tmpfs", mount, "image"], api: api)
            }
        }
        let mount = "/var/lib/postgresql/data:rw,nosuid"
        #expect(try compose.containerRunArguments(["--tmpfs", mount, "image"], api: api).contains(mount))
        let work = "/work:rw,exec,nosuid,mode=1777,size=2048m"
        let argsCreate = try compose.containerRunArguments(["--tmpfs", work, "image"], api: api, createOnly: true)
        #expect(argsCreate.first == "create")
        #expect(argsCreate.contains(work))
        for args in [["--network-alias", "db"], ["--network=none", "--network-alias=db"],
                     ["--network-alias=bad,value"], ["--network=container:db"]] {
            #expect(throws: ProjectCompose.Rejected.self) {
                try compose.containerRunArguments(args + ["image"], api: api, createOnly: true)
            }
        }
    }

    @Test func projectFiltersNeverQueryPrivateImageOrPeerLabels() throws {
        let api = ProjectDockerAPI(project: root, writable: true) { _ in throw ProjectDockerAPI.Failure.denied }
        let marker = try #require(try ProjectCompose.projectLabelArguments(["build.id=job"]).last)
        var labels = ["build.id":"job", "image.private":"hidden", "com.chatos.project-root":ProjectCompose.rootKey(root.path),
                      ProjectCompose.declaredLabelsKey:String(marker.split(separator: "=", maxSplits: 2)[2])]
        let query = try api.scopedLabelQuery([URLQueryItem(name: "filters",
            value: #"{"label":{"build.id=job":true,"com.docker.compose.project=x":true}}"#)])
        #expect(query.labels == ["build.id=job"])
        #expect(query.items.first?.value?.contains("build.id") == false)
        #expect(query.items.first?.value?.contains("com.docker.compose.project=x") == true)
        #expect(api.projectLabels(labels).isEmpty)
        #expect(api.projectLabels(labels, network: true) == ["build.id":"job"])
        labels["com.chatos.run-owner"] = ProjectCompose.rootKey(root.path)
        #expect(api.projectLabels(labels) == ["build.id":"job"])
        #expect(api.matchesProjectLabels(query.labels, labels: labels))
        #expect(!api.matchesProjectLabels(["image.private=hidden"], labels: labels))
        #expect(!api.matchesProjectLabels(["build.id=else"], labels: labels))
        labels["com.chatos.project-root"] = "other"
        #expect(!api.matchesProjectLabels(query.labels, labels: labels))
        #expect(api.projectLabels(labels).isEmpty)
    }

    @Test func listLimitsApplyAfterProjectLabelSelection() throws {
        let key = ProjectCompose.rootKey(root.path)
        let marker = try #require(try ProjectCompose.projectLabelArguments(["build.id=job"]).last)
        let declared = String(marker.split(separator: "=", maxSplits: 2)[2])
        let api = ProjectDockerAPI(project: root, writable: true) { path in
            #expect(!path.contains("limit="))
            #expect(!path.contains("build.id"))
            #expect(path.contains("all=1"))
            func row(_ id: String, _ owner: String, _ job: String) -> ProjectDockerAPI.Object {
                ["Id": id, "Labels": ["com.chatos.run-owner": owner, "com.chatos.project-root": owner,
                     ProjectCompose.declaredLabelsKey: declared, "build.id": job, "image.private": "hidden"]]
            }
            return try JSONSerialization.data(withJSONObject: [
                row("foreign", "other", "job"), row("unrelated", key, "other"),
                row("newest", key, "job"), row("older", key, "job")
            ])
        }
        var url = URLComponents()
        url.path = "/containers/json"
        url.queryItems = [.init(name: "limit", value: "1"),
                          .init(name: "filters", value: #"{"label":{"build.id=job":true}}"#)]
        let response = api.respond(method: "GET", target: try #require(url.string))
        let rows = try #require(try JSONSerialization.jsonObject(with: response.body) as? [ProjectDockerAPI.Object])
        #expect(rows.compactMap { $0["Id"] as? String } == ["newest"])
        let labels = try #require(rows.first?["Labels"] as? [String: String])
        #expect(labels["build.id"] == "job")
        #expect(labels["image.private"] == nil)
        #expect(labels[ProjectCompose.declaredLabelsKey] == nil)
    }

    @Test func loopbackSharingRejectsForeignAndPublicNetworks() throws {
        let id = String(repeating: "a", count: 64), network = String(repeating: "b", count: 64)
        let key = ProjectCompose.rootKey(root.path)
        func engine(owner: String, bridge: String, isolated: Bool, published: Bool = false) -> ProjectDockerAPI {
            ProjectDockerAPI(project: root, writable: true) { path in
                let row: ProjectDockerAPI.Object
                if path == "/containers/\(id)/json" {
                    row = ["Id":id, "Mounts":[], "State":["Running":true],
                           "Config":["Labels":["com.chatos.project-root":owner, "com.chatos.run-owner":owner]],
                           "HostConfig":["Privileged":false, "PublishAllPorts":published],
                           "NetworkSettings":["Networks":["db":["NetworkID":network]]]]
                } else {
                    #expect(path == "/networks/\(network)")
                    row = ["Id":network, "Name":"db", "Scope":"local", "Driver":"bridge", "Internal":isolated,
                           "Labels":["com.chatos.project-root":bridge], "Containers":[id:["Name":"db"]]]
                }
                return try JSONSerialization.data(withJSONObject: row)
            }
        }
        try engine(owner: key, bridge: key, isolated: true).validateIsolatedNetworkOwner(id)
        for api in [engine(owner: "foreign", bridge: key, isolated: true),
                    engine(owner: key, bridge: "foreign", isolated: true),
                    engine(owner: key, bridge: key, isolated: false),
                    engine(owner: key, bridge: key, isolated: true, published: true)] {
            #expect(throws: ProjectDockerAPI.Failure.self) { try api.validateIsolatedNetworkOwner(id) }
        }
    }

    @Test func interruptedBuildCanRetireItsOwnHelperWithoutReopeningTheSharedNetwork() throws {
        let api = ProjectDockerAPI(project: root, writable: true) { _ in throw ProjectDockerAPI.Failure.denied }
        let key = ProjectCompose.rootKey(root.path)
        let shared = "container:" + String(repeating: "a", count: 64)
        func helper(_ mode: String, owner: String, pid: String = "") -> ProjectDockerAPI.Container {
            (String(repeating: "b", count: 64),
             ["Mounts": [], "HostConfig": ["Privileged": false, "NetworkMode": mode, "PidMode": pid]],
             ["com.chatos.project-root": owner, "com.chatos.run-owner": owner])
        }
        try api.authorizeLifecycle(helper(shared, owner: key), retiring: true)
        #expect(throws: ProjectDockerAPI.Failure.self) { try api.authorizeLifecycle(helper(shared, owner: key)) }
        for target in [helper(shared, owner: "other"), helper("host", owner: key), helper("container:name", owner: key),
                       helper(shared, owner: key, pid: "host")] {
            #expect(throws: ProjectDockerAPI.Failure.self) { try api.authorizeLifecycle(target, retiring: true) }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHATOS_DOCKER_ISOLATED_FIXTURE"] != nil))
    func runEphemeralBuildInProjectTerminal() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["CHATOS_DOCKER_ISOLATED_FIXTURE"])
        let project = URL(fileURLWithPath: path)
        let name = try String(contentsOf: project.appendingPathComponent("name"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(name.wholeMatch(of: /^chatos-clean-[a-f0-9]{16}$/) != nil)
        let command = """
        set -eu
        net=$(docker network create --internal --label build.id=\(name) \(name))
        trap 'docker network rm "$net" >/dev/null' EXIT
        docker network inspect "$net" --format '{{.Internal}} {{index .Labels "build.id"}}' | grep -Fx 'true \(name)'
        server=$(docker create --pull=never --name \(name) --label build.id=\(name) --network "$net" --network-alias fixture-db --tmpfs /var/lib/postgresql/data:rw,noexec,nosuid,size=768m -e POSTGRES_PASSWORD=\(name) postgres:17.6-alpine)
        trap 'docker rm -fv "$server" >/dev/null; docker network rm "$net" >/dev/null' EXIT
        docker inspect "$server" --format '{{index .Config.Labels "build.id"}}' | grep -Fx '\(name)'
        docker start "$server"
        for attempt in {1..15}; do
            docker exec "$server" pg_isready -h 127.0.0.1 -U postgres && break
            sleep 1
        done
        echo 'CREATE DATABASE build_fixture;' | docker exec -i "$server" psql -U postgres -v ON_ERROR_STOP=1
        docker run --pull=never --rm --network "$net" --tmpfs /work:rw,exec,nosuid,mode=1777,size=128m --entrypoint pg_isready postgres:17.6-alpine -h fixture-db -U postgres
        docker run --pull=never --rm --network=container:\(name) --cap-drop=ALL --user 1000:1000 -e PGPASSWORD=\(name) --entrypoint psql postgres:17.6-alpine -h 127.0.0.1 -U postgres -d build_fixture -Atc 'select current_database()' | grep -Fx build_fixture
        mkdir -p build-home/.m2/repository evidence
        cp name build-home/.m2/repository/fixture
        runner=\(name)_runner
        docker run --pull=never --name "$runner" --label build.id=\(name) --network container:\(name) \\
            --user 1000:1000 --cap-drop=ALL --security-opt no-new-privileges \\
            --tmpfs /work:mode=1777 --tmpfs /tmp:mode=1777 -e HOME=/tmp \\
            -v "$PWD:/input:ro" -v "$PWD/build-home/.m2/repository:/m2:ro" -v "$PWD/evidence:/evidence" \\
            -w /work --entrypoint sh postgres:17.6-alpine -ec \\
            'cp /m2/fixture ./fixture && cmp /input/name fixture && cp fixture /evidence/result'
        trap 'docker rm -fv "$runner" "$server" >/dev/null; docker network rm "$net" >/dev/null' EXIT
        cmp name evidence/result
        docker inspect "$runner" --format '{{.Config.User}}' | grep -Fx '1000:1000'
        docker inspect "$server" --format '{{json .HostConfig.PortBindings}}' | grep -Ex '[{][}]|null'
        docker rm -fv "$runner"
        trap 'docker rm -fv "$server" >/dev/null; docker network rm "$net" >/dev/null' EXIT
        docker ps -aq --filter label=build.id=\(name) | grep .
        docker ps -n 1 --filter label=build.id=\(name) --format '{{.Label "build.id"}}' | grep -Fx '\(name)'
        docker network ls -q --filter label=build.id=\(name) | grep .
        docker network ls --filter label=build.id=\(name) --format '{{.Label "build.id"}}' | grep -Fx '\(name)'
        helper=$(docker run -d --pull=never --network=container:"$server" --label build.id=\(name) --entrypoint sleep postgres:17.6-alpine 60)
        trap 'docker rm -fv "$helper" "$server" >/dev/null; docker network rm "$net" >/dev/null' EXIT
        docker rm -fv "$helper"
        trap 'docker rm -fv "$server" >/dev/null; docker network rm "$net" >/dev/null' EXIT
        docker stop "$server" >/dev/null
        docker ps -n 1 --filter label=build.id=\(name) --format '{{.State}}' | grep -Fx exited
        docker rm -fv "$server"
        trap 'docker network rm "$net" >/dev/null' EXIT
        docker network rm "$net"
        trap - EXIT
        test -z "$(docker ps -aq --filter label=build.id=\(name))"
        test -z "$(docker network ls -q --filter label=build.id=\(name))"
        """
        let result = try await NativeMCPTerminalStore().execute(command: command, cwd: project, projectRoot: project,
            background: false, timeoutMilliseconds: 40_000, ownerRunID: UUID().uuidString,
            readOnlyProject: false, restrictToWorkspace: true, projectDocker: true)
        guard case let .object(fields) = result, case let .string(output) = fields["output"] else {
            throw ProjectCompose.Rejected("No terminal response")
        }
        try #require(fields["success"] == .bool(true), "\(output.suffix(1500))")
    }
}
