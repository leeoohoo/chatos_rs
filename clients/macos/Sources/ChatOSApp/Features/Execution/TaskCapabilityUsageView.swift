import ChatOSCore
import Foundation
import SwiftUI

struct TaskCapabilityUsageSummary: Decodable {
    struct Plugin: Decodable, Identifiable {
        let id: String
        let key: String
        let componentKey: String?
        let displayName: String
        let callCount: Int
        let status: String

        private enum CodingKeys: String, CodingKey {
            case id, key, status
            case componentKey = "component_key"
            case displayName = "display_name"
            case callCount = "call_count"
        }
    }

    struct Tool: Decodable, Identifiable {
        var id: String { "\(pluginID ?? "builtin"):\(name):\(status)" }
        let name: String
        let displayName: String
        let route: String
        let pluginID: String?
        let pluginName: String?
        let status: String
        let callCount: Int
        let latestAtUnixMs: Double

        private enum CodingKeys: String, CodingKey {
            case name, route, status
            case displayName = "display_name"
            case pluginID = "plugin_id"
            case pluginName = "plugin_name"
            case callCount = "call_count"
            case latestAtUnixMs = "latest_at_unix_ms"
        }
    }

    let plugins: [Plugin]
    let tools: [Tool]

    static func decode(_ json: String?) -> Self? {
        guard let json,
              let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

struct TaskCapabilityUsageView: View {
    private struct UsedPlugin: Identifiable {
        let id: String
        let name: String
        let callCount: Int
    }

    let usage: TaskCapabilityUsageSummary
    @State private var showsSystemTools = false
    @State private var showsUnusedPlugins = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "puzzlepiece.extension.fill")
                    .appFont(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(AppPalette.ai, in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 2) {
                    Text("插件与工具").appFont(.subheadline.weight(.semibold))
                    Text("只在这里汇总本任务真实使用的能力")
                        .appFont(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                StatusCapsule(title: "\(totalCallCount) 次调用", color: AppPalette.ai)
            }

            HStack(spacing: 8) {
                usageFact(value: usedPlugins.count, label: "实际插件", systemImage: "puzzlepiece.extension")
                usageFact(value: externalTools.count, label: "外部工具", systemImage: "point.3.connected.trianglepath.dotted")
                usageFact(value: systemTools.count, label: "系统工具", systemImage: "gearshape.2")
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("实际使用的插件")
                    .appFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if usedPlugins.isEmpty {
                    Label("本任务没有调用插件能力", systemImage: "minus.circle")
                        .appFont(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                } else {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 180), spacing: 8)],
                        alignment: .leading,
                        spacing: 8
                    ) {
                        ForEach(usedPlugins) { plugin in
                            usedPluginCard(plugin)
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("插件与外部工具调用")
                    .appFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if externalTools.isEmpty {
                    Label("尚未产生插件或外部工具调用", systemImage: "hourglass")
                        .appFont(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                } else {
                    ForEach(externalTools) { tool in
                        toolRow(tool)
                    }
                }
            }

            if !systemTools.isEmpty {
                DisclosureGroup(isExpanded: $showsSystemTools) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("系统工具用于读取文件、搜索和记录过程，默认折叠以减少干扰。")
                            .appFont(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.bottom, 4)
                        ForEach(systemTools) { tool in
                            toolRow(tool)
                        }
                    }
                    .padding(.top, 8)
                } label: {
                    HStack {
                        Text("系统内置工具")
                            .appFont(.caption.weight(.semibold))
                        Spacer()
                        Text("\(systemCallCount) 次")
                            .appFont(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if !unusedPlugins.isEmpty {
                DisclosureGroup(isExpanded: $showsUnusedPlugins) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(unusedPlugins) { plugin in
                            HStack {
                                Text(plugin.displayName)
                                    .appFont(.caption)
                                Spacer()
                                Text("未调用")
                                    .appFont(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.top, 8)
                } label: {
                    Text("已启用但未调用（\(unusedPlugins.count)）")
                        .appFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).stroke(AppPalette.ai.opacity(0.22)) }
    }

    private var totalCallCount: Int {
        usage.tools.reduce(0) { $0 + $1.callCount }
    }

    private var systemCallCount: Int {
        systemTools.reduce(0) { $0 + $1.callCount }
    }

    private var externalTools: [TaskCapabilityUsageSummary.Tool] {
        usage.tools.filter(isExternalTool)
    }

    private var systemTools: [TaskCapabilityUsageSummary.Tool] {
        usage.tools.filter { !isExternalTool($0) }
    }

    private var usedPlugins: [UsedPlugin] {
        var totals: [String: Int] = [:]
        for tool in externalTools where resolvedPluginName(for: tool) != nil {
            guard let name = resolvedPluginName(for: tool) else { continue }
            totals[name, default: 0] += tool.callCount
        }
        return totals.map { UsedPlugin(id: $0.key, name: $0.key, callCount: $0.value) }
            .sorted { lhs, rhs in
                lhs.callCount == rhs.callCount ? lhs.name < rhs.name : lhs.callCount > rhs.callCount
            }
    }

    private var unusedPlugins: [TaskCapabilityUsageSummary.Plugin] {
        let names = Set(usedPlugins.map(\.name))
        return usage.plugins.filter { !names.contains($0.displayName) }
    }

    private func usageFact(value: Int, label: String, systemImage: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: systemImage)
                .appFont(.caption)
                .foregroundStyle(AppPalette.ai)
            VStack(alignment: .leading, spacing: 1) {
                Text(String(value)).appFont(.callout.weight(.semibold)).monospacedDigit()
                Text(label).appFont(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background(AppPalette.surfaceSubtle.opacity(0.7), in: RoundedRectangle(cornerRadius: 9))
    }

    private func usedPluginCard(_ plugin: UsedPlugin) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "puzzlepiece.extension.fill")
                .foregroundStyle(AppPalette.ai)
                .frame(width: 26, height: 26)
                .background(AppPalette.ai.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 2) {
                Text(plugin.name).appFont(.caption.weight(.semibold)).lineLimit(1)
                Text("实际调用 \(plugin.callCount) 次")
                    .appFont(.caption2)
                    .foregroundStyle(AppPalette.ai)
            }
            Spacer(minLength: 0)
        }
        .padding(9)
        .background(AppPalette.surfaceSubtle.opacity(0.6), in: RoundedRectangle(cornerRadius: 9))
    }

    private func toolRow(_ tool: TaskCapabilityUsageSummary.Tool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: toolIcon(tool.status))
                .appFont(.caption.weight(.semibold))
                .foregroundStyle(toolColor(tool.status))
                .frame(width: 26, height: 26)
                .background(toolColor(tool.status).opacity(0.10), in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(tool.displayName).appFont(.callout.weight(.medium)).lineLimit(1)
                    if tool.callCount > 1 {
                        Text("×\(tool.callCount)").appFont(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    }
                }
                Text(resolvedPluginName(for: tool).map { "插件 · \($0)" } ?? routeTitle(tool.route))
                    .appFont(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(toolStatus(tool.status))
                .appFont(.caption2.weight(.semibold))
                .foregroundStyle(toolColor(tool.status))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(toolColor(tool.status).opacity(0.09), in: Capsule())
        }
        .padding(.vertical, 5)
    }

    private func isExternalTool(_ tool: TaskCapabilityUsageSummary.Tool) -> Bool {
        if tool.pluginID?.nonEmptyTaskDetail != nil || tool.pluginName?.nonEmptyTaskDetail != nil { return true }
        return ["external_mcp", "mcp", "plugin", "capability", "project"]
            .contains(tool.route.lowercased())
    }

    private func resolvedPluginName(for tool: TaskCapabilityUsageSummary.Tool) -> String? {
        let candidates = [tool.pluginID, tool.pluginName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyTaskDetail }
        if let plugin = usage.plugins.first(where: { plugin in
            let identifiers = [plugin.id, plugin.key, plugin.componentKey, plugin.displayName]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyTaskDetail }
            return !Set(identifiers).isDisjoint(with: candidates)
        }) {
            return plugin.displayName
        }
        return tool.pluginName?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyTaskDetail
    }

    private func toolStatus(_ status: String) -> String {
        switch status.lowercased() {
        case "succeeded", "completed": "成功"
        case "failed": "失败"
        case "needs_review": "待确认"
        case "cancelled", "canceled": "已取消"
        default: "进行中"
        }
    }

    private func routeTitle(_ route: String) -> String {
        switch route.lowercased() {
        case "external_mcp", "mcp": "外部 MCP 工具"
        case "plugin", "capability": "插件能力"
        case "project": "项目工具"
        default: "系统内置工具"
        }
    }

    private func toolIcon(_ status: String) -> String {
        switch status.lowercased() {
        case "succeeded", "completed": "checkmark"
        case "failed", "cancelled", "canceled": "exclamationmark"
        case "needs_review": "questionmark"
        default: "arrow.triangle.2.circlepath"
        }
    }

    private func toolColor(_ status: String) -> Color {
        switch status.lowercased() {
        case "succeeded", "completed": .green
        case "failed", "cancelled", "canceled": .red
        case "needs_review": .orange
        default: AppPalette.ai
        }
    }
}
