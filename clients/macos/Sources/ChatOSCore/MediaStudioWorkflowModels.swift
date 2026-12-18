import Foundation

public enum MediaStudioWorkflowNodeKind: String, Codable, CaseIterable, Sendable {
    case text
    case image
    case video
    case aggregate
}

public struct MediaStudioWorkflowImageReference: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var mimeType: String
    public var filename: String
    public var byteCount: Int

    public init(
        id: UUID = UUID(),
        name: String,
        mimeType: String,
        filename: String,
        byteCount: Int
    ) {
        self.id = id
        self.name = name
        self.mimeType = mimeType
        self.filename = filename
        self.byteCount = byteCount
    }
}

public struct MediaStudioWorkflowNode: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var kind: MediaStudioWorkflowNodeKind
    public var modelConfigID: String
    public var prompt: String
    public var referenceImages: [MediaStudioWorkflowImageReference]
    public var imageSize: String
    public var videoSize: String
    public var videoRatio: String
    public var videoSeconds: Int
    public var videoFirstFrameSourceID: UUID?

    public init(
        id: UUID = UUID(),
        kind: MediaStudioWorkflowNodeKind,
        modelConfigID: String,
        prompt: String,
        referenceImages: [MediaStudioWorkflowImageReference] = [],
        imageSize: String = "1024x1024",
        videoSize: String = "768P",
        videoRatio: String = "16:9",
        videoSeconds: Int = 4,
        videoFirstFrameSourceID: UUID? = nil
    ) {
        self.id = id
        self.kind = kind
        self.modelConfigID = modelConfigID
        self.prompt = prompt
        self.referenceImages = referenceImages
        self.imageSize = imageSize
        self.videoSize = videoSize
        self.videoRatio = videoRatio
        self.videoSeconds = videoSeconds
        self.videoFirstFrameSourceID = videoFirstFrameSourceID
    }
}

public struct MediaStudioWorkflow: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var inputPrompt: String
    public var inputImages: [MediaStudioWorkflowImageReference]
    public var nodes: [MediaStudioWorkflowNode]
    public var graph: MediaStudioWorkflowGraph?

    public var resolvedGraph: MediaStudioWorkflowGraph {
        graph ?? .linear(workflowID: id, nodeIDs: nodes.map(\.id))
    }
    public func imageInputsByNode() throws -> [UUID: [UUID]] {
        let graph = resolvedGraph
        return try graph.imageInputs(
            nodes: nodes,
            order: graph.executionOrder(nodeIDs: nodes.map(\.id))
        )
    }

    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        inputPrompt: String = "",
        inputImages: [MediaStudioWorkflowImageReference] = [],
        nodes: [MediaStudioWorkflowNode] = [],
        graph: MediaStudioWorkflowGraph? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.inputPrompt = inputPrompt
        self.inputImages = inputImages
        self.nodes = nodes
        self.graph = graph
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum MediaStudioWorkflowValidationError: LocalizedError, Equatable, Sendable {
    case invalidName
    case invalidPrompt
    case invalidNodeCount
    case duplicateNode
    case invalidModel
    case invalidReference
    case tooManyReferences
    case invalidVideoPosition
    case invalidVideoOptions
    case invalidVideoFirstFrame
    case invalidEndpoints
    case invalidConnection
    case invalidPosition
    case disconnectedNode
    case cyclicGraph
    case requiresAggregation

    public var errorDescription: String? {
        switch self {
        case .invalidName: "工作流名称无效。"
        case .invalidPrompt: "节点提示词不能为空或过长。"
        case .invalidNodeCount: "工作流至少需要一个模型节点，最多包含 8 个模型或聚合节点。"
        case .duplicateNode: "工作流包含重复节点。"
        case .invalidModel: "节点缺少有效模型。"
        case .invalidReference: "工作流参考图无效。"
        case .tooManyReferences: "文本和图片节点最多 8 张节点参考图，视频节点最多 1 张。"
        case .invalidVideoPosition: "视频输出只能连到聚合或结束，聚合后的视频也只能交付。"
        case .invalidEndpoints: "每个工作流必须有一个开始和一个结束。"
        case .invalidConnection: "工作流包含重复连接、无效端口或丢失的节点。"
        case .invalidPosition: "节点位置超出了画布。"
        case .disconnectedNode: "请把所有节点连到从开始通往结束的路径上。"
        case .cyclicGraph: "连线会形成循环。"
        case .requiresAggregation: "请先用聚合节点连接多条输入，再传给模型节点。"
        case .invalidVideoOptions: "视频节点尺寸、比例或时长无效。"
        case .invalidVideoFirstFrame: "视频节点有多张上游图片，或此前的首帧已断开，请选择首帧图片。"
        }
    }
}

