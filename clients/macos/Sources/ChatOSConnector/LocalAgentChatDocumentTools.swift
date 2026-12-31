import ChatOSAgentRuntime
import ChatOSCore
import CryptoKit
import Foundation

extension LocalAgentChatToolProvider {
    /// Bind only the read provider issued for this delivery. Markdown file references remain private.
    func bindingProjectDocuments(in providers: inout [any AgentToolProvider]) -> Self {
        guard progressiveCommunication, context.lane == .manager, context.selectedProjects != nil else { return self }
        for index in providers.indices {
            guard var files = providers[index] as? LocalAgentDirectProjectTools,
                  files.context == context else { continue }
            if context.messageTools.contains(.personalTools), context.messageTools.contains(.projectRead) {
                files.documentReferences = references
            }
            providers[index] = files
            var chat = self
            chat.projectFiles = files
            return chat
        }
        return self
    }

    func projectDocumentDefinition(_ original: AgentToolDefinition) throws -> AgentToolDefinition {
        var tool = original
        guard var schema = try JSONSerialization.jsonObject(with: tool.schema) as? [String: Any],
              var fields = schema["properties"] as? [String: Any] else {
            throw AgentGroupChatError.invalidField("document_schema")
        }
        fields["project_file_ref"] = ["type": "string", "minLength": 1, "maxLength": 8192,
            "description": prompt(.projectFileRef)]
        schema["properties"] = fields
        schema["required"] = ["name", "title"]
        tool.schema = try JSONSerialization.data(withJSONObject: schema, options: .sortedKeys)
        tool.description = prompt(.projectDocument)
        return tool
    }

    private func projectMarkdown(_ reference: String) async throws -> String? {
        guard let projectFiles, let store = store as? PostgresAgentGroupChatStore,
              let file = await references.projectFileAuthority(reference: reference),
              let project = context.selectedProjects?.first(where: { $0.id == file.projectID }),
              try await store.directMessageGrants(context) != nil else { return nil }
        // A range read identifies the whole file version. Read raw bytes through
        // the same project worker so line numbering and newline conversion never enter the attachment.
        let output = try await projectFiles.readProject(project, operation: "read_file_raw", arguments: [
            "path": .string(file.path), "with_line_numbers": .bool(false)
        ])
        guard case let .object(fields) = output, fields["sha256"] == .string(file.sha256),
              case let .string(content)? = fields["content"],
              NativePluginManifestLoader.sha256(content) == file.sha256 else { return nil }
        return content
    }

