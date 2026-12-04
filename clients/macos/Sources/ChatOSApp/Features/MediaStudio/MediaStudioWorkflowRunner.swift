import ChatOSCore
import Foundation

struct MediaStudioWorkflowOutput<Value: Equatable & Sendable>: Equatable, Sendable, Identifiable {
    let id: UUID
    let value: Value
}

struct MediaStudioWorkflowOutputs: Equatable, Sendable {
    var texts: [MediaStudioWorkflowOutput<String>] = []
    var images: [MediaStudioWorkflowOutput<MediaStudioImageHistoryItem>] = []
    var videos: [MediaStudioWorkflowOutput<MediaStudioVideoHistoryItem>] = []

    var text: String { texts.map(\.value).joined(separator: "\n\n") }

    mutating func append(_ other: Self) {
        Self.append(other.texts, to: &texts)
        Self.append(other.images, to: &images)
        Self.append(other.videos, to: &videos)
    }

    private static func append<Value>(
        _ items: [MediaStudioWorkflowOutput<Value>],
        to existing: inout [MediaStudioWorkflowOutput<Value>]
    ) {
        var seen = Set(existing.map(\.id))
        existing.append(contentsOf: items.filter { seen.insert($0.id).inserted })
    }

    func inputImages() throws -> [ImageGenerationInputImage] {
        try images.map { output in
            guard let asset = output.value.images.first, let url = asset.url, url.isFileURL else {
                throw MediaStudioWorkflowRunError.missingImageOutput
            }
            return .init(
                name: "workflow-\(asset.id).\(url.pathExtension)",
                mimeType: asset.mimeType,
                fileURL: url
            )
        }
    }
}

enum MediaStudioWorkflowNodeResult: Equatable, Sendable {
    case text(String)
    case images(MediaStudioImageHistoryItem)
    case video(MediaStudioVideoHistoryItem)
    case outputs(MediaStudioWorkflowOutputs)
}

enum MediaStudioWorkflowRunEvent: Equatable, Sendable {
    case started(UUID)
    case progress(UUID, VideoGenerationProgress)
    case completed(UUID, MediaStudioWorkflowNodeResult)
    case failed(UUID, String)
    case blocked(UUID, MediaStudioWorkflowOutputs)
}

struct MediaStudioWorkflowRunResult: Sendable {
    var text: String
    var images: [ImageGenerationInputImage]
    var imageHistory: [MediaStudioImageHistoryItem]
    var videoHistory: [MediaStudioVideoHistoryItem]
}

struct MediaStudioWorkflowRunner: Sendable {
    let textGenerator: any MediaStudioTextGenerating
    let imageGenerator: MediaStudioImageGenerationUseCase
    let videoGenerator: MediaStudioVideoJobService
    let store: MediaStudioWorkflowStore

    func run(
        _ workflow: MediaStudioWorkflow,
        owner: String,
        sessionEpoch: UUID,
        event: @escaping @Sendable (MediaStudioWorkflowRunEvent) async -> Void
    ) async throws -> MediaStudioWorkflowRunResult {
        try MediaStudioWorkflowValidator.validate(workflow)
        try Task.checkCancellation()
        let graph = workflow.resolvedGraph
        let order = try graph.executionOrder(nodeIDs: workflow.nodes.map(\.id))
        let nodes = Dictionary(uniqueKeysWithValues: workflow.nodes.map { ($0.id, $0) })
        var outputs: [UUID: MediaStudioWorkflowOutputs] = [graph.startID: .init()]
        var unavailable: Set<UUID> = []
        var firstError: Error?
        var imageHistory: [MediaStudioImageHistoryItem] = []
        var videoHistory: [MediaStudioVideoHistoryItem] = []
        await event(.completed(graph.startID, .outputs(.init())))

        for id in order.dropFirst() {
            try Task.checkCancellation()
            let sources = graph.incomingEdges(to: id).map(\.sourceID)
            var input = MediaStudioWorkflowOutputs()
            for source in sources {
                if let available = outputs[source] { input.append(available) }
            }
            if sources.contains(where: unavailable.contains) {
                // Keep successful sibling outputs available to the inspector.
                outputs[id] = input
                unavailable.insert(id)
                await event(.blocked(id, input))
                continue
            }
            guard let node = nodes[id], node.kind != .aggregate else {
                outputs[id] = input
                await event(.completed(id, .outputs(input)))
                continue
            }

            await event(.started(id))
            do {
                let (output, result) = try await runNode(
                    node, input: input, workflowID: workflow.id,
                    owner: owner, sessionEpoch: sessionEpoch, event: event
                )
                try Task.checkCancellation()
                outputs[id] = output
                if case let .images(item) = result { imageHistory.append(item) }
                if case let .video(item) = result { videoHistory.append(item) }
                await event(.completed(id, result))
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                firstError = firstError ?? error
                unavailable.insert(id)
                await event(.failed(id, error.localizedDescription))
            }
        }
        if let firstError { throw firstError }
        let output = outputs[graph.endID, default: .init()]
        return .init(
            text: output.text,
            images: try output.inputImages(),
            imageHistory: imageHistory,
            videoHistory: videoHistory
        )
    }

