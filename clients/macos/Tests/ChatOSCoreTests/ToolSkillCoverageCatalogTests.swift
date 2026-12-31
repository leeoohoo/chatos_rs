import ChatOSCore
import XCTest

final class ToolSkillCoverageCatalogTests: XCTestCase {
    func testBundledSkillInventoryAndCoverageReferencesAreValid() throws {
        try BundledAgentSkillLoader.validateCatalog()

        let names = Set(BundledAgentSkillCatalog.skills.map(\.name))
        XCTAssertTrue(names.contains("chatos-terminal"))
        XCTAssertTrue(names.contains("chatos-project-files"))
        XCTAssertTrue(names.contains("chatos-project-team-setup"))
        XCTAssertTrue(names.contains("chatos-agent-builder"))
        XCTAssertTrue(names.contains("chatos-command-approval"))
        XCTAssertTrue(names.contains("chatos-remote-connection"))
        XCTAssertTrue(names.contains("chatos-capability-discovery"))
        XCTAssertTrue(names.contains("chatos-compact-communication"))
        let compact = try BundledAgentSkillLoader.load(named: "chatos-compact-communication")
        XCTAssertTrue(
            compact.resourcePaths.isEmpty,
            "Files beside SKILL.md are package-private; only references/ may be model-readable"
        )
        XCTAssertTrue(names.contains("chatos-async-task-orchestration"))
        for name in ["chatos-main-chat-invariants", "chatos-task-execution-invariants"] {
            let policy = try BundledAgentSkillLoader.load(named: name)
            XCTAssertEqual(policy.descriptor.role, .policy)
            XCTAssertTrue(policy.resourcePaths.isEmpty)
        }
        let external = try BundledAgentSkillLoader.load(named: "chatos-external-mcp")
        XCTAssertEqual(external.resourcePaths, ["references/errors-and-recovery.md", "references/scenarios-and-verification.md"])
        XCTAssertTrue(external.instructions.contains("external_mcp__"))

        for binding in ToolSkillCoverageCatalog.product.bindings {
            XCTAssertTrue(names.contains(binding.routerSkillName), binding.id)
            XCTAssertTrue(names.contains(binding.specialistSkillName), binding.id)
        }

        let execution = try BundledAgentSkillLoader.load(
            named: "chatos-terminal-command-execution"
        )
        XCTAssertEqual(execution.resourcePaths, ["references/scenarios.md"])
        XCTAssertTrue(execution.instructions.contains("foreground"))

        let observation = try BundledAgentSkillLoader.load(
            named: "chatos-terminal-process-observation"
        )
        XCTAssertTrue(observation.instructions.contains("process_poll"))
        let observationScenario = try BundledAgentSkillLoader.readResource(
            skillName: observation.descriptor.name,
            relativePath: "references/scenarios.md",
            maximumCharacters: 200
        )
        XCTAssertTrue(observationScenario.content.contains("Process observation scenarios"))
        XCTAssertTrue(observationScenario.truncated)

        let control = try BundledAgentSkillLoader.load(
            named: "chatos-terminal-process-control"
        )
        XCTAssertTrue(control.instructions.contains("process_kill"))

        let projectWrite = try BundledAgentSkillLoader.load(named: "chatos-project-write")
        XCTAssertEqual(
            projectWrite.resourcePaths,
            ["references/transactions-and-conflicts.md"]
        )
        XCTAssertTrue(projectWrite.instructions.contains("commit_edit_session"))

        let remoteConnection = try BundledAgentSkillLoader.load(
            named: "chatos-remote-connection"
        )
        XCTAssertEqual(
            remoteConnection.resourcePaths,
            ["references/commands-and-transfers.md"]
        )
        XCTAssertTrue(remoteConnection.instructions.contains("program-bound"))

        let taskOrchestration = try BundledAgentSkillLoader.load(
            named: "chatos-async-task-orchestration"
        )
        XCTAssertEqual(taskOrchestration.resourcePaths.count, 10)
        XCTAssertFalse(taskOrchestration.instructions.contains("single_task_rationale"))
        XCTAssertTrue(taskOrchestration.instructions.contains("do not strengthen"))
        XCTAssertTrue(taskOrchestration.instructions.contains("screenshots, snapshots"))
        XCTAssertTrue(taskOrchestration.instructions.contains("Plugin preserve the same workspace"))
        XCTAssertTrue(taskOrchestration.instructions.contains("history-preserving reset"))
        XCTAssertTrue(taskOrchestration.instructions.contains("durable requirements/solution/implementation plans"))
        XCTAssertTrue(taskOrchestration.instructions.contains("Do not answer only in Main Chat"))
        XCTAssertTrue(taskOrchestration.instructions.contains("substitute a project Markdown file"))
        XCTAssertTrue(taskOrchestration.instructions.contains("Do not select `Notepad` merely because"))
        XCTAssertTrue(taskOrchestration.instructions.contains("separate downstream Notepad Task"))
        XCTAssertTrue(taskOrchestration.instructions.contains("shortest valid critical path"))
        XCTAssertTrue(taskOrchestration.instructions.contains("`context_refs` are non-blocking"))
        XCTAssertTrue(taskOrchestration.instructions.contains("Their failure must not prevent code"))
        XCTAssertTrue(taskOrchestration.instructions.contains(
            "explicitly names an installed Plugin or MCP"
        ))
        XCTAssertTrue(taskOrchestration.instructions.contains(
            "Task capability choices are authoritative"
        ))
        XCTAssertTrue(taskOrchestration.instructions.contains(
            "external URL should use the selectable browser Plugin"
        ))
        XCTAssertTrue(taskOrchestration.description.contains(
            "External URL inspection that needs a browser is execution work"
        ))
        XCTAssertTrue(taskOrchestration.instructions.contains(
            "not an ordinary Main Chat question"
        ))
        XCTAssertTrue(taskOrchestration.instructions.contains(
            "Complementary capabilities are additive"
        ))
        XCTAssertTrue(taskOrchestration.instructions.contains(
            "A `failed`, `succeeded`, or `cancelled` Task is already terminal"
        ))
        XCTAssertTrue(taskOrchestration.instructions.contains(
            "Choose Task boundaries by ownership and handoff value"
        ))
        XCTAssertTrue(taskOrchestration.instructions.contains(
            "`CodeMaintainerWrite` never belongs on an independent verifier"
        ))
        XCTAssertTrue(taskOrchestration.instructions.contains(
            "Do not split to reach a preferred Task count"
        ))
        let capabilities = try BundledAgentSkillLoader.readResource(
            skillName: taskOrchestration.descriptor.name,
            relativePath: "references/capabilities-and-plugins.md"
        )
        XCTAssertTrue(capabilities.content.contains("solution-planning Plugin"))
        XCTAssertTrue(capabilities.content.contains("explicitly asked for that file form"))
        XCTAssertTrue(capabilities.content.contains("Never select it for scratch work"))
        XCTAssertTrue(capabilities.content.contains("Do not give writable Notepad to the Plugin Task"))
        XCTAssertTrue(capabilities.content.contains("Keep Plugin contracts outcome-based"))
        XCTAssertTrue(capabilities.content.contains("archive-and-restart"))
        XCTAssertTrue(capabilities.content.contains(
            "supporting capabilities as additive, never as substitutes"
        ))
        let recovery = try BundledAgentSkillLoader.readResource(
            skillName: taskOrchestration.descriptor.name,
            relativePath: "references/followups-cancellation-and-recovery.md"
        )
        XCTAssertTrue(recovery.content.contains(
            "A `failed`, `succeeded`, or `cancelled` Task is already terminal"
        ))
        XCTAssertTrue(recovery.content.contains(
            "create any wanted replacement directly"
        ))
        let decomposition = try BundledAgentSkillLoader.readResource(
            skillName: taskOrchestration.descriptor.name,
            relativePath: "references/complexity-and-decomposition.md"
        )
        XCTAssertTrue(decomposition.content.contains("independently verifiable"))
        XCTAssertTrue(decomposition.content.contains("unknown defect"))
        let examples = try BundledAgentSkillLoader.readResource(
            skillName: taskOrchestration.descriptor.name,
            relativePath: "references/acceptance-examples-and-antipatterns.md"
        )
        XCTAssertTrue(examples.content.contains("unknown UI failures"))
        XCTAssertTrue(examples.content.contains("procedural decomposition"))
    }

