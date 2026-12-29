import Foundation
import Testing
@testable import ChatOSConnector

struct ProjectDockerCleanupIntegrationTests {
    // Supply a fresh temporary directory containing a unique project name in
    // "name". Use two unused subnets when the local default pool is exhausted.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHATOS_DOCKER_CLEANUP_FIXTURE"] != nil))
    func cleanupThroughProjectTerminalPreservesNamedVolume() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["CHATOS_DOCKER_CLEANUP_FIXTURE"]))
        let name = try String(contentsOf: root.appendingPathComponent("name"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(name.wholeMatch(of: /^chatos-clean-[a-f0-9]{16}$/) != nil)
        let model = """
            name: \(name)
            services:
              probe:
                image: nginx:1.30-alpine
                entrypoint: ["sleep", "300"]
                read_only: true
                init: true
                networks: [control]
              db:
                image: redis:7-alpine
                volumes: ["data:/data"]
                networks: [private]
            networks:
              control:
                ipam:
                  config: [{subnet: 10.248.189.0/28, gateway: 10.248.189.1}]
              private:
                internal: true
                ipam:
                  config: [{subnet: 10.248.189.16/28}]
            volumes:
              data: {}
            """
        try Data(model.utf8).write(to: root.appendingPathComponent("compose.yaml"), options: .withoutOverwriting)
        let terminal = NativeMCPTerminalStore()
        let first = UUID().uuidString, next = UUID().uuidString
        @discardableResult
        func run(_ command: String, as owner: String, readOnly: Bool = false,
                 succeeds: Bool = true) async throws -> String {
            let result = try await terminal.execute(
                command: command, cwd: root, projectRoot: root, background: false, timeoutMilliseconds: 90_000,
                ownerRunID: owner, readOnlyProject: readOnly, restrictToWorkspace: true, projectDocker: true
            )
            guard case let .object(fields) = result, case let .string(output) = fields["output"] else {
                throw ProjectCompose.Rejected("Missing project terminal response")
            }
            try #require(fields["success"] == .bool(succeeds), "\(command)\n\(output.suffix(1500))")
            return output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let stack = "docker compose -p \(name)"
        let up = stack + " up -d --no-build --pull never"
        try await run(stack + " pull --policy missing", as: first)
        try await run(up + " --wait --wait-timeout 30", as: first)
        try await run(stack + " ps --status running --format '{{.Service}}' | grep -x probe", as: first)
        try await run("docker exec \(name)-db-1 sh -c 'echo retained >/data/marker'", as: first)
        let probe = try await run("docker inspect \(name)-probe-1 -f '{{.Id}}'", as: first)
        try await run("docker network inspect \(name)_control -f '{{(index .IPAM.Config 0).Subnet}}' | grep -x 10.248.189.0/28", as: first)
        let network = try await run("docker network inspect \(name)_control -f '{{.Id}}'", as: first)
        try #require(probe.wholeMatch(of: /^[0-9a-f]{64}$/) != nil && network.wholeMatch(of: /^[0-9a-f]{64}$/) != nil)
        try await run("docker stop " + probe, as: next)
        try await run("docker network rm " + network, as: next, succeeds: false)
        try await run("docker rm " + probe, as: next, readOnly: true, succeeds: false)
        try await run("set -e\nid='" + probe + "' && docker rm \"$id\"", as: next)
        try await run("docker network rm '\(name)_control'", as: next)
        try await run("docker volume rm \(name)_data", as: next, succeeds: false)
        try await run(stack + " down -v --dry-run", as: next)
        try await run(stack + " down", as: next)
        try await run("docker volume inspect \(name)_data", as: next)
        try await run("docker volume ls -q | grep -x \(name)_data", as: next)
        try await run("docker inspect \(name)-db-1", as: next, succeeds: false)
        try await run("docker network inspect \(name)_private", as: next, succeeds: false)
        let offline = """
            name: \(name)
            services:
              db:
                image: redis:7-alpine
                network_mode: none
                volumes: ["data:/data"]
            volumes:
              data: {}
            """
        try Data(offline.utf8).write(to: root.appendingPathComponent("offline.yaml"), options: .withoutOverwriting)
        let offlineUp = stack + " -f offline.yaml up -d --no-build --pull never"
        try await run(offlineUp, as: next)
        let inspect = "docker inspect \(name)-db-1 -f '{{.Id}}'"
        let original = try await run(inspect, as: next)
        let later = UUID().uuidString
        try await run(offlineUp, as: later)
        let unchanged = try await run(inspect, as: later)
        #expect(unchanged == original)
        try await run("docker exec \(name)-db-1 cat /data/marker | grep -x retained", as: next)
        try await run(stack + " -f offline.yaml rm -sf db", as: next)
        try await run(offlineUp, as: later)
        try FileManager.default.removeItem(at: root.appendingPathComponent("offline.yaml"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("compose.yaml"))
        try await run(stack + " down", as: next)
        try await run("docker volume rm \(name)_data", as: next)
        try await run("docker network create --subnet 10.248.189.32/28 \(name)_scratch && docker network rm \(name)_scratch", as: next)

        // A service removed from a replacement model is an orphan. Keep the
        // new service even when a targeted up requested orphan cleanup.
        let orphan = offline.replacingOccurrences(of: "  db:", with: "  old:")
        try Data(orphan.utf8).write(to: root.appendingPathComponent("orphan.yaml"))
        try Data(offline.utf8).write(to: root.appendingPathComponent("offline.yaml"))
        try await run(stack + " -f orphan.yaml up -d --no-build --pull never", as: next)
        try await run(offlineUp + " --remove-orphans db", as: next)
        try await run("docker inspect \(name)-old-1", as: next, succeeds: false)
        try await run("docker inspect \(name)-db-1", as: next)
        try await run(stack + " -f offline.yaml down --remove-orphans -v", as: next)
        try await run("docker volume inspect \(name)_data", as: next, succeeds: false)

        // Build a project-only scratch image without a base pull or any host
        // mounts. Verify independent image removal by tag.
        let build = """
            services:
              sample:
                image: \(name)-sample:latest
                build: .
            """
        try Data(build.utf8).write(to: root.appendingPathComponent("compose.yaml"))
        try Data("FROM scratch\nCOPY name /marker\n".utf8).write(to: root.appendingPathComponent("Dockerfile"))
        try await run(stack + " build sample", as: next)
        try await run("docker image rm \(name)-sample:latest", as: next)
        try await run("docker image inspect \(name)-sample:latest", as: next, succeeds: false)

        // Optional native Compose stack prepared independently of ChatOS.
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("native.yaml").path) {
            try FileManager.default.removeItem(at: root.appendingPathComponent("seed"))
            try await run("docker stop \(name)-nativecase-native-1", as: next)
            try await run("docker rm \(name)-nativecase-native-1", as: next)
            try await run("docker volume inspect \(name)-nativecase_native", as: later)
            try await run("docker network inspect \(name)-nativecase_native", as: later)
            try await run("docker network rm \(name)-nativecase_native", as: later)
            try await run("docker volume rm \(name)-nativecase_native", as: later)
        }
    }
}
