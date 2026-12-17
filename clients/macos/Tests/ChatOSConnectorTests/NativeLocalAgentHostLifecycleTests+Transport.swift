@testable import ChatOSConnector
import ChatOSCore
import ChatOSWorkerRuntime
import Darwin
import Foundation
import SQLite3
import XCTest

extension NativeLocalAgentHostLifecycleTests {
    func testFrameCodecUsesBigEndianLengthPrefix() throws {
        let pipe = Pipe()
        let payload = Data(#"{"command":{"type":"health"}}"#.utf8)
        try LocalAgentHostFrameCodec.write(payload, to: pipe.fileHandleForWriting)
        try pipe.fileHandleForWriting.close()

        let encoded = pipe.fileHandleForReading.readDataToEndOfFile()
        XCTAssertEqual(encoded.prefix(4), Data([0, 0, 0, UInt8(payload.count)]))
        let replay = Pipe()
        try replay.fileHandleForWriting.write(contentsOf: encoded)
        try replay.fileHandleForWriting.close()
        XCTAssertEqual(try LocalAgentHostFrameCodec.read(from: replay.fileHandleForReading), payload)
    }

    func testFrameCodecChunksAndReassemblesLogicalMessages() throws {
        let pipe = Pipe()
        let payload = Data(
            repeating: 0x5A,
            count: LocalAgentHostFrameCodec.maximumFrameBytes + 257
        )
        let written = expectation(description: "chunked message written")
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try LocalAgentHostFrameCodec.write(payload, to: pipe.fileHandleForWriting)
                try pipe.fileHandleForWriting.close()
            } catch {
                XCTFail("chunked write failed: \(error)")
            }
            written.fulfill()
        }