    func testTerminalBindingsCoverEveryDeclaredToolExactlyOnce() {
        let bindings = ToolSkillCoverageCatalog.product.bindings.filter {
            $0.providerID == ProductToolProviderID.terminal
        }
        let tools = bindings.flatMap { binding in
            binding.toolNames.map { toolName in
                ToolSkillCoverageInput(
                    providerID: binding.providerID,
                    toolName: toolName,
                    skillBindingID: binding.id
                )
            }
        }
        let report = ToolSkillCoverageCatalog.product.audit(tools)

        XCTAssertEqual(tools.count, 9)
        XCTAssertEqual(Set(tools.map(\.toolName)).count, 9)
        XCTAssertEqual(report.coveredTools, 9)
        XCTAssertTrue(report.isComplete)
        XCTAssertTrue(report.issues.isEmpty)
    }

    func testProductCatalogCoversRegisteredFamiliesWithProviderScopedOverlap() {
        let bindings = ToolSkillCoverageCatalog.product.bindings
        let providerTools = bindings.flatMap { binding in
            binding.toolNames.map { binding.providerID + ":" + $0 }
        }
        let providersByToolName = Dictionary(grouping: bindings.flatMap { binding in
            binding.toolNames.map { (toolName: $0, providerID: binding.providerID) }
        }, by: \.toolName)
        let nativeBuiltinTools = bindings.filter {
            $0.providerID.hasPrefix("chatos.builtin.")
        }.flatMap(\.toolNames)

        let localAgentChatTools = bindings.filter {
            $0.providerID == ProductToolProviderID.localAgentChat
        }.flatMap(\.toolNames)

        XCTAssertEqual(providerTools.count, 118)
        XCTAssertEqual(Set(bindings.filter { $0.providerID == ProductToolProviderID.computerFiles }.flatMap(\.toolNames)), [
            "local_list_dir", "local_find_files", "local_search_text", "local_read_file_range"
        ])
        XCTAssertNil(providersByToolName["profession_list"])
        XCTAssertEqual(Set(providerTools).count, providerTools.count)
        // The two agent_skill_* names are intentionally shared by Main Chat and the
        // Task Execution capability broker; provider identity selects their source.
        for toolName in [
            "agent_skill_activate", "agent_skill_read_resource",
        ] {
            XCTAssertEqual(
                Set(providersByToolName[toolName, default: []].map(\.providerID)),
                [ProductToolProviderID.localAgentChat, ProductToolProviderID.capabilityBroker]
            )
        }
        let actions = bindings.filter { $0.providerID == ProductToolProviderID.agentTasks }
        XCTAssertEqual(actions.map(\.id), [ProductToolSkillBindingID.agentTasks])
        XCTAssertEqual(Set(actions.flatMap(\.toolNames)), [
            "agent_project_start_task", "agent_project_get_task", "agent_project_cancel_task", "agent_project_retry_task"
        ])
        XCTAssertEqual(nativeBuiltinTools.count, 46)
        XCTAssertEqual(localAgentChatTools.count, 38)
        XCTAssertEqual(Set(localAgentChatTools).count, localAgentChatTools.count)
        for (tool, bindingID) in [
            ("chat_read_inbox", ProductToolSkillBindingID.relayContext),
            ("chat_media_create", ProductToolSkillBindingID.collaborationMessaging),
            ("chat_read_messages", ProductToolSkillBindingID.relayContext),
        ] {
            let matching = bindings.filter { $0.toolNames.contains(tool) }
            XCTAssertEqual(matching.map(\.providerID), [ProductToolProviderID.localAgentChat])
            XCTAssertEqual(matching.map(\.id), [bindingID])
        }
        XCTAssertEqual(
            bindings.filter {
                $0.providerID == ProductToolProviderID.capabilityBroker
            }.flatMap(\.toolNames).count,
            7
        )
        XCTAssertEqual(
            bindings.first {
                $0.id == ProductToolSkillBindingID.remoteConnection
            }?.activationPolicy,
            .runBound
        )
    }

