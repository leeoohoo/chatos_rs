import Foundation
import Testing
@testable import ChatOSConnector

struct NativeMCPTerminalStoreTests {
    @Test
    func taskShellEnvironmentDropsInheritedGitLocationOverrides() {
        let sanitized = NativeMCPTerminalStore.sanitizedEnvironment([
            "PATH": "/usr/bin:/bin",
            "LANG": "en_US.UTF-8",
            "GIT_DIR": "/real/repository/.git",
            "GIT_WORK_TREE": "/candidate",
            "GIT_INDEX_FILE": "/real/repository/.git/index",
            "GIT_COMMON_DIR": "/real/repository/.git",
            "GIT_OBJECT_DIRECTORY": "/real/repository/.git/objects",
            "GIT_ALTERNATE_OBJECT_DIRECTORIES": "/alternate/objects",
        ])

        #expect(sanitized == [
            "PATH": "/usr/bin:/bin",
            "LANG": "en_US.UTF-8",
        ])
    }

    @Test
    func directReadOnlyTaskShellReadsSourceAndOnlyWritesToPrivateScratch() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let source = fixture.root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        let existing = source.appendingPathComponent("existing.txt")
        try "original".write(to: existing, atomically: true, encoding: .utf8)
        let outside = fixture.root.appendingPathComponent("outside.txt")
        let store = NativeMCPTerminalStore()

        let result = try await store.execute(
            command: """
            cat existing.txt
            (printf modified > existing.txt) 2>/dev/null && exit 41
            (printf outside > \(shellQuote(outside.path))) 2>/dev/null && exit 42
            printf scratch > "$TMPDIR/allowed.txt" && cat "$TMPDIR/allowed.txt"
            """,
            cwd: source,
            projectRoot: source,
            background: false,
            readOnlyProject: true
        )

        #expect(try result.bool("success"))
        #expect(try result.string("stdout") == "originalscratch")
        #expect(try String(contentsOf: existing, encoding: .utf8) == "original")
        #expect(!FileManager.default.fileExists(atPath: outside.path))
    }

    @Test(arguments: [true, false])
    func privateProjectShellEnforcesSelectedDirectory(readOnly: Bool) async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let project = fixture.root.appendingPathComponent("selected project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let outside = fixture.root.appendingPathComponent("outside")
        try "secret".write(to: outside, atomically: true, encoding: .utf8)
        let inside = project.appendingPathComponent("inside")
        try "initial".write(to: inside, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: project.appendingPathComponent("link"), withDestinationURL: outside)
        let result = try await NativeMCPTerminalStore().execute(
            command: """
            ls . >/dev/null || exit 40
            ls .. && exit 41
            cat ../outside && exit 42
            cat link && exit 43
            (printf modified > link) && exit 44
            (printf modified > \(shellQuote(outside.path))) && exit 45
            rm ../outside && exit 46
            (printf edited > inside)
            cat inside
            """,
            cwd: project, projectRoot: project, background: false,
            readOnlyProject: readOnly, restrictToWorkspace: true
        )
        #expect(try result.bool("success"))
        #expect(try result.string("stdout") == (readOnly ? "initial" : "edited"))
        #expect(try String(contentsOf: outside, encoding: .utf8) == "secret")
    }

    @Test(arguments: [true, false])
    func privateShellSupportsHereDocumentsInItsOwnScratch(readOnly: Bool) async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let result = try await NativeMCPTerminalStore().execute(
            command: """
            set -e
            [[ "$TMPPREFIX" == "$TMPDIR/"* ]]
            cat <<'END'
            first line
            second line
            END
            """,
            cwd: fixture.root, projectRoot: fixture.root, background: false,
            readOnlyProject: readOnly, restrictToWorkspace: true
        )
        let errors = try result.string("stderr")
        #expect(try result.bool("success"), "\(errors)")
        #expect(try result.string("stdout") == "first line\nsecond line\n")
    }

    @Test
    func finderPathIncludesHomebrewWithoutDuplicatingExistingTools() {
        for path in ["/usr/bin:/bin", "/usr/local/bin:/usr/bin:/opt/homebrew/bin"] {
            let dirs = NativeMCPTerminalStore.projectSearchPath(path).split(separator: ":")
            #expect(dirs.filter { $0 == "/usr/local/bin" }.count == 1)
            #expect(dirs.filter { $0 == "/opt/homebrew/bin" }.count == 1)
        }
    }

    @Test(arguments: [true, false])
    func projectShellResolvesSystemToolsWithoutListingApplications(readOnly: Bool) async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let result = try await NativeMCPTerminalStore().execute(
            command: """
            set -e
            /bin/sh -c 'echo shell'
            case "$(command -v python3)" in
                /Applications/Xcode.app/*|/Library/Developer/CommandLineTools/*)
                    python3 -c 'import json; assert json.loads("123") == 123' ;;
            esac
            ls /Applications >/dev/null 2>&1 && exit 41
            ls /Library/Developer >/dev/null 2>&1 && exit 42
            echo ok
            """,
            cwd: fixture.root, projectRoot: fixture.root, background: false,
            readOnlyProject: readOnly, restrictToWorkspace: true
        )
        let errors = try result.string("stderr")
        #expect(try result.bool("success"), "\(errors)")
        #expect(errors.isEmpty)
        #expect(try result.string("stdout") == "shell\nok\n")
    }

    @Test(arguments: [true, false])
    func projectShellCanServeAndRequestLocalHTTP(readOnly: Bool) async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let result = try await NativeMCPTerminalStore().execute(
            command: #"""
            set -e
            /usr/bin/perl -MIO::Socket::INET -e '
              alarm 8;
              my $s = IO::Socket::INET->new(LocalAddr=>"127.0.0.1", LocalPort=>0, Listen=>1) or die "bind $!";
              my $pid = fork; die "fork $!" unless defined $pid;
              if (!$pid) {
                exec "/usr/bin/curl", "-qfsS", "--noproxy", "*", "--max-time", "4", "http://127.0.0.1:".$s->sockport."/";
                die "curl $!";
              }
              my $c = $s->accept or die "accept $!";
              while (<$c>) { last if /^\r?$/; }
              print $c "HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nok";
              close $c;
              waitpid $pid, 0; exit($? >> 8);
            '
            """#,
            cwd: fixture.root, projectRoot: fixture.root, background: false,
            readOnlyProject: readOnly, restrictToWorkspace: true
        )
        let errors = try result.string("stderr")
        #expect(try result.bool("success"), "\(errors)")
        #expect(try result.string("stdout") == "ok")
    }

    @Test(.enabled(if: ["/usr/local/bin/go", "/opt/homebrew/bin/go"].contains {
        FileManager.default.isExecutableFile(atPath: $0)
    }))
    func projectShellCanBuildWithHomebrewAndCheckGit() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let project = fixture.root.appendingPathComponent("nested/sub project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let result = try await NativeMCPTerminalStore().execute(
            command: #"""
            set -e
            git init -q
            git status --short
            export GOTELEMETRY=off GOENV=off GOPROXY=off GOTOOLCHAIN=local
            printf 'package main\nfunc main(){ print("ran") }\n' > main.go
            go build -o probe main.go
            ./probe 2>&1
            """#,
            cwd: project, projectRoot: project, background: false, restrictToWorkspace: true
        )
        let errors = try result.string("stderr")
        #expect(try result.bool("success"), "\(errors)")
        #expect(try result.string("stdout") == "ran")
    }

    @Test
    func revocationBlocksInputToPreviousUnrestrictedProcess() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore()
        let result = try await store.execute(
            command: "read -r reply && printf accepted > received",
            cwd: fixture.root, projectRoot: fixture.root, background: true, ownerRunID: "run"
        )
        let id = try result.string("terminal_id")
        do {
            _ = try await store.call(
                name: "process_write",
                arguments: ["terminal_id": .string(id), "data": .string("next"), "submit": .bool(true)],
                projectRoot: fixture.root, ownerRunID: "run", restrictToWorkspace: true
            )
            Issue.record("Revoked shell accepted input")
        } catch NativeMCPTerminalError.processNotFound {}
        _ = await store.cancel(ownerRunID: "run")
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("received").path))
    }

    @Test
    func backgroundProcessCanBePolledAndWaited() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore()
        let started = try await store.execute(
            command: "printf 'first\\n'; sleep 0.1; printf 'second\\n'",
            cwd: fixture.root,
            projectRoot: fixture.root,
            background: true
        )
        let id = try started.string("terminal_id")
        let waited = try await store.call(
            name: "process_wait",
            arguments: [
                "terminal_id": .string(id),
                "timeout_ms": .number(5_000),
            ],
            projectRoot: fixture.root
        )
        let output = try waited.string("output")

        #expect(output.contains("first"))
        #expect(output.contains("second"))
        #expect(try waited.bool("exited"))
    }

    @Test
    func backgroundPipelineReturnsTheCommandFailureAfterWaitingAndPolling() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore()
        let start = try await store.execute(
            command: "(echo matched; exit 17) | grep matched", cwd: fixture.root,
            projectRoot: fixture.root, background: true
        )
        let id = try start.string("terminal_id")
        for tool in ["process_wait", "process_poll"] {
            let result = try await store.call(
                name: tool, arguments: ["terminal_id": .string(id)], projectRoot: fixture.root
            )
            #expect(try result.number("exit_code") == 17)
            #expect(try !result.bool("success"))
        }
    }

    @Test
    func oneExitEventResumesAllConcurrentWaiters() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore()
        let started = try await store.execute(
            command: "sleep 0.2",
            cwd: fixture.root,
            projectRoot: fixture.root,
            background: true
        )
        let id = try started.string("terminal_id")
        let root = fixture.root

        let results = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    let waited = try await store.call(
                        name: "process_wait",
                        arguments: [
                            "terminal_id": .string(id),
                            "timeout_ms": .number(5_000),
                        ],
                        projectRoot: root
                    )
                    return try waited.bool("exited")
                }
            }
            var values: [Bool] = []
            for try await value in group { values.append(value) }
            return values
        }

        #expect(results.count == 12)
        #expect(results.allSatisfy { $0 })
    }

    @Test
    func quietTaskWaitDoesNotCheckpointWithoutNewOutput() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore(taskReviewInterval: .milliseconds(30))
        let runID = "silent-build"
        defer { Task { _ = await store.cancel(ownerRunID: runID) } }
        let started = try await store.execute(
            command: "read -r first; echo received; read -r second", cwd: fixture.root,
            projectRoot: fixture.root, background: true, ownerRunID: runID
        )
        let id = try started.string("terminal_id")
        try await Task.sleep(for: .milliseconds(60))
        let quiet = try await store.processWait(id: id, projectRoot: fixture.root,
                                                timeoutMilliseconds: 120, allowsTaskInspection: true)
        #expect(try quiet.string("wait_status") == "timeout")
        #expect(try quiet.bool("busy"))
        #expect(try quiet.number("output_chars") == 0)
        _ = try await store.call(name: "process_write", arguments: [
            "terminal_id": .string(id), "data": .string("continue"), "submit": .bool(true),
        ], projectRoot: fixture.root, ownerRunID: runID)
        let changed = try await store.processWait(id: id, projectRoot: fixture.root,
                                                  timeoutMilliseconds: 2_000, allowsTaskInspection: true)
        #expect(try changed.string("wait_status") == "checkpoint")
        #expect(try changed.string("output").contains("received"))
    }

    @Test
    func foregroundHandoffDoesNotCheckpointTheSameOutputTwice() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore(taskReviewInterval: .milliseconds(200))
        let runID = "foreground-handoff"
        defer { Task { _ = await store.cancel(ownerRunID: runID) } }
        let started = try await store.execute(
            command: "echo started; read -r reply", cwd: fixture.root, projectRoot: fixture.root,
            background: false, ownerRunID: runID
        )
        try #require(try started.bool("background"))
        try #require(try started.string("output").contains("started"))
        let wait = try await store.processWait(id: try started.string("terminal_id"), projectRoot: fixture.root,
                                               timeoutMilliseconds: 350, allowsTaskInspection: true)
        #expect(try wait.string("wait_status") == "timeout")
        #expect(try wait.bool("busy"))
    }

    @Test
    func taskCheckpointLetsTheAgentInspectAndContinueAnAlreadyStartedProcess() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore(taskReviewInterval: .milliseconds(100))
        let runID = "cleanup-run"
        defer { Task { _ = await store.cancel(ownerRunID: runID) } }
        let started = try await store.execute(
            command: #"""
            printf 'cleanup applied\n' >> journal
            printf 'waiting to verify\n'
            read -r reply
            printf 'verified\n'
            """#,
            cwd: fixture.root,
            projectRoot: fixture.root,
            background: true,
            ownerRunID: runID,
            purpose: "Verify recorded changes"
        )
        let id = try started.string("terminal_id")
        let arguments: [String: NativeJSONValue] = ["terminal_id": .string(id), "timeout_ms": .number(1_000)]
        // Warm shell startup is unrelated to the silence interval after a real output.
        var didReceiveOutput = false
        for _ in 0..<100 {
            let poll = try await store.call(name: "process_poll", arguments: ["terminal_id": .string(id)],
                                            projectRoot: fixture.root, ownerRunID: runID)
            if try poll.string("output_tail").contains("waiting to verify") {
                didReceiveOutput = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(didReceiveOutput)
        let first = try await store.call(name: "process_wait", arguments: arguments, projectRoot: fixture.root,
                                         ownerRunID: runID, allowsTaskInspection: true)
        #expect(try first.string("wait_status") == "checkpoint")
        #expect(try first.string("purpose") == "Verify recorded changes")
        #expect(try first.bool("busy"))
        #expect(try !first.bool("completed"))
        #expect(try first.string("output").contains("waiting to verify"))
        let second = try await store.call(name: "process_wait", arguments: arguments, projectRoot: fixture.root,
                                          ownerRunID: runID, allowsTaskInspection: true)
        #expect(try second.string("wait_status") == "timeout")
        #expect(try second.bool("busy"))
        _ = try await store.call(name: "process_write", arguments: [
            "terminal_id": .string(id), "data": .string("continue"), "submit": .bool(true),
        ], projectRoot: fixture.root, ownerRunID: runID)
        let completed = try await store.call(name: "process_wait", arguments: arguments, projectRoot: fixture.root,
                                             ownerRunID: runID, allowsTaskInspection: true)
        #expect(try completed.bool("exited"))
        #expect(try completed.string("output").contains("verified"))
        let journal = try String(contentsOf: fixture.root.appendingPathComponent("journal"), encoding: .utf8)
        #expect(journal == "cleanup applied\n")
    }

    @Test
    func taskInspectionTargetsTheExactOwnedWaitAndLeavesTheProcessRunning() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore()
        let runID = "waiting-run"
        defer { Task { _ = await store.cancel(ownerRunID: runID) } }
        let started = try await store.execute(
            command: "read -r reply", cwd: fixture.root, projectRoot: fixture.root,
            background: true, ownerRunID: runID
        )
        let id = try started.string("terminal_id")
        async let waiting = store.call(name: "process_wait", arguments: [
            "terminal_id": .string(id), "timeout_ms": .number(2_000),
        ], projectRoot: fixture.root, ownerRunID: runID, allowsTaskInspection: true)
        for _ in 0..<100 {
            if await store.taskActivities(runIDs: [runID])[runID]?.terminal?.id == id { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!(await store.requestTaskInspection(runID: "other-run", terminalID: id)))
        #expect(await store.requestTaskInspection(runID: runID, terminalID: id))
        let observed = try await waiting
        #expect(try observed.string("wait_status") == "inspection_requested")
        #expect(try observed.bool("busy"))
    }

    @Test(arguments: [true, false])
    func closingStdinSendsEOFWithoutWritingAnExtraCharacter(legacy: Bool) async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore()
        let response = try await store.execute(command: "cat; printf done", cwd: fixture.root,
                                               projectRoot: fixture.root, background: true)
        let id = NativeJSONValue.string(try response.string("terminal_id"))
        _ = try await store.call(name: "process_write", arguments: ["terminal_id":id, "data":.string("part")],
                                 projectRoot: fixture.root)
        let closed = try await store.call(name: legacy ? "process" : "process_write",
            arguments: legacy ? ["action":.string("close"), "terminal_id":id] : ["close_stdin":.bool(true), "terminal_id":id],
            projectRoot: fixture.root)
        #expect(try closed.bool("stdin_closed"))
        let result = try await store.call(name: "process_wait", arguments: ["terminal_id":id, "timeout_ms":.number(3000)],
                                          projectRoot: fixture.root)
        #expect(try result.string("output") == "partdone")
        #expect(try result.bool("exited"))
    }

    @Test
    func stdinCanBeWrittenToRunningProcess() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore()
        let started = try await store.execute(
            command: "read value; printf 'received:%s\\n' \"$value\"",
            cwd: fixture.root,
            projectRoot: fixture.root,
            background: true
        )
        let id = try started.string("terminal_id")
        _ = try await store.call(
            name: "process_write",
            arguments: [
                "terminal_id": .string(id),
                "data": .string("hello"),
                "submit": .bool(true),
            ],
            projectRoot: fixture.root
        )
        let waited = try await store.call(
            name: "process_wait",
            arguments: [
                "terminal_id": .string(id),
                "timeout_ms": .number(5_000),
            ],
            projectRoot: fixture.root
        )

        #expect(try waited.string("output").contains("received:hello"))
    }

    @Test
    func cancellingForegroundExecutionTerminatesItsShellBeforeLateSideEffect() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore()
        let marker = fixture.root.appendingPathComponent("foreground-late.txt")
        let execution = Task {
            try await store.execute(
                command: "sleep 0.6; printf late > foreground-late.txt",
                cwd: fixture.root,
                projectRoot: fixture.root,
                background: false,
                ownerRunID: "executor-run-foreground"
            )
        }

        try await Task.sleep(for: .milliseconds(100))
        execution.cancel()
        do {
            _ = try await execution.value
            Issue.record("Cancelled foreground terminal execution unexpectedly completed")
        } catch is CancellationError {
            // Expected: cancellation must propagate instead of becoming a normal tool failure.
        }
        try await Task.sleep(for: .milliseconds(700))

        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test
    func foregroundExecutionTimesOutWithActionableFailureAndStopsLateSideEffect() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore()
        let marker = fixture.root.appendingPathComponent("foreground-timeout-late.txt")

        let result = try await store.execute(
            command: "/bin/sh -c 'sleep 2; printf late > foreground-timeout-late.txt'",
            cwd: fixture.root,
            projectRoot: fixture.root,
            background: false,
            timeoutMilliseconds: 1_000,
            ownerRunID: "executor-run-timeout"
        )

        #expect(try result.bool("timed_out"))
        #expect(!(try result.bool("success")))
        #expect(try result.string("finished_by") == "timeout")
        #expect(try result.string("error").contains("background=true"))
        try await Task.sleep(for: .milliseconds(1_200))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test
    func cancellingExecutorRunTerminatesItsBackgroundProcesses() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore()
        let marker = fixture.root.appendingPathComponent("background-late.txt")
        _ = try await store.execute(
            command: "sleep 0.6; printf late > background-late.txt",
            cwd: fixture.root,
            projectRoot: fixture.root,
            background: true,
            ownerRunID: "executor-run-background"
        )

        let cancelled = await store.cancel(ownerRunID: "executor-run-background")
        try await Task.sleep(for: .milliseconds(700))

        #expect(cancelled == 1)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test
    func processHandlesAreIsolatedByOwningLocalAgentRun() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeLocalAgentTerminalStore()
        let started = try await store.execute(
            command: "sleep 5",
            cwd: fixture.root,
            projectRoot: fixture.root,
            background: true,
            ownerRunID: "run-a"
        )
        let id = try started.string("terminal_id")
        let arguments: [String: NativeJSONValue] = ["terminal_id": .string(id)]

        do {
            _ = try await store.call(
                name: "process_poll",
                arguments: arguments,
                projectRoot: fixture.root,
                ownerRunID: "run-b"
            )
            Issue.record("Another Agent Run accessed a process handle it does not own")
        } catch {
            // Expected: scoped calls reveal neither process state nor output across Runs.
        }
        _ = try await store.call(
            name: "process_poll",
            arguments: arguments,
            projectRoot: fixture.root,
            ownerRunID: "run-a"
        )
        _ = await store.cancel(ownerRunID: "run-a")
    }

    @Test
    func staleProcessHandleAfterTerminalStoreRestartIsRecoverable() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let restartedStore = NativeLocalAgentTerminalStore()

        do {
            _ = try await restartedStore.call(
                name: "process_kill",
                arguments: ["terminal_id": .string("terminal-from-previous-app-process")],
                projectRoot: fixture.root,
                ownerRunID: "run-a"
            )
            Issue.record("A stale process handle unexpectedly reached terminal mutation")
        } catch let error as NativeLocalAgentPlatformToolError {
            #expect(error == .projectToolRejected("当前项目中没有找到该命令进程"))
            #expect(error.isKnownPreEffectFailure)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test
    func terminalWriteFailureStillRequiresSideEffectReview() {
        #expect(!NativeMCPTerminalError.writeFailed("partial write unknown").isKnownPreEffectFailure)
    }

    @Test
    func processListingIsScopedToOwningLocalAgentRunWithoutAProcessHandle() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeLocalAgentTerminalStore()
        let first = try await store.execute(
            command: "sleep 5",
            cwd: fixture.root,
            projectRoot: fixture.root,
            background: true,
            ownerRunID: "run-a"
        )
        _ = try await store.execute(
            command: "sleep 5",
            cwd: fixture.root,
            projectRoot: fixture.root,
            background: true,
            ownerRunID: "run-b"
        )

        let listed = try await store.call(
            name: "process_list",
            arguments: [:],
            projectRoot: fixture.root,
            ownerRunID: "run-a"
        )
        let processes = try listed.array("processes")

        #expect(processes.count == 1)
        #expect(try processes[0].string("terminal_id") == first.string("terminal_id"))
        await store.cancelAll()
    }

    @Test
    func largeOutputIsByteBoundedAndReportsDroppedOffsets() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore()
        let completed = try await store.execute(
            command: "/usr/bin/python3 -c 'import sys; sys.stdout.write(\"x\" * 3000000)'",
            cwd: fixture.root,
            projectRoot: fixture.root,
            background: false
        )
        let id = try completed.string("terminal_id")
        let polled = try await store.call(
            name: "process_poll",
            arguments: [
                "terminal_id": .string(id),
                "offset": .number(0),
                "limit": .number(200),
            ],
            projectRoot: fixture.root
        )

        #expect(try completed.bool("truncated"))
        #expect(try completed.string("output").count <= 512 * 1_024)
        #expect(try polled.bool("truncated"))
    }

    @Test
    func outputArchiveReplaysBeyondThePreviewAndPreservesUTF8() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore()
        let result = try await store.execute(
            command: "printf '一二三'; /usr/bin/head -c 3145728 /dev/zero | tr '\\000' x; printf 'tail'",
            cwd: fixture.root, projectRoot: fixture.root, background: false, ownerRunID: "owner")
        let id = try result.string("terminal_id")
        var arguments: [String: NativeJSONValue] = ["terminal_id": .string(id), "byte_offset": .number(0), "byte_limit": .number(4)]
        await #expect(throws: NativeMCPTerminalError.self) {
            try await store.call(name: "process_log", arguments: arguments, projectRoot: fixture.root, ownerRunID: "other")
        }
        var all = ""
        repeat {
            let page = try await store.call(name: "process_log", arguments: arguments, projectRoot: fixture.root, ownerRunID: "owner")
            if all.isEmpty { #expect(try page.string("output") == "一") }
            all += try page.string("output")
            arguments["byte_offset"] = .number(Double(try page.number("next_byte_offset")))
            arguments["byte_limit"] = .number(128 * 1024)
            if try !page.bool("has_more") { break }
        } while true
        #expect(all.hasPrefix("一二三") && all.hasSuffix("tail"))
        #expect(all.utf8.count == 3145728 + 13)
    }

    @Test
    func killWaitsForTheExitOfATermIgnoringProcess() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore()
        let started = try await store.execute(command: "trap '' TERM; echo ready; sleep 4; echo late > unexpected",
                                              cwd: fixture.root, projectRoot: fixture.root, background: true)
        let args: [String: NativeJSONValue] = ["terminal_id": .string(try started.string("terminal_id"))]
        var ready = false
        for _ in 0..<100 {
            let output = try await store.call(name: "process_log", arguments: args, projectRoot: fixture.root)
            if try output.string("output").contains("\nready\n") { ready = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(ready)
        let reply = try await store.call(name: "process_kill", arguments: args, projectRoot: fixture.root)
        #expect(try reply.bool("killed"))
        #expect(try reply.string("status") == "exited")
        #expect(try !reply.bool("busy"))
        let second = try await store.call(name: "process_kill", arguments: args, projectRoot: fixture.root)
        #expect(try !second.bool("killed"))
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("unexpected").path))
    }

    @Test
    func defaultForegroundReviewKeepsProcessAndExplicitTimeoutIsUncapped() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore(taskReviewInterval: .milliseconds(30))
        let result = try await store.execute(command: "sleep 0.3; echo complete", cwd: fixture.root,
                                             projectRoot: fixture.root, background: false)
        #expect(try result.bool("background"))
        #expect(try !result.bool("timed_out"))
        let wait = try await store.call(name: "process_wait", arguments: ["terminal_id": .string(try result.string("terminal_id"))],
                                        projectRoot: fixture.root)
        #expect(try wait.string("output") == "complete\n")
        let explicit = try await store.execute(command: "true", cwd: fixture.root, projectRoot: fixture.root,
                                               background: false, timeoutMilliseconds: 3_600_000)
        #expect(try explicit.number("timeout_ms") == 3_600_000)
    }

    @Test
    func projectTerminalCanComparePipedOutputAndProcessSubstitutions() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore()
        let result = try await store.execute(command: """
            set -e
            /usr/bin/diff <(echo same) <(echo same)
            echo same | /usr/bin/diff - <(echo same)
            /usr/bin/diff <(echo one) <(echo two) || test $? = 1
            """, cwd: fixture.root, projectRoot: fixture.root, background: false,
            readOnlyProject: true, restrictToWorkspace: true)
        let error = try result.string("stderr")
        #expect(try result.bool("success"), "\(error)")
        #expect(try result.string("stdout").contains("< one"))
    }

    @Test
    func projectTerminalsCanReachTheSystemResolverAndUseTheirOwnJavaCache() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore()
        for readOnly in [true, false] {
            let result = try await store.execute(command: #"""
                set -e
                /usr/bin/perl -MIO::Socket::UNIX -e 'my $s = IO::Socket::UNIX->new(Peer => "/private/var/run/mDNSResponder") or die "$!"'
                test -r /private/etc/hosts
                [[ "$JAVA_TOOL_OPTIONS" == *"-Duser.home=\"$HOME\""* ]]
                [[ "$JAVA_TOOL_OPTIONS" == *"-Djava.io.tmpdir=\"$TMPDIR\""* ]]
                mkdir -p "$HOME/.m2/repository"
                """#, cwd: fixture.root, projectRoot: fixture.root, background: false,
                readOnlyProject: readOnly, restrictToWorkspace: true)
            let error = try result.string("stderr")
            #expect(try result.bool("success"), "\(error)")
        }
    }

    @Test
    func projectHomeIsReusableAndIsolatedAndWritableTerminalsCanBind() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let other = try TerminalFixture()
        defer { other.dispose() }
        let store = NativeMCPTerminalStore()
        func run(_ command: String, root: URL, readOnly: Bool = false) async throws -> String {
            let result = try await store.execute(command: command, cwd: root, projectRoot: root, background: false,
                                                 readOnlyProject: readOnly, restrictToWorkspace: true)
            let stderr = try result.string("stderr")
            #expect(try result.bool("success"), "\(stderr)")
            return try result.string("stdout")
        }
        let home = try await run(#"echo cached > "$HOME/token"; printf %s "$HOME""#, root: fixture.root)
        #expect(home != FileManager.default.homeDirectoryForCurrentUser.path)
        #expect(try await run(#"cat "$HOME/token""#, root: fixture.root) == "cached\n")
        let check = "test ! -e \"$HOME/token\" && ! cat " + shellQuote(home + "/token")
        #expect(try await run(check, root: other.root).isEmpty)
        #expect(try await run(check, root: fixture.root, readOnly: true).isEmpty)
        let bind = #"/usr/bin/perl -MIO::Socket::INET -e 'my $s=IO::Socket::INET->new(LocalAddr=>"0.0.0.0", LocalPort=>0, Listen=>1) or die "$!"; print "bound"'"#
        #expect(try await run(bind, root: fixture.root) == "bound")
    }

    @Test
    func longRunningTaskKeepsItsExitResultAfterNewerCommandsHaveFinished() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore(maximumRetainedExitedProcesses: 2)
        let owner = "build"
        defer { Task { _ = await store.cancel(ownerRunID: owner) } }
        let started = try await store.execute(
            command: "read -r reply; printf build-log; exit 7", cwd: fixture.root,
            projectRoot: fixture.root, background: true, ownerRunID: owner
        )
        let id = try started.string("terminal_id")
        for _ in 0..<3 {
            _ = try await store.execute(command: "echo checking", cwd: fixture.root,
                                        projectRoot: fixture.root, background: false, ownerRunID: owner)
        }
        _ = try await store.call(name: "process_write", arguments: [
            "terminal_id": .string(id), "data": .string("done"), "submit": .bool(true),
        ], projectRoot: fixture.root, ownerRunID: owner)
        _ = try await store.waitForExit(id: id, timeoutMilliseconds: 5_000)
        let result = try await store.call(name: "process_wait", arguments: [
            "terminal_id": .string(id),
        ], projectRoot: fixture.root, ownerRunID: owner)
        #expect(try result.bool("exited"))
        #expect(try result.number("exit_code") == 7)
        #expect(try result.string("output") == "build-log")
    }

    @Test
    func exitedProcessHistoryIsBounded() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore(maximumRetainedExitedProcesses: 2)

        for index in 0..<3 {
            let started = try await store.execute(
                command: "printf '\(index)'",
                cwd: fixture.root,
                projectRoot: fixture.root,
                background: true
            )
            _ = try await store.call(
                name: "process_wait",
                arguments: [
                    "terminal_id": .string(try started.string("terminal_id")),
                    "timeout_ms": .number(5_000),
                ],
                projectRoot: fixture.root
            )
        }

        let listed = try await store.call(
            name: "process_list",
            arguments: [
                "include_exited": .bool(true),
                "limit": .number(100),
            ],
            projectRoot: fixture.root
        )
        #expect(try listed.number("process_count") == 2)
    }

    @Test
    func exitedProcessHistoryIsGloballyByteBounded() async throws {
        let fixture = try TerminalFixture()
        defer { fixture.dispose() }
        let store = NativeMCPTerminalStore(
            maximumRetainedExitedProcesses: 10,
            maximumRetainedExitedLogBytes: 300
        )

        for _ in 0..<2 {
            _ = try await store.execute(
                command: "printf '%0200d' 0",
                cwd: fixture.root,
                projectRoot: fixture.root,
                background: false
            )
        }

        let listed = try await store.call(
            name: "process_list",
            arguments: [
                "include_exited": .bool(true),
                "limit": .number(100),
            ],
            projectRoot: fixture.root
        )
        #expect(try listed.number("process_count") == 1)
    }
}

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
