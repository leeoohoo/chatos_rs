@testable import ChatOSConnector
import ChatOSCore
import Darwin
import Foundation
import XCTest

final class NativeProjectGitServiceTests: XCTestCase {
    func testReadOnlyGitToolsExposeStagedUnstagedAndUntrackedEvidenceWithoutSecrets() async throws {
        let context = try makeContext()
        defer { try? FileManager.default.removeItem(at: context.root) }
        try await context.service.initializeRepository(projectRoot: context.logicalRoot)
        try configureIdentity(in: context.root)
        try Data("baseline\n".utf8).write(to: context.root.appendingPathComponent("baseline.txt"))
        try await context.service.stage(projectRoot: context.logicalRoot, paths: ["baseline.txt"])
        try await context.service.commit(projectRoot: context.logicalRoot, message: "Record baseline revision")

        let tracked = context.root.appendingPathComponent("tracked.txt")
        try Data("staged\n".utf8).write(to: tracked)
        try await context.service.stage(projectRoot: context.logicalRoot, paths: ["tracked.txt"])
        let trackedHandle = try FileHandle(forWritingTo: tracked)
        try trackedHandle.seekToEnd()
        try trackedHandle.write(contentsOf: Data("working\n".utf8))
        try trackedHandle.close()
        try Data("untracked\n".utf8).write(
            to: context.root.appendingPathComponent("untracked.txt")
        )
        try await context.service.saveRemote(
            projectRoot: context.logicalRoot,
            originalName: nil,
            name: "origin",
            url: "https://user:password@example.com/team/repo.git?token=secret#fragment"
        )

        let snapshot = try await NativeMCPProjectGitReadTools.call(
            service: context.service,
            name: "project_git_snapshot",
            arguments: [:],
            projectRoot: context.root
        )
        let serialized = snapshot.canonicalJSONString
        let git = try XCTUnwrap(snapshot.jsonObject)
        let head = try XCTUnwrap(git["head_commit"]?.jsonString)
        let recent = try XCTUnwrap(git["recent_commits"]?.jsonArray)
        XCTAssertEqual(recent.first?.jsonObject?["id"]?.jsonString, head)
        XCTAssertEqual(recent.first?.jsonObject?["subject"]?.jsonString, "Record baseline revision")
        XCTAssertTrue(serialized.contains("tracked.txt"))
        XCTAssertTrue(serialized.contains("untracked.txt"))
        XCTAssertTrue(serialized.contains("has_staged_changes"))
        XCTAssertTrue(serialized.contains("has_working_tree_changes"))
        XCTAssertTrue(serialized.contains("https://example.com/team/repo.git"))
        XCTAssertFalse(serialized.contains("password"))
        XCTAssertFalse(serialized.contains("token=secret"))
        XCTAssertFalse(serialized.contains(context.root.path))

        for (path, staged, expected) in [
            ("tracked.txt", true, "+staged"),
            ("tracked.txt", false, "+working"),
            ("untracked.txt", false, "+untracked"),
        ] {
            let diff = try await NativeMCPProjectGitReadTools.call(
                service: context.service,
                name: "project_git_diff",
                arguments: ["path": .string(path), "staged": .bool(staged)],
                projectRoot: context.root
            ).canonicalJSONString
            XCTAssertTrue(diff.contains(expected), "missing \(expected) in \(diff)")
            XCTAssertFalse(diff.contains(context.root.path))
        }
    }

    func testReadOnlyGitToolRejectsPathsOutsideCurrentSnapshot() async throws {
        let context = try makeContext()
        defer { try? FileManager.default.removeItem(at: context.root) }
        try await context.service.initializeRepository(projectRoot: context.logicalRoot)
        do {
            _ = try await NativeMCPProjectGitReadTools.call(
                service: context.service,
                name: "project_git_diff",
                arguments: ["path": .string("../secret"), "staged": .bool(false)],
                projectRoot: context.root
            )
            XCTFail("expected a path outside the current snapshot to be rejected")
        } catch let error as NativeMCPProjectGitReadError {
            guard case .changeNotInSnapshot = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testGitProcessRejectsOversizedOutputWithoutUnboundedAccumulation() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-git-output-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("large.txt")
        try Data(repeating: 0x78, count: 512 * 1_024).write(to: file)

        XCTAssertThrowsError(try NativeGitProcess.run(
            arguments: ["diff", "--no-index", "--no-color", "--", "/dev/null", file.path],
            directory: root,
            allowedExitCodes: [0, 1],
            maximumOutputBytes: 64 * 1_024
        )) { error in
            XCTAssertEqual(error as? NativeGitError, .outputTooLarge)
        }
    }

    func testGitProcessTimeoutTerminatesItsProcessGroup() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-git-timeout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let startedAt = ContinuousClock.now

        XCTAssertThrowsError(try NativeGitProcess.run(
            arguments: ["-c", "alias.chatos-wait=!sleep 60", "chatos-wait"],
            directory: root,
            timeout: 0.05
        )) { error in
            XCTAssertEqual(error as? NativeGitError, .commandTimedOut)
        }
        XCTAssertLessThan(ContinuousClock.now - startedAt, .seconds(3))
    }

