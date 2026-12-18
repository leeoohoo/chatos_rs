import ChatOSCore
import SwiftUI

struct MediaStudioWorkflowCanvasLayout {
    static let cardWidth: CGFloat = 182
    static let cardHeight: CGFloat = 106
    static let endpointWidth: CGFloat = 94
    static let endpointHeight: CGFloat = 36

    var centers: [UUID: CGPoint]
    let disconnected: Set<UUID>
    let startID: UUID
    let endID: UUID

    init(workflow: MediaStudioWorkflow) {
        let graph = workflow.resolvedGraph
        startID = graph.startID
        endID = graph.endID
        let ids = [startID] + workflow.nodes.map(\.id) + [endID]
        let outgoing = Dictionary(grouping: graph.edges, by: \.sourceID)
        let incoming = Dictionary(grouping: graph.edges, by: \.targetID)
        let fromStart = Self.reachable(startID, through: outgoing, along: \.targetID)
        let toEnd = Self.reachable(endID, through: incoming, along: \.sourceID)
        disconnected = Set(ids).subtracting(fromStart.intersection(toEnd))

        var levels: [UUID: Int] = [startID: 0]
        // The bounded passes also arrange incomplete drafts while connections are being edited.
        for _ in ids {
            for edge in graph.edges {
                if let level = levels[edge.sourceID] {
                    levels[edge.targetID] = max(level + 1, levels[edge.targetID, default: 0])
                }
            }
        }
        let groups = Dictionary(grouping: ids) { levels[$0, default: 1] }
        let tallestColumn = groups.values.map(\.count).max() ?? 1
        let centerY = 112 + CGFloat(tallestColumn - 1) * 77
        var centers: [UUID: CGPoint] = [:]
        for (level, group) in groups {
            for (row, id) in group.enumerated() {
                centers[id] = CGPoint(
                    x: 105 + CGFloat(level) * 272,
                    y: centerY + (CGFloat(row) - CGFloat(group.count - 1) / 2) * 154
                )
            }
        }
        for (id, position) in graph.positions {
            centers[id] = CGPoint(x: position.x, y: position.y)
        }
        self.centers = centers
    }

    func size(for id: UUID) -> CGSize {
        let isEndpoint = id == startID || id == endID
        return isEndpoint
            ? .init(width: Self.endpointWidth, height: Self.endpointHeight)
            : .init(width: Self.cardWidth, height: Self.cardHeight)
    }

    func port(on id: UUID, output: Bool) -> CGPoint? {
        centers[id].map { center in
            CGPoint(x: center.x + size(for: id).width / 2 * (output ? 1 : -1), y: center.y)
        }
    }

    func connection(for edge: MediaStudioWorkflowEdge) -> (source: CGPoint, target: CGPoint)? {
        guard let source = port(on: edge.sourceID, output: true),
              let target = port(on: edge.targetID, output: false) else { return nil }
        return (source, target)
    }

    func bounds(atLeast viewport: CGSize) -> CGSize {
        centers.reduce(viewport) { bounds, item in
            CGSize(
                width: max(bounds.width, item.value.x + size(for: item.key).width / 2 + 38),
                height: max(bounds.height, item.value.y + size(for: item.key).height / 2 + 44)
            )
        }
    }

    private static func reachable(
        _ start: UUID,
        through edges: [UUID: [MediaStudioWorkflowEdge]],
        along destination: KeyPath<MediaStudioWorkflowEdge, UUID>
    ) -> Set<UUID> {
        var remaining = [start]
        var seen: Set<UUID> = []
        while let current = remaining.popLast() {
            if seen.insert(current).inserted {
                remaining.append(contentsOf: (edges[current] ?? []).map { $0[keyPath: destination] })
            }
        }
        return seen
    }
}

struct MediaStudioWorkflowCanvas: View {
    let workflow: MediaStudioWorkflow
    @ObservedObject var viewModel: MediaStudioViewModel
    @State private var pendingSource: UUID?
    @State private var zoomOverride: CGFloat?
    @GestureState private var moving: NodeMove?

    private struct NodeMove {
        let id: UUID
        let translation: CGSize
    }

    private var graph: MediaStudioWorkflowGraph { workflow.resolvedGraph }

    var body: some View {
        GeometryReader { viewport in
            if viewModel.isEditingWorkflow && viewport.size.width >= 620 {
                HStack(spacing: 0) {
                    palette(compact: false)
                        .frame(width: 146)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .background(Color(nsColor: .controlBackgroundColor))
                    Divider()
                    canvas
                }
            } else {
                VStack(spacing: 0) {
                    if viewModel.isEditingWorkflow {
                        palette(compact: true)
                        Divider()
                    }
                    canvas
                }
            }
        }
        .onChange(of: viewModel.isEditingWorkflow) { pendingSource = nil }
        .onChange(of: workflow.id) {
            pendingSource = nil
            zoomOverride = nil
        }
        .onExitCommand { pendingSource = nil }
    }

