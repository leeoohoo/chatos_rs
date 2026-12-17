import ChatOSCore
import Foundation
import AppKit
import XCTest
@testable import ChatOSAPI

extension ChatOSMediaGenerationServiceTests {
    func testH3StreamsFileBackedVideoAndAudioIntoOneTemporaryRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "chatos-reference-media-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let videoURL = root.appendingPathComponent("previous.mp4")
        let audioURL = root.appendingPathComponent("rhythm.mp3")
        let videoBytes = Data((0..<120_000).map { UInt8($0 % 251) })
        let audioBytes = Data((0..<80_000).map { UInt8(($0 * 3) % 253) })
        try videoBytes.write(to: videoURL)
        try audioBytes.write(to: audioURL)

        let transport = NewAPIVideoTransport()
        _ = try await unifiedVideoService(transport).generateVideo(.init(
            modelConfigID: "h3",
            prompt: "跟随参考节奏",
            size: "768P",
            seconds: 8,
            referenceVideo: .init(
                name: "previous.mp4",
                mimeType: "video/mp4",
                fileURL: videoURL
            ),
            referenceAudio: .init(
                name: "rhythm.mp3",
                mimeType: "audio/mpeg",
                fileURL: audioURL
            ),
            ratio: "16:9"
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
        XCTAssertEqual(
            metadata["video_url"] as? String,
            "data:video/mp4;base64,\(videoBytes.base64EncodedString())"
        )
        XCTAssertEqual(
            metadata["audio_url"] as? String,
            "data:audio/mpeg;base64,\(audioBytes.base64EncodedString())"
        )
    }

    func testFileBackedVideoTemporaryRequestIsDeletedWhenProviderRejectsCreation() async throws {
        let sourceURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "chatos-reference-failure-\(UUID().uuidString).mp4"
        )
        try Data("video-on-disk".utf8).write(to: sourceURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let transport = NewAPIVideoTransport(failAt: "create")

        do {
            _ = try await unifiedVideoService(transport).generateVideo(.init(
                modelConfigID: "h3",
                prompt: "继续这个镜头",
                size: "768P",
                seconds: 8,
                referenceVideo: .init(
                    name: "previous.mp4",
                    mimeType: "video/mp4",
                    fileURL: sourceURL
                ),
                referencePurpose: .extend,
                ratio: "16:9"
            )) { _ in }
            XCTFail("Provider rejection unexpectedly succeeded")
        } catch {
            let bodyFiles = await transport.allFileBackedBodies()
            let bodyFile = try XCTUnwrap(bodyFiles.onlyMediaBody)
            XCTAssertFalse(FileManager.default.fileExists(atPath: bodyFile.url.path))
        }
    }

    func testFileBackedVideoRejectsLowDiskBeforeCreatingTemporaryRequest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "chatos-reference-low-disk-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceURL = root.appendingPathComponent("source.mp4")
        try Data("video-on-disk".utf8).write(to: sourceURL)
        let placeholder = "__VIDEO_PLACEHOLDER__"

        do {
            _ = try ChatOSVideoRequestBodyFileWriter.write(
                payload: ["metadata": ["video_url": placeholder]],
                placeholder: placeholder,
                sourceURL: sourceURL,
                mimeType: "video/mp4",
                temporaryDirectory: root,
                availableCapacityOverride: 0
            )
            XCTFail("Low disk capacity unexpectedly created an upload request")
        } catch MediaGenerationClientError.mediaUploadFailed {
            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(atPath: root.path),
                ["source.mp4"]
            )
        }
    }

    func testFileBackedVideoRejectsSymlinkAndOversizedRegularFileBeforePOST() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "chatos-reference-validation-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let realURL = root.appendingPathComponent("real.mp4")
        let linkURL = root.appendingPathComponent("link.mp4")
        try Data("video".utf8).write(to: realURL)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: realURL)
        let oversizedURL = root.appendingPathComponent("oversized.mp4")
        XCTAssertTrue(FileManager.default.createFile(atPath: oversizedURL.path, contents: Data([0])))
        let oversizedHandle = try FileHandle(forWritingTo: oversizedURL)
        try oversizedHandle.truncate(atOffset: UInt64(47 * 1_024 * 1_024 + 1))
        try oversizedHandle.close()

        for sourceURL in [linkURL, oversizedURL] {
            let transport = NewAPIVideoTransport()
            do {
                _ = try await unifiedVideoService(transport).generateVideo(.init(
                    modelConfigID: "h3",
                    prompt: "continue",
                    size: "768P",
                    seconds: 8,
                    referenceVideo: .init(
                        name: sourceURL.lastPathComponent,
                        mimeType: "video/mp4",
                        fileURL: sourceURL
                    ),
                    referencePurpose: .extend,
                    ratio: "16:9"
                )) { _ in }
                XCTFail("Invalid file-backed video unexpectedly succeeded")
            } catch {
                let requests = await transport.allRequests()
                let bodyFiles = await transport.allFileBackedBodies()
                XCTAssertEqual(requests.map(\.url.path), [
                    "/api/user/model-configs/h3",
                ])
                XCTAssertTrue(bodyFiles.isEmpty)
            }
        }
    }

    func testCompletedTaskWithoutMetadataURLFallsBackToContentEndpoint() async throws {
        for result in [NewAPIVideoResult.missingURL, .legacyContentURL] {
            let transport = NewAPIVideoTransport(result: result)
            let generated = try await unifiedVideoService(transport).generateVideo(.init(
                modelConfigID: "h3", prompt: "dog", size: "768P", seconds: 4
            )) { _ in }

            XCTAssertEqual(try downloadedVideoData(generated), Data("mp4-data".utf8))
            let requests = await transport.allRequests()
            let contentRequest = try XCTUnwrap(
                requests.first { $0.url.path == "/v1/videos/video-h3/content" }
            )
            XCTAssertEqual(contentRequest.headers["Authorization"], "Bearer new-api-token")
            XCTAssertEqual(contentRequest.headers["Accept"], "video/mp4")
            XCTAssertFalse(requests.contains { $0.url.host == "cdn.example" })
        }
    }

    func testUnknownVideoStatusKeepsPollingUntilCompleted() async throws {
        let transport = NewAPIVideoTransport(
            creationStatus: "unknown",
            pollStatuses: ["queued", "in_progress", "completed"]
        )
        let progress = VideoProgressRecorder()

        let generated = try await unifiedVideoService(transport).generateVideo(.init(
            modelConfigID: "h3", prompt: "dog", size: "768P", seconds: 4
        )) { await progress.append($0) }

        XCTAssertEqual(try downloadedVideoData(generated), Data("mp4-data".utf8))
        let updates = await progress.values()
        XCTAssertEqual(
            updates.map(\.status),
            ["unknown", "queued", "in_progress", "completed", "downloading"]
        )
        let requests = await transport.allRequests()
        XCTAssertEqual(
            requests.filter { $0.url.path == "/v1/videos/video-h3" }.count,
            3
        )
    }

    func testDownloadedTemporaryVideoIsDeletedWhenResultIsReleased() async throws {
        let transport = NewAPIVideoTransport()
        var result: VideoGenerationResult? = try await unifiedVideoService(transport).generateVideo(.init(
            modelConfigID: "h3",
            prompt: "dog",
            size: "768P",
            seconds: 4
        )) { _ in }
        let fileURL = try XCTUnwrap(result?.videoFile?.url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        result = nil

        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testExplicitVideoErrorFailsEvenWhenStatusIsQueued() async throws {
        let transport = NewAPIVideoTransport(
            creationStatus: "queued",
            jobError: "provider rejected the prompt"
        )

        do {
            _ = try await unifiedVideoService(transport).generateVideo(.init(
                modelConfigID: "h3", prompt: "dog", size: "768P", seconds: 4
            )) { _ in }
            XCTFail("An explicit provider error must fail the task")
        } catch MediaGenerationClientError.videoFailed(let detail) {
            XCTAssertEqual(detail, "provider rejected the prompt")
            let requests = await transport.allRequests()
            XCTAssertFalse(requests.contains { $0.url.path == "/v1/videos/video-h3" })
        }
    }

    func testFailedVideoStatusStopsPolling() async throws {
        let transport = NewAPIVideoTransport(creationStatus: "failed")

        do {
            _ = try await unifiedVideoService(transport).generateVideo(.init(
                modelConfigID: "h3", prompt: "dog", size: "768P", seconds: 4
            )) { _ in }
            XCTFail("A failed provider status must fail the task")
        } catch MediaGenerationClientError.videoFailed {
            let requests = await transport.allRequests()
            XCTAssertFalse(requests.contains { $0.url.path == "/v1/videos/video-h3" })
        }
    }

    func testUnifiedProtocolKeepsConfiguredRoutingPrefix() async throws {
        for base in ["https://api.minimax.io/v1", "https://relay.example/route/v1/"] {
            let transport = NewAPIVideoTransport(base: base, model: "MiniMax-H3")
            _ = try await unifiedVideoService(transport).generateVideo(.init(
                modelConfigID: "h3", prompt: "dog", size: "768P", seconds: 5
            )) { _ in }
            let requests = await transport.allRequests()
            XCTAssertEqual(requests[1].url.absoluteString, base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/videos")
        }
    }

    func testUnifiedH3RejectsInvalidOptionsBeforeSubmission() async throws {
        for (model, size, seconds) in [("MiniMax-H3", "1280x720", 4), ("MiniMax-H3-Max", "768P", 4), ("MiniMax-H3-Max", "2K", 5)] {
            let transport = NewAPIVideoTransport(model: model)
            do {
                _ = try await unifiedVideoService(transport).generateVideo(.init(
                    modelConfigID: "h3", prompt: "dog", size: size, seconds: seconds
                )) { _ in }
                XCTFail("Invalid options must not be submitted")
            } catch {
                let requests = await transport.allRequests()
                XCTAssertEqual(requests.count, 1)
            }
        }
    }

    func testUnifiedVideoHTTPFailuresKeepStageAndStatusAndDoNotRetryCreation() async throws {
        for failAt in ["create", "poll", "content"] {
            for html in [false, true] {
                let transport = NewAPIVideoTransport(failAt: failAt, htmlError: html)
                do {
                    _ = try await unifiedVideoService(transport).generateVideo(.init(
                        modelConfigID: "h3", prompt: "dog", size: "768P", seconds: 4
                    )) { _ in }
                    XCTFail("HTTP failure must throw")
                } catch {
                    let message = error.localizedDescription
                    XCTAssertTrue(message.contains("HTTP 502"))
                    let stage = ["create": "创建视频任务", "poll": "查询视频任务", "content": "下载视频内容"][failAt]!
                    XCTAssertTrue(message.contains(stage))
                    if failAt == "content" {
                        XCTAssertTrue(message.contains("cdn.example/result.mp4"))
                    } else {
                        XCTAssertTrue(message.contains("relay.example/v1/videos"))
                    }
                    XCTAssertFalse(message.contains("未提供 MiniMax"))
                    XCTAssertFalse(message.contains("new-api-token"))
                    if !html { XCTAssertTrue(message.contains("响应正文为空")) }
                    let requests = await transport.allRequests()
                    XCTAssertEqual(requests.filter { $0.method == "POST" }.count, 1)
                    XCTAssertEqual(requests.contains { $0.url.host == "cdn.example" }, failAt == "content")
                }
            }
        }
    }
}
