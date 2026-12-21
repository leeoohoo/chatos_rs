import ChatOSAgentRuntime
import ChatOSCodeReadWorkerClient
import ChatOSCore
import CryptoKit
import Foundation
import SQLite3

public struct ProjectAgentArtifactWriteJob: Sendable, Equatable {
    public let attachmentID: String
    public let roomID: String
    public let attempt: Int
    public let request: AgentArtifactWriteRequest

    public init(
        attachmentID: String,
        roomID: String,
        attempt: Int,
        request: AgentArtifactWriteRequest
    ) {
        self.attachmentID = attachmentID
        self.roomID = roomID
        self.attempt = attempt
        self.request = request
    }
}

/// Account- and project-scoped local authority for Agent rooms. The transcript and delivery
/// queue remain usable without the network, Memory Engine, Plugin Management or Codex CLI.
public actor SQLiteAgentGroupChatStore: AgentGroupChatStore, LocalAgentGroupChatRunStoring {
    nonisolated(unsafe) var database: OpaquePointer?
    var voiceTaskRoutes: [String: VoiceTaskRoute] = [:]
    let attachmentsRootURL: URL
    let agentArtifactStore: (any AgentArtifactServing)?
    let codeReadWorker: any CodeReadWorkerExecuting
#if DEBUG
    var debugPreparedStatementCount = 0
#endif

    public init(
        databaseURL: URL,
        agentArtifactStore: (any AgentArtifactServing)? = nil,
        codeReadWorker: any CodeReadWorkerExecuting = CodeReadWorkerProcessClient.shared
    ) throws {
        attachmentsRootURL = databaseURL.deletingLastPathComponent()
            .appendingPathComponent("AgentGroupChatAttachments", isDirectory: true)
        self.agentArtifactStore = agentArtifactStore
        self.codeReadWorker = codeReadWorker
        database = try AgentGroupChatDatabase.open(at: databaseURL)
    }

    deinit { AgentGroupChatDatabase.close(database) }

#if DEBUG
    /// Test-only counter for repeatable Store baselines. Release builds do not carry the counter.
    func preparedStatementCountForTesting() -> Int {
        debugPreparedStatementCount
    }
#endif

    /// On-demand SQLite metric; unlike statement instrumentation, this adds no per-query work.
    func totalDatabaseChangesForTesting() -> Int64 {
        Int64(sqlite3_total_changes(database))
    }

    /// Creates a Run-scoped staging directory beneath the existing protected attachment root.
    /// The opaque directory name is never exposed to the model and is removed with the Run vault.
    public func createAgentDocumentDraftDirectory() throws -> URL {
        let draftsRoot = attachmentsRootURL.appendingPathComponent(".drafts", isDirectory: true)
        try FileManager.default.createDirectory(
            at: draftsRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let directory = draftsRoot.appendingPathComponent(
            UUID().uuidString.lowercased(),
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        return directory
    }

}
