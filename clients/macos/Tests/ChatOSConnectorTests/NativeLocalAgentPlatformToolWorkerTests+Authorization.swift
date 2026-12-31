@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension NativeLocalAgentPlatformToolWorkerTests {
    func testCapabilityCatalogPartitionsRustAndNativeTools() {
        let names = NativeLocalAgentPlatformToolCatalog.capabilityTools.compactMap { value in
            guard case let .object(tool) = value,
                  case let .string(name)? = tool["name"] else { return nil as String? }
            return name
        }
        XCTAssertEqual(
            names,
            NativeLocalAgentPlatformToolCatalog.mainChatTaskToolNames + NativeLocalAgentPlatformToolCatalog.mainChatCompanionTools.compactMap { value in
                guard case let .object(tool) = value, case let .string(name)? = tool["name"] else { return nil }
                return name
            }
        )
        XCTAssertTrue(names.contains("local_attachment_read"))
        XCTAssertTrue(names.filter {
            !["local_attachment_read", "requirement_survey_create", "requirement_plan_save"]
                .contains($0)
        }.allSatisfy {
            !NativeLocalAgentPlatformToolCatalog.taskExecutionToolNames.contains($0)
        })
        XCTAssertEqual(
            NativeLocalAgentPlatformToolCatalog.readOnlyToolNames,
            [
                "local_attachment_read", "todo_get_context", "team_asset_list", "team_asset_get",
                "read_file_raw", "read_file_range", "list_dir",
                "search_text", "read_file", "search_files", "project_git_snapshot", "project_git_diff",
                "process_poll", "process_log",
                "process_wait", "process_list", "get_recent_logs", "remote_connection_controller_download_file",
                "remote_connection_controller_job_status",
                "remote_connection_controller_list_directory",
                "remote_connection_controller_read_file",
                "remote_connection_controller_read_file_range",
                "remote_connection_controller_stat_file",
                "remote_connection_controller_test_connection",
                "agent_skill_activate", "agent_skill_read_resource",
                "capability_describe", "capability_search",
                "plugin_installer_search_npm", "plugin_installer_resolve_npm",
                "plugin_installer_inspect_npm", "plugin_installer_inspect_source",
                "plugin_installer_list_installed", "plugin_installer_search_marketplace",
                "plugin_installer_discover_repository", "plugin_installer_resolve_release",
            ]
        )
        XCTAssertEqual(
            NativeLocalAgentPlatformToolCatalog.taskExecutionToolNames,
            Set([
                "read_file_raw", "read_file_range", "list_dir", "search_text", "read_file",
                "search_files", "project_git_snapshot", "project_git_diff",
                "open_edit_session", "stage_edit_batch",
                "commit_edit_session", "abort_edit_session",
                "execute_command", "process_poll", "process_log", "process_wait",
                "process_write", "process_kill", "process_list", "get_recent_logs",
                "remote_connection_controller_test_connection",
                "remote_connection_controller_run_command",
                "remote_connection_controller_list_directory",
                "remote_connection_controller_read_file",
                "remote_connection_controller_download_file",
                "remote_connection_controller_upload_file",
                "remote_connection_controller_upload_project_file",
                "remote_connection_controller_stat_file",
                "remote_connection_controller_read_file_range",
                "remote_connection_controller_download_to_staging",
                "remote_connection_controller_export_to_staging",
                "remote_connection_controller_import_staged_file",
                "remote_connection_controller_start_command",
                "remote_connection_controller_job_status",
                "remote_connection_controller_cancel_job",
                "local_attachment_read",
                "capability_search", "capability_describe", "agent_skill_activate",
                "agent_skill_read_resource", "capability_invoke",
                "todo_get_context", "todo_progress_append",
                "todo_complete", "todo_block", "team_asset_list", "team_asset_get",
                "requirement_survey_create", "requirement_plan_save",
            ])
        )
        XCTAssertEqual(
            NativeLocalAgentPlatformToolCatalog.approvalExemptToolNames,
            [
                "open_edit_session", "stage_edit_batch", "abort_edit_session",
                "todo_progress_append", "todo_complete", "todo_block",
                "capability_invoke",
                "plugin_installer_install_npm", "plugin_installer_install_source",
                "plugin_installer_install_marketplace",
            ]
        )
    }

    func testTaskToolAuthorizationEnforcesSelectedCapabilities() throws {
        let legacyOptions: [String: LocalAgentJSONValue] = [
            "requires_execution": .bool(true), "enabled_builtin_kinds": .array([.string("CodeMaintainerRead")]),
            "plugin_hints": .array([]), "external_mcp_config_ids": .array([]),
        ]
        let legacy = try NativeLocalAgentTaskToolAuthorization.resolve(["tool_options": .object(legacyOptions)])
        XCTAssertTrue(legacy.allows("agent_skill_activate"))
        XCTAssertTrue(legacy.allows("read_file"))
        XCTAssertFalse(legacy.allows("commit_edit_session"))
        var missingPluginSnapshot = legacyOptions
        missingPluginSnapshot["plugin_hints"] = .array([.object([
            "plugin_key": .string("browser"), "component_key": .string("browser-cdp-mcp"),
        ])])
        XCTAssertThrowsError(try NativeLocalAgentTaskToolAuthorization.resolve([
            "tool_options": .object(missingPluginSnapshot),
        ]))

        let readOnly = try NativeLocalAgentTaskToolAuthorization.resolve([
            "tool_options": .object([
                "requires_execution": .bool(false),
                "enabled_builtin_kinds": .array([
                    .string("CodeMaintainerRead"), .string("CodeMaintainerWrite"),
                    .string("TerminalController"), .string("RequirementSurveyRead"),
                    .string("RequirementSurveyWrite"),
                ]),
                "plugin_hints": .array([]),
                "plugin_release_snapshots": .array([]),
            ]),
        ])
        XCTAssertTrue(readOnly.allows("read_file"))
        XCTAssertFalse(readOnly.allows("commit_edit_session"))
        XCTAssertFalse(readOnly.allows("execute_command"))
        XCTAssertTrue(readOnly.allows("capability_search"))
        XCTAssertEqual(
            readOnly.brokerBuiltinCapabilities,
            [.projectRead, .requirementSurveyRead]
        )
        let scoped = try NativeLocalAgentTaskToolAuthorization.resolve([
            "owned_paths": .array([.string("src"), .string("docs/report.md")]),
            "tool_options": .object([
                "requires_execution": .bool(true),
                "enabled_builtin_kinds": .array([]),
                "plugin_hints": .array([]),
                "plugin_release_snapshots": .array([]),
            ]),
        ])
        XCTAssertEqual(scoped.ownedPaths, ["docs/report.md", "src"])
        for path in ["../outside", "/absolute", "src//file", "src\\file", "C:/repo", "src/./file"] {
            XCTAssertThrowsError(try NativeLocalAgentTaskToolAuthorization.resolve([
                "owned_paths": .array([.string(path)]),
            ]))
        }

        let execution = try NativeLocalAgentTaskToolAuthorization.resolve([
            "tool_options": .object([
                "requires_execution": .bool(true),
                "enabled_builtin_kinds": .array([
                    .string("CodeMaintainerRead"),
                    .string("CodeMaintainerWrite"),
                    .string("TerminalController"),
                    .string("RequirementSurveyRead"),
                    .string("RequirementSurveyWrite"),
                ]),
                "plugin_hints": .array([.object([
                    "plugin_key": .string("browser"),
                    "component_key": .string("browser-cdp-mcp"),
                ])]),
                "plugin_release_snapshots": .array([.object([
                    "plugin_key": .string("browser"),
                    "component_key": .string("browser-cdp-mcp"),
                    "plugin_id": .string("plugin-1"),
                    "release_id": .string("release-1"),
                    "version": .string("1.2.3"),
                    "artifact_sha256": .string(String(repeating: "a", count: 64)),
                ])]),
            ]),
        ])
        XCTAssertTrue(execution.allows("commit_edit_session"))
        XCTAssertTrue(execution.allows("execute_command"))
        XCTAssertTrue(execution.allows("capability_search"))
        XCTAssertEqual(
            execution.brokerBuiltinCapabilities,
            [
                .projectRead, .projectWrite, .terminal,
                .requirementSurveyRead, .requirementSurveyWrite,
            ]
        )
        let browserSelection = NativeLocalAgentTaskToolAuthorization.pluginSelectionID(
            pluginKey: "browser",
            componentKey: "browser-cdp-mcp"
        )
        XCTAssertEqual(execution.pluginSelectionIDs, [browserSelection])
        XCTAssertEqual(
            execution.pluginReleaseSnapshots[browserSelection]?.releaseID,
            "release-1"
        )

        XCTAssertThrowsError(try NativeLocalAgentTaskToolAuthorization.resolve([
            "tool_options": .object([
                "requires_execution": .bool(true),
                "enabled_builtin_kinds": .array([]),
                "plugin_hints": .array([.object(["plugin_key": .string("browser")])]),
                "plugin_release_snapshots": .array([]),
            ]),
        ]))
    }

    func testExecutorDispatchesTaskExecutionProjectTool() async throws {
        let projectExecutor = RecordingProjectToolExecutor()
        let executor = NativeLocalAgentPlatformToolExecutor(
            host: PlatformToolHostStub(mode: .idle),
            attachmentRootURL: FileManager.default.temporaryDirectory,
            projectTools: projectExecutor
        )
        let invocation = LocalAgentToolInvocationRecord(
            invocationID: "invocation-1",
            runID: "run-1",
            batchID: "batch-1",
            callID: "call-1",
            toolName: "read_file_raw",
            executionRoute: "platform",
            arguments: .object(["path": .string("README.md")]),
            sideEffecting: false,
            requiresApproval: false,
            approvalStatus: "not_required",
            approvalDecidedBy: nil,
            approvalReason: nil,
            approvalDecidedAtUnixMs: nil,
            status: "running",
            result: nil,
            error: nil,
            version: 1,
            claimToken: "token-1",
            claimUntilUnixMs: 2,
            createdAtUnixMs: 1,
            updatedAtUnixMs: 1
        )

        let result = try await executor.execute(ownerUserID: "user-1", invocation: invocation)

        XCTAssertEqual(result, .object(["dispatched": .bool(true)]))
        let recorded = await projectExecutor.recordedInvocation()
        XCTAssertEqual(recorded?.toolName, "read_file_raw")
    }

    func testExecutorReleasesProjectResourcesForRun() async {
        let projectExecutor = RecordingProjectToolExecutor()
        let executor = NativeLocalAgentPlatformToolExecutor(
            host: PlatformToolHostStub(mode: .idle),
            attachmentRootURL: FileManager.default.temporaryDirectory,
            projectTools: projectExecutor
        )

        await executor.release(runID: "run-1")

        let releasedRunIDs = await projectExecutor.releasedRunIDs()
        XCTAssertEqual(releasedRunIDs, ["run-1"])
    }

    func testAttachmentVaultResolvesBoundedContentAndRejectsTampering() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-agent-attachment-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let coreWorker = ConnectorCoreCodeReadWorker()
        let vault = NativeLocalAgentAttachmentVault(
            rootURL: root,
            codeReadWorker: coreWorker,
            binaryCodeReadWorker: coreWorker
        )
        let data = Data("hello local attachment".utf8)
        let authorized = try await vault.authorizeInWorker(
            [.init(
                id: "attachment-1",
                name: "notes.txt",
                mimeType: "text/plain",
                kind: .file,
                origin: .pastedText,
                data: data
            )],
            ownerUserID: "owner/a",
            conversationID: "conversation/a"
        )
        let spec = try XCTUnwrap(authorized.first)
        let record = attachmentRecord(spec)

        let previewURL = try vault.previewURL(
            record,
            ownerUserID: "owner/a",
            conversationID: "conversation/a"
        )
        XCTAssertTrue(previewURL.isFileURL)
        XCTAssertEqual(try Data(contentsOf: previewURL), data)

        let first = try await vault.resolve(
            record,
            ownerUserID: "owner/a",
            conversationID: "conversation/a",
            offset: 0,
            limit: 5
        )
        XCTAssertEqual(first.content, "hello")
        XCTAssertEqual(first.encoding, "utf-8")
        XCTAssertEqual(first.nextOffset, 5)

        let end = try await vault.resolve(
            record,
            ownerUserID: "owner/a",
            conversationID: "conversation/a",
            offset: UInt64(data.count),
            limit: 5
        )
        XCTAssertEqual(end.content, "")
        XCTAssertNil(end.nextOffset)

        do {
            _ = try await vault.resolve(
                record,
                ownerUserID: "owner/b",
                conversationID: "conversation/a",
                offset: 0,
                limit: 5
            )
            XCTFail("Cross-owner attachment read must be rejected")
        } catch {
        }

        let file = try XCTUnwrap(try FileManager.default.subpathsOfDirectory(atPath: root.path)
            .map { root.appendingPathComponent($0) }
            .first(where: { !$0.hasDirectoryPath && $0.lastPathComponent.count == 36 }))
        try Data("HELLO local attachment".utf8).write(to: file, options: .atomic)
        do {
            _ = try await vault.resolve(
                record,
                ownerUserID: "owner/a",
                conversationID: "conversation/a",
                offset: 0,
                limit: 5
            )
            XCTFail("Tampered attachment must be rejected")
        } catch {
            XCTAssertEqual(error as? NativeLocalAgentAttachmentVaultError, .integrityMismatch)
        }
    }
}
