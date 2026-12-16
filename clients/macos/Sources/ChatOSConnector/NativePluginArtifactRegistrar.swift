import ChatOSCodeReadWorkerProtocol
import Darwin
import Foundation

enum NativePluginArtifactRegistrar {
    private static let maximumArtifactsPerCall = 64
    private static let maximumArtifactBytes = 64 * 1_024 * 1_024
    private static let managedDirectory = ChatOSCodeReadWorkerProtocol.pluginDeliveryDirectory

    private struct Candidate {
        var producerArtifactID: String
        var displayName: String
        var mediaType: String
        var sizeBytes: Int
        var sha256: String
        var data: Data
    }

    static func register(
        result: NativeJSONValue,
        identity: NativePluginRuntimeStore.Identity,
        ownerUserID: String,
        deviceID: String,
        workspaceID: String?,
        workspaceRootURL: URL?,
        artifactRootURL: URL,
        permissionSnapshot: Set<String>,
        toolName: String
    ) throws -> NativeJSONValue {
        guard var resultObject = result.jsonObject,
              var metadata = resultObject["_meta"]?.jsonObject,
              let rawCandidates = metadata["chatos/artifacts"]?.jsonArray else {
            return result
        }
        guard permissionSnapshot.contains("artifact.create") else {
            throw NativePluginRuntimeError.permissionDenied(
                "Plugin 未获准注册本地产物：缺少 artifact.create 权限。请更新或重新安装声明该权限的 Plugin。"
            )
        }
        guard let workspaceID, let workspaceRootURL else {
            throw NativePluginRuntimeError.permissionDenied("Plugin 注册项目产物需要项目工作区")
        }
        guard rawCandidates.count <= maximumArtifactsPerCall else {
            throw NativePluginRuntimeError.invalidMCPResponse("Plugin MCP 返回的产物数量超过限制")
        }

        let artifactRoot = try canonicalDirectory(artifactRootURL, label: "Plugin Artifact")
        let workspaceRoot = try canonicalDirectory(workspaceRootURL, label: "项目工作区")
        let candidates = try rawCandidates.map {
            try parseCandidate($0, artifactRoot: artifactRoot)
        }
        guard !candidates.isEmpty else { return result }
        let managedRoot = try createManagedDirectory(root: workspaceRoot, components: [managedDirectory])
        // Keep generated files out of Git without changing the project's own ignore rules.
        try? Data("*\n".utf8).write(
            to: managedRoot.appendingPathComponent(".gitignore"), options: .withoutOverwriting
        )
        let staging = try createManagedDirectory(
            root: managedRoot,
            components: [ChatOSCodeReadWorkerProtocol.pluginDeliveryStagingDirectory]
        )
        var authoritative: [NativeJSONValue] = []
        var deliveryLinks: [String] = []
        var deliveryDescriptors: [NativeJSONValue] = []
        var createdDirectories: [URL] = []
        do {
            for candidate in candidates {
                let artifactID = "pa_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                let sessionDirectory = safePathComponent(identity.adapterSessionID)
                guard !sessionDirectory.isEmpty else {
                    throw NativePluginRuntimeError.invalidRequest("Plugin Artifact 会话标识无效")
                }
                let parent = try createManagedDirectory(
                    root: managedRoot,
                    components: [sessionDirectory, artifactID]
                )
                createdDirectories.append(parent)
                let destination = parent.appendingPathComponent(candidate.displayName, isDirectory: false)
                try publish(candidate, staging: staging, destination: destination)
                let relativePath = [managedDirectory, sessionDirectory, artifactID, candidate.displayName]
                    .joined(separator: "/")
                let deliveryMarkdown = "[\(markdownLabel(candidate.displayName))](\(markdownTarget(relativePath)))"
                deliveryLinks.append("- \(deliveryMarkdown)")
                deliveryDescriptors.append(.object([
                    "display_name": .string(candidate.displayName),
                    "workspace_relative_path": .string(relativePath),
                    "markdown": .string(deliveryMarkdown),
                ]))
                let descriptor: NativeJSONValue = .object([
                    "artifact_id": .string(artifactID),
                    "owner": .object([
                        "owner_user_id": .string(ownerUserID),
                        "run_id": .string(identity.runID),
                        "device_id": .string(deviceID),
                        "workspace_id": .string(workspaceID),
                        "plugin_id": .string(identity.pluginID),
                        "release_id": .string(identity.releaseID),
                        "artifact_sha256": .string(identity.artifactSHA256),
                        "component_key": .string(identity.componentKey),
                        "adapter_session_id": .string(identity.adapterSessionID),
                    ]),
                    "workspace_relative_path": .string(relativePath),
                    "display_name": .string(candidate.displayName),
                    "media_type": .string(candidate.mediaType),
                    "size_bytes": .number(Double(candidate.sizeBytes)),
                    "sha256": .string(candidate.sha256),
                    "created_at": .string(ISO8601DateFormatter().string(from: Date())),
                    "producer_tool_name": .string(toolName),
                    "downloadable": .bool(true),
                    "mutable": .bool(false),
                ])
                authoritative.append(.object([
                    "producer_artifact_id": .string(candidate.producerArtifactID),
                    "artifact": descriptor,
                ]))
            }
        } catch {
            for directory in createdDirectories.reversed() {
                try? FileManager.default.removeItem(at: directory)
            }
            throw error
        }
        metadata["chatos/artifacts"] = .array(authoritative)
        resultObject["_meta"] = .object(metadata)
        if !deliveryLinks.isEmpty {
            var content = resultObject["content"]?.jsonArray ?? []
            let deliveryText = "ChatOS managed delivery links follow. In the final response, use the exact "
                + "Markdown target below; do not replace it with the producer relativePath, "
                + "a basename, an absolute path, or a file:// URL.\n"
                + deliveryLinks.joined(separator: "\n")
            // Put delivery evidence first. Tool results can be truncated for model context, and
            // artifact-producing tools often return a large structured payload before the Host
            // augments it. Appending the only authoritative link made a successful registration
            // look absent to the executor even though it was present in the persisted result.
            content.insert(.object([
                "type": .string("text"),
                "text": .string(deliveryText),
            ]), at: 0)
            resultObject["content"] = .array(content)
            if var structured = resultObject["structuredContent"]?.jsonObject {
                structured["chatos_managed_delivery"] = .object([
                    "instruction": .string(
                        "Use one of these exact Markdown values in the final response. "
                            + "These are Host-registered downloadable project artifacts."
                    ),
                    "links": .array(deliveryDescriptors),
                ])
                resultObject["structuredContent"] = .object(structured)
            }
        }
        return .object(resultObject)
    }

