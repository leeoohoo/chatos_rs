import ChatOSCore
import Foundation
import AppKit
import XCTest
@testable import ChatOSAPI

final class ChatOSMediaGenerationServiceTests: XCTestCase {
    func testProviderBase64ValidationDoesNotRequireDecodedData() {
        XCTAssertEqual(
            ChatOSBase64PayloadValidator.decodedByteCount("aW1hZ2U=", maximumBytes: 5),
            5
        )
        XCTAssertNil(ChatOSBase64PayloadValidator.decodedByteCount("", maximumBytes: 20))
        XCTAssertNil(ChatOSBase64PayloadValidator.decodedByteCount("aW1hZ2U", maximumBytes: 20))
        XCTAssertNil(ChatOSBase64PayloadValidator.decodedByteCount("aW1h=2U=", maximumBytes: 20))
        XCTAssertNil(ChatOSBase64PayloadValidator.decodedByteCount("aW1hZ2U*", maximumBytes: 20))
        XCTAssertNil(ChatOSBase64PayloadValidator.decodedByteCount("aW1hZ2U=", maximumBytes: 4))
    }

    func testGenerateImageRejectsMalformedProviderBase64AtAPIBoundary() async throws {
        let transport = InvalidImageBase64Transport()
        let client = ChatOSAPIClient(
            configuration: .init(baseURL: URL(string: "https://example.com")!),
            accessToken: "token",
            transport: transport
        )

        do {
            _ = try await ChatOSMediaGenerationService(
                client: client,
                providerTransport: transport
            ).generateImage(.init(
                modelConfigID: "image-model",
                prompt: "test",
                size: nil,
                count: 1
            ))
            XCTFail("Malformed provider Base64 must be rejected")
        } catch MediaGenerationClientError.invalidProviderResponse {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testResumeVideoOnlyQueriesExistingNewAPITask() async throws {
        let transport = NewAPIVideoTransport()
        let client = ChatOSAPIClient(configuration: .init(baseURL: URL(string: "https://example.com")!), accessToken: "token", transport: transport)
        let sessionID = try await client.currentAuthenticationSessionID().uuidString.lowercased()
        let unboundService = ChatOSMediaGenerationService(client: client, providerTransport: transport, videoPollIntervalNanoseconds: 0)
        let boundService = try await unboundService.boundToCurrentSession()
        let service = try XCTUnwrap(boundService as? ChatOSMediaGenerationService)
        let progress = VideoProgressRecorder()
        let result = try await service.resumeVideo(.init(modelConfigID: "h3", prompt: "original prompt", size: "768P", seconds: 15), jobID: "video-h3") {
            await progress.append($0)
        }
        let requests = await transport.allRequests()
        XCTAssertTrue(requests.allSatisfy { $0.method == "GET" })
        XCTAssertEqual(requests.map(\.url.path), ["/api/user/model-configs/h3", "/v1/videos/video-h3", "/result.mp4"])
        XCTAssertNil(requests[0].transferOwnerSessionID)
        XCTAssertTrue(requests.dropFirst().allSatisfy {
            $0.transferOwnerSessionID == sessionID
        })
        XCTAssertNil(requests[1].transferTaskID)
        XCTAssertEqual(requests[2].transferTaskID, "video:video-h3:content")
        XCTAssertEqual(result.id, "video-h3")
        let updates = await progress.values()
        XCTAssertEqual(updates.first?.jobID, "video-h3")
    }

    func testAllStoryReferencesAreAttachedToImageEdits() async throws {
        let transport = MediaGenerationTransport()
        let client = ChatOSAPIClient(configuration: .init(baseURL: URL(string: "https://example.com")!), accessToken: "token", transport: transport)
        let service = ChatOSMediaGenerationService(client: client, providerTransport: transport)
        _ = try await service.generateImage(.init(modelConfigID: "image-model", prompt: "Compose the scene", size: nil, count: 1,
            referenceImages: [.init(name: "character.png", mimeType: "image/png", base64Data: Data("character-bytes".utf8).base64EncodedString()),
                              .init(name: "scene.png", mimeType: "image/png", base64Data: Data("scene-bytes".utf8).base64EncodedString())]))
        let requests = await transport.allRequests()
        let request = try XCTUnwrap(requests.last)
        XCTAssertEqual(request.url.path, "/v1/images/edits")
        let body = String(decoding: try XCTUnwrap(request.body), as: UTF8.self)
        XCTAssertEqual(body.components(separatedBy: "name=\"image[]\"").count - 1, 2)
        XCTAssertTrue(body.contains("character-bytes")); XCTAssertTrue(body.contains("scene-bytes"))
    }

    func testLegacyImageRequestDecodesWithoutMultiReferenceField() throws {
        let data = Data(#"{"model_config_id":"image-model","prompt":"test","count":1}"#.utf8)
        let request = try JSONDecoder().decode(ImageGenerationRequest.self, from: data)
        XCTAssertTrue(request.referenceImages.isEmpty)
    }

    func testLoadsUsableModelsFromExistingCatalogWithoutRequiringTaskUsage() async throws {
        let transport = MediaGenerationTransport()
        let client = ChatOSAPIClient(
            configuration: .init(baseURL: URL(string: "https://example.com")!),
            accessToken: "token",
            transport: transport
        )

        let models = try await ChatOSMediaGenerationService(client: client).fetchModels()

        XCTAssertEqual(models.map(\.id), ["image-model", "task-model", "video-model"])
        XCTAssertEqual(models.first?.taskEnabled, false)
        XCTAssertEqual(models.filter(\.isLikelyVideoModel).map(\.id), ["video-model"])
        let request = await transport.firstRequest()
        XCTAssertEqual(request?.url.path, "/api/user/model-configs")
        XCTAssertNil(request?.url.query)
    }

    func testGenerateImageFetchesSecretThenCallsConfiguredProviderDirectly() async throws {
        let transport = MediaGenerationTransport()
        let client = ChatOSAPIClient(
            configuration: .init(baseURL: URL(string: "https://example.com")!),
            accessToken: "token",
            transport: transport
        )

        let result = try await ChatOSMediaGenerationService(
            client: client,
            providerTransport: transport
        ).generateImage(
            .init(modelConfigID: "image-model", prompt: "orange fox", size: "1024x1024", count: 1,
                  clientRequestID: "attempt-1", projectID: "project-1", resourceID: "character-1")
        )

        let generatedImage = try XCTUnwrap(result.images.first)
        XCTAssertNil(generatedImage.base64Data)
        let generatedFile = try XCTUnwrap(generatedImage.mediaFile)
        XCTAssertEqual(generatedImage.url, generatedFile.url)
        XCTAssertEqual(generatedFile.byteCount, 5)
        XCTAssertEqual(try Data(contentsOf: generatedFile.url), Data("image".utf8))
        XCTAssertTrue(
            generatedFile.url.deletingLastPathComponent().lastPathComponent
                .hasPrefix(".chatos-image-response-")
        )
        XCTAssertEqual(result.id, "provider-result-1")
        XCTAssertEqual(generatedImage.id, "provider-asset-1")
        XCTAssertEqual(result.modelName, "provider-image-model")
        XCTAssertEqual(result.clientRequestID, "attempt-1")
        XCTAssertEqual(result.projectID, "project-1")
        XCTAssertEqual(result.resourceID, "character-1")
        let requests = await transport.allRequests()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].url.path, "/api/user/model-configs/image-model")
        XCTAssertEqual(requests[0].url.query, "include_secret=true")

        let request = requests[1]
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url.host, "provider.example")
        XCTAssertEqual(request.url.path, "/v1/images/generations")
        XCTAssertEqual(request.headers["Authorization"], "Bearer secret")
        XCTAssertEqual(request.headers["Content-Type"], "application/json")
        XCTAssertEqual(request.timeoutInterval, 600)

        let body = try XCTUnwrap(request.body)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(payload["model"] as? String, "gpt-image-1")
        XCTAssertEqual(payload["prompt"] as? String, "orange fox")
        XCTAssertEqual(payload["size"] as? String, "1024x1024")
        XCTAssertEqual(payload["n"] as? Int, 1)
    }

