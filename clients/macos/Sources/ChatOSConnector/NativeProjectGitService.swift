import ChatOSCore
import Foundation

public actor NativeProjectGitService: ProjectGitServicing {
    private let connector: NativeLocalConnectorService

    public init(connector: NativeLocalConnectorService) {
        self.connector = connector
    }

    public func repositories(projectRoot: String) async throws -> [ProjectGitRepository] {
        let resolved = try await connector.resolveProjectPath(projectRoot)
        return try await NativeGitProcess.performBlockingWork { controller in
            try NativeGitDiscovery.scan(resolved, controller: controller)
        }
    }

    public func snapshot(projectRoot: String) async throws -> ProjectGitSnapshot {
        try await snapshot(projectRoot: projectRoot, allowEnclosingRepository: false)
    }

    func snapshot(projectRoot: String, allowEnclosingRepository: Bool) async throws -> ProjectGitSnapshot {
        let context = try await projectContext(projectRoot)
        guard let repository = try await repositoryContext(context),
              allowEnclosingRepository || repository.root.path == context.projectRoot.path else {
            return .unavailable
        }

        let headVerification = try await run(
            ["rev-parse", "--verify", "HEAD"],
            in: repository.root,
            allowedExitCodes: [0, 128]
        )
        let hasHead = headVerification.exitCode == 0
        let branchOutput = try await run(
            ["symbolic-ref", "--quiet", "--short", "HEAD"],
            in: repository.root,
            allowedExitCodes: [0, 1]
        )
        let currentBranch = branchOutput.exitCode == 0
            ? branchOutput.stdoutString.trimmedNonEmpty
            : nil
        let detachedCommit: String?
        if currentBranch == nil, hasHead {
            detachedCommit = try await run(
                ["rev-parse", "--short", "HEAD"],
                in: repository.root
            ).stdoutString.trimmedNonEmpty
        } else {
            detachedCommit = nil
        }

        let changes = try await changes(in: repository.root)
        let branchesOutput = try await run(
            [
                "for-each-ref",
                "--sort=-committerdate",
                "--format=%(refname:short)%00%(HEAD)%00%(upstream:short)",
                "refs/heads",
            ],
            in: repository.root
        )
        let remoteNames = try await run(["remote"], in: repository.root).stdoutString
            .split(whereSeparator: { $0.isNewline })
            .map(String.init)
        var remotes: [ProjectGitRemote] = []
        for name in remoteNames {
            let remoteURL = try await run(
                ["remote", "get-url", name],
                in: repository.root,
                allowedExitCodes: [0, 2, 128]
            ).stdoutString.trimmedNonEmpty ?? ""
            remotes.append(ProjectGitRemote(name: name, url: remoteURL))
        }

        var upstream: String?
        var ahead = 0
        var behind = 0
        if currentBranch != nil {
            let upstreamOutput = try await run(
                ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"],
                in: repository.root,
                allowedExitCodes: [0, 128]
            )
            upstream = upstreamOutput.exitCode == 0
                ? upstreamOutput.stdoutString.trimmedNonEmpty
                : nil
            if upstream != nil {
                let counts = try await run(
                    ["rev-list", "--left-right", "--count", "HEAD...@{upstream}"],
                    in: repository.root
                ).stdoutString
                    .split(whereSeparator: { $0 == "\t" || $0 == " " || $0 == "\n" })
                    .compactMap { Int($0) }
                if counts.count == 2 {
                    ahead = counts[0]
                    behind = counts[1]
                }
            }
        }

        let commits: [ProjectGitCommit]
        if hasHead {
            let logOutput = try await run(
                [
                    "log", "--all", "-n", "80", "--date=iso-strict",
                    "--pretty=format:%H%x00%h%x00%P%x00%an%x00%aI%x00%D%x00%s%x1e",
                ],
                in: repository.root
            )
            commits = NativeProjectGitParser.parseCommits(logOutput.stdout)
        } else {
            commits = []
        }

        return ProjectGitSnapshot(
            isRepository: true,
            repositoryRoot: repository.root.path,
            currentBranch: currentBranch,
            detachedCommit: detachedCommit,
            headCommit: hasHead ? headVerification.stdoutString.trimmedNonEmpty : nil,
            upstream: upstream,
            aheadCount: ahead,
            behindCount: behind,
            hasHead: hasHead,
            changes: changes,
            branches: NativeProjectGitParser.parseBranches(branchesOutput.stdoutString),
            commits: commits,
            remotes: remotes
        )
    }

    private func changes(in root: URL) async throws -> [ProjectGitChange] {
        let status = try await run(
            ["status", "--porcelain=v1", "-z", "--untracked-files=all"],
            in: root
        )
        return NativeProjectGitParser.parseChanges(status.stdout, repositoryRoot: root)
    }

    public func initializeRepository(projectRoot: String) async throws {
        let context = try await projectContext(projectRoot)
        guard !FileManager.default.fileExists(atPath: context.projectRoot.appendingPathComponent(".git").path),
              try await repositories(projectRoot: projectRoot).isEmpty else {
            throw NativeGitError.repositoryAlreadyExists
        }
        _ = try await run(["init", "-b", "main"], in: context.projectRoot)
    }

    public func diff(
        projectRoot: String,
        change: ProjectGitChange,
        staged: Bool
    ) async throws -> ProjectGitDiff {
        let context = try await requiredRepository(projectRoot)
        return try await diff(in: context, change: change, staged: staged)
    }

    func currentDiff(projectRoot: String, path: String, staged: Bool) async throws -> ProjectGitDiff? {
        let project = try await projectContext(projectRoot)
        guard let context = try await repositoryContext(project),
              let change = try await changes(in: context.root).first(where: {
                  $0.path == path && (staged ? $0.hasStagedChanges : $0.hasWorkingTreeChanges)
              }) else {
            return nil
        }
        return try await diff(in: context, change: change, staged: staged)
    }

    private func diff(
        in context: RepositoryContext,
        change: ProjectGitChange,
        staged: Bool
    ) async throws -> ProjectGitDiff {
        try validate(change: change, repositoryRoot: context.root)
        let output: NativeGitProcessOutput
        if change.kind == .untracked, !staged {
            output = try await run(
                ["diff", "--no-index", "--no-color", "--no-ext-diff", "--no-textconv", "--", "/dev/null", change.path],
                in: context.root,
                allowedExitCodes: [0, 1],
                maximumOutputBytes: 4 * 1_024 * 1_024
            )
        } else {
            var arguments = ["--literal-pathspecs", "diff", "--no-ext-diff", "--no-textconv", "--no-color"]
            if staged { arguments.append("--cached") }
            arguments += ["--", change.path]
            if (staged ? change.indexStatus : change.workTreeStatus) == "R",
               let original = change.originalPath {
                try validate(paths: [original])
                arguments.append(original)
            }
            output = try await run(
                arguments,
                in: context.root,
                maximumOutputBytes: 4 * 1_024 * 1_024
            )
        }
        return ProjectGitDiff(path: change.path, isStaged: staged, content: output.stdoutString)
    }

    public func stage(projectRoot: String, paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        let repository = try await requiredRepository(projectRoot)
        try validate(paths: paths)
        try await runWithPaths(["add"], paths: paths, in: repository.root)
    }

    public func unstage(projectRoot: String, paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        let repository = try await requiredRepository(projectRoot)
        try validate(paths: paths)
        let hasHead = try await run(
            ["rev-parse", "--verify", "HEAD"],
            in: repository.root,
            allowedExitCodes: [0, 128]
        ).exitCode == 0
        if hasHead {
            // A staged rename is a deletion and an addition in the index.
            // Restore both sides, leaving the working files untouched.
            let selected = Set(paths)
            let originals = try await changes(in: repository.root).compactMap { change in
                change.indexStatus == "R" && selected.contains(change.path) ? change.originalPath : nil
            }
            try validate(paths: originals)
            try await runWithPaths(["restore", "--staged"], paths: paths + originals, in: repository.root)
        } else {
            try await runWithPaths(["rm", "--cached"], paths: paths, in: repository.root)
        }
    }

    // Keep large selections in one index transaction without exceeding macOS ARG_MAX.
    private func runWithPaths(_ command: [String], paths: [String], in directory: URL) async throws {
        let arguments = ["--literal-pathspecs"] + command
        guard paths.reduce(0, { $0 + $1.utf8.count + 1 }) > 64 * 1_024 else {
            _ = try await run(arguments + ["--"] + paths, in: directory)
            return
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("chatos-paths-\(UUID())")
        let data = Data((paths.joined(separator: "\0") + "\0").utf8)
        try data.write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        _ = try await run(arguments + ["--pathspec-from-file=\(file.path)", "--pathspec-file-nul"], in: directory)
    }

    public func commit(projectRoot: String, message: String) async throws {
        let cleanMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanMessage.isEmpty else { throw NativeGitError.emptyCommitMessage }
        let repository = try await requiredRepository(projectRoot)
        _ = try await run(["commit", "-m", cleanMessage], in: repository.root)
    }

    public func switchBranch(projectRoot: String, branch: String) async throws {
        let repository = try await requiredRepository(projectRoot)
        try await validate(branch: branch, in: repository.root)
        _ = try await run(["switch", branch], in: repository.root)
    }

    public func createBranch(
        projectRoot: String,
        name: String,
        switchToBranch: Bool
    ) async throws {
        let repository = try await requiredRepository(projectRoot)
        try await validate(branch: name, in: repository.root)
        let arguments = switchToBranch ? ["switch", "-c", name] : ["branch", name]
        _ = try await run(arguments, in: repository.root)
    }

    public func mergeBranch(projectRoot: String, branch: String) async throws {
        let repository = try await requiredRepository(projectRoot)
        try await validate(branch: branch, in: repository.root)
        _ = try await run(["merge", "--no-edit", branch], in: repository.root)
    }

    public func saveRemote(
        projectRoot: String,
        originalName: String?,
        name: String,
        url: String
    ) async throws {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !cleanURL.isEmpty else { throw NativeGitError.invalidRemote }
        let repository = try await requiredRepository(projectRoot)
        if let originalName {
            if originalName != cleanName {
                _ = try await run(
                    ["remote", "rename", originalName, cleanName],
                    in: repository.root
                )
            }
            _ = try await run(
                ["remote", "set-url", cleanName, cleanURL],
                in: repository.root
            )
        } else {
            _ = try await run(
                ["remote", "add", cleanName, cleanURL],
                in: repository.root
            )
        }
    }

    public func removeRemote(projectRoot: String, name: String) async throws {
        let repository = try await requiredRepository(projectRoot)
        _ = try await run(["remote", "remove", name], in: repository.root)
    }

    public func pull(projectRoot: String) async throws {
        let repository = try await requiredRepository(projectRoot)
        _ = try await run(
            ["pull", "--ff-only"],
            in: repository.root,
            timeout: 15 * 60
        )
    }

    public func push(projectRoot: String) async throws {
        let expected = try await requiredRepository(projectRoot)
        let snapshot = try await snapshot(projectRoot: projectRoot)
        guard let repositoryPath = snapshot.repositoryRoot, repositoryPath == expected.root.path else { throw NativeGitError.notRepository }
        let repository = URL(fileURLWithPath: repositoryPath)
        if snapshot.upstream != nil {
            _ = try await run(["push"], in: repository, timeout: 15 * 60)
            return
        }
        guard let branch = snapshot.currentBranch else { throw NativeGitError.noCurrentBranch }
        guard let remote = snapshot.remotes.first else { throw NativeGitError.noRemote }
        _ = try await run(
            ["push", "--set-upstream", remote.name, branch],
            in: repository,
            timeout: 15 * 60
        )
    }

    private func projectContext(_ projectRoot: String) async throws -> ProjectContext {
        let resolved = try await connector.resolveProjectPath(projectRoot)
        return ProjectContext(
            projectRoot: resolved.absoluteURL.standardizedFileURL.resolvingSymlinksInPath(),
            workspaceRoot: URL(fileURLWithPath: resolved.workspace.absoluteRoot)
                .standardizedFileURL
                .resolvingSymlinksInPath()
        )
    }

    private func requiredRepository(_ projectRoot: String) async throws -> RepositoryContext {
        let project = try await projectContext(projectRoot)
        guard let repository = try await repositoryContext(project),
              repository.root.path == project.projectRoot.path else {
            throw NativeGitError.notRepository
        }
        return repository
    }

    private func repositoryContext(_ context: ProjectContext) async throws -> RepositoryContext? {
        let output = try await run(
            ["rev-parse", "--show-toplevel"],
            in: context.projectRoot,
            allowedExitCodes: [0, 128]
        )
        guard output.exitCode == 0,
              let path = output.stdoutString.trimmedNonEmpty else { return nil }
        let root = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        guard Self.isInside(root, parent: context.workspaceRoot) else {
            throw NativeGitError.repositoryOutsideWorkspace
        }
        return RepositoryContext(root: root)
    }

    private func run(
        _ arguments: [String],
        in directory: URL,
        allowedExitCodes: Set<Int32> = [0],
        timeout: TimeInterval = 120,
        maximumOutputBytes: Int = 16 * 1_024 * 1_024
    ) async throws -> NativeGitProcessOutput {
        try await NativeGitProcess.performBlockingWork { controller in
            try NativeGitProcess.run(
                arguments: arguments,
                directory: directory,
                allowedExitCodes: allowedExitCodes,
                timeout: timeout,
                maximumOutputBytes: maximumOutputBytes,
                controller: controller
            )
        }
    }

    private func validate(branch: String, in repository: URL) async throws {
        let value = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value == branch, !value.isEmpty else { throw NativeGitError.invalidBranchName }
        let output = try await run(
            ["check-ref-format", "--branch", branch],
            in: repository,
            allowedExitCodes: [0, 1, 128]
        )
        guard output.exitCode == 0 else { throw NativeGitError.invalidBranchName }
    }

    private func validate(paths: [String]) throws {
        for path in paths {
            guard !path.isEmpty, !path.contains("\0"), !path.hasPrefix("/"),
                  !path.split(separator: "/").contains("..") else {
                throw NativeGitError.repositoryOutsideWorkspace
            }
        }
    }

    private func validate(change: ProjectGitChange, repositoryRoot: URL) throws {
        try validate(paths: [change.path])
        let expected = repositoryRoot.appendingPathComponent(change.path).standardizedFileURL.path
        guard expected == URL(fileURLWithPath: change.absolutePath).standardizedFileURL.path else {
            throw NativeGitError.repositoryOutsideWorkspace
        }
    }

    private static func isInside(_ child: URL, parent: URL) -> Bool {
        let childPath = child.standardizedFileURL.path
        let parentPath = parent.standardizedFileURL.path
        let prefix = parentPath.hasSuffix("/") ? parentPath : parentPath + "/"
        return childPath == parentPath || childPath.hasPrefix(prefix)
    }

}

private struct ProjectContext: Sendable {
    var projectRoot: URL
    var workspaceRoot: URL
}

private struct RepositoryContext: Sendable {
    var root: URL
}

private extension String {
    var trimmedNonEmpty: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
