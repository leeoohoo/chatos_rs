import ChatOSCore
import Foundation

public actor NativeLocalAgentRemoteConnectionMetadataService: RemoteConnectionServicing {
    private let client: NativeLocalAgentRemoteConnectionClient?
    private var ownerUserID: String?
    private(set) var cacheScope = UUID()
    private var versions: [String: UInt64] = [:]

    public init(host: (any LocalAgentHostClientServicing)?) {
        client = host.map(NativeLocalAgentRemoteConnectionClient.init(host:))
    }

    public func configure(ownerUserID: String) {
        self.ownerUserID = ownerUserID
        cacheScope = UUID()
        versions.removeAll()
    }

    public func reset() {
        ownerUserID = nil
        cacheScope = UUID()
        versions.removeAll()
    }

    public func scope(for owner: String) throws -> UUID {
        guard owner == ownerUserID else { throw CancellationError() }
        return cacheScope
    }

    private func check(_ context: Context) throws {
        guard context.scope == cacheScope else { throw CancellationError() }
    }

    private func accept(_ record: LocalRemoteConnectionRecord, id: String? = nil, context: Context) throws {
        try check(context)
        guard record.ownerUserID == context.ownerUserID, id == nil || record.connectionID == id else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        versions[record.connectionID] = max(versions[record.connectionID] ?? 0, record.version)
    }

    public func listConnections() async throws -> [RemoteConnection] {
        let context = try requireContext()
        let records = try await context.client.list(ownerUserID: context.ownerUserID)
        try check(context)
        try Task.checkCancellation()
        guard records.allSatisfy({ $0.ownerUserID == context.ownerUserID }) else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        records.forEach { versions[$0.connectionID] = max(versions[$0.connectionID] ?? 0, $0.version) }
        return records.map(Self.domain)
    }

    public func getConnection(id: String) async throws -> RemoteConnection? {
        let context = try requireContext()
        guard let record = try await context.client.get(
            ownerUserID: context.ownerUserID,
            connectionID: id
        ) else { return nil }
        try accept(record, id: id, context: context)
        return Self.domain(record)
    }

    public func createConnection(_ draft: RemoteConnectionDraft) async throws -> RemoteConnection {
        let context = try requireContext()
        let record = try await context.client.create(ownerUserID: context.ownerUserID, draft: draft)
        try accept(record, context: context)
        return Self.domain(record)
    }

    public func updateConnection(
        id: String,
        draft: RemoteConnectionDraft
    ) async throws -> RemoteConnection {
        try await updateConnection(id: id, draft: draft, expectedScope: cacheScope)
    }

    func updateConnection(
        id: String,
        draft: RemoteConnectionDraft,
        expectedScope: UUID
    ) async throws -> RemoteConnection {
        guard expectedScope == cacheScope else { throw CancellationError() }
        let context = try requireContext()
        let version = try await version(id: id, context: context)
        try check(context)
        let record = try await context.client.update(
            ownerUserID: context.ownerUserID,
            connectionID: id,
            expectedVersion: version,
            draft: draft
        )
        try accept(record, id: id, context: context)
        return Self.domain(record)
    }

    public func deleteConnection(id: String) async throws {
        let context = try requireContext()
        try await context.client.delete(
            ownerUserID: context.ownerUserID,
            connectionID: id,
            expectedVersion: try await version(id: id, context: context)
        )
        try check(context)
        versions[id] = nil
    }

    public func testDraft(
        _: RemoteConnectionDraft,
        verificationCode _: String?
    ) async throws -> RemoteConnectionTestResult {
        throw NativeLocalAgentRemoteConnectionMetadataError.unsupportedTest
    }

    public func testSaved(
        id _: String,
        verificationCode _: String?
    ) async throws -> RemoteConnectionTestResult {
        throw NativeLocalAgentRemoteConnectionMetadataError.unsupportedTest
    }

    private func version(id: String, context: Context) async throws -> UInt64 {
        if let version = versions[id] { return version }
        guard let record = try await context.client.get(
            ownerUserID: context.ownerUserID,
            connectionID: id
        ) else { throw NativeLocalAgentRemoteConnectionMetadataError.notFound }
        try accept(record, id: id, context: context)
        return record.version
    }

    private func requireContext() throws -> Context {
        guard let client, let ownerUserID else {
            throw NativeLocalAgentRemoteConnectionMetadataError.notConfigured
        }
        return Context(client: client, ownerUserID: ownerUserID, scope: cacheScope)
    }

    private static func domain(_ record: LocalRemoteConnectionRecord) -> RemoteConnection {
        RemoteConnection(
            id: record.connectionID,
            name: record.name,
            host: record.host,
            port: Int(record.port),
            username: record.username,
            authenticationType: RemoteAuthenticationType(rawValue: record.authenticationType) ?? .privateKey,
            hasPassword: record.hasPassword,
            hasPrivateKeyPath: record.hasPrivateKeyPath,
            hasCertificatePath: record.hasCertificatePath,
            defaultRemotePath: record.defaultRemotePath,
            hostKeyPolicy: RemoteHostKeyPolicy(rawValue: record.hostKeyPolicy) ?? .strict,
            localConnectorDeviceID: record.localConnectorDeviceID,
            localConnectorWorkspaceID: record.localConnectorWorkspaceID,
            jumpEnabled: record.jumpEnabled,
            jumpConnectionID: record.jumpConnectionID,
            jumpHost: record.jumpHost,
            jumpPort: record.jumpPort.map(Int.init),
            jumpUsername: record.jumpUsername,
            hasJumpPrivateKeyPath: record.hasJumpPrivateKeyPath,
            hasJumpCertificatePath: record.hasJumpCertificatePath,
            hasJumpPassword: record.hasJumpPassword,
            lastActiveAt: record.lastActiveAtUnixMs.map {
                Date(timeIntervalSince1970: Double($0) / 1_000)
            }
        )
    }

    private struct Context: Sendable {
        let client: NativeLocalAgentRemoteConnectionClient
        let ownerUserID: String
        let scope: UUID
    }
}

public enum NativeLocalAgentRemoteConnectionMetadataError: LocalizedError, Equatable {
    case notConfigured
    case notFound
    case unsupportedTest

    public var errorDescription: String? {
        switch self {
        case .notConfigured: "本地远端连接尚未连接到当前账号。"
        case .notFound: "远端连接不存在。"
        case .unsupportedTest: "元数据服务不执行 SSH 测试。"
        }
    }
}
