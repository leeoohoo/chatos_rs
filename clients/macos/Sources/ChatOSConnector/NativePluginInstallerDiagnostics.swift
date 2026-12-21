import Foundation

extension NativePluginRuntimeError {
    /// MCP messages and stderr are untrusted. Forward structured facts, never raw
    /// arguments, paths, credentials, or instructions emitted by the package.
    var installerDiagnostic: String {
        switch self {
        case .invalidRequest: return "MCP 请求参数无效，请检查启动配置"
        case .invalidManifest: return "插件清单无效，请检查 MCP 入口和组件配置"
        case .permissionDenied: return "MCP 隔离预检权限不足，请核对所需权限和访问配置"
        case .invalidMCPResponse: return "MCP 初始化或工具清单格式无效，请检查启动参数、协议和工具名称"
        case .mcpError: return "MCP 服务在初始化或列出工具时返回错误"
        case .timeout: return "MCP 预检超时，请检查服务启动和初始化状态"
        case .cancelled: return "MCP 预检已取消"
        case .sessionNotFound, .processUnavailable: return "MCP 进程未启动或会话已结束，请检查入口和运行环境"
        case let .processExited(code, diagnostic):
            let prefix = "MCP 预检进程退出（退出码 \(code)）"
            let text = diagnostic ?? ""
            let pattern = #"requires Node\.js ([0-9.xX+()>=, ]{1,100}); this process runs Node\.js (\d{1,4}\.\d{1,4}\.\d{1,4})"#
            if let match = try? NSRegularExpression(pattern: pattern).firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)
            ), let required = Range(match.range(at: 1), in: text),
               let actual = Range(match.range(at: 2), in: text) {
                return "\(prefix)，需要 Node.js \(text[required])，当前为 \(text[actual])"
            }
            if text.contains("MODULE_NOT_FOUND") { return "\(prefix)，缺少 Node.js 模块" }
            if text.contains("EACCES") || text.contains("EPERM") { return "\(prefix)，访问被拒绝" }
            if text.contains("ENOENT") { return "\(prefix)，找不到所需文件或程序" }
            return "\(prefix)，请检查启动参数和运行环境"
        }
    }
}
