import ChatOSAgentRuntime
import ChatOSAgentWorkerProtocol
import Darwin
import Dispatch
import Foundation

private actor WorkerPause {
    private(set) var requested = false
    func request() { requested = true }
}

private enum WorkerExit: Int32 {
    case usage = 64
    case protocolFailure = 65
    case parentExited = 70
    case ioFailure = 74
}

private struct WorkerTransportError: LocalizedError {
    let detail: String
    var errorDescription: String? { detail }
}

private func readLine(descriptor: Int32) throws -> Data {
    var result = Data()
    var byte: UInt8 = 0
    while result.count <= ChatOSAgentWorkerProtocol.maximumInlineBytes {
        let count = Darwin.read(descriptor, &byte, 1)
        if count == 1 {
            if byte == 0x0A { return result }
            result.append(byte)
        } else if count < 0, errno == EINTR {
            continue
        } else if count == 0 {
            throw WorkerTransportError(detail: "Agent worker input closed unexpectedly.")
        } else {
            throw WorkerTransportError(detail: "Agent worker input could not be read.")
        }
    }
    throw WorkerTransportError(detail: "Agent worker message exceeded the inline limit.")
}

private func writeAll(_ data: Data, descriptor: Int32) throws {
    try data.withUnsafeBytes { rawBuffer in
        guard let baseAddress = rawBuffer.baseAddress else { return }
        var offset = 0
        while offset < rawBuffer.count {
            let count = Darwin.write(
                descriptor,
                baseAddress.advanced(by: offset),
                rawBuffer.count - offset
            )
            if count > 0 {
                offset += count
            } else if count < 0, errno == EINTR {
                continue
            } else {
                throw WorkerTransportError(detail: "Agent worker output could not be written.")
            }
        }
    }
}

