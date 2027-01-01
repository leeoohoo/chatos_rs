import ChatOSCore
import CryptoKit
import Foundation

/// Only stable codes and redacted messages may cross the tool ledger boundary.
enum NativeRemoteFailure: String, LocalizedError, Sendable {
    case notFound = "remote_not_found"
    case denied = "permission_denied"
    case timeout = "remote_timeout"
    case unavailable = "connection_failed"
    case launchFailed = "ssh_not_started"
    case readInterrupted = "remote_read_interrupted"
    case verification = "verification_required"
    case invalidArgument = "invalid_remote_argument"
    case invalidTarget = "invalid_target_type"
    case exists = "already_exists"
    case outputLimit = "too_large"
    case invalidResponse = "invalid_remote_response"
    case checksum = "checksum_mismatch"
    case missingDependency = "missing_remote_utility"
    case localStorage = "private_storage_unavailable"
    case jobMissing = "job_unavailable"
    case busy = "transfer_busy"
    case failed = "remote_operation_failed"
    case uncertain = "result_unknown"

    var errorDescription: String? {
        switch self {
        case .notFound: "远程文件或目录不存在。"
        case .denied: "没有访问权限。"
        case .timeout: "远程操作超时。"
        case .unavailable: "SSH 连接失败或已中断。"
        case .launchFailed: "本机 SSH 未启动，命令未执行。"
        case .readInterrupted: "远程读取中断，未取得完整结果。"
        case .verification: "请在远程连接窗口完成身份验证。"
        case .invalidArgument: "远程操作参数无效。"
        case .invalidTarget: "目标必须是普通文件，不能是目录或符号链接。"
        case .exists: "目标已存在，未覆盖。"
        case .outputLimit: "文件或输出超过本次操作的大小限制。"
        case .invalidResponse: "远端返回了不完整或无效的结果。"
        case .checksum: "文件校验失败，请确认源文件没有改变。"
        case .missingDependency: "远端缺少所需的命令行工具。"
        case .localStorage: "本机隔离存储不可用或空间不足。"
        case .jobMissing: "当前任务中没有可用的传输或文件。"
        case .busy: "已有传输正在运行或已达到隔离存储配额。"
        case .failed: "远程操作失败。"
        case .uncertain: "执行结果未确认，请先核对状态，避免重复执行。"
        }
    }

    static func readError(_ result: CapturedProcessResult) -> Self {
        if result.timedOut { return .timeout }
        switch result.exitCode {
        case 66: return .notFound
        case 72: return .invalidTarget
        case 67: return .outputLimit
        case 77: return .denied
        case 127: return .missingDependency
        case 255: return .unavailable
        default: return .failed
        }
    }

    /// Intrinsically read-only operations cannot leave an unconfirmed write.
    /// Never infer this from a shell command or a user-supplied flag.
    var forRead: Self { self == .uncertain ? .readInterrupted : self }

    /// Only the launcher can establish that no command was sent.
    static func commandFailure(_ error: Error) -> Self {
        classify(error) == .launchFailed ? .launchFailed : .uncertain
    }

    static func classify(_ error: Error) -> Self {
        if let failure = error as? Self { return failure }
        if error is RemoteVerificationChallenge { return .verification }
        if let error = error as? NativeRemoteConnectionError { return error.failure }
        if let mutation = error as? RemoteFileMutationFailure {
            return mutation.requiresReconciliation ? .uncertain : .failed
        }
        guard let ssh = error as? NativeOpenSSHError else { return .failed }
        switch ssh {
        case .fileTooLarge: return .outputLimit
        case .localFileExists, .remoteFileExists: return .exists
        case .localFileUnavailable: return .notFound
        case .launchFailed: return .launchFailed
        case .localFileCommitUncertain: return .uncertain
        default: return .failed
        }
    }
}

extension NativeOpenSSHClient {
    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    static func fileDigest(_ url: URL, controller: NativeProcessController) throws -> String {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var hash = SHA256()
        while let bytes = try input.read(upToCount: 256 * 1024), !bytes.isEmpty {
            try controller.throwIfCancelled()
            hash.update(data: bytes)
        }
        return hex(hash.finalize())
    }

    static let digestFunction = """
    digest() {
      if command -v sha256sum >/dev/null 2>&1; then sha256sum
      elif command -v shasum >/dev/null 2>&1; then shasum -a 256
      else return 127; fi
    }
    """

    /// Both upload routes commit the verified temporary file with the same rules.
    static func uploadCommitScript(overwrite: Bool, sha256: String) -> String {
        let commit = overwrite ? """
        if [ -f "$target" ]; then
          mode=$(stat -c '%a' -- "$target" 2>/dev/null || stat -f '%Lp' "$target") || exit 77
          chmod "$mode" "$tmp" || exit 77
        fi
        if mv --version >/dev/null 2>&1; then mv -fT -- "$tmp" "$target"
        else mv -fh -- "$tmp" "$target"; fi
        """ : """
        [ ! -e "$target" ] || exit 73
        if ln --version >/dev/null 2>&1; then ln -T -- "$tmp" "$target"
        else ln -h -- "$tmp" "$target"; fi || {
          [ ! -e "$target" ] && [ ! -L "$target" ] || exit 73
          exit 77
        }
        rm -f -- "$tmp"
        """
        return """
        [ -f "$tmp" ] && [ ! -L "$tmp" ] || exit 72
        \(digestFunction)
        actual=$(digest < "$tmp") || exit $?
        [ "${actual%% *}" = \(shellQuote(sha256)) ] || exit 65
        [ ! -L "$target" ] && { [ ! -e "$target" ] || [ -f "$target" ]; } || exit 72
        \(commit)
        [ -f "$target" ] && [ ! -L "$target" ] || exit 74
        """
    }

    static func checkCommitStatus(_ result: CapturedProcessResult, path: String) throws {
        guard !result.timedOut else { throw RemoteFileMutationFailure.reconciliationRequired("上传确认超时") }
        switch result.exitCode {
        case 65: throw NativeRemoteFailure.checksum
        case 72: throw NativeRemoteFailure.invalidTarget
        case 73: throw NativeOpenSSHError.remoteFileExists(path)
        case 77: throw NativeRemoteFailure.denied
        case 127: throw NativeRemoteFailure.missingDependency
        default: break // Unexpected exits after a possible commit need reconciliation.
        }
    }
}
