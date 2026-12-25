import ChatOSCore
import Foundation

struct TaskChangeCommand: Codable, Sendable, Equatable {
    static var enabled: Bool { !UserDefaults.standard.bool(forKey: "ChatOSDisableTaskChanges") }
    var type = "get_delivery_target"
    let owner_user_id, task_id, source_message_id: String
    var conversation_id: String?
    var room_id: String?
    var operation_id: String?
    var expected_task_version: Int64?
    var expected_requirement_version: Int64?
    var expected_review_id: Int64?
    var pause_generation: Int64?
    var mode: String?
    var content: String?

    func execute(_ host: any LocalAgentHostClientServicing) async throws -> TaskChangeSnapshot {
        struct Reply: Decodable, Sendable {
            let type: String
            let target, receipt: TaskChangeSnapshot?
        }
        let read = type == "get_delivery_target"
        let reply: Reply = try await host.request(self)
        guard reply.type == (read ? "delivery_target" : "task_change"),
              let value = read ? reply.target : reply.receipt,
              value.task_id == task_id, value.operation_id == operation_id,
              value.task_version > 0, value.requirement_version > 0 else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        return value
    }
}

struct TaskChangeSnapshot: Decodable, Sendable {
    let task_id, request_id, state: String
    let operation_id, project_id: String?
    let task_version, requirement_version, review_id: Int64
    let pause_generation: Int64?
    let can_dispatch: Bool
}

extension NativeLocalAgentMessageTaskGraphService {
    func deliverySnapshot(_ command: TaskChangeCommand) async throws -> TaskChangeSnapshot {
        guard try requireOwner() == command.owner_user_id else { throw AgentGroupChatError.permissionDenied }
        let generation = ownerGeneration
        let result = try await command.execute(client.host)
        guard generation == ownerGeneration else { throw AgentGroupChatError.permissionDenied }
        return result
    }
}

struct CompanionChange: Decodable {
    let conversation_id, task_id, source_message_id: String
    let operation_id: UUID
    let mode, content, expected_task_version, expected_requirement_version, expected_review_id: String?
}

extension NativeLocalConnectorService {
    func companionChange(_ body: CompanionChange, owner: String, read: Bool) async throws -> NativeJSONValue {
        guard let service = companionMessageTaskService, state.user?.id == owner else {
            throw NativeCompanionRelayError.invalidContext
        }
        var command = TaskChangeCommand(
            owner_user_id: owner, task_id: body.task_id, source_message_id: body.source_message_id,
            conversation_id: body.conversation_id, operation_id: body.operation_id.uuidString.lowercased()
        )
        if !read {
            guard TaskChangeCommand.enabled, body.mode == "record" || body.mode == "dispatch",
                  let task = Int64(body.expected_task_version ?? ""),
                  let requirements = Int64(body.expected_requirement_version ?? ""),
                  let head = Int64(body.expected_review_id ?? ""), let text = body.content,
                  !text.isEmpty, text.count <= 4000 else { throw NativeCompanionRelayError.unsupportedRequest }
            command.type = "request_task_change"
            command.expected_task_version = task
            command.expected_requirement_version = requirements
            command.expected_review_id = head
            command.mode = body.mode
            command.content = text
        }
        let result: TaskChangeSnapshot
        do {
            result = try await service.deliverySnapshot(command)
        } catch NativeLocalAgentHostError.hostError("not_found", _, _) {
            throw NativeCompanionRelayError.conversationResourceNotFound
        } catch NativeLocalAgentHostError.hostError("conflict", _, _) {
            throw NativeCompanionRelayError.changeConflict
        }
        guard state.user?.id == owner, let project = result.project_id, let operation = result.operation_id else {
            throw NativeCompanionRelayError.invalidContext
        }
        if !read {
            NotificationCenter.default.post(name: ProjectDelivery.revisionReceived, object: nil,
                userInfo: ["owner": owner, "project": project, "item": "task:" + body.task_id])
        }
        return .object(["target_id": .string(result.task_id), "operation_id": .string(operation),
                        "requirement_version": .string(String(result.requirement_version)),
                        "state": .string(result.state)])
    }
}
