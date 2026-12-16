import ChatOSCore
import Foundation

extension NativeLocalAgentPlatformToolCatalog {
  public static var taskExecutionCapabilityTools: [LocalAgentJSONValue] {
    taskExecutionCapabilityTools(externalMCPConfigs: [])
  }

  public static func taskExecutionCapabilityTools(
    externalMCPConfigs: [NativeLocalAgentExternalMCPConfig]
  ) -> [LocalAgentJSONValue] {
    [attachmentReadTool]
    + requirementSurveyTools
    + teamExecutorTools
    + NativeMCPCodeReadTools.toolDefinitions.compactMap { value in
      guard case .object(let tool) = value,
        case .string(let name)? = tool["name"],
        projectReadOnlyToolNames.contains(name)
      else { return nil }
      return capabilityTool(value)
    }
    + NativeMCPProjectGitReadTools.toolDefinitions.map(capabilityTool)
    + NativeMCPCodeWriteStore.toolDefinitions.map(capabilityTool)
    + NativeMCPTerminalStore.toolDefinitions.compactMap { value in
      guard case .object(var tool) = value,
        case .string(let name)? = tool["name"],
        taskExecutionTerminalToolNames.contains(name)
      else { return nil }
      if name == "process_wait" {
        tool["description"] = .string(
          "等待原终端进程退出，也可能在检查点或用户请求时返回当前状态。wait_status 为 checkpoint 或 inspection_requested 时，检查该进程的输出和已确认的工作；进程仍运行时沿用原 terminal_id。发现脚本缺陷时，从持久记录核对已经发生的操作，再修正未完成阶段。"
        )
      }
      return capabilityTool(.object(tool))
    }
    + NativeMCPRemoteConnectionController.toolDefinitions.map(remoteCapabilityTool)
    + NativeAgentCapabilityBrokerToolCatalog.localAgentCapabilityTools
    + externalMCPConfigs.flatMap { config in
      config.tools.map { tool in
        .object([
          "type": .string("function"),
          "name": .string(tool.publicName),
          "description": .string(tool.description),
          "parameters": tool.inputSchema,
          // The Rust planner removes this local routing marker before the
          // schema is sent to a model. It contains no URL or credential.
          "x-chatos-external-mcp-id": .string(config.resourceID),
        ])
      }
    }
  }

  static var taskExecutionToolNames: Set<String> {
    Set(
      taskExecutionCapabilityTools.compactMap { value in
        guard case .object(let tool) = value,
          case .string(let name)? = tool["name"]
        else { return nil }
        return name
      })
  }

  static let teamExecutorToolNames: Set<String> = [
    LocalAgentChatToolProvider.todoGetContextToolName,
    LocalAgentChatToolProvider.todoProgressAppendToolName,
    LocalAgentChatToolProvider.todoAcceptanceUpdateToolName,
    LocalAgentChatToolProvider.todoCompleteToolName,
    LocalAgentChatToolProvider.todoBlockToolName,
    LocalAgentChatToolProvider.teamAssetListToolName,
    LocalAgentChatToolProvider.teamAssetGetToolName,
  ]

  private static var teamExecutorTools: [LocalAgentJSONValue] {
    LocalAgentChatToolProvider.toolDefinitions.compactMap { definition in
      guard teamExecutorToolNames.contains(definition.name),
        let parameters = try? JSONDecoder().decode(
          LocalAgentJSONValue.self,
          from: definition.schema
        )
      else { return nil }
      return .object([
        "type": .string("function"),
        "name": .string(definition.name),
        "description": .string(definition.description),
        "parameters": parameters,
      ])
    }
  }

  private static func capabilityTool(_ value: NativeJSONValue) -> LocalAgentJSONValue {
    guard case .object(let tool) = value,
      case .string(let name)? = tool["name"],
      case .object(let schema)? = tool["inputSchema"]
    else {
      preconditionFailure("Native project-read tool definition is invalid")
    }
    let description: String
    if case .string(let value)? = tool["description"] {
      description = value
    } else {
      description = ""
    }
    return .object([
      "type": .string("function"),
      "name": .string(name),
      "description": .string(description),
      "parameters": .object(schema.mapValues(LocalAgentJSONValue.init(native:))),
    ])
  }

  private static func remoteCapabilityTool(_ value: NativeJSONValue) -> LocalAgentJSONValue {
    guard case .object(let tool) = value,
      case .string(let name)? = tool["name"],
      case .object(let schema)? = tool["inputSchema"]
    else {
      preconditionFailure("Native remote connection tool definition is invalid")
    }
    let description: String
    if case .string(let value)? = tool["description"] { description = value }
    else { description = "" }
    return .object([
      "type": .string("function"),
      "name": .string(remoteConnectionToolPrefix + name),
      "description": .string(description),
      "parameters": .object(schema.mapValues(LocalAgentJSONValue.init(native:))),
    ])
  }
}
