@testable import ChatOSConnector
import ChatOSCore
import CryptoKit
import Foundation
import Testing

struct NativeRemoteStagingTests {
    private let scope = NativeRemoteJobScope(owner: "alice", workspace: "project", run: "run", connection: "server", version: 1)

    private static func status(_ code: Int, bytes: String = "") -> CapturedProcessResult {
        .init(exitCode: code, stdout: Data(bytes.utf8), stderr: Data("hidden-stderr".utf8),
              timedOut: false, outputDiscarded: false)
    }

    @Test func resumesAtFirstMissingByteAndReleasesAfterSingleUse() async throws {
        let jobs = NativeRemoteJobs()
        let secret = "fixture-private"
        let hash = NativeOpenSSHClient.hex(SHA256.hash(data: Data(secret.utf8)))
        let stream = NativeRemoteStream { command, _, _, sink in
            if command.contains("digest <") { return Self.status(0, bytes: "\(secret.utf8.count) \(hash)  -") }
            let spool = try #require(sink)
            if spool.progress.bytes == 0 {
                try spool.append(Data("fixture-".utf8))
                return Self.status(255)
            }
            #expect(command.contains("tail -c +9 "))
            try spool.append(Data("private".utf8))
            return Self.status(0)
        }
        let start = try await jobs.start(scope: scope, operation: .download("/private/data"), stream: stream)
        let id = try #require(start.jsonObject?["job_id"]?.jsonString)
        let result = try await jobs.status(id, scope: scope, wait: 3)
        #expect(result.jsonObject?["status"] == .string("completed"))
        #expect(result.jsonObject?["resume_count"] == .number(1))
        #expect(result.jsonObject?["sha256"] == .string(hash))
        #expect(result.jsonObject?["artifact_id"] == .string(id))
        for hidden in [secret, "hidden-stderr", "/private/data", "alice", "server"] {
            #expect(!result.canonicalJSONString.contains(hidden))
        }
        for foreign in [
            NativeRemoteJobScope(owner: "other", workspace: "project", run: "run", connection: "server", version: 1),
            .init(owner: "alice", workspace: "project", run: "run2", connection: "server", version: 1),
            .init(owner: "alice", workspace: "project", run: "run", connection: "server", version: 2),
        ] {
            await #expect(throws: NativeRemoteFailure.jobMissing) { try await jobs.status(id, scope: foreign, wait: 0) }
            await #expect(throws: NativeRemoteFailure.jobMissing) { try await jobs.cancel(id, scope: foreign) }
            await #expect(throws: NativeRemoteFailure.jobMissing) { try await jobs.consume(id, scope: foreign) { _ in } }
        }
        _ = try await jobs.consume(id, scope: scope) { input in
            let contents = try input.readToEnd()
            #expect(contents == Data(secret.utf8))
        }
        await #expect(throws: NativeRemoteFailure.jobMissing) { try await jobs.consume(id, scope: scope) { _ in } }
    }

