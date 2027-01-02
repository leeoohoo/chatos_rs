import Foundation

/// Limit the shell and its children at filesystem access time, including absolute
/// paths and symlinks. A working directory alone cannot constrain a shell.
enum NativeTerminalSandbox {
    // Do not share shell configuration between projects or let an inspection
    // task install startup files for a later writable task.
    static func projectHomeURL(workspace: String, readOnly: Bool) throws -> URL {
        let parent = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: false)
            .appendingPathComponent("ChatOSSwift/NativeConnector/TerminalHomes", isDirectory: true)
        let key = ProjectCompose.rootKey(workspace) + (readOnly ? "-read" : "")
        return parent.appendingPathComponent(key, isDirectory: true)
    }

    static func projectHome(workspace: String, readOnly: Bool) throws -> URL {
        let home = try projectHomeURL(workspace: workspace, readOnly: readOnly)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard NativePluginSandboxProfile.canonicalPath(home.path) == home.path else {
            throw NativeMCPTerminalError.invalidArguments("项目工具目录无效")
        }
        return home
    }

    static func launch(
        command: String, root: URL, readOnly: Bool, restrictToWorkspace: Bool,
        docker: ProjectDockerSession? = nil, computerFiles: Bool = false, registryDirectory: URL? = nil,
        commandSocket: String? = nil
    ) throws -> (executableURL: URL, arguments: [String], scratchDirectory: URL, home: URL) {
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
        let home = restrictToWorkspace ? try projectHome(workspace: workspace, readOnly: readOnly) : scratch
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
        var args = ["-D", "WORKSPACE=" + workspace, "-D", "SCRATCH=" + scratch.path]
        if restrictToWorkspace {
            args += ["-D", "PROJECT_HOME=" + home.path]
            let listenAddress = readOnly ? "localhost:*" : "*:*"
            profile += "\n(allow network-bind network-inbound (local ip \"\(listenAddress)\"))"
            // Git and toolchain launchers stat each component of an absolute path.
            // Allow that walk without allowing directory listings or sibling files.
            var ancestors = Set<String>()
            for path in [workspace, scratch.path, home.path] {
                var current = path
                while current != "/" {
                    current = (current as NSString).deletingLastPathComponent
                    guard !current.isEmpty, ancestors.insert(current).inserted else { break }
                    let key = "ANCESTOR_\(ancestors.count)"
                    args += ["-D", key + "=" + current]
                    profile += "\n(allow file-read-metadata (literal (param \"\(key)\")))"
                }
            }
        }
        if restrictToWorkspace, let commandSocket {
            args += ["-D", "COMMAND_SOCKET=" + commandSocket]
            profile += "\n(allow network-outbound (remote unix-socket (literal (param \"COMMAND_SOCKET\"))))"
        }
        if restrictToWorkspace, let docker {
            if let compose = docker.composePath {
                args += ["-D", "COMPOSE_CLI=" + compose]
                profile += "\n(allow file-read* process-exec (literal (param \"COMPOSE_CLI\")))"
            }
            if let buildx = docker.buildxPath {
                args += ["-D", "BUILDX_CLI=" + buildx]
                profile += "\n(allow file-read* process-exec (literal (param \"BUILDX_CLI\")))"
            }
            profile += "\n(allow process-exec (literal (param \"PROJECT_DOCKER_WRAPPER\")))"
            args += ["-D", "PROJECT_DOCKER_WRAPPER=" + scratch.path + "/bin/docker"]
            args += ["-D", "DOCKER_CLI=" + docker.cli]
            profile += "\n(allow file-read* process-exec (literal (param \"DOCKER_CLI\")))"
            if let socket = docker.socketPath {
                args += ["-D", "PROJECT_SOCKET=" + socket]
                profile += "\n(allow network-outbound (remote unix-socket (literal (param \"PROJECT_SOCKET\"))))"
            }
        }
        // Extending file access must not bypass signal isolation, the project
        // Docker proxy or the read-only ceiling of the task.
        if computerFiles {
            profile += "\n(allow file-read*)"
            if !readOnly { profile += "\n(allow file-write*)" }
        }
        if let registryDirectory {
            args += ["-D", "TERMINAL_LEDGER=" + NativePluginSandboxProfile.canonicalPath(registryDirectory.path)]
            profile += "\n(deny file-read* file-write* (subpath (param \"TERMINAL_LEDGER\")))"
        }
        args += ["-p", profile, "/bin/zsh", "-o", "PIPE_FAIL"]
        args += [restrictToWorkspace ? "-fc" : "-lc", command]
        return (executable, args, scratch, home)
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
    (allow file-read-metadata (literal "/usr") (literal "/usr/local") (literal "/opt") (literal "/opt/homebrew"))
    ; Xcode/CLT launchers resolve their parent directories and /bin/sh checks
    ; the system shell selector. Neither requires listing these directories.
    (allow file-read-metadata (literal "/Applications") (literal "/Library") (literal "/Library/Developer")
                              (literal "/private/var/select/sh"))
    (allow signal (target same-sandbox))
    (allow network-outbound (remote ip "*:*"))
    ; getaddrinfo uses the system resolver even when the caller only needs HTTPS.
    (allow network-outbound (remote unix-socket (literal "/private/var/run/mDNSResponder")))
    (allow file-read* (literal "/private/etc/hosts"))
    ; macOS diff stats process substitutions and spools pipes to /tmp/diff.XXXXXXXX
    ; regardless of TMPDIR. Only create and unlink its regular-file pattern.
    (allow file-read-metadata (subpath "/dev/fd") (literal "/private/tmp"))
    (allow file-write-create file-write-unlink
        (require-all (vnode-type REGULAR-FILE)
            (regex #"^/private/tmp/diff[.]\(String(repeating: "[A-Za-z0-9]", count: 8))$")))
    (allow file-read* (literal "/private/etc/ssl/openssl.cnf") (literal "/private/etc/ssl/cert.pem"))
    (allow mach-lookup (global-name "com.apple.system.logger")
                       (global-name "com.apple.system.opendirectoryd.libinfo"))
    (allow file-read* process-exec
        (subpath "/System/Library") (subpath "/Library/Apple") (subpath "/Library/Java/JavaVirtualMachines")
        (subpath "/Library/Developer/CommandLineTools") (subpath "/Applications/Xcode.app")
        (subpath "/usr/bin") (subpath "/usr/sbin") (subpath "/usr/lib") (subpath "/usr/libexec")
        (subpath "/usr/share") (subpath "/bin") (subpath "/sbin")
        (subpath "/usr/local/bin") (subpath "/usr/local/Cellar") (subpath "/usr/local/opt")
        (subpath "/opt/homebrew/bin") (subpath "/opt/homebrew/Cellar") (subpath "/opt/homebrew/opt")
        (subpath (param "WORKSPACE")) (subpath (param "SCRATCH")))
    (allow file-read* file-write* process-exec (subpath (param "PROJECT_HOME")))
    (allow file-read* file-write* (subpath (param "SCRATCH")) (literal "/dev/null"))
    (allow file-read* (literal "/dev/urandom") (literal "/dev/random"))
    """
}
