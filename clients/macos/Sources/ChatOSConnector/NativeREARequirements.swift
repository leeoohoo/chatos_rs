import ChatOSCore
import Foundation
import Network

/// Optional dependencies belong to individual tools. Never use a plug-in supplied
/// URL as the destination of a connection made by the host.
struct NativeREARequirements: Sendable {
    static let jebTools: Set<String> = [
        "inspect_jeb_client", "open_jeb_project", "list_jeb_units", "decompile_jeb_item"
    ]
    static let androidHint = "inspect_android_method 需要独立 APK，不接受 JVM .class 或 .jar 文件。请核对输入类型，勿改名重试。"
    static let offlineHint = "无法连接本机 JEB MCP（127.0.0.1:8425）。请启动 JEB 的 MCP 服务后重试。其他 REA 工具不依赖此服务。"
    static let permissionHint = "JEB MCP 需要网络客户端权限，请检查 REA 的权限配置。"
    static let serviceHint = "JEB MCP 未通过客户端检查。请核对 JEB 的 MCP 服务和地址，启动后重新检查。"

    private let canConnect: Bool
    private let defaultEndpoint: Bool
    private let probe: @Sendable () async -> Bool
    private(set) var discoveryIssue: String?

    init?(
        package: String, source: LocalConnectorPluginSource?, permissions: Set<String>,
        environment: [String: String], probe: @escaping @Sendable () async -> Bool = localJEBListening
    ) {
        guard source == .customMCP, package == "rea-agents" else { return nil }
        self.canConnect = permissions.contains("network.client")
        self.defaultEndpoint = (environment["REA_JEB_MCP_URL"] ?? "").isEmpty
            || environment["REA_JEB_MCP_URL"] == "http://127.0.0.1:8425/mcp"
        self.probe = probe
    }

    init?(launch: NativePreparedPluginLaunch) {
        self.init(package: launch.manifest.name, source: launch.record.source,
                  permissions: launch.permissionSnapshot, environment: launch.environment)
    }

    private func connectionIssue() async -> String? {
        guard canConnect else { return Self.permissionHint }
        // Custom endpoints are resolved and validated by REA inside its sandbox.
        guard defaultEndpoint else { return nil }
        return await probe() ? nil : Self.offlineHint
    }

    mutating func checkDiscovery(tools: Set<String>) async {
        discoveryIssue = nil
        guard !tools.isDisjoint(with: Self.jebTools) else { return }
        discoveryIssue = await connectionIssue()
    }

    func hint(for tool: String) -> String? {
        if tool == "inspect_android_method" { return Self.androidHint }
        guard Self.jebTools.contains(tool) else { return nil }
        return discoveryIssue ?? "依赖外部 JEB MCP，使用前可通过 inspect_jeb_client 检查服务。"
    }

    func preflight(tool: String, arguments: NativeJSONValue) async -> String? {
        if tool == "inspect_android_method", let path = arguments.jsonObject?["path"]?.jsonString,
           ["class", "jar"].contains((path as NSString).pathExtension.lowercased()) {
            return Self.androidHint
        }
        guard Self.jebTools.contains(tool) else { return nil }
        // A discovery snapshot is advisory. A newly started service must be usable
        // in the current conversation without rebuilding its capability registry.
        return await connectionIssue()
    }

    /// Only for an explicit health refresh of an installed plug-in. No target,
    /// project, or user data is passed to REA's own client information check.
    func healthIssue(
        tools: Set<String>, inspectClient: () async throws -> NativeJSONValue
    ) async throws -> String? {
        guard !tools.isDisjoint(with: Self.jebTools) else { return nil }
        let issue = await connectionIssue()
        try Task.checkCancellation()
        if let issue { return issue }
        guard tools.contains("inspect_jeb_client") else { return nil }
        do {
            let response = try await inspectClient()
            try Task.checkCancellation()
            guard let result = response.jsonObject, result["isError"]?.jsonBool != true,
                  result["structuredContent"]?.jsonObject != nil || result["content"]?.jsonArray?.isEmpty == false
            else { return Self.serviceHint }
            return nil
        } catch {
            try Task.checkCancellation()
            return Self.serviceHint
        }
    }

    /// Short, cancellable TCP reachability test. No HTTP data, credentials or
    /// tool calls are sent by the host, including during task discovery.
    private static func localJEBListening() async -> Bool {
        let connection = NWConnection(host: .ipv4(.loopback), port: 8425, using: .tcp)
        let (events, stream) = AsyncStream<Bool>.makeStream()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: stream.yield(true)
            case .failed, .waiting, .cancelled: stream.yield(false)
            default: return
            }
            stream.finish()
        }
        let deadline = Task {
            try await Task.sleep(for: .milliseconds(750))
            stream.finish()
        }
        defer {
            deadline.cancel()
            connection.cancel()
            stream.finish()
        }
        connection.start(queue: .global(qos: .utility))
        for await available in events { return available }
        return false
    }
}