    func testDecodedTemporaryImageIsDeletedWhenResultIsReleased() async throws {
        let transport = MediaGenerationTransport()
        let client = ChatOSAPIClient(
            configuration: .init(baseURL: URL(string: "https://example.com")!),
            accessToken: "token",
            transport: transport
        )
        var result: ImageGenerationResult? = try await ChatOSMediaGenerationService(
            client: client,
            providerTransport: transport
        ).generateImage(.init(
            modelConfigID: "image-model",
            prompt: "temporary image",
            size: nil,
            count: 1
        ))
        let fileURL = try XCTUnwrap(result?.images.first?.mediaFile?.url)
        let artifactURL = fileURL.deletingLastPathComponent()
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        result = nil

        XCTAssertFalse(FileManager.default.fileExists(atPath: artifactURL.path))
    }

    func testGenerateImageEncodesOptionalReferenceImage() async throws {
        let transport = MediaGenerationTransport()
        let client = ChatOSAPIClient(
            configuration: .init(baseURL: URL(string: "https://example.com")!),
            accessToken: "token",
            transport: transport
        )

        _ = try await ChatOSMediaGenerationService(
            client: client,
            providerTransport: transport
        ).generateImage(
            .init(
                modelConfigID: "image-model",
                prompt: "turn it into watercolor",
                size: nil,
                count: 1,
                inputImage: .init(
                    name: "reference.png",
                    mimeType: "image/png",
                    base64Data: "aW1hZ2U="
                )
            )
        )

        let requests = await transport.allRequests()
        XCTAssertEqual(requests.count, 2)
        let request = requests[1]
        XCTAssertEqual(request.url.host, "provider.example")
        XCTAssertEqual(request.url.path, "/v1/images/edits")
        XCTAssertEqual(request.headers["Authorization"], "Bearer secret")
        XCTAssertTrue(request.headers["Content-Type"]?.hasPrefix("multipart/form-data; boundary=") == true)
        XCTAssertEqual(request.timeoutInterval, 600)

        let body = try XCTUnwrap(request.body)
        XCTAssertNotNil(body.range(of: Data("name=\"model\"\r\n\r\ngpt-image-1".utf8)))
        XCTAssertNotNil(body.range(of: Data("name=\"prompt\"\r\n\r\nturn it into watercolor".utf8)))
        XCTAssertNotNil(body.range(of: Data("name=\"image\"; filename=\"reference.png\"".utf8)))
        XCTAssertNotNil(body.range(of: Data("Content-Type: image/png\r\n\r\nimage".utf8)))
    }