    private static func publish(_ candidate: Candidate, staging: URL, destination: URL) throws {
        let temporary = staging.appendingPathComponent(".chatos-artifact-copy-\(UUID().uuidString.lowercased()).tmp")
        let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        var published = false
        defer {
            if !published { _ = Darwin.unlink(temporary.path) }
            _ = Darwin.close(descriptor)
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        try handle.write(contentsOf: candidate.data)
        try handle.synchronize()
        let copied = try NativeBoundedFileReader.read(temporary, maximumBytes: max(candidate.sizeBytes, 1))
        guard copied.count == candidate.sizeBytes, NativePluginHash.sha256(copied) == candidate.sha256 else {
            throw NativePluginRuntimeError.invalidMCPResponse("Plugin Artifact 持久化校验失败")
        }
        guard Darwin.renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        published = true
    }

    private static func markdownLabel(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
    }

    private static func markdownTarget(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~/")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func parseCandidate(
        _ value: NativeJSONValue,
        artifactRoot: URL
    ) throws -> Candidate {
        guard let object = value.jsonObject else {
            throw NativePluginRuntimeError.invalidMCPResponse("Plugin MCP Artifact 描述无效")
        }
        let baseKeys: Set<String> = [
            "producer_artifact_id", "relative_path", "display_name", "media_type",
        ]
        let legacyBaseKeys: Set<String> = [
            "producer_artifact_id", "relative_path", "display_name", "mime_type",
        ]
        let integrityKeys: Set<String> = ["size_bytes", "sha256"]
        let keys = Set(object.keys)
        guard keys == baseKeys
                || keys == baseKeys.union(integrityKeys)
                || keys == legacyBaseKeys
                || keys == legacyBaseKeys.union(integrityKeys),
              let producerArtifactID = object["producer_artifact_id"]?.jsonString,
              let relativePath = object["relative_path"]?.jsonString,
              let displayName = object["display_name"]?.jsonString,
              let mediaType = object["media_type"]?.jsonString
                ?? object["mime_type"]?.jsonString else {
            throw NativePluginRuntimeError.invalidMCPResponse("Plugin MCP Artifact 描述无效")
        }
        guard producerArtifactID == producerArtifactID.trimmingCharacters(in: .whitespacesAndNewlines),
              !producerArtifactID.isEmpty,
              producerArtifactID.utf8.count <= 256,
              !producerArtifactID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw NativePluginRuntimeError.invalidMCPResponse("Plugin MCP Artifact 标识或大小无效")
        }
        let declaredIntegrity: (sizeBytes: Int, sha256: String)?
        if keys.contains("size_bytes") {
            guard let sizeNumber = object["size_bytes"]?.jsonNumber,
                  let sha256 = object["sha256"]?.jsonString,
                  sizeNumber.isFinite,
                  sizeNumber.rounded() == sizeNumber,
                  sizeNumber >= 0,
                  sizeNumber <= Double(maximumArtifactBytes),
                  sha256.count == 64,
                  sha256.allSatisfy({ $0.isNumber || ("a"..."f").contains(String($0)) }) else {
                throw NativePluginRuntimeError.invalidMCPResponse(
                    "Plugin MCP Artifact 标识或大小无效"
                )
            }
            declaredIntegrity = (Int(sizeNumber), sha256)
        } else {
            declaredIntegrity = nil
        }
        let components = try safeRelativeComponents(relativePath)
        guard displayName == displayName.trimmingCharacters(in: .whitespacesAndNewlines),
              !displayName.isEmpty,
              displayName.utf8.count <= 512,
              !displayName.contains("/"),
              !displayName.contains("\\"),
              !displayName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              mediaType == mediaType.trimmingCharacters(in: .whitespacesAndNewlines),
              !mediaType.isEmpty,
              mediaType.utf8.count <= 256,
              mediaTypesForPath(displayName).contains(mediaType) else {
            throw NativePluginRuntimeError.invalidMCPResponse("Plugin MCP Artifact 文件名或 MIME 类型无效")
        }
        var source = artifactRoot
        for component in components {
            source.appendPathComponent(component, isDirectory: false)
            let values = try source.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard values.isSymbolicLink != true else {
                throw NativePluginRuntimeError.invalidMCPResponse("Plugin MCP Artifact 路径包含符号链接")
            }
        }
        let canonicalSource = source.standardizedFileURL.resolvingSymlinksInPath()
        guard isWithin(root: artifactRoot, target: canonicalSource) else {
            throw NativePluginRuntimeError.invalidMCPResponse("Plugin MCP Artifact 路径越界")
        }
        let values = try canonicalSource.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true,
              let sizeBytes = values.fileSize,
              sizeBytes >= 0,
              sizeBytes <= maximumArtifactBytes else {
            throw NativePluginRuntimeError.invalidMCPResponse("Plugin MCP Artifact 不是有效文件或大小不匹配")
        }
        let data = try NativeBoundedFileReader.read(
            canonicalSource,
            maximumBytes: max(sizeBytes, 1)
        )
        let sha256 = NativePluginHash.sha256(data)
        guard data.count == sizeBytes,
              declaredIntegrity?.sizeBytes == nil || declaredIntegrity?.sizeBytes == sizeBytes,
              declaredIntegrity?.sha256 == nil || declaredIntegrity?.sha256 == sha256 else {
            throw NativePluginRuntimeError.invalidMCPResponse("Plugin MCP Artifact SHA-256 不匹配")
        }
        return Candidate(
            producerArtifactID: producerArtifactID,
            displayName: displayName,
            mediaType: mediaType,
            sizeBytes: sizeBytes,
            sha256: sha256,
            data: data
        )
    }