    @Test func binaryExportIsReadOnlyAndUnknownImportCannotReplay() async throws {
        let table = try NativeRemoteTable(database: "inventory", schema: "public", table: "example")
        let jobs = NativeRemoteJobs()
        let payload = Data("PGCOPY\n".utf8) + Data([255, 13, 10, 0]) + Data(repeating: 0, count: 8) + Data([255, 255])
        let stream = NativeRemoteStream { command, _, _, sink in
            #expect(command.contains("default_transaction_read_only=on"))
            #expect(command.contains("COPY \"public\".\"example\" TO STDOUT WITH (FORMAT binary)"))
            try sink?.append(payload)
            return Self.status(0)
        }
        let start = try await jobs.start(scope: scope, operation: .export(table), stream: stream)
        let id = try #require(start.jsonObject?["job_id"]?.jsonString)
        let result = try await jobs.status(id, scope: scope, wait: 3)
        #expect(result.jsonObject?["status"] == .string("completed"))
        #expect(!result.canonicalJSONString.contains("PGCOPY"))
        await #expect(throws: NativeRemoteFailure.denied) {
            try await jobs.consume(id, scope: scope) { _ in throw NativeRemoteFailure.denied }
        }
        await #expect(throws: NativeRemoteFailure.uncertain) {
            try await jobs.consume(id, scope: scope) { input in
                try NativeRemoteTable.validateCopy(input)
                let capture = try NativeOpenSSHClient.run(
                    executable: "/bin/cat", arguments: [], environment: [:], input: nil,
                    timeout: 5, maximumCapturedBytes: 64, controller: NativeProcessController(), inputFile: input
                )
                #expect(capture.stdout == payload)
                throw NativeRemoteFailure.uncertain
            }
        }
        await #expect(throws: NativeRemoteFailure.jobMissing) { try await jobs.consume(id, scope: scope) { _ in } }
        let unknown = try await jobs.status(id, scope: scope, wait: 0)
        #expect(unknown.jsonObject?["error_code"] == .string("result_unknown"))
        #expect(unknown.jsonObject?["artifact_id"] == nil)
        await jobs.release(runID: "run")
        await #expect(throws: NativeRemoteFailure.jobMissing) { try await jobs.status(id, scope: scope, wait: 0) }
    }

    @Test func refusesInvalidExportDataAndRejectsNonIdentifiers() async throws {
        for name in ["bad.table", "bad name", "host=other", "-X", ""] {
            #expect(throws: NativeRemoteFailure.invalidArgument) {
                try NativeRemoteTable(database: name, schema: "public", table: "example")
            }
        }
        let jobs = NativeRemoteJobs()
        let table = try NativeRemoteTable(database: "db", schema: "public", table: "inventory")
        let stream = NativeRemoteStream { _, _, _, sink in
            try sink?.append(Data("invalid-stream".utf8))
            return Self.status(0)
        }
        let started = try await jobs.start(scope: scope, operation: .export(table), stream: stream)
        let id = try #require(started.jsonObject?["job_id"]?.jsonString)
        let failure = try await jobs.status(id, scope: scope, wait: 3)
        #expect(failure.jsonObject?["error_code"] == .string("invalid_remote_response"))
        #expect(failure.jsonObject?["artifact_id"] == nil)
        #expect(!failure.canonicalJSONString.contains("invalid-stream"))
        await jobs.release()
    }

    @Test func checksLocalContainerIdentityAndIsolationBeforeImport() throws {
        let table = try NativeRemoteTable(database: "db", schema: "public", table: "inventory")
        let id = String(repeating: "a", count: 64)
        let project = FileManager.default.temporaryDirectory
        let root = ProjectCompose.rootKey(NativePluginSandboxProfile.canonicalPath(project.path))
        func api(network: String, owner: String) -> ProjectDockerAPI {
            ProjectDockerAPI(project: project, writable: true) { path in
                #expect(path == "/containers/\(id)/json")
                return try JSONSerialization.data(withJSONObject: [
                    "Id": id, "Config": ["Labels": ["com.chatos.run-owner": owner, "com.chatos.project-root": root]],
                    "HostConfig": ["NetworkMode": network, "Privileged": false], "Mounts": [],
                    "State": ["Running": true], "NetworkSettings": ["Networks": [network: [:] as [String: String]]],
                ] as [String: Any])
            }
        }
        #expect(throws: (any Error).self) {
            try table.importArguments(containerID: id, api: api(network: "none", owner: "other"))
        }
        #expect(throws: NativeRemoteFailure.denied) {
            try table.importArguments(containerID: id, api: api(network: "bridge", owner: root))
        }
        let args = try table.importArguments(containerID: id, api: api(network: "none", owner: root))
        #expect(args.contains("COPY \"public\".\"inventory\" FROM STDIN WITH (FORMAT binary)"))
        #expect(args.contains(id))
    }

    @Test func asyncCommandReportsExitOnlyAndCancellationDropsJob() async throws {
        let jobs = NativeRemoteJobs()
        let stream = NativeRemoteStream { command, _, _, _ in
            if command == "slow" { try await Task.sleep(for: .seconds(30)) }
            return Self.status(2, bytes: "hidden-command-output")
        }
        let start = try await jobs.start(scope: scope, operation: .command("quick", 20), stream: stream)
        let id = try #require(start.jsonObject?["job_id"]?.jsonString)
        let result = try await jobs.status(id, scope: scope, wait: 3)
        #expect(result.jsonObject?["exit_code"] == .number(2))
        #expect(result.jsonObject?["is_error"] == .bool(true))
        #expect(!result.canonicalJSONString.contains("hidden"))
        let slow = try await jobs.start(scope: scope, operation: .command("slow", 60), stream: stream)
        let slowID = try #require(slow.jsonObject?["job_id"]?.jsonString)
        await #expect(throws: NativeRemoteFailure.uncertain) { try await jobs.cancel(slowID, scope: scope) }
        await #expect(throws: NativeRemoteFailure.jobMissing) { try await jobs.status(slowID, scope: scope, wait: 0) }
        await jobs.release()
    }
}