    func testGenerateImageStreamsMultipleFileReferencesAndDeletesTemporaryMultipart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "chatos-image-multipart-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let firstURL = root.appendingPathComponent("first.png")
        let secondURL = root.appendingPathComponent("second.webp")
        let firstBytes = Data("first-file-image".utf8)
        let secondBytes = Data("second-file-image".utf8)
        try firstBytes.write(to: firstURL)
        try secondBytes.write(to: secondURL)
        let transport = MediaGenerationTransport()
        let client = ChatOSAPIClient(
            configuration: .init(baseURL: URL(string: "https://example.com")!),
            accessToken: "token",
            transport: transport
        )

        _ = try await ChatOSMediaGenerationService(
            client: client,
            providerTransport: transport
        ).generateImage(.init(
            modelConfigID: "image-model",
            prompt: "combine them",
            size: "1024x1024",
            count: 1,
            referenceImages: [
                .init(name: "first.png", mimeType: "image/png", fileURL: firstURL),
                .init(name: "second.webp", mimeType: "image/webp", fileURL: secondURL),
            ]
        ))

        let bodyFiles = await transport.allFileBackedBodies()
        let bodyFile = try XCTUnwrap(bodyFiles.onlyMediaBody)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bodyFile.url.path))
        let requests = await transport.allRequests()
        let providerRequest = try XCTUnwrap(
            requests.first { $0.url.host == "provider.example" }
        )
        XCTAssertNil(providerRequest.bodyFile)
        let body = try XCTUnwrap(providerRequest.body)
        XCTAssertNotNil(body.range(of: firstBytes))
        XCTAssertNotNil(body.range(of: secondBytes))
        XCTAssertEqual(
            String(decoding: body, as: UTF8.self)
                .components(separatedBy: "name=\"image[]\"").count - 1,
            2
        )
    }

    func unifiedVideoService(_ transport: NewAPIVideoTransport) -> ChatOSMediaGenerationService {
        ChatOSMediaGenerationService(
            client: ChatOSAPIClient(configuration: .init(baseURL: URL(string: "https://example.com")!), transport: transport),
            providerTransport: transport, videoPollIntervalNanoseconds: 0
        )
    }

    func downloadedVideoData(_ result: VideoGenerationResult) throws -> Data {
        if !result.videoData.isEmpty { return result.videoData }
        let file = try XCTUnwrap(result.videoFile)
        let values = try file.url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        XCTAssertEqual(values.isRegularFile, true)
        XCTAssertEqual(values.fileSize, file.byteCount)
        return try Data(contentsOf: file.url)
    }
}

