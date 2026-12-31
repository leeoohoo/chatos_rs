import Foundation

/// A single fixed-format data operation in each direction. No command, SQL,
/// credentials, host paths or database URLs are accepted as tool inputs.
struct NativeRemoteTable: Sendable {
    let database: String
    let qualifiedName: String

    init(database: String, schema: String, table: String) throws {
        guard [database, schema, table].allSatisfy({
            $0.wholeMatch(of: /^[a-zA-Z_][a-zA-Z_0-9]{0,62}$/) != nil
        }) else { throw NativeRemoteFailure.invalidArgument }
        self.database = database
        self.qualifiedName = "\"\(schema)\".\"\(table)\""
    }

    private func arguments(export: Bool) -> [String] {
        let direction = export ? "TO STDOUT" : "FROM STDIN"
        return ["psql", "-X", "-w", "-q", "-v", "ON_ERROR_STOP=1", "-d", database,
                "-c", "COPY \(qualifiedName) \(direction) WITH (FORMAT binary)"]
    }

    func export(stream: NativeRemoteStream, spool: NativeRemoteSpool) async throws -> String {
        let command = "env PGOPTIONS='-c default_transaction_read_only=on' " +
            arguments(export: true).map(NativeOpenSSHClient.shellQuote).joined(separator: " ")
        let result = try await stream.execute(command, 3600, 4096, spool)
        guard !result.timedOut, result.exitCode == 0 else { throw NativeRemoteFailure.readError(result) }
        let digest = try spool.finish(digest: nil)
        try Self.validateCopy(try spool.input())
        return digest
    }

    static func validateCopy(_ file: FileHandle) throws {
        let signature = Data("PGCOPY\n".utf8) + Data([255, 13, 10, 0])
        let size = try file.seekToEnd()
        guard size >= 21 else { throw NativeRemoteFailure.invalidResponse }
        try file.seek(toOffset: 0)
        guard try file.read(upToCount: signature.count) == signature else {
            throw NativeRemoteFailure.invalidResponse
        }
        try file.seek(toOffset: size - 2)
        guard try file.read(upToCount: 2) == Data([255, 255]) else {
            throw NativeRemoteFailure.invalidResponse
        }
        try file.seek(toOffset: 0)
    }

    func importArguments(containerID: String, api: ProjectDockerAPI) throws -> [String] {
        guard api.writable, api.root != "/",
              containerID.wholeMatch(of: /^[a-f0-9]{64}$/) != nil else { throw NativeRemoteFailure.denied }
        let container = try api.inspectContainer(containerID)
        try api.authorizeLifecycle(container)
        guard let host = container.info["HostConfig"] as? ProjectDockerAPI.Object,
              host["NetworkMode"] as? String == "none",
              let settings = container.info["NetworkSettings"] as? ProjectDockerAPI.Object,
              let networks = settings["Networks"] as? ProjectDockerAPI.Object,
              networks.keys.allSatisfy({ $0 == "none" }),
              let mounts = container.info["Mounts"] as? [ProjectDockerAPI.Object],
              mounts.allSatisfy({ $0["Type"] as? String != "bind" }),
              let state = container.info["State"] as? ProjectDockerAPI.Object,
              state["Running"] as? Bool == true else { throw NativeRemoteFailure.denied }
        return ["exec", "-i", "--user", "postgres", "--", container.id] +
            arguments(export: false) + ["-h", "/var/run/postgresql", "-U", "postgres"]
    }

    func importFile(_ input: FileHandle, containerID: String, project: URL) async throws {
        try await NativeOpenSSHClient.performBlockingWork { controller in
            try Self.validateCopy(input)
            guard let (cli, engine) = ProjectDockerSession.localEndpoint() else {
                throw NativeRemoteFailure.localStorage
            }
            let api = ProjectDockerAPI(project: project, engine: engine, writable: true)
            let args: [String]
            do { args = try importArguments(containerID: containerID, api: api) }
            catch { throw NativeRemoteFailure.denied }
            try controller.throwIfCancelled()
            // stdin is the anonymous file, never a shell or a bind mount.
            let result = try NativeOpenSSHClient.run(
                executable: cli, arguments: args,
                environment: ["PATH": "/usr/bin:/bin", "DOCKER_HOST": "unix://" + engine],
                input: nil, timeout: 3600, maximumCapturedBytes: 1,
                controller: controller, inputFile: input
            )
            guard !result.timedOut, result.exitCode == 0 else { throw NativeRemoteFailure.uncertain }
        }
    }
}