    func createDocument(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let arguments = try Self.arguments(call)
        let rawName = try Self.requiredString(arguments, key: "name")
        let title = try Self.requiredString(arguments, key: "title")
        let fileReference = try Self.optionalString(arguments, key: "project_file_ref")
        let markdown: String
        if let fileReference {
            guard arguments["markdown"] == nil, projectFiles != nil else {
                return .failure(prompt(.feedbackDocumentSource))
            }
            do {
                guard let original = try await projectMarkdown(fileReference) else {
                    return .failure(prompt(.feedbackDocumentVersion))
                }
                markdown = original
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return .failure(prompt(.feedbackDocumentRead))
            }
        } else {
            markdown = try Self.requiredString(arguments, key: "markdown")
        }
        guard let name = Self.sanitizedMarkdownDocumentName(rawName) else {
            await recordDocumentCreation(.invalidName)
            return Self.structuredFailure(
                code: "invalid_document_name",
                field: "name",
                message: prompt(.feedbackDocumentName),
                retryable: true,
                nextTool: Self.createDocumentToolName
            )
        }
        guard !title.isEmpty,
              title == title.trimmingCharacters(in: .whitespacesAndNewlines),
              title.count <= 512,
              title.rangeOfCharacter(from: .controlCharacters) == nil else {
            await recordDocumentCreation(.invalidTitle)
            return Self.structuredFailure(
                code: "invalid_document_title",
                field: "title",
                message: prompt(.feedbackDocumentTitle),
                retryable: true,
                nextTool: Self.createDocumentToolName
            )
        }
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            await recordDocumentCreation(.empty)
            return Self.structuredFailure(
                code: "empty_document",
                field: "markdown",
                message: prompt(.feedbackDocumentEmpty),
                retryable: true,
                nextTool: Self.createDocumentToolName
            )
        }
        let data = Data(markdown.utf8)
        do {
            let created = try await references.createDocument(
                name: name,
                title: title,
                data: data,
                sourceRoomID: fileReference == nil ? nil : context.roomID
            )
            await recordDocumentCreation(.succeeded, bytes: created.size)
            return try Self.outcome(DocumentCreateResponse(
                documentReference: created.reference,
                name: name,
                title: title,
                size: created.size,
                mimeType: "text/markdown",
                sha256: created.sha256,
                instruction: prompt(.feedbackDocumentAttach)
            ))
        } catch let failure as LocalAgentRunReferenceVault.DocumentCreateFailure {
            switch failure {
            case .empty:
                await recordDocumentCreation(.empty)
                return Self.structuredFailure(
                    code: "empty_document",
                    field: "markdown",
                    message: prompt(.feedbackDocumentEmpty),
                    retryable: true,
                    nextTool: Self.createDocumentToolName
                )
            case .tooLarge:
                await recordDocumentCreation(.tooLarge, bytes: data.count)
                return Self.structuredFailure(
                    code: "document_too_large",
                    field: "markdown",
                    message: prompt(.feedbackDocumentSize, values: ["limit": String(AgentCommunicationPolicy.standard.maximumDocumentBytes)]),
                    retryable: true,
                    nextTool: Self.createDocumentToolName
                )
            case .tooMany:
                await recordDocumentCreation(.tooMany, bytes: data.count)
                return Self.structuredFailure(
                    code: "too_many_documents",
                    field: nil,
                    message: prompt(.feedbackDocumentCount, values: ["limit": String(AgentCommunicationPolicy.standard.maximumDocumentsPerRun)]),
                    retryable: false
                )
            case .runTooLarge:
                await recordDocumentCreation(.runLimitExceeded, bytes: data.count)
                return Self.structuredFailure(
                    code: "document_run_limit_exceeded",
                    field: "markdown",
                    message: prompt(.feedbackDocumentTotal, values: ["limit": String(AgentCommunicationPolicy.standard.maximumDocumentBytesPerRun)]),
                    retryable: false
                )
            case .storage:
                await recordDocumentCreation(.storageFailed, bytes: data.count)
                return Self.structuredFailure(
                    code: "document_storage_failed",
                    field: nil,
                    message: prompt(.feedbackDocumentDraft),
                    retryable: true,
                    nextTool: Self.createDocumentToolName
                )
            }
        }
    }

    func markRead(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let arguments = try Self.arguments(call)
        let throughReference = try Self.requiredString(arguments, key: "through_message_ref")
        guard let authority = await references.messageAuthority(reference: throughReference),
              authority.roomID == context.roomID else {
            return Self.structuredFailure(
                code: "invalid_message_ref",
                field: "through_message_ref",
                message: prompt(.feedbackReadRef),
                retryable: true,
                nextTool: Self.readUnreadToolName
            )
        }
        let cursor = try await store.markMessagesRead(
            ownerUserID: context.ownerUserID,
            roomID: context.roomID,
            agentID: context.agentID,
            throughMessageID: authority.messageID,
            nowUnixMs: now()
        )
        let remaining = try await store.listUnreadMessages(
            ownerUserID: context.ownerUserID,
            roomID: context.roomID,
            agentID: context.agentID,
            limit: 1
        )
        let nextUnreadMessageReference: String?
        if let messageID = remaining.messages.first?.id {
            nextUnreadMessageReference = await references.messageReference(
                roomID: context.roomID,
                messageID: messageID
            )
        } else { nextUnreadMessageReference = nil }
        return try Self.outcome(MarkReadResponse(
            throughMessageReference: await references.messageReference(
                roomID: context.roomID,
                messageID: cursor.messageID
            ),
            hasUnread: !remaining.messages.isEmpty,
            nextUnreadMessageReference: nextUnreadMessageReference
        ))
    }

}