private actor AgentWorkerPeer {
    /// stdin/stdout are synchronous pipes. Keep their blocking syscalls off this Worker's Swift
    /// cooperative executor so model streaming, timeout handling and parent-death cleanup retain
    /// executor capacity while the peer is waiting for its parent.
    private static let blockingIOQueue = DispatchQueue(
        label: "com.chatos.agent-worker.peer-io",
        qos: .userInitiated,
        attributes: .concurrent
    )

    func send(_ message: AgentWorkerMessage) async throws {
        let data = try AgentWorkerWireCodec.encodeLine(message)
        try await withCheckedThrowingContinuation { continuation in
            Self.blockingIOQueue.async {
                do {
                    try writeAll(data, descriptor: STDOUT_FILENO)
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // Only one reader may touch stdin. An interrupt must be consumed even while
    // the provider is silent and no callback is waiting for a response.
    private var listening = false
    private var queued: [AgentWorkerMessage] = []
    private var waiting: CheckedContinuation<AgentWorkerMessage, Error>?
    private var closed = false

    func listen(runID: UUID, control: AgentReplyControl) {
        listening = true
        Task {
            do {
                while true {
                    let message = try await readNext()
                    if case let .interruptReply(id) = message {
                        guard id == runID else { throw AgentRuntimeError.invalidResponse }
                        control.interrupt()
                    } else if let continuation = waiting {
                        waiting = nil
                        continuation.resume(returning: message)
                    } else {
                        guard queued.count < 1024 else { throw AgentRuntimeError.invalidResponse }
                        queued.append(message)
                    }
                }
            } catch {
                closed = true
                waiting?.resume(throwing: error)
                waiting = nil
                control.interrupt()
            }
        }
    }

    func receive() async throws -> AgentWorkerMessage {
        guard listening else { return try await readNext() }
        if !queued.isEmpty { return queued.removeFirst() }
        guard waiting == nil, !closed else { throw AgentRuntimeError.invalidResponse }
        return try await withCheckedThrowingContinuation { waiting = $0 }
    }

    private func readNext() async throws -> AgentWorkerMessage {
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            Self.blockingIOQueue.async {
                do {
                    continuation.resume(returning: try readLine(descriptor: STDIN_FILENO))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        return try AgentWorkerWireCodec.decode(data)
    }
}

private struct WorkerProxyModel: AgentModelClient {
    let peer: AgentWorkerPeer
    let serverSideCompaction: Bool
    let capabilitySnapshot: AgentModelCapabilitySnapshot?

    var usesServerSideCompaction: Bool { serverSideCompaction }
    var memoryCapabilitySnapshot: AgentModelCapabilitySnapshot? { capabilitySnapshot }

    func complete(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval
    ) async throws -> AgentMessage {
        try await stream(messages: messages, tools: tools, timeout: timeout) { _ in }
    }

    func stream(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval,
        onEvent: @escaping @Sendable (AgentModelStreamEvent) async -> Void
    ) async throws -> AgentMessage {
        let request = AgentWorkerModelRequest(
            id: UUID(),
            messages: messages,
            tools: tools,
            timeout: timeout
        )
        try await peer.send(.modelRequest(request))
        while true {
            switch try await peer.receive() {
            case let .modelEvent(event) where event.requestID == request.id:
                await onEvent(event.event)
            case let .modelResponse(response) where response.requestID == request.id:
                if let failure = response.failure {
                    throw AgentRemoteCallbackError(
                        detail: failure.detail,
                        transient: failure.transient,
                        retryAfterSeconds: failure.retryAfterSeconds
                    )
                }
                guard let message = response.message else {
                    throw AgentRuntimeError.invalidResponse
                }
                return message
            default:
                throw AgentRuntimeError.invalidResponse
            }
        }
    }
}

/// Runs provider networking and response parsing in this Run's process. The parent only answers a
/// narrow authorization challenge before and after each provider call, so an account switch can
/// invalidate the result without moving credentials back into App-owned parsing code.
private struct WorkerDirectModel: AgentModelClient {
    let peer: AgentWorkerPeer
    let model: any AgentModelClient
    let capabilitySnapshot: AgentModelCapabilitySnapshot?

    var usesServerSideCompaction: Bool { model.usesServerSideCompaction }
    var usesRuntimeCompaction: Bool { model.usesRuntimeCompaction }
    var memoryCapabilitySnapshot: AgentModelCapabilitySnapshot? { capabilitySnapshot }

    func complete(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval
    ) async throws -> AgentMessage {
        try await authorize()
        let message = try await model.complete(
            messages: messages,
            tools: tools,
            timeout: timeout
        )
        try await authorize()
        return message
    }

    func stream(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval,
        onEvent: @escaping @Sendable (AgentModelStreamEvent) async -> Void
    ) async throws -> AgentMessage {
        try await authorize()
        let message = try await model.stream(
            messages: messages,
            tools: tools,
            timeout: timeout,
            onEvent: onEvent
        )
        try await authorize()
        return message
    }

    private func authorize() async throws {
        let request = AgentWorkerModelAuthorizationRequest(id: UUID())
        try await peer.send(.modelAuthorizationRequest(request))
        guard case let .modelAuthorizationResponse(response) = try await peer.receive(),
              response.requestID == request.id else {
            throw AgentRuntimeError.invalidResponse
        }
        if let failure = response.failure {
            throw AgentRemoteCallbackError(
                detail: failure.detail,
                transient: failure.transient
            )
        }
    }
}

private struct WorkerProxyContextProvider: AgentContextProviding {
    let scope: AgentMemoryScope
    let peer: AgentWorkerPeer
    let liveContextTools: [String]

    func liveContext(beforeModel: Bool) async throws -> AgentLiveContext? {
        let id = UUID()
        try await peer.send(.liveContextRequest(id, beforeModel: beforeModel))
        guard case let .liveContextResponse(requestID, observation) = try await peer.receive(),
              requestID == id else { throw AgentRuntimeError.invalidResponse }
        return observation
    }

    func prepare(
        checkpoint initial: AgentRunCheckpoint,
        tools: [AgentToolDefinition],
        modelCapability: AgentModelCapabilitySnapshot,
        deadline: Date,
        synchronizeOnly: Bool,
        shouldPause: @escaping @Sendable () async -> Bool,
        record: @escaping AgentRuntime.Recorder
    ) async throws -> AgentPreparedContext {
        if await shouldPause() { throw CancellationError() }
        let request = AgentWorkerContextRequest(
            id: UUID(),
            checkpoint: initial,
            tools: tools,
            modelCapability: modelCapability,
            deadline: deadline,
            synchronizeOnly: synchronizeOnly
        )
        try await peer.send(.contextRequest(request))
        guard case let .contextResponse(response) = try await peer.receive(),
              response.requestID == request.id else {
            throw AgentRuntimeError.invalidResponse
        }
        if let contextFailure = response.contextFailure {
            throw AgentContextPreparationFailure(
                checkpoint: contextFailure.checkpoint,
                reason: contextFailure.reason,
                cancelled: contextFailure.cancelled
            )
        }
        if let failure = response.failure {
            throw AgentRemoteCallbackError(
                detail: failure.detail,
                transient: failure.transient
            )
        }
        guard let prepared = response.prepared else {
            throw AgentRuntimeError.invalidResponse
        }
        return prepared
    }
}

private func terminate(_ value: WorkerExit) -> Never {
    Darwin._exit(value.rawValue)
}

guard CommandLine.arguments.count == 3,
      CommandLine.arguments[1] == "--parent-pid",
      let parentProcessID = Int32(CommandLine.arguments[2]),
      parentProcessID > 1,
      getppid() == parentProcessID else {
    terminate(.usage)
}

_ = signal(SIGPIPE, SIG_IGN)
let parentMonitor = DispatchSource.makeProcessSource(
    identifier: parentProcessID,
    eventMask: .exit,
    queue: DispatchQueue.global(qos: .userInitiated)
)
parentMonitor.setEventHandler { terminate(.parentExited) }
parentMonitor.resume()
guard kill(parentProcessID, 0) == 0 || errno == EPERM else {
    terminate(.parentExited)
}

private let peer = AgentWorkerPeer()
do {
    guard case let .hello(hello) = try await peer.receive(),
          hello.parentProcessID == parentProcessID,
          hello.protocolMinVersion <= ChatOSAgentWorkerProtocol.maximumVersion,
          hello.protocolMaxVersion >= ChatOSAgentWorkerProtocol.minimumVersion else {
        terminate(.protocolFailure)
    }
    let workerInstanceID = UUID()
    try await peer.send(.helloResponse(.init(
        selectedProtocolVersion: min(hello.protocolMaxVersion, ChatOSAgentWorkerProtocol.maximumVersion),
        workerInstanceID: workerInstanceID,
        runID: hello.runID,
        nonce: hello.nonce
    )))

    guard case let .start(start) = try await peer.receive(),
          start.checkpoint.id == hello.runID,
          start.checkpoint.scope == start.scope,
          !start.hasContextProvider || start.modelCapabilitySnapshot != nil else {
        terminate(.protocolFailure)
    }
    let model: any AgentModelClient
    if let configuration = start.modelTransportConfiguration {
        guard configuration.usesServerSideCompaction
                == start.modelUsesServerSideCompaction else {
            terminate(.protocolFailure)
        }
        model = WorkerDirectModel(
            peer: peer,
            model: try configuration.makeModelClient(),
            capabilitySnapshot: start.modelCapabilitySnapshot
        )
    } else {
        model = WorkerProxyModel(
            peer: peer,
            serverSideCompaction: start.modelUsesServerSideCompaction,
            capabilitySnapshot: start.modelCapabilitySnapshot
        )
    }
    let contextProvider: (any AgentContextProviding)? = if start.hasContextProvider {
        start.checkpoint.memory.map { WorkerProxyContextProvider(scope: $0.scope, peer: peer, liveContextTools: start.liveContextTools ?? []) }
    } else {
        nil
    }
    guard start.hasContextProvider == (contextProvider != nil) else {
        terminate(.protocolFailure)
    }

    let pause = WorkerPause()
    let control = start.interruptible == true ? AgentReplyControl(proxyInWorker: start.modelTransportConfiguration == nil) : nil
    if let control { await peer.listen(runID: hello.runID, control: control) }
    let final = try await AgentReplyControl.$current.withValue(control) {
        try await AgentRuntime().run(
            checkpoint: start.checkpoint,
            scope: start.scope,
            policy: start.policy,
            model: model,
            tools: start.tools,
            execute: { call in
                let request = AgentWorkerToolRequest(id: UUID(), call: call)
                try await peer.send(.toolRequest(request))
                guard case let .toolResponse(response) = try await peer.receive(),
                      response.requestID == request.id else {
                    throw AgentRuntimeError.invalidResponse
                }
                if let failure = response.failure {
                    throw AgentRemoteCallbackError(
                        detail: failure.detail,
                        transient: failure.transient
                    )
                }
                guard let outcome = response.outcome else { throw AgentRuntimeError.invalidResponse }
                return outcome
            },
            completionCheck: {
                let request = AgentWorkerCompletionRequest(id: UUID())
                try await peer.send(.completionRequest(request))
                guard case let .completionResponse(response) = try await peer.receive(),
                      response.requestID == request.id else {
                    throw AgentRuntimeError.invalidResponse
                }
                if let failure = response.failure {
                    throw AgentRemoteCallbackError(
                        detail: failure.detail,
                        transient: failure.transient
                    )
                }
                return response.result
            },
            incompletionReminder: {
                let request = AgentWorkerIncompletionReminderRequest(id: UUID())
                try await peer.send(.incompletionReminderRequest(request))
                guard case let .incompletionReminderResponse(response) = try await peer.receive(),
                      response.requestID == request.id else {
                    throw AgentRuntimeError.invalidResponse
                }
                if let failure = response.failure {
                    throw AgentRemoteCallbackError(
                        detail: failure.detail,
                        transient: failure.transient
                    )
                }
                return response.reminder
            },
            contextProvider: contextProvider,
            shouldPause: { await pause.requested },
            record: { checkpoint, event in
                let request = AgentWorkerRecordRequest(
                    id: UUID(),
                    checkpoint: checkpoint,
                    event: event
                )
                try await peer.send(.recordRequest(request))
                guard case let .recordResponse(response) = try await peer.receive(),
                      response.requestID == request.id else {
                    throw AgentRuntimeError.invalidResponse
                }
                if response.pause == true { await pause.request() }
                if let failure = response.failure {
                    throw AgentRemoteCallbackError(
                        detail: failure.detail,
                        transient: failure.transient
                    )
                }
            }
        )
    }
    var finished = AgentWorkerFinished(checkpoint: final)
    if let control, control.isInterrupted { finished.draft = control.draft }
    try await peer.send(.finished(finished))
    parentMonitor.cancel()
    Darwin._exit(EXIT_SUCCESS)
} catch is CancellationError {
    parentMonitor.cancel()
    terminate(.parentExited)
} catch {
    try? await peer.send(.failed(.init(detail: error.localizedDescription)))
    parentMonitor.cancel()
    terminate(.ioFailure)
}
