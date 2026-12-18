import ChatOSCodeReadWorkerClient
import ChatOSCore
import ChatOSMediaWorkerClient
import Foundation

protocol NativeLocalAgentPlatformToolExecuting: Sendable {
  func execute(
    ownerUserID: String,
    invocation: LocalAgentToolInvocationRecord
  ) async throws -> LocalAgentJSONValue
  func configureExternalMCPs(
    _ configs: [NativeLocalAgentExternalMCPConfig]
  ) async throws
  func release(runID: String) async
  func reset() async
}

extension NativeLocalAgentPlatformToolExecuting {
  func configureExternalMCPs(
    _: [NativeLocalAgentExternalMCPConfig]
  ) async throws {}
  func release(runID _: String) async {}
  func reset() async {}
}

struct NativeLocalAgentPlatformToolExecutor: NativeLocalAgentPlatformToolExecuting, Sendable {
  private let host: any LocalAgentHostClientServicing
  private let runtime: NativeLocalAgentRuntimeClient
  private let conversations: NativeLocalAgentConversationClient
  private let attachmentVault: NativeLocalAgentAttachmentVault
  private let mediaWorker: any MediaWorkerImageNormalizing
  private let attachmentWorkspaceResolver: (any NativeLocalAgentAttachmentWorkspaceResolving)?
  private let projectTools: (any NativeLocalAgentProjectToolExecuting)?
  private let externalMCPs: NativeLocalAgentExternalMCPExecutor
  private let pluginInstallerTools: NativeLocalAgentPluginInstallerToolExecutor?
  private let teamExecutorTools: NativeLocalAgentTeamExecutorToolRouter?

  init(
    host: any LocalAgentHostClientServicing,
    attachmentRootURL: URL,
    projectTools: (any NativeLocalAgentProjectToolExecuting)? = nil,
    attachmentWorkspaceResolver: (any NativeLocalAgentAttachmentWorkspaceResolving)? = nil,
    connector: NativeLocalConnectorService? = nil,
    agentGroupChatService: NativeAgentGroupChatService? = nil,
    mediaWorker: any MediaWorkerImageNormalizing = MediaWorkerProcessClient.shared,
    codeReadWorker: any CodeReadWorkerExecuting = CodeReadWorkerProcessClient.shared
  ) {
    self.host = host
    runtime = .init(host: host)
    conversations = .init(host: host)
    attachmentVault = .init(rootURL: attachmentRootURL, codeReadWorker: codeReadWorker)
    self.mediaWorker = mediaWorker
    self.projectTools = projectTools
    self.attachmentWorkspaceResolver = attachmentWorkspaceResolver
    externalMCPs = .init(host: host)
    pluginInstallerTools = connector.map {
      NativeLocalAgentPluginInstallerToolExecutor(host: host, connector: $0)
    }
    teamExecutorTools = agentGroupChatService.map {
      NativeLocalAgentTeamExecutorToolRouter(
        service: $0, surveys: NativeLocalAgentRequirementSurveyClient(host: host)
      )
    }
  }

