import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension LocalAgentChatToolProvider {
    func mediaDefinition(canReadFiles: Bool) throws -> AgentToolDefinition {
        var properties: [String: Any] = [
            "name": ["type": "string", "minLength": 1, "maxLength": 240],
            "format": ["type": "string", "enum": canReadFiles ? ["html", "svg", "mermaid", "image", "video"]
                                                        : ["html", "svg", "mermaid", "image"]],
            "source": ["type": "string", "minLength": 1, "maxLength": AgentCommunicationPolicy.standard.maximumDocumentBytes,
                       "description": prompt(.mediaSource)],
            "image_ref": ["type": "string", "description": prompt(.mediaImageRef)]
        ]
        if canReadFiles {
            properties["path"] = ["type": "string", "minLength": 1, "maxLength": 4096,
                "description": prompt(.mediaPath)]
            if let selection = context.selectedProjects, !selection.isEmpty {
                properties["project_slot"] = ["type": "integer", "minimum": 1, "maximum": selection.count,
                    "description": prompt(.mediaSlot)]
            }
        }
        let inputs = canReadFiles ? "source, path, image_ref" : "source, image_ref"
        return .init(
            name: Self.createMediaToolName,
            description: prompt(.mediaCreate, values: [
                "inputs": inputs, "limit": String(AgentChatMediaFormat.maximumMessageMiB),
            ]),
            schema: try JSONSerialization.data(withJSONObject: [
                "type": "object", "properties": properties, "required": ["format"], "additionalProperties": false
            ], options: .sortedKeys),
            effect: .write
        )
    }

    func createMedia(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let args = try Self.arguments(call)
        let requested = try Self.requiredString(args, key: "format")
        let source = try Self.optionalString(args, key: "source")
        let path = try Self.optionalString(args, key: "path")
        let slot = try Self.optionalInteger(args, key: "project_slot")
        let imageRef = try Self.optionalString(args, key: "image_ref")
        let name = try Self.optionalString(args, key: "name")
        guard context.lane == .manager, [source, path, imageRef].compactMap({ $0 }).count == 1,
              path != nil || slot == nil else {
            return .failure(prompt(.mediaSingleInput))
        }
        let data: Data
        if let source {
            guard ["svg", "html", "mermaid"].contains(requested) else {
                return .failure(prompt(.mediaImageFile))
            }
            data = Data(source.utf8)
        } else if let path {
            do {
                data = try await mediaFile(path: path, slot: slot)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return .failure(prompt(.mediaFileError, values: ["limit": String(AgentChatMediaFormat.maximumMessageMiB)]))
            }
        } else if let imageRef, requested == "image", let image = await references.pluginImage(imageRef) {
            data = image
        } else {
            return .failure(prompt(.mediaImageExpired))
        }
        guard let format = AgentChatMediaFormat.detect(requested, data: data),
              path.map({ format.accepts(path: $0) }) ?? true else {
            return .failure(prompt(.mediaInvalidFormat))
        }
        guard data.count <= format.maximumBytes else {
            return .failure(prompt(.mediaTooLarge, values: ["limit": String(format.maximumBytes)]))
        }
        let base = name ?? path.map { ($0 as NSString).lastPathComponent } ?? requested
        guard let filename = Self.sanitizedAttachmentName(base, fileExtension: format.fileExtension) else {
            return .failure(prompt(.mediaFilename))
        }
        do {
            let created = try await references.createDocument(
                name: filename, title: filename, data: data, sourceRoomID: context.roomID, mediaFormat: format
            )
            return try Self.outcome(DocumentCreateResponse(
                documentReference: created.reference, name: filename, title: filename, size: created.size,
                mimeType: format.rawValue, sha256: created.sha256,
                instruction: prompt(.mediaAttach)
            ))
        } catch LocalAgentRunReferenceVault.DocumentCreateFailure.tooMany {
            return .failure(prompt(.mediaCountLimit))
        } catch LocalAgentRunReferenceVault.DocumentCreateFailure.runTooLarge {
            return .failure(prompt(.mediaRunLimit))
        } catch {
            return .failure(prompt(.mediaDraftError))
        }
    }

    private func mediaFile(path: String, slot: Int64?) async throws -> Data {
        guard let files = projectFiles, let selection = context.selectedProjects else {
            throw AgentGroupChatError.permissionDenied
        }
        if !context.messageTools.contains(.personalTools) {
            try await files.requireProjectReadAccess()
        } else {
            guard let store = store as? PostgresAgentGroupChatStore, try await store.directMessageGrants(context) != nil
            else { throw AgentGroupChatError.permissionDenied }
        }
        let root: URL
        if selection.isEmpty {
            guard slot == nil else { throw AgentGroupChatError.permissionDenied }
            // Private tasks use the Host conversation ID, distinct from the Relay room ID.
            let bound = try await files.workspaceID?()
            root = try await files.connector.conversationFileRoot(
                ownerUserID: context.ownerUserID, conversationID: bound ?? context.roomID, projectRootPath: nil
            )
        } else {
            guard let index = slot ?? (selection.count == 1 ? 1 : nil), index > 0, index <= selection.count else {
                throw AgentGroupChatError.permissionDenied
            }
            root = try await files.projectRoot(selection[Int(index) - 1])
        }
        return try NativeBoundedFileReader.read(
            relativePath: path, under: root, maximumBytes: AgentChatMediaFormat.maximumMessageBytes
        )
    }
}

