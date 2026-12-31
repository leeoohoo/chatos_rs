import ChatOSCore
import ChatOSProcessRuntime
import CryptoKit
import Darwin
import Dispatch
import Foundation

extension NativeOpenSSHClient {
    func download(
        draft: RemoteConnectionDraft,
        path: String,
        maximumBytes: Int
    ) async throws -> Data {
        try await Self.performBlockingWork { controller in
            try Self.withRuntime(draft: draft) { runtime in
                let limit = min(max(maximumBytes, 1), 256 * 1_024)
                let command = """
                file=\(Self.shellQuote(path))
                test -e "$file" || exit 66
                test -r "$file" || exit 77
                test -f "$file" || exit 72
                head -c \(limit + 1) < "$file"
                """
                let captured = try Self.run(
                    executable: "/usr/bin/ssh",
                    arguments: ["-F", runtime.config.path, "chatos-target", "sh -c " + Self.shellQuote(command)],
                    environment: runtime.environment,
                    input: nil,
                    timeout: 20,
                    maximumCapturedBytes: limit + 1,
                    controller: controller
                )
                guard captured.exitCode == 0, !captured.timedOut else {
                    throw NativeRemoteFailure.readError(captured)
                }
                guard captured.stdout.count <= limit, !captured.outputDiscarded else {
                    throw NativeOpenSSHError.fileTooLarge(limit)
                }
                return captured.stdout
            }
        }
    }

    func upload(
        draft: RemoteConnectionDraft,
        path: String,
        data: Data,
        createParentDirectories: Bool,
        overwrite: Bool
    ) async throws {
        try await Self.performBlockingWork { controller in
            try Self.withRuntime(draft: draft) { runtime in
                let quotedPath = Self.shellQuote(path)
                let parent = Self.shellQuote(Self.remoteParent(path))
                var commands = [
                    "set -e",
                    "target=\(quotedPath)",
                    "parent=\(parent)",
                ]
                if createParentDirectories { commands.append("mkdir -p -- \"$parent\"") }
                commands.append("tmp=$(mktemp \"$parent/.chatos-upload.XXXXXX\")")
                commands.append("cleanup() { rm -f -- \"$tmp\"; }")
                commands.append("trap cleanup EXIT HUP INT TERM")
                commands.append("cat > \"$tmp\"")
                commands.append(Self.uploadCommitScript(
                    overwrite: overwrite, sha256: Self.hex(SHA256.hash(data: data))
                ))
                commands.append("trap - EXIT HUP INT TERM")
                let captured: CapturedProcessResult
                do {
                    captured = try Self.run(
                        executable: "/usr/bin/ssh",
                        arguments: [
                            "-F", runtime.config.path,
                            "chatos-target", "sh -c " + Self.shellQuote(commands.joined(separator: "\n")),
                        ],
                        environment: runtime.environment,
                        input: data,
                        timeout: 120,
                        maximumCapturedBytes: 256 * 1_024,
                        controller: controller
                    )
                } catch {
                    if controller.isCancelled {
                        throw RemoteFileMutationFailure.reconciliationRequired(
                            "（上传确认前被取消）"
                        )
                    }
                    throw error
                }
                try Self.checkCommitStatus(captured, path: path)
                guard captured.exitCode == 0, !captured.timedOut else {
                    throw RemoteFileMutationFailure.reconciliationRequired(
                        Self.failureSuffix(captured)
                    )
                }
            }
        }
    }