        XCTAssertEqual(try LocalAgentHostFrameCodec.read(from: pipe.fileHandleForReading), payload)
        wait(for: [written], timeout: 2)
    }

    func testActualHostChunksLargeRequestsAndResponses() async throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let executable = ProcessInfo.processInfo.environment["CHATOS_LOCAL_AGENT_HOST_PATH"]
            .map { URL(fileURLWithPath: $0) }
            ?? repository.appendingPathComponent("target-shared/debug/chatos_local_agent_host")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            if ProcessInfo.processInfo.environment["CHATOS_REQUIRE_NATIVE_HOST_TESTS"] == "1" {
                XCTFail("Required native Host integration executable is missing")
                return
            }
            throw XCTSkip("Build chatos_local_agent_host before running the native lifecycle test")
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-large-ipc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let databaseURL = root.appendingPathComponent("local-agent.sqlite3")
        let lifecycle = NativeLocalAgentHostLifecycle(configuration: .init(
            executableURL: executable,
            databaseURL: databaseURL
        ))

        func request(_ command: [String: Any]) async throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: command)
            let result = try await lifecycle.request(command: data)
            return try XCTUnwrap(
                JSONSerialization.jsonObject(with: result) as? [String: Any]
            )
        }

        do {
            try await lifecycle.startForBootstrap(ownerUserID: "user-1")
            let response = try await request([
                "type": "health",
                "padding": String(
                    repeating: "x",
                    count: LocalAgentHostFrameCodec.maximumFrameBytes + 1_024
                ),
            ])
            XCTAssertEqual(response["type"] as? String, "health")
            let followup = try await request(["type": "health"])
            XCTAssertEqual(followup["type"] as? String, "health")
            await lifecycle.stop()

            var database: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(
                databaseURL.path,
                &database,
                SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
                nil
            ), SQLITE_OK)
            let openedDatabase = try XCTUnwrap(database)
            var statement: OpaquePointer?
            let sql = """
                INSERT INTO local_agent_runs(
                  run_id, owner_user_id, owner_entity_type, owner_entity_id, profile_key,
                  model_config_ref, model_config_revision, capability_policy_revision,
                  input_json, status, iteration, max_iterations, version,
                  terminal_outcome_json, created_at_unix_ms, updated_at_unix_ms
                ) VALUES(
                  'large-response-run', 'user-1', 'conversation', 'large-response-conversation',
                  'main_chat', 'model-1', 'revision-1', 'policy-1', '{}', 'succeeded',
                  1, 4, 1, ?, 1, 1
                )
                """
            XCTAssertEqual(
                sqlite3_prepare_v2(openedDatabase, sql, -1, &statement, nil),
                SQLITE_OK
            )
            let prepared = try XCTUnwrap(statement)
            let largeContent = String(
                repeating: "y",
                count: LocalAgentHostFrameCodec.maximumFrameBytes + 1_024
            )
            let terminalOutcome = try JSONSerialization.data(withJSONObject: [
                "content": largeContent,
            ])
            let terminalOutcomeText = String(decoding: terminalOutcome, as: UTF8.self)
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            XCTAssertEqual(terminalOutcomeText.withCString {
                sqlite3_bind_text(prepared, 1, $0, -1, transient)
            }, SQLITE_OK)
            XCTAssertEqual(sqlite3_step(prepared), SQLITE_DONE)
            sqlite3_finalize(prepared)
            sqlite3_close(openedDatabase)

            try await lifecycle.startForBootstrap(ownerUserID: "user-1")
            let run = try await NativeLocalAgentRuntimeClient(host: lifecycle).run(
                ownerUserID: "user-1",
                runID: "large-response-run"
            )
            guard case let .object(outcome)? = run.terminalOutcome,
                  case let .string(roundTrippedContent)? = outcome["content"] else {
                return XCTFail("Large terminal outcome did not round-trip")
            }
            XCTAssertEqual(roundTrippedContent.count, largeContent.count)
            await lifecycle.stop()
        } catch {
            await lifecycle.stop()
            throw error
        }
    }

    func testFrameCodecReadUsesDeadline() throws {
        let pipe = Pipe()
        defer {
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
        }
        let deadline = LocalAgentHostFrameCodec.deadline(timeoutMilliseconds: 25)
        XCTAssertThrowsError(
            try LocalAgentHostFrameCodec.read(
                from: pipe.fileHandleForReading,
                deadline: deadline
            )
        ) { error in
            XCTAssertEqual(error as? NativeLocalAgentHostError, .requestTimedOut)
        }
    }

    func testFrameCodecInfiniteReadStopsWhenTransportIsCancelled() async throws {
        let pipe = Pipe()
        defer {
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
        }
        let probe = LocalAgentHostReadCancellationProbe()
        let completion = expectation(description: "infinite response read is cancelled")
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                _ = try LocalAgentHostFrameCodec.read(
                    from: pipe.fileHandleForReading,
                    deadline: UInt64.max,
                    shouldCancel: { probe.shouldCancel }
                )
                probe.finish(error: nil)
            } catch {
                probe.finish(error: error)
            }
            completion.fulfill()
        }

        try await Task.sleep(for: .milliseconds(50))
        probe.cancel()
        await fulfillment(of: [completion], timeout: 1)
        XCTAssertTrue(probe.error is CancellationError)
    }

    func testDefaultHostLaunchClassifiesEveryInstallerTool() {
        let database = URL(fileURLWithPath: "/tmp/chatos-installer-safety-test.sqlite3")
        let configuration = NativeLocalAgentHostConfiguration(
            executableURL: URL(fileURLWithPath: "/tmp/chatos_local_agent_host"),
            databaseURL: database
        )
        let arguments = ManagedLocalAgentHostProcess.arguments(
            configuration: configuration,
            database: database,
            ownerUserID: "user-1"
        )
        func toolNames(after flag: String) -> Set<String> {
            Set(zip(arguments, arguments.dropFirst()).compactMap { option, value in
                option == flag ? value : nil
            })
        }
        let readOnly = toolNames(after: "--read-only-tool")
        let exempt = toolNames(after: "--approval-exempt-tool")
        let expectedReads: Set<String> = [
            "plugin_installer_search_npm", "plugin_installer_resolve_npm",
            "plugin_installer_inspect_npm", "plugin_installer_inspect_source",
            "plugin_installer_list_installed", "plugin_installer_search_marketplace",
            "plugin_installer_discover_repository", "plugin_installer_resolve_release",
        ]
        let expectedInstalls: Set<String> = [
            "plugin_installer_install_npm", "plugin_installer_install_source",
            "plugin_installer_install_marketplace",
        ]
        XCTAssertTrue(expectedReads.isSubset(of: readOnly))
        XCTAssertTrue(expectedReads.isDisjoint(with: exempt))
        XCTAssertTrue(expectedInstalls.isSubset(of: exempt))
        XCTAssertTrue(expectedInstalls.isDisjoint(with: readOnly))

        // Fail when a new installer tool is exposed without a Host safety decision.
        let catalogNames = Set(NativeLocalAgentPlatformToolCatalog.pluginInstallerTools.compactMap {
            value -> String? in
            guard case let .object(tool) = value,
                  case let .string(name)? = tool["name"],
                  name.hasPrefix("plugin_installer_") else { return nil }
            return name
        })
        XCTAssertEqual(catalogNames, expectedReads.union(expectedInstalls))
        XCTAssertEqual(catalogNames, NativeLocalAgentPlatformToolCatalog.pluginInstallerToolNames)
        XCTAssertFalse(readOnly.contains("plugin_installer_unknown"))
        XCTAssertFalse(exempt.contains("plugin_installer_unknown"))
    }

    func testLaunchArgumentsAndEnvironmentKeepMemoryTokenOffCommandLine() throws {
        let database = URL(fileURLWithPath: "/tmp/chatos-local-agent-test.sqlite3")
        let configuration = NativeLocalAgentHostConfiguration(
            executableURL: URL(fileURLWithPath: "/tmp/chatos_local_agent_host"),
            databaseURL: database,
            readOnlyToolNames: ["read_b", "read_a"],
            approvalExemptToolNames: ["approve_b", "approve_a"],
            memoryBaseURL: URL(string: "https://gateway.example/api/memory")!,
            memorySourceID: "local_agent",
            memoryTimeoutMilliseconds: 12_345,
            maximumConcurrentWorkItems: 7
        )
        let arguments = ManagedLocalAgentHostProcess.arguments(
            configuration: configuration,
            database: database,
            ownerUserID: "user-1"
        )
        XCTAssertTrue(arguments.contains("https://gateway.example/api/memory"))
        XCTAssertTrue(arguments.contains("local_agent"))
        XCTAssertTrue(arguments.contains("12345"))
        XCTAssertTrue(arguments.contains("--max-concurrent-work-items"))
        XCTAssertTrue(arguments.contains("--initial-concurrent-work-items"))
        XCTAssertTrue(arguments.contains("7"))
        XCTAssertFalse(arguments.contains("memory-secret"))
        XCTAssertFalse(arguments.contains("--disable-workers"))
        XCTAssertEqual(arguments.last, "--stdio")

        let bootstrapArguments = ManagedLocalAgentHostProcess.arguments(
            configuration: configuration,
            database: database,
            ownerUserID: "user-1",
            workersEnabled: false
        )
        XCTAssertEqual(bootstrapArguments.suffix(2), ["--disable-workers", "--stdio"])

        let environment = ManagedLocalAgentHostProcess.safeEnvironment(
            credentialEnvironment: [
                "CHATOS_LOCAL_AGENT_MODEL_MODEL_1": "model-secret",
                "CHATOS_MEMORY_ACCESS_TOKEN": "memory-secret",
            ]
        )
        XCTAssertEqual(environment["CHATOS_MEMORY_ACCESS_TOKEN"], "memory-secret")
        XCTAssertEqual(environment["CHATOS_LOCAL_AGENT_MODEL_MODEL_1"], "model-secret")
    }

    func testFrameCodecRejectsEmptyOversizedAndTruncatedFrames() throws {
        let sink = Pipe()
        XCTAssertThrowsError(try LocalAgentHostFrameCodec.write(Data(), to: sink.fileHandleForWriting))
        XCTAssertThrowsError(try LocalAgentHostFrameCodec.write(
            Data(count: LocalAgentHostFrameCodec.maximumMessageBytes + 1),
            to: sink.fileHandleForWriting
        ))

        let truncated = Pipe()
        try truncated.fileHandleForWriting.write(contentsOf: Data([0, 0, 0, 4, 1, 2]))
        try truncated.fileHandleForWriting.close()
        XCTAssertThrowsError(
            try LocalAgentHostFrameCodec.read(from: truncated.fileHandleForReading)
        ) { error in
            XCTAssertEqual(error as? NativeLocalAgentHostError, .notRunning)
        }

        let invalidLength = Pipe()
        try invalidLength.fileHandleForWriting.write(contentsOf: Data([0, 0, 0, 0]))
        try invalidLength.fileHandleForWriting.close()
        XCTAssertThrowsError(
            try LocalAgentHostFrameCodec.read(from: invalidLength.fileHandleForReading)
        ) { error in
            XCTAssertEqual(error as? NativeLocalAgentHostError, .invalidFrame)
        }
    }
}
