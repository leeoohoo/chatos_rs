import SwiftUI

struct AgentTeamHeader: View {
    let name: String
    let isRunning: Bool
    let isStopping: Bool
    var includesTasks = false
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: "person.3.fill")
                .appFont(.headline)
                .foregroundStyle(AppPalette.ai)
                .frame(width: 34, height: 34)
                .background(AppPalette.aiSoft, in: RoundedRectangle(cornerRadius: 10))
            Text(name)
                .appFont(.headline.weight(.semibold))
                .lineLimit(1)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            if isRunning || isStopping {
                AgentTeamRunControls(isStopping: isStopping, includesTasks: includesTasks, onStop: onStop)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }
}

struct AgentTeamRunControls: View {
    let isStopping: Bool
    var includesTasks = false
    let onStop: () -> Void

    var body: some View {
        Button(role: .destructive, action: onStop) {
            Label(includesTasks ? "停止回复和任务" : "停止回复", systemImage: "stop.fill")
                .appFont(.body)
                .opacity(isStopping ? 0 : 1)
                .overlay { if isStopping { ProgressView().controlSize(.small) } }
        }
        .disabled(isStopping)
        .help(includesTasks ? "停止本团队正在进行的回复和任务" : "停止本团队正在进行的回复")
        .labelStyle(.titleAndIcon)
        .buttonStyle(.bordered)
        .fixedSize(horizontal: true, vertical: false)
    }
}
