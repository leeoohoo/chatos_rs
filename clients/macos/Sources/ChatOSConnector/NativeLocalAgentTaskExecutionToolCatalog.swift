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
      if name == "execute_command", case .object(var schema)? = tool["inputSchema"],
         case .object(var properties)? = schema["properties"] {
        properties["service_name"] = .object([
          "type": .string("string"), "pattern": .string("^[A-Za-z0-9_.-]{1,64}$"),
          "description": .string("仅用于 Agent 委托的常驻本机服务。与 background=true 一起使用，任务结束后保留服务。服务以前台方式运行，无终端输入输出。"),
        ])
        schema["properties"] = .object(properties)
        tool["inputSchema"] = .object(schema)
      }
      if name == "process_list" {
        tool["description"] = .string("列出当前任务的进程，以及同账号、会话、Agent 和项目的受管进程和可核实的旧版服务。历史服务标记为 verified_history，listening_ports 包含整组监听端口。用 next_offset 作为 offset 查下一页。")
      }
      if name == "process_kill" {
        tool["description"] = .string("通过 process_list 核实 terminal_id 后停止受管进程。历史服务会停止整组，含应保留的服务时禁止整组停止。跨任务或常驻服务仅正常终止，需核对 ok 和实际状态。")
      }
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
