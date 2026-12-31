import Foundation
import Testing
@testable import ChatOSConnector

struct AgentTerminalRegistryTests {
    @Test
    func managedServiceSurvivesResetAndRecoversOnlyForVerifiedAgentScope() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let root = fixture.root
        let ledger = root.appendingPathComponent("ledger")
        let first = NativeMCPTerminalStore(registryDirectory: ledger)
        let scope = AgentTerminalScope(owner: "account", room: "chat", agent: "agent", project: "project")
        let command = "printf private-output; exec /bin/sleep 30"
        let started = try await first.execute(command: command, cwd: root, projectRoot: root, background: true,
            ownerRunID: "one", restrictToWorkspace: true, agentScope: scope, serviceName: "preview-123")
        let id = try started.string("terminal_id")
        let args: [String: NativeJSONValue] = ["terminal_id": .string(id)]
        let path = ledger.appendingPathComponent(id + ".json")
        let record = try Data(contentsOf: path)
        #expect(!String(decoding: record, as: UTF8.self).contains("private-output"))
        #expect(await first.cancel(ownerRunID: "one") == 0)
        await first.prepareToExit()
        let second = NativeMCPTerminalStore(registryDirectory: ledger)
        let restricted: [AgentTerminalScope] = [
            .init(owner: "other", room: "chat", agent: "agent", project: "project"),
            .init(owner: "account", room: "other", agent: "agent", project: "project"),
            .init(owner: "account", room: "chat", agent: "other", project: "project"),
            .init(owner: "account", room: "chat", agent: "agent", project: "other"),
        ]
        for other in restricted {
            let list = try await second.call(name: "process_list", arguments: [:], projectRoot: root,
                ownerRunID: "two", restrictToWorkspace: true, agentScope: other)
            #expect(try list.array("processes").isEmpty)
            await #expect(throws: NativeMCPTerminalError.self) {
                _ = try await second.call(name: "process_kill", arguments: args, projectRoot: root,
                    ownerRunID: "two", agentScope: other)
            }
        }
        for name in ["process_log", "process_write", "process_wait"] {
            await #expect(throws: NativeMCPTerminalError.self) {
                _ = try await first.call(name: name, arguments: args, projectRoot: root,
                    ownerRunID: "two", agentScope: scope)
            }
        }
        await #expect(throws: NativeMCPTerminalError.self) {
            _ = try await second.call(name: "process_kill", arguments: args, projectRoot: ledger,
                ownerRunID: "two", agentScope: scope)
        }
        let listed = try await second.call(name: "process_list", arguments: [:], projectRoot: root,
            ownerRunID: "two", restrictToWorkspace: true, agentScope: scope)
        let visible = try #require(listed.array("processes").first)
        #expect(try visible.string("service_name") == "preview-123")
        #expect(try visible.string("terminal_id") == id)
        #expect(!visible.canonicalJSONString.contains("private-output"))
        var invalid = try #require(JSONSerialization.jsonObject(with: record) as? [String: Any])
        invalid["seconds"] = 1
        try JSONSerialization.data(withJSONObject: invalid).write(to: path)
        let stale = NativeMCPTerminalStore(registryDirectory: ledger)
        await #expect(throws: NativeMCPTerminalError.self) {
            _ = try await stale.call(name: "process_kill", arguments: args, projectRoot: root,
                ownerRunID: "two", agentScope: scope)
        }
        try record.write(to: path)
        let status = try await second.call(name: "process_poll", arguments: args, projectRoot: root,
            ownerRunID: "two", agentScope: scope)
        #expect(try status.bool("busy"))
        let stopped = try await second.call(name: "process_kill", arguments: args, projectRoot: root,
            ownerRunID: "two", agentScope: scope)
        #expect(try stopped.bool("ok"))
        #expect(!FileManager.default.fileExists(atPath: path.path))
    }

    @Test
    func stoppingOneRecoveredServiceLeavesTheOtherListenerAvailable() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let root = fixture.root
        let ledger = root.appendingPathComponent("ledger")
        let scope = AgentTerminalScope(owner: "owner", room: "chat", agent: "agent", project: "p")
        do {
            let original = NativeMCPTerminalStore(registryDirectory: ledger)
            for name in ["keep", "stop"] {
                _ = try await original.execute(command: #"""
                    exec /usr/bin/perl -MIO::Socket::INET -e '
                      alarm 15;
                      my $s = IO::Socket::INET->new(LocalAddr=>"127.0.0.1", LocalPort=>0, Listen=>4) or die $!;
                      open my $out, ">", $ARGV[0] or die $!;
                      print $out $s->sockport; close $out;
                      while (my $c = $s->accept) {
                        while (<$c>) { last if /^\r?$/; }
                        print $c "HTTP/1.0 200 OK\r\nContent-Length: 4\r\n\r\n".$ARGV[0];
                        close $c;
                      }
                    ' \#(name)
                    """#, cwd: root, projectRoot: root, background: true, ownerRunID: "original",
                    restrictToWorkspace: true, agentScope: scope, serviceName: name)
            }
            await original.prepareToExit()
        }
        let restored = NativeMCPTerminalStore(registryDirectory: ledger)
        func checkListeners(_ expected: String) async throws {
            let checked = try await restored.execute(command: #"""
                for name in keep stop; do
                    port=$(cat "$name") || exit 1
                    /usr/bin/curl -qfsS --noproxy "*" --max-time 2 "http://127.0.0.1:$port/" || [[ $? == 7 ]] || exit 1
                done
                """#, cwd: root, projectRoot: root, background: false,
                ownerRunID: "later", restrictToWorkspace: true, agentScope: scope)
            let response = try checked.string("stdout")
            let diagnostics = try checked.string("stderr")
            #expect(try checked.bool("success"), "\(diagnostics)")
            #expect(response == expected, "\(diagnostics)")
        }
        for _ in 0..<100 {
            if ["keep", "stop"].allSatisfy({ FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await checkListeners("keepstop")
        let page = try await restored.call(name: "process_list", arguments: ["limit": .number(1)],
            projectRoot: root, ownerRunID: "later", restrictToWorkspace: true, agentScope: scope)
        #expect(try page.bool("has_more"))
        #expect(try page.number("visible_total") == 2)
        let next = try await restored.call(name: "process_list",
            arguments: ["limit": .number(1), "offset": .number(Double(try page.number("next_offset")))],
            projectRoot: root, ownerRunID: "later", restrictToWorkspace: true, agentScope: scope)
        #expect(try !next.bool("has_more"))
        #expect(try page.array("processes").first != next.array("processes").first)
        for name in ["stop", "keep"] {
            let list = try await restored.call(name: "process_list", arguments: [:], projectRoot: root,
                ownerRunID: "later", restrictToWorkspace: true, agentScope: scope)
            let entry = try #require(list.array("processes").first { try $0.string("service_name") == name })
            let result = try await restored.call(name: "process_kill",
                arguments: ["terminal_id": .string(try entry.string("terminal_id"))], projectRoot: root,
                ownerRunID: "later", restrictToWorkspace: true, agentScope: scope)
            #expect(try result.bool("ok"))
            try await checkListeners(name == "stop" ? "keep" : "")
        }
    }

    @Test
    func revokedComputerAccessDeniesIOButDoesNotStopTheService() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let root = fixture.root
        let ledger = root.appendingPathComponent("ledger")
        let store = NativeMCPTerminalStore(registryDirectory: ledger)
        let scope = AgentTerminalScope(owner: "owner", room: "room", agent: "agent", project: "p")
        let started = try await store.execute(command: "exec /bin/sleep 15", cwd: root, projectRoot: root,
            background: true, ownerRunID: "one", restrictToWorkspace: false, agentScope: scope, serviceName: "api")
        let id = try started.string("terminal_id")
        let args: [String: NativeJSONValue] = ["terminal_id": .string(id)]
        for name in ["process_write", "process_log"] {
            await #expect(throws: NativeMCPTerminalError.self) {
                _ = try await store.call(name: name, arguments: args, projectRoot: root,
                    ownerRunID: "one", restrictToWorkspace: true, agentScope: scope)
            }
        }
        await #expect(throws: NativeMCPTerminalError.self) {
            _ = try await store.execute(command: "true", cwd: root, projectRoot: root, background: true,
                ownerRunID: "two", restrictToWorkspace: true, agentScope: scope, serviceName: "api")
        }
        let stopped = try await store.call(name: "process_kill", arguments: args, projectRoot: root,
            ownerRunID: "two", restrictToWorkspace: true, agentScope: scope)
        #expect(try stopped.bool("killed"))
    }

    @Test
    func serviceIgnoringTerminationRemainsVisibleAndStopIsUnconfirmed() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let root = fixture.root
        let store = NativeMCPTerminalStore(registryDirectory: root.appendingPathComponent("ledger"))
        let scope = AgentTerminalScope(owner: "owner", room: "room", agent: "agent", project: "p")
        let started = try await store.execute(command: """
            trap '' TERM
            echo ready > ready
            for i in {1..160}; do [[ -e finish ]] && break; sleep 0.05; done
            """, cwd: root, projectRoot: root, background: true, ownerRunID: "one",
            restrictToWorkspace: true, agentScope: scope, serviceName: "slow")
        let args: [String: NativeJSONValue] = ["terminal_id": .string(try started.string("terminal_id"))]
        let ready = root.appendingPathComponent("ready")
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: ready.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(FileManager.default.fileExists(atPath: ready.path))
        let result = try await store.call(name: "process_kill", arguments: args, projectRoot: root,
            ownerRunID: "two", restrictToWorkspace: true, agentScope: scope)
        #expect(try !result.bool("ok"))
        #expect(try result.bool("is_error"))
        #expect(try result.string("status") == "stop_unconfirmed")
        let state = try await store.call(name: "process_poll", arguments: args, projectRoot: root,
            ownerRunID: "two", restrictToWorkspace: true, agentScope: scope)
        #expect(try state.bool("busy"))
        try Data().write(to: root.appendingPathComponent("finish"))
        let end = try await store.call(name: "process_wait", arguments: args, projectRoot: root,
            ownerRunID: "one", restrictToWorkspace: true, agentScope: scope)
        #expect(try end.bool("exited"))
    }

    @Test
    func invalidServiceRegistrationFailsBeforeLaunch() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let root = fixture.root
        let ledger = root.appendingPathComponent("ledger")
        let scope = AgentTerminalScope(owner: "owner", room: "room", agent: "agent", project: "p")
        let store = NativeMCPTerminalStore(registryDirectory: ledger)
        for (name, background, timeout) in [("bad\nname", true, nil), ("api", false, nil), ("api", true, 1000)] {
            await #expect(throws: NativeMCPTerminalError.self) {
                _ = try await store.execute(command: "touch unexpected", cwd: root, projectRoot: root,
                    background: background, timeoutMilliseconds: timeout, ownerRunID: "one",
                    restrictToWorkspace: true, agentScope: scope, serviceName: name)
            }
        }
        try FileManager.default.createSymbolicLink(at: ledger, withDestinationURL: root)
        await #expect(throws: (any Error).self) {
            _ = try await store.execute(command: "touch unexpected", cwd: root, projectRoot: root, background: true,
                ownerRunID: "one", restrictToWorkspace: true, agentScope: scope, serviceName: "api")
        }
        #expect(await store.processes.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("unexpected").path))
    }

    @Test(arguments: [true, false])
    func temporaryBackgroundCommandsFollowCancellationAcrossRestart(restart: Bool) async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let root = fixture.root
        let ledger = root.appendingPathComponent("ledger")
        let scope = AgentTerminalScope(owner: "owner", room: "room", agent: "agent", project: nil)
        let first = NativeMCPTerminalStore(registryDirectory: ledger)
        let started = try await first.execute(command: "sleep 30", cwd: root, projectRoot: root,
            background: true, ownerRunID: "one", restrictToWorkspace: true, agentScope: scope)
        let id = try started.string("terminal_id")
        let second = restart ? NativeMCPTerminalStore(registryDirectory: ledger) : first
        #expect(await second.recoveredTemporaryRuns() == (restart ? ["one"] : []))
        #expect(await second.cancel(ownerRunID: "other") == 0)
        #expect(await second.cancel(ownerRunID: "one") == 1)
        let ended = try await first.call(name: "process_wait",
            arguments: ["terminal_id": .string(id), "timeout_ms": .number(2500)],
            projectRoot: root, ownerRunID: "one", agentScope: scope)
        #expect(try ended.bool("exited"))
    }

    @Test(arguments: [false, true])
    func computerFilesDoNotGrantSignalOrRegistryAccess(readOnly: Bool) async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let root = fixture.root
        let project = root.appendingPathComponent("project")
        let ledger = root.appendingPathComponent("ledger")
        for dir in [project, ledger] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer {
            if let home = try? NativeTerminalSandbox.projectHome(
                workspace: project.resolvingSymlinksInPath().path, readOnly: readOnly
            ) { try? FileManager.default.removeItem(at: home) }
        }
        try "visible".write(to: root.appendingPathComponent("outside"), atomically: true, encoding: .utf8)
        try "private".write(to: ledger.appendingPathComponent("entry"), atomically: true, encoding: .utf8)
        let store = NativeMCPTerminalStore(registryDirectory: ledger)
        let result = try await store.execute(command: """
            cat ../outside || exit 1
            cat ../ledger/entry && exit 2
            (echo bad > ../ledger/new) && exit 3
            kill -0 \(getpid()) && exit 4
            if (echo changed > ../change); then echo writable; else echo readonly; fi
            """, cwd: project, projectRoot: project, background: false, ownerRunID: "run",
            readOnlyProject: readOnly, restrictToWorkspace: false,
            agentScope: .init(owner: "alice", room: "chat", agent: "a", project: "p"))
        #expect(try result.bool("success"))
        #expect(try result.string("stdout") == (readOnly ? "visiblereadonly\n" : "visiblewritable\n"))
    }
}