    private func palette(compact: Bool) -> some View {
        Group {
            if compact {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) { paletteButtons }
                        .padding(10)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("节点库").font(.subheadline.weight(.semibold))
                    paletteButtons
                }
                .padding(12)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .disabled(!viewModel.canEditWorkflow)
    }

    @ViewBuilder
    private var paletteButtons: some View {
        ForEach(MediaStudioWorkflowNodeKind.allCases, id: \.self) { kind in
            Button {
                viewModel.addWorkflowNode(kind)
            } label: {
                Label(kind.workflowTitle, systemImage: kind.workflowIcon)
                    .font(.callout)
                    .foregroundStyle(kind.workflowColor)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 9)
                    .background(kind.workflowColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .draggable("workflow-node:\(kind.rawValue)")
            .help("拖到画布或连线上")
            .disabled(kind != .aggregate && viewModel.workflowModels(for: kind).isEmpty)
        }
    }

    private var canvas: some View {
        GeometryReader { viewport in
            let baseLayout = MediaStudioWorkflowCanvasLayout(workflow: workflow)
            let layout = layoutDuringDrag(baseLayout)
            let naturalSize = baseLayout.bounds(atLeast: .zero)
            let fitZoom = max(0.25, min(
                1,
                viewport.size.width / max(1, naturalSize.width),
                viewport.size.height / max(1, naturalSize.height)
            ))
            let zoom = zoomOverride ?? max(0.55, fitZoom)
            let bounds = layout.bounds(atLeast: CGSize(
                width: viewport.size.width / zoom, height: viewport.size.height / zoom
            ))
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    connections(layout)
                    ForEach(workflow.nodes) { node in
                        nodeView(id: node.id, node: node, layout: layout)
                    }
                    nodeView(id: graph.startID, node: nil, layout: layout)
                    nodeView(id: graph.endID, node: nil, layout: layout)
                }
                .frame(width: bounds.width, height: bounds.height)
                .coordinateSpace(name: "media-workflow-canvas")
                .contentShape(Rectangle())
                .dropDestination(for: String.self) { payload, location in
                    receiveDrop(payload, at: location, layout: layout)
                }
                .scaleEffect(zoom, anchor: .topLeading)
                .frame(width: bounds.width * zoom, height: bounds.height * zoom, alignment: .topLeading)
            }
            .background { DotGridSurface() }
            .background(.background)
            .overlay(alignment: .bottomTrailing) { zoomControls(zoom: zoom, fitZoom: fitZoom) }
        }
    }

    private func zoomControls(zoom: CGFloat, fitZoom: CGFloat) -> some View {
        HStack(spacing: 5) {
            Button("缩小", systemImage: "minus") { zoomOverride = max(0.25, zoom - 0.1) }
                .labelStyle(.iconOnly)
                .disabled(zoom <= 0.25)
            Button("\(Int((zoom * 100).rounded()))%") { zoomOverride = 1 }
                .help("还原到实际大小")
            Button("放大", systemImage: "plus") { zoomOverride = min(1.5, zoom + 0.1) }
                .labelStyle(.iconOnly)
                .disabled(zoom >= 1.5)
            Button("适应", systemImage: "arrow.up.left.and.arrow.down.right") {
                zoomOverride = fitZoom
            }
            .labelStyle(.iconOnly)
            .help("显示整个工作流")
        }
        .controlSize(.small)
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(12)
    }

    private func layoutDuringDrag(_ baseLayout: MediaStudioWorkflowCanvasLayout) -> MediaStudioWorkflowCanvasLayout {
        var layout = baseLayout
        if let moving, let center = layout.centers[moving.id] {
            layout.centers[moving.id] = translated(center, by: moving.translation)
        }
        return layout
    }

    private func connections(_ layout: MediaStudioWorkflowCanvasLayout) -> some View {
        ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                for edge in graph.edges {
                    guard let (source, target) = layout.connection(for: edge) else { continue }
                    let curve = max(38, abs(target.x - source.x) * 0.5)
                    var path = Path()
                    path.move(to: source)
                    path.addCurve(
                        to: target,
                        control1: CGPoint(x: source.x + curve, y: source.y),
                        control2: CGPoint(x: target.x - curve, y: target.y)
                    )
                    let selected = edge.sourceID == viewModel.selectedWorkflowNodeID
                        || edge.targetID == viewModel.selectedWorkflowNodeID
                    let color: Color = selected ? .accentColor : .secondary.opacity(0.6)
                    context.stroke(path, with: .color(color), lineWidth: selected ? 2 : 1.5)
                    var arrow = Path()
                    arrow.move(to: target)
                    arrow.addLine(to: CGPoint(x: target.x - 8, y: target.y - 4))
                    arrow.addLine(to: CGPoint(x: target.x - 8, y: target.y + 4))
                    arrow.closeSubpath()
                    context.fill(arrow, with: .color(color))
                }
            }
            .allowsHitTesting(false)

            if viewModel.isEditingWorkflow {
                ForEach(graph.edges) { edge in
                    if let (source, target) = layout.connection(for: edge) {
                        Menu {
                            ForEach(MediaStudioWorkflowNodeKind.allCases, id: \.self) { kind in
                                Button(kind.workflowTitle, systemImage: kind.workflowIcon) {
                                    viewModel.addWorkflowNode(kind, insertingOn: edge)
                                }
                                .disabled(kind != .aggregate && viewModel.workflowModels(for: kind).isEmpty)
                            }
                            Divider()
                            Button("删除连线", role: .destructive) {
                                viewModel.disconnectWorkflowEdge(edge)
                            }
                        } label: {
                            Image(systemName: "plus")
                                .frame(width: 25, height: 25)
                        }
                        .menuIndicator(.hidden)
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .overlay {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 23, height: 23)
                                .background(Color(nsColor: .controlBackgroundColor), in: Circle())
                                .overlay { Circle().strokeBorder(Color.accentColor.opacity(0.25)) }
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        .accessibilityLabel("添加节点或编辑连线")
                        .help("添加节点或编辑连线")
                        .disabled(!viewModel.canEditWorkflow)
                        .position(midpoint(source, target))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func nodeView(
        id: UUID,
        node: MediaStudioWorkflowNode?,
        layout: MediaStudioWorkflowCanvasLayout
    ) -> some View {
        if let center = layout.centers[id] {
            let size = layout.size(for: id)
            let selected = viewModel.selectedWorkflowNodeID == id
            let disconnected = viewModel.isEditingWorkflow && layout.disconnected.contains(id)
            let color = disconnected ? Color.orange : node?.kind.workflowColor ?? .secondary
            ZStack {
                if viewModel.canEditWorkflow {
                    nodeButton(id: id, node: node, selected: selected, color: color, size: size)
                        .simultaneousGesture(nodeDrag(id))
                } else {
                    nodeButton(id: id, node: node, selected: selected, color: color, size: size)
                }
                if viewModel.isEditingWorkflow {
                    if id != graph.startID {
                        inputPort(id)
                            .position(x: 0, y: size.height / 2)
                    }
                    if id != graph.endID {
                        outputPort(id)
                            .position(x: size.width, y: size.height / 2)
                    }
                }
            }
            .frame(width: size.width, height: size.height)
            .position(center)
        }
    }

    private func nodeButton(
        id: UUID,
        node: MediaStudioWorkflowNode?,
        selected: Bool,
        color: Color,
        size: CGSize
    ) -> some View {
        Button {
            viewModel.selectedWorkflowNodeID = id
        } label: {
            VStack(alignment: node == nil ? .center : .leading, spacing: 7) {
                if let node {
                    HStack(spacing: 7) {
                        Label(nodeTitle(node), systemImage: node.kind.workflowIcon)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(color)
                        Spacer(minLength: 0)
                        statusBadge(id)
                    }
                    if node.kind == .aggregate {
                        Text("\(graph.incomingEdges(to: id).count) 路输入")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        if let model = viewModel.models.first(where: { $0.id == node.modelConfigID }) {
                            Text(model.name)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Text(node.prompt)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                } else {
                    HStack(spacing: 5) {
                        Label(id == graph.startID ? "开始" : "结束",
                              systemImage: id == graph.startID ? "play.fill" : "flag.checkered")
                            .font(.caption.weight(.semibold))
                        statusBadge(id)
                    }
                }
            }
            .padding(.horizontal, node == nil ? 5 : 12)
            .frame(width: size.width, height: size.height, alignment: node == nil ? .center : .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: node == nil ? 18 : 12))
            .overlay {
                RoundedRectangle(cornerRadius: node == nil ? 18 : 12)
                    .stroke(selected ? color : color.opacity(0.36), lineWidth: selected ? 2 : 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func nodeTitle(_ node: MediaStudioWorkflowNode) -> String {
        guard let index = workflow.nodes.firstIndex(where: { $0.id == node.id }) else {
            return node.kind.workflowTitle
        }
        return "\(index + 1). \(node.kind.workflowTitle)"
    }

    @ViewBuilder
    private func statusBadge(_ id: UUID) -> some View {
        switch viewModel.workflowNodeStates[id] {
        case .running:
            ProgressView().controlSize(.mini)
        case .completed:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                .accessibilityLabel("已完成")
        case .failed:
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                .accessibilityLabel("失败")
        case .blocked:
            Image(systemName: "minus.circle.fill").foregroundStyle(.orange)
                .accessibilityLabel("阻塞")
        case nil:
            EmptyView()
        }
    }

    private func inputPort(_ id: UUID) -> some View {
        Button {
            if let pendingSource, viewModel.connectWorkflowNodes(from: pendingSource, to: id) {
                self.pendingSource = nil
            }
        } label: {
            portDot(filled: pendingSource != nil)
        }
        .buttonStyle(.plain)
        .disabled(!viewModel.canEditWorkflow)
        .accessibilityLabel("输入端口")
        .help("把输出端口拖到这里，或先单击输出端口")
    }

    private func outputPort(_ id: UUID) -> some View {
        Button {
            pendingSource = pendingSource == id ? nil : id
        } label: {
            portDot(filled: pendingSource == id)
        }
        .buttonStyle(.plain)
        .draggable("workflow-port:\(workflow.id.uuidString):\(id.uuidString)")
        .disabled(!viewModel.canEditWorkflow)
        .accessibilityLabel("输出端口")
        .help("拖到其他节点的输入端口")
    }

    private func portDot(filled: Bool) -> some View {
        Circle()
            .fill(filled ? Color.accentColor : Color(nsColor: .controlBackgroundColor))
            .overlay { Circle().strokeBorder(Color.accentColor, lineWidth: 1.5) }
            .frame(width: 12, height: 12)
            .frame(width: 25, height: 25)
            .contentShape(Rectangle())
    }

    private func nodeDrag(_ id: UUID) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named("media-workflow-canvas"))
            .updating($moving) { value, state, _ in
                state = NodeMove(id: id, translation: value.translation)
            }
            .onEnded { value in
                guard let origin = MediaStudioWorkflowCanvasLayout(workflow: workflow).centers[id] else { return }
                let point = translated(origin, by: value.translation)
                viewModel.moveWorkflowNode(id, to: .init(x: point.x, y: point.y))
            }
    }

    private func receiveDrop(
        _ payload: [String],
        at location: CGPoint,
        layout: MediaStudioWorkflowCanvasLayout
    ) -> Bool {
        guard viewModel.canEditWorkflow, let value = payload.first else { return false }
        if let kind = payloadValue(value, after: "workflow-node:")
            .flatMap(MediaStudioWorkflowNodeKind.init(rawValue:)) {
            if let edge = graph.edges.first(where: { edge in
                guard let (source, target) = layout.connection(for: edge) else { return false }
                let point = midpoint(source, target)
                return hypot(point.x - location.x, point.y - location.y) < 30
            }) {
                return viewModel.addWorkflowNode(kind, insertingOn: edge)
            }
            let center = translated(location, by: .zero)
            return viewModel.addWorkflowNode(kind, at: .init(x: center.x, y: center.y))
        }
        let prefix = "workflow-port:\(workflow.id.uuidString):"
        guard let source = payloadValue(value, after: prefix).flatMap(UUID.init(uuidString:)),
              let target = ([graph.endID] + workflow.nodes.map(\.id)).first(where: { id in
                  guard let point = layout.port(on: id, output: false) else { return false }
                  return hypot(point.x - location.x, point.y - location.y) < 28
              }) else { return false }
        if viewModel.connectWorkflowNodes(from: source, to: target) {
            pendingSource = nil
            return true
        }
        return false
    }

    private func payloadValue(_ value: String, after prefix: String) -> String? {
        value.hasPrefix(prefix) ? String(value.dropFirst(prefix.count)) : nil
    }

    private func midpoint(_ source: CGPoint, _ target: CGPoint) -> CGPoint {
        CGPoint(x: (source.x + target.x) / 2, y: (source.y + target.y) / 2)
    }

    private func translated(_ point: CGPoint, by offset: CGSize) -> CGPoint {
        CGPoint(
            x: min(12_000, max(105, point.x + offset.width)),
            y: min(12_000, max(67, point.y + offset.height))
        )
    }
}

extension MediaStudioWorkflowNodeKind {
    var workflowTitle: String {
        switch self {
        case .text: "文本节点"
        case .image: "图片节点"
        case .video: "视频节点"
        case .aggregate: "聚合节点"
        }
    }

    var workflowIcon: String {
        switch self {
        case .text: "text.alignleft"
        case .image: "photo"
        case .video: "video"
        case .aggregate: "arrow.triangle.merge"
        }
    }

    var workflowColor: Color {
        switch self {
        case .text: .blue
        case .image: .purple
        case .video: .orange
        case .aggregate: .teal
        }
    }
}
