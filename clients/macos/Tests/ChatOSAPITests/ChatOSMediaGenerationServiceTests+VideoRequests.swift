import ChatOSCore
import Foundation
import AppKit
import XCTest
@testable import ChatOSAPI

extension ChatOSMediaGenerationServiceTests {
    func testGenerateVideoCreatesPollsAndDownloadsDirectlyFromProvider() async throws {
        let transport = MediaGenerationTransport()
        let progress = VideoProgressRecorder()
        let client = ChatOSAPIClient(
            configuration: .init(baseURL: URL(string: "https://example.com")!),
            accessToken: "token",
            transport: transport
        )

        let result = try await ChatOSMediaGenerationService(
            client: client,
            providerTransport: transport,
            videoPollIntervalNanoseconds: 0
        ).generateVideo(
            .init(
                clientRequestID: "stable-video-attempt-1",
                modelConfigID: "video-model",
                prompt: "camera circles a paper city",
                size: "768P",
                seconds: 4
            )
        ) { value in
            await progress.append(value)
        }

        XCTAssertEqual(result.id, "video-1")
        XCTAssertEqual(result.modelName, "MiniMax-H3")
        XCTAssertTrue(result.videoData.isEmpty)
        XCTAssertEqual(try downloadedVideoData(result), Data("mp4-data".utf8))
        XCTAssertEqual(result.mimeType, "video/mp4")
        let progressValues = await progress.values()
        XCTAssertEqual(progressValues.map(\.status), ["queued", "completed", "downloading"])

        let requests = await transport.allRequests()
        XCTAssertEqual(requests.map(\.url.path), [
            "/api/user/model-configs/video-model",
            "/v1/videos",
            "/v1/videos/video-1",
            "/video-1.mp4",
        ])
        XCTAssertEqual(requests[1].method, "POST")
        XCTAssertEqual(requests[1].headers["Idempotency-Key"], "stable-video-attempt-1")
        XCTAssertEqual(requests[2].method, "GET")
        XCTAssertEqual(requests[3].headers["Accept"], "video/mp4")
        XCTAssertTrue(requests[1...2].allSatisfy {
            $0.headers["Authorization"] == "Bearer video-secret"
        })
        XCTAssertNil(requests[3].headers["Authorization"])

        let body = try XCTUnwrap(requests[1].body)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(payload["model"] as? String, "MiniMax-H3")
        XCTAssertEqual(payload["size"] as? String, "768p")
        XCTAssertEqual(payload["duration"] as? Int, 4)
        XCTAssertEqual(payload["prompt"] as? String, "camera circles a paper city")
    }

    func testUnifiedH3RejectsMixingFrameAndPreviousVideo() async throws {
        let transport = NewAPIVideoTransport()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let frame = ImageGenerationInputImage(
            name: "first.png", mimeType: "image/png", base64Data: png.base64EncodedString()
        )
        let video = VideoGenerationInputVideo(
            name: "previous.mp4", mimeType: "video/mp4", base64Data: Data([0x01]).base64EncodedString()
        )
        do {
            _ = try await unifiedVideoService(transport).generateVideo(.init(
                modelConfigID: "h3", prompt: "Continue", size: "768P", seconds: 4,
                inputImage: frame, referenceVideo: video
            )) { _ in }
            XCTFail("Frame mode and reference-video mode must be mutually exclusive")
        } catch {
            let requests = await transport.allRequests()
            XCTAssertEqual(requests.count, 1)
        }
    }

