import ChatOSCore
import Foundation
import XCTest
@testable import ChatOSApp

final class MediaStudioWorkflowRunnerTests: XCTestCase {
    func testTextNodesRunInOrderAndReceivePreviousOutput() async throws {
        let text = WorkflowTextGenerator(outputs: [.success("first output"), .success("second output")])
        let runner = try makeRunner(text: text)
        let workflow = MediaStudioWorkflow(
            name: "Copy",
            inputPrompt: "legacy input must not be used",
            nodes: [
                .init(kind: .text, modelConfigID: "text", prompt: "first instruction"),
                .init(kind: .text, modelConfigID: "text", prompt: "second instruction"),
            ]
        )
        let events = WorkflowEventRecorder()

        let result = try await runner.run(
            workflow,
            owner: "alice",
            sessionEpoch: UUID()
        ) { await events.record($0) }

        XCTAssertEqual(result.text, "second output")
        let requests = await text.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertFalse(requests[0].prompt.contains("legacy input must not be used"))
        XCTAssertTrue(requests[0].prompt.contains("first instruction"))
        XCTAssertTrue(requests[1].prompt.contains("first output"))
        let recordedEvents = await events.values()
        XCTAssertEqual(recordedEvents, [
            .completed(workflow.resolvedGraph.startID, .outputs(.init())),
            .started(workflow.nodes[0].id),
            .completed(workflow.nodes[0].id, .text("first output")),
            .started(workflow.nodes[1].id),
            .completed(workflow.nodes[1].id, .text("second output")),
            .completed(workflow.resolvedGraph.endID, .outputs(.init(texts: [
                .init(id: workflow.nodes[1].id, value: "second output"),
            ]))),
        ])
    }

    func testFailureStopsBeforeLaterNodes() async throws {
        let text = WorkflowTextGenerator(outputs: [
            .success("first output"),
            .failure(WorkflowTestError.failed),
            .success("must not run"),
        ])
        let runner = try makeRunner(text: text)
        let workflow = MediaStudioWorkflow(
            name: "Stop",
            nodes: [1, 2, 3].map {
                .init(kind: .text, modelConfigID: "text", prompt: "node \($0)")
            }
        )

        do {
            _ = try await runner.run(
                workflow,
                owner: "alice",
                sessionEpoch: UUID()
            ) { _ in }
            XCTFail("The workflow should stop at the failed node")
        } catch WorkflowTestError.failed {}
        let requestCount = await text.requestCount
        XCTAssertEqual(requestCount, 2)
    }

    func testImageNodePublishesItsSavedOutput() async throws {
        let result = ImageGenerationResult(
            id: "image-result",
            modelConfigID: "image",
            modelName: "Image Model",
            createdAt: "2026-11-16T00:00:00Z",
            images: [.init(
                id: "asset-1",
                mimeType: "image/png",
                base64Data: Self.png.base64EncodedString()
            )]
        )
        let runner = try makeRunner(
            text: WorkflowTextGenerator(outputs: []),
            media: WorkflowMediaService(imageResult: result)
        )
        let workflow = MediaStudioWorkflow(
            name: "Image",
            nodes: [.init(kind: .image, modelConfigID: "image", prompt: "Render it")]
        )
        let events = WorkflowEventRecorder()

        _ = try await runner.run(
            workflow,
            owner: "alice",
            sessionEpoch: UUID()
        ) { await events.record($0) }

        let recorded = await events.values()
        guard case let .completed(nodeID, .images(item)) = recorded.dropLast().last else {
            return XCTFail("Expected the image node output event")
        }
        XCTAssertEqual(nodeID, workflow.nodes[0].id)
        XCTAssertEqual(item.images.map(\.id), ["asset-1"])
        XCTAssertTrue(try XCTUnwrap(item.images[0].url).isFileURL)
    }