    func testGitBlockingWorkIsConcurrentAndCancellationStaysOperationScoped() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-git-isolation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let parentPIDURL = root.appendingPathComponent("parent.pid")
        let childPIDURL = root.appendingPathComponent("child.pid")
        let longScript = root.appendingPathComponent("long.sh")
        let survivorScript = root.appendingPathComponent("survivor.sh")
        try """
        #!/bin/sh
        trap '' TERM
        printf '%s' "$$" > '\(parentPIDURL.path)'
        sleep 30 &
        printf '%s' "$!" > '\(childPIDURL.path)'
        wait
        """.write(to: longScript, atomically: true, encoding: .utf8)
        try """
        #!/bin/sh
        sleep 1
        printf isolated
        """.write(to: survivorScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: longScript.path
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: survivorScript.path
        )

        let longRunning = Task {
            try await NativeGitProcess.performBlockingWork { controller in
                try NativeGitProcess.run(
                    arguments: [
                        "-c", "alias.chatos-long=!\(longScript.path)", "chatos-long",
                    ],
                    directory: root,
                    timeout: 30,
                    controller: controller
                )
            }
        }
        for _ in 0..<200
            where !FileManager.default.fileExists(atPath: parentPIDURL.path)
                || !FileManager.default.fileExists(atPath: childPIDURL.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let parentPIDText = try String(contentsOf: parentPIDURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let childPIDText = try String(contentsOf: childPIDURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parentPID = try XCTUnwrap(pid_t(parentPIDText))
        let childPID = try XCTUnwrap(pid_t(childPIDText))

        let startedAt = ContinuousClock.now
        let survivor = Task {
            try await NativeGitProcess.performBlockingWork { controller in
                try NativeGitProcess.run(
                    arguments: [
                        "-c", "alias.chatos-survivor=!\(survivorScript.path)", "chatos-survivor",
                    ],
                    directory: root,
                    timeout: 5,
                    controller: controller
                )
            }
        }
        let canceller = Task {
            try await Task.sleep(for: .milliseconds(200))
            longRunning.cancel()
        }
        let survivorOutput = try await survivor.value
        XCTAssertEqual(survivorOutput.stdoutString, "isolated")
        XCTAssertLessThan(ContinuousClock.now - startedAt, .seconds(2))
        _ = try await canceller.value
        do {
            _ = try await longRunning.value
            XCTFail("expected the owned Git process group to be cancelled")
        } catch is CancellationError {
            // Expected: cancellation is scoped to this operation's process group.
        }
        for _ in 0..<100 where gitFixtureProcessExists(parentPID) || gitFixtureProcessExists(childPID) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(gitFixtureProcessExists(parentPID))
        XCTAssertFalse(gitFixtureProcessExists(childPID))
    }

    func testUntrackedReplacementAndStagedDeletionHaveSeparateDiffs() async throws {
        let context = try makeContext()
        defer { try? FileManager.default.removeItem(at: context.root) }
        try await context.service.initializeRepository(projectRoot: context.logicalRoot)
        try configureIdentity(in: context.root)
        let file = context.root.appendingPathComponent("same.txt")
        try Data("before\n".utf8).write(to: file)
        try runGit(["add", "same.txt"], in: context.root)
        try runGit(["commit", "-m", "initial"], in: context.root)
        try runGit(["rm", "--cached", "same.txt"], in: context.root)
        try Data("after\n".utf8).write(to: file)
        for (staged, expected) in [(true, "-before"), (false, "+after")] {
            let diff = try await NativeMCPProjectGitReadTools.call(
                service: context.service, name: "project_git_diff",
                arguments: ["path": .string("same.txt"), "staged": .bool(staged)], projectRoot: context.root
            )
            XCTAssertTrue(diff.jsonObject?["content"]?.jsonString?.contains(expected) == true)
        }
    }

    func testLiteralPathsKeepStageDiffAndUnstageScopedToSelection() async throws {
        let context = try makeContext()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let root = context.logicalRoot
        try await context.service.initializeRepository(projectRoot: root)
        let selected = "test[12].txt"
        let other = "test1.txt"
        try Data("selected\n".utf8).write(to: context.root.appendingPathComponent(selected))
        try Data("unrelated\n".utf8).write(to: context.root.appendingPathComponent(other))
        try await context.service.stage(projectRoot: root, paths: [selected])
        var snapshot = try await context.service.snapshot(projectRoot: root)
        XCTAssertEqual(snapshot.changes.filter(\.hasStagedChanges).map(\.path), [selected])

        try await context.service.stage(projectRoot: root, paths: [other])
        let change = try XCTUnwrap(snapshot.changes.first { $0.path == selected })
        let diff = try await context.service.diff(projectRoot: root, change: change, staged: true)
        XCTAssertTrue(diff.content.contains("+selected"))
        XCTAssertFalse(diff.content.contains("+unrelated"))
        try await context.service.unstage(projectRoot: root, paths: [selected])
        snapshot = try await context.service.snapshot(projectRoot: root)
        XCTAssertEqual(snapshot.changes.filter(\.hasStagedChanges).map(\.path), [other])
    }

    func testUnstageRenameRestoresBothIndexEntriesAndKeepsWorkingFile() async throws {
        let context = try makeContext()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let root = context.logicalRoot
        try await context.service.initializeRepository(projectRoot: root)
        try configureIdentity(in: context.root)
        try runGit(["config", "status.renames", "true"], in: context.root)
        try runGit(["config", "diff.renames", "true"], in: context.root)
        try Data("content\n".utf8).write(to: context.root.appendingPathComponent("old.txt"))
        try await context.service.stage(projectRoot: root, paths: ["old.txt"])
        let subject = String(repeating: "a", count: 511) + "中"
        try await context.service.commit(projectRoot: root, message: subject)
        try runGit(["mv", "old.txt", "new.txt"], in: context.root)
        let snapshot = try await context.service.snapshot(projectRoot: root)
        let change = try XCTUnwrap(snapshot.changes.first { $0.path == "new.txt" })
        let diff = try await context.service.diff(projectRoot: root, change: change, staged: true)
        XCTAssertTrue(diff.content.contains("rename from old.txt"))
        let payload = try await NativeMCPProjectGitReadTools.call(
            service: context.service, name: "project_git_snapshot", arguments: [:], projectRoot: context.root
        )
        let recent = try XCTUnwrap(payload.jsonObject?["recent_commits"]?.jsonArray?.first?.jsonObject)
        XCTAssertEqual(recent["subject"]?.jsonString, String(repeating: "a", count: 511))
        XCTAssertEqual(recent["subject_truncated"]?.jsonBool, true)

        try await context.service.unstage(projectRoot: root, paths: ["new.txt"])
        let after = try await context.service.snapshot(projectRoot: root)
        XCTAssertFalse(after.changes.contains(where: \.hasStagedChanges))
        XCTAssertEqual(after.changes.first { $0.path == "old.txt" }?.kind, .deleted)
        XCTAssertEqual(after.changes.first { $0.path == "new.txt" }?.kind, .untracked)
    }

    func testLoadsChangesStagesCommitsAndBuildsDiff() async throws {
        let context = try makeContext()
        defer { try? FileManager.default.removeItem(at: context.root) }
        try await context.service.initializeRepository(projectRoot: context.logicalRoot)
        try configureIdentity(in: context.root)

        let file = context.root.appendingPathComponent("README.md")
        try Data("# First\n".utf8).write(to: file)

        var snapshot = try await context.service.snapshot(projectRoot: context.logicalRoot)
        XCTAssertTrue(snapshot.isRepository)
        XCTAssertEqual(snapshot.currentBranch, "main")
        let initialChange = try XCTUnwrap(snapshot.changes.first(where: { $0.path == "README.md" }))
        XCTAssertEqual(initialChange.kind, .untracked)
        XCTAssertEqual(initialChange.hasWorkingTreeChanges, true)

        try await context.service.stage(projectRoot: context.logicalRoot, paths: ["README.md"])
        snapshot = try await context.service.snapshot(projectRoot: context.logicalRoot)
        XCTAssertEqual(
            snapshot.changes.first(where: { $0.path == "README.md" })?.hasStagedChanges,
            true
        )

        try await context.service.commit(projectRoot: context.logicalRoot, message: "docs: add readme")
        snapshot = try await context.service.snapshot(projectRoot: context.logicalRoot)
        XCTAssertNil(snapshot.changes.first(where: { $0.path == "README.md" }))
        XCTAssertEqual(snapshot.commits.first?.subject, "docs: add readme")

        try Data("# First\n\nSecond line\n".utf8).write(to: file)
        snapshot = try await context.service.snapshot(projectRoot: context.logicalRoot)
        let change = try XCTUnwrap(snapshot.changes.first(where: { $0.path == "README.md" }))
        let diff = try await context.service.diff(
            projectRoot: context.logicalRoot,
            change: change,
            staged: false
        )
        XCTAssertTrue(diff.content.contains("+Second line"))

        try await context.service.saveRemote(
            projectRoot: context.logicalRoot,
            originalName: nil,
            name: "origin",
            url: "https://example.com/team/project.git"
        )
        snapshot = try await context.service.snapshot(projectRoot: context.logicalRoot)
        XCTAssertEqual(
            snapshot.remotes,
            [.init(name: "origin", url: "https://example.com/team/project.git")]
        )
        try await context.service.saveRemote(
            projectRoot: context.logicalRoot,
            originalName: "origin",
            name: "upstream",
            url: "git@example.com:team/project.git"
        )
        snapshot = try await context.service.snapshot(projectRoot: context.logicalRoot)
        XCTAssertEqual(snapshot.remotes.first?.name, "upstream")
        try await context.service.removeRemote(
            projectRoot: context.logicalRoot,
            name: "upstream"
        )
        snapshot = try await context.service.snapshot(projectRoot: context.logicalRoot)
        XCTAssertTrue(snapshot.remotes.isEmpty)
    }

    func testCreatesSwitchesAndMergesBranches() async throws {
        let context = try makeContext()
        defer { try? FileManager.default.removeItem(at: context.root) }
        try await context.service.initializeRepository(projectRoot: context.logicalRoot)
        try configureIdentity(in: context.root)

        let file = context.root.appendingPathComponent("value.txt")
        try Data("main\n".utf8).write(to: file)
        try await context.service.stage(projectRoot: context.logicalRoot, paths: ["value.txt"])
        try await context.service.commit(projectRoot: context.logicalRoot, message: "initial")

        try await context.service.createBranch(
            projectRoot: context.logicalRoot,
            name: "feature/git-workbench",
            switchToBranch: true
        )
        var snapshot = try await context.service.snapshot(projectRoot: context.logicalRoot)
        XCTAssertEqual(snapshot.currentBranch, "feature/git-workbench")

        try Data("feature\n".utf8).write(to: file)
        try await context.service.stage(projectRoot: context.logicalRoot, paths: ["value.txt"])
        try await context.service.commit(projectRoot: context.logicalRoot, message: "feature change")
        try await context.service.switchBranch(projectRoot: context.logicalRoot, branch: "main")
        try await context.service.mergeBranch(
            projectRoot: context.logicalRoot,
            branch: "feature/git-workbench"
        )

        snapshot = try await context.service.snapshot(projectRoot: context.logicalRoot)
        XCTAssertEqual(snapshot.currentBranch, "main")
        XCTAssertEqual(snapshot.commits.first?.subject, "feature change")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "feature\n")
    }

    func testDiscoversNestedRepositoriesAndNeverStagesInParentAfterChildRemoval() async throws {
        let context = try makeContext()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let project = context.root.appendingPathComponent("group")
        let logical = context.logicalRoot + "/group"
        let paths = ["a/client", "b/client", "服务 #1%", "node_modules/skip"]
        for path in paths {
            let child = project.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            try runGit(["init", "-b", "main"], in: child)
            try Data("child".utf8).write(to: child.appendingPathComponent("file"))
        }
        try FileManager.default.createSymbolicLink(
            at: project.appendingPathComponent("alias"), withDestinationURL: project.appendingPathComponent("a")
        )
        try FileManager.default.createDirectory(at: project.appendingPathComponent("fake/.git"), withIntermediateDirectories: true)
        let repos = try await context.service.repositories(projectRoot: logical)
        XCTAssertEqual(Set(repos.map(\.relativePath)), Set(paths.prefix(3)))
        XCTAssertEqual(Set(repos.map(\.id)).count, 3)
        do {
            try await context.service.initializeRepository(projectRoot: logical)
            XCTFail("Parent must not be initialized")
        } catch let error as NativeGitError { XCTAssertEqual(error, .repositoryAlreadyExists) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent(".git").path))
        try runGit(["init", "-b", "main"], in: project)
        let nested = try await context.service.repositories(projectRoot: project.path)
        XCTAssertEqual(nested.first?.relativePath, ".")
        XCTAssertEqual(nested.count, 4)
        let target = try XCTUnwrap(repos.first { $0.relativePath == "服务 #1%" })
        try await context.service.stage(projectRoot: target.id, paths: ["file"])
        let child = try await context.service.snapshot(projectRoot: target.id)
        XCTAssertEqual(child.changes.filter(\.hasStagedChanges).map(\.path), ["file"])
        try FileManager.default.removeItem(at: project.appendingPathComponent("服务 #1%/.git"))
        let lost = try await context.service.snapshot(projectRoot: target.id)
        XCTAssertFalse(lost.isRepository)
        do {
            try await context.service.stage(projectRoot: target.id, paths: ["file"])
            XCTFail("Must not fall back to the parent")
        } catch let error as NativeGitError { XCTAssertEqual(error, .notRepository) }
    }

