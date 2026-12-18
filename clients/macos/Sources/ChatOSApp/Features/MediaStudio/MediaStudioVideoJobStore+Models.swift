import ChatOSCore
import Darwin
import Foundation

extension MediaStudioVideoJobStore {
    struct Workload: Codable, Sendable, Equatable {
        enum Kind: String, Codable, Sendable {
            case genericStudio = "generic_studio"
            case storyVideo = "story_video"
            case storyBatchVideo = "story_batch_video"
        }

        var kind: Kind
        var projectID: UUID?
        var segmentID: String?
        var attemptID: UUID?
        var batchID: UUID?

        static let genericStudio = Workload(kind: .genericStudio)

        static func storyVideo(
            projectID: UUID,
            segmentID: String,
            attemptID: UUID
        ) -> Workload {
            .init(
                kind: .storyVideo,
                projectID: projectID,
                segmentID: segmentID,
                attemptID: attemptID
            )
        }

        static func storyBatchVideo(
            projectID: UUID,
            batchID: UUID,
            segmentID: String,
            attemptID: UUID
        ) -> Workload {
            .init(
                kind: .storyBatchVideo,
                projectID: projectID,
                segmentID: segmentID,
                attemptID: attemptID,
                batchID: batchID
            )
        }

        private init(
            kind: Kind,
            projectID: UUID? = nil,
            segmentID: String? = nil,
            attemptID: UUID? = nil,
            batchID: UUID? = nil
        ) {
            self.kind = kind
            self.projectID = projectID
            self.segmentID = segmentID
            self.attemptID = attemptID
            self.batchID = batchID
        }

        var isValid: Bool {
            let validSegment = segmentID.map {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 128
            } ?? false
            return switch kind {
            case .genericStudio:
                projectID == nil && segmentID == nil && attemptID == nil && batchID == nil
            case .storyVideo:
                projectID != nil && validSegment && attemptID != nil && batchID == nil
            case .storyBatchVideo:
                projectID != nil && validSegment && attemptID != nil && batchID != nil
            }
        }
    }

    enum Status: String, Codable, Sendable {
        case prepared
        case submitting
        case submitted
        case running
        case downloading
        case validating
        case finalizing
        case completed
        case submissionUncertain = "submission_uncertain"
        case cancellationRequested = "cancellation_requested"
        case cancelled
        case failed

        var isTerminal: Bool {
            self == .completed || self == .cancelled
        }
    }

    enum RecoveryMode: Sendable, Equatable {
        case create
        case resume(providerJobID: String)
        case needsReview
    }

    enum Activation: String, Codable, Sendable {
        case staged
        case active
    }

    struct Snapshot: Sendable, Equatable {
        var id: UUID
        var ownerUserID: String
        var workload: Workload
        var isActive: Bool
        var sessionEpoch: UUID
        var idempotencyKey: String
        var providerJobID: String?
        var status: Status
        var retryCount: Int
        var stateVersion: Int
        var failurePhase: String?
        var failureMessage: String?
        var retryable: Bool
        var updatedAt: Date
    }

    struct Execution: Sendable {
        var snapshot: Snapshot
        var request: VideoGenerationRequest
        var mode: RecoveryMode
        let lease: ExecutionLease?
    }

    struct TerminalMaintenancePolicy: Sendable, Equatable {
        var maximumRecords: Int
        var maximumBytes: Int64
        var minimumAge: TimeInterval
        var maximumRemovals: Int

        init(
            maximumRecords: Int = 512,
            maximumBytes: Int64 = 16 * 1_024 * 1_024,
            minimumAge: TimeInterval = 30 * 24 * 60 * 60,
            maximumRemovals: Int = 64
        ) {
            self.maximumRecords = maximumRecords
            self.maximumBytes = maximumBytes
            self.minimumAge = minimumAge
            self.maximumRemovals = maximumRemovals
        }
    }

    struct TerminalMaintenanceReport: Sendable, Equatable {
        var remainingRecords: Int
        var remainingBytes: Int64
        var removedRecords: Int
        var removedBytes: Int64
        var referencedRecords: Int
        var unreadableRecords: Int
        var referenceFailures: Int
        var resumedTombstones: Int
    }

    final class ExecutionLease: @unchecked Sendable {
        private var descriptor: Int32?

        init(descriptor: Int32) {
            self.descriptor = descriptor
        }

        deinit {
            guard let descriptor else { return }
            _ = flock(descriptor, LOCK_UN)
            _ = Darwin.close(descriptor)
        }
    }

    enum InputKind: String, Codable, Hashable {
        case firstFrame
        case lastFrame
        case referenceVideo
        case referenceAudio

        var maximumBytes: Int {
            switch self {
            case .firstFrame, .lastFrame:
                MediaStudioInputArtifactStore.maximumBytes
            case .referenceVideo:
                47 * 1_024 * 1_024
            case .referenceAudio:
                MediaStudioInputArtifactStore.maximumBytes
            }
        }
    }

    struct InputArtifact: Codable, Equatable {
        var kind: InputKind
        var filename: String
        var originalName: String
        var mimeType: String
        var byteCount: Int
        var sha256: String
    }

    struct StoredRequest: Codable, Equatable {
        var modelConfigID: String
        var prompt: String
        var size: String
        var seconds: Int
        var referencePurpose: String
        var ratio: String
        var inputs: [InputArtifact]
    }

    struct Record: Codable {
        var formatVersion: Int
        var id: UUID
        var ownerUserID: String
        /// Missing in format-v1 manifests written before workload partitioning. Those records
        /// are generic Studio jobs by construction and remain readable without rewriting.
        var workload: Workload?
        /// Missing in v1/v2. Those records were published as runnable jobs before the staged
        /// Story ownership-transfer protocol existed and therefore resolve to `active`.
        var activation: Activation?
        var sessionEpoch: UUID
        var idempotencyKey: String
        var providerJobID: String?
        var status: Status
        var retryCount: Int
        var stateVersion: Int
        var failurePhase: String?
        var failureMessage: String?
        var retryable: Bool
        var createdAt: Date
        var updatedAt: Date
        var request: StoredRequest
    }

    struct StagedRecord {
        var record: Record
        var folder: URL
        var leaseDescriptor: Int32
    }

    struct TerminalCandidate {
        var record: Record
        var byteCount: Int64
    }
}
