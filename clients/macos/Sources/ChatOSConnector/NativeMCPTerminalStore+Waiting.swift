import ChatOSCore
import Foundation

extension NativeMCPTerminalStore {
    func processWait(
        id: String,
        projectRoot: URL,
        timeoutMilliseconds: Int,
        allowsTaskInspection: Bool
    ) async throws -> NativeJSONValue {
        let process = try requireProcess(id: id, projectRoot: projectRoot)
        let started = Date()
        let result: NativeTaskProcessWaitResult
        if allowsTaskInspection {
            result = try await waitForTaskProcess(process, timeoutMilliseconds: timeoutMilliseconds)
        } else {
            result = try await waitForExit(id: id, timeoutMilliseconds: timeoutMilliseconds)
                ? .timeout : .exited
        }
        let timedOut = result == .timeout
        let isInspection = result == .checkpoint || result == .inspectionRequested
        let output = combinedOutput(process, kinds: ["stdout", "stderr"], maximum: isInspection ? 4_096 : nil)
        if allowsTaskInspection { process.inspectedOutputOffset = process.outputOffset }
        let waited = Int(Date().timeIntervalSince(started) * 1_000)
        var response: [String: NativeJSONValue] = [
            "terminal_id": .string(id),
            "process_id": .string(id),
            "terminal_name": .string(terminalName(process)),
            "status": .string(process.status),
            "wait_status": .string(result.rawValue),
            "busy": .bool(process.status != "exited"),
            "exited": .bool(process.status == "exited"),
            "completed": .bool(result == .exited),
            "timed_out": .bool(timedOut),
            "finished_by": .string(result == .exited ? "exit" : result.rawValue),
            "success": process.exitCode.map { .bool($0 == 0) } ?? .null,
            "exit_code": process.exitCode.map { .number(Double($0)) } ?? .null,
            "timeout_ms": .number(Double(timeoutMilliseconds)),
            "waited_ms": .number(Double(waited)),
            "output": .string(output.text),
            "output_preview": .string(output.text),
            "output_chars": .number(Double(output.characters)),
            "truncated": .bool(output.truncated),
        ]
        response["connection_results"] = process.connectionResults?.snapshot
        if allowsTaskInspection {
            response["purpose"] = process.purpose.map(NativeJSONValue.string) ?? .null
            response["started_at"] = .string(process.startedAt)
            response["last_output_at"] = process.lastOutputAt.map {
                .string(ISO8601DateFormatter().string(from: $0))
            } ?? .null
            response["next_offset"] = .number(Double(process.nextLogOffset))
        }
        return .object(response)
    }

    private func waitForTaskProcess(
        _ process: ManagedTerminalProcess,
        timeoutMilliseconds: Int
    ) async throws -> NativeTaskProcessWaitResult {
        guard process.status != "exited" else { return .exited }
        let id = UUID()
        let updates = AsyncStream<NativeTaskProcessWaitResult>.makeStream(bufferingPolicy: .bufferingNewest(1))
        process.taskWaiters[id] = updates.continuation
        defer {
            process.taskWaiters.removeValue(forKey: id)
            updates.continuation.finish()
        }
        let result = await withTaskGroup(of: NativeTaskProcessWaitResult.self) { group in
            group.addTask {
                for await update in updates.stream { return update }
                return .interrupted
            }
            group.addTask {
                do {
                    try await Task.sleep(for: .milliseconds(timeoutMilliseconds))
                    return .timeout
                } catch {
                    return .interrupted
                }
            }
            group.addTask { await self.waitForTaskReview(process) }
            let first = await group.next() ?? .interrupted
            group.cancelAll()
            return first
        }
        try Task.checkCancellation()
        if process.status == "exited" { return .exited }
        return result
    }

    private func waitForTaskReview(_ process: ManagedTerminalProcess) async -> NativeTaskProcessWaitResult {
        while !Task.isCancelled {
            if process.status == "exited" { return .exited }
            flushPendingOutput(kind: "stdout", id: process.id)
            flushPendingOutput(kind: "stderr", id: process.id)
            let timeWithoutOutput = process.lastOutputInstant.duration(to: .now)
            let alreadyInspected = process.inspectedOutputOffset == process.outputOffset
            if !alreadyInspected, timeWithoutOutput >= taskReviewInterval {
                process.inspectedOutputOffset = process.outputOffset
                return .checkpoint
            }
            let delay = alreadyInspected ? taskReviewInterval : taskReviewInterval - timeWithoutOutput
            do {
                try await Task.sleep(for: delay)
            } catch {
                return .interrupted
            }
        }
        return .interrupted
    }

    func requestTaskInspection(runID: String, terminalID: String) -> Bool {
        guard let process = processes[terminalID], process.ownerRunID == runID,
              process.status != "exited", !process.taskWaiters.isEmpty else { return false }
        for waiter in process.taskWaiters.values { waiter.yield(.inspectionRequested) }
        return true
    }

    func taskActivities(runIDs: Set<String>) -> [String: MessageTaskRunActivity] {
        var byRun: [String: ManagedTerminalProcess] = [:]
        for process in processes.values where !process.taskWaiters.isEmpty {
            guard process.status != "exited", let runID = process.ownerRunID, runIDs.contains(runID),
                  byRun[runID].map({ $0.sequence < process.sequence }) ?? true else { continue }
            byRun[runID] = process
        }
        return byRun.mapValues { process in
            MessageTaskRunActivity(
                kind: .waitingTool,
                operation: "process_wait",
                detail: process.purpose,
                startedAt: process.startedDate,
                terminal: .init(
                    id: process.id,
                    isRunning: process.process.isRunning,
                    lastOutputAt: process.lastOutputAt,
                    canRequestInspection: true
                )
            )
        }
    }
}
