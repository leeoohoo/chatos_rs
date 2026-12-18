import ChatOSCore
import Foundation
import SwiftUI

struct MessageTaskWorkspaceSheet: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var viewModel: MessageTaskWorkspaceViewModel
    @State private var showsGraphOverview = true
    let onClose: () -> Void

    init(
        viewModel: MessageTaskWorkspaceViewModel,
        onClose: @escaping () -> Void
    ) {
        _viewModel = StateObject(wrappedValue: viewModel)
        self.onClose = onClose
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            GeometryReader { viewport in
                VStack(spacing: 0) {
                    if let graph = viewModel.displayGraph, graph.hasOverview {
                        ScrollView { graphOverview(graph) }
                            .frame(height: showsGraphOverview ? min(190, viewport.size.height * 0.28) : 48)
                        Divider()
                    }
                    content
                        .workspaceFill()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.locale, model.interfaceLocale)
        .background(Color(nsColor: .windowBackgroundColor))
        .confirmationDialog(
            model.localized("停止这个任务？", english: "Stop this task?"),
            isPresented: Binding(
                get: { viewModel.cancellationCandidate != nil },
                set: { isPresented in
                    guard !isPresented,
                          viewModel.cancellationCandidate != nil else { return }
                    viewModel.dismissCancellation()
                }
            ),
            titleVisibility: .visible
        ) {
            Button(model.localized("停止任务", english: "Stop Task"), role: .destructive) {
                viewModel.confirmCancellation()
            }
            Button(model.localized("继续执行", english: "Keep Running"), role: .cancel) {
                viewModel.dismissCancellation()
            }
        } message: {
            Text(model.localized(
                "将终止当前执行。浏览器点击、导出或文件操作可能已经发生，系统不会自动重试。",
                english: "This stops the current execution. Browser clicks, exports, or file operations may already have happened and will not be retried automatically."
            ))
        }
        .task { viewModel.load() }
        .onExitCommand(perform: onClose)
        .onDisappear {
            viewModel.stop()
        }
    }

    private func graphOverview(_ graph: MessageTaskGraphSnapshot) -> some View {
        DisclosureGroup(isExpanded: $showsGraphOverview) {
            VStack(alignment: .leading, spacing: 10) {
                if let goal = graph.goal {
                    overviewField(
                        model.localized("总体目标", english: "Overall Goal"),
                        value: goal
                    )
                }
                if let rationale = graph.decompositionRationale {
                    overviewField(
                        model.localized("模块拆分依据", english: "Decomposition Rationale"),
                        value: rationale
                    )
                }
                if let finalTaskID = graph.finalDeliveryTaskID,
                   let finalTask = graph.nodes.first(where: { $0.id == finalTaskID })?.task {
                    HStack(spacing: 8) {
                        Label(
                            model.localized("最终交付", english: "Final Delivery"),
                            systemImage: "flag.checkered"
                        )
                        .appFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        Text(finalTask.title)
                            .appFont(.caption.weight(.medium))
                    }
                }
            }
            .padding(.top, 10)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "map.fill")
                    .foregroundStyle(AppPalette.ai)
                    .frame(width: 28, height: 28)
                    .background(AppPalette.aiSoft, in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.localized("总体方案", english: "Overall Plan"))
                        .appFont(.subheadline.weight(.semibold))
                    Text(model.localized("任务如何拆分，以及最终由哪个节点交付", english: "How work is decomposed and which node owns delivery"))
                        .appFont(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(AppPalette.ai.opacity(0.045))
    }

    private func overviewField(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .appFont(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .appFont(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Button(action: onClose) {
                Image(systemName: "chevron.left")
                    .frame(width: 30, height: 30)
                    .background(AppPalette.inputSurface, in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .help(model.localized(
                "关闭任务流程图并返回当前聊天",
                english: "Close the task flow and return to the current chat"
            ))
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .appFont(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(AppPalette.ai, in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text("任务图").appFont(.title3.weight(.semibold))
                Text(viewModel.turn.userMessage.text)
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if let graph = viewModel.displayGraph {
                StatusCapsule(title: "任务 \(graph.nodes.count)", color: .secondary)
                StatusCapsule(title: "依赖 \(graph.edges.count)", color: .secondary)
            }
            Picker("图模式", selection: $viewModel.displayMode) {
                Text("精简图").tag(MessageTaskGraphDisplayMode.reduced)
                Text("完整图").tag(MessageTaskGraphDisplayMode.full)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 150)
            Button("刷新", systemImage: "arrow.clockwise", action: viewModel.refresh)
                .labelStyle(.iconOnly)
                .help("刷新任务图")
            if viewModel.hasCancellableTask {
                Button(
                    viewModel.isCancelling ? "正在停止…" : "停止任务",
                    systemImage: "stop.circle"
                ) {
                    viewModel.requestCancellation()
                }
                .disabled(viewModel.isCancelling)
                .tint(.red)
                .labelStyle(.iconOnly)
            }
            Button("关闭", systemImage: "xmark", action: onClose)
                .labelStyle(.iconOnly)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(AppPalette.surface)
    }

    @ViewBuilder
    private var content: some View {
        if !viewModel.executionActivity.isEmpty {
            GeometryReader { viewport in
                VStack(spacing: 0) {
                    TaskExecutionActivityView(viewModel: viewModel)
                        .frame(height: min(executionActivityHeight, viewport.size.height * 0.3))
                    Divider()
                    graphContent
                        .workspaceFill()
                }
            }
        } else {
            graphContent
        }
    }

    private var executionActivityHeight: CGFloat {
        let visibleRowCount = min(viewModel.executionActivity.count, 3)
        guard visibleRowCount > 0 else { return 88 }

        let headerHeight: CGFloat = 45
        let verticalContentPadding: CGFloat = 28
        let rowHeight: CGFloat = 42
        let rowSpacing = CGFloat(max(0, visibleRowCount - 1)) * 10
        return min(
            220,
            headerHeight + verticalContentPadding + CGFloat(visibleRowCount) * rowHeight + rowSpacing
        )
    }

    @ViewBuilder
    private var graphContent: some View {
        Group {
            if (viewModel.isLoading && viewModel.graph == nil)
                || viewModel.isAwaitingInitialGraph {
                ProgressView("正在同步真实任务图…")
            } else if let error = viewModel.errorMessage, viewModel.graph == nil {
                ContentUnavailableView {
                    Label("任务图加载失败", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("重试", action: viewModel.load)
                }
            } else if let graph = viewModel.displayGraph, !graph.nodes.isEmpty {
                GeometryReader { viewport in
                    if viewport.size.width >= 900 {
                        HSplitView {
                            graphCanvas(graph).frame(minWidth: 350)
                            MessageTaskInspectorView(viewModel: viewModel)
                                .frame(minWidth: 380, idealWidth: 440, maxWidth: 520)
                        }
                    } else {
                        // NSSplitView can position an oversized inspector outside the
                        // chat viewport while measuring its intrinsic content size.
                        // Keep the compact layout entirely within SwiftUI's proposal.
                        VStack(spacing: 0) {
                            graphCanvas(graph)
                                .frame(width: viewport.size.width, height: viewport.size.height * 0.45)
                                .clipped()
                            Divider()
                            GeometryReader { inspectorViewport in
                                MessageTaskInspectorView(viewModel: viewModel, fillsAvailableWidth: true)
                                    .frame(width: inspectorViewport.size.width, height: inspectorViewport.size.height)
                                    .clipped()
                            }
                        }
                        .frame(width: viewport.size.width, height: viewport.size.height)
                    }
                }
            } else {
                ContentUnavailableView(
                    "当前消息没有任务图",
                    systemImage: "point.3.connected.trianglepath.dotted",
                    description: Text("AI 尚未通过任务工具为这条消息创建任务节点。")
                )
            }
        }
        .workspaceFill()
    }

    private func graphCanvas(_ graph: MessageTaskGraphSnapshot) -> some View {
        MessageTaskGraphCanvas(
            graph: graph,
            selectedTaskID: viewModel.selectedTaskID,
            onSelect: viewModel.select,
            onStop: { viewModel.requestCancellation(for: $0) },
            onStartWithoutTerminal: viewModel.startWithoutTerminal
        )
    }
}

private extension MessageTaskGraphSnapshot {
    var hasOverview: Bool {
        goal?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || decompositionRationale?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || finalDeliveryTaskID != nil
    }
}

private struct TaskExecutionActivityView: View {
    @ObservedObject var viewModel: MessageTaskWorkspaceViewModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("AI 执行过程", systemImage: "sparkles")
                    .appFont(.headline)
                Spacer()
                StatusCapsule(
                    title: "\(viewModel.executionActivity.count) 条记录",
                    color: AppPalette.ai
                )
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            Divider()

            ScrollView {
                if viewModel.executionActivity.isEmpty {
                    Text("正在等待 AI 返回执行进度…")
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(viewModel.executionActivity) { update in
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: icon(update.status))
                                    .appFont(.caption.weight(.semibold))
                                    .foregroundStyle(color(update.status))
                                    .frame(width: 18, height: 18)
                                    .background(color(update.status).opacity(0.12), in: Circle())
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(update.title).appFont(.callout.weight(.medium))
                                        Spacer(minLength: 12)
                                        if let date = ISO8601DateFormatter().date(from: update.timestamp) {
                                            Text(date, style: .time)
                                                .appFont(.caption2.monospacedDigit())
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    if let detail = update.detail, !detail.isEmpty {
                                        Text(detail)
                                            .appFont(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                            }
                            .padding(10)
                            .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 9))
                            .overlay { RoundedRectangle(cornerRadius: 9).stroke(AppPalette.border.opacity(0.5)) }
                        }
                    }
                    .padding(14)
                }
            }
        }
        .background(AppPalette.canvas)
    }

    private func icon(_ status: String) -> String {
        switch status.lowercased() {
        case "completed": "checkmark"
        case "failed", "cancelled": "exclamationmark"
        default: "arrow.triangle.2.circlepath"
        }
    }

    private func color(_ status: String) -> Color {
        switch status.lowercased() {
        case "completed": .green
        case "failed", "cancelled": .red
        default: AppPalette.ai
        }
    }
}
