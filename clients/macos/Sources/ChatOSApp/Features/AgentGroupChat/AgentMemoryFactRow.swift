import ChatOSAPI
import ChatOSCore
import SwiftUI

struct AgentMemoryFactRow: View {
    @Environment(\.chatLanguage) private var language
    @State private var showingSources = false
    let fact: MemoryReviewFact
    let scopeName: String
    let edit: () -> Void
    let forget: () -> Void
    let change: (MemoryReviewAction) -> Void

    var body: some View {
        let copy = AgentMemoryPresentation(key: fact.fact_key, value: fact.text, language: language)
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                if let heading = copy.heading {
                    Text(verbatim: heading)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Text(verbatim: copy.text)
                    .font(.body)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if fact.corrected || fact.pinned || fact.deprioritized || fact.state == "superseded" {
                    HStack {
                        if fact.pinned { Label("已固定", systemImage: "pin.fill") }
                        if fact.corrected { Text("已更正") }
                        if fact.deprioritized { Text("降低召回频率") }
                        if fact.state == "superseded" { Text("历史状态") }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Menu {
                if !fact.source_refs.isEmpty || fact.observed_at != nil {
                    Button(language.localized("查看来源", english: "View sources")) { showingSources = true }
                    Divider()
                }
                Button("更正", action: edit)
                if fact.corrected { Button("撤销更正") { change(.clearCorrection) } }
                Button(language.localized(fact.pinned ? "取消固定" : "固定", english: fact.pinned ? "Unpin" : "Pin")) {
                    change(fact.pinned ? .unpin : .pin)
                }
                Button(language.localized(fact.deprioritized ? "恢复召回优先级" : "降低召回优先级",
                                          english: fact.deprioritized ? "Restore priority" : "Lower priority")) {
                    change(fact.deprioritized ? .restorePriority : .deprioritize)
                }
                Divider()
                Button("遗忘", role: .destructive, action: forget)
            } label: {
                Image(systemName: "ellipsis.circle").accessibilityLabel("记忆操作")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .popover(isPresented: $showingSources) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(language.localized("记忆来源", english: "Memory sources")).font(.headline)
                    LabeledContent(language.localized("记忆范围", english: "Scope"), value: scopeName)
                    if !fact.source_refs.isEmpty {
                        let count = Set(fact.source_refs).count
                        LabeledContent(language.localized("整理依据", english: "Based on"),
                                       value: language.localized("\(count) 条记录", english: "\(count) records"))
                    }
                    if let date = AgentMemoryPresentation.sourceDate(fact.observed_at, language: language) {
                        LabeledContent(language.localized("最近一条记录", english: "Latest record"), value: date)
                    }
                }
                .frame(minWidth: 280)
                .padding(18)
            }
        }
        .padding(.vertical, 9)
    }
}