    func uploadFile(
        draft: RemoteConnectionDraft,
        localURL: URL,
        remotePath: String,
        overwrite: Bool
    ) async throws {
        let acknowledgementDelay = remoteCommitAcknowledgementDelaySeconds
        try await Self.performBlockingWork { controller in
            guard FileManager.default.isReadableFile(atPath: localURL.path) else {
                throw NativeOpenSSHError.localFileUnavailable(localURL.path)
            }
            try Self.withRuntime(draft: draft) { runtime in
                let sha256 = try Self.fileDigest(localURL, controller: controller)
                let remoteParent = Self.remoteParent(remotePath)
                try Self.runRemotePreparation(
                    Self.remoteTransferCleanupScript(for: remoteParent),
                    runtime: runtime,
                    controller: controller
                )
                let temporaryRemotePath = Self.remoteTransferTemporaryPath(for: remotePath)
                var committed = false
                defer {
                    if !committed {
                        Self.removeRemoteTransferTemporaryFile(
                            temporaryRemotePath,
                            runtime: runtime
                        )
                    }
                }
                if !overwrite {
                    try Self.requireRemotePathMissing(
                        remotePath,
                        runtime: runtime,
                        controller: controller
                    )
                }
                try Self.runRemotePreparation(
                    "mkdir -p -- \(Self.shellQuote(remoteParent)); "
                        + "umask 077; : > \(Self.shellQuote(temporaryRemotePath))",
                    runtime: runtime,
                    controller: controller
                )
                try Self.runSFTPTransfer(
                    arguments: [localURL.path, "chatos-target:\(temporaryRemotePath)"],
                    runtime: runtime,
                    controller: controller
                )
                try controller.throwIfCancelled()
                try Self.commitRemoteTransfer(
                    temporaryPath: temporaryRemotePath,
                    destinationPath: remotePath,
                    sha256: sha256,
                    overwrite: overwrite,
                    acknowledgementDelaySeconds: acknowledgementDelay,
                    runtime: runtime,
                    controller: controller
                )
                committed = true
            }
        }
    }

