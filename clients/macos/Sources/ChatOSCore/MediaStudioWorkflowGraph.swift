import Foundation

public struct MediaStudioWorkflowEdge: Codable, Equatable, Identifiable, Sendable {
    public let sourceID: UUID
    public let targetID: UUID

    public init(sourceID: UUID, targetID: UUID) {
        self.sourceID = sourceID
        self.targetID = targetID
    }

    public var id: Self { self }
}

extension MediaStudioWorkflowEdge: Hashable {}

public struct MediaStudioWorkflowPosition: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct MediaStudioWorkflowGraph: Codable, Equatable, Sendable {
    public let startID: UUID
    public let endID: UUID
    public var edges: [MediaStudioWorkflowEdge]
    public var positions: [UUID: MediaStudioWorkflowPosition]

    public init(
        startID: UUID,
        endID: UUID,
        edges: [MediaStudioWorkflowEdge],
        positions: [UUID: MediaStudioWorkflowPosition] = [:]
    ) {
        self.startID = startID
        self.endID = endID
        self.edges = edges
        self.positions = positions
    }

    public static func linear(workflowID: UUID, nodeIDs: [UUID]) -> Self {
        // Derive stable endpoint identities for manifests saved before graphs existed.
        var startBytes = workflowID.uuid
        var endBytes = startBytes
        startBytes.0 ^= 0x80
        endBytes.0 ^= 0x40
        var start = UUID(uuid: startBytes)
        var end = UUID(uuid: endBytes)
        while nodeIDs.contains(start) {
            startBytes.15 &+= 1
            start = UUID(uuid: startBytes)
        }
        while nodeIDs.contains(end) {
            endBytes.15 &+= 1
            end = UUID(uuid: endBytes)
        }
        let orderedIDs = [start] + nodeIDs + [end]
        return .init(
            startID: start,
            endID: end,
            edges: zip(orderedIDs, orderedIDs.dropFirst()).map {
                MediaStudioWorkflowEdge(sourceID: $0.0, targetID: $0.1)
            }
        )
    }

    public func incomingEdges(to nodeID: UUID) -> [MediaStudioWorkflowEdge] {
        edges.filter { $0.targetID == nodeID }
    }

    public func executionOrder(nodeIDs: [UUID]) throws -> [UUID] {
        let orderedIDs = [startID] + nodeIDs + [endID]
        let knownIDs = Set(orderedIDs)
        guard orderedIDs.count == knownIDs.count else {
            throw MediaStudioWorkflowValidationError.invalidEndpoints
        }
        guard Set(edges).count == edges.count,
              edges.allSatisfy({
                  knownIDs.contains($0.sourceID) && knownIDs.contains($0.targetID)
                      && $0.sourceID != endID && $0.targetID != startID
              }) else {
            throw MediaStudioWorkflowValidationError.invalidConnection
        }
        guard positions.allSatisfy({ id, position in
            knownIDs.contains(id)
                && (0...12_000).contains(position.x) && (0...12_000).contains(position.y)
        }) else {
            throw MediaStudioWorkflowValidationError.invalidPosition
        }

        let incoming = Dictionary(grouping: edges, by: \.targetID)
        let outgoing = Dictionary(grouping: edges, by: \.sourceID)
        guard orderedIDs.dropFirst().allSatisfy({ incoming[$0] != nil }),
              orderedIDs.dropLast().allSatisfy({ outgoing[$0] != nil }) else {
            throw MediaStudioWorkflowValidationError.disconnectedNode
        }
        var remaining = incoming.mapValues(\.count)
        var queue = [startID]
        var index = 0
        while index < queue.count {
            let nodeID = queue[index]
            index += 1
            for edge in outgoing[nodeID] ?? [] {
                remaining[edge.targetID, default: 0] -= 1
                if remaining[edge.targetID] == 0 {
                    queue.append(edge.targetID)
                }
            }
        }
        guard queue.count == orderedIDs.count else {
            throw MediaStudioWorkflowValidationError.cyclicGraph
        }
        return queue
    }

    func imageInputs(
        nodes: [MediaStudioWorkflowNode],
        order: [UUID]
    ) -> [UUID: [UUID]] {
        let imageNodes = Set(nodes.lazy.filter { $0.kind == .image }.map(\.id))
        var inputs: [UUID: [UUID]] = [:]
        var outputs: [UUID: [UUID]] = [:]
        for id in order {
            var seen: Set<UUID> = []
            let sources = incomingEdges(to: id)
                .flatMap { outputs[$0.sourceID, default: []] }
                .filter { seen.insert($0).inserted }
            inputs[id] = sources
            outputs[id] = imageNodes.contains(id) ? [id] : sources
        }
        return inputs
    }

    public func canConnect(from sourceID: UUID, to targetID: UUID) -> Bool {
        let edge = MediaStudioWorkflowEdge(sourceID: sourceID, targetID: targetID)
        guard sourceID != endID, targetID != startID, !edges.contains(edge) else { return false }
        var pending = [targetID]
        var visited: Set<UUID> = []
        while let nodeID = pending.popLast() {
            if nodeID == sourceID { return false }
            if visited.insert(nodeID).inserted {
                pending.append(contentsOf: edges.lazy.filter { $0.sourceID == nodeID }.map(\.targetID))
            }
        }
        return true
    }
}