    func testDiscoversLinkedWorktreeWithoutFollowingAliases() async throws {
        let context = try makeContext()
        defer { try? FileManager.default.removeItem(at: context.root) }
        try await context.service.initializeRepository(projectRoot: context.logicalRoot)
        try configureIdentity(in: context.root)
        try runGit(["commit", "--allow-empty", "-m", "init"], in: context.root)
        try runGit(["worktree", "add", "-b", "other", "nested tree"], in: context.root)
        let repos = try await context.service.repositories(projectRoot: context.logicalRoot)
        XCTAssertEqual(repos.map(\.relativePath), [".", "nested tree"])
        let tree = try await context.service.snapshot(projectRoot: try XCTUnwrap(repos.last?.id))
        XCTAssertEqual(tree.currentBranch, "other")
    }

    func testLargeInitialIndexSupportsLiteralStageAndUnstageAcrossPages() async throws {
        let context = try makeContext()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let paths = (0..<650).map { "file [\($0)]\n" + String(repeating: "x", count: 106) }
        for path in paths { try Data().write(to: context.root.appendingPathComponent(path)) }
        try await context.service.initializeRepository(projectRoot: context.logicalRoot)
        try await context.service.stage(projectRoot: context.logicalRoot, paths: paths)
        let staged = try await context.service.snapshot(projectRoot: context.logicalRoot)
        XCTAssertEqual(Set(staged.changes.filter(\.hasStagedChanges).map(\.path)), Set(paths))
        try await context.service.unstage(projectRoot: context.logicalRoot, paths: paths)
        let unstaged = try await context.service.snapshot(projectRoot: context.logicalRoot)
        XCTAssertTrue(unstaged.changes.filter(\.hasStagedChanges).isEmpty)
    }

