import ChatOSCore
import ChatOSProcessRuntime
import CryptoKit
import Darwin
import Dispatch
import Foundation

protocol NativeRemoteSSHExecuting: Sendable {
    func hasReusableConnection(draft: RemoteConnectionDraft) async -> Bool

    func prepareAuthenticatedConnection(
        draft: RemoteConnectionDraft,
        verificationCode: String
    ) async throws

    func runCommand(
        draft: RemoteConnectionDraft,
        command: String,
        timeoutSeconds: Int,
        maximumOutputCharacters: Int
    ) async throws -> NativeRemoteCommandResult

    func listDirectory(
        draft: RemoteConnectionDraft,
        path: String,
        offset: Int,
        limit: Int
    ) async throws -> [NativeRemoteDirectoryEntry]

    func resolveDirectory(
        draft: RemoteConnectionDraft,
        path: String
    ) async throws -> String

    func download(
        draft: RemoteConnectionDraft,
        path: String,
        maximumBytes: Int
    ) async throws -> Data

    func upload(
        draft: RemoteConnectionDraft,
        path: String,
        data: Data,
        createParentDirectories: Bool,
        overwrite: Bool
    ) async throws

    func uploadFile(
        draft: RemoteConnectionDraft,
        localURL: URL,
        remotePath: String,
        overwrite: Bool
    ) async throws

    func downloadFile(
        draft: RemoteConnectionDraft,
        remotePath: String,
        localURL: URL,
        overwrite: Bool
    ) async throws

    func createDirectory(draft: RemoteConnectionDraft, path: String) async throws
    func renameEntry(
        draft: RemoteConnectionDraft,
        path: String,
        destinationPath: String
    ) async throws
    func deleteEntry(
        draft: RemoteConnectionDraft,
        path: String,
        recursively: Bool
    ) async throws
}

struct NativeRemoteCommandResult: Sendable {
    let exitCode: Int
    let stdout: String
    let stderr: String
    let truncated: Bool
    let timedOut: Bool
}

struct NativeRemoteDirectoryEntry: Sendable {
    let name: String
    let path: String
    let type: String
    let size: Int64?
    let modifiedAt: Date?
    let permissions: String?
}

struct NativeOpenSSHClient: NativeRemoteSSHExecuting {
    /// SSH/SCP lifecycles synchronously wait on Process and FileHandle operations. Keep those
    /// waits on GCD-owned blocking lanes so multiple remote operations cannot exhaust Swift's
    /// cooperative executor and stall unrelated conversations. The queue is concurrent because
    /// each operation owns its Process, pipes and temporary runtime directory.
    private static let blockingWorkQueue = DispatchQueue(
        label: "com.chatos.open-ssh.blocking-work",
        qos: .userInitiated,
        attributes: .concurrent
    )
    let remoteCommitAcknowledgementDelaySeconds: Int

    init(remoteCommitAcknowledgementDelaySeconds: Int = 0) {
        self.remoteCommitAcknowledgementDelaySeconds = max(
            0,
            remoteCommitAcknowledgementDelaySeconds
        )
    }

    func hasReusableConnection(draft: RemoteConnectionDraft) async -> Bool {
        (try? await Self.performBlockingWork { controller in
            (try? Self.withRuntime(draft: draft) { runtime in
                let captured = try Self.run(
                    executable: "/usr/bin/ssh",
                    arguments: ["-O", "check", "-F", runtime.config.path, "chatos-target"],
                    environment: runtime.environment,
                    input: nil,
                    timeout: 5,
                    maximumCapturedBytes: 64 * 1_024,
                    controller: controller
                )
                return captured.exitCode == 0 && !captured.timedOut
            }) ?? false
        }) ?? false
    }

    func prepareAuthenticatedConnection(
        draft: RemoteConnectionDraft,
        verificationCode: String
    ) async throws {
        try await Self.performBlockingWork { controller in
            try Self.withRuntime(
                draft: draft,
                verificationCode: verificationCode
            ) { runtime in
                let captured = try Self.run(
                    executable: "/usr/bin/ssh",
                    arguments: ["-F", runtime.config.path, "chatos-target", "true"],
                    environment: runtime.environment,
                    input: nil,
                    timeout: 30,
                    maximumCapturedBytes: 256 * 1_024,
                    controller: controller
                )
                guard captured.exitCode == 0, !captured.timedOut else {
                    throw NativeOpenSSHError.remoteFailure(Self.failureMessage(captured))
                }
                let controlPath = try Self.persistentControlPath(for: draft)
                guard FileManager.default.fileExists(atPath: controlPath.path) else {
                    throw NativeOpenSSHError.remoteFailure(
                        "SSH 已通过验证，但未能建立可复用连接。"
                    )
                }
            }
        }
    }

