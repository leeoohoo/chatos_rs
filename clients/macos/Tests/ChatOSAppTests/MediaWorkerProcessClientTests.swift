import AppKit
import AVFoundation
import ChatOSCore
import ChatOSMediaWorkerClient
import CoreVideo
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import ChatOSApp

final class MediaWorkerProcessClientTests: XCTestCase {
    func testSequentialNormalizationsReleaseParentFileDescriptors() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_TEST_MEDIA_WORKER_PATH"],
              !path.isEmpty else {
            throw XCTSkip("Set CHATOS_TEST_MEDIA_WORKER_PATH to run media FD regression.")
        }
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.png")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 32,
            pixelsHigh: 16,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: source)
        let client = MediaWorkerProcessClient(
            executableURL: URL(fileURLWithPath: path),
            timeout: 10
        )

        try await normalizeForFileDescriptorRegression(
            client: client,
            source: source,
            destination: root.appendingPathComponent("warmup.png")
        )
        let baseline = Self.openFileDescriptorCount()
        for index in 0..<40 {
            try await normalizeForFileDescriptorRegression(
                client: client,
                source: source,
                destination: root.appendingPathComponent("output-\(index).png")
            )
        }

        XCTAssertLessThanOrEqual(
            Self.openFileDescriptorCount(),
            baseline + 3,
            "sequential Media Workers must release all parent-owned pipe descriptors"
        )
    }

    @MainActor
    func testBuiltWorkerExtractsLastVideoFrameOutOfProcess() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_TEST_MEDIA_WORKER_PATH"],
              !path.isEmpty else {
            throw XCTSkip("Set CHATOS_TEST_MEDIA_WORKER_PATH to run video-frame integration.")
        }
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.mov")
        let destination = root.appendingPathComponent("frame.png")
        try await makeVideo(at: source)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: destination.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        ))

        let result = try await MediaWorkerProcessClient(
            executableURL: URL(fileURLWithPath: path),
            timeout: 10
        ).extractLastVideoFramePNG(
            sourceURL: source,
            destinationURL: destination,
            ownerUserID: "process-client-test",
            maximumSourceBytes: 512 * 1_024 * 1_024,
            maximumOutputPixelSize: 4_096,
            maximumOutputBytes: 20 * 1_024 * 1_024
        )

        XCTAssertEqual(result.path, destination.path)
        XCTAssertEqual(result.pixelWidth, 64)
        XCTAssertEqual(result.pixelHeight, 32)
        XCTAssertNotNil(NSBitmapImageRep(data: try Data(contentsOf: destination)))
    }

    @MainActor
    func testBuiltWorkerExtractsBoundedVideoPoster() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_TEST_MEDIA_WORKER_PATH"],
              !path.isEmpty else {
            throw XCTSkip("Set CHATOS_TEST_MEDIA_WORKER_PATH to run video-poster integration.")
        }
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.mov")
        let destination = root.appendingPathComponent("poster.png")
        try await makeVideo(at: source)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]
        ))

        let poster = try await MediaWorkerProcessClient(executableURL: URL(fileURLWithPath: path), timeout: 10)
            .extractVideoPosterPNG(
                sourceURL: source,
                destinationURL: destination,
                ownerUserID: "process-client-test",
                maximumSourceBytes: 512 * 1_024 * 1_024,
                maximumOutputPixelSize: 32,
                maximumOutputBytes: 512 * 1_024
            )
        XCTAssertEqual(poster.pixelWidth, 32)
        XCTAssertEqual(poster.pixelHeight, 16)
        XCTAssertNotNil(NSBitmapImageRep(data: try Data(contentsOf: destination)))
    }

    @MainActor
    func testStoryVideoTailExtractionReturnsLeaseOwnedWorkerArtifact() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_TEST_MEDIA_WORKER_PATH"],
              !path.isEmpty else {
            throw XCTSkip("Set CHATOS_TEST_MEDIA_WORKER_PATH to run Story tail integration.")
        }
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("story.mov")
        try await makeVideo(at: source)

        var frame: GeneratedMediaFile? = try await StoryVideoFrameExtractor.lastFramePNG(
            from: source,
            ownerUserID: "process-client-test",
            temporaryDirectory: root,
            availableCapacityOverride: Int64.max,
            mediaWorker: MediaWorkerProcessClient(
                executableURL: URL(fileURLWithPath: path),
                timeout: 10
            )
        )
        let output = try XCTUnwrap(frame?.url)
        let artifact = output.deletingLastPathComponent()
        XCTAssertNotNil(NSBitmapImageRep(data: try Data(contentsOf: output)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: artifact.path))
        frame = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: artifact.path))
    }

    func testMediaStudioThumbnailRunsThroughBuiltWorker() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_TEST_MEDIA_WORKER_PATH"],
              !path.isEmpty else {
            throw XCTSkip("Set CHATOS_TEST_MEDIA_WORKER_PATH to run thumbnail integration.")
        }
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 128,
            pixelsHigh: 64,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))

        let thumbnail = try await MediaStudioImageLoader.thumbnail(
            for: .init(
                id: "real-worker-thumbnail",
                mimeType: "image/png",
                base64Data: png.base64EncodedString()
            ),
            ownerUserID: "process-client-test",
            maximumDisplayPixelSize: 32,
            temporaryDirectory: root,
            availableCapacityOverride: Int64.max,
            mediaWorker: MediaWorkerProcessClient(
                executableURL: URL(fileURLWithPath: path),
                timeout: 10
            )
        )

        XCTAssertEqual(thumbnail.image.width, 32)
        XCTAssertEqual(thumbnail.image.height, 16)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testProjectImagePreviewSourceBackedRunsThroughBuiltWorkerWithoutCopy() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_TEST_MEDIA_WORKER_PATH"],
              !path.isEmpty else {
            throw XCTSkip("Set CHATOS_TEST_MEDIA_WORKER_PATH to run project-preview integration.")
        }
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 96,
            pixelsHigh: 48,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let sourceURL = root.appendingPathComponent("project-preview-source.png")
        try png.write(to: sourceURL)

        let preview = try await ProjectImagePreviewLoader.decode(
            content: "",
            isBinary: true,
            sourceFileURL: sourceURL,
            ownerUserID: "process-client-test",
            temporaryDirectory: root,
            availableCapacityOverride: Int64.max,
            mediaWorker: MediaWorkerProcessClient(
                executableURL: URL(fileURLWithPath: path),
                timeout: 10
            )
        )

        XCTAssertEqual(preview?.image.width, 96)
        XCTAssertEqual(preview?.image.height, 48)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: root.path),
            [sourceURL.lastPathComponent]
        )
    }

    @MainActor
    func testPetFilePreviewSourceBackedRunsThroughBuiltWorkerWithoutCopy() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_TEST_MEDIA_WORKER_PATH"],
              !path.isEmpty else {
            throw XCTSkip("Set CHATOS_TEST_MEDIA_WORKER_PATH to run pet-preview integration.")
        }
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 72,
            pixelsHigh: 36,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let sourceURL = root.appendingPathComponent("pet-preview-source.png")
        try png.write(to: sourceURL)
        let file = ProjectFileContent(
            path: sourceURL.path,
            displayPath: sourceURL.path,
            name: sourceURL.lastPathComponent,
            contentType: "image/png",
            isBinary: true,
            isWritable: true,
            size: Int64(png.count),
            modifiedAt: Date(),
            content: "",
            sourceFileURL: sourceURL
        )

        let preview = await PetFileImagePreviewCache.image(
            for: file,
            ownerUserID: "pet-process-client-test",
            temporaryDirectory: root,
            availableCapacityOverride: Int64.max,
            mediaWorker: MediaWorkerProcessClient(
                executableURL: URL(fileURLWithPath: path),
                timeout: 10
            )
        )

        XCTAssertEqual(preview?.representations.first?.pixelsWide, 72)
        XCTAssertEqual(preview?.representations.first?.pixelsHigh, 36)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: root.path),
            [sourceURL.lastPathComponent]
        )
    }

    func testAgentAvatarNormalizationRunsThroughBuiltWorker() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_TEST_MEDIA_WORKER_PATH"],
              !path.isEmpty else {
            throw XCTSkip("Set CHATOS_TEST_MEDIA_WORKER_PATH to run avatar integration.")
        }
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("avatar-source.png")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 320,
            pixelsHigh: 160,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: source)

        let avatar = try await AgentAvatarImageLoader.normalizedData(
            forFile: source,
            ownerUserID: "process-client-test",
            temporaryDirectory: root,
            availableCapacityOverride: Int64.max,
            mediaWorker: MediaWorkerProcessClient(
                executableURL: URL(fileURLWithPath: path),
                timeout: 10
            )
        )

        let decoded = try XCTUnwrap(NSBitmapImageRep(data: avatar))
        XCTAssertEqual(decoded.pixelsWide, 256)
        XCTAssertEqual(decoded.pixelsHigh, 256)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: root.path),
            [source.lastPathComponent]
        )
    }

    func testStoryNormalizationRunsThroughBuiltWorkerAndLeaseArtifact() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_TEST_MEDIA_WORKER_PATH"],
              !path.isEmpty else {
            throw XCTSkip("Set CHATOS_TEST_MEDIA_WORKER_PATH to run Story integration.")
        }
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 48,
            pixelsHigh: 24,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        var file: GeneratedMediaFile? = try await MediaStudioImageLoader.normalizedPNGFile(
            for: .init(
                id: "real-media-worker",
                mimeType: "image/png",
                base64Data: png.base64EncodedString()
            ),
            ownerUserID: "process-client-test",
            temporaryDirectory: root,
            availableCapacityOverride: Int64.max,
            mediaWorker: MediaWorkerProcessClient(
                executableURL: URL(fileURLWithPath: path),
                timeout: 10
            )
        )
        let output = try XCTUnwrap(file?.url)
        let artifact = output.deletingLastPathComponent()
        let decoded = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: output)))
        XCTAssertEqual(decoded.pixelsWide, 48)
        XCTAssertEqual(decoded.pixelsHigh, 24)
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: root.path)),
            [artifact.lastPathComponent]
        )
        file = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: artifact.path))
    }

    func testBuiltWorkerCompletesHandshakeAndNormalizesOutOfProcess() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_TEST_MEDIA_WORKER_PATH"],
              !path.isEmpty else {
            throw XCTSkip("Set CHATOS_TEST_MEDIA_WORKER_PATH to run packaged-worker integration.")
        }
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.png")
        let destination = root.appendingPathComponent("destination.png")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 32,
            pixelsHigh: 16,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: source)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: destination.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        ))

        let result = try await MediaWorkerProcessClient(
            executableURL: URL(fileURLWithPath: path),
            timeout: 10
        ).normalizePNG(
            sourceURL: source,
            destinationURL: destination,
            ownerUserID: "process-client-test",
            maximumSourceBytes: 20 * 1_024 * 1_024,
            maximumSourcePixelCount: 64_000_000,
            maximumOutputPixelSize: 8_192,
            maximumOutputBytes: 20 * 1_024 * 1_024
        )

        XCTAssertEqual(result.path, destination.path)
        XCTAssertEqual(result.pixelWidth, 32)
        XCTAssertEqual(result.pixelHeight, 16)
        XCTAssertGreaterThan(result.byteCount, 0)
    }

    func testBuiltWorkerNormalizesJPEGOutOfProcess() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_TEST_MEDIA_WORKER_PATH"],
              !path.isEmpty else {
            throw XCTSkip("Set CHATOS_TEST_MEDIA_WORKER_PATH to run packaged-worker integration.")
        }
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.png")
        let destination = root.appendingPathComponent("destination.jpg")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 32,
            pixelsHigh: 16,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: source)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: destination.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        ))

        let result = try await MediaWorkerProcessClient(
            executableURL: URL(fileURLWithPath: path),
            timeout: 10
        ).normalizeJPEG(
            sourceURL: source,
            destinationURL: destination,
            ownerUserID: "process-client-test",
            maximumSourceBytes: 20 * 1_024 * 1_024,
            maximumSourcePixelCount: 64_000_000,
            maximumOutputPixelSize: 4_096,
            maximumOutputBytes: 20 * 1_024 * 1_024,
            compressionQuality: 0.82
        )

        let data = try Data(contentsOf: destination)
        XCTAssertEqual(result.mimeType, "image/jpeg")
        XCTAssertEqual(result.pixelWidth, 32)
        XCTAssertEqual(result.pixelHeight, 16)
        XCTAssertTrue(data.starts(with: [0xFF, 0xD8]))
        XCTAssertEqual(data.suffix(2), Data([0xFF, 0xD9]))
    }

    func testPastedTIFFNormalizationRunsThroughBuiltWorker() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_TEST_MEDIA_WORKER_PATH"],
              !path.isEmpty else {
            throw XCTSkip("Set CHATOS_TEST_MEDIA_WORKER_PATH to run pasted-image integration.")
        }
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 64,
            pixelsHigh: 32,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let tiff = try XCTUnwrap(bitmap.representation(using: .tiff, properties: [:]))

        let output = try await AppPastedImageNormalizer.normalizeToPNGOffMain(
            tiff,
            ownerUserID: "process-client-test",
            temporaryDirectory: root,
            mediaWorker: MediaWorkerProcessClient(
                executableURL: URL(fileURLWithPath: path),
                timeout: 10
            )
        )

        XCTAssertTrue(output.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "MediaWorkerProcessClientTests-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func normalizeForFileDescriptorRegression(
        client: MediaWorkerProcessClient,
        source: URL,
        destination: URL
    ) async throws {
        XCTAssertTrue(FileManager.default.createFile(
            atPath: destination.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        ))
        defer { try? FileManager.default.removeItem(at: destination) }
        let result = try await client.normalizePNG(
            sourceURL: source,
            destinationURL: destination,
            ownerUserID: "process-client-fd-regression",
            maximumSourceBytes: 1 * 1_024 * 1_024,
            maximumSourcePixelCount: 1 * 1_024 * 1_024,
            maximumOutputPixelSize: 512,
            maximumOutputBytes: 1 * 1_024 * 1_024
        )
        XCTAssertEqual(result.path, destination.path)
    }

    private static func openFileDescriptorCount() -> Int {
        (0..<4_096).reduce(into: 0) { count, descriptor in
            errno = 0
            if fcntl(Int32(descriptor), F_GETFD) >= 0 || errno != EBADF {
                count += 1
            }
        }
    }

    @MainActor
    func testInlineVideoUsesExtensionlessVerifiedMessageFile() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for format in [AgentChatMediaFormat.mov, .mp4] {
            let src = root.appendingPathComponent("source." + format.fileExtension)
            try await makeVideo(at: src, fileType: format == .mp4 ? .mp4 : .mov)
            let file = root.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: src, to: file)
            let bytes = try Data(contentsOf: file)
            let attachment = ProjectAgentMessageAttachment(
                id: "id", name: src.lastPathComponent, mimeType: format.rawValue, size: bytes.count,
                kind: .file, origin: .file, sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            )
            let asset = try await AgentChatMediaLoader.video(.init(attachment: attachment, localFileURL: file), format: format)
            XCTAssertEqual(asset.referenceRestrictions, .forbidAll)
            let frame = try await AVAssetImageGenerator(asset: asset).image(at: .zero)
            XCTAssertEqual(frame.image.width, 64)
        }
    }

    @MainActor
    private func makeVideo(at url: URL, fileType: AVFileType = .mov) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: 64,
                AVVideoHeightKey: 32,
            ]
        )
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 32,
            ]
        )
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
        writer.startSession(atSourceTime: .zero)
        for index in 0..<2 {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(1))
            }
            var optionalBuffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                64,
                32,
                kCVPixelFormatType_32BGRA,
                nil,
                &optionalBuffer
            )
            guard status == kCVReturnSuccess, let buffer = optionalBuffer else {
                throw CocoaError(.fileWriteUnknown)
            }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let address = CVPixelBufferGetBaseAddress(buffer) {
                memset(address, index == 0 ? 40 : 180, CVPixelBufferGetDataSize(buffer))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(
                buffer,
                withPresentationTime: CMTime(value: Int64(index), timescale: 30)
            ) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
    }
}