    func testMainChatTaskOperationsStayOnDemand() {
        let expectedOperations = Set([
            "list_tasks", "get_task", "create_task",
            "create_tasks_with_prerequisites", "cancel_task",
            "retry_task",
            "wait_for_task_completion", "get_task_dependency_graph",
            "resolve_task_followup",
        ])
        let operations = ToolSkillCoverageCatalog.product.binding(
            providerID: ProductToolProviderID.mainChatTask,
            skillBindingID: ProductToolSkillBindingID.taskOrchestration
        )

        XCTAssertEqual(operations?.toolNames, expectedOperations)
        XCTAssertEqual(operations?.activationPolicy, .onDemand)
        XCTAssertEqual(operations?.specialistSkillName, "chatos-async-task-orchestration")
    }

    func testProductSkillSessionRestrictsDiscoveryAndRequiresActivation() async throws {
        let session = ProductToolSkillSession()
        try await session.register(
            providerID: ProductToolProviderID.localProjectTeam,
            skillBindingID: ProductToolSkillBindingID.projectTeamProposal
        )

        let descriptors = try await session.descriptors(
            providerID: ProductToolProviderID.localProjectTeam,
            skillBindingID: ProductToolSkillBindingID.projectTeamProposal
        )
        let descriptor = try XCTUnwrap(descriptors.first)
        XCTAssertEqual(descriptor.name, "chatos-project-team-setup")
        let missingBeforeActivation = try await session.missingSkills(
            providerID: ProductToolProviderID.localProjectTeam,
            skillBindingID: ProductToolSkillBindingID.projectTeamProposal
        )
        XCTAssertEqual(missingBeforeActivation, ["chatos-project-team-setup"])

        let activation = try await session.activate(skillRef: descriptor.skillRef)
        XCTAssertTrue(activation.document.instructions.contains("team_propose_existing"))
        let missingAfterActivation = try await session.missingSkills(
            providerID: ProductToolProviderID.localProjectTeam,
            skillBindingID: ProductToolSkillBindingID.projectTeamProposal
        )
        XCTAssertEqual(missingAfterActivation, [])
        let page = try await session.readResource(
            skillRef: descriptor.skillRef,
            relativePath: "references/modes-and-failures.md",
            maximumCharacters: 120
        )
        XCTAssertTrue(page.content.contains("Project team setup modes"))
        XCTAssertTrue(page.truncated)
    }

