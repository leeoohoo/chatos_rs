import AppKit
import ChatOSCore
import SwiftUI

struct MediaStudioWorkflowWorkspace: View {
    @ObservedObject var viewModel: MediaStudioViewModel
    @State private var confirmsWorkflowDeletion = false
    @State private var resultImagePreview: MediaStudioImagePreviewRequest?
    @State private var resultVideoPreview: MediaStudioVideoPreviewRequest?

    var body: some View {
        Group {
            if viewModel.selectedWorkflow == nil {
                workflowList
            } else {
                workflowEditor
            }
        }
        .overlay(alignment: .bottom) {
            if let message = viewModel.errorMessage {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(message).font(.callout).textSelection(.enabled)
                    Button(action: viewModel.dismissError) {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.plain)
                }
                .foregroundStyle(.red)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                .shadow(radius: 8, y: 3)
                .padding(.bottom, 14)
            }
        }
        .confirmationDialog(
            "确定删除这个工作流？",
            isPresented: $confirmsWorkflowDeletion,
            titleVisibility: .visible
        ) {
            Button("删除工作流", role: .destructive, action: viewModel.deleteSelectedWorkflow)
            Button("取消", role: .cancel) {}
        } message: {
            Text("工作流配置和已上传的节点图片会从本机删除；生成记录不受影响。")
        }
        .sheet(item: $resultImagePreview) { request in
            MediaStudioImagePreview(request: request)
        }
        .sheet(item: $resultVideoPreview) { request in
            MediaStudioVideoPreview(item: request)
        }
    }

    private var workflowList: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("工作流")
                        .font(.system(size: 28, weight: .bold))
                    Text("保存并运行由文本、图片和视频节点组成的创作流程。")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: viewModel.createWorkflow) {
                    Label("新建工作流", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.isSavingWorkflow || viewModel.isLoadingModels)
            }

            if viewModel.isLoadingWorkflows {
                Spacer()
                ProgressView("正在读取工作流…")
                    .frame(maxWidth: .infinity)
                Spacer()
            } else if viewModel.workflows.isEmpty {
                ContentUnavailableView {
                    Label("还没有工作流", systemImage: "point.3.connected.trianglepath.dotted")
                } description: {
                    Text("从节点库添加并连接需要的节点。")
                } actions: {
                    Button("新建工作流", action: viewModel.createWorkflow)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 260), spacing: 16)],
                        spacing: 16
                    ) {
                        ForEach(viewModel.workflows) { workflow in
                            workflowCard(workflow)
                        }
                    }
                    .padding(.bottom, 20)
                }
            }
        }
        .padding(28)
    }

    private func workflowCard(_ workflow: MediaStudioWorkflow) -> some View {
        Button { viewModel.openWorkflow(workflow) } label: {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.purple)
                        .frame(width: 38, height: 38)
                        .background(.purple.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    Spacer()
                    Text(workflow.updatedAt, style: .relative)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                Text(workflow.name)
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                HStack(spacing: 7) {
                    ForEach(workflow.nodes.prefix(6)) { node in
                        Image(systemName: node.kind.workflowIcon)
                            .font(.caption)
                            .foregroundStyle(node.kind.workflowColor)
                    }
                    if workflow.nodes.count > 6 { Text("+") }
                    Spacer()
                    Text("\(workflow.nodes.count) 个节点")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, minHeight: 155, alignment: .leading)
            .background(.background.opacity(0.92), in: RoundedRectangle(cornerRadius: 16))
            .overlay {
                RoundedRectangle(cornerRadius: 16)
                    .stroke(.quaternary, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }

    private var workflowEditor: some View {
        VStack(spacing: 0) {
            editorToolbar
            Divider()
            GeometryReader { viewport in
                if let workflow = viewModel.selectedWorkflow {
                    HStack(spacing: 0) {
                        MediaStudioWorkflowCanvas(workflow: workflow, viewModel: viewModel)
                        Divider()
                        inspector(workflow)
                            .frame(width: min(360, max(210, viewport.size.width * 0.29)))
                    }
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var editorToolbar: some View {
        HStack(spacing: 12) {
            Button(action: viewModel.closeWorkflow) {
                Image(systemName: "chevron.left")
            }
            .help("返回工作流列表")
            .disabled(viewModel.isRunningWorkflow || viewModel.isSavingWorkflow || viewModel.isEditingWorkflow)

            if viewModel.isEditingWorkflow {
                TextField("工作流名称", text: workflowName)
                    .textFieldStyle(.plain)
                    .font(.system(size: 17, weight: .semibold))
                    .frame(maxWidth: 360)
                    .disabled(!viewModel.canEditWorkflow)
            } else {
                Text(viewModel.selectedWorkflow?.name ?? "")
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
            }
            Spacer()
            if viewModel.isSavingWorkflow {
                ProgressView().controlSize(.small)
            } else if viewModel.workflowSavedAt != nil, !viewModel.isRunningWorkflow {
                Label("已保存", systemImage: "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if viewModel.isEditingWorkflow {
                Button("取消编辑", action: viewModel.cancelWorkflowEditing)
                    .disabled(!viewModel.canEditWorkflow)
                Button("保存", action: viewModel.saveSelectedWorkflow)
                    .buttonStyle(.borderedProminent)
                    .disabled(!viewModel.canEditWorkflow)
            } else if viewModel.isRunningWorkflow {
                Button("停止", action: viewModel.cancelWorkflowRun)
                    .tint(.red)
            } else {
                Button("编辑", action: viewModel.beginWorkflowEditing)
                    .disabled(viewModel.isSavingWorkflow)
                Button(action: viewModel.runSelectedWorkflow) {
                    Label("运行工作流", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.isLoadingModels || viewModel.isLoadingHistory || viewModel.isSavingWorkflow)
                Menu {
                    Button("删除工作流", role: .destructive) { confirmsWorkflowDeletion = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuIndicator(.hidden)
                .accessibilityLabel("工作流操作")
                .disabled(viewModel.isSavingWorkflow)
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 58)
        .background(.bar)
    }

    private func inspector(_ workflow: MediaStudioWorkflow) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                let graph = workflow.resolvedGraph
                if viewModel.selectedWorkflowNodeID == graph.startID {
                    inspectorTitle("开始", subtitle: "运行时从这里进入已连接的分支。")
                } else if viewModel.selectedWorkflowNodeID == graph.endID {
                    inspectorTitle("结束", subtitle: "汇总各分支交付的文本、图片和视频。")
                    inputOrder(for: graph.endID, in: workflow)
                    nodeResult(viewModel.workflowNodeStates[graph.endID])
                } else if let node = viewModel.selectedWorkflowNode {
                    nodeInspector(node, in: workflow)
                } else {
                    Text("选择一个节点查看详情").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
        }
        .background(.background.opacity(0.75))
    }

    @ViewBuilder
    private func nodeInspector(_ node: MediaStudioWorkflowNode, in workflow: MediaStudioWorkflow) -> some View {
        if node.kind == .aggregate {
            inspectorTitle("聚合节点", subtitle: "等待输入完成，并按下方顺序汇集结果。")
            inputOrder(for: node.id, in: workflow)
            nodeResult(viewModel.workflowNodeStates[node.id])
        } else {
            inspectorTitle(node.kind.workflowTitle, subtitle: modelName(node.modelConfigID))
            nodeResult(viewModel.workflowNodeStates[node.id])
            if viewModel.isEditingWorkflow {
                nodeFields(node, in: workflow)
                    .disabled(!viewModel.canEditWorkflow)
            } else {
                fieldLabel("节点提示词")
                Text(node.prompt).textSelection(.enabled)
                if node.kind == .image {
                    LabeledContent("图片尺寸", value: node.imageSize)
                } else if node.kind == .video {
                    LabeledContent("视频设置", value: "\(node.videoSize) · \(node.videoRatio) · \(node.videoSeconds) 秒")
                }
                if !node.referenceImages.isEmpty {
                    fieldLabel("节点参考图")
                    ForEach(node.referenceImages) { reference in
                        Label(reference.name, systemImage: "photo").lineLimit(1)
                    }
                }
            }
        }
        if viewModel.isEditingWorkflow {
            Divider()
            Button("删除节点", role: .destructive, action: viewModel.removeSelectedWorkflowNode)
                .disabled(!viewModel.canEditWorkflow || workflow.nodes.count <= 1)
        }
    }

    private func nodeFields(_ node: MediaStudioWorkflowNode, in workflow: MediaStudioWorkflow) -> some View {
        Group {
            fieldLabel("节点类型")
            Picker("节点类型", selection: Binding(
                get: { node.kind },
                set: { viewModel.changeSelectedWorkflowNodeKind($0) }
            )) {
                Text("文本").tag(MediaStudioWorkflowNodeKind.text)
                Text("图片").tag(MediaStudioWorkflowNodeKind.image)
                Text("视频").tag(MediaStudioWorkflowNodeKind.video)
            }
            .labelsHidden()
            .pickerStyle(.segmented)

            fieldLabel("模型")
            let models = viewModel.workflowModels(for: node.kind)
            Picker("模型", selection: nodeModelID) {
                if !models.contains(where: { $0.id == node.modelConfigID }) {
                    Text(models.isEmpty ? "暂无可用模型" : "请重新选择模型").tag(node.modelConfigID)
                }
                ForEach(models) { model in Text(model.name).tag(model.id) }
            }
            .labelsHidden()
            .disabled(models.isEmpty || viewModel.isLoadingModels)
            if models.isEmpty && !viewModel.isLoadingModels {
                Text("请在 AI 模型配置中刷新供应商，确认已提供此类型的模型。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            fieldLabel("节点提示词")
            TextEditor(text: nodePrompt)
                .multilineFormInputStyle()
                .frame(minHeight: 144)

            if node.kind == .image {
                fieldLabel("图片尺寸")
                Picker("图片尺寸", selection: imageSize) {
                    ForEach(["auto", "1024x1024", "1536x1024", "1024x1536"], id: \.self) { Text($0) }
                }
                .labelsHidden()
            } else if node.kind == .video {
                videoOptions
                if node.referenceImages.isEmpty {
                    videoFirstFrame(node, in: workflow)
                }
            }

            imageSection(references: node.referenceImages, nodeID: node.id)
        }
    }

    @ViewBuilder
    private func videoFirstFrame(_ node: MediaStudioWorkflowNode, in workflow: MediaStudioWorkflow) -> some View {
        let candidates = (try? workflow.imageInputsByNode()[node.id]) ?? []
        if !candidates.isEmpty || node.videoFirstFrameSourceID != nil {
            fieldLabel("上游首帧")
            Picker("上游首帧", selection: Binding(
                get: { node.videoFirstFrameSourceID },
                set: { value in viewModel.editSelectedNode { $0.videoFirstFrameSourceID = value } }
            )) {
                Text(candidates.count > 1 ? "选择图片节点" : "自动").tag(nil as UUID?)
                if let selected = node.videoFirstFrameSourceID, !candidates.contains(selected) {
                    Text("原连线已断开").tag(Optional(selected))
                }
                ForEach(candidates, id: \.self) { source in
                    Text(nodeName(source, in: workflow)).tag(Optional(source))
                }
            }
            .labelsHidden()
        }
    }

    @ViewBuilder
    private func inputOrder(for id: UUID, in workflow: MediaStudioWorkflow) -> some View {
        let edges = workflow.resolvedGraph.incomingEdges(to: id)
        if !edges.isEmpty {
            fieldLabel("输入顺序")
            ForEach(Array(edges.enumerated()), id: \.element.id) { index, edge in
                HStack {
                    Text("\(index + 1). \(nodeName(edge.sourceID, in: workflow))")
                        .font(.caption)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if viewModel.isEditingWorkflow {
                        Button("上移输入", systemImage: "arrow.up") {
                            viewModel.reorderWorkflowInput(edge, by: -1)
                        }
                        .disabled(index == 0 || !viewModel.canEditWorkflow)
                        Button("下移输入", systemImage: "arrow.down") {
                            viewModel.reorderWorkflowInput(edge, by: 1)
                        }
                        .disabled(index == edges.count - 1 || !viewModel.canEditWorkflow)
                    }
                }
                .labelStyle(.iconOnly)
                .controlSize(.small)
            }
        }
    }

    private func nodeName(_ id: UUID, in workflow: MediaStudioWorkflow) -> String {
        if id == workflow.resolvedGraph.startID { return "开始" }
        guard let index = workflow.nodes.firstIndex(where: { $0.id == id }) else { return "节点" }
        return "\(index + 1) · \(workflow.nodes[index].kind.workflowTitle)"
    }

    @ViewBuilder
    private func nodeResult(_ state: MediaStudioViewModel.WorkflowNodeState?) -> some View {
        switch state {
        case let .running(progress):
            resultContainer {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(progress ?? "正在运行…")
                }
            }
        case let .completed(.text(text)):
            resultContainer {
                ScrollView {
                    Text(text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
            }
        case let .completed(.images(item)):
            resultContainer { imageResults(item) }
        case let .completed(.video(item)):
            resultContainer { videoResult(item) }
        case let .completed(.outputs(outputs)):
            resultContainer { collectedResults(outputs) }
        case let .blocked(outputs):
            resultContainer {
                Label("上游节点失败，未执行", systemImage: "minus.circle.fill")
                    .foregroundStyle(.orange)
                collectedResults(outputs)
            }
        case let .failed(message):
            resultContainer {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder
    private func collectedResults(_ outputs: MediaStudioWorkflowOutputs) -> some View {
        if !outputs.text.isEmpty { Text(outputs.text).textSelection(.enabled) }
        ForEach(outputs.images) { output in imageResults(output.value) }
        ForEach(outputs.videos) { output in videoResult(output.value) }
    }

    private func imageResults(_ item: MediaStudioImageHistoryItem) -> some View {
        ForEach(Array(item.images.enumerated()), id: \.element.id) { index, asset in
            Button {
                resultImagePreview = .init(images: item.images, selectedIndex: index)
            } label: {
                GeneratedMediaAssetView(asset: asset, compact: true)
            }
            .buttonStyle(.plain)
            .help("放大查看图片")
        }
    }

    private func videoResult(_ item: MediaStudioVideoHistoryItem) -> some View {
        Button {
            resultVideoPreview = .init(item)
        } label: {
            Label("播放生成视频", systemImage: "play.rectangle.fill")
        }
    }

    private func resultContainer<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            fieldLabel("本次运行结果")
            content()
        }
        .padding(12)
        .background(.quaternary.opacity(0.24), in: RoundedRectangle(cornerRadius: 10))
    }

    private var videoOptions: some View {
        Group {
            fieldLabel("视频尺寸")
            Picker("视频尺寸", selection: videoSize) {
                ForEach(MediaStudioWorkflowValidator.supportedVideoSizes, id: \.self) { Text($0) }
            }
            .labelsHidden()
            fieldLabel("画面比例")
            Picker("比例", selection: videoRatio) {
                ForEach(MediaStudioWorkflowValidator.supportedVideoRatios, id: \.self) { Text($0) }
            }
            .labelsHidden()
            fieldLabel("时长")
            Stepper(
                "\(viewModel.selectedWorkflowNode?.videoSeconds ?? 4) 秒",
                value: videoSeconds,
                in: MediaStudioWorkflowValidator.supportedVideoDurationRange
            )
        }
    }

    private func imageSection(
        references: [MediaStudioWorkflowImageReference],
        nodeID: UUID
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                fieldLabel("上传图片")
                Spacer()
                Button {
                    chooseImage(nodeID: nodeID)
                } label: {
                    Label("添加", systemImage: "plus")
                }
                .disabled(viewModel.isSavingWorkflow || viewModel.isRunningWorkflow)
            }
            if references.isEmpty {
                Text("可上传图片作为这个节点的额外输入。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(references) { reference in
                    HStack {
                        Image(systemName: "photo")
                            .foregroundStyle(.purple)
                        Text(reference.name).lineLimit(1)
                        Spacer()
                        Button {
                            viewModel.removeWorkflowImage(reference.id, nodeID: nodeID)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(9)
                    .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    private func inspectorTitle(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.title3.weight(.semibold))
            Text(subtitle).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func fieldLabel(_ value: String) -> some View {
        Text(value).font(.caption.weight(.medium)).foregroundStyle(.secondary)
    }

    private func chooseImage(nodeID: UUID) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        viewModel.importWorkflowImage(from: url, nodeID: nodeID)
    }

    private func modelName(_ id: String) -> String {
        viewModel.models.first(where: { $0.id == id })?.name ?? "模型不可用"
    }

    private var workflowName: Binding<String> {
        .init(
            get: { viewModel.selectedWorkflow?.name ?? "" },
            set: { value in viewModel.editSelectedWorkflow { $0.name = value } }
        )
    }

    private var nodePrompt: Binding<String> {
        .init(
            get: { viewModel.selectedWorkflowNode?.prompt ?? "" },
            set: { value in viewModel.editSelectedNode { $0.prompt = value } }
        )
    }

    private var nodeModelID: Binding<String> {
        .init(
            get: { viewModel.selectedWorkflowNode?.modelConfigID ?? "" },
            set: { value in viewModel.editSelectedNode { $0.modelConfigID = value } }
        )
    }

    private var imageSize: Binding<String> {
        .init(
            get: { viewModel.selectedWorkflowNode?.imageSize ?? "1024x1024" },
            set: { value in viewModel.editSelectedNode { $0.imageSize = value } }
        )
    }

    private var videoSize: Binding<String> {
        .init(
            get: {
                viewModel.selectedWorkflowNode?.videoSize
                    ?? MediaStudioWorkflowValidator.supportedVideoSizes[0]
            },
            set: { value in viewModel.editSelectedNode { $0.videoSize = value } }
        )
    }

    private var videoRatio: Binding<String> {
        .init(
            get: { viewModel.selectedWorkflowNode?.videoRatio ?? "16:9" },
            set: { value in viewModel.editSelectedNode { $0.videoRatio = value } }
        )
    }

    private var videoSeconds: Binding<Int> {
        .init(
            get: { viewModel.selectedWorkflowNode?.videoSeconds ?? 4 },
            set: { value in viewModel.editSelectedNode { $0.videoSeconds = value } }
        )
    }
}