enum NewAPIVideoResult: Sendable {
    case metadataURL
    case missingURL
    case legacyContentURL
}

/// Independent fixture for the single NewAPI client-facing contract.
actor NewAPIVideoTransport: HTTPTransport {
    var requests: [HTTPRequest] = []
    private var fileBackedBodies: [HTTPRequestBodyFile] = []
    private var pollResponseIndex = 0
    let provider: String
    let base: String
    let model: String
    let failAt: String?
    let htmlError: Bool
    let result: NewAPIVideoResult
    let creationStatus: String
    let pollStatuses: [String]
    let jobError: String?

    init(
        provider: String = "gpt",
        base: String = "https://relay.example/v1",
        model: String = "MiniMax-H3",
        failAt: String? = nil,
        htmlError: Bool = false,
        result: NewAPIVideoResult = .metadataURL,
        creationStatus: String = "queued",
        pollStatuses: [String] = ["completed"],
        jobError: String? = nil
    ) {
        self.provider = provider
        self.base = base
        self.model = model
        self.failAt = failAt
        self.htmlError = htmlError
        self.result = result
        self.creationStatus = creationStatus
        self.pollStatuses = pollStatuses
        self.jobError = jobError
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        let root = base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/videos"
        let payload: [String: Any]
        if request.url.path == "/api/user/model-configs/h3" {
            var config: [String: Any] = ["model": model, "base_url": base, "api_key": "new-api-token", "enabled": true]
            if !provider.isEmpty { config["provider"] = provider }
            payload = config
        } else if request.url.absoluteString == root && request.method == "POST" {
            if failAt == "create" { return failure() }
            var created: [String: Any] = [
                "id": "video-h3", "task_id": "video-h3",
                "status": creationStatus, "model": model,
            ]
            if let jobError { created["error"] = ["message": jobError] }
            payload = created
        } else if request.url.absoluteString == root + "/video-h3" && request.method == "GET" {
            if failAt == "poll" { return failure() }
            let status = pollStatuses[min(pollResponseIndex, pollStatuses.count - 1)]
            pollResponseIndex += 1
            var completed: [String: Any] = [
                "id": "video-h3", "task_id": "video-h3",
                "status": status, "model": model,
            ]
            if status == "completed" {
                switch result {
                case .metadataURL:
                    completed["metadata"] = ["url": "https://cdn.example/result.mp4"]
                case .missingURL:
                    break
                case .legacyContentURL:
                    completed["content"] = ["url": "https://cdn.example/result.mp4"]
                }
            }
            payload = completed
        } else if request.url.absoluteString == root + "/video-h3/content"
                    && request.method == "GET" {
            if failAt == "content" { return failure() }
            return .init(
                statusCode: 200,
                headers: ["content-type": "video/mp4"],
                body: Data("mp4-data".utf8)
            )
        } else if request.url.absoluteString == "https://cdn.example/result.mp4" {
            if failAt == "content" { return failure() }
            return .init(statusCode: 200, headers: ["content-type": "video/mp4"], body: Data("mp4-data".utf8))
        } else {
            throw URLError(.badURL)
        }
        return .init(statusCode: 200, headers: ["content-type": "application/json"], body: try JSONSerialization.data(withJSONObject: payload))
    }

    func sendFileBacked(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let bodyFile = request.bodyFile, request.body == nil else {
            return try await send(request)
        }
        fileBackedBodies.append(bodyFile)
        var materialized = request
        materialized.body = try Data(contentsOf: bodyFile.url)
        materialized.bodyFile = nil
        return try await send(materialized)
    }

    func failure() -> HTTPResponse {
        .init(statusCode: 502, headers: htmlError ? ["content-type": "text/html"] : [:],
              body: htmlError ? Data("<html>Bad Gateway</html>".utf8) : Data())
    }

    func allRequests() -> [HTTPRequest] { requests }
    func allFileBackedBodies() -> [HTTPRequestBodyFile] { fileBackedBodies }
}

