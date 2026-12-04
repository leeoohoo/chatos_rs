import Foundation
import Testing
@testable import ChatOSCore

@Suite("Media Studio workflow validation")
struct MediaStudioWorkflowModelsTests {
    @Test("accepts a linear text image and terminal video workflow")
    func acceptsValidWorkflow() throws {
        let workflow = MediaStudioWorkflow(
            name: "Campaign",
            nodes: [
                Self.node(.text),
                Self.node(.image, references: [Self.reference()]),
                Self.node(.video, references: [Self.reference()]),
            ]
        )

        try MediaStudioWorkflowValidator.validate(workflow)
    }

    @Test("rejects a video node before another node")
    func rejectsNonTerminalVideo() {
        let workflow = MediaStudioWorkflow(
            name: "Invalid",
            nodes: [Self.node(.video), Self.node(.text)]
        )

        #expect(throws: MediaStudioWorkflowValidationError.invalidVideoPosition) {
            try MediaStudioWorkflowValidator.validate(workflow)
        }
    }

    @Test("video nodes accept only one node reference")
    func limitsVideoReferences() {
        let workflow = MediaStudioWorkflow(
            name: "Invalid",
            nodes: [Self.node(.video, references: [Self.reference(), Self.reference()])]
        )

        #expect(throws: MediaStudioWorkflowValidationError.tooManyReferences) {
            try MediaStudioWorkflowValidator.validate(workflow)
        }
    }

    @Test("video nodes use and enforce the MiniMax-H3 protocol")
    func enforcesMiniMaxVideoOptions() throws {
        let node = Self.node(.video)
        #expect(node.videoSize == "768P")
        #expect(node.videoSeconds == 4)
        try MediaStudioWorkflowValidator.validate(.init(name: "Valid", nodes: [node]))

        var invalidSize = node
        invalidSize.videoSize = "1280x720"
        #expect(throws: MediaStudioWorkflowValidationError.invalidVideoOptions) {
            try MediaStudioWorkflowValidator.validate(.init(name: "Invalid", nodes: [invalidSize]))
        }

        var invalidDuration = node
        invalidDuration.videoSeconds = 16
        #expect(throws: MediaStudioWorkflowValidationError.invalidVideoOptions) {
            try MediaStudioWorkflowValidator.validate(.init(name: "Invalid", nodes: [invalidDuration]))
        }
    }

    @Test("legacy workflow video options migrate to the MiniMax-H3 protocol")
    func migratesLegacyVideoOptions() throws {
        var node = Self.node(.video)
        node.videoSize = "1280x720"
        node.videoSeconds = 120
        var workflow = MediaStudioWorkflow(name: "Legacy", nodes: [node])

        MediaStudioWorkflowValidator.migrateLegacyVideoOptions(in: &workflow)

        #expect(workflow.nodes[0].videoSize == "768P")
        #expect(workflow.nodes[0].videoSeconds == 15)
        #expect(workflow.nodes[0].videoRatio == "16:9")
        try MediaStudioWorkflowValidator.validate(workflow)
    }

    @Test("migration does not hide unknown video options")
    func rejectsUnknownOptionsAfterMigration() {
        var node = Self.node(.video)
        node.videoSize = "unknown"
        node.videoRatio = "unknown"
        node.videoSeconds = 121
        var workflow = MediaStudioWorkflow(name: "Invalid", nodes: [node])

        MediaStudioWorkflowValidator.migrateLegacyVideoOptions(in: &workflow)

        #expect(throws: MediaStudioWorkflowValidationError.invalidVideoOptions) {
            try MediaStudioWorkflowValidator.validate(workflow)
        }
    }

    @Test("a legacy manifest resolves to a stable start and end around its original nodes")
    func legacyGraphResolvesWithoutChangingTheNodes() throws {
        let original = MediaStudioWorkflow(
            name: "Legacy",
            nodes: [Self.node(.text), Self.node(.image, references: [Self.reference()])]
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(MediaStudioWorkflow.self, from: data)
        #expect(decoded.graph == nil)
        #expect(decoded.nodes == original.nodes)
        let graph = decoded.resolvedGraph
        #expect(graph == original.resolvedGraph)
        #expect(try graph.executionOrder(nodeIDs: original.nodes.map(\.id))
            == [graph.startID] + original.nodes.map(\.id) + [graph.endID])
        try MediaStudioWorkflowValidator.validate(decoded)
    }

    @Test("a detached cycle and a disconnected draft are rejected")
    func rejectsCycleAndDisconnectedNodes() throws {
        let a = Self.node(.text)
        let b = Self.node(.image)
        let start = UUID()
        let end = UUID()
        var workflow = MediaStudioWorkflow(
            name: "Invalid",
            nodes: [a, b],
            graph: .init(startID: start, endID: end, edges: [
                .init(sourceID: start, targetID: end),
                .init(sourceID: a.id, targetID: b.id),
                .init(sourceID: b.id, targetID: a.id),
            ])
        )
        #expect(throws: MediaStudioWorkflowValidationError.cyclicGraph) {
            try MediaStudioWorkflowValidator.validate(workflow)
        }
        workflow.graph?.edges.removeLast()
        #expect(throws: MediaStudioWorkflowValidationError.disconnectedNode) {
            try MediaStudioWorkflowValidator.validate(workflow)
        }
    }

    @Test("model nodes accept a single input and video selects a stable upstream image")
    func aggregatesBeforeModelAndRequiresUnambiguousVideoFrame() throws {
        let left = Self.node(.image)
        let right = Self.node(.image)
        let merge = Self.node(.aggregate)
        let video = Self.node(.video)
        let start = UUID()
        let end = UUID()
        var workflow = MediaStudioWorkflow(
            name: "Video branches",
            nodes: [left, right, merge, video],
            graph: .init(startID: start, endID: end, edges: [
                .init(sourceID: start, targetID: left.id),
                .init(sourceID: start, targetID: right.id),
                .init(sourceID: right.id, targetID: merge.id),
                .init(sourceID: left.id, targetID: merge.id),
                .init(sourceID: merge.id, targetID: video.id),
                .init(sourceID: video.id, targetID: end),
            ])
        )
        #expect(try workflow.imageInputsByNode()[video.id] == [right.id, left.id])
        #expect(throws: MediaStudioWorkflowValidationError.invalidVideoFirstFrame) {
            try MediaStudioWorkflowValidator.validate(workflow)
        }
        workflow.nodes[3].videoFirstFrameSourceID = left.id
        try MediaStudioWorkflowValidator.validate(workflow)
        #expect(!workflow.resolvedGraph.canConnect(from: video.id, to: left.id))
        workflow.graph?.edges.append(.init(sourceID: right.id, targetID: video.id))
        #expect(throws: MediaStudioWorkflowValidationError.requiresAggregation) {
            try MediaStudioWorkflowValidator.validate(workflow)
        }
    }

    private static func node(
        _ kind: MediaStudioWorkflowNodeKind,
        references: [MediaStudioWorkflowImageReference] = []
    ) -> MediaStudioWorkflowNode {
        .init(
            kind: kind,
            modelConfigID: "model",
            prompt: "Do the work",
            referenceImages: references
        )
    }

    private static func reference() -> MediaStudioWorkflowImageReference {
        .init(
            name: "reference.png",
            mimeType: "image/png",
            filename: "\(UUID().uuidString).png",
            byteCount: 128
        )
    }
}