    func runCommand(
        draft: RemoteConnectionDraft,
        command: String,
        timeoutSeconds: Int,
        maximumOutputCharacters: Int
    ) async throws -> NativeRemoteCommandResult {
        try await Self.performBlockingWork { controller in
            try Self.withCommandRuntime(draft: draft) { runtime in
                let captured = try Self.run(
                    executable: "/usr/bin/ssh",
                    arguments: ["-F", runtime.config.path, "chatos-target", command],
                    environment: runtime.environment,
                    input: nil,
                    timeout: TimeInterval(timeoutSeconds),
                    maximumCapturedBytes: max(maximumOutputCharacters * 4, 64 * 1_024),
                    controller: controller
                )
                let stdout = Self.truncate(String(decoding: captured.stdout, as: UTF8.self), maximum: maximumOutputCharacters)
                let stderr = Self.truncate(String(decoding: captured.stderr, as: UTF8.self), maximum: maximumOutputCharacters)
                return NativeRemoteCommandResult(
                    exitCode: captured.exitCode,
                    stdout: stdout.text,
                    stderr: stderr.text,
                    truncated: stdout.truncated || stderr.truncated || captured.outputDiscarded,
                    timedOut: captured.timedOut
                )
            }
        }
    }

    static func directoryScript(path: String, offset: Int, limit: Int) -> String {
        let quotedPath = shellQuote(path)
        let script = """
        export LC_ALL=C
        dir=\(quotedPath)
        [ -d "$dir" ] || exit 66
        [ -r "$dir" ] && [ -x "$dir" ] || exit 77
        count=0
        for item in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
          [ -e "$item" ] || [ -L "$item" ] || continue
          count=$((count + 1))
          [ "$count" -gt \(offset) ] || continue
          if [ -L "$item" ]; then kind=symlink
          elif [ -d "$item" ]; then kind=directory
          elif [ -f "$item" ]; then kind=file
          else kind=other
          fi
          name=${item##*/}
          metadata=$(stat -c '%s %Y %A' -- "$item" 2>/dev/null || stat -f '%z %m %Sp' "$item" 2>/dev/null || true)
          size=${metadata%% *}
          remainder=${metadata#* }
          modified=${remainder%% *}
          permissions=${remainder#* }
          printf '%s\\0%s\\0%s\\0%s\\0%s\\0' "$kind" "$name" "$size" "$modified" "$permissions"
          [ "$count" -gt \(offset + limit) ] && break
        done
        exit 0
        """
        // ssh invokes the login shell. Keep glob semantics (including unmatched dots) POSIX.
        return "sh -c " + shellQuote(script)
    }

    func listDirectory(
        draft: RemoteConnectionDraft,
        path: String,
        offset: Int,
        limit: Int
    ) async throws -> [NativeRemoteDirectoryEntry] {
        try await Self.performBlockingWork { controller in
            try Self.withRuntime(draft: draft) { runtime in
                guard (0...Int(Int32.max)).contains(offset) else { throw NativeRemoteFailure.invalidArgument }
                let normalizedLimit = min(max(limit, 1), 1_000)
                let script = Self.directoryScript(path: path, offset: offset, limit: normalizedLimit)
                let captured = try Self.run(
                    executable: "/usr/bin/ssh",
                    arguments: ["-F", runtime.config.path, "chatos-target", script],
                    environment: runtime.environment,
                    input: nil,
                    timeout: 20,
                    maximumCapturedBytes: 2 * 1_024 * 1_024,
                    controller: controller
                )
                guard captured.exitCode == 0, !captured.timedOut else {
                    throw NativeRemoteFailure.readError(captured)
                }
                guard !captured.outputDiscarded else { throw NativeRemoteFailure.outputLimit }
                let fields = captured.stdout.split(separator: 0, omittingEmptySubsequences: false)
                guard fields.count % 5 == 1, fields.last?.isEmpty == true else {
                    throw NativeRemoteFailure.invalidResponse
                }
                var entries: [NativeRemoteDirectoryEntry] = []
                var index = 0
                while index + 4 < fields.count, entries.count <= normalizedLimit {
                    let type = String(decoding: fields[index], as: UTF8.self)
                    let name = String(decoding: fields[index + 1], as: UTF8.self)
                    let size = Int64(String(decoding: fields[index + 2], as: UTF8.self))
                    let modifiedSeconds = TimeInterval(String(decoding: fields[index + 3], as: UTF8.self))
                    let permissions = String(decoding: fields[index + 4], as: UTF8.self)
                    if !name.isEmpty {
                        entries.append(.init(
                            name: name,
                            path: Self.joinRemotePath(path, name),
                            type: type,
                            size: size,
                            modifiedAt: modifiedSeconds.map(Date.init(timeIntervalSince1970:)),
                            permissions: permissions.isEmpty ? nil : permissions
                        ))
                    }
                    index += 5
                }
                return entries
            }
        }
    }