extension AgentChatMediaFormat {
    func accepts(path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ext == fileExtension || (self == .jpeg && ext == "jpeg")
            || (self == .html && ext == "htm") || (self == .mermaid && ext == "mermaid")
    }

    // Identify the container without invoking image or video decoders in the connector.
    static func detect(_ requested: String, data: Data) -> Self? {
        guard !data.isEmpty, data.count <= maximumMessageBytes else { return nil }
        switch requested {
        case "image":
            if data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]), data.count >= 33,
               data.dropFirst(12).starts(with: "IHDR".utf8) { return .png }
            if data.starts(with: [255, 216, 255]), data.suffix(2).elementsEqual([255, 217]) { return .jpeg }
            if data.starts(with: "RIFF".utf8), data.dropFirst(8).starts(with: "WEBP".utf8) { return .webp }
            if data.starts(with: "GIF87a".utf8) || data.starts(with: "GIF89a".utf8) { return .gif }
            return nil
        case "video":
            guard data.count >= 24, data.dropFirst(4).starts(with: "ftyp".utf8) else { return nil }
            switch String(decoding: data[8..<12], as: UTF8.self) {
            case "qt  ": return .mov
            case "isom", "iso2", "iso4", "iso5", "iso6", "mp41", "mp42", "avc1", "M4V ", "dash": return .mp4
            default: return nil
            }
        case "svg", "html", "mermaid":
            guard let text = String(data: data, encoding: .utf8), !text.utf8.contains(0) else { return nil }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "\u{FEFF}")))
            guard !value.isEmpty, !value.hasPrefix("```") else { return nil }
            if requested == "mermaid" { return value.contains("```") ? nil : .mermaid }
            if requested == "svg" {
                return value.range(of: #"^(?:<\?xml[^>]*>\s*)?<svg(?:\s|>)"#, options: .regularExpression) != nil ? .svg : nil
            }
            return value.hasPrefix("<") && value.contains(">") ? .html : nil
        default: return nil
        }
    }
}

/// One broker invocation, never part of the serialized outcome or model context.
/// Parallel calls must not share screenshots, even within the same run.
actor PluginChatImageCapture {
    @TaskLocal static var current: PluginChatImageCapture?
    private(set) var images: [Data]?

    func collect(original: [NativeJSONValue], normalized: [NativeJSONValue]) {
        // Normalization preserves block positions. Failed/over-limit images are
        // replaced by text and must not acquire a reference. Do this before
        // canonicalization removes redundant text and shifts block indices.
        images = Self.extract(zip(original, normalized).compactMap { source, preview in
            preview.jsonObject?["type"]?.jsonString == "image" ? source : nil
        })
    }

    static func extract(_ blocks: [NativeJSONValue]) -> [Data] {
        var remaining = AgentChatMediaFormat.maximumMessageBytes
        var images: [Data] = []
        for block in blocks where images.count < NativePluginModelImageNormalizer.maximumImageBlocks {
            guard let item = block.jsonObject, item["type"]?.jsonString == "image",
                  let encoded = item["data"]?.jsonString, encoded.utf8.count <= ((remaining + 2) / 3) * 4,
                  let data = Data(base64Encoded: encoded), data.count <= remaining,
                  AgentChatMediaFormat.detect("image", data: data) != nil else { continue }
            images.append(data)
            remaining -= data.count
        }
        return images
    }
}

extension LocalAgentChatToolProvider {
    func withPluginImageReferences(
        _ outcome: AgentToolOutcome, originals: [Data]? = nil
    ) async -> AgentToolOutcome {
        guard !outcome.isError, outcome.content.contains("\"image\""),
              case var .object(body) = try? JSONDecoder().decode(NativeJSONValue.self, from: Data(outcome.content.utf8)),
              case let .array(blocks)? = body["content"] else { return outcome }
        let images = originals ?? PluginChatImageCapture.extract(blocks)
        guard !images.isEmpty else { return outcome }
        let refs = await references.cachePluginImages(images)
        body["chat_image_refs"] = .array(refs.map(NativeJSONValue.string))
        var result = outcome
        result.content = NativeJSONValue.object(body).canonicalJSONString
        return result
    }
}
