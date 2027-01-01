import ChatOSCore
import Foundation

/// Limit lease renewal for run_command only. Interactive sessions and transfers
/// have their own lifetimes and must not inherit a short command timeout.
struct NativeRemoteCommandDeadline: Sendable {
    static let toolName = NativeLocalAgentPlatformToolCatalog.remoteConnectionToolPrefix + "run_command"
    let duration: Duration
    let sideEffecting: Bool

    static func forInvocation(_ invocation: LocalAgentToolInvocationRecord) -> Self? {
        guard invocation.toolName == toolName else { return nil }
        // Allow the SSH layer to terminate/reap the client and return its real exit status first.
        return Self(duration: .seconds(timeoutSeconds(invocation) + 10), sideEffecting: invocation.sideEffecting)
    }

    static func timeoutSeconds(_ invocation: LocalAgentToolInvocationRecord) -> Int {
        let value: NativeJSONValue?
        if case let .object(arguments) = invocation.arguments, let timeout = arguments["timeout_seconds"] {
            value = NativeJSONValue(local: timeout)
        } else {
            value = nil
        }
        return NativeMCPRemoteConnectionController.commandTimeoutSeconds(value)
    }

    func run(_ execute: @escaping @Sendable () async -> LocalAgentToolOutcome) async -> LocalAgentToolOutcome {
        // A task group would join an unresponsive native call even after cancellation.
        // Only this waiter can commit a result. A late completion is discarded.
        let (results, sender) = AsyncStream<LocalAgentToolOutcome>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let operation = Task {
            guard !Task.isCancelled else { return }
            sender.yield(await execute())
        }
        let timer = Task {
            do { try await Task.sleep(for: duration) } catch { return }
            sender.finish()
        }
        defer {
            timer.cancel()
            operation.cancel()
            sender.finish()
        }
        var iterator = results.makeAsyncIterator()
        if let result = await iterator.next() { return result }
        let detail: LocalAgentJSONValue = .object([
            "tool_name": .string(Self.toolName), "timed_out": .bool(true),
            "success": .bool(false), "error_code": .string("remote_command_result_timeout"),
            "remote_completion": .string("unknown"), "automatic_retry_safe": .bool(false),
            "deadline_seconds": .number(Double(duration.components.seconds)),
        ])
        return sideEffecting
            ? .needsReview(reason: "远程命令未按时返回结果，请核对执行状态后再重试。", detail: detail)
            : .failed(error: "remote_command_result_timeout", detail: detail)
    }
}
