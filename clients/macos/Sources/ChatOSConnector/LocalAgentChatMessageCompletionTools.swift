import ChatOSAgentRuntime
import ChatOSCore
import CryptoKit
import Foundation

extension LocalAgentChatToolProvider {
    func completeHeartbeat(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        _ = try Self.arguments(call)
        guard let delivery = try await store.delivery(
            ownerUserID: context.ownerUserID,
            deliveryID: context.deliveryID
        ), delivery.status == .running,
           delivery.triggerKind == .heartbeat,
           delivery.roomID == context.roomID,
           delivery.targetAgentID == context.agentID else {
            throw AgentGroupChatError.conflict
        }
        _ = try await store.completeHeartbeatDelivery(
            ownerUserID: context.ownerUserID,
            deliveryID: context.deliveryID,
            nowUnixMs: now()
        )
        return try Self.outcome(["status": "completed"])
    }

    func completeManagerCycle(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        _ = try Self.arguments(call)
        guard let delivery = try await store.delivery(
            ownerUserID: context.ownerUserID,
            deliveryID: context.deliveryID
        ), delivery.status == .running, delivery.lane == .manager,
        delivery.roomID == context.roomID,
        delivery.targetAgentID == context.agentID else {
            throw AgentGroupChatError.conflict
        }
        if context.selectedProjects == nil {
            let pendingAssetReviews = try await store.listTeamAssetReviews(
                ownerUserID: context.ownerUserID,
                teamRoomID: nil,
                reviewerAgentID: context.agentID,
                status: .pending,
                limit: 1
            )
            if !pendingAssetReviews.isEmpty {
                return Self.structuredFailure(
                    code: "team_asset_reviews_pending",
                    field: "manager_cycle",
                    message: "仍有执行者提交的共享资产建议待审核。请先应用到团队资产，或给出事实理由明确拒绝。",
                    retryable: true,
                    nextTool: Self.teamAssetReviewListToolName
                )
            }
            let scheduling = try await store.agentTodoScheduleState(
                ownerUserID: context.ownerUserID,
                agentID: context.agentID, projectIDs: context.projectFilter
            )
            if scheduling.readyTodo != nil {
                return Self.structuredFailure(
                    code: "ready_todo_requires_start",
                    field: "manager_cycle",
                    message: "当前 Agent 仍有可独立启动的 ready 任务。请先调用 todo_start_next，再结束本轮通讯处理。",
                    retryable: true,
                    nextTool: Self.todoStartNextToolName
                )
            }
        }
        let inboxReceipt = await managerInboxSession.completionReceipt()
        guard inboxReceipt.didRead else {
            return Self.structuredFailure(
                code: "manager_inbox_not_read",
                field: "manager_cycle",
                message: "本轮尚未读取待处理消息。请先调用 \(inboxToolForRun)。",
                retryable: true,
                nextTool: inboxToolForRun
            )
        }
        _ = try await store.completeManagerCycleDelivery(
            ownerUserID: context.ownerUserID,
            deliveryID: context.deliveryID,
            agentID: context.agentID,
            readThroughMessageIDsByRoom: inboxReceipt.readThrough,
            nowUnixMs: now()
        )
        for roomID in Set(inboxReceipt.readThrough.keys).union([context.roomID]).sorted() {
            await roomChangeHandler(roomID)
        }
        return try Self.outcome(["status": "completed"])
    }

