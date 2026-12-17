import ChatOSCore
import Darwin
import Foundation

protocol NativeRemoteConnectionTesting: Sendable {
    func test(
        draft: RemoteConnectionDraft,
        verificationCode: String?
    ) async throws -> RemoteConnectionTestResult
}

struct NativeSSHConnectionTester: NativeRemoteConnectionTesting {
    private static let interactiveVerificationTimeoutSeconds = 5 * 60
    static let stdoutByteLimit = 64 * 1_024
    static let diagnosticLogByteLimit = 1 * 1_024 * 1_024
    static let promptLogByteLimit = 64 * 1_024
    private let coordinator: Coordinator

    init(timeout: TimeInterval = 15) {
        self.coordinator = Coordinator(timeout: timeout)
    }

    func test(
        draft: RemoteConnectionDraft,
        verificationCode: String?
    ) async throws -> RemoteConnectionTestResult {
        try await coordinator.test(draft: draft, verificationCode: verificationCode)
    }

    private actor Coordinator {
        private struct Session {
            var id: UUID
            var draft: RemoteConnectionDraft
            var process: Process
            var stdout: Pipe
            var stdoutCapture: NativeBoundedProcessOutput
            var stderrHandle: FileHandle
            var stderrURL: URL
            var temporaryDirectory: URL
            var promptLogURL: URL
            var verificationResponseURL: URL
            var activity: NativeSSHSessionActivity
            var exitSignal: NativeProcessExitSignal
        }

        private let timeout: TimeInterval
        private var sessions: [UUID: Session] = [:]

        init(timeout: TimeInterval) {
            self.timeout = timeout
        }

        func test(
            draft: RemoteConnectionDraft,
            verificationCode: String?
        ) async throws -> RemoteConnectionTestResult {
            try NativeSSHConnectionTester.validate(draft)
            let code = verificationCode?.nonEmptySSHField

            if let code,
               let session = sessions.values.first(where: { $0.draft == draft }) {
                let promptCount = NativeSSHConnectionTester.verificationPrompts(
                    from: Self.readPrompts(from: session.promptLogURL)
                ).count
                try code.write(
                    to: session.verificationResponseURL,
                    atomically: true,
                    encoding: .utf8
                )
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o600],
                    ofItemAtPath: session.verificationResponseURL.path
                )
                return try await waitForCompletion(
                    sessionID: session.id,
                    verificationCodeWasSubmitted: true,
                    submittedPromptCount: promptCount
                )
            }