    private func runNode(
        _ node: MediaStudioWorkflowNode,
        input: MediaStudioWorkflowOutputs,
        workflowID: UUID,
        owner: String,
        sessionEpoch: UUID,
        event: @escaping @Sendable (MediaStudioWorkflowRunEvent) async -> Void
    ) async throws -> (MediaStudioWorkflowOutputs, MediaStudioWorkflowNodeResult) {
        let references = try await store.resolveImages(
            node.referenceImages, workflowID: workflowID, owner: owner
        )
        let prompt = Self.prompt(node.prompt, currentText: input.text)
        var output = input
        switch node.kind {
        case .text:
            let text = try await textGenerator.generateText(.init(
                modelConfigID: node.modelConfigID,
                prompt: prompt,
                images: try input.inputImages() + references
            ))
            output.texts = [.init(id: node.id, value: text)]
            return (output, .text(text))
        case .image:
            let inputs = try input.inputImages() + references
            guard inputs.count <= MediaStudioWorkflowValidator.maximumReferenceCount else {
                throw MediaStudioWorkflowRunError.tooManyImages
            }
            let outcome = try await imageGenerator.generate(
                request: .init(
                    modelConfigID: node.modelConfigID,
                    prompt: prompt,
                    size: node.imageSize == "auto" ? nil : node.imageSize,
                    count: 1,
                    referenceImages: inputs
                ),
                owner: owner
            )
            guard case let .saved(item) = outcome else {
                throw MediaStudioWorkflowRunError.imagePersistenceFailed
            }
            output.images = [.init(id: node.id, value: item)]
            _ = try output.inputImages()
            return (output, .images(item))
        case .video:
            let upstreamImages = try input.inputImages()
            let selectedIndex = node.videoFirstFrameSourceID.flatMap { id in
                input.images.firstIndex { $0.id == id }
            }
            let firstFrame = references.first ?? selectedIndex.map { upstreamImages[$0] }
                ?? upstreamImages.first
            let outcome = try await videoGenerator.submit(
                request: .init(
                    modelConfigID: node.modelConfigID,
                    prompt: prompt,
                    size: node.videoSize,
                    seconds: node.videoSeconds,
                    inputImage: firstFrame,
                    ratio: node.videoRatio
                ),
                owner: owner,
                sessionEpoch: sessionEpoch
            ) { progress in
                await event(.progress(node.id, progress))
            }
            guard case let .saved(item) = outcome else {
                throw MediaStudioWorkflowRunError.videoPersistenceFailed
            }
            output.videos = [.init(id: node.id, value: item)]
            return (output, .video(item))
        case .aggregate:
            return (output, .outputs(output))
        }
    }

    static func prompt(_ nodePrompt: String, currentText: String) -> String {
        """
        节点要求：
        \(nodePrompt.trimmingCharacters(in: .whitespacesAndNewlines))

        当前工作文本：
        \(currentText)
        """
    }
}

enum MediaStudioWorkflowRunError: LocalizedError, Equatable {
    case tooManyImages
    case missingImageOutput
    case imagePersistenceFailed
    case videoPersistenceFailed

    var errorDescription: String? {
        switch self {
        case .tooManyImages: "当前图片与节点参考图合计不能超过 8 张。"
        case .missingImageOutput: "图片节点没有返回可传递给下一节点的本机图片。"
        case .imagePersistenceFailed: "图片已生成但保存失败。"
        case .videoPersistenceFailed: "视频已生成但保存失败。"
        }
    }
}