    func testUnifiedH3EncodesFirstAndLastFramesAsDataURLs() async throws {
        let transport = NewAPIVideoTransport()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let first = ImageGenerationInputImage(name: "first.png", mimeType: "image/png", base64Data: png.base64EncodedString())
        let last = ImageGenerationInputImage(name: "last.png", mimeType: "image/png", base64Data: png.base64EncodedString())
        _ = try await unifiedVideoService(transport).generateVideo(.init(
            modelConfigID: "h3", prompt: "Move", size: "768P", seconds: 4,
            inputImage: first, lastFrameImage: last
        )) { _ in }
        let requests = await transport.allRequests()
        let create = try XCTUnwrap(requests.first { $0.url.path == "/v1/videos" })
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(create.body)) as? [String: Any])
        let metadata = try XCTUnwrap(payload["metadata"] as? [String: Any])
        XCTAssertEqual(payload["prompt"] as? String, "Move")
        let expectedDataURL = "data:image/png;base64,\(png.base64EncodedString())"
        XCTAssertEqual(metadata["first_frame_image"] as? String, expectedDataURL)
        XCTAssertEqual(metadata["last_frame_image"] as? String, expectedDataURL)
        XCTAssertEqual(metadata["ratio"] as? String, "adaptive")
        XCTAssertNil(payload["content"])
        XCTAssertFalse(requests.contains { $0.url.path == "/api/chatos/media/uploads" })
        XCTAssertFalse(requests.contains { $0.url.host == "storage.example" })
    }

    func testUnifiedH3StreamsFileBackedFirstAndLastFramesIntoTemporaryRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "chatos-frame-request-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let firstURL = root.appendingPathComponent("first.png")
        let lastURL = root.appendingPathComponent("last.png")
        try png.write(to: firstURL)
        try png.write(to: lastURL)
        let transport = NewAPIVideoTransport()

        _ = try await unifiedVideoService(transport).generateVideo(.init(
            modelConfigID: "h3",
            prompt: "Move",
            size: "768P",
            seconds: 4,
            inputImage: .init(name: "first.png", mimeType: "image/png", fileURL: firstURL),
            lastFrameImage: .init(name: "last.png", mimeType: "image/png", fileURL: lastURL)
        )) { _ in }

        let bodyFiles = await transport.allFileBackedBodies()
        let bodyFile = try XCTUnwrap(bodyFiles.onlyMediaBody)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bodyFile.url.path))
        let requests = await transport.allRequests()
        let create = try XCTUnwrap(requests.first { $0.url.path == "/v1/videos" })
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(create.body)) as? [String: Any]
        )
        let metadata = try XCTUnwrap(payload["metadata"] as? [String: Any])
        let expectedDataURL = "data:image/png;base64,\(png.base64EncodedString())"
        XCTAssertEqual(metadata["first_frame_image"] as? String, expectedDataURL)
        XCTAssertEqual(metadata["last_frame_image"] as? String, expectedDataURL)
    }

    func testNonH3VideoModelIsRejectedBeforeSubmission() async throws {
        let transport = NewAPIVideoTransport(model: "doubao-seedance-2-5-260628")
        do {
            _ = try await unifiedVideoService(transport).generateVideo(.init(
                modelConfigID: "h3", prompt: "Animate this", size: "720p", seconds: 4
            )) { _ in }
            XCTFail("Only MiniMax-H3 may use video generation")
        } catch MediaGenerationClientError.unsupportedVideoModel(let model) {
            XCTAssertEqual(model, "doubao-seedance-2-5-260628")
            let requests = await transport.allRequests()
            XCTAssertEqual(requests.count, 1)
        }
    }

    func testGenerateVideoSendsFirstFrameDataURLDirectlyToNewAPI() async throws {
        let transport = MediaGenerationTransport()
        let client = ChatOSAPIClient(
            configuration: .init(baseURL: URL(string: "https://example.com")!),
            accessToken: "token",
            transport: transport
        )

        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        _ = try await ChatOSMediaGenerationService(
            client: client,
            providerTransport: transport,
            videoPollIntervalNanoseconds: 0
        ).generateVideo(
            .init(
                modelConfigID: "video-model",
                prompt: "the paper boat starts moving",
                size: "768P",
                seconds: 4,
                inputImage: .init(
                    name: "first-frame.png",
                    mimeType: "image/png",
                    base64Data: png.base64EncodedString()
                )
            )
        ) { _ in }

        let requests = await transport.allRequests()
        XCTAssertFalse(requests.contains { $0.url.path == "/api/chatos/media/uploads" })
        XCTAssertFalse(requests.contains { $0.url.host == "storage.example" })

        let create = try XCTUnwrap(requests.first { $0.url.path == "/v1/videos" })
        XCTAssertEqual(create.headers["Content-Type"], "application/json")
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(create.body)) as? [String: Any]
        )
        let metadata = try XCTUnwrap(payload["metadata"] as? [String: Any])
        XCTAssertEqual(
            metadata["first_frame_image"] as? String,
            "data:image/png;base64,\(png.base64EncodedString())"
        )
    }

    func testAllConfiguredProvidersUseUnifiedNewAPIProtocol() async throws {
        for provider in ["gpt", "openai", " GPT ", ""] {
            let transport = NewAPIVideoTransport(provider: provider)
            let progress = VideoProgressRecorder()
            let service = unifiedVideoService(transport)
            let result = try await service.generateVideo(.init(
                modelConfigID: "h3", prompt: "A running dog", size: "768P", seconds: 4, ratio: "9:16"
            )) { await progress.append($0) }
            XCTAssertEqual(try downloadedVideoData(result), Data("mp4-data".utf8))
            let requests = await transport.allRequests()
            XCTAssertEqual(requests.map(\.url.path), [
                "/api/user/model-configs/h3", "/v1/videos",
                "/v1/videos/video-h3", "/result.mp4",
            ])
            XCTAssertEqual(requests.map(\.method), ["GET", "POST", "GET", "GET"])
            XCTAssertTrue(requests[1...2].allSatisfy { $0.headers["Authorization"] == "Bearer new-api-token" })
            XCTAssertNil(requests[3].headers["Authorization"])
            XCTAssertEqual(requests[1].headers["Content-Type"], "application/json")
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests[1].body)) as? [String: Any])
            XCTAssertEqual(payload["model"] as? String, "MiniMax-H3")
            XCTAssertEqual(payload["prompt"] as? String, "A running dog")
            XCTAssertEqual(payload["duration"] as? Int, 4)
            XCTAssertEqual(payload["size"] as? String, "768p")
            XCTAssertEqual((payload["metadata"] as? [String: Any])?["ratio"] as? String, "9:16")
            XCTAssertNil(payload["content"])
            XCTAssertNil(payload["input_reference"])
            XCTAssertNil(payload["resolution"])
            XCTAssertNil(payload["seconds"])
            let values = await progress.values()
            XCTAssertEqual(values.map(\.status), ["queued", "completed", "downloading"])
        }
    }

    func testUnifiedH3ReferenceImageUsesDataURLAndAdaptiveRatio() async throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let transport = NewAPIVideoTransport()
        _ = try await unifiedVideoService(transport).generateVideo(.init(
            modelConfigID: "h3", prompt: "Animate this", size: "2K", seconds: 15,
            inputImage: .init(name: "first.png", mimeType: "image/png", base64Data: png.base64EncodedString())
        )) { _ in }
        let requests = await transport.allRequests()
        let create = try XCTUnwrap(requests.first { $0.url.path == "/v1/videos" })
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(create.body)) as? [String: Any])
        let metadata = try XCTUnwrap(payload["metadata"] as? [String: Any])
        XCTAssertEqual(
            metadata["first_frame_image"] as? String,
            "data:image/png;base64,\(png.base64EncodedString())"
        )
        XCTAssertNil(payload["input_reference"])
        XCTAssertNil(payload["content"])
        XCTAssertEqual(metadata["ratio"] as? String, "adaptive")
        XCTAssertEqual(payload["duration"] as? Int, 15)
        XCTAssertEqual(payload["size"] as? String, "2k")
    }

    func testH3EncodesReferenceVideoAndAudioAsDataURLs() async throws {
        let transport = NewAPIVideoTransport()
        _ = try await unifiedVideoService(transport).generateVideo(.init(
            modelConfigID: "h3", prompt: "参考这段视频", size: "768P", seconds: 8,
            referenceVideo: .init(
                name: "previous.mp4", mimeType: "video/mp4",
                base64Data: Data("video-bytes".utf8).base64EncodedString()
            ),
            referenceAudio: .init(
                name: "rhythm.mp3", mimeType: "audio/mpeg",
                base64Data: Data("audio-bytes".utf8).base64EncodedString()
            ),
            referencePurpose: .reference,
            ratio: "16:9"
        )) { _ in }

        let requests = await transport.allRequests()
        XCTAssertFalse(requests.contains { $0.url.path == "/api/chatos/media/uploads" })
        let create = try XCTUnwrap(requests.first { $0.url.path == "/v1/videos" })
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(create.body)) as? [String: Any]
        )
        XCTAssertEqual(payload["model"] as? String, "MiniMax-H3")
        XCTAssertEqual(payload["duration"] as? Int, 8)
        XCTAssertEqual(payload["size"] as? String, "768p")
        let metadata = try XCTUnwrap(payload["metadata"] as? [String: Any])
        XCTAssertEqual(metadata["video_url"] as? String, "data:video/mp4;base64,dmlkZW8tYnl0ZXM=")
        XCTAssertEqual(metadata["audio_url"] as? String, "data:audio/mpeg;base64,YXVkaW8tYnl0ZXM=")
    }

    func testH3StreamsFileBackedReferenceVideoAndDeletesTemporaryRequest() async throws {
        let sourceURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "chatos-reference-\(UUID().uuidString).mp4"
        )
        let sourceBytes = Data((0..<150_000).map { UInt8($0 % 251) })
        try sourceBytes.write(to: sourceURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        let input = VideoGenerationInputVideo(
            name: "previous.mp4",
            mimeType: "video/mp4",
            fileURL: sourceURL
        )
        XCTAssertTrue(input.base64Data.isEmpty)

        let transport = NewAPIVideoTransport()
        _ = try await unifiedVideoService(transport).generateVideo(.init(
            modelConfigID: "h3",
            prompt: "继续这个镜头",
            size: "768P",
            seconds: 8,
            referenceVideo: input,
            referencePurpose: .extend,
            ratio: "16:9"
        )) { _ in }

        let bodyFiles = await transport.allFileBackedBodies()
        let bodyFile = try XCTUnwrap(bodyFiles.onlyMediaBody)
        XCTAssertNotEqual(bodyFile.url, sourceURL)
        XCTAssertGreaterThan(bodyFile.byteCount, sourceBytes.count)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bodyFile.url.path))

        let requests = await transport.allRequests()
        let create = try XCTUnwrap(requests.first { $0.url.path == "/v1/videos" })
        XCTAssertNil(create.bodyFile)
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(create.body)) as? [String: Any]
        )
        let metadata = try XCTUnwrap(payload["metadata"] as? [String: Any])
        XCTAssertEqual(
            metadata["video_url"] as? String,
            "data:video/mp4;base64,\(sourceBytes.base64EncodedString())"
        )
    }
}