    func testImageBranchesReceiveTheSameTextAndAggregateInConnectionOrder() async throws {
        let text = WorkflowTextGenerator(outputs: [.success("shared prompt")])
        let media = BranchWorkflowMediaService(bytes: Self.png)
        let runner = try makeRunner(text: text, media: media)
        let workflow = Self.branchWorkflow()
        let events = WorkflowEventRecorder()

        let result = try await runner.run(workflow, owner: "alice", sessionEpoch: UUID()) {
            await events.record($0)
        }

        let requests = await media.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy { $0.prompt.contains("shared prompt") })
        XCTAssertTrue(requests.allSatisfy { $0.referenceImages.isEmpty })
        XCTAssertEqual(result.images.map(\.name), ["workflow-right.png", "workflow-left.png"])
        XCTAssertEqual(result.imageHistory.count, 2)
        XCTAssertEqual(result.text, "shared prompt")
        let recorded = await events.values()
        let mergeID = workflow.nodes[3].id
        XCTAssertTrue(recorded.contains { event in
            guard case let .completed(id, .outputs(output)) = event, id == mergeID else { return false }
            return output.images.map(\.id) == [workflow.nodes[2].id, workflow.nodes[1].id]
        })
    }

    func testFailedBranchBlocksAggregationAndKeepsSuccessfulSiblingOutput() async throws {
        let media = BranchWorkflowMediaService(bytes: Self.png, failLeft: true)
        let runner = try makeRunner(
            text: WorkflowTextGenerator(outputs: [.success("shared prompt")]),
            media: media
        )
        let workflow = Self.branchWorkflow()
        let events = WorkflowEventRecorder()

        do {
            _ = try await runner.run(workflow, owner: "alice", sessionEpoch: UUID()) {
                await events.record($0)
            }
            XCTFail("The workflow should report the failed branch")
        } catch WorkflowTestError.failed {}

        let recorded = await events.values()
        XCTAssertTrue(recorded.contains { event in
            if case let .failed(id, _) = event { return id == workflow.nodes[1].id }
            return false
        })
        guard case let .blocked(id, partial) = recorded.last else {
            return XCTFail("The end node must report blocked delivery")
        }
        XCTAssertEqual(id, workflow.resolvedGraph.endID)
        XCTAssertEqual(partial.images.map(\.id), [workflow.nodes[2].id])
    }

    func testVideoReceivesSelectedBranchFrameAndSavesThroughDurableJob() async throws {
        let media = BranchWorkflowMediaService(bytes: Self.png)
        let runner = try makeRunner(
            text: WorkflowTextGenerator(outputs: [.success("shared prompt")]),
            media: media
        )
        var workflow = Self.branchWorkflow()
        let graph = workflow.resolvedGraph
        let mergeID = workflow.nodes[3].id
        let leftID = workflow.nodes[1].id
        let video = MediaStudioWorkflowNode(
            kind: .video, modelConfigID: "video", prompt: "animate",
            videoFirstFrameSourceID: leftID
        )
        workflow.nodes.append(video)
        workflow.graph?.edges.removeLast()
        workflow.graph?.edges.append(contentsOf: [
            .init(sourceID: mergeID, targetID: video.id),
            .init(sourceID: video.id, targetID: graph.endID),
        ])

        let result = try await runner.run(workflow, owner: "alice", sessionEpoch: UUID()) { _ in }
        let requests = await media.videoRequests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.inputImage?.name, "workflow-left.png")
        let saved = try XCTUnwrap(result.videoHistory.first)
        XCTAssertEqual(result.videoHistory.count, 1)
        XCTAssertNotNil(UUID(uuidString: saved.id))
        XCTAssertTrue(saved.fileURL.isFileURL)
        XCTAssertEqual(try Data(contentsOf: saved.fileURL), Data("video".utf8))
    }

    private static func branchWorkflow() -> MediaStudioWorkflow {
        let text = MediaStudioWorkflowNode(kind: .text, modelConfigID: "text", prompt: "write")
        let left = MediaStudioWorkflowNode(kind: .image, modelConfigID: "image", prompt: "left image")
        let right = MediaStudioWorkflowNode(kind: .image, modelConfigID: "image", prompt: "right image")
        let merge = MediaStudioWorkflowNode(kind: .aggregate, modelConfigID: "", prompt: "")
        let start = UUID()
        let end = UUID()
        return .init(name: "Branches", nodes: [text, left, right, merge], graph: .init(
            startID: start, endID: end, edges: [
                .init(sourceID: start, targetID: text.id),
                .init(sourceID: text.id, targetID: left.id),
                .init(sourceID: text.id, targetID: right.id),
                .init(sourceID: right.id, targetID: merge.id),
                .init(sourceID: left.id, targetID: merge.id),
                .init(sourceID: merge.id, targetID: end),
            ]
        ))
    }

    private func makeRunner(
        text: WorkflowTextGenerator,
        media: any MediaGenerationServicing = WorkflowMediaService()
    ) throws -> MediaStudioWorkflowRunner {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaStudioWorkflowRunnerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let history = MediaStudioHistoryStore(root: root.appendingPathComponent("history"))
        return MediaStudioWorkflowRunner(
            textGenerator: text,
            imageGenerator: .init(generator: media, history: history),
            videoGenerator: .init(
                generator: media,
                history: history,
                store: .init(root: root.appendingPathComponent("jobs"))
            ),
            store: .init(root: root.appendingPathComponent("workflows"))
        )
    }

    private static let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
    )!
}