    func testProductSkillRouterExpandsRunBoundAndOnlyIndexesOnDemandSkills() async throws {
        let session = ProductToolSkillSession()
        try await session.register(
            providerID: ProductToolProviderID.localAgentChat,
            skillBindingID: ProductToolSkillBindingID.relayContext
        )
        try await session.register(
            providerID: ProductToolProviderID.localAgentChat,
            skillBindingID: ProductToolSkillBindingID.agentStaffing
        )
        try await session.register(
            providerID: ProductToolProviderID.remoteConnection,
            skillBindingID: ProductToolSkillBindingID.remoteConnection
        )

        let router = await session.routerMarkdown()
        XCTAssertTrue(router.contains("# Agent communication context"))
        XCTAssertTrue(router.contains("# Remote connection"))
        XCTAssertTrue(router.contains("product-skill:chatos-agent-staffing"))
        XCTAssertTrue(router.contains("Create, invite, remove, or safely delete"))
        XCTAssertFalse(router.contains("# Agent staffing management"))
    }

    func testAuditDiagnosesMissingUnknownAndMismatchedBindingsWithoutEnforcement() {
        let report = ToolSkillCoverageCatalog.product.audit([
            .init(providerID: nil, toolName: "a", skillBindingID: nil),
            .init(
                providerID: ProductToolProviderID.projectRead,
                toolName: "b",
                skillBindingID: nil
            ),
            .init(
                providerID: ProductToolProviderID.terminal,
                toolName: "c",
                skillBindingID: "missing"
            ),
            .init(
                providerID: ProductToolProviderID.projectRead,
                toolName: "execute_command",
                skillBindingID: ProductToolSkillBindingID.terminalCommandExecution
            ),
            .init(
                providerID: ProductToolProviderID.terminal,
                toolName: "not_execute_command",
                skillBindingID: ProductToolSkillBindingID.terminalCommandExecution
            ),
        ])

        XCTAssertEqual(report.coveredTools, 0)
        XCTAssertEqual(report.issues.map(\.kind), [
            .missingProviderID,
            .missingBindingID,
            .unknownBinding,
            .providerMismatch,
            .toolNotDeclared,
        ])
        XCTAssertFalse(report.isComplete)
    }
}