            await discardSessions(matching: draft)
            let session = try startSession(draft: draft, verificationCode: code)
            sessions[session.id] = session
            return try await waitForCompletion(
                sessionID: session.id,
                verificationCodeWasSubmitted: code != nil,
                submittedPromptCount: nil
            )
        }

        private func startSession(
            draft: RemoteConnectionDraft,
            verificationCode: String?
        ) throws -> Session {
            let temporaryDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("chatos-ssh-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: temporaryDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            var sessionStarted = false
            defer {
                if !sessionStarted {
                    try? FileManager.default.removeItem(at: temporaryDirectory)
                }
            }

            let configURL = temporaryDirectory.appendingPathComponent("ssh_config")
            let askpassURL = temporaryDirectory.appendingPathComponent("askpass.sh")
            let promptLogURL = temporaryDirectory.appendingPathComponent("prompts.log")
            let stderrURL = temporaryDirectory.appendingPathComponent("ssh-stderr.log")
            let verificationResponseURL = temporaryDirectory
                .appendingPathComponent("verification-response")
            // ProxyJump performs jump-host authentication before the target can
            // exchange its SSH banner. Keep the target-side connection timeout
            // open while a person retrieves and enters an SMS/MFA code. The
            // jump host itself still uses the normal short network timeout.
            let targetConnectTimeoutSeconds = draft.jumpEnabled
                ? NativeSSHConnectionTester.interactiveVerificationTimeoutSeconds
                : 10
            let knownHostsURL = try NativeSSHConnectionTester.privateKnownHostsFile()
            try NativeSSHConnectionTester.sshConfig(
                for: draft,
                knownHostsPath: knownHostsURL.path,
                targetConnectTimeoutSeconds: targetConnectTimeoutSeconds
            )
                .write(to: configURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: configURL.path
            )
            try NativeSSHConnectionTester.askpassScript
                .write(to: askpassURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: askpassURL.path
            )

            let process = Process()
            let stdout = Pipe()
            let stdoutCapture = NativeBoundedProcessOutput(
                maximumBytes: NativeSSHConnectionTester.stdoutByteLimit
            )
            NativeProcessPipeReader.install(
                on: stdout.fileHandleForReading,
                onData: stdoutCapture.append
            )
            guard FileManager.default.createFile(
                atPath: stderrURL.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            ), FileManager.default.createFile(
                atPath: promptLogURL.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw NativeRemoteConnectionError("无法创建 SSH 诊断日志。")
            }
            let stderrHandle = try FileHandle(forWritingTo: stderrURL)
            let activity = try NativeSSHSessionActivity(
                fileURLs: [stderrURL, promptLogURL]
            )
            let exitSignal = NativeProcessExitSignal()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = [
                "-v",
                "-F", configURL.path,
                "chatos-target",
                "printf '__CHATOS_REMOTE_OK__ '; hostname",
            ]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = stdout
            process.standardError = stderrHandle
            var environment = ProcessInfo.processInfo.environment
            environment["SSH_ASKPASS"] = askpassURL.path
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment["DISPLAY"] = environment["DISPLAY"] ?? "chatos:0"
            environment["CHATOS_SSH_PROMPT_LOG"] = promptLogURL.path
            environment["CHATOS_SSH_PASSWORD"] = draft.password ?? ""
            environment["CHATOS_SSH_JUMP_PASSWORD"] = draft.jumpPassword ?? ""
            environment["CHATOS_SSH_JUMP_HOST"] = draft.jumpHost ?? ""
            environment["CHATOS_SSH_JUMP_USER"] = draft.jumpUsername ?? ""
            environment["CHATOS_SSH_VERIFICATION_CODE"] = verificationCode ?? ""
            environment["CHATOS_SSH_VERIFICATION_FILE"] = verificationResponseURL.path
            process.environment = environment
            process.terminationHandler = { terminated in
                exitSignal.complete(exitCode: terminated.terminationStatus)
                activity.signal()
            }

            do {
                try process.run()
            } catch {
                activity.finish()
                try? stderrHandle.close()
                throw NativeRemoteConnectionError(
                    "无法启动本机 SSH：\(error.localizedDescription)"
                )
            }

            sessionStarted = true
            return Session(
                id: UUID(),
                draft: draft,
                process: process,
                stdout: stdout,
                stdoutCapture: stdoutCapture,
                stderrHandle: stderrHandle,
                stderrURL: stderrURL,
                temporaryDirectory: temporaryDirectory,
                promptLogURL: promptLogURL,
                verificationResponseURL: verificationResponseURL,
                activity: activity,
                exitSignal: exitSignal
            )
        }

        private func waitForCompletion(
            sessionID: UUID,
            verificationCodeWasSubmitted: Bool,
            submittedPromptCount: Int?
        ) async throws -> RemoteConnectionTestResult {
            do {
                return try await waitForCompletionUnchecked(
                    sessionID: sessionID,
                    verificationCodeWasSubmitted: verificationCodeWasSubmitted,
                    submittedPromptCount: submittedPromptCount
                )
            } catch is CancellationError {
                await discard(sessionID: sessionID)
                throw CancellationError()
            }
        }

        private func waitForCompletionUnchecked(
            sessionID: UUID,
            verificationCodeWasSubmitted: Bool,
            submittedPromptCount: Int?
        ) async throws -> RemoteConnectionTestResult {
            let deadline = Date().addingTimeInterval(timeout)
            guard let initialSession = sessions[sessionID] else {
                throw NativeRemoteConnectionError("SSH 验证会话已失效，请重新测试连接。")
            }
            let changes = initialSession.activity.changes()
            var iterator = changes.makeAsyncIterator()
            let activity = initialSession.activity
            let timeoutWakeup = Task {
                try? await Task.sleep(for: .seconds(timeout))
                activity.signal()
            }
            defer { timeoutWakeup.cancel() }
            while let session = sessions[sessionID],
                  session.process.isRunning,
                  Date() < deadline {
                let prompts = Self.readPrompts(from: session.promptLogURL)
                let diagnosticLog = Self.readText(from: session.stderrURL)
                if NativeSSHConnectionTester.diagnosticShowsAuthenticatedTarget(
                    diagnosticLog,
                    draft: session.draft
                ) {
                    await discard(sessionID: sessionID)
                    return RemoteConnectionTestResult(success: true, message: "连接成功")
                }
                if !verificationCodeWasSubmitted,
                   let prompt = NativeSSHConnectionTester.verificationPrompt(from: prompts) {
                    scheduleExpiration(for: sessionID)
                    throw RemoteVerificationChallenge(prompt: prompt)
                }
                if let submittedPromptCount {
                    let verificationPrompts = NativeSSHConnectionTester
                        .verificationPrompts(from: prompts)
                    if verificationPrompts.count > submittedPromptCount,
                       let prompt = verificationPrompts.last {
                        scheduleExpiration(for: sessionID)
                        throw RemoteVerificationChallenge(prompt: prompt)
                    }
                }
                guard await iterator.next() != nil else {
                    try Task.checkCancellation()
                    break
                }
                try Task.checkCancellation()
            }

            guard let session = sessions[sessionID] else {
                throw NativeRemoteConnectionError("SSH 验证会话已失效，请重新测试连接。")
            }
            if session.process.isRunning {
                let prompts = Self.readPrompts(from: session.promptLogURL)
                await discard(sessionID: sessionID)
                if prompts.nonEmptySSHField != nil {
                    throw NativeRemoteConnectionError(
                        "已连接到 SSH 服务器，但认证等待超时。请确认使用最新短信验证码后重试。"
                    )
                }
                throw NativeRemoteConnectionError("SSH 连接超时，请检查主机地址、端口和网络。")
            }

            // stdout is continuously drained while SSH is running so a noisy or
            // misconfigured remote shell cannot fill the pipe and turn a valid
            // connection into an apparent timeout. Once the process has exited,
            // at most one pipe-sized tail can remain.
            session.stdout.fileHandleForReading.readabilityHandler = nil
            session.stdoutCapture.append(
                session.stdout.fileHandleForReading.readDataToEndOfFile()
            )
            let output = String(decoding: session.stdoutCapture.snapshot.data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let errorOutput = Self.readText(from: session.stderrURL)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let prompts = Self.readPrompts(from: session.promptLogURL)
            let terminationStatus = session.process.terminationStatus
            if NativeSSHConnectionTester.diagnosticShowsAuthenticatedTarget(
                errorOutput,
                draft: session.draft
            ) {
                await discard(sessionID: sessionID, terminateIfRunning: false)
                return RemoteConnectionTestResult(success: true, message: "连接成功")
            }
            await discard(sessionID: sessionID, terminateIfRunning: false)

            guard terminationStatus == 0, output.contains("__CHATOS_REMOTE_OK__") else {
                if !verificationCodeWasSubmitted,
                   let prompt = NativeSSHConnectionTester.verificationPrompt(from: prompts) {
                    throw RemoteVerificationChallenge(prompt: prompt)
                }
                throw NativeRemoteConnectionError(
                    NativeSSHConnectionTester.userFacingFailure(
                        stderr: errorOutput,
                        prompts: prompts
                    )
                )
            }

            return RemoteConnectionTestResult(success: true, message: "连接成功")
        }

        private static func readPrompts(from url: URL) -> String {
            NativeSSHConnectionTester.readBoundedText(
                from: url,
                maxBytes: NativeSSHConnectionTester.promptLogByteLimit
            )
        }

        private static func readText(from url: URL) -> String {
            NativeSSHConnectionTester.readBoundedText(
                from: url,
                maxBytes: NativeSSHConnectionTester.diagnosticLogByteLimit
            )
        }

        private func discardSessions(matching draft: RemoteConnectionDraft) async {
            let matchingIDs = sessions.values
                .filter { $0.draft == draft }
                .map(\.id)
            for id in matchingIDs {
                await discard(sessionID: id)
            }
        }

        private func discard(sessionID: UUID, terminateIfRunning: Bool = true) async {
            guard let session = sessions.removeValue(forKey: sessionID) else { return }
            session.activity.finish()
            if terminateIfRunning, session.process.isRunning {
                _ = Darwin.kill(session.process.processIdentifier, SIGTERM)
                if await session.exitSignal.waitAsync(timeout: 0.75) == nil {
                    _ = Darwin.kill(session.process.processIdentifier, SIGKILL)
                    _ = await session.exitSignal.waitAsync(timeout: 2)
                }
            }
            session.process.terminationHandler = nil
            try? session.stderrHandle.close()
            try? session.stdout.fileHandleForReading.close()
            try? FileManager.default.removeItem(at: session.temporaryDirectory)
        }

        private func scheduleExpiration(for sessionID: UUID) {
            Task { [weak self] in
                try? await Task.sleep(
                    for: .seconds(NativeSSHConnectionTester.interactiveVerificationTimeoutSeconds)
                )
                await self?.discard(sessionID: sessionID)
            }
        }
    }

    private static func verificationPrompts(from prompts: String) -> [String] {
        prompts
            .split(whereSeparator: \Character.isNewline)
            .map(String.init)
            .filter { prompt in
                let value = prompt.lowercased()
                return value.contains("verification")
                    || value.contains("one-time")
                    || value.contains("otp")
                    || value.contains("mfa")
                    || value.contains("2fa")
                    || value.contains("sms")
                    || value.contains("token")
                    || value.contains("code")
                    || value.contains("验证码")
            }
    }

    private static func verificationPrompt(from prompts: String) -> String? {
        verificationPrompts(from: prompts).first
    }

    private static func userFacingFailure(stderr: String, prompts: String) -> String {
        let source = stderr.nonEmptySSHField ?? prompts.nonEmptySSHField ?? "SSH 连接失败。"
        let lowercased = source.lowercased()
        if lowercased.contains("host key verification failed") {
            return "主机密钥校验失败。请确认服务器密钥，或选择“首次连接时接受新密钥”。"
        }
        if lowercased.contains("permission denied") {
            return "SSH 认证失败，请检查用户名和本机保存的密码或私钥。"
        }
        if lowercased.contains("connection refused") {
            return "远端服务器拒绝连接，请检查 SSH 端口和服务状态。"
        }
        if lowercased.contains("no route to host") || lowercased.contains("operation timed out") {
            return "无法访问远端主机，请检查网络、地址和防火墙。"
        }
        return source
    }

    static let askpassScript = """
    #!/bin/sh
    prompt="$1"
    if [ -n "$CHATOS_SSH_PROMPT_LOG" ]; then
      printf '%s\\n' "$prompt" >> "$CHATOS_SSH_PROMPT_LOG"
    fi
    lower="$(printf '%s' "$prompt" | tr '[:upper:]' '[:lower:]')"
    case "$lower" in
      *verification*|*one-time*|*otp*|*mfa*|*2fa*|*sms*|*token*|*code*|*验证码*)
        if [ -n "$CHATOS_SSH_VERIFICATION_CODE" ]; then
          printf '%s\\n' "$CHATOS_SSH_VERIFICATION_CODE"
          exit 0
        fi
        if [ -z "$CHATOS_SSH_VERIFICATION_FILE" ]; then
          printf '\\n'
          exit 0
        fi
        chatos_wait_count=0
        while [ "$chatos_wait_count" -lt 1200 ]; do
          if ! kill -0 "$PPID" 2>/dev/null; then
            exit 1
          fi
          if [ -s "$CHATOS_SSH_VERIFICATION_FILE" ]; then
            IFS= read -r chatos_verification_code < "$CHATOS_SSH_VERIFICATION_FILE"
            rm -f "$CHATOS_SSH_VERIFICATION_FILE"
            printf '%s\\n' "$chatos_verification_code"
            exit 0
          fi
          sleep 0.25
          chatos_wait_count=$((chatos_wait_count + 1))
        done
        printf '\\n'
        ;;
      *)
        if [ -n "$CHATOS_SSH_JUMP_HOST" ]; then
          case "$prompt" in
            *"$CHATOS_SSH_JUMP_HOST"*|*"$CHATOS_SSH_JUMP_USER"*)
              printf '%s\\n' "$CHATOS_SSH_JUMP_PASSWORD"
              exit 0
              ;;
          esac
        fi
        printf '%s\\n' "$CHATOS_SSH_PASSWORD"
        ;;
    esac
    """
}