    private static func canonicalDirectory(_ url: URL, label: String) throws -> URL {
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        let values = try canonical.resourceValues(forKeys: [.isDirectoryKey])
        guard values.isDirectory == true else {
            throw NativePluginRuntimeError.invalidRequest("\(label)目录不可用")
        }
        return canonical
    }

    private static func safeRelativeComponents(_ path: String) throws -> [String] {
        guard !path.isEmpty,
              path.utf8.count <= 4_096,
              !path.hasPrefix("/"),
              !path.contains("\\"),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw NativePluginRuntimeError.invalidMCPResponse("Plugin MCP Artifact 路径无效")
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw NativePluginRuntimeError.invalidMCPResponse("Plugin MCP Artifact 路径无效")
        }
        return components
    }

    private static func safePathComponent(_ value: String) -> String {
        value.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    private static func createManagedDirectory(root: URL, components: [String]) throws -> URL {
        var cursor = root
        for component in components {
            cursor.appendPathComponent(component, isDirectory: true)
            if FileManager.default.fileExists(atPath: cursor.path) {
                let values = try cursor.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else {
                    throw NativePluginRuntimeError.invalidRequest("Plugin Artifact 项目目录不安全")
                }
            } else {
                try FileManager.default.createDirectory(at: cursor, withIntermediateDirectories: false)
            }
        }
        return cursor
    }

    private static func isWithin(root: URL, target: URL) -> Bool {
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return target.path == root.path || target.path.hasPrefix(rootPath)
    }

    private static func mediaTypesForPath(_ path: String) -> Set<String> {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "png": ["image/png"]
        case "jpg", "jpeg": ["image/jpeg"]
        case "pdf": ["application/pdf"]
        case "json": [
            "application/json",
            "application/vnd.chatos.diagram+json",
            "application/vnd.chatos.solution-workspace+json",
        ]
        case "har": ["application/json"]
        case "svg": ["image/svg+xml"]
        case "puml": ["text/vnd.plantuml"]
        case "md": ["text/markdown"]
        case "txt": ["text/plain"]
        case "csv": ["text/csv"]
        case "zip": ["application/zip"]
        case "docx": ["application/vnd.openxmlformats-officedocument.wordprocessingml.document"]
        case "xlsx": ["application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"]
        case "pptx": ["application/vnd.openxmlformats-officedocument.presentationml.presentation"]
        default: []
        }
    }
}