    func downloadFile(
        draft: RemoteConnectionDraft,
        remotePath: String,
        localURL: URL,
        overwrite: Bool
    ) async throws {
        try await Self.performBlockingWork { controller in
            if FileManager.default.fileExists(atPath: localURL.path), !overwrite {
                throw NativeOpenSSHError.localFileExists(localURL.path)
            }
            try FileManager.default.createDirectory(
                at: localURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let temporaryURL = Self.localTransferTemporaryURL(for: localURL)
            defer { try? FileManager.default.removeItem(at: temporaryURL) }
            try Self.withRuntime(draft: draft) { runtime in
                try Self.runSFTPTransfer(
                    arguments: ["chatos-target:\(remotePath)", temporaryURL.path],
                    runtime: runtime,
                    controller: controller
                )
            }
            try controller.throwIfCancelled()
            try Self.commitDownloadedFile(
                temporaryURL: temporaryURL,
                destinationURL: localURL,
                overwrite: overwrite
            )
        }
    }

    private static func runSFTPTransfer(
        arguments: [String],
        runtime: SSHRuntime,
        controller: NativeOpenSSHProcessController
    ) throws {
        // Modern OpenSSH scp uses the SFTP protocol by default while preserving
        // reliable exit codes and SSH_ASKPASS support for password connections.
        let captured = try run(
            executable: "/usr/bin/scp",
            arguments: ["-q", "-F", runtime.config.path] + arguments,
            environment: runtime.environment,
            input: nil,
            timeout: 60 * 60,
            maximumCapturedBytes: 512 * 1_024,
            controller: controller
        )
        guard captured.exitCode == 0, !captured.timedOut else {
            throw RemoteFileMutationFailure.notApplied(failureMessage(captured))
        }
    }

    private static func remoteTransferTemporaryPath(for destinationPath: String) -> String {
        joinRemotePath(
            remoteParent(destinationPath),
            ".chatos-upload-\(UUID().uuidString.lowercased()).tmp"
        )
    }

    static func remoteTransferCleanupScript(for parentPath: String) -> String {
        """
        parent=\(shellQuote(parentPath)); now=$(date +%s); \
        find "$parent" -mindepth 1 -maxdepth 1 -type f -name '.chatos-upload-*.tmp' -print 2>/dev/null | \
        while IFS= read -r item; do \
          name=${item##*/}; token=${name#.chatos-upload-}; token=${token%.tmp}; \
          [ ${#token} -eq 36 ] || continue; \
          case "$token" in ????????-????-????-????-????????????) ;; *) continue ;; esac; \
          case "$token" in *[!0123456789abcdef-]*) continue ;; esac; \
          links=$(stat -c '%h' -- "$item" 2>/dev/null || stat -f '%l' "$item" 2>/dev/null) || continue; \
          owner=$(stat -c '%u' -- "$item" 2>/dev/null || stat -f '%u' "$item" 2>/dev/null) || continue; \
          modified=$(stat -c '%Y' -- "$item" 2>/dev/null || stat -f '%m' "$item" 2>/dev/null) || continue; \
          [ "$links" = 1 ] && [ "$owner" = "$(id -u)" ] || continue; \
          [ $((now - modified)) -ge 86400 ] || continue; \
          rm -f -- "$item"; \
        done
        """
    }

    private static func commitRemoteTransfer(
        temporaryPath: String,
        destinationPath: String,
        sha256: String,
        overwrite: Bool,
        acknowledgementDelaySeconds: Int,
        runtime: SSHRuntime,
        controller: NativeOpenSSHProcessController
    ) throws {
        let quotedTemporaryPath = shellQuote(temporaryPath)
        let quotedDestinationPath = shellQuote(destinationPath)
        var commands = [
            "tmp=\(quotedTemporaryPath)",
            "target=\(quotedDestinationPath)",
            uploadCommitScript(overwrite: overwrite, sha256: sha256),
        ]
        if acknowledgementDelaySeconds > 0 {
            commands.append("sleep \(acknowledgementDelaySeconds)")
        }
        let captured = try run(
            executable: "/usr/bin/ssh",
            arguments: [
                "-F", runtime.config.path, "chatos-target",
                "sh -c " + shellQuote("set -e\n" + commands.joined(separator: "\n")),
            ],
            environment: runtime.environment,
            input: nil,
            timeout: 600,
            maximumCapturedBytes: 256 * 1_024,
            controller: controller
        )
        try checkCommitStatus(captured, path: destinationPath)
        guard captured.exitCode == 0, !captured.timedOut else {
            throw RemoteFileMutationFailure.reconciliationRequired(failureSuffix(captured))
        }
    }

    private static func removeRemoteTransferTemporaryFile(
        _ temporaryPath: String,
        runtime: SSHRuntime
    ) {
        let cleanupController = NativeOpenSSHProcessController()
        _ = try? run(
            executable: "/usr/bin/ssh",
            arguments: [
                "-F", runtime.config.path, "chatos-target",
                "rm -f -- \(shellQuote(temporaryPath))",
            ],
            environment: runtime.environment,
            input: nil,
            timeout: 5,
            maximumCapturedBytes: 64 * 1_024,
            controller: cleanupController
        )
    }

    private static func localTransferTemporaryURL(for destinationURL: URL) -> URL {
        destinationURL.deletingLastPathComponent().appendingPathComponent(
            ".chatos-download-\(UUID().uuidString.lowercased()).tmp",
            isDirectory: false
        )
    }

    static func commitDownloadedFile(
        temporaryURL: URL,
        destinationURL: URL,
        overwrite: Bool
    ) throws {
        let temporaryParent = temporaryURL.deletingLastPathComponent()
            .standardizedFileURL.resolvingSymlinksInPath()
        let destinationParent = destinationURL.deletingLastPathComponent()
            .standardizedFileURL.resolvingSymlinksInPath()
        guard temporaryParent == destinationParent,
              validLeafName(temporaryURL.lastPathComponent),
              validLeafName(destinationURL.lastPathComponent) else {
            throw NativeOpenSSHError.localFileCommitFailed(
                destinationURL.path,
                "临时文件必须位于目标目录的同一文件系统中"
            )
        }

        let directory = destinationParent.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard directory >= 0 else {
            throw NativeOpenSSHError.localFileCommitFailed(
                destinationURL.path,
                String(cString: strerror(errno))
            )
        }
        defer { _ = Darwin.close(directory) }

        var directoryMetadata = stat()
        guard Darwin.fstat(directory, &directoryMetadata) == 0,
              (directoryMetadata.st_mode & S_IFMT) == S_IFDIR else {
            throw NativeOpenSSHError.localFileCommitFailed(
                destinationURL.path,
                "目标目录身份校验失败"
            )
        }
        let temporaryName = temporaryURL.lastPathComponent
        let destinationName = destinationURL.lastPathComponent
        let temporary = temporaryName.withCString {
            Darwin.openat(directory, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard temporary >= 0 else {
            throw NativeOpenSSHError.localFileCommitFailed(
                destinationURL.path,
                String(cString: strerror(errno))
            )
        }
        defer { _ = Darwin.close(temporary) }

        var temporaryMetadata = stat()
        guard Darwin.fstat(temporary, &temporaryMetadata) == 0,
              (temporaryMetadata.st_mode & S_IFMT) == S_IFREG,
              temporaryMetadata.st_uid == geteuid(),
              temporaryMetadata.st_nlink == 1,
              temporaryMetadata.st_dev == directoryMetadata.st_dev else {
            throw NativeOpenSSHError.localFileCommitFailed(
                destinationURL.path,
                "临时文件身份或文件系统校验失败"
            )
        }

        var destinationMetadata = stat()
        let destinationStatus = destinationName.withCString {
            Darwin.fstatat(directory, $0, &destinationMetadata, AT_SYMLINK_NOFOLLOW)
        }
        if destinationStatus == 0 {
            guard overwrite else {
                throw NativeOpenSSHError.localFileExists(destinationURL.path)
            }
            guard (destinationMetadata.st_mode & S_IFMT) == S_IFREG else {
                throw NativeOpenSSHError.localFileCommitFailed(
                    destinationURL.path,
                    "目标不是可原子替换的普通文件"
                )
            }
            guard Darwin.fchmod(temporary, destinationMetadata.st_mode & 0o7777) == 0 else {
                throw NativeOpenSSHError.localFileCommitFailed(
                    destinationURL.path,
                    String(cString: strerror(errno))
                )
            }
        } else if errno != ENOENT {
            throw NativeOpenSSHError.localFileCommitFailed(
                destinationURL.path,
                String(cString: strerror(errno))
            )
        }

        guard Darwin.fsync(temporary) == 0 else {
            throw NativeOpenSSHError.localFileCommitFailed(
                destinationURL.path,
                String(cString: strerror(errno))
            )
        }
        let commitResult = temporaryName.withCString { source in
            destinationName.withCString { destination in
                overwrite
                    ? Darwin.renameat(directory, source, directory, destination)
                    : Darwin.linkat(directory, source, directory, destination, 0)
            }
        }
        guard commitResult == 0 else {
            let failure = errno
            if !overwrite, failure == EEXIST {
                throw NativeOpenSSHError.localFileExists(destinationURL.path)
            }
            throw NativeOpenSSHError.localFileCommitFailed(
                destinationURL.path,
                String(cString: strerror(failure))
            )
        }
        if !overwrite {
            let unlinkResult = temporaryName.withCString {
                Darwin.unlinkat(directory, $0, 0)
            }
            guard unlinkResult == 0 else {
                throw NativeOpenSSHError.localFileCommitUncertain(
                    destinationURL.path,
                    String(cString: strerror(errno))
                )
            }
        }
        guard Darwin.fsync(directory) == 0 else {
            throw NativeOpenSSHError.localFileCommitUncertain(
                destinationURL.path,
                String(cString: strerror(errno))
            )
        }
    }
}
