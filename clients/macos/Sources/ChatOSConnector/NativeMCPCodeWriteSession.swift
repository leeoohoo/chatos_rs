import CryptoKit
import Foundation

extension NativeMCPCodeWriteStore {
    struct EditSession: Sendable {
        let id: String
        let scope: NativeMCPCodeWriteScope
        let projectRoot: URL
        let ownedPaths: [String]
        let purpose: String?
        var files: [String: FileState]
        var stagedOperationCount: Int
        let openedAt: Date
    }

    struct FileState: Sendable {
        let path: String
        let base: FileSnapshot
        var working: FileSnapshot
        var stagedOperations: Int

        var hasChanges: Bool { base != working }
    }

    struct FileSnapshot: Equatable, Sendable {
        enum Kind: String, Sendable { case missing, file, directory }

        let kind: Kind
        let content: String?
        let sha256: String?

        static let missing = FileSnapshot(kind: .missing, content: nil, sha256: nil)
        static let directory = FileSnapshot(kind: .directory, content: nil, sha256: nil)

        static func file(_ content: String) -> FileSnapshot {
            let digest = SHA256.hash(data: Data(content.utf8)).map { String(format: "%02x", $0) }.joined()
            return FileSnapshot(kind: .file, content: content, sha256: digest)
        }
    }

    enum ExpectedSHA {
        case missing
        case hash(String)

        func matches(_ snapshot: FileSnapshot) -> Bool {
            switch self {
            case .missing: snapshot.kind == .missing
            case let .hash(value): snapshot.kind == .file && snapshot.sha256 == value
            }
        }
    }

    struct StageResult {
        let path: String
        let changed: Bool
        let match: NativeJSONValue?
    }
}
