import Foundation

/// Limit the shell and its children at filesystem access time, including absolute
/// paths and symlinks. A working directory alone cannot constrain a shell.
enum NativeTerminalSandbox {
    static func launch(
        command: String, root: URL, readOnly: Bool, restrictToWorkspace: Bool,
        docker: ProjectDockerSession? = nil
    ) throws -> (executableURL: URL, arguments: [String], scratchDirectory: URL) {
        let executable = NativePluginSandboxProfile.executableURL
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw NativeMCPTerminalError.invalidArguments("当前 macOS 无法提供终端文件隔离")
        }
        let workspace = NativePluginSandboxProfile.canonicalPath(root.path)
        let temp = NativePluginSandboxProfile.canonicalPath(FileManager.default.temporaryDirectory.path)
        guard workspace != "/", temp != workspace, !temp.hasPrefix(workspace + "/") else {
            throw NativeMCPTerminalError.invalidArguments("终端隔离目录无效")
        }
        let scratch = URL(fileURLWithPath: temp, isDirectory: true)
            .appendingPathComponent("chatos-terminal-\(UUID().uuidString.lowercased())", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw NativeMCPTerminalError.invalidArguments("无法创建终端临时目录")
        }
        // Pass filesystem paths as data, never as sandbox expressions.
        var profile = restrictToWorkspace ? workspaceProfile : readOnlyProfile
        if readOnly {
            profile += "\n(deny file-write* (subpath (param \"WORKSPACE\")))"
        } else {
            profile += "\n(allow file-write* (subpath (param \"WORKSPACE\")))"
        }
        var args = [
            "-D", "WORKSPACE=" + workspace, "-D", "SCRATCH=" + scratch.path,
            "-D", "PARENT=" + (workspace as NSString).deletingLastPathComponent
        ]
        if restrictToWorkspace, let docker {
            args += ["-D", "DOCKER_CLI=" + docker.cli, "-D", "PROJECT_SOCKET=" + docker.socketPath]
            profile += "\n(allow file-read* process-exec (literal (param \"DOCKER_CLI\")))"
            profile += "\n(allow network-outbound (remote unix-socket (literal (param \"PROJECT_SOCKET\"))))"
        }
        args += ["-p", profile, "/bin/zsh"]
        if restrictToWorkspace { args += ["-o", "PIPE_FAIL"] }
        args += [restrictToWorkspace ? "-fc" : "-lc", command]
        return (executable, args, scratch)
    }

    private static let readOnlyProfile = """
    (version 1)
    (allow default)
    (deny file-write*)
    (allow file-write* (subpath (param "SCRATCH")) (literal "/dev/null"))
    """

    private static let workspaceProfile = """
    (version 1)
    (deny default)
    (import "system.sb")
    (allow process-fork sysctl-read)
    (allow file-read-metadata (literal (param "PARENT")))
    (allow signal (target same-sandbox))
    (allow network-outbound (remote ip "*:*"))
    (allow mach-lookup (global-name "com.apple.system.logger")
                       (global-name "com.apple.system.opendirectoryd.libinfo"))
    (allow file-read* process-exec
        (subpath "/System/Library") (subpath "/Library/Apple")
        (subpath "/Library/Developer/CommandLineTools") (subpath "/Applications/Xcode.app")
        (subpath "/usr/bin") (subpath "/usr/sbin") (subpath "/usr/lib") (subpath "/usr/libexec")
        (subpath "/usr/share") (subpath "/bin") (subpath "/sbin")
        (subpath "/usr/local/bin") (subpath "/opt/homebrew/bin") (subpath "/opt/homebrew/Cellar")
        (subpath (param "WORKSPACE")) (subpath (param "SCRATCH")))
    (allow file-read* file-write* (subpath (param "SCRATCH")) (literal "/dev/null"))
    (allow file-read* (literal "/dev/urandom") (literal "/dev/random"))
    """
}