extension Collection {
    var onlyMediaBody: Element? { count == 1 ? first : nil }
}

actor MediaGenerationTransport: HTTPTransport {
    var requests: [HTTPRequest] = []
    private var fileBackedBodies: [HTTPRequestBodyFile] = []

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        let body: Data
        let headers: [String: String]
        if request.url.path.hasSuffix("/model-configs") {
            body = Data(#"[{"id":"task-model","name":"Chat","provider":"gpt","model":"gpt-5.6-sol","enabled":true,"task_enabled":true,"has_api_key":true},{"id":"image-model","name":"Image","provider":"gpt","model":"gpt-image-1","enabled":true,"task_enabled":false,"has_api_key":true},{"id":"video-model","name":"Sora Video","provider":"gpt","model":"sora-2","enabled":true,"task_enabled":false,"has_api_key":true},{"id":"disabled","name":"Disabled","provider":"gpt","model":"gpt-image-disabled","enabled":false,"task_enabled":false,"has_api_key":true},{"id":"no-key","name":"No Key","provider":"gpt","model":"gpt-image-no-key","enabled":true,"task_enabled":false,"has_api_key":false}]"#.utf8)
            headers = [:]
        } else if request.url.path.hasSuffix("/model-configs/image-model") {
            body = Data(#"{"id":"image-model","name":"Image","provider":"gpt","model":"gpt-image-1","api_key":"secret","base_url":"https://provider.example/v1","enabled":true}"#.utf8)
            headers = [:]
        } else if request.url.path.hasSuffix("/model-configs/video-model") {
            body = Data(#"{"id":"video-model","name":"MiniMax H3","provider":"gpt","model":"MiniMax-H3","api_key":"video-secret","base_url":"https://provider.example/v1","enabled":true}"#.utf8)
            headers = [:]
        } else if request.url.absoluteString == "https://cdn.example/video-1.mp4" {
            body = Data("mp4-data".utf8)
            headers = ["content-type": "video/mp4"]
        } else if request.url.path.hasSuffix("/videos/video-1") {
            body = Data(#"{"id":"video-1","status":"completed","progress":100,"model":"MiniMax-H3","metadata":{"url":"https://cdn.example/video-1.mp4"}}"#.utf8)
            headers = [:]
        } else if request.url.path.hasSuffix("/videos") {
            body = Data(#"{"id":"video-1","status":"queued","progress":0,"model":"MiniMax-H3"}"#.utf8)
            headers = [:]
        } else {
            body = Data(#"{"id":"provider-result-1","model":"provider-image-model","data":[{"id":"provider-asset-1","b64_json":"aW1hZ2U=","revised_prompt":"orange fox in warm light"}]}"#.utf8)
            headers = [:]
        }
        return HTTPResponse(statusCode: 200, headers: headers, body: body)
    }

    func firstRequest() -> HTTPRequest? { requests.first }
    func allRequests() -> [HTTPRequest] { requests }
    func allFileBackedBodies() -> [HTTPRequestBodyFile] { fileBackedBodies }

    func sendFileBacked(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let bodyFile = request.bodyFile, request.body == nil else {
            return try await send(request)
        }
        fileBackedBodies.append(bodyFile)
        var materialized = request
        materialized.body = try Data(contentsOf: bodyFile.url)
        materialized.bodyFile = nil
        return try await send(materialized)
    }
}

private actor InvalidImageBase64Transport: HTTPTransport {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        if request.url.path.hasSuffix("/model-configs/image-model") {
            return .init(
                statusCode: 200,
                headers: [:],
                body: Data(#"{"id":"image-model","name":"Image","provider":"gpt","model":"gpt-image-1","api_key":"secret","base_url":"https://provider.example/v1","enabled":true}"#.utf8)
            )
        }
        return .init(
            statusCode: 200,
            headers: [:],
            body: Data(#"{"id":"invalid-image","data":[{"b64_json":"aW1hZ2U*"}]}"#.utf8)
        )
    }
}

actor VideoProgressRecorder {
    private var recorded: [VideoGenerationProgress] = []

    func append(_ value: VideoGenerationProgress) {
        recorded.append(value)
    }

    func values() -> [VideoGenerationProgress] {
        recorded
    }
}
