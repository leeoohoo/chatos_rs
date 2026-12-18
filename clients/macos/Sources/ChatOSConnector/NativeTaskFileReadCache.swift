import ChatOSCodeReadWorkerClient
import Foundation

actor NativeTaskFileReadCache {
    private struct Key: Hashable {
        let ownerUserID: String
        let runID: String
        let scope: String
        let root: URL
        let operation: String
        let arguments: String
    }

    private struct Entry {
        let version: String
        let invocationID: String
        let output: [String: NativeJSONValue]
    }

    private var entries: [Key: Entry] = [:]

    func read(
        ownerUserID: String,
        invocation: LocalAgentToolInvocationRecord,
        arguments: [String: NativeJSONValue],
        context: NativeLocalAgentTaskExecutionContext,
        worker: any CodeReadWorkerExecuting
    ) async throws -> NativeJSONValue {
        let rawArguments = NativeJSONValue.object(arguments)
        let key = Key(
            ownerUserID: ownerUserID, runID: invocation.runID, scope: context.workspaceScopeID,
            root: context.executionRootURL, operation: invocation.toolName,
            arguments: rawArguments.canonicalJSONString
        )
        let previous = entries[key]
        var request: [String: NativeJSONValue] = [
            "read_operation": .string(key.operation), "read_arguments": rawArguments,
        ]
        if let previous {
            request["known_version"] = .string(previous.version)
        }
        let result: NativeJSONValue
        do {
            result = try await NativeCodeReadWorkerBridge.execute(
                name: "task_read_file_versioned_v1", arguments: request, projectRoot: key.root,
                requestCWD: nil, defaultToolRoot: nil, client: worker
            )
        } catch CodeReadWorkerProcessClientError.incompatibleProtocol {
            return try await NativeCodeReadWorkerBridge.execute(
                name: key.operation, arguments: arguments, projectRoot: key.root,
                requestCWD: nil, defaultToolRoot: nil, client: worker
            )
        }
        try Task.checkCancellation()
        guard let reply = result.jsonObject else { throw CodeReadWorkerProcessClientError.invalidResponse }
        if case .bool(true)? = reply["unchanged"], let previous {
            var output = previous.output
            output["reused_from_invocation_id"] = .string(previous.invocationID)
            return .object(output)
        }
        guard let version = reply["file_version"]?.jsonString,
              let output = reply["output"]?.jsonObject else {
            throw CodeReadWorkerProcessClientError.invalidResponse
        }
        entries.removeValue(forKey: key)
        if case let .number(size)? = output["size_bytes"], size <= 256 * 1_024 {
            if entries.count >= 32 { entries.removeAll() }
            entries[key] = .init(version: version, invocationID: invocation.invocationID, output: output)
        }
        return .object(output)
    }

    func release(runID: String) {
        entries = entries.filter { $0.key.runID != runID }
    }

    func reset() {
        entries.removeAll()
    }
}