private actor WorkflowEventRecorder {
    private var events: [MediaStudioWorkflowRunEvent] = []

    func record(_ event: MediaStudioWorkflowRunEvent) {
        events.append(event)
    }

    func values() -> [MediaStudioWorkflowRunEvent] {
        events
    }
}

private enum WorkflowTestError: Error {
    case failed
}

private actor WorkflowTextGenerator: MediaStudioTextGenerating {
    private var outputs: [Result<String, Error>]
    private(set) var requests: [MediaStudioTextGenerationRequest] = []
    var requestCount: Int { requests.count }

    init(outputs: [Result<String, Error>]) {
        self.outputs = outputs
    }

    func generateText(_ request: MediaStudioTextGenerationRequest) async throws -> String {
        requests.append(request)
        return try outputs.removeFirst().get()
    }
}

private struct WorkflowMediaService: MediaGenerationServicing {
    var imageResult: ImageGenerationResult? = nil

    func fetchModels() async throws -> [MediaGenerationModel] { [] }
    func generateImage(_ request: ImageGenerationRequest) async throws -> ImageGenerationResult {
        guard let imageResult else { throw WorkflowTestError.failed }
        return imageResult
    }
    func generateVideo(
        _ request: VideoGenerationRequest,
        progress: @escaping @Sendable (VideoGenerationProgress) async -> Void
    ) async throws -> VideoGenerationResult {
        throw WorkflowTestError.failed
    }
}


private actor BranchWorkflowMediaService: MediaGenerationServicing {
    private let bytes: Data
    private let failLeft: Bool
    private(set) var requests: [ImageGenerationRequest] = []
    private(set) var videoRequests: [VideoGenerationRequest] = []

    init(bytes: Data, failLeft: Bool = false) {
        self.bytes = bytes
        self.failLeft = failLeft
    }

    func fetchModels() async throws -> [MediaGenerationModel] { [] }

    func generateImage(_ request: ImageGenerationRequest) async throws -> ImageGenerationResult {
        requests.append(request)
        let id = request.prompt.contains("left image") ? "left" : "right"
        if failLeft, id == "left" { throw WorkflowTestError.failed }
        return .init(
            id: "generated-\(id)", modelConfigID: "image", modelName: "Image Model",
            createdAt: "2026-11-16T00:00:00Z",
            images: [.init(id: id, mimeType: "image/png", base64Data: bytes.base64EncodedString())]
        )
    }

    func generateVideo(
        _ request: VideoGenerationRequest,
        progress: @escaping @Sendable (VideoGenerationProgress) async -> Void
    ) async throws -> VideoGenerationResult {
        videoRequests.append(request)
        await progress(.init(status: "completed", percent: 100, jobID: "provider-branch-video"))
        return .init(
            id: "provider-branch-video", modelConfigID: request.modelConfigID,
            modelName: "MiniMax-H3", createdAt: "2026-11-16T00:00:00Z",
            mimeType: "video/mp4", videoData: Data("video".utf8)
        )
    }
}