    func resolveDocumentDrafts(
        arguments: [String: Any],
        targetRoomID: String,
        callID: String
    ) async throws -> DocumentDraftResolution {
        let documentReferences = try Self.optionalStringArray(arguments, key: "document_refs")
        let policy = AgentCommunicationPolicy.standard
        guard documentReferences.count <= policy.maximumDocumentsPerMessage else {
            await recordRejection(.tooManyDocumentRefs)
            return .failure(Self.structuredFailure(
                code: "too_many_document_refs",
                field: "document_refs",
                message: "每条消息最多可附加 \(policy.maximumDocumentsPerMessage) 个文档。",
                retryable: true,
                nextTool: Self.createDocumentToolName
            ))
        }
        guard Set(documentReferences).count == documentReferences.count else {
            await recordRejection(.duplicateDocumentRef)
            return .failure(Self.structuredFailure(
                code: "duplicate_document_ref",
                field: "document_refs",
                message: "document_refs 不能包含重复引用。",
                retryable: true
            ))
        }
        guard !documentReferences.isEmpty else {
            return .ready(references: [], drafts: [])
        }
        switch await references.reserveDocuments(
            references: documentReferences,
            targetRoomID: targetRoomID,
            callID: callID
        ) {
        case let .success(drafts):
            return .ready(references: documentReferences, drafts: drafts)
        case let .invalid(index):
            await recordRejection(.invalidDocumentRef)
            return .failure(Self.structuredFailure(
                code: "invalid_document_ref",
                field: "document_refs[\(index)]",
                message: "请核对文档引用、当前会话和使用状态。项目原稿只能发送到来源私聊，引用过期时可重新读取原文件。",
                retryable: true,
                nextTool: Self.createDocumentToolName
            ))
        case let .integrityChanged(index):
            await recordRejection(.documentIntegrityChanged)
            return .failure(Self.structuredFailure(
                code: "document_integrity_changed",
                field: "document_refs[\(index)]",
                message: "本地文档草稿的大小或哈希已经变化，请重新创建文档。",
                retryable: true,
                nextTool: Self.createDocumentToolName
            ))
        }
    }

    func replayedSendOutcome(_ call: AgentToolCall) async -> AgentToolOutcome? {
        let signature = "\(call.name)\n\(call.arguments)"
        switch await references.sendReceipt(callID: call.id, signature: signature) {
        case .missing:
            return nil
        case let .match(outcome):
            return outcome
        case .callIDConflict:
            return Self.structuredFailure(
                code: "tool_call_id_reused",
                field: nil,
                message: "同一工具调用 ID 不能用于不同的发送参数。",
                retryable: false
            )
        }
    }

    func recordSendOutcome(_ outcome: AgentToolOutcome, call: AgentToolCall) async {
        await references.recordSendReceipt(
            callID: call.id,
            signature: "\(call.name)\n\(call.arguments)",
            outcome: outcome
        )
    }

    func recordMessageAttempt(_ content: String, rejected: Bool) async {
        guard let localStore = store as? PostgresAgentGroupChatStore else { return }
        try? await localStore.recordAgentMessageAttempt(
            ownerUserID: context.ownerUserID,
            characterCount: content.count,
            rejected: rejected,
            nowUnixMs: now()
        )
    }

    func recordSuccessfulMessage(_ content: String, documentCount: Int) async {
        guard let localStore = store as? PostgresAgentGroupChatStore else { return }
        let identity = [context.ownerUserID, context.agentID, context.runID]
            .joined(separator: "\u{0}")
        let fingerprint = SHA256.hash(data: Data(identity.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        try? await localStore.recordAgentMessageSent(
            ownerUserID: context.ownerUserID,
            runFingerprint: fingerprint,
            characterCount: content.count,
            documentCount: documentCount,
            nowUnixMs: now()
        )
    }

    func recordDocumentCreation(
        _ outcome: AgentDocumentCreationMetricOutcome,
        bytes: Int = 0
    ) async {
        guard let localStore = store as? PostgresAgentGroupChatStore else { return }
        try? await localStore.recordAgentDocumentCreation(
            ownerUserID: context.ownerUserID,
            outcome: outcome,
            bytes: bytes,
            nowUnixMs: now()
        )
    }

    func recordRejection(_ reason: AgentCommunicationRejectionMetricReason) async {
        guard let localStore = store as? PostgresAgentGroupChatStore else { return }
        try? await localStore.recordAgentToolRejection(
            ownerUserID: context.ownerUserID,
            reason: reason,
            nowUnixMs: now()
        )
    }
}