private final class NativeSSHSessionActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var sources: [DispatchSourceFileSystemObject] = []
    private var finished = false

    init(fileURLs: [URL]) throws {
        for url in fileURLs {
            let handle = try FileHandle(forReadingFrom: url)
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: handle.fileDescriptor,
                eventMask: [.write, .extend, .delete, .rename],
                queue: .global(qos: .utility)
            )
            source.setEventHandler { [weak self] in
                self?.signal()
            }
            source.setCancelHandler {
                try? handle.close()
            }
            sources.append(source)
            source.resume()
        }
    }

    func changes() -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            lock.lock()
            if finished {
                lock.unlock()
                continuation.finish()
                return
            }
            continuations[id] = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                self?.remove(id: id)
            }
        }
    }

    func signal() {
        lock.lock()
        let current = Array(continuations.values)
        lock.unlock()
        for continuation in current {
            continuation.yield()
        }
    }

    func finish() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let currentContinuations = Array(continuations.values)
        let currentSources = sources
        continuations.removeAll()
        sources.removeAll()
        lock.unlock()
        currentContinuations.forEach { $0.finish() }
        currentSources.forEach { $0.cancel() }
    }

    private func remove(id: UUID) {
        lock.lock()
        continuations.removeValue(forKey: id)
        lock.unlock()
    }
}

struct NativeRemoteConnectionError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

extension String {
    var nonEmptySSHField: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