public enum MediaStudioWorkflowValidator {
    public static let maximumNodeCount = 8
    public static let maximumReferenceCount = 8
    public static let maximumImageBytes = 20 * 1_024 * 1_024
    public static let supportedVideoSizes = VideoGenerationProfile.miniMaxH3.sizes
    public static let supportedVideoDurations = VideoGenerationProfile.miniMaxH3.durations
    public static let supportedVideoRatios = VideoGenerationProfile.miniMaxRatios
    public static var supportedVideoDurationRange: ClosedRange<Int> {
        supportedVideoDurations[0]...supportedVideoDurations[supportedVideoDurations.count - 1]
    }
    private static let maximumTextLength = 20_000

    public static func migrateLegacyVideoOptions(in workflow: inout MediaStudioWorkflow) {
        for index in workflow.nodes.indices where workflow.nodes[index].kind == .video {
            if VideoGenerationProfile.openAI.sizes.contains(workflow.nodes[index].videoSize) {
                workflow.nodes[index].videoSize = supportedVideoSizes[0]
            }
            let seconds = workflow.nodes[index].videoSeconds
            if (1...120).contains(seconds), !supportedVideoDurations.contains(seconds) {
                workflow.nodes[index].videoSeconds = min(
                    max(seconds, supportedVideoDurationRange.lowerBound),
                    supportedVideoDurationRange.upperBound
                )
            }
        }
    }

    public static func validate(_ workflow: MediaStudioWorkflow) throws {
        let name = workflow.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 128 else {
            throw MediaStudioWorkflowValidationError.invalidName
        }
        guard (1...maximumNodeCount).contains(workflow.nodes.count),
              workflow.nodes.contains(where: { $0.kind != .aggregate }) else {
            throw MediaStudioWorkflowValidationError.invalidNodeCount
        }
        guard workflow.inputPrompt.count <= maximumTextLength else {
            throw MediaStudioWorkflowValidationError.invalidPrompt
        }
        guard Set(workflow.nodes.map(\.id)).count == workflow.nodes.count else {
            throw MediaStudioWorkflowValidationError.duplicateNode
        }
        try validateReferences(workflow.inputImages, maximum: maximumReferenceCount)
        let graph = workflow.resolvedGraph
        let order = try graph.executionOrder(nodeIDs: workflow.nodes.map(\.id))
        let nodesByID = Dictionary(uniqueKeysWithValues: workflow.nodes.map { ($0.id, $0) })
        let imageInputs = graph.imageInputs(nodes: workflow.nodes, order: order)
        var containsVideo: Set<UUID> = []
        for nodeID in order {
            guard let node = nodesByID[nodeID] else { continue }
            let sources = graph.incomingEdges(to: nodeID).map(\.sourceID)
            let hasVideoInput = sources.contains(where: containsVideo.contains)
            if node.kind == .aggregate {
                guard node.referenceImages.isEmpty else {
                    throw MediaStudioWorkflowValidationError.invalidReference
                }
                if hasVideoInput { containsVideo.insert(nodeID) }
                continue
            }
            guard sources.count == 1 else {
                throw MediaStudioWorkflowValidationError.requiresAggregation
            }
            guard !hasVideoInput else {
                throw MediaStudioWorkflowValidationError.invalidVideoPosition
            }
            if node.kind == .video { containsVideo.insert(nodeID) }
            guard !node.modelConfigID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MediaStudioWorkflowValidationError.invalidModel
            }
            let prompt = node.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty, prompt.count <= maximumTextLength else {
                throw MediaStudioWorkflowValidationError.invalidPrompt
            }
            try validateReferences(
                node.referenceImages,
                maximum: node.kind == .video ? 1 : maximumReferenceCount
            )
            if node.kind == .video {
                guard supportedVideoSizes.contains(node.videoSize),
                      supportedVideoRatios.contains(node.videoRatio),
                      supportedVideoDurations.contains(node.videoSeconds) else {
                    throw MediaStudioWorkflowValidationError.invalidVideoOptions
                }
                if node.referenceImages.isEmpty {
                    let candidates = imageInputs[nodeID, default: []]
                    let valid = node.videoFirstFrameSourceID.map(candidates.contains)
                        ?? (candidates.count <= 1)
                    guard valid else {
                        throw MediaStudioWorkflowValidationError.invalidVideoFirstFrame
                    }
                }
            }
        }
    }

    private static func validateReferences(
        _ references: [MediaStudioWorkflowImageReference],
        maximum: Int
    ) throws {
        guard references.count <= maximum else {
            throw MediaStudioWorkflowValidationError.tooManyReferences
        }
        guard Set(references.map(\.id)).count == references.count else {
            throw MediaStudioWorkflowValidationError.invalidReference
        }
        for reference in references {
            guard reference.name.count <= 255,
                  reference.mimeType.lowercased().hasPrefix("image/"),
                  reference.filename == URL(fileURLWithPath: reference.filename).lastPathComponent,
                  !reference.filename.hasPrefix("."),
                  (1...maximumImageBytes).contains(reference.byteCount) else {
                throw MediaStudioWorkflowValidationError.invalidReference
            }
        }
    }
}