    private func makeContext() throws -> GitTestContext {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-git-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let stateURL = root.appendingPathComponent("connector-state.json")
        var state = NativeConnectorPersistentState.empty
        state.deviceID = "device"
        state.workspaces = [
            .init(id: "workspace", alias: "test", absoluteRoot: root.path, fingerprint: "test"),
        ]
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let connector = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "http://127.0.0.1:1")!,
                stateURL: stateURL
            ),
            ticketProvider: GitTicketProvider()
        )
        return GitTestContext(
            root: root,
            logicalRoot: "local://connector/device/workspace",
            service: NativeProjectGitService(connector: connector)
        )
    }

    private func configureIdentity(in root: URL) throws {
        try runGit(["config", "user.name", "ChatOS Tests"], in: root)
        try runGit(["config", "user.email", "tests@chatos.local"], in: root)
    }

    private func runGit(_ arguments: [String], in root: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = root
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func gitFixtureProcessExists(_ processID: pid_t) -> Bool {
        Darwin.kill(processID, 0) == 0 || errno == EPERM
    }
}

private struct GitTestContext {
    var root: URL
    var logicalRoot: String
    var service: NativeProjectGitService
}

private struct GitTicketProvider: LocalConnectorPairingTicketProviding {
    func issueLocalConnectorPairingTicket() async throws -> String { "unused" }
}
