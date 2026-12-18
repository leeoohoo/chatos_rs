import ChatOSCore
import Foundation

public enum MemoryReviewScope: String, CaseIterable, Sendable {
    case thread
    case project
    case agent
}

public struct MemoryReviewFact: Decodable, Identifiable, Sendable {
    public let fact_id: String
    public let fact_key: String
    public let observed_at: String?
    public let state: String
    public let source_refs: [String]
    public let revision: Int64
    public let corrected: Bool
    public let pinned: Bool
    public let deprioritized: Bool
    private let value: JSONValue

    public var id: String { fact_id }
    public var text: String {
        if case let .string(text) = value { return text }
        return (try? JSONEncoder().encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
}

public enum MemoryReviewAction: Sendable {
    case correct(String)
    case clearCorrection
    case pin
    case unpin
    case deprioritize
    case restorePriority
    case forget

    public func encodedAction() throws -> Data { try JSONEncoder().encode(payload) }

    fileprivate var payload: JSONValue {
        switch self {
        case let .correct(replacement): .object(["kind": .string("correct"), "replacement": .string(replacement)])
        case .clearCorrection: .object(["kind": .string("clear_correction")])
        case .pin: .object(["kind": .string("pin")])
        case .unpin: .object(["kind": .string("unpin")])
        case .deprioritize: .object(["kind": .string("deprioritize")])
        case .restorePriority: .object(["kind": .string("restore_priority")])
        case .forget: .object(["kind": .string("forget")])
        }
    }
}