    func resolveDirectory(
        draft: RemoteConnectionDraft,
        path: String
    ) async throws -> String {
        try await Self.performBlockingWork { controller in
            try Self.withRuntime(draft: draft) { runtime in
                let script = """
                candidate=\(Self.shellQuote(path))
                case "$candidate" in
                  '~') candidate="$HOME" ;;
                  '~/'*) candidate="$HOME/${candidate#~/}" ;;
                esac
                cd -- "$candidate" && pwd -P
                """
                let captured = try Self.run(
                    executable: "/usr/bin/ssh",
                    arguments: ["-F", runtime.config.path, "chatos-target", script],
                    environment: runtime.environment,
                    input: nil,
                    timeout: 20,
                    maximumCapturedBytes: 64 * 1_024,
                    controller: controller
                )
                guard captured.exitCode == 0, !captured.timedOut else {
                    throw NativeOpenSSHError.remoteFailure(Self.failureMessage(captured))
                }
                let resolved = String(decoding: captured.stdout, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !resolved.isEmpty else {
                    throw NativeOpenSSHError.remoteFailure("无法确定远端目录。")
                }
                return resolved
            }
        }
    }

    func createDirectory(draft: RemoteConnectionDraft, path: String) async throws {
        try await mutate(draft: draft, command: "mkdir -- \(Self.shellQuote(path))")
    }

    func renameEntry(
        draft: RemoteConnectionDraft,
        path: String,
        destinationPath: String
    ) async throws {
        try await mutate(
            draft: draft,
            command: "mv -- \(Self.shellQuote(path)) \(Self.shellQuote(destinationPath))"
        )
    }

    func deleteEntry(
        draft: RemoteConnectionDraft,
        path: String,
        recursively: Bool
    ) async throws {
        let command = recursively
            ? "rm -rf -- \(Self.shellQuote(path))"
            : "rm -- \(Self.shellQuote(path))"
        try await mutate(draft: draft, command: command)
    }

    private func mutate(draft: RemoteConnectionDraft, command: String) async throws {
        try await Self.performBlockingWork { controller in
            try Self.withRuntime(draft: draft) { runtime in
                try Self.runRemoteMutation(command, runtime: runtime, controller: controller)
            }
        }
    }

    static func performBlockingWork<T: Sendable>(
        _ operation: @escaping @Sendable (NativeOpenSSHProcessController) throws -> T
    ) async throws -> T {
        let controller = NativeOpenSSHProcessController()
        return try await withTaskCancellationHandler {
            do {
                let value: T = try await withCheckedThrowingContinuation { continuation in
                    blockingWorkQueue.async {
                        do {
                            try controller.throwIfCancelled()
                            continuation.resume(returning: try operation(controller))
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
                try Task.checkCancellation()
                return value
            } catch {
                if let failure = error as? RemoteFileMutationFailure,
                   failure.requiresReconciliation {
                    throw failure
                }
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            controller.cancel()
        }
    }

    private static func runRemoteMutation(
        _ command: String,
        runtime: SSHRuntime,
        controller: NativeOpenSSHProcessController
    ) throws {
        let captured = try run(
            executable: "/usr/bin/ssh",
            arguments: ["-F", runtime.config.path, "chatos-target", "set -e; \(command)"],
            environment: runtime.environment,
            input: nil,
            timeout: 30,
            maximumCapturedBytes: 256 * 1_024,
            controller: controller
        )
        guard captured.exitCode == 0, !captured.timedOut else {
            throw RemoteFileMutationFailure.reconciliationRequired(failureSuffix(captured))
        }
    }

    static func runRemotePreparation(
        _ command: String,
        runtime: SSHRuntime,
        controller: NativeOpenSSHProcessController
    ) throws {
        let captured = try run(
            executable: "/usr/bin/ssh",
            arguments: ["-F", runtime.config.path, "chatos-target", "set -e; \(command)"],
            environment: runtime.environment,
            input: nil,
            timeout: 30,
            maximumCapturedBytes: 256 * 1_024,
            controller: controller
        )
        guard captured.exitCode == 0, !captured.timedOut else {
            throw RemoteFileMutationFailure.notApplied(failureMessage(captured))
        }
    }

    static func requireRemotePathMissing(
        _ path: String,
        runtime: SSHRuntime,
        controller: NativeOpenSSHProcessController
    ) throws {
        let quotedPath = shellQuote(path)
        let captured = try run(
            executable: "/usr/bin/ssh",
            arguments: [
                "-F", runtime.config.path, "chatos-target",
                "test ! -e \(quotedPath) && test ! -L \(quotedPath)",
            ],
            environment: runtime.environment,
            input: nil,
            timeout: 20,
            maximumCapturedBytes: 64 * 1_024,
            controller: controller
        )
        if captured.exitCode == 1, !captured.timedOut { throw NativeOpenSSHError.remoteFileExists(path) }
        guard captured.exitCode == 0, !captured.timedOut else { throw NativeRemoteFailure.readError(captured) }
    }

    static func validLeafName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\0")
    }

    /// Failures creating credentials/configuration precede even the local SSH launch.
    static func withCommandRuntime<T>(
        draft: RemoteConnectionDraft, operation: (SSHRuntime) throws -> T
    ) throws -> T {
        var prepared = false
        do {
            return try withRuntime(draft: draft) { runtime in
                prepared = true
                return try operation(runtime)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard prepared else { throw NativeRemoteFailure.launchFailed }
            throw error
        }
    }

    static func withRuntime<T>(
        draft: RemoteConnectionDraft,
        verificationCode: String? = nil,
        operation: (SSHRuntime) throws -> T
    ) throws -> T {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-remote-runtime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("ssh_config")
        let askpass = directory.appendingPathComponent("askpass.sh")
        let controlPath = try persistentControlPath(for: draft)
        let knownHostsURL = try NativeSSHConnectionTester.privateKnownHostsFile()
        try NativeSSHConnectionTester.sshConfig(
            for: draft,
            knownHostsPath: knownHostsURL.path,
            controlPath: controlPath.path
        )
            .write(to: config, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: config.path
        )
        try NativeSSHConnectionTester.askpassScript.write(to: askpass, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: askpass.path)
        var environment = ProcessInfo.processInfo.environment
        environment["SSH_ASKPASS"] = askpass.path
        environment["SSH_ASKPASS_REQUIRE"] = "force"
        environment["DISPLAY"] = environment["DISPLAY"] ?? "chatos:0"
        environment["CHATOS_SSH_PASSWORD"] = draft.password ?? ""
        environment["CHATOS_SSH_JUMP_PASSWORD"] = draft.jumpPassword ?? ""
        environment["CHATOS_SSH_JUMP_HOST"] = draft.jumpHost ?? ""
        environment["CHATOS_SSH_JUMP_USER"] = draft.jumpUsername ?? ""
        environment["CHATOS_SSH_VERIFICATION_CODE"] = verificationCode ?? ""
        return try operation(.init(config: config, environment: environment))
    }

    static func persistentControlPath(for draft: RemoteConnectionDraft) throws -> URL {
        let identity = [
            draft.localConnectorDeviceID, draft.localConnectorWorkspaceID,
            draft.localCredentialReferenceID ?? "", draft.hostKeyPolicy.rawValue,
            String(draft.jumpEnabled), draft.jumpConnectionID ?? "",
            draft.host,
            String(draft.port),
            draft.username,
            draft.authenticationType.rawValue,
            draft.password ?? "",
            draft.privateKeyPath ?? "",
            draft.certificatePath ?? "",
            draft.jumpHost ?? "",
            String(draft.jumpPort ?? 22),
            draft.jumpUsername ?? "",
            draft.jumpPassword ?? "",
            draft.jumpPrivateKeyPath ?? "",
            draft.jumpCertificatePath ?? "",
        ]
        let digest = SHA256.hash(data: try JSONEncoder().encode(identity))
            .prefix(16)
            .map { String(format: "%02x", $0) }
            .joined()
        // macOS limits Unix-domain socket paths to roughly 104 bytes, and
        // OpenSSH appends a temporary suffix while creating the master socket.
        // NSTemporaryDirectory() is usually a long /var/folders/... path, so a
        // short per-user directory under /tmp is required for reliable reuse.
        let directory = URL(
            fileURLWithPath: "/tmp/chatos-ssh-\(getuid())",
            isDirectory: true
        )
        let fileManager = FileManager.default
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST {
            throw NativeOpenSSHError.launchFailed("无法创建 SSH 复用目录")
        }
        let attributes = try fileManager.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
            throw NativeOpenSSHError.launchFailed("SSH 复用目录的归属或类型不安全")
        }
        try fileManager.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directory.path
        )
        return directory.appendingPathComponent(digest, isDirectory: false)
    }

    static func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        input: Data?,
        timeout: TimeInterval,
        maximumCapturedBytes: Int,
        controller: NativeOpenSSHProcessController,
        inputFile: FileHandle? = nil,
        output: (@Sendable (Data) -> Void)? = nil
    ) throws -> CapturedProcessResult {
        try controller.throwIfCancelled()
        let deadline = ProcessInfo.processInfo.systemUptime + max(timeout, 0)
        let stdout = NativeBoundedProcessOutput(maximumBytes: maximumCapturedBytes)
        let stderr = NativeBoundedProcessOutput(maximumBytes: maximumCapturedBytes)
        let inputPipe: Pipe?
        let nullInput: Int32
        let standardInput: Int32
        if let inputFile {
            inputPipe = nil
            nullInput = -1
            standardInput = inputFile.fileDescriptor
        } else if input != nil {
            let pipe = Pipe()
            let fd = pipe.fileHandleForWriting.fileDescriptor
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
                  fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else {
                throw NativeOpenSSHError.launchFailed("无法配置 SSH 标准输入")
            }
            inputPipe = pipe
            nullInput = -1
            standardInput = pipe.fileHandleForReading.fileDescriptor
        } else {
            inputPipe = nil
            nullInput = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
            guard nullInput >= 0 else {
                throw NativeOpenSSHError.launchFailed("无法打开 SSH 标准输入")
            }
            standardInput = nullInput
        }
        defer { if nullInput >= 0 { _ = Darwin.close(nullInput) } }
        let stdoutPipe = try NativeProcessOutputPipe(onData: output ?? stdout.append)
        let stderrPipe = try NativeProcessOutputPipe(onData: stderr.append)
        let processArguments = [executable] + arguments
        var processID: pid_t = 0
        let spawnResult = withCStringArray(processArguments) { argv in
            withCStringArray(environment.map { "\($0.key)=\($0.value)" }) { envp in
                chatos_spawn_process_group(
                    executable,
                    argv,
                    envp,
                    nil,
                    standardInput,
                    stdoutPipe.writer.fileDescriptor,
                    stderrPipe.writer.fileDescriptor,
                    &processID
                )
            }
        }
        inputPipe?.fileHandleForReading.closeFile()
        stdoutPipe.writer.closeFile()
        stderrPipe.writer.closeFile()
        guard spawnResult == 0, processID > 0 else {
            throw NativeOpenSSHError.launchFailed(String(cString: strerror(spawnResult)))
        }
        let registration = controller.register(processID)
        defer { controller.clear(processID, registration: registration) }
        let exitSignal = NativeProcessExitSignal.reap(processID: processID)
        var inputComplete = true
        if let input, let inputPipe {
            do {
                inputComplete = try writeInput(
                    input, to: inputPipe.fileHandleForWriting.fileDescriptor,
                    deadline: deadline, controller: controller
                )
            } catch {
                _ = chatos_signal_process_group(processID, SIGKILL)
                try? inputPipe.fileHandleForWriting.close()
                _ = exitSignal.wait(timeout: 2)
                throw NativeOpenSSHError.remoteFailure(error.localizedDescription)
            }
            if inputComplete { try? inputPipe.fileHandleForWriting.close() }
        }
        let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        var exitCode = inputComplete ? exitSignal.wait(timeout: remaining) : nil
        let timedOut = exitCode == nil
        if timedOut {
            _ = chatos_signal_process_group(processID, SIGTERM)
            try? inputPipe?.fileHandleForWriting.close()
            exitCode = exitSignal.wait(timeout: 0.75)
            if exitCode == nil {
                _ = chatos_signal_process_group(processID, SIGKILL)
                exitCode = exitSignal.wait(timeout: 2)
            }
        }
        guard let exitCode else {
            throw NativeRemoteFailure.uncertain
        }
        stdoutPipe.finish()
        stderrPipe.finish()
        let stdoutSnapshot = stdout.snapshot
        let stderrSnapshot = stderr.snapshot
        return .init(
            exitCode: Int(exitCode),
            stdout: stdoutSnapshot.data,
            stderr: stderrSnapshot.data,
            timedOut: timedOut,
            outputDiscarded: stdoutSnapshot.discarded || stderrSnapshot.discarded
        )
    }

    // A stalled SSH upload can fill stdin before the caller ever reaches waitpid.
    // Share one budget with process exit and keep cancellation responsive.
    private static func writeInput(
        _ data: Data, to fd: Int32, deadline: TimeInterval, controller: NativeOpenSSHProcessController
    ) throws -> Bool {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return true }
            var offset = 0
            while offset < bytes.count {
                try controller.throwIfCancelled()
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { return false }
                let n = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                if n > 0 {
                    offset += n
                    continue
                }
                if n < 0, errno == EINTR { continue }
                guard n < 0, errno == EAGAIN else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                var pollFD = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let milliseconds = Int32(min(100, ceil(remaining * 1_000)))
                if Darwin.poll(&pollFD, 1, milliseconds) < 0, errno != EINTR {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            return true
        }
    }

    private static func withCStringArray<Result>(
        _ values: [String],
        _ body: ([UnsafeMutablePointer<CChar>?]) throws -> Result
    ) rethrows -> Result {
        let pointers = values.map { strdup($0) }
        defer { pointers.forEach { free($0) } }
        return try body(pointers + [nil])
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func remoteParent(_ path: String) -> String {
        let isAbsolute = path.hasPrefix("/")
        let value = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let slash = value.lastIndex(of: "/") else {
            return isAbsolute ? "/" : "."
        }
        let parent = String(value[..<slash])
        guard !parent.isEmpty else { return isAbsolute ? "/" : "." }
        return isAbsolute ? "/" + parent : parent
    }

    static func joinRemotePath(_ directory: String, _ name: String) -> String {
        if directory == "/" { return "/" + name }
        return directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    private static func truncate(_ value: String, maximum: Int) -> (text: String, truncated: Bool) {
        guard value.count > maximum else { return (value, false) }
        return (String(value.suffix(maximum)), true)
    }

    static func failureMessage(_ result: CapturedProcessResult) -> String {
        if result.timedOut { return "远程操作超时" }
        let stderr = String(decoding: result.stderr, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stderr.isEmpty ? "远程操作失败（退出码 \(result.exitCode)）" : stderr
    }

    static func failureSuffix(_ result: CapturedProcessResult) -> String {
        let message = failureMessage(result)
        return message.isEmpty ? "" : "（\(message)）"
    }
}

struct SSHRuntime {
    let config: URL
    let environment: [String: String]
}

struct CapturedProcessResult {
    let exitCode: Int
    let stdout: Data
    let stderr: Data
    let timedOut: Bool
    let outputDiscarded: Bool
}

enum NativeOpenSSHError: LocalizedError {
    case launchFailed(String)
    case remoteFailure(String)
    case fileTooLarge(Int)
    case localFileUnavailable(String)
    case localFileExists(String)
    case localFileCommitFailed(String, String)
    case localFileCommitUncertain(String, String)
    case remoteFileExists(String)

    var errorDescription: String? {
        switch self {
        case let .launchFailed(message): "无法启动本机 SSH：\(message)"
        case let .remoteFailure(message): message
        case let .fileTooLarge(limit): "远程文件超过读取限制（\(limit) 字节）"
        case let .localFileUnavailable(path): "无法读取本机文件：\(path)"
        case let .localFileExists(path): "本机已有同名文件：\(path)"
        case let .localFileCommitFailed(path, reason): "无法提交本机文件 \(path)：\(reason)"
        case let .localFileCommitUncertain(path, reason):
            "本机文件提交后的持久化结果尚未确认，请先核对 \(path) 后再重试：\(reason)"
        case let .remoteFileExists(path): "远端已有同名文件：\(path)"
        }
    }
}