  func execute(
    ownerUserID: String,
    invocation: LocalAgentToolInvocationRecord
  ) async throws -> LocalAgentJSONValue {
    if NativeLocalAgentPlatformToolCatalog.teamExecutorToolNames.contains(invocation.toolName) {
      guard let teamExecutorTools else {
        throw NativeLocalAgentPlatformToolError.unsupportedTool
      }
      let run = try await runtime.run(ownerUserID: ownerUserID, runID: invocation.runID)
      return try await teamExecutorTools.execute(
        ownerUserID: ownerUserID,
        run: run,
        invocation: invocation
      )
    }
    if invocation.toolName.hasPrefix(
      NativeLocalAgentPlatformToolCatalog.pluginInstallerToolPrefix
    ) {
      guard let pluginInstallerTools else {
        throw NativeLocalAgentPlatformToolError.unsupportedTool
      }
      return try await pluginInstallerTools.execute(
        ownerUserID: ownerUserID,
        invocation: invocation
      )
    }
    if invocation.toolName.hasPrefix("external_mcp__") {
      return try await externalMCPs.execute(
        ownerUserID: ownerUserID,
        invocation: invocation
      )
    }
    // The execution catalog also advertises attachment reads. They are scoped
    // by conversation authorization, not by project/builtin capability grants.
    let isImageRead = invocation.toolName == "read_image"
    if !isImageRead, invocation.toolName != NativeLocalAgentPlatformToolCatalog.attachmentReadToolName,
      NativeLocalAgentPlatformToolCatalog.taskExecutionToolNames.contains(invocation.toolName)
    {
      guard let projectTools else {
        throw NativeLocalAgentPlatformToolError.projectUnavailable
      }
      let output = try await projectTools.execute(
        ownerUserID: ownerUserID,
        invocation: invocation
      )
      if let teamExecutorTools {
        let run = try await runtime.run(ownerUserID: ownerUserID, runID: invocation.runID)
        if case let .object(input) = run.input,
          input["team_executor_context"] != nil
        {
          try await teamExecutorTools.appendProjectToolAudit(
            ownerUserID: ownerUserID,
            run: run,
            invocation: invocation,
            output: output
          )
        }
      }
      return output
    }
    guard isImageRead || invocation.toolName == NativeLocalAgentPlatformToolCatalog.attachmentReadToolName else {
      throw NativeLocalAgentPlatformToolError.unsupportedTool
    }
    let arguments = try Self.object(invocation.arguments)
    let offset = try Self.integer(arguments["offset"] ?? .number(0), field: "offset")
    let limit = try Self.integer(
      arguments["limit"] ?? .number(16_384),
      field: "limit"
    )
    guard offset >= 0, limit > 0, limit <= NativeLocalAgentAttachmentVault.maximumReadBytes else {
      throw NativeLocalAgentPlatformToolError.invalidArguments
    }
    let run = try await runtime.run(ownerUserID: ownerUserID, runID: invocation.runID)
    guard run.ownerUserID == ownerUserID, case .object(let input) = run.input else {
      throw NativeLocalAgentPlatformToolError.invalidRunContext
    }
    let delivery = isImageRead ? "model" : try Self.string(
      arguments["delivery"] ?? .string(run.profileKey == "main_chat" || arguments["attachment_id"] != nil ? "content" : "workspace"),
      field: "delivery"
    )
    guard ["workspace", "content", "model"].contains(delivery),
      !(run.profileKey == "main_chat" && delivery == "workspace") else {
      throw NativeLocalAgentPlatformToolError.invalidArguments
    }
    let attachment: LocalAgentConversationAttachmentRecord?
    if arguments["attachment_id"] != nil {
      guard let claimToken = invocation.claimToken else {
        throw NativeLocalAgentPlatformToolError.invalidRunContext
      }
      let result: ToolAttachmentResult = try await host.request(
        ResolveToolAttachment(
          ownerUserID: ownerUserID,
          invocationID: invocation.invocationID,
          claimToken: claimToken,
          expectedVersion: invocation.version
        )
      )
      guard result.type == "conversation_attachment" else {
        throw NativeLocalAgentPlatformToolError.invalidRunContext
      }
      attachment = result.attachment
    } else {
      guard case .string(let conversationID)? = input["source_conversation_id"] ?? input["conversation_id"] else {
        throw NativeLocalAgentPlatformToolError.invalidRunContext
      }
      attachment = try await conversations.attachment(
        ownerUserID: ownerUserID,
        conversationID: conversationID,
        authorizedLocalRef: Self.string(arguments["authorized_local_ref"], field: "authorized_local_ref")
      )
      if let attachment, attachment.conversationID != conversationID {
        throw NativeLocalAgentAttachmentVaultError.invalidAttachment
      }
    }
    guard let attachment else {
      throw NativeLocalAgentPlatformToolError.attachmentNotAuthorized
    }
    let conversationID = attachment.conversationID
    if delivery == "content", attachment.mediaType.lowercased().hasPrefix("image/") {
      throw NativeLocalAgentAttachmentModelInputError.requiresImageReader
    }
    let workspaceRoot: URL?
    if delivery == "workspace" {
      guard let attachmentWorkspaceResolver else {
        throw NativeLocalAgentAttachmentWorkspaceError.unavailable
      }
      workspaceRoot = try await attachmentWorkspaceResolver.attachmentWorkspaceRoot(
        ownerUserID: ownerUserID, runID: invocation.runID
      )
    } else {
      workspaceRoot = nil
    }
    do {
      if delivery == "model" {
        let source = try await attachmentVault.verifiedFile(
          attachment, ownerUserID: ownerUserID, conversationID: conversationID
        )
        let imageURL = try await NativeLocalAgentAttachmentModelInput.imageURL(
          source: source,
          record: attachment,
          ownerUserID: ownerUserID,
          mediaWorker: mediaWorker
        )
        guard let claimToken = invocation.claimToken else {
          throw NativeLocalAgentPlatformToolError.invalidRunContext
        }
        let result: AttachmentImageInterpretation = try await host.request(
          InterpretAttachmentImage(
            ownerUserID: ownerUserID,
            invocationID: invocation.invocationID,
            claimToken: claimToken,
            expectedVersion: invocation.version,
            imageURL: imageURL
          )
        )
        guard result.type == "attachment_image_interpretation" else {
          throw NativeLocalAgentHostError.invalidResponse
        }
        return .object([
          "text": .string(result.description),
          "display_name": .string(attachment.displayName),
          "sha256_verified": .bool(true),
        ])
      }
      if let workspaceRoot {
        return try await attachmentVault.materialize(
          attachment, ownerUserID: ownerUserID, conversationID: conversationID,
          destinationRootURL: workspaceRoot
        ).jsonValue
      }
      return try await attachmentVault.resolve(
        attachment,
        ownerUserID: ownerUserID,
        conversationID: conversationID,
        offset: UInt64(offset),
        limit: min(limit, NativeLocalAgentAttachmentVault.maximumInlineReadBytes)
      ).jsonValue
    } catch let error as NativeLocalAgentAttachmentVaultError {
      throw error
    } catch let error as NativeLocalAgentAttachmentWorkspaceError {
      throw error
    } catch let error as NativeLocalAgentAttachmentModelInputError {
      throw error
    } catch let error as NativeLocalAgentHostError {
      throw error
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      // Filesystem errors can contain a real local path. Collapse them
      // before the outcome crosses IPC and becomes model-visible.
      throw NativeLocalAgentAttachmentVaultError.invalidAttachment
    }
  }

