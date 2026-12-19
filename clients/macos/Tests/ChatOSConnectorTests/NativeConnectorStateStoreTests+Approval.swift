import ChatOSCore
import Foundation
import Testing
@testable import ChatOSConnector

extension NativeConnectorStateStoreTests {
    @Test
    func localApprovalRuntimeLoadsWithoutGatewayPairing() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateURL = directory.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.approvalMode = .autoApproval
        state.user = .init(id: "owner-1", username: "owner", displayName: "Owner", role: "user")
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let credentialStore = NativeLocalAgentModelCredentialStore(
            rootURL: NativeLocalAgentModelCredentialStore.rootURL(
                in: directory.appendingPathComponent("Secrets", isDirectory: true)
            )
        )
        defer {
            try? credentialStore.delete(
                ownerUserID: "owner-1",
                modelConfigRef: "approval-model"
            )
        }
        try credentialStore.saveWithoutUserInteraction(
            "local-api-key",
            ownerUserID: "owner-1",
            modelConfigRef: "approval-model"
        )
        let snapshot = LocalAgentModelConfigSnapshot(
            ownerUserID: "owner-1",
            modelConfigRef: "approval-model",
            modelConfigRevision: "revision-1",
            modelCapabilityRevision: "capability-v1",
            contextWindowTokens: 200_000,
            outputReserveTokens: 30_000,
            protocolOverheadEstimatorID: "responses-json-v1",
            credentialRef: "env:CHATOS_LOCAL_AGENT_MODEL_APPROVAL_MODEL",
            baseURL: "https://models.example.test/v1",
            model: "approval-model-name",
            provider: "openai",
            supportsResponses: true,
            temperature: 0,
            maxOutputTokens: 1_200
        )
        let capability = LocalAgentCapabilityPolicySnapshot(
            ownerUserID: "owner-1",
            profileKey: "main_chat",
            capabilityPolicyRevision: "policy-1"
        )
        let bootstrap = NativeLocalAgentBootstrapResult(
            modelSnapshots: [snapshot],
            modelOptions: [],
            defaultConversationModelConfigRef: snapshot.modelConfigRef,
            capabilitySnapshot: capability,
            capabilitySnapshotsByModelConfigRef: [snapshot.modelConfigRef: capability],
            pluginInstallerCapabilitySnapshotsByModelConfigRef: [:]
        )
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: stateURL
            ),
            ticketProvider: ConnectorStateRejectingTicketProvider()
        )

        var catalog = DeviceModelCatalog()
        catalog.settings.commandApprovalModelConfigID = "approval-model"
        catalog.settings.commandApprovalThinkingLevel = "medium"
        try await service.deviceModels().write(catalog)
        await service.configureLocalApprovalAgent(
            ownerUserID: "owner-1",
            bootstrap: bootstrap
        )

        let runtime = await service.localApprovalAgentRuntime
        #expect(runtime?.ownerUserID == "owner-1")
        #expect(runtime?.model.configID == "approval-model")
        #expect(runtime?.model.apiKey == "local-api-key")
        #expect(runtime?.systemPrompt == LocalAgentPromptCatalog.render(.approvalSystem))
        #expect(runtime?.thinkingLevel == "medium")
        let status = try await service.fetchStatus()
        #expect(!status.configured)
    }

    @Test
    func unavailableLocalApprovalRuntimeNeverReportsGatewayPairingAsTheCause() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateURL = directory.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.approvalMode = .autoApproval
        state.user = .init(id: "owner-1", username: "owner", displayName: "Owner", role: "user")
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: stateURL
            ),
            ticketProvider: ConnectorStateRejectingTicketProvider()
        )
        var catalog = DeviceModelCatalog()
        catalog.settings.commandApprovalModelConfigID = "approval-model"
        try await service.deviceModels().write(catalog)
        let root = directory.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let decisionTask = Task {
            await service.approvalDecision(
                requestID: "request-1",
                command: "/bin/zsh",
                arguments: ["-lc", "pwd"],
                cwd: root,
                projectRoot: root,
                source: "Task",
                risk: .init(level: "low", reason: nil),
                purpose: "确认工作目录",
                workspaceID: "workspace-1"
            )
        }
        var pending: [LocalConnectorPendingApproval] = []
        for _ in 0..<100 {
            pending = try await service.fetchPendingApprovals()
            if !pending.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let approval = try #require(pending.first)
        #expect(approval.reason == "AI 自动审批已转人工：本机审批 Agent 尚未从任务运行时载入。")
        #expect(approval.reason?.contains("网关配对") == false)

        try await service.resolveApproval(id: approval.id, decision: .decline)
        let decision = await decisionTask.value
        #expect(decision == .deny(reason: "用户已在本机拒绝。"))
    }

    @Test("approval storage failure still resumes the waiting operation")
    func approvalStorageFailureDoesNotStrandContinuation() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: directory.appendingPathComponent("state.json")
            ),
            ticketProvider: ConnectorStateRejectingTicketProvider()
        )
        let project = directory.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let recorder = ApprovalDecisionRecorder()
        let decisionTask = Task {
            let decision = await service.approvalDecision(
                requestID: "request-storage-failure",
                command: "/bin/zsh",
                arguments: ["-lc", "pwd"],
                cwd: project,
                projectRoot: project,
                source: "Task",
                risk: .init(level: "low", reason: nil)
            )
            await recorder.record(decision)
        }
        defer { decisionTask.cancel() }

        var pending: [LocalConnectorPendingApproval] = []
        for _ in 0..<100 {
            pending = try await service.fetchPendingApprovals()
            if !pending.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let approval = try #require(pending.first)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("activity-history.json"),
            withIntermediateDirectories: true
        )

        await #expect(throws: (any Error).self) {
            try await service.resolveApproval(id: approval.id, decision: .decline)
        }
        for _ in 0..<100 where await recorder.decision == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await recorder.decision == .deny(reason: "用户已在本机拒绝。"))
    }

    @Test("cancelling a task removes its pending approval")
    func cancellingTaskRemovesPendingApproval() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: directory.appendingPathComponent("state.json")
            ),
            ticketProvider: ConnectorStateRejectingTicketProvider()
        )
        let project = directory.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let decisionTask = Task {
            await service.approvalDecision(
                requestID: "request-cancelled",
                command: "/bin/zsh",
                arguments: ["-lc", "pwd"],
                cwd: project,
                projectRoot: project,
                source: "Task",
                risk: .init(level: "low", reason: nil)
            )
        }

        var pending: [LocalConnectorPendingApproval] = []
        for _ in 0..<100 {
            pending = try await service.fetchPendingApprovals()
            if !pending.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(pending.count == 1)

        decisionTask.cancel()

        #expect(await decisionTask.value == .deny(reason: "等待审批的任务已取消。"))
        #expect(try await service.fetchPendingApprovals().isEmpty)
    }

    @Test
    func incompleteHostEvidenceBypassesAIAndTransfersDirectlyToHuman() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateURL = directory.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.approvalMode = .autoApproval
        state.commandApprovalModelConfigID = "approval-model"
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: stateURL
            ),
            ticketProvider: ConnectorStateRejectingTicketProvider()
        )
        let root = directory.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let decisionTask = Task {
            await service.approvalDecision(
                requestID: "request-incomplete-evidence",
                command: "agent_plugin:fixture · publish",
                arguments: ["字段：payload；内容摘要：abc123"],
                cwd: root,
                projectRoot: root,
                source: "Task",
                risk: .init(level: "high", reason: nil),
                evaluationArguments: ["EVIDENCE_COMPLETE=false"],
                automaticApprovalEvidenceComplete: false,
                workspaceID: "workspace-1"
            )
        }
        var pending: [LocalConnectorPendingApproval] = []
        for _ in 0..<100 {
            pending = try await service.fetchPendingApprovals()
            if !pending.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let approval = try #require(pending.first)
        #expect(
            approval.reason
                == "AI 自动审批已转人工：宿主未取得本次操作的完整可审核内容。"
        )
        #expect(!approval.reason!.contains("模型"))
        #expect(approval.availableDecisions == ["accept", "decline"])

        try await service.resolveApproval(id: approval.id, decision: .decline)
        #expect(await decisionTask.value == .deny(reason: "用户已在本机拒绝。"))
    }

    @Test
    func declaredPluginApprovalScopeIgnoresTaskLabelButExactCommandScopeDoesNot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateURL = directory.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "owner-1", username: "owner", displayName: "Owner", role: "user")
        state.deviceID = "device-1"
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: stateURL
            ),
            ticketProvider: ConnectorStateRejectingTicketProvider()
        )
        let root = directory.appendingPathComponent("project", isDirectory: true)
        let common = "仅暴露任务新建页和用户主动共享页；browser.chrome.attach"

        let declaredA = await service.approvalSessionScope(
            base: "agent-plugin:browser-cdp-mcp:browser_session_open:browser.chrome.attach",
            command: "agent_plugin:browser-cdp-mcp · browser_session_open",
            arguments: ["任务 A"], cwd: root, projectRoot: root, workspaceID: "workspace-1",
            requestedPermissionsDescription: common, reuse: .declaredScope
        )
        let declaredB = await service.approvalSessionScope(
            base: "agent-plugin:browser-cdp-mcp:browser_session_open:browser.chrome.attach",
            command: "agent_plugin:browser-cdp-mcp · browser_session_open",
            arguments: ["任务 B"], cwd: root, projectRoot: root, workspaceID: "workspace-1",
            requestedPermissionsDescription: common, reuse: .declaredScope
        )
        let exactA = await service.approvalSessionScope(
            base: "local-agent-terminal:conversation-1", command: "/bin/zsh",
            arguments: ["-lc", "echo A"], cwd: root, projectRoot: root,
            workspaceID: "workspace-1", requestedPermissionsDescription: "项目命令",
            reuse: .exactRequest
        )
        let exactB = await service.approvalSessionScope(
            base: "local-agent-terminal:conversation-1", command: "/bin/zsh",
            arguments: ["-lc", "echo B"], cwd: root, projectRoot: root,
            workspaceID: "workspace-1", requestedPermissionsDescription: "项目命令",
            reuse: .exactRequest
        )
        let exactDifferentPurpose = await service.approvalSessionScope(
            base: "local-agent-terminal:conversation-1", command: "/bin/zsh",
            arguments: ["-lc", "echo A"], cwd: root, projectRoot: root,
            workspaceID: "workspace-1", purpose: "执行另一项检查",
            requestedPermissionsDescription: "项目命令", reuse: .exactRequest
        )
        let exactDifferentEvidence = await service.approvalSessionScope(
            base: "local-agent-project-write:conversation-1",
            command: "commit_edit_session",
            arguments: ["commit staged project edits"], cwd: root, projectRoot: root,
            workspaceID: "workspace-1", requestedPermissionsDescription: "项目修改",
            evaluationArguments: ["EVIDENCE_COMPLETE=true\nAFTER: different content"],
            reuse: .exactRequest
        )
        let exactOriginalEvidence = await service.approvalSessionScope(
            base: "local-agent-project-write:conversation-1",
            command: "commit_edit_session",
            arguments: ["commit staged project edits"], cwd: root, projectRoot: root,
            workspaceID: "workspace-1", requestedPermissionsDescription: "项目修改",
            evaluationArguments: ["EVIDENCE_COMPLETE=true\nAFTER: original content"],
            reuse: .exactRequest
        )

        #expect(declaredA == declaredB)
        #expect(exactA != exactB)
        #expect(exactA != exactDifferentPurpose)
        #expect(exactOriginalEvidence != exactDifferentEvidence)
    }
}
