import ChatOSAPI
import ChatOSConnector
import SwiftUI

struct DeviceHistoryView: View {
    @EnvironmentObject private var app: AppModel
    let owner: String
    @State private var busy = false
    @State private var failed = false
    @State private var query = ""
    @State private var applied = ""
    @State private var offsets = [0]
    @State private var page: Page?

    private struct Page: Decodable {
        struct Entry: Decodable, Identifiable {
            let id, conversation, role, text, created_at: String
        }
        let total: Int
        let entries: [Entry]
        let more: Bool
    }

    var body: some View {
        LocalConnectorCard(
            app.localized("本机历史归档", english: "Local history archive"),
            subtitle: app.localized("只能查阅已保存在本机的归档，不参与总结和同步。",
                                    english: "Read-only copy of eligible legacy messages. Excluded from summaries and sync."),
            systemImage: "archivebox"
        ) {
            HStack {
                TextField(app.localized("搜索归档", english: "Search archive"), text: $query)
                Button(app.localized("搜索", english: "Search")) { Task { await load(query) } }
                if busy { ProgressView().controlSize(.small) }
            }
            if failed {
                Text(app.localized("无法读取本机归档，请重试。",
                                   english: "Unable to read the local archive."))
                    .foregroundStyle(.orange)
            }
            if let page {
                HStack {
                    Text(app.localized("归档消息 \(page.total)", english: "Archived messages \(page.total)"))
                    if offsets.count > 1 {
                        Button(app.localized("上一页", english: "Previous")) {
                            Task { await load(applied, pages: Array(offsets.dropLast())) }
                        }
                    }
                    if page.more {
                        Button(app.localized("下一页", english: "Next")) {
                            Task { await load(applied, pages: offsets + [(offsets.last ?? 0) + page.entries.count]) }
                        }
                    }
                    Button(app.localized("收起", english: "Close")) { self.page = nil; query = "" }
                }
                if page.entries.isEmpty { Text(app.localized("暂无匹配记录", english: "No results")) }
                ForEach(page.entries) { entry in
                    DisclosureGroup {
                        Text(entry.conversation).font(.caption).textSelection(.enabled)
                        Text(verbatim: entry.text).textSelection(.enabled)
                    } label: {
                        Text(verbatim: "\(entry.created_at) · \(entry.role) · \(entry.text.prefix(52))").lineLimit(1)
                    }
                }
            }
        }
        .disabled(busy)
    }

    private func load(_ term: String, pages: [Int] = [0]) async {
        guard !busy, let host = app.localAgentHost, app.authenticatedUserID == owner else { return }
        busy = true
        failed = false
        defer { busy = false }
        do {
            func command(_ action: [String: Any]) async throws -> [String: Any] {
                guard app.authenticatedUserID == owner else { throw CancellationError() }
                let data = try JSONSerialization.data(withJSONObject: [
                    "type": "device_transfer", "tenant_id": owner, "action": action,
                ])
                let response = try await host.request(command: data)
                guard app.authenticatedUserID == owner,
                      let reply = try JSONSerialization.jsonObject(with: response) as? [String: Any],
                      reply["type"] as? String == "device_transfer",
                      let result = reply["result"] as? [String: Any],
                      let status = result["status"] as? [String: Any] else { throw ChatOSAPIError.invalidResponse }
                return status
            }
            let status = try await command(["kind": "history", "query": term, "offset": pages.last ?? 0])
            page = try JSONDecoder().decode(Page.self, from: JSONSerialization.data(withJSONObject: status))
            offsets = pages
            applied = term
            query = term
        } catch {
            failed = true
        }
    }
}