  func reset() async {
    await externalMCPs.reset()
    await projectTools?.reset()
    await teamExecutorTools?.reset()
  }

  func release(runID: String) async {
    await projectTools?.release(runID: runID)
  }

  func configureExternalMCPs(
    _ configs: [NativeLocalAgentExternalMCPConfig]
  ) async throws {
    try await externalMCPs.configure(configs)
  }

  private static func object(
    _ value: LocalAgentJSONValue
  ) throws -> [String: LocalAgentJSONValue] {
    guard case .object(let object) = value else {
      throw NativeLocalAgentPlatformToolError.invalidArguments
    }
    return object
  }

  private static func string(
    _ value: LocalAgentJSONValue?,
    field: String
  ) throws -> String {
    guard case .string(let result)? = value, !result.isEmpty else {
      throw NativeLocalAgentPlatformToolError.invalidField(field)
    }
    return result
  }

  private static func integer(
    _ value: LocalAgentJSONValue,
    field: String
  ) throws -> Int {
    guard case .number(let number) = value,
      number.isFinite,
      number.rounded() == number,
      let result = Int(exactly: number)
    else {
      throw NativeLocalAgentPlatformToolError.invalidField(field)
    }
    return result
  }
}

private struct ResolveToolAttachment: Encodable, Sendable {
  let type = "resolve_tool_attachment"
  let ownerUserID: String
  let invocationID: String
  let claimToken: String
  let expectedVersion: UInt64

  private enum CodingKeys: String, CodingKey {
    case type
    case ownerUserID = "owner_user_id"
    case invocationID = "invocation_id"
    case claimToken = "claim_token"
    case expectedVersion = "expected_version"
  }
}

private struct ToolAttachmentResult: Decodable, Sendable {
  let type: String
  let attachment: LocalAgentConversationAttachmentRecord?
}

private struct InterpretAttachmentImage: Encodable, Sendable {
  let type = "interpret_attachment_image"
  let ownerUserID: String
  let invocationID: String
  let claimToken: String
  let expectedVersion: UInt64
  let imageURL: String

  private enum CodingKeys: String, CodingKey {
    case type
    case ownerUserID = "owner_user_id"
    case invocationID = "invocation_id"
    case claimToken = "claim_token"
    case expectedVersion = "expected_version"
    case imageURL = "image_url"
  }
}

private struct AttachmentImageInterpretation: Decodable, Sendable {
  let type: String
  let description: String
}
