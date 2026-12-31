import Darwin
import Foundation
import Testing
@testable import ChatOSConnector

struct LegacyTerminalDiscoveryTests {
    private let scope = AgentTerminalScope(owner: "owner", room: "room", agent: "agent", project: "project")

    /// Simulate an older app that exited after starting a server with a child listener.
    /// Both listeners are restricted to loopback and exit even when a test is interrupted.
    private func launch(root: URL, name: String, marked: Bool = true) async throws -> LegacyTerminalLaunch {
        let command = """
            import os, socket, time, signal, sys
            origin = os.getcwd()
            name = sys.argv[1]
            if os.fork(): os._exit(0)
            os.setpgid(0,0)
            child = os.fork() == 0
            signal.alarm(20)
            s = socket.socket()
            s.bind(('127.0.0.1', 0))
            s.listen(1)
            with open(name + ('.child' if child else '.leader'), 'w') as out:
                out.write(str(s.getsockname()[1]))
            while os.path.isdir(origin): time.sleep(0.05)
            """
        let proc = Process()
        let argv = ["-B", "-c", command, name]
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = argv
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        proc.currentDirectoryURL = root
        let home = try NativeTerminalSandbox.projectHomeURL(
            workspace: NativePluginSandboxProfile.canonicalPath(root.path), readOnly: false)
        proc.environment = ["HOME": home.path, "ZDOTDIR": marked ? "/tmp/chatos-terminal-\(UUID())" : "/tmp"]
        let start = Int64(Date().timeIntervalSince1970 * 1000)
        try proc.run()
        proc.waitUntilExit()
        try #require(proc.terminationStatus == 0)
        for _ in 0..<100 {
            if [".leader", ".child"].allSatisfy({ port(name + $0, root: root) != nil }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(port(name + ".child", root: root) != nil)
        try #require(port(name + ".leader", root: root) != nil)
        return .init(runID: "old", terminalID: UUID().uuidString, path: ".", executable: "python3",
                     argumentsSHA256: NativePluginHash.sha256(Data((argv.joined(separator: "\0") + "\0").utf8)),
                     claimedAt: start, completedAt: Int64(Date().timeIntervalSince1970 * 1000))
    }

    private func port(_ file: String, root: URL) -> Int? {
        (try? String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)).flatMap(Int.init)
    }

    @Test
    func verifiedLegacyGroupStopsOnlyAfterListingAndRevalidation() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let root = fixture.root
        let target = try await launch(root: root, name: "old")
        let keep = try await launch(root: root, name: "keep")
        let unmarked = try await launch(root: root, name: "unmarked", marked: false)
        let authority = HistoryAuthority()
        let history = LegacyTerminalDiscovery(fetch: { _, _ in [target, keep, unmarked] },
            authorized: { context, run in await authority.allowed && context == scope && run == "old" })
        let store = NativeLocalAgentTerminalStore(history: history)
        let args: [String: NativeJSONValue] = ["terminal_id": .string(target.terminalID)]
        func call(_ name: String, run: String = "new") async throws -> NativeJSONValue {
            try await store.call(name: name, arguments: name == "process_list" ? [:] : args, projectRoot: root,
                                 ownerRunID: run, restrictToWorkspace: true, agentScope: scope)
        }
        await #expect(throws: NativeLocalAgentPlatformToolError.self) { _ = try await call("process_kill") }
        let list = try await call("process_list")
        #expect(try list.number("visible_total") == 2)
        #expect(!list.canonicalJSONString.contains("signal.alarm"))
        #expect(!list.canonicalJSONString.contains(unmarked.terminalID))
        let poll = try await call("process_poll")
        #expect(try poll.string("origin") == "verified_history")
        #expect(try poll.number("group_size") == 2)
        let expected = try ["old.leader","old.child"].map { try #require(port($0, root: root)) }.sorted()
        #expect(try poll.array("listening_ports") == expected.map { .number(Double($0)) })
        #expect(await store.cancel(ownerRunID: "old") == 0)
        for name in ["process_log", "process_write", "process_wait"] {
            await #expect(throws: NativeLocalAgentPlatformToolError.self) { _ = try await call(name) }
        }
        await #expect(throws: NativeLocalAgentPlatformToolError.self) { _ = try await call("process_kill", run: "unrelated") }
        await authority.revoke()
        await #expect(throws: NativeLocalAgentPlatformToolError.self) { _ = try await call("process_kill") }
        await authority.restore()
        let result = try await call("process_kill")
        #expect(try result.bool("ok"))
        let remaining = try await call("process_list")
        #expect(try remaining.number("visible_total") == 1)
        #expect(remaining.canonicalJSONString.contains(keep.terminalID))
    }

    @Test
    func rejectsAmbiguousReceiptsChangedArgumentsAndWrongLaunchTime() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let root = fixture.root
        let original = try await launch(root: root, name: "check")
        func modified(digest: String? = nil, delta: Int64 = 0) -> LegacyTerminalLaunch {
            .init(runID: original.runID, terminalID: UUID().uuidString, path: ".", executable: original.executable,
                  argumentsSHA256: digest ?? original.argumentsSHA256, claimedAt: original.claimedAt + delta,
                  completedAt: original.completedAt + delta)
        }
        for records in [[original, modified()], [modified(digest: String(repeating: "0", count: 64))], [modified(delta: 8000)]] {
            let history = LegacyTerminalDiscovery(fetch: { _, _ in records }, authorized: { _, _ in true })
            let found = try await history.discover(scope: scope, root: root, run: "new")
            #expect(found.isEmpty)
        }
    }
}

private actor HistoryAuthority {
    var allowed = true
    func revoke() { allowed = false }
    func restore() { allowed = true }
}
