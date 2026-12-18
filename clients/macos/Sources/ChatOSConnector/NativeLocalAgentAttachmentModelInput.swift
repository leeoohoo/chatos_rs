import ChatOSCore
import ChatOSMediaWorkerClient
import ChatOSMediaWorkerProtocol
import CryptoKit
import Foundation

enum NativeLocalAgentAttachmentModelInput {
    // Match the shared MCP runtime's image budget. The Local Agent transport can chunk
    // logical messages, but model inputs remain independently bounded.
    static let maximumModelBytes = 2 * 1_024 * 1_024
    private static let outputPixelSizes = [4_096, 3_072, 2_048, 1_536, 1_024, 768, 512]

    static func imageURL(
        source: NativeLocalAgentVerifiedAttachmentFile,
        record: LocalAgentConversationAttachmentRecord,
        ownerUserID: String,
        mediaWorker: any MediaWorkerImageNormalizing = MediaWorkerProcessClient.shared
    ) async throws -> String {
        try Task.checkCancellation()
        guard record.mediaType.lowercased().hasPrefix("image/") else {
            throw NativeLocalAgentAttachmentModelInputError.notImage
        }
        guard source.identity.byteCount == Int64(record.byteSize),
              record.byteSize > 0,
              record.byteSize <= UInt64(NativeLocalAgentAttachmentVault.maximumAttachmentBytes) else {
            throw NativeLocalAgentAttachmentModelInputError.invalidImage
        }

        let output = try await normalizedImage(
            source: source,
            ownerUserID: ownerUserID,
            mediaWorker: mediaWorker
        )
        return "data:\(output.mime);base64,\(output.bytes.base64EncodedString())"
    }

    private static func normalizedImage(
        source: NativeLocalAgentVerifiedAttachmentFile,
        ownerUserID: String,
        mediaWorker: any MediaWorkerImageNormalizing
    ) async throws -> (bytes: Data, mime: String) {
        let root = source.url.deletingLastPathComponent().appendingPathComponent(
            ".model-image-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        do {
            try FileManager.default.createDirectory(
                at: root,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw NativeLocalAgentAttachmentModelInputError.processingUnavailable
        }
        defer { try? FileManager.default.removeItem(at: root) }

        for (index, maximumPixels) in outputPixelSizes.enumerated() {
            try Task.checkCancellation()
            let destination = root.appendingPathComponent("attempt-\(index).png", isDirectory: false)
            guard FileManager.default.createFile(
                atPath: destination.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw NativeLocalAgentAttachmentModelInputError.processingUnavailable
            }
            do {
                let descriptor = try await mediaWorker.normalizePNG(
                    sourceURL: source.url,
                    sourceIdentity: source.identity,
                    destinationURL: destination,
                    ownerUserID: ownerUserID,
                    maximumSourceBytes: NativeLocalAgentAttachmentVault.maximumAttachmentBytes,
                    maximumSourcePixelCount: NativePluginModelImageNormalizer.maximumSourcePixelCount,
                    maximumOutputPixelSize: maximumPixels,
                    maximumOutputBytes: maximumModelBytes
                )
                try Task.checkCancellation()
                let bytes = try Data(contentsOf: destination, options: [.mappedIfSafe])
                guard descriptor.path == destination.path,
                      descriptor.mimeType == "image/png",
                      descriptor.byteCount == bytes.count,
                      descriptor.byteCount <= maximumModelBytes,
                      descriptor.pixelWidth > 0,
                      descriptor.pixelHeight > 0,
                      max(descriptor.pixelWidth, descriptor.pixelHeight) <= maximumPixels,
                      sha256(bytes) == descriptor.sha256.lowercased() else {
                    throw NativeLocalAgentAttachmentModelInputError.invalidImage
                }
                return (bytes, descriptor.mimeType)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as MediaWorkerProcessClientError {
                if case .requestRejected(code: "output_too_large") = error,
                   index < outputPixelSizes.count - 1 {
                    continue
                }
                if case let .requestRejected(code) = error {
                    switch code {
                    case "invalid_image", "unauthorized_path", "invalid_request":
                        throw NativeLocalAgentAttachmentModelInputError.invalidImage
                    case "output_too_large":
                        throw NativeLocalAgentAttachmentModelInputError.imageTooLarge
                    default:
                        throw NativeLocalAgentAttachmentModelInputError.processingUnavailable
                    }
                }
                throw NativeLocalAgentAttachmentModelInputError.processingUnavailable
            } catch let error as NativeLocalAgentAttachmentModelInputError {
                throw error
            } catch {
                throw NativeLocalAgentAttachmentModelInputError.processingUnavailable
            }
        }
        throw NativeLocalAgentAttachmentModelInputError.imageTooLarge
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

enum NativeLocalAgentAttachmentModelInputError: LocalizedError, Equatable {
    case notImage, invalidImage, imageTooLarge, processingUnavailable, requiresImageReader

    var errorDescription: String? {
        switch self {
        case .notImage:
            "This attachment is not an image. Use content for text or workspace in a Task for file processing."
        case .invalidImage:
            "The verified attachment could not be decoded as an image, or exceeds the safe pixel limit."
        case .imageTooLarge:
            "The image could not fit the model transport budget. Provide a smaller image or use an authorized image-processing capability."
        case .processingUnavailable:
            "The isolated image-processing worker is unavailable. Try the attachment again."
        case .requiresImageReader:
            "Use read_image to inspect this image attachment."
        }
    }
}
