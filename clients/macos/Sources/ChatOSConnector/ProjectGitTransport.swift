import Darwin
import Foundation

/// Run only the network half of Git outside the project shell. Never run a
/// desktop credential helper in a repository writable by that shell.
struct ProjectGitTransport: Sendable {
    let origin: String
    let pushBranch: String?
    let environment: [String: String]

    static func captureOrigin(root: URL) async throws -> String {
        let original = try await load(root: root, pin: nil, branch: nil)
        return NativePluginManifestLoader.sha256(original.origin)
    }

    static func resolve(root: URL, pin: String, branch: String?) async throws -> Self {
        try await load(root: root, pin: pin, branch: branch)
    }

    private static func load(root: URL, pin: String?, branch: String?) async throws -> Self {
        try await NativeGitProcess.performBlockingWork { controller in
            let denied = NativeLocalAgentPlatformToolError.projectToolRejected(
                "项目 origin 与快照不一致或未配置单一、无凭据的网络地址。未访问远端。")
            // Foundation may render /private/var as /var. Canonicalize the
            // authorized root only, then reject links in .git and config.
            let file = NativePluginSandboxProfile.canonicalPath(root.path) + "/.git/config"
            let fd = open(file, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { throw denied }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  let data = try handle.read(upToCount: 1_048_577), data.count <= 1_048_576 else { throw denied }
            let env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
            return try inPrivateDirectory { dir in
                try data.write(to: dir.appendingPathComponent("config"))
                func values(_ key: String) throws -> [String] {
                    let output = try NativeGitProcess.run(
                        arguments: ["config", "--no-includes", "--file", "config", "-z", "--get-all", key],
                        directory: dir, allowedExitCodes: [0, 1], environmentOverride: env, controller: controller)
                    return output.stdoutString.split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
                }
                let urls = try values("remote.origin.url")
                guard urls.count == 1, let url = urls.first, validOrigin(url),
                      pin == nil || NativePluginManifestLoader.sha256(url) == pin else { throw denied }
                if let branch {
                    let pushes = try values("remote.origin.pushurl")
                    guard pushes.isEmpty || pushes == urls,
                          !branch.hasPrefix("-"), !branch.contains("\0"), !branch.hasPrefix("refs/"),
                          try NativeGitProcess.run(arguments: ["check-ref-format", "refs/heads/" + branch],
                            directory: dir, allowedExitCodes: [0, 1], environmentOverride: env, controller: controller).exitCode == 0
                    else { throw denied }
                }
                return Self(origin: url, pushBranch: branch, environment: env)
            }
        }
    }

    static func validOrigin(_ url: String) -> Bool {
        // No helper syntax, local paths, userinfo with credentials, query or
        // fragment. Do not infer or substitute a different host or scheme.
        url.wholeMatch(of: #/((https?://|ssh://([A-Za-z0-9._-]+@)?)[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]+)?/|[A-Za-z0-9._-]+@[A-Za-z0-9][A-Za-z0-9.-]*:)[A-Za-z0-9._~+/-]+/#) != nil
            && !url.split(separator: "/").contains("..")
    }

    private static func inPrivateDirectory<T>(_ action: (URL) throws -> T) throws -> T {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chatos-git-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        return try action(dir)
    }

    func run(_ args: [String], input: FileHandle, controller: NativeProcessController) throws -> ProjectTransportReply {
        try Self.inPrivateDirectory { dir in
            var env = environment
            env["GIT_CEILING_DIRECTORIES"] = dir.deletingLastPathComponent().path
            env["GIT_ALLOW_PROTOCOL"] = "https:http:ssh"
            env["GIT_SSH_COMMAND"] = "/usr/bin/ssh -oBatchMode=yes -oStrictHostKeyChecking=yes"
            func git(_ command: [String], stdin: FileHandle? = nil) throws -> NativeGitProcessOutput {
                try NativeGitProcess.run(
                    arguments: ["-c", "core.hooksPath=/dev/null", "-c", "http.followRedirects=false"] + command,
                    directory: dir, allowedExitCodes: [0, 1, 2, 128], input: stdin,
                    environmentOverride: env, controller: controller)
            }
            if args.first == "ls-remote" {
                let options = args.dropFirst().prefix { $0.hasPrefix("-") }
                let patterns = args.dropFirst(1 + options.count)
                guard options.allSatisfy({ ["--exit-code", "--refs", "--heads", "--branches", "--tags", "--symref", "-h", "-t", "-q"].contains($0) }),
                      patterns.allSatisfy({ !$0.hasPrefix("-") }) else { return .rejected }
                let result = try git(["ls-remote"] + options + ["--", origin] + patterns)
                // Remote/helper diagnostics can contain credential-bearing URLs.
                guard result.exitCode == 0 || result.exitCode == 2 else { return .gitFailed }
                return .init(code: Int(result.exitCode), stdout: result.stdout, stderr: Data())
            }
            guard args.count == 3, args[0] == "push", let branch = pushBranch,
                  args[2] == "refs/heads/" + branch, args[1].wholeMatch(of: /^[a-f0-9]{40}$/) != nil
            else { return .rejected }
            // The sandbox supplies packed objects, never a host filesystem path,
            // git config, hook, refspec option, or credential. No force or deletes.
            guard try git(["init", "--bare", "--template=", "."]).exitCode == 0,
                  try git(["index-pack", "--stdin", "--strict"], stdin: input).exitCode == 0,
                  try git(["cat-file", "-t", args[1]]).stdoutString == "commit\n" else {
                return .failure("Git pack verification failed. Push not started.")
            }
            let result = try git(["push", "--porcelain", "--", origin, args[1] + ":" + args[2]])
            guard result.exitCode == 0 else { return .failure("Git push not confirmed. Check ls-remote before retrying.") }
            return .init(code: 0, stdout: Data(), stderr: Data())
        }
    }
}
